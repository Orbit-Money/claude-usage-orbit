import SwiftUI
import UserNotifications

// MARK: - Claude Quota Card (Dashboard)

struct ClaudeQuotaCardView: View {
    @ObservedObject var quotaService: ClaudeQuotaService
    @State private var notifStatus: UNAuthorizationStatus = .notDetermined

    var body: some View {
        if let quota = quotaService.currentQuota {
            VStack(alignment: .leading, spacing: 10) {
                // Header
                HStack(spacing: 8) {
                    Image("claude-logo")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 22, height: 22)
                    Text("Claude Code")
                        .font(.system(size: 13, weight: .semibold))

                    // Notification bell
                    notificationBell

                    Spacer()
                    // Only show errors that need user action or cooling status
                    if let error = quotaService.lastError {
                        if error.hasPrefix("cooling_down_") {
                            let mins = error.replacingOccurrences(of: "cooling_down_", with: "")
                            HStack(spacing: 3) {
                                Image(systemName: "pause.circle").font(.system(size: 8))
                                Text("Cooling down · \(mins)m").font(.system(size: 9))
                            }
                            .foregroundColor(.gray.opacity(0.45))
                        } else if error == "Token expired" {
                            // Transient — Orbit is refreshing, don't show
                            let interval = quotaService.godmodeEnabled ? 60.0 : 300.0
                            let nextUpdate = quota.timestamp.addingTimeInterval(interval)
                            if nextUpdate > Date() {
                                Text(nextUpdate, style: .relative)
                                    .font(.system(size: 9)).foregroundColor(.gray.opacity(0.35))
                            } else {
                                Text("updating...")
                                    .font(.system(size: 9)).foregroundColor(.gray.opacity(0.35))
                            }
                        } else {
                            // Actionable error — show with warning icon
                            HStack(spacing: 3) {
                                Image(systemName: "exclamationmark.triangle").font(.system(size: 8))
                                Text(error).font(.system(size: 9))
                            }
                            .foregroundColor(.orange.opacity(0.7))
                        }
                    } else {
                        let interval = quotaService.godmodeEnabled ? 60.0 : 300.0
                        let nextUpdate = quota.timestamp.addingTimeInterval(interval)
                        if nextUpdate > Date() {
                            Text(nextUpdate, style: .relative)
                                .font(.system(size: 9)).foregroundColor(.gray.opacity(0.35))
                        } else {
                            Text("updating...")
                                .font(.system(size: 9)).foregroundColor(.gray.opacity(0.35))
                        }
                    }
                }

                // Quota rows
                VStack(spacing: 7) {
                    if let session = quota.session {
                        quotaRow(label: "Session", tier: session)
                    }
                    if let week = quota.weekAll {
                        quotaRow(label: "Weekly", tier: week)
                    }
                    if let sonnet = quota.weekSonnet {
                        quotaRow(label: "Sonnet", tier: sonnet)
                    }
                }
            }
            .padding(14)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.gray.opacity(0.1), lineWidth: 1))
        }
    }

    private func quotaRow(label: String, tier: QuotaTier) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.gray.opacity(0.5))
                .frame(width: 54, alignment: .leading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3.5).fill(Color.gray.opacity(0.1))
                    RoundedRectangle(cornerRadius: 3.5).fill(barColor(for: tier.severity))
                        .frame(width: max(0, geo.size.width * min(1, tier.percentUsed / 100)))
                }
            }
            .frame(height: 8)

            Text("\(Int(tier.percentUsed))%")
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(textColor(for: tier.severity))
                .frame(width: 34, alignment: .trailing)

            if let countdown = tier.resetCountdown {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.counterclockwise").font(.system(size: 8))
                    Text(countdown).font(.system(size: 10, weight: .medium))
                }
                .foregroundColor(.gray.opacity(0.4))
                .frame(width: 60, alignment: .trailing)
            }
        }
        .frame(height: 20)
    }

    private func barColor(for severity: QuotaSeverity) -> Color {
        switch severity {
        case .normal: return Color(hex: "22C55E").opacity(0.85)
        case .warning: return .orange.opacity(0.85)
        case .critical: return .red.opacity(0.85)
        }
    }

    private func textColor(for severity: QuotaSeverity) -> Color {
        switch severity {
        case .normal: return Color(hex: "16A34A")
        case .warning: return .orange
        case .critical: return .red
        }
    }

    // MARK: - Notification Bell

    private var notificationBell: some View {
        Button {
            if notifStatus == .denied || notifStatus == .notDetermined {
                if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings") {
                    NSWorkspace.shared.open(url)
                }
            }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: notifStatus == .authorized ? "bell.fill" : "bell.slash.fill")
                    .font(.system(size: 11))
                    .foregroundColor(notifStatus == .authorized ? .gray.opacity(0.4) : .red.opacity(0.6))

                if notifStatus == .denied {
                    Circle()
                        .fill(.red)
                        .frame(width: 6, height: 6)
                        .offset(x: 2, y: 1)
                }
            }
        }
        .buttonStyle(PlainHandCursorButtonStyle())
        .help(notifStatus == .authorized ? "Notifications enabled" : "Notifications disabled — click to open Settings")
        .onAppear { checkNotificationStatus() }
    }

    private func checkNotificationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async {
                notifStatus = settings.authorizationStatus
            }
        }
    }
}

// MARK: - Claude Quota Row (Menu Bar Popover)

struct ClaudeQuotaPopoverRow: View {
    @ObservedObject var quotaService: ClaudeQuotaService
    @State private var notifStatus: UNAuthorizationStatus = .notDetermined

    var body: some View {
        if let quota = quotaService.currentQuota {
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image("claude-logo")
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 16, height: 16)
                    Text("Claude Code")
                        .font(.system(size: 11, weight: .semibold))

                    // Notification bell
                    Button {
                        if notifStatus == .denied || notifStatus == .notDetermined {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    } label: {
                        Image(systemName: notifStatus == .authorized ? "bell.fill" : "bell.slash.fill")
                            .font(.system(size: 9))
                            .foregroundColor(notifStatus == .authorized ? .gray.opacity(0.5) : .red.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                    .help(notifStatus == .authorized ? "Notifications enabled" : "Notifications disabled — click to open Settings")
                    .onAppear {
                        UNUserNotificationCenter.current().getNotificationSettings { settings in
                            DispatchQueue.main.async { notifStatus = settings.authorizationStatus }
                        }
                    }

                    Spacer()

                    // Refresh countdown
                    let interval = quotaService.godmodeEnabled ? 60.0 : 300.0
                    let nextUpdate = quota.timestamp.addingTimeInterval(interval)
                    if nextUpdate > Date() {
                        Text(nextUpdate, style: .relative)
                            .font(.system(size: 9)).foregroundStyle(.tertiary)
                    }
                }

                VStack(spacing: 5) {
                    if let session = quota.session {
                        popoverRow(label: "Session", tier: session)
                    }
                    if let week = quota.weekAll {
                        popoverRow(label: "Weekly", tier: week)
                    }
                    if let sonnet = quota.weekSonnet {
                        popoverRow(label: "Sonnet", tier: sonnet)
                    }
                }
            }
            .padding(10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func popoverRow(label: String, tier: QuotaTier) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 46, alignment: .leading)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2.5).fill(Color.white.opacity(0.08))
                    RoundedRectangle(cornerRadius: 2.5).fill(popoverBarColor(for: tier.severity))
                        .frame(width: max(0, geo.size.width * min(1, tier.percentUsed / 100)))
                }
            }
            .frame(height: 6)

            Text("\(Int(tier.percentUsed))%")
                .font(.system(size: 10, weight: .semibold))
                .foregroundColor(popoverTextColor(for: tier.severity))
                .frame(width: 34, alignment: .trailing)

            if let countdown = tier.resetCountdown {
                HStack(spacing: 2) {
                    Image(systemName: "arrow.counterclockwise").font(.system(size: 7))
                    Text(countdown).font(.system(size: 9, weight: .medium))
                }
                .foregroundStyle(.tertiary)
                .frame(width: 52, alignment: .trailing)
            }
        }
        .frame(height: 16)
    }

    private func popoverBarColor(for severity: QuotaSeverity) -> Color {
        switch severity {
        case .normal: return Color(hex: "4ADE80")
        case .warning: return .orange
        case .critical: return .red
        }
    }

    private func popoverTextColor(for severity: QuotaSeverity) -> Color {
        switch severity {
        case .normal: return Color(hex: "4ADE80")
        case .warning: return .orange
        case .critical: return .red
        }
    }
}
