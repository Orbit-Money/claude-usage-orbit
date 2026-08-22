import Foundation

// MARK: - Settings

/// User preferences. Deliberately small — this build tracks Claude Code usage
/// only, so there is no currency, tax, or provider configuration.
struct AppSettings: Codable {
    /// Show Claude Code quota tracking. Off means the app idles in the menu bar.
    var claudeQuotaEnabled: Bool?
    /// Whether the user has dismissed the menu bar position tip.
    var menuBarTipDismissed: Bool?
    /// Use local timezone for dates and charts. False uses UTC.
    var useLocalTimezone: Bool?
    /// Show Claude service status (status.claude.com) alongside quota.
    var claudeStatusEnabled: Bool?
    /// Launch the app automatically at login.
    var launchAtLogin: Bool?

    static let `default` = AppSettings(
        claudeQuotaEnabled: nil,
        menuBarTipDismissed: nil,
        useLocalTimezone: nil,
        claudeStatusEnabled: nil,
        launchAtLogin: nil
    )
}

// MARK: - Timezone

/// Timezone used for date display and daily grouping.
/// Defaults to local; the user can switch to UTC, which matches how Anthropic
/// reports quota resets.
func displayTimezone(settings: AppSettings) -> TimeZone {
    if settings.useLocalTimezone == false {
        return TimeZone(identifier: "UTC") ?? .gmt
    }
    return TimeZone.current
}
