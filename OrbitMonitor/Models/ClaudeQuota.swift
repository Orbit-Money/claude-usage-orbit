import Foundation

// MARK: - Claude Code Quota Data

struct ClaudeQuotaSnapshot: Codable {
    let timestamp: Date
    let session: QuotaTier?
    let weekAll: QuotaTier?
    let weekSonnet: QuotaTier?
}

struct QuotaTier: Codable {
    let percentUsed: Double
    let resetsAt: Date?

    var percentRemaining: Double { max(0, 100 - percentUsed) }

    var resetsIn: TimeInterval? {
        guard let r = resetsAt else { return nil }
        return r.timeIntervalSince(Date())
    }

    var resetCountdown: String? {
        guard let secs = resetsIn, secs > 0 else { return nil }
        let h = Int(secs) / 3600
        let m = (Int(secs) % 3600) / 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m)m" }
        return "<1m"
    }

    var severity: QuotaSeverity {
        if percentUsed < 50 { return .normal }
        if percentUsed < 80 { return .warning }
        return .critical
    }
}

enum QuotaSeverity: Codable {
    case normal, warning, critical
}

// MARK: - History Snapshot (enhanced)

struct QuotaHistoryEntry: Codable {
    let timestamp: Date
    let sessionPercent: Double?
    let weekAllPercent: Double?
    let weekSonnetPercent: Double?
    let hour: Int?
    let dayOfWeek: Int?
    let isWeekday: Bool?
    let dateString: String?
    let sessionReset: Bool?
    let isPeakHour: Bool?
    let sessionResetsAt: Date?  // When the current 5h session window ends — groups entries into sessions

    init(timestamp: Date, sessionPercent: Double?, weekAllPercent: Double?, weekSonnetPercent: Double?) {
        self.timestamp = timestamp
        self.sessionPercent = sessionPercent
        self.weekAllPercent = weekAllPercent
        self.weekSonnetPercent = weekSonnetPercent
        self.hour = nil; self.dayOfWeek = nil; self.isWeekday = nil
        self.dateString = nil; self.sessionReset = nil; self.isPeakHour = nil
        self.sessionResetsAt = nil
    }

    init(timestamp: Date, sessionPercent: Double?, weekAllPercent: Double?, weekSonnetPercent: Double?,
         hour: Int, dayOfWeek: Int, isWeekday: Bool, dateString: String,
         sessionReset: Bool, isPeakHour: Bool, sessionResetsAt: Date? = nil) {
        self.timestamp = timestamp
        self.sessionPercent = sessionPercent
        self.weekAllPercent = weekAllPercent
        self.weekSonnetPercent = weekSonnetPercent
        self.hour = hour; self.dayOfWeek = dayOfWeek; self.isWeekday = isWeekday
        self.dateString = dateString; self.sessionReset = sessionReset; self.isPeakHour = isPeakHour
        self.sessionResetsAt = sessionResetsAt
    }

    var hasLocalTimeData: Bool { hour != nil && dateString != nil }
}

// MARK: - Peak Hours (5–11am PT weekdays)

enum ClaudePeakHours {
    static let startPT = 5
    static let endPT = 11

    static func isPeak(localHour: Int, isWeekday: Bool, localTimezone: TimeZone = .current) -> Bool {
        guard isWeekday else { return false }
        let ptOffset = (TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -28800)!).secondsFromGMT()
        let localOffset = localTimezone.secondsFromGMT()
        let diffHours = (localOffset - ptOffset) / 3600
        let localStart = (startPT + diffHours + 24) % 24
        let localEnd = (endPT + diffHours + 24) % 24
        if localStart < localEnd { return localHour >= localStart && localHour < localEnd }
        return localHour >= localStart || localHour < localEnd
    }

    static func localRangeString(timezone: TimeZone = .current) -> String {
        let ptOffset = (TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -28800)!).secondsFromGMT()
        let localOffset = timezone.secondsFromGMT()
        let diffHours = (localOffset - ptOffset) / 3600
        let s = (startPT + diffHours + 24) % 24
        let e = (endPT + diffHours + 24) % 24
        return "\(fh(s))–\(fh(e))"
    }

    private static func fh(_ h: Int) -> String {
        let hr = h % 24
        if hr == 0 { return "12am" }
        if hr < 12 { return "\(hr)am" }
        if hr == 12 { return "12pm" }
        return "\(hr - 12)pm"
    }
}

// MARK: - Raw API Response

struct ClaudeUsageAPIResponse: Decodable {
    let five_hour: UsageTier
    let seven_day: UsageTier
    let seven_day_sonnet: UsageTier?

    struct UsageTier: Decodable {
        let utilization: Double
        let resets_at: String?
    }

    func toSnapshot() -> ClaudeQuotaSnapshot {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoFallback = ISO8601DateFormatter()
        isoFallback.formatOptions = [.withInternetDateTime]
        func parseDate(_ s: String?) -> Date? {
            guard let s = s else { return nil }
            return iso.date(from: s) ?? isoFallback.date(from: s)
        }
        return ClaudeQuotaSnapshot(
            timestamp: Date(),
            session: QuotaTier(percentUsed: five_hour.utilization, resetsAt: parseDate(five_hour.resets_at)),
            weekAll: QuotaTier(percentUsed: seven_day.utilization, resetsAt: parseDate(seven_day.resets_at)),
            weekSonnet: seven_day_sonnet.map { QuotaTier(percentUsed: $0.utilization, resetsAt: parseDate($0.resets_at)) }
        )
    }
}

// MARK: - Claude Credentials

struct ClaudeCredentials: Decodable {
    let claudeAiOauth: OAuthToken?
    struct OAuthToken: Decodable {
        let accessToken: String?
    }
}
