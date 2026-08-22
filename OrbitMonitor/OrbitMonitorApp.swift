import SwiftUI
import AppKit
import Combine
import ServiceManagement
import UserNotifications
import os

// Shared store — single instance for menu bar + window
let sharedStore = AppStore()

@main
struct OrbitMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Window("Orbit", id: "main") {
            MainDashboardView()
                .environmentObject(sharedStore)
                .frame(minWidth: 460, minHeight: 460)
                .preferredColorScheme(.light)
        }
        .defaultSize(width: 620, height: 720)
        .windowStyle(.hiddenTitleBar)
    }
}

// MARK: - App Delegate

class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    static let log = Logger(subsystem: "io.orbitmoney.OrbitMonitorClaude", category: "app")
    static var shared: AppDelegate?

    private var statusItem: NSStatusItem?
    private var panel: NSPanel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self

        // Initialise quota notifications (observes ClaudeQuotaService updates)
        _ = QuotaNotificationService.shared

        // Show notifications even when the app is frontmost — menu bar apps are
        // always "running", so without this macOS suppresses them.
        UNUserNotificationCenter.current().delegate = self

        setUpStatusItem()
        setUpPanel()

        // Close panel when clicking outside
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.closePanel()
        }

        // Claude service status
        if sharedStore.settings.claudeStatusEnabled != false {
            ClaudeStatusService.shared.startPolling()
        }

        // Claude Code quota polling
        if sharedStore.settings.claudeQuotaEnabled != false {
            DispatchQueue.main.async {
                ClaudeOAuthService.shared.initialise()
                // Always: this migrates history from a previous Orbit install and
                // loads the cached snapshot, so charts are populated before the
                // user has connected rather than only afterwards.
                ClaudeQuotaService.shared.checkAvailability()
                if ClaudeOAuthService.shared.isAuthenticated {
                    ClaudeQuotaService.shared.startPolling()
                }
            }
        }

        enableLaunchAtLoginOnFirstRun()

        UpdateChecker.shared.checkForUpdates()

        Self.log.notice("Orbit running in menu bar")
    }

    /// Launch at login is on by default: usage tracking has gaps if the app is
    /// not running, and the app is a menu bar item that costs nothing to leave
    /// on. Applied once, so turning it off in Settings sticks.
    private func enableLaunchAtLoginOnFirstRun() {
        let key = "orbit.claude.launchAtLoginDefaulted"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)

        guard SMAppService.mainApp.status != .enabled else { return }
        do {
            try SMAppService.mainApp.register()
            Self.log.notice("Enabled launch at login by default")
        } catch {
            Self.log.error("Could not enable launch at login: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem?.autosaveName = "OrbitClaudeMenuBar"

        if let button = statusItem?.button {
            let image = NSImage(named: "MenuBarIcon")
                ?? NSImage(systemSymbolName: "circle.circle.fill", accessibilityDescription: "Orbit")
            image?.isTemplate = true
            button.image = image
            button.action = #selector(menuBarClicked)
            button.target = self
        }
    }

    private func setUpPanel() {
        // Floating panel rather than a popover — works over fullscreen apps
        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 400),
            styleMask: [.nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        p.isFloatingPanel = true
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isMovableByWindowBackground = false
        p.isReleasedWhenClosed = false

        p.contentView = NSHostingView(rootView:
            MenuBarPopover(store: sharedStore)
                .background(VisualEffectBackground(material: .popover, blendingMode: .behindWindow))
                .clipShape(RoundedRectangle(cornerRadius: 12))
        )
        panel = p
    }

    @objc private func menuBarClicked() {
        guard let panel = panel, let button = statusItem?.button else { return }
        if panel.isVisible {
            closePanel()
        } else {
            if let buttonWindow = button.window {
                let buttonFrame = button.convert(button.bounds, to: nil)
                let screenFrame = buttonWindow.convertToScreen(buttonFrame)
                let panelSize = panel.frame.size
                let x = screenFrame.midX - panelSize.width / 2
                let y = screenFrame.minY - panelSize.height - 4
                panel.setFrameOrigin(NSPoint(x: x, y: y))
            }
            panel.orderFrontRegardless()
            ClaudeQuotaService.shared.enterForeground()
        }
    }

    private func closePanel() {
        panel?.orderOut(nil)
        ClaudeQuotaService.shared.enterBackground()
    }

    func openMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let mainWindow = NSApp.windows.first(where: {
            $0.title.contains("Orbit") && $0.className != "NSStatusBarWindow" && !($0 is NSPanel)
        }) {
            mainWindow.makeKeyAndOrderFront(nil)
        }
        closePanel()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false  // Keep tracking in the background
    }

    // MARK: - Notification Delegate

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

// MARK: - Menu Bar Popover

struct MenuBarPopover: View {
    @ObservedObject var store: AppStore
    @ObservedObject private var quotaService = ClaudeQuotaService.shared
    @ObservedObject private var statusService = ClaudeStatusService.shared
    @ObservedObject private var oauth = ClaudeOAuthService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            if oauth.isAuthenticated {
                ClaudeQuotaPopoverRow(quotaService: quotaService)

                if store.settings.claudeStatusEnabled != false && statusService.hasActiveIncident {
                    ClaudeStatusPopoverRow(statusService: statusService)
                }
            } else {
                Text("Connect your Claude account to start tracking usage.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
            }

            Divider().opacity(0.2)
            footer
        }
        .padding(14)
        .frame(width: 340)
    }

    private var header: some View {
        HStack(spacing: 7) {
            Image("claude-logo")
                .resizable().aspectRatio(contentMode: .fit)
                .frame(width: 15, height: 15)
            Text("Claude usage")
                .font(.system(size: 12, weight: .semibold))
            Spacer()
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button {
                AppDelegate.shared?.openMainWindow()
            } label: {
                Text("Open Orbit")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(PlainHandCursorButtonStyle())

            Spacer()

            Button {
                NSApp.terminate(nil)
            } label: {
                Text("Quit")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(PlainHandCursorButtonStyle())
        }
    }
}

// MARK: - Extensions

extension Date {
    var relativeString: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: self, relativeTo: Date())
    }
}

extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        self.init(
            red: Double((int >> 16) & 0xFF) / 255,
            green: Double((int >> 8) & 0xFF) / 255,
            blue: Double(int & 0xFF) / 255
        )
    }
}

// MARK: - Visual Effect Background (for panel)

struct VisualEffectBackground: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}
