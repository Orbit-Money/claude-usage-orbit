import Foundation
import SwiftUI
import Combine
#if canImport(Sparkle)
import Sparkle
#endif

/// Sparkle auto-update integration.
/// Handles ed25519-signed updates via appcast.xml.
/// Falls back gracefully if Sparkle framework is not linked.
@MainActor
final class SparkleUpdater: ObservableObject {
    static let shared = SparkleUpdater()

    @Published var canCheckForUpdates = false

    #if canImport(Sparkle)
    private var updaterController: SPUStandardUpdaterController?

    private init() {
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )

        if let updater = updaterController?.updater {
            updater.updateCheckInterval = 4 * 3600  // Check every 4 hours
            updater.publisher(for: \.canCheckForUpdates)
                .assign(to: &$canCheckForUpdates)
        }
    }

    func checkForUpdates() {
        updaterController?.checkForUpdates(nil)
    }

    /// Allow Sparkle to check automatically in background
    var automaticallyChecksForUpdates: Bool {
        get { updaterController?.updater.automaticallyChecksForUpdates ?? true }
        set { updaterController?.updater.automaticallyChecksForUpdates = newValue }
    }

    /// Update check interval (default 24h)
    var updateCheckInterval: TimeInterval {
        get { updaterController?.updater.updateCheckInterval ?? 86400 }
        set { updaterController?.updater.updateCheckInterval = newValue }
    }
    #else
    private init() {}
    func checkForUpdates() {}
    var automaticallyChecksForUpdates: Bool {
        get { false }
        set {}
    }
    var updateCheckInterval: TimeInterval {
        get { 0 }
        set {}
    }
    #endif
}
