import Foundation
import Combine
import AppKit

// MARK: - Update Checker
//
// Checks for new app versions by fetching a simple JSON endpoint.
// No third-party dependencies — just a version comparison and a
// dismissible banner linking to the download page.
//
// Endpoint returns: { "version": "1.1", "url": "https://orbitmoney.io/download", "notes": "Bug fixes" }
// App compares against CFBundleShortVersionString. If newer, shows banner.

@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    // MARK: - Published State

    @Published var updateAvailable: Bool = false
    @Published var latestVersion: String?
    @Published var downloadURL: String?
    @Published var releaseNotes: String?

    // MARK: - Config

    /// Update feed for this app.
    ///
    /// Deliberately empty. The previous value pointed at the paid API monitor's
    /// Railway test server; a free, locally-scoped app must not call that
    /// infrastructure. Until a real feed is published, no update request is made
    /// and the app performs no network calls beyond Anthropic's own endpoints.
    ///
    /// TODO: set this to the published update endpoint before release.
    private let checkURL = ""

    private let dismissedKey = "orbit.update.dismissedVersion"
    private let checkInterval: TimeInterval = 6 * 3600  // Check every 6 hours
    private var lastChecked: Date?

    // MARK: - Current Version

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    // MARK: - Init

    private init() {}

    // MARK: - Check

    func checkForUpdates(force: Bool = false) {
        // No feed configured — stay silent rather than calling anything.
        guard !checkURL.isEmpty else { return }

        // Don't check more than once per interval unless forced
        if !force, let last = lastChecked, Date().timeIntervalSince(last) < checkInterval {
            return
        }

        Task {
            await fetchUpdate()
        }
    }

    private func fetchUpdate() async {
        guard let url = URL(string: checkURL) else { return }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

            guard let serverVersion = json["version"] as? String else { return }
            let serverURL = json["url"] as? String ?? "https://orbitmoney.io"
            let notes = json["notes"] as? String

            lastChecked = Date()

            // Compare versions
            if isNewer(serverVersion, than: currentVersion) {
                // Check if user already dismissed this version
                let dismissed = UserDefaults.standard.string(forKey: dismissedKey)
                if dismissed == serverVersion {
                    updateAvailable = false
                    return
                }

                latestVersion = serverVersion
                downloadURL = serverURL
                releaseNotes = notes
                updateAvailable = true
                print("🔄 Update available: v\(serverVersion) (current: v\(currentVersion))")
            } else {
                updateAvailable = false
            }
        } catch {
            // Silent fail — update checks should never block or annoy
            print("🔄 Update check failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Dismiss

    func dismissUpdate() {
        if let version = latestVersion {
            UserDefaults.standard.set(version, forKey: dismissedKey)
        }
        updateAvailable = false
    }

    // MARK: - Version Comparison

    /// Returns true if `a` is newer than `b` using semantic versioning.
    /// "1.1" > "1.0", "1.0.1" > "1.0", "2.0" > "1.9"
    private func isNewer(_ a: String, than b: String) -> Bool {
        let aParts = a.split(separator: ".").compactMap { Int($0) }
        let bParts = b.split(separator: ".").compactMap { Int($0) }

        let maxLen = max(aParts.count, bParts.count)
        for i in 0..<maxLen {
            let aVal = i < aParts.count ? aParts[i] : 0
            let bVal = i < bParts.count ? bParts[i] : 0
            if aVal > bVal { return true }
            if aVal < bVal { return false }
        }
        return false // Equal
    }
}
