import Foundation
import os
import Combine
import AppKit

/// Service for fetching Claude Code quota usage via the undocumented OAuth endpoint.
///
/// Two polling modes:
/// - Normal (default): 5 min background / 90 sec foreground
/// - Godmode (opt-in): 60 sec always, with token alternation fallback
///
/// Token management:
/// - Caches CLI Keychain token in memory (avoids repeated Keychain prompts)
/// - On 429: tries alternate token (OAuth ↔ CLI) if both are connected
/// - User-Agent matches Claude Code CLI for favorable rate limit treatment
///
/// Graceful degradation:
/// - 429 → backs off, keeps showing cached data
/// - Token expired → attempts refresh
/// - No token → reports unavailable
@MainActor
final class ClaudeQuotaService: ObservableObject {
    static let shared = ClaudeQuotaService()

    nonisolated static let log = Logger(subsystem: "io.orbitmoney.OrbitMonitorClaude", category: "quota")

    // MARK: - Published State

    @Published var currentQuota: ClaudeQuotaSnapshot?
    @Published var isAvailable: Bool = false
    @Published var lastError: String?
    @Published var history: [QuotaHistoryEntry] = []
    @Published var godmodeEnabled: Bool = false {
        didSet {
            guard oldValue != godmodeEnabled else { return }
            if isPolling { restartPolling() }
            print("⚡ Claude quota: \(godmodeEnabled ? "godmode ON (60s)" : "godmode OFF (normal)")")
        }
    }

    // MARK: - Polling Configuration

    private var pollTimer: Timer?
    private var isPolling: Bool = false
    private var isForeground: Bool = false

    // Normal mode intervals
    private let normalBackground: TimeInterval = 300       // 5 minutes
    private let normalForeground: TimeInterval = 90        // 90 seconds

    // Godmode interval
    private let godmodeInterval: TimeInterval = 60         // 60 seconds always

    // Rate limit backoff
    private let rateLimitPause: TimeInterval = 1200        // 20 minutes
    private let rateLimitLongPause: TimeInterval = 1800    // 30 minutes
    private var isRateLimited: Bool = false
    private var consecutiveRateLimits: Int = 0

    // MARK: - Token Cache

    /// Cached CLI token from Keychain — avoids repeated Keychain access prompts
    private var cachedCLIToken: String?
    private var cliTokenLastChecked: Date?
    private let cliTokenCacheInterval: TimeInterval = 300  // Re-check Keychain every 5 minutes

    // MARK: - File Paths

    private let cacheDir: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".orbit-claude")
    }()
    private var cacheURL: URL { cacheDir.appendingPathComponent("claude-quota-cache.json") }
    private var historyURL: URL { cacheDir.appendingPathComponent("claude-quota-history.json") }

    private let maxHistoryEntries = 336 * 7  // ~7 weeks of half-hourly data
    private let historySnapshotInterval: TimeInterval = 1800  // 30 minutes

    private init() {}

    // MARK: - Availability

    func checkAvailability() {
        migrateLegacyDataIfNeeded()
        loadCache()
        loadHistory()
        isAvailable = ClaudeOAuthService.shared.isAuthenticated
    }

    // MARK: - Legacy Data Migration

    /// Copies quota cache and history from the original OrbitMonitor's `~/.orbit`
    /// directory on first launch, so existing users keep their recorded history.
    ///
    /// Copies rather than moves: the original app may still be installed and
    /// running, and both must not share files. Runs once.
    private func migrateLegacyDataIfNeeded() {
        let flag = "orbit.claude.migratedLegacyHistory"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }

        let fm = FileManager.default
        let legacyDir = fm.homeDirectoryForCurrentUser.appendingPathComponent(".orbit")

        // Nothing to migrate is a normal, successful outcome for new users.
        guard fm.fileExists(atPath: legacyDir.path) else {
            UserDefaults.standard.set(true, forKey: flag)
            return
        }

        do {
            try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            for name in ["claude-quota-history.json", "claude-quota-cache.json"] {
                let src = legacyDir.appendingPathComponent(name)
                let dst = cacheDir.appendingPathComponent(name)
                guard fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) else { continue }
                try fm.copyItem(at: src, to: dst)
                Self.log.notice("Migrated \(name, privacy: .public) from legacy ~/.orbit")
            }
            UserDefaults.standard.set(true, forKey: flag)
        } catch {
            // Leave the flag unset so migration retries next launch.
            Self.log.error("Legacy migration failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Current Interval

    private var currentInterval: TimeInterval {
        if godmodeEnabled { return godmodeInterval }
        return isForeground ? normalForeground : normalBackground
    }

    // MARK: - Foreground / Background

    func enterForeground() {
        guard ClaudeOAuthService.shared.isAuthenticated else { return }
        guard !isForeground else { return }
        isForeground = true

        if !isRateLimited && !godmodeEnabled {
            Task { await fetchQuota() }
            scheduleTimer(interval: normalForeground)
        }
    }

    func enterBackground() {
        guard isForeground else { return }
        isForeground = false

        if !isRateLimited && !godmodeEnabled {
            scheduleTimer(interval: normalBackground)
        }
    }

    // MARK: - Polling Lifecycle

    func startPolling() {
        guard ClaudeOAuthService.shared.isAuthenticated else { return }
        isAvailable = true
        stopPolling()

        isRateLimited = false
        consecutiveRateLimits = 0
        isPolling = true

        // Cache CLI token on start (single Keychain prompt)
        refreshCLITokenCache()

        Task { await fetchQuota() }
        scheduleTimer(interval: currentInterval)
        print("⚡ Claude quota polling started (\(godmodeEnabled ? "godmode: 60s" : "normal: \(Int(currentInterval))s"))")
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
        isPolling = false
    }

    private func restartPolling() {
        if isPolling { startPolling() }
    }

    private func scheduleTimer(interval: TimeInterval) {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.fetchQuota()
            }
        }
    }

    // MARK: - Token Management

    /// Get the cached CLI token, refreshing from Keychain if stale
    private func getCLITokenCached() -> String? {
        if let lastCheck = cliTokenLastChecked,
           Date().timeIntervalSince(lastCheck) < cliTokenCacheInterval,
           cachedCLIToken != nil {
            return cachedCLIToken
        }
        refreshCLITokenCache()
        return cachedCLIToken
    }

    private func refreshCLITokenCache() {
        cachedCLIToken = ClaudeOAuthService.shared.getCLIToken()
        cliTokenLastChecked = Date()
        if cachedCLIToken != nil {
            print("⚡ CLI token cached from Keychain")
        }
    }

    // MARK: - Fetch Quota

    /// Track consecutive primary token failures to skip wasteful 401 calls
    private var primaryFailCount: Int = 0

    func fetchQuota() async {
        let primaryToken = await ClaudeOAuthService.shared.getAccessToken()
        let cliToken = getCLITokenCached()

        guard let firstToken = primaryToken ?? cliToken else {
            if isAvailable {
                lastError = "Not signed in — connect in Settings"
                isAvailable = false
            }
            return
        }

        isAvailable = true

        let hasBothTokens = primaryToken != nil && cliToken != nil && primaryToken != cliToken

        // If primary has failed 3+ times in a row, skip straight to CLI to avoid wasting calls
        if primaryFailCount >= 3 && hasBothTokens {
            let altResult = await callUsageEndpoint(token: cliToken!)
            switch altResult {
            case .success(let snapshot):
                handleSuccess(snapshot)
            case .rateLimited:
                handleRateLimit()
            case .error(let msg):
                lastError = msg
            }
            // Periodically retry primary (every 30 polls) to check if token was refreshed
            primaryFailCount += 1
            if primaryFailCount >= 30 { primaryFailCount = 0 }
            return
        }

        // Try primary token
        let result = await callUsageEndpoint(token: firstToken)

        switch result {
        case .success(let snapshot):
            handleSuccess(snapshot)
            primaryFailCount = 0

        case .rateLimited:
            print("⚡ Primary token rate limited (hasBothTokens: \(hasBothTokens))")
            if hasBothTokens {
                let isOAuthPrimary = firstToken == primaryToken
                print("⚡ Trying alternate token (\(isOAuthPrimary ? "CLI" : "OAuth"))...")
                let altToken = isOAuthPrimary ? cliToken! : primaryToken!
                let altResult = await callUsageEndpoint(token: altToken)
                switch altResult {
                case .success(let snapshot):
                    print("⚡ Alternate token succeeded")
                    handleSuccess(snapshot)
                case .rateLimited:
                    print("⚡ Alternate token also rate limited — both exhausted")
                    handleRateLimit()
                case .error(let msg):
                    print("⚡ Alternate token error: \(msg)")
                    lastError = msg
                }
            } else {
                print("⚡ No alternate token available, cooling down")
                handleRateLimit()
            }

        case .error(let msg):
            if msg == "Token expired" {
                primaryFailCount += 1

                // Try to refresh the OAuth token first
                if let refreshed = await ClaudeOAuthService.shared.forceRefreshAccessToken() {
                    let retryResult = await callUsageEndpoint(token: refreshed)
                    switch retryResult {
                    case .success(let snapshot):
                        print("⚡ OAuth refreshed and succeeded")
                        handleSuccess(snapshot)
                        primaryFailCount = 0
                        return
                    case .rateLimited:
                        handleRateLimit()
                        return
                    case .error:
                        break  // Fall through to CLI
                    }
                }

                // Refresh failed — try CLI fallback
                if hasBothTokens {
                    let altToken = (firstToken == primaryToken) ? cliToken! : primaryToken!
                    let altResult = await callUsageEndpoint(token: altToken)
                    switch altResult {
                    case .success(let snapshot):
                        print("⚡ OAuth expired, CLI token succeeded")
                        handleSuccess(snapshot)
                    case .rateLimited:
                        handleRateLimit()
                    case .error(let altMsg):
                        lastError = altMsg
                    }
                } else {
                    lastError = "Session expired — sign out and back in"
                }
            } else {
                lastError = msg
            }
        }
    }

    // MARK: - API Call

    private enum FetchResult {
        case success(ClaudeQuotaSnapshot)
        case rateLimited
        case error(String)
    }

    private func callUsageEndpoint(token: String) async -> FetchResult {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("claude-code/2.0.32", forHTTPHeaderField: "User-Agent")
        request.setValue("gzip, compress, deflate, br", forHTTPHeaderField: "Accept-Encoding")
        request.timeoutInterval = 5

        do {
            let (data, response) = try await URLSession.shared.data(for: request)

            guard let http = response as? HTTPURLResponse else {
                return .error("Invalid response")
            }

            if http.statusCode == 429 { return .rateLimited }
            if http.statusCode == 401 || http.statusCode == 403 { return .error("Token expired") }
            guard http.statusCode == 200 else { return .error("HTTP \(http.statusCode)") }

            let apiResponse = try JSONDecoder().decode(ClaudeUsageAPIResponse.self, from: data)
            return .success(apiResponse.toSnapshot())

        } catch {
            let desc = error.localizedDescription
            if desc.contains("timed out") { return .error("Request timed out") }
            if desc.contains("Could not connect") || desc.contains("network") { return .error("Network error") }
            return .error("Fetch failed")
        }
    }

    // MARK: - Result Handlers

    private func handleSuccess(_ snapshot: ClaudeQuotaSnapshot) {
        currentQuota = snapshot
        lastError = nil
        saveCache(snapshot)
        maybeLogHistory(snapshot)

        if isRateLimited {
            isRateLimited = false
            consecutiveRateLimits = 0
            scheduleTimer(interval: currentInterval)
            print("⚡ Rate limit cleared, resumed \(Int(currentInterval))s polling")
        }
    }

    private func handleRateLimit() {
        consecutiveRateLimits += 1
        isRateLimited = true

        let pause = consecutiveRateLimits <= 1 ? rateLimitPause : rateLimitLongPause
        let mins = Int(pause / 60)
        lastError = "cooling_down_\(mins)"
        scheduleTimer(interval: pause)
        print("⚡ Rate limited (attempt \(consecutiveRateLimits), pausing \(mins) min)")
    }

    // MARK: - Cache

    private func saveCache(_ snapshot: ClaudeQuotaSnapshot) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: cacheURL, options: .atomic)
        }
    }

    private func loadCache() {
        guard let data = try? Data(contentsOf: cacheURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let snapshot = try? decoder.decode(ClaudeQuotaSnapshot.self, from: data),
           Date().timeIntervalSince(snapshot.timestamp) < 3600 {
            currentQuota = snapshot
        }
    }

    // MARK: - History

    private func maybeLogHistory(_ snapshot: ClaudeQuotaSnapshot) {
        if let last = history.last,
           Date().timeIntervalSince(last.timestamp) < historySnapshotInterval {
            return
        }

        let cal = Calendar.current
        let now = snapshot.timestamp
        let hour = cal.component(.hour, from: now)
        let dow = cal.component(.weekday, from: now)
        let isWeekday = dow >= 2 && dow <= 6

        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "yyyy-MM-dd"
        dateFmt.timeZone = cal.timeZone
        let dateString = dateFmt.string(from: now)

        let prevSession = history.last?.sessionPercent
        let curSession = snapshot.session?.percentUsed
        let sessionReset = (prevSession ?? 0) - (curSession ?? 0) > 20

        let isPeak = ClaudePeakHours.isPeak(localHour: hour, isWeekday: isWeekday)

        let entry = QuotaHistoryEntry(
            timestamp: snapshot.timestamp,
            sessionPercent: snapshot.session?.percentUsed,
            weekAllPercent: snapshot.weekAll?.percentUsed,
            weekSonnetPercent: snapshot.weekSonnet?.percentUsed,
            hour: hour, dayOfWeek: dow, isWeekday: isWeekday, dateString: dateString,
            sessionReset: sessionReset, isPeakHour: isPeak,
            // Normalize resetsAt to nearest 5 minutes to prevent duplicate sessions
            sessionResetsAt: {
                guard let r = snapshot.session?.resetsAt else { return nil }
                return Date(timeIntervalSince1970: floor(r.timeIntervalSince1970 / 300) * 300)
            }()
        )
        history.append(entry)
        if history.count > maxHistoryEntries {
            history = Array(history.suffix(maxHistoryEntries))
        }
        saveHistory()
    }

    private func saveHistory() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(history) {
            try? data.write(to: historyURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: historyURL.path)
        }
    }

    private func loadHistory() {
        guard let data = try? Data(contentsOf: historyURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let entries = try? decoder.decode([QuotaHistoryEntry].self, from: data) {
            history = entries
            deduplicateExistingSessions()
        }
    }


    /// One-time cleanup: merge sessions with near-identical resetsAt times
    private func deduplicateExistingSessions() {
        guard !history.isEmpty else { return }
        let before = history.count

        // Step 1: Cluster sessionResetsAt values within 5 min of each other
        var canonicalMap: [Int: Int] = [:]  // seconds → canonical seconds
        let allResets = history.compactMap { $0.sessionResetsAt.map { Int($0.timeIntervalSince1970) } }.sorted()
        var canonical: Int? = nil
        for t in allResets {
            if let c = canonical, abs(t - c) < 300 {
                canonicalMap[t] = c
            } else {
                canonical = t
                canonicalMap[t] = t
            }
        }

        // Step 2: Normalize entries using canonical map
        var didNormalize = false
        let normalized = history.map { entry -> QuotaHistoryEntry in
            guard let r = entry.sessionResetsAt else { return entry }
            let orig = Int(r.timeIntervalSince1970)
            guard let canon = canonicalMap[orig], canon != orig else { return entry }
            didNormalize = true
            return QuotaHistoryEntry(
                timestamp: entry.timestamp,
                sessionPercent: entry.sessionPercent,
                weekAllPercent: entry.weekAllPercent,
                weekSonnetPercent: entry.weekSonnetPercent,
                hour: entry.hour ?? 0, dayOfWeek: entry.dayOfWeek ?? 1,
                isWeekday: entry.isWeekday ?? true,
                dateString: entry.dateString ?? "",
                sessionReset: entry.sessionReset ?? false,
                isPeakHour: entry.isPeakHour ?? false,
                sessionResetsAt: Date(timeIntervalSince1970: Double(canon))
            )
        }

        // Step 3: Remove duplicate snapshots (same timestamp minute + same session)
        var seen = Set<String>()
        var deduped: [QuotaHistoryEntry] = []
        for entry in normalized {
            let tsMin = Int(entry.timestamp.timeIntervalSince1970 / 60)
            let sessionKey = entry.sessionResetsAt.map { "\(Int($0.timeIntervalSince1970 / 300))" } ?? "none"
            let key = "\(entry.dateString ?? "")_\(sessionKey)_\(tsMin)"
            if seen.contains(key) { continue }
            seen.insert(key)
            deduped.append(entry)
        }

        if deduped.count < before || didNormalize {
            history = deduped
            saveHistory()
            print("⚡ Deduped quota history: \(before) → \(deduped.count) entries")
        }
    }

    #if DEBUG
    /// Generate realistic mock data for UI development: 21 days with proper session windows
    private func injectMockHistory() {
        let cal = Calendar.current
        let now = Date()
        var mockEntries: [QuotaHistoryEntry] = []
        let dateFmt = DateFormatter()
        dateFmt.dateFormat = "yyyy-MM-dd"

        for daysAgo in (0...20).reversed() {
            let dayStart = cal.date(byAdding: .day, value: -daysAgo, to: cal.startOfDay(for: now))!
            let dow = cal.component(.weekday, from: dayStart)
            let isWeekday = dow >= 2 && dow <= 6
            let isWeekend = !isWeekday

            let activeStart = isWeekend ? 9 : 7
            let activeEnd = isWeekend ? 18 : 23

            var sessionPct: Double = 0
            var weekBase: Double = 20 + Double(20 - daysAgo) * 1.5
            // Session window: resetsAt moves forward in ~5h chunks
            var sessionWindowEnd = cal.date(bySettingHour: activeStart + 5, minute: 0, second: 0, of: dayStart)!

            for halfHour in 0..<48 {
                let hour = halfHour / 2
                let minute = (halfHour % 2) * 30
                guard hour >= activeStart && hour <= activeEnd else { continue }
                if daysAgo > 0 && Int.random(in: 0...3) == 0 { continue }

                let timestamp = cal.date(bySettingHour: hour, minute: minute, second: 0, of: dayStart)!
                let isPeak = ClaudePeakHours.isPeak(localHour: hour, isWeekday: isWeekday)

                // Check if we've passed the session window end → new session
                let sessionReset: Bool
                if timestamp >= sessionWindowEnd {
                    sessionPct = Double.random(in: 0...3)
                    sessionWindowEnd = timestamp.addingTimeInterval(5 * 3600) // New 5h window
                    sessionReset = true
                } else {
                    sessionReset = false
                }

                // Usage ramps up
                let ramp: Double
                if isWeekend {
                    ramp = Double.random(in: 1...4)
                } else if isPeak {
                    ramp = Double.random(in: 4...9)
                } else if hour >= 9 && hour <= 17 {
                    ramp = Double.random(in: 2...6)
                } else {
                    ramp = Double.random(in: 1...3)
                }
                sessionPct = min(100, sessionPct + ramp)
                weekBase = min(100, weekBase + Double.random(in: 0...0.3))

                let entry = QuotaHistoryEntry(
                    timestamp: timestamp,
                    sessionPercent: sessionPct,
                    weekAllPercent: weekBase,
                    weekSonnetPercent: 0,
                    hour: hour, dayOfWeek: dow, isWeekday: isWeekday,
                    dateString: dateFmt.string(from: dayStart),
                    sessionReset: sessionReset, isPeakHour: isPeak,
                    sessionResetsAt: sessionWindowEnd
                )
                mockEntries.append(entry)
            }
        }

        let realEntries = history
        history = mockEntries + realEntries
        print("⚡ Injected \(mockEntries.count) mock history entries for UI development")
    }
    #endif
}
