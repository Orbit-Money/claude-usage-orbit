import SwiftUI
import AppKit
import UserNotifications

struct SettingsView: View {
    @EnvironmentObject var store: AppStore
    let onBack: () -> Void

    @ObservedObject private var notifService = QuotaNotificationService.shared
    @ObservedObject private var oauth = ClaudeOAuthService.shared
    @ObservedObject private var quotaService = ClaudeQuotaService.shared
    @ObservedObject private var updateChecker = UpdateChecker.shared

    @State private var selectedTab: SettingsTab = .general
    @State private var linkCopied = false

    enum SettingsTab: String, CaseIterable {
        case general = "General"
        case notifications = "Alerts"
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider().opacity(0.2)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch selectedTab {
                    case .general: generalTabContent
                    case .notifications: notificationsTabContent
                    }
                }
                .padding(16)
                .frame(maxWidth: 620).frame(maxWidth: .infinity)
            }
        }
        .onAppear(perform: refreshNotifPermission)
    }

    // MARK: - Tab Bar

    private var tabBar: some View {
        HStack(spacing: 8) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(PlainHandCursorButtonStyle())

            ForEach(SettingsTab.allCases, id: \.rawValue) { tab in
                Button { selectedTab = tab } label: {
                    Text(tab.rawValue)
                        .font(.system(size: 12, weight: selectedTab == tab ? .semibold : .regular))
                        .foregroundColor(selectedTab == tab ? .primary : .secondary)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(
                            selectedTab == tab ? Color.gray.opacity(0.1) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                }
                .buttonStyle(PlainHandCursorButtonStyle())
            }

            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    // MARK: - General Tab

    private var generalTabContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            claudeConnectionCard
            preferencesCard
            aboutCard
        }
    }

    private var claudeConnectionCard: some View {
        card(title: "CLAUDE ACCOUNT") {
            if oauth.isAuthenticated {
                HStack(spacing: 8) {
                    Circle().fill(Color.green.opacity(0.7)).frame(width: 7, height: 7)
                    Text("Connected")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Button {
                        oauth.signOut()
                    } label: {
                        Text("Disconnect")
                            .font(.system(size: 11))
                            .foregroundColor(.red.opacity(0.8))
                    }
                    .buttonStyle(PlainHandCursorButtonStyle())
                }

                Text("Orbit reads your usage totals only. It never reads your conversations, projects, or code.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Connect your Claude account to track how much of your session and weekly limits you have used.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if oauth.isAuthenticating {
                    waitingForBrowserRow
                } else {
                    HStack(spacing: 8) {
                        Button {
                            oauth.startOAuthFlow()
                        } label: {
                            Text("Connect Claude")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundColor(.white)
                                .padding(.horizontal, 14).padding(.vertical, 7)
                                .background(Color(hex: "D97757"), in: RoundedRectangle(cornerRadius: 7))
                        }
                        .buttonStyle(PlainHandCursorButtonStyle())

                        Button {
                            oauth.connectCLI()
                        } label: {
                            Text("Use Claude Code login")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(PlainHandCursorButtonStyle())
                    }
                }

                if let error = oauth.authError {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundColor(.red.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// Shown while the browser flow is open. Without these the user is stranded:
    /// no way to stop waiting, and no way to get the link again if the browser
    /// failed to render it.
    private var waitingForBrowserRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text("Waiting for you to approve access in your browser")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            Text("Nothing happening, or a blank page? Open the link again, or copy it into a private window.")
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                Button { oauth.reopenAuthURL() } label: {
                    Text("Open again")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.gray.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(PlainHandCursorButtonStyle())

                Button {
                    oauth.copyAuthURLToClipboard()
                    linkCopied = true
                } label: {
                    Text(linkCopied ? "Copied" : "Copy link")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(linkCopied ? .green : .primary)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.gray.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(PlainHandCursorButtonStyle())

                Spacer()

                Button {
                    oauth.cancelOAuthFlow()
                    linkCopied = false
                } label: {
                    Text("Cancel")
                        .font(.system(size: 11))
                        .foregroundColor(.red.opacity(0.8))
                }
                .buttonStyle(PlainHandCursorButtonStyle())
            }
        }
    }

    private var preferencesCard: some View {
        card(title: "PREFERENCES") {
            toggleRow(
                "Launch at login",
                subtitle: "Start Orbit automatically so tracking never has gaps.",
                isOn: Binding(
                    get: { store.launchAtLoginEnabled },
                    set: { store.updateSettings(launchAtLogin: $0) }
                )
            )

            Divider().opacity(0.15)

            toggleRow(
                "Show Claude service status",
                subtitle: "Surface outages and incidents from status.claude.com.",
                isOn: Binding(
                    get: { store.settings.claudeStatusEnabled != false },
                    set: { store.updateSettings(claudeStatusEnabled: $0) }
                )
            )

            Divider().opacity(0.15)

            toggleRow(
                "Use local timezone",
                subtitle: "Off shows dates in UTC, which matches how Claude reports resets.",
                isOn: Binding(
                    get: { store.settings.useLocalTimezone != false },
                    set: { store.updateSettings(useLocalTimezone: $0) }
                )
            )
        }
    }

    private var aboutCard: some View {
        card(title: "ABOUT") {
            HStack {
                Text("Version")
                    .font(.system(size: 12))
                Spacer()
                Text(appVersion)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            }

            HStack {
                Text(updateChecker.updateAvailable
                     ? "Version \(updateChecker.latestVersion ?? "") is available"
                     : "You are up to date")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Spacer()
                Button {
                    updateChecker.checkForUpdates(force: true)
                } label: {
                    Text("Check for updates")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(PlainHandCursorButtonStyle())
            }

            Text("Usage history is stored on this Mac only. Nothing is uploaded.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "\(v) (\(b))"
    }

    // MARK: - Notifications Tab

    private var notificationsTabContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if notifService.authorizationStatus == .notDetermined {
                enableAlertsBanner
            } else if notifService.authorizationStatus == .denied {
                permissionBanner
            }

            card(title: "USAGE ALERTS") {
                Text("Get told when your Claude usage reaches a level you care about. If a level is missed between checks, only the highest one you crossed will alert you.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(visibleMeters, id: \.rawValue) { meter in
                    quotaNotifCard(meter: meter)
                }

                testNotificationRow
            }

            setupTipsCard
        }
    }

    /// macOS settings that silently degrade alerts. Worth stating plainly:
    /// each one makes the alert useless in a different way, and none of them
    /// are obvious from inside the app.
    private var setupTipsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("IF ALERTS LOOK WRONG")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.secondary)
                .tracking(0.6)

            tipRow("Set \"Show previews\" to Always",
                   "Otherwise the alert arrives with the text hidden, so you cannot see how much you have left.")
            tipRow("Turn off \"Summarise notifications\"",
                   "Apple Intelligence rewrites alerts and can garble the percentage.")
            tipRow("Allow Orbit in your Focus modes",
                   "Alerts are marked time-sensitive so they should break through, but a Focus set to silence everything will still hide them.")

            Button {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings") {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                Text("Open Notifications settings")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(PlainHandCursorButtonStyle())
            .padding(.top, 2)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
    }

    private func tipRow(_ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "circle.fill")
                .font(.system(size: 4))
                .foregroundColor(.secondary.opacity(0.5))
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 11, weight: .medium))
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var enableAlertsBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "bell.badge")
                .font(.system(size: 14))
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text("Turn on alerts")
                    .font(.system(size: 12, weight: .semibold))
                Text("Get a heads-up before you run out of Claude usage.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            Button {
                notifService.requestAuthorization()
            } label: {
                Text("Allow")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(PlainHandCursorButtonStyle())
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    private var permissionBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "bell.slash.fill")
                .font(.system(size: 14))
                .foregroundColor(.orange.opacity(0.8))

            VStack(alignment: .leading, spacing: 2) {
                Text("Notifications are turned off")
                    .font(.system(size: 12, weight: .semibold))
                Text("macOS is blocking alerts from Orbit, so usage warnings will not reach you.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            Button {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings") {
                    NSWorkspace.shared.open(url)
                }
            } label: {
                Text("Open Settings")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Color.orange.opacity(0.8), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(PlainHandCursorButtonStyle())
        }
        .padding(12)
        .background(Color.orange.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    private func refreshNotifPermission() {
        notifService.refreshAuthorizationStatus()
    }

    // MARK: - Visible Meters

    /// Anthropic stopped returning the Sonnet-specific weekly meter on
    /// 30 June 2026. Hide it unless the API is actually sending it, rather than
    /// showing thresholds that can never fire.
    private var visibleMeters: [QuotaNotificationService.Meter] {
        QuotaNotificationService.Meter.allCases.filter { meter in
            meter != .weeklySonnet || notifService.sonnetMeterAvailable
        }
    }

    // MARK: - Quota Threshold Card

    private func quotaNotifCard(meter: QuotaNotificationService.Meter) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(meter.rawValue)
                .font(.system(size: 12, weight: .medium))

            HStack(spacing: 6) {
                ForEach(QuotaNotificationService.availableThresholds, id: \.self) { threshold in
                    let enabled = notifService.isEnabled(meter: meter, threshold: threshold)
                    Button {
                        notifService.toggleThreshold(meter: meter, threshold: threshold)
                    } label: {
                        Text("\(threshold)%")
                            .font(.system(size: 11, weight: enabled ? .semibold : .regular))
                            .foregroundColor(enabled ? .white : .gray.opacity(0.6))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(
                                enabled ? thresholdColor(threshold) : Color.gray.opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                    }
                    .buttonStyle(PlainHandCursorButtonStyle())
                }
            }

            Text(enabledSummary(meter: meter))
                .font(.system(size: 10)).foregroundColor(.secondary)
        }
        .padding(10)
        .background(Color.gray.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
    }

    private func thresholdColor(_ threshold: Int) -> Color {
        switch threshold {
        case 50: return .blue.opacity(0.6)
        case 70: return .yellow.opacity(0.7)
        case 80: return .orange.opacity(0.7)
        case 90: return .red.opacity(0.6)
        case 100: return .red.opacity(0.8)
        default: return .gray
        }
    }

    private func enabledSummary(meter: QuotaNotificationService.Meter) -> String {
        let enabled = QuotaNotificationService.availableThresholds.filter {
            notifService.isEnabled(meter: meter, threshold: $0)
        }
        if enabled.isEmpty { return "No alerts for this meter." }
        return "Alert at " + enabled.map { "\($0)%" }.joined(separator: ", ")
    }

    // MARK: - Test Notification

    private var testNotificationRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Check alerts are working")
                    .font(.system(size: 12, weight: .medium))
                Text(testStatusText)
                    .font(.system(size: 10))
                    .foregroundColor(testStatusColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Button {
                notifService.sendTestNotification()
            } label: {
                Text("Send test")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.8), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(PlainHandCursorButtonStyle())
        }
        .padding(10)
        .background(Color.gray.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
    }

    private var testStatusText: String {
        switch notifService.testResult {
        case .none: return "Send yourself a test alert to confirm they reach your screen."
        case .sending: return "Sending…"
        case .delivered: return "Sent. If no banner appeared, a Focus mode is most likely hiding it — allow Orbit in that Focus, or check Notifications settings."
        case .displayDisabled: return "Alerts reach your Mac but are set not to show. Turn on banners for Orbit in Notifications settings."
        case .notAuthorised(let status): return "Blocked — permission is \(status). Open Notifications settings."
        case .failed(let msg): return "Failed: \(msg)"
        }
    }

    private var testStatusColor: Color {
        switch notifService.testResult {
        case .delivered: return .green
        case .notAuthorised, .failed, .displayDisabled: return .red
        default: return .secondary
        }
    }

    // MARK: - Building Blocks

    @ViewBuilder
    private func card<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(.secondary)
                .tracking(0.6)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
    }

    private func toggleRow(_ label: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label).font(.system(size: 12, weight: .medium))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}
