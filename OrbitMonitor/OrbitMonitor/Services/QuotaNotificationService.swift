import Foundation
@preconcurrency import UserNotifications
import os
import Combine
import AppKit

// MARK: - Quota Notification Service
//
// Monitors Claude Code quota levels and sends macOS notifications
// when user-configured thresholds are crossed.
//
// Key behaviours:
// - User picks which thresholds to alert on (50%, 70%, 80%, 90%, 100%) per meter
// - Three meters: session (5h), weekly all, weekly sonnet
// - Only fires the highest crossed threshold (if polling gaps skip 50% and 70%, only 70% fires)
// - Each threshold fires once per reset cycle (won't spam on every poll)
// - Resets tracking when the quota resets (percentage drops significantly)

@MainActor
final class QuotaNotificationService: ObservableObject {
    static let shared = QuotaNotificationService()

    // MARK: - Available Thresholds

    static let availableThresholds: [Int] = [50, 70, 80, 90, 100]

    // MARK: - User Settings (persisted)

    /// Which thresholds are enabled per meter. Stored in UserDefaults.
    /// Key format: "orbit.notif.{meter}.{threshold}" → Bool
    @Published var sessionThresholds: Set<Int> = []
    @Published var weeklyAllThresholds: Set<Int> = []
    @Published var weeklySonnetThresholds: Set<Int> = []

    // MARK: - Internal Tracking

    nonisolated static let log = Logger(subsystem: "io.orbitmoney.OrbitMonitorClaude", category: "notifications")

    /// Highest threshold already fired per meter in the current cycle.
    /// Resets when quota resets (percentage drops below previous).
    ///
    /// Persisted: the app runs for days or weeks at a time, and previously this
    /// state lived only in memory. A relaunch mid-cycle reset it to zero, which
    /// re-fired thresholds the user had already been alerted about.
    private var sessionFired: Int = 0 { didSet { persistCycleState() } }
    private var weeklyAllFired: Int = 0 { didSet { persistCycleState() } }
    private var weeklySonnetFired: Int = 0 { didSet { persistCycleState() } }

    /// Previous percentages — used to detect resets. Also persisted, so a
    /// relaunch does not read as a reset from 0.
    private var prevSession: Double = 0
    private var prevWeeklyAll: Double = 0
    private var prevWeeklySonnet: Double = 0

    private var isRestoringState = false

    private func persistCycleState() {
        guard !isRestoringState else { return }
        let d = UserDefaults.standard
        d.set(sessionFired, forKey: "orbit.notif.state.sessionFired")
        d.set(weeklyAllFired, forKey: "orbit.notif.state.weeklyAllFired")
        d.set(weeklySonnetFired, forKey: "orbit.notif.state.weeklySonnetFired")
        d.set(prevSession, forKey: "orbit.notif.state.prevSession")
        d.set(prevWeeklyAll, forKey: "orbit.notif.state.prevWeeklyAll")
        d.set(prevWeeklySonnet, forKey: "orbit.notif.state.prevWeeklySonnet")
    }

    private func restoreCycleState() {
        isRestoringState = true
        defer { isRestoringState = false }
        let d = UserDefaults.standard
        sessionFired = d.integer(forKey: "orbit.notif.state.sessionFired")
        weeklyAllFired = d.integer(forKey: "orbit.notif.state.weeklyAllFired")
        weeklySonnetFired = d.integer(forKey: "orbit.notif.state.weeklySonnetFired")
        prevSession = d.double(forKey: "orbit.notif.state.prevSession")
        prevWeeklyAll = d.double(forKey: "orbit.notif.state.prevWeeklyAll")
        prevWeeklySonnet = d.double(forKey: "orbit.notif.state.prevWeeklySonnet")
        Self.log.notice("Restored cycle state — session fired=\(self.sessionFired) prev=\(self.prevSession, format: .fixed(precision: 1))")
    }

    private var cancellable: AnyCancellable?

    // MARK: - Init

    private init() {
        loadSettings()
        restoreCycleState()
        observeQuotaUpdates()
        refreshAuthorizationStatus()
        observeAppActivation()
    }

    /// Re-read the authorization state whenever the app comes back to the front.
    ///
    /// Changing the setting in System Settings does not notify the app, so
    /// without this the "notifications are off" warning stayed on screen after
    /// the user had just turned them on.
    private func observeAppActivation() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                QuotaNotificationService.shared.refreshAuthorizationStatus()
            }
        }
    }

    // MARK: - Permission

    /// Current authorization state, for the UI to reflect.
    @Published var authorizationStatus: UNAuthorizationStatus = .notDetermined

    func refreshAuthorizationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            Task { @MainActor in
                QuotaNotificationService.shared.authorizationStatus = settings.authorizationStatus
            }
        }
    }

    /// Ask macOS for permission.
    ///
    /// Deliberately not called at launch. This is a menu bar app, so at launch
    /// it has presented no UI and macOS refuses the request outright rather than
    /// prompting ("Notifications are not allowed for this application"). Asking
    /// when the user is actually looking at the alerts screen both works and is
    /// the better moment to ask.
    func requestAuthorization(completion: (() -> Void)? = nil) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error = error {
                Self.log.error("Notification permission error: \(error.localizedDescription, privacy: .public)")
            }
            Self.log.notice("Notification authorization granted=\(granted)")
            Task { @MainActor in
                QuotaNotificationService.shared.refreshAuthorizationStatus()
                if granted { QuotaNotificationService.shared.sendWelcomeNotification() }
                completion?()
            }
        }
    }

    /// One-time welcome notification — confirms alerts work and nudges the user
    /// to disable Apple Intelligence summarisation for accurate alerts.
    func sendWelcomeNotification() {
        let key = "orbit.notif.welcomeSent"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)

        let content = UNMutableNotificationContent()
        content.title = "Orbit alerts are on"
        content.body = "Tip: turn off \"Summarise notifications\" for Orbit in System Settings → Notifications so alerts show correctly."
        content.sound = .default
        // No attachment — uses Orbit app icon automatically, not Claude logo

        let request = UNNotificationRequest(
            identifier: "orbit-welcome-\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 2, repeats: false)
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                Self.log.error("Welcome notification failed: \(error.localizedDescription, privacy: .public)")
            } else {
                Self.log.notice("Sent welcome notification")
            }
        }
    }

    // MARK: - Observe Quota Updates

    private func observeQuotaUpdates() {
        cancellable = ClaudeQuotaService.shared.$currentQuota
            .compactMap { $0 }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] snapshot in
                self?.evaluateSnapshot(snapshot)
            }
    }

    // MARK: - Evaluate

    private func evaluateSnapshot(_ snapshot: ClaudeQuotaSnapshot) {
        updateSonnetAvailability(from: snapshot)

        if let session = snapshot.session {
            evaluateMeter(
                name: "Session",
                current: session.percentUsed,
                previous: prevSession,
                fired: &sessionFired,
                enabledThresholds: sessionThresholds,
                resetTime: session.resetCountdown
            )
            prevSession = session.percentUsed
            persistCycleState()
        }

        if let weekAll = snapshot.weekAll {
            evaluateMeter(
                name: "Weekly",
                current: weekAll.percentUsed,
                previous: prevWeeklyAll,
                fired: &weeklyAllFired,
                enabledThresholds: weeklyAllThresholds,
                resetTime: weekAll.resetCountdown
            )
            prevWeeklyAll = weekAll.percentUsed
            persistCycleState()
        }

        if let weekSonnet = snapshot.weekSonnet {
            evaluateMeter(
                name: "Weekly Sonnet",
                current: weekSonnet.percentUsed,
                previous: prevWeeklySonnet,
                fired: &weeklySonnetFired,
                enabledThresholds: weeklySonnetThresholds,
                resetTime: weekSonnet.resetCountdown
            )
            prevWeeklySonnet = weekSonnet.percentUsed
            persistCycleState()
        }
    }

    private func evaluateMeter(
        name: String,
        current: Double,
        previous: Double,
        fired: inout Int,
        enabledThresholds: Set<Int>,
        resetTime: String?
    ) {
        // Detect reset: percentage dropped significantly (>20 points)
        if current < previous - 20 {
            // If 100% was fired and session reset, notify user it's ready again
            if fired >= 100 && enabledThresholds.contains(100) {
                sendResetNotification(meter: name, current: current)
            }
            fired = 0
            Self.log.notice("\(name, privacy: .public) quota reset detected (\(previous, format: .fixed(precision: 0))% -> \(current, format: .fixed(precision: 0))%)")
            return
        }

        // No thresholds enabled for this meter
        if enabledThresholds.isEmpty { return }

        // Find the highest enabled threshold that's been crossed
        // but hasn't been fired yet in this cycle
        let crossedThresholds = Self.availableThresholds.filter { threshold in
            current >= Double(threshold) &&
            enabledThresholds.contains(threshold) &&
            threshold > fired
        }

        // Fire only the highest one (handles polling gaps)
        guard let highest = crossedThresholds.max() else { return }

        fired = highest
        sendNotification(meter: name, threshold: highest, current: current, resetTime: resetTime)
    }

    // MARK: - Send Notification

    private func sendNotification(meter: String, threshold: Int, current: Double, resetTime: String?) {
        let content = UNMutableNotificationContent()

        if threshold >= 100 {
            content.title = "Claude \(meter) quota limit reached"
            content.body = "You've hit 100% of your \(meter.lowercased()) quota."
        } else {
            content.title = "Claude \(meter) quota at \(threshold)%"
            content.body = "Your \(meter.lowercased()) quota is at \(String(format: "%.0f", current))%."
        }

        if let reset = resetTime {
            content.body += " Resets in \(reset)."
        }

        content.sound = .default

        // Break through Focus modes. A warning that you are about to lose access
        // is only useful if it arrives before you hit the limit, and Focus modes
        // do not allowlist this app by default — so without this the alert is
        // delivered but never shown.
        content.interruptionLevel = .timeSensitive

        // Attach Claude logo as notification thumbnail
        if let attachment = createLogoAttachment() {
            content.attachments = [attachment]
        }

        let id = "orbit-quota-\(meter.lowercased())-\(threshold)-\(Int(Date().timeIntervalSince1970))"
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)

        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                Self.log.error("Failed to send \(meter, privacy: .public) \(threshold)% notification: \(error.localizedDescription, privacy: .public)")
            } else {
                Self.log.notice("Sent \(meter, privacy: .public) at \(threshold)% (actual \(current, format: .fixed(precision: 1))%)")
            }
        }
    }

    /// Notify user when quota resets after hitting 100% — "Claude is ready again"
    private func sendResetNotification(meter: String, current: Double) {
        let content = UNMutableNotificationContent()
        content.title = "✅ Claude \(meter) quota reset"
        content.body = "Your \(meter.lowercased()) quota has reset to \(String(format: "%.0f", current))%. You're good to go."
        content.sound = .default
        content.interruptionLevel = .timeSensitive

        if let attachment = createLogoAttachment() {
            content.attachments = [attachment]
        }

        let id = "orbit-quota-reset-\(meter.lowercased())-\(Int(Date().timeIntervalSince1970))"
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                Self.log.error("Reset notification failed: \(error.localizedDescription, privacy: .public)")
            } else {
                Self.log.notice("Sent reset notification: \(meter, privacy: .public) back to \(current, format: .fixed(precision: 0))%")
            }
        }
    }

    /// Write the Claude logo to a temp file and create a notification attachment.
    /// UNNotificationAttachment requires a file URL — can't use NSImage directly.
    private func createLogoAttachment() -> UNNotificationAttachment? {
        guard let image = NSImage(named: "claude-logo"),
              let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let pngData = bitmap.representation(using: .png, properties: [:]) else {
            return nil
        }

        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent("orbit-claude-notif-\(UUID().uuidString).png")

        do {
            try pngData.write(to: fileURL)
            let attachment = try UNNotificationAttachment(
                identifier: "claude-logo",
                url: fileURL,
                options: [UNNotificationAttachmentOptionsTypeHintKey: "public.png"]
            )
            return attachment
        } catch {
            return nil
        }
    }

    // MARK: - Self Test

    /// Result of a test notification, surfaced in Settings so the user can
    /// confirm alerts actually reach the screen without waiting to hit a quota.
    enum TestResult: Equatable {
        case sending
        case delivered
        case displayDisabled
        case notAuthorised(status: String)
        case failed(String)
    }

    @Published var testResult: TestResult?

    /// Fires a real notification through the same path quota alerts use.
    func sendTestNotification() {
        testResult = .sending

        // First run: ask, then send, so the button always does something useful.
        if authorizationStatus == .notDetermined {
            requestAuthorization { [weak self] in
                self?.deliverTestNotification()
            }
            return
        }
        deliverTestNotification()
    }

    private func deliverTestNotification() {
        let center = UNUserNotificationCenter.current()

        center.getNotificationSettings { settings in
            // Report how macOS will actually present the alert, not just whether
            // it was accepted. "Delivered but never shown" is the failure mode
            // that is otherwise invisible: alerts turned off for this app, or a
            // Focus mode swallowing them.
            if settings.alertSetting == .disabled {
                Self.log.error("Alerts are delivered but not displayed - alert style is off for this app")
                Task { @MainActor in
                    QuotaNotificationService.shared.testResult =
                        .displayDisabled
                }
                return
            }

            let status = settings.authorizationStatus
            guard status == .authorized || status == .provisional else {
                let name: String
                switch status {
                case .denied: name = "denied"
                case .notDetermined: name = "not determined"
                default: name = "unavailable"
                }
                Self.log.error("Test notification blocked - authorization \(name, privacy: .public)")
                Task { @MainActor in
                    QuotaNotificationService.shared.testResult = .notAuthorised(status: name)
                }
                return
            }

            let content = UNMutableNotificationContent()
            content.title = "Orbit test alert"
            content.body = "Alerts are working. This is what a usage warning will look like."
            content.sound = .default
            content.interruptionLevel = .timeSensitive

            let id = "orbit-test-\(Int(Date().timeIntervalSince1970))"
            let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)

            UNUserNotificationCenter.current().add(request) { error in
                if let error = error {
                    let message = error.localizedDescription
                    Self.log.error("Test notification failed: \(message, privacy: .public)")
                    Task { @MainActor in
                        QuotaNotificationService.shared.testResult = .failed(message)
                    }
                } else {
                    Self.log.notice("Test notification delivered")
                    Task { @MainActor in
                        QuotaNotificationService.shared.testResult = .delivered
                    }
                }
            }
        }
    }

    // MARK: - Meter Availability

    /// The Sonnet-specific weekly meter is only shown when the API is actually
    /// returning it. Anthropic stopped sending `seven_day_sonnet` on 30 June 2026,
    /// which left a permanently empty meter and dead notification thresholds.
    @Published var sonnetMeterAvailable: Bool = false

    private func updateSonnetAvailability(from snapshot: ClaudeQuotaSnapshot) {
        let available = snapshot.weekSonnet != nil
        if available != sonnetMeterAvailable {
            sonnetMeterAvailable = available
            Self.log.notice("Sonnet meter availability changed to \(available)")
        }
    }

    // MARK: - Settings Persistence

    func toggleThreshold(meter: Meter, threshold: Int) {
        switch meter {
        case .session:
            if sessionThresholds.contains(threshold) { sessionThresholds.remove(threshold) }
            else { sessionThresholds.insert(threshold) }
        case .weeklyAll:
            if weeklyAllThresholds.contains(threshold) { weeklyAllThresholds.remove(threshold) }
            else { weeklyAllThresholds.insert(threshold) }
        case .weeklySonnet:
            if weeklySonnetThresholds.contains(threshold) { weeklySonnetThresholds.remove(threshold) }
            else { weeklySonnetThresholds.insert(threshold) }
        }
        saveSettings()
    }

    func isEnabled(meter: Meter, threshold: Int) -> Bool {
        switch meter {
        case .session: return sessionThresholds.contains(threshold)
        case .weeklyAll: return weeklyAllThresholds.contains(threshold)
        case .weeklySonnet: return weeklySonnetThresholds.contains(threshold)
        }
    }

    enum Meter: String, CaseIterable {
        case session = "Session (5h)"
        case weeklyAll = "Weekly (all models)"
        case weeklySonnet = "Weekly (Sonnet)"
    }

    private func saveSettings() {
        for meter in Meter.allCases {
            let thresholds: Set<Int>
            switch meter {
            case .session: thresholds = sessionThresholds
            case .weeklyAll: thresholds = weeklyAllThresholds
            case .weeklySonnet: thresholds = weeklySonnetThresholds
            }
            for t in Self.availableThresholds {
                UserDefaults.standard.set(thresholds.contains(t), forKey: settingsKey(meter: meter, threshold: t))
            }
        }
    }

    private func loadSettings() {
        for meter in Meter.allCases {
            var thresholds = Set<Int>()
            for t in Self.availableThresholds {
                let key = settingsKey(meter: meter, threshold: t)
                // Default: 80% and 100% enabled on first launch
                let defaultOn = (t == 80 || t == 100)
                if UserDefaults.standard.object(forKey: key) == nil {
                    // First launch — set defaults
                    UserDefaults.standard.set(defaultOn, forKey: key)
                    if defaultOn { thresholds.insert(t) }
                } else if UserDefaults.standard.bool(forKey: key) {
                    thresholds.insert(t)
                }
            }
            switch meter {
            case .session: sessionThresholds = thresholds
            case .weeklyAll: weeklyAllThresholds = thresholds
            case .weeklySonnet: weeklySonnetThresholds = thresholds
            }
        }
    }

    private func settingsKey(meter: Meter, threshold: Int) -> String {
        "orbit.notif.\(meter.rawValue).\(threshold)"
    }
}
