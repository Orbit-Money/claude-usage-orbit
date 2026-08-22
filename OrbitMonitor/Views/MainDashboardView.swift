import SwiftUI
import AppKit

// MARK: - Hand Cursor Modifier + Button Style

extension View {
    func handCursor() -> some View {
        self.onHover { inside in
            if inside { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        }
    }
}

struct PlainHandCursorButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        PlainHandCursorBody(configuration: configuration)
    }
}

/// Separate view so @State works reliably (ButtonStyle structs get recreated)
private struct PlainHandCursorBody: View {
    let configuration: ButtonStyleConfiguration
    @State private var isHovering = false

    var body: some View {
        configuration.label
            .brightness(isHovering ? -0.05 : 0)
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isHovering ? Color.primary.opacity(0.04) : Color.clear)
                    .padding(-2)
            )
            .onHover { hovering in
                isHovering = hovering
                if hovering { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
            }
            .animation(.easeInOut(duration: 0.12), value: isHovering)
    }
}

struct HoverableButton<Content: View>: View {
    let action: () -> Void
    @ViewBuilder let content: () -> Content
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            content()
                .foregroundColor(hovering ? Color.primary.opacity(0.7) : .gray)
                .background(
                    hovering ? Color.gray.opacity(0.15) : Color.gray.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 6)
                )
        }
        .buttonStyle(PlainHandCursorButtonStyle())
        .onHover { hovering = $0 }
    }
}

// MARK: - Main Dashboard View

struct MainDashboardView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject private var quotaService = ClaudeQuotaService.shared
    @ObservedObject private var statusService = ClaudeStatusService.shared
    @ObservedObject private var oauth = ClaudeOAuthService.shared
    @ObservedObject private var updateChecker = UpdateChecker.shared

    @State private var currentView: ViewMode = .dashboard

    enum ViewMode { case dashboard, history, settings }

    var body: some View {
        ZStack {
            Color(nsColor: NSColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1))
                .ignoresSafeArea()

            VStack(spacing: 0) {
                headerBar
                Divider().opacity(0.2)

                switch currentView {
                case .dashboard: dashboardContent
                case .history: StatsView(onBack: { currentView = .dashboard })
                case .settings: SettingsView(onBack: { currentView = .dashboard })
                }
            }
            .onTapGesture {
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image("claude-logo")
                .resizable().aspectRatio(contentMode: .fit)
                .frame(width: 18, height: 18)

            Text("Claude usage")
                .font(.system(size: 15, weight: .semibold))

            Spacer()

            if currentView == .dashboard {
                headerButton("History") { currentView = .history }
                headerButton("Settings") { currentView = .settings }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func headerButton(_ label: String, action: @escaping () -> Void) -> some View {
        HoverableButton(action: action) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 10).padding(.vertical, 5)
        }
    }

    // MARK: - Dashboard

    private var dashboardContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if updateChecker.updateAvailable { updateBanner }

                if oauth.isAuthenticated {
                    ClaudeQuotaCardView(quotaService: quotaService)

                    if store.settings.claudeStatusEnabled != false {
                        ClaudeStatusCardView(statusService: statusService)
                    }
                } else {
                    connectPrompt
                }
            }
            .padding(16)
            .frame(maxWidth: 620).frame(maxWidth: .infinity)
        }
    }

    // MARK: - Connect Prompt

    private var connectPrompt: some View {
        VStack(spacing: 12) {
            Image(systemName: "gauge.with.dots.needle.33percent")
                .font(.system(size: 30))
                .foregroundColor(.secondary.opacity(0.5))

            Text("Connect your Claude account")
                .font(.system(size: 14, weight: .semibold))

            Text("Orbit reads your Claude Code usage so you can see how much of your session and weekly limits you have left, and get a heads-up before you run out.")
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 340)

            Button {
                currentView = .settings
            } label: {
                Text("Get started")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.white)
                    .padding(.horizontal, 18).padding(.vertical, 8)
                    .background(Color(hex: "D97757"), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(PlainHandCursorButtonStyle())
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    // MARK: - Update Banner

    private var updateBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 14))
                .foregroundColor(.blue.opacity(0.7))

            VStack(alignment: .leading, spacing: 2) {
                Text("Version \(updateChecker.latestVersion ?? "") is available")
                    .font(.system(size: 12, weight: .semibold))
                if let notes = updateChecker.releaseNotes, !notes.isEmpty {
                    Text(notes)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 4)

            if let urlString = updateChecker.downloadURL, let url = URL(string: urlString) {
                Button {
                    NSWorkspace.shared.open(url)
                } label: {
                    Text("Update")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color.blue.opacity(0.7), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(PlainHandCursorButtonStyle())
            }

            Button {
                updateChecker.dismissUpdate()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(PlainHandCursorButtonStyle())
        }
        .padding(12)
        .background(Color.blue.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}
