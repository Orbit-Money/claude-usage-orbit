import Foundation
import Combine
import ServiceManagement
import os

/// Application state. In this build that is settings only — quota data lives in
/// ClaudeQuotaService, which owns its own cache and history on disk.
@MainActor
final class AppStore: ObservableObject {
    nonisolated static let log = Logger(subsystem: "io.orbitmoney.OrbitMonitorClaude", category: "store")

    @Published private(set) var settings: AppSettings = .default

    private let storeDir: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".orbit-claude")
    }()
    private var settingsURL: URL { storeDir.appendingPathComponent("settings.json") }

    init() {
        loadSettings()
    }

    // MARK: - Persistence

    private func loadSettings() {
        guard let data = try? Data(contentsOf: settingsURL) else { return }
        do {
            settings = try JSONDecoder().decode(AppSettings.self, from: data)
        } catch {
            // A settings file we cannot read is replaced rather than fatal —
            // losing preferences is recoverable, refusing to launch is not.
            Self.log.error("Could not decode settings, using defaults: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func saveSettings() {
        do {
            try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(settings)
            try data.write(to: settingsURL, options: .atomic)
        } catch {
            Self.log.error("Could not save settings: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Updates

    func updateSettings(
        claudeQuotaEnabled: Bool? = nil,
        menuBarTipDismissed: Bool? = nil,
        useLocalTimezone: Bool? = nil,
        claudeStatusEnabled: Bool? = nil,
        launchAtLogin: Bool? = nil
    ) {
        if let v = claudeQuotaEnabled { settings.claudeQuotaEnabled = v }
        if let v = menuBarTipDismissed { settings.menuBarTipDismissed = v }
        if let v = useLocalTimezone { settings.useLocalTimezone = v }
        if let v = claudeStatusEnabled { settings.claudeStatusEnabled = v }
        if let v = launchAtLogin {
            settings.launchAtLogin = v
            applyLaunchAtLogin(v)
        }
        saveSettings()
    }

    // MARK: - Launch at Login

    var launchAtLoginEnabled: Bool { SMAppService.mainApp.status == .enabled }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            Self.log.error("Launch at login change failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}
