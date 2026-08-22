import Foundation
import Combine
import UserNotifications
import AppKit

// MARK: - Claude Status Service
//
// Polls the public Atom feed at status.claude.com to detect service
// disruptions. Sends macOS notifications for new incidents and resolved
// incidents. Users filter by model (Opus/Sonnet/Haiku) and choose
// delivery method (notifications, dashboard, or both).
//
// Security: public feed, no auth, no user data sent, hardcoded URL,
// XML parsed with Foundation's built-in XMLParser.

@MainActor
final class ClaudeStatusService: ObservableObject {
    static let shared = ClaudeStatusService()

    // MARK: - Published State

    @Published var activeIncidents: [ClaudeStatusIncident] = []
    @Published var lastChecked: Date?
    @Published var lastError: String?
    @Published var hasActiveIncident: Bool = false  // Drives menu bar badge

    // MARK: - Config

    private let feedURL = "https://status.claude.com/history.atom"
    private let normalPollInterval: TimeInterval = 300  // 5 minutes
    private let incidentPollInterval: TimeInterval = 60 // 1 minute during active incidents
    private var currentPollInterval: TimeInterval { hasActiveIncident ? incidentPollInterval : normalPollInterval }

    // MARK: - Internal

    private var pollTimer: Timer?
    private var wakeObserver: Any?
    private var seenIncidentIDs: Set<String> = []
    private var notifiedNewIDs: Set<String> = []
    private var notifiedResolvedIDs: Set<String> = []
    private var isFirstPoll = true
    private let seenIDsKey = "orbit.claudeStatus.seenIDs"
    private let notifiedNewKey = "orbit.claudeStatus.notifiedNew"
    private let notifiedResolvedKey = "orbit.claudeStatus.notifiedResolved"

    // MARK: - User Settings Keys

    private static let deliveryKey = "orbit.statusAlert.delivery"
    private static let authEnabledKey = "orbit.statusAlert.auth"
    private static let otherEnabledKey = "orbit.statusAlert.other"

    // MARK: - Delivery Setting

    var delivery: StatusAlertDelivery {
        get {
            if let raw = UserDefaults.standard.string(forKey: Self.deliveryKey),
               let val = StatusAlertDelivery(rawValue: raw) { return val }
            return .both
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.deliveryKey)
            objectWillChange.send()
        }
    }

    var showNotifications: Bool { delivery != .dashboardOnly }
    var showDashboard: Bool { delivery != .notificationsOnly }

    // MARK: - Model Settings

    func isModelEnabled(_ model: ClaudeModel) -> Bool {
        let key = "orbit.statusAlert.model.\(model.rawValue)"
        if UserDefaults.standard.object(forKey: key) == nil {
            return model.defaultEnabled
        }
        return UserDefaults.standard.bool(forKey: key)
    }

    func toggleModel(_ model: ClaudeModel) {
        let key = "orbit.statusAlert.model.\(model.rawValue)"
        UserDefaults.standard.set(!isModelEnabled(model), forKey: key)
        objectWillChange.send()
    }

    // MARK: - Surface Settings

    func isSurfaceEnabled(_ surface: ClaudeSurface) -> Bool {
        let key = "orbit.statusAlert.surface.\(surface.rawValue)"
        if UserDefaults.standard.object(forKey: key) == nil {
            return surface.defaultEnabled
        }
        return UserDefaults.standard.bool(forKey: key)
    }

    func toggleSurface(_ surface: ClaudeSurface) {
        let key = "orbit.statusAlert.surface.\(surface.rawValue)"
        UserDefaults.standard.set(!isSurfaceEnabled(surface), forKey: key)
        objectWillChange.send()
    }

    // MARK: - Auth & Other Settings

    var authAlertsEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.authEnabledKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: Self.authEnabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.authEnabledKey)
            objectWillChange.send()
        }
    }

    var otherAlertsEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.otherEnabledKey) == nil { return false }
            return UserDefaults.standard.bool(forKey: Self.otherEnabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.otherEnabledKey)
            objectWillChange.send()
        }
    }

    // MARK: - Init

    private init() {
        loadState()
        isFirstPoll = seenIncidentIDs.isEmpty
    }

    // MARK: - Should Notify

    /// Check if user wants alerts for this incident based on their settings
    func shouldAlert(for incident: ClaudeStatusIncident) -> Bool {
        if incident.isAuthIssue { return authAlertsEnabled }
        // Alert if ANY enabled model or surface matches
        let modelMatch = incident.models.contains { isModelEnabled($0) }
        let surfaceMatch = incident.surfaces.contains { isSurfaceEnabled($0) }
        if modelMatch || surfaceMatch { return true }
        if incident.isOther { return otherAlertsEnabled }
        // Unknown incident with no matches — alert by default (safer)
        return !incident.models.isEmpty || !incident.surfaces.isEmpty ? false : true
    }

    // MARK: - Polling

    /// IDs manually dismissed by user — hidden from dashboard/popover
    private var dismissedIDs: Set<String> = []

    func dismissIncident(_ id: String) {
        dismissedIDs.insert(id)
        activeIncidents.removeAll { $0.id == id }
        hasActiveIncident = activeIncidents.contains { $0.phase != .resolved }
        reschedulePolling()
    }

    func startPolling() {
        stopPolling()
        print("🚨 Claude Status: starting polling (every \(Int(currentPollInterval))s)")

        Task { await fetchStatus() }

        pollTimer = Timer.scheduledTimer(withTimeInterval: currentPollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.fetchStatus()
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                if let last = self.lastChecked, Date().timeIntervalSince(last) > self.currentPollInterval {
                    print("🚨 Claude Status: wake detected, fetching")
                    await self.fetchStatus()
                }
            }
        }
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
    }

    /// Reschedule timer when incident state changes (faster during active incidents)
    private func reschedulePolling() {
        guard pollTimer != nil else { return } // Only if already polling
        pollTimer?.invalidate()
        let interval = currentPollInterval
        print("🚨 Claude Status: rescheduling to every \(Int(interval))s")
        pollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.fetchStatus()
            }
        }
    }

    // MARK: - Fetch & Parse

    func fetchStatus() async {
        guard let url = URL(string: feedURL) else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                lastError = "HTTP \(code)"
                print("🚨 Claude Status: HTTP \(code)")
                return
            }

            let incidents = AtomFeedParser.parse(data: data)
            print("🚨 Claude Status: parsed \(incidents.count) incidents")

            if !isFirstPoll && showNotifications {
                processNotifications(incidents: incidents)
            }

            // Mark all current incidents as seen
            for incident in incidents {
                seenIncidentIDs.insert(incident.id)
            }
            isFirstPoll = false

            // Cap stored IDs
            capStoredIDs()
            saveState()

            // Active = unresolved, or resolved within last 2 hours (exclude dismissed)
            let cutoff = Date().addingTimeInterval(-2 * 3600)
            let prevHasActive = hasActiveIncident
            activeIncidents = incidents
                .filter { ($0.phase != .resolved || $0.updated > cutoff) && !dismissedIDs.contains($0.id) }
                .sorted { $0.updated > $1.updated }

            hasActiveIncident = activeIncidents.contains { $0.phase != .resolved }

            // Reschedule polling if incident state changed (normal ↔ fast)
            if hasActiveIncident != prevHasActive {
                reschedulePolling()
            }

            // Clear old dismissed IDs for resolved incidents
            let activeIDs = Set(incidents.filter { $0.phase != .resolved }.map(\.id))
            dismissedIDs = dismissedIDs.intersection(activeIDs)

            lastChecked = Date()
            lastError = nil

        } catch {
            lastError = error.localizedDescription
            print("🚨 Claude Status: fetch error — \(error.localizedDescription)")
        }
    }

    // MARK: - Notification Logic

    private func processNotifications(incidents: [ClaudeStatusIncident]) {
        for incident in incidents {
            let isNew = !seenIncidentIDs.contains(incident.id)

            // NEW incident: notify if unresolved and user wants alerts for this type
            if isNew && incident.phase != .resolved && shouldAlert(for: incident) {
                if !notifiedNewIDs.contains(incident.id) {
                    sendNewIncidentNotification(for: incident)
                    notifiedNewIDs.insert(incident.id)
                }
            }

            // RESOLVED: only notify if we previously alerted about it
            if incident.phase == .resolved && notifiedNewIDs.contains(incident.id) {
                if !notifiedResolvedIDs.contains(incident.id) {
                    sendResolvedNotification(for: incident)
                    notifiedResolvedIDs.insert(incident.id)
                }
            }
        }
    }

    // MARK: - Send Notifications

    private func sendNewIncidentNotification(for incident: ClaudeStatusIncident) {
        let content = UNMutableNotificationContent()
        let label = IncidentClassifier.summaryLabel(for: incident)
        content.title = "⚠ Claude: \(label)"
        content.body = incident.title
        content.sound = .default

        if let attachment = createLogoAttachment() {
            content.attachments = [attachment]
        }

        let id = "orbit-status-new-\(incident.id.hashValue)"
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("🚨 Status notification error: \(error.localizedDescription)")
            } else {
                print("🚨 Status notification sent: \(incident.title)")
            }
        }
    }

    private func sendResolvedNotification(for incident: ClaudeStatusIncident) {
        let content = UNMutableNotificationContent()
        content.title = "✅ Claude: Issue Resolved"
        content.body = incident.title
        content.sound = .default

        if let attachment = createLogoAttachment() {
            content.attachments = [attachment]
        }

        let id = "orbit-status-resolved-\(incident.id.hashValue)"
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                print("🚨 Resolved notification error: \(error.localizedDescription)")
            } else {
                print("🚨 Resolved notification sent: \(incident.title)")
            }
        }
    }

    private func createLogoAttachment() -> UNNotificationAttachment? {
        guard let image = NSImage(named: "claude-logo"),
              let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let pngData = bitmap.representation(using: .png, properties: [:]) else {
            return nil
        }

        let tempDir = FileManager.default.temporaryDirectory
        let fileURL = tempDir.appendingPathComponent("orbit-status-notif-\(UUID().uuidString).png")

        do {
            try pngData.write(to: fileURL)
            return try UNNotificationAttachment(
                identifier: "claude-logo",
                url: fileURL,
                options: [UNNotificationAttachmentOptionsTypeHintKey: "public.png"]
            )
        } catch {
            return nil
        }
    }

    // MARK: - Persistence

    private func loadState() {
        if let arr = UserDefaults.standard.stringArray(forKey: seenIDsKey) {
            seenIncidentIDs = Set(arr)
        }
        if let arr = UserDefaults.standard.stringArray(forKey: notifiedNewKey) {
            notifiedNewIDs = Set(arr)
        }
        if let arr = UserDefaults.standard.stringArray(forKey: notifiedResolvedKey) {
            notifiedResolvedIDs = Set(arr)
        }
    }

    private func saveState() {
        UserDefaults.standard.set(Array(seenIncidentIDs), forKey: seenIDsKey)
        UserDefaults.standard.set(Array(notifiedNewIDs), forKey: notifiedNewKey)
        UserDefaults.standard.set(Array(notifiedResolvedIDs), forKey: notifiedResolvedKey)
    }

    private func capStoredIDs() {
        if seenIncidentIDs.count > 300 { seenIncidentIDs = Set(seenIncidentIDs.suffix(100)) }
        if notifiedNewIDs.count > 300 { notifiedNewIDs = Set(notifiedNewIDs.suffix(100)) }
        if notifiedResolvedIDs.count > 300 { notifiedResolvedIDs = Set(notifiedResolvedIDs.suffix(100)) }
    }
}

// MARK: - Atom Feed Parser

private enum AtomFeedParser {
    static func parse(data: Data) -> [ClaudeStatusIncident] {
        let delegate = AtomParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.incidents
    }
}

private class AtomParserDelegate: NSObject, XMLParserDelegate {
    var incidents: [ClaudeStatusIncident] = []

    private var inEntry = false
    private var currentElement = ""
    private var textBuffer = ""

    private var entryID = ""
    private var entryTitle = ""
    private var entryPublished = ""
    private var entryUpdated = ""
    private var entryContent = ""
    private var entryLink = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName: String?,
                attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName
        textBuffer = ""

        if elementName == "entry" {
            inEntry = true
            entryID = ""; entryTitle = ""; entryPublished = ""
            entryUpdated = ""; entryContent = ""; entryLink = ""
        }

        if inEntry && elementName == "link" {
            if let href = attributeDict["href"], attributeDict["rel"] == "alternate" {
                entryLink = href
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let str = String(data: CDATABlock, encoding: .utf8) {
            textBuffer += str
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName: String?) {
        if inEntry {
            switch elementName {
            case "id": entryID = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            case "title": entryTitle = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            case "published": entryPublished = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            case "updated": entryUpdated = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            case "content": entryContent = textBuffer
            case "entry":
                inEntry = false
                if let incident = buildIncident() {
                    incidents.append(incident)
                }
            default: break
            }
        }
        textBuffer = ""
    }

    private func buildIncident() -> ClaudeStatusIncident? {
        guard !entryID.isEmpty, !entryTitle.isEmpty else { return nil }

        let published = parseDate(entryPublished) ?? Date()
        let updated = parseDate(entryUpdated) ?? published
        let phase = IncidentPhase.parse(from: entryContent)
        let models = IncidentClassifier.parseModels(title: entryTitle, content: entryContent)
        let surfaces = IncidentClassifier.parseSurfaces(title: entryTitle, content: entryContent)
        let isAuth = IncidentClassifier.isAuthIssue(title: entryTitle, content: entryContent)

        return ClaudeStatusIncident(
            id: entryID,
            title: entryTitle,
            published: published,
            updated: updated,
            contentHTML: entryContent,
            phase: phase,
            models: models,
            surfaces: surfaces,
            isAuthIssue: isAuth,
            link: entryLink.isEmpty ? nil : entryLink
        )
    }

    private func parseDate(_ str: String) -> Date? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: str) { return d }

        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: str)
    }
}
