import Foundation

// MARK: - Claude Status Incident

struct ClaudeStatusIncident: Identifiable, Codable {
    let id: String           // Atom entry <id>
    let title: String
    let published: Date
    let updated: Date
    let contentHTML: String   // Raw HTML from <content> — used only for phase/model parsing
    let phase: IncidentPhase
    let models: Set<ClaudeModel>        // Which models are affected (Opus, Sonnet, Haiku)
    let surfaces: Set<ClaudeSurface>    // Which surfaces are affected (web, code, desktop)
    let isAuthIssue: Bool               // Auth/login — affects everything
    let link: String?

    /// True if this doesn't match any model, surface, or auth pattern
    var isOther: Bool { models.isEmpty && surfaces.isEmpty && !isAuthIssue }
}

// MARK: - Incident Phase

enum IncidentPhase: String, Codable, Comparable {
    case resolved = "resolved"
    case monitoring = "monitoring"
    case update = "update"
    case identified = "identified"
    case investigating = "investigating"

    var severity: Int {
        switch self {
        case .resolved: return 0
        case .monitoring: return 1
        case .update: return 2
        case .identified: return 3
        case .investigating: return 4
        }
    }

    var label: String { rawValue.capitalized }

    static func < (lhs: IncidentPhase, rhs: IncidentPhase) -> Bool {
        lhs.severity < rhs.severity
    }

    /// Parse the most recent phase from Atom feed HTML content.
    static func parse(from html: String) -> IncidentPhase {
        let lowered = html.lowercased()
        let patterns: [(String, IncidentPhase)] = [
            ("<strong>resolved</strong>", .resolved),
            ("<strong>monitoring</strong>", .monitoring),
            ("<strong>update</strong>", .update),
            ("<strong>identified</strong>", .identified),
            ("<strong>investigating</strong>", .investigating),
        ]
        var earliest: (Int, IncidentPhase)?
        for (pattern, phase) in patterns {
            if let range = lowered.range(of: pattern) {
                let pos = lowered.distance(from: lowered.startIndex, to: range.lowerBound)
                if earliest == nil || pos < earliest!.0 {
                    earliest = (pos, phase)
                }
            }
        }
        return earliest?.1 ?? .update
    }
}

// MARK: - Claude Model

enum ClaudeModel: String, Codable, CaseIterable {
    case opus = "Opus"
    case sonnet = "Sonnet"
    case haiku = "Haiku"

    var defaultEnabled: Bool {
        switch self {
        case .opus, .sonnet: return true
        case .haiku: return false
        }
    }

    func matches(_ text: String) -> Bool {
        text.lowercased().contains(rawValue.lowercased())
    }
}

// MARK: - Claude Surface (web, code, desktop)

enum ClaudeSurface: String, Codable, CaseIterable {
    case web = "claude.ai"
    case code = "Claude Code"
    case desktop = "Desktop App"

    var defaultEnabled: Bool { true }

    var settingsLabel: String {
        switch self {
        case .web: return "claude.ai (web)"
        case .code: return "Claude Code"
        case .desktop: return "Desktop App"
        }
    }

    var subtitle: String {
        switch self {
        case .web: return "claude.ai website issues"
        case .code: return "Claude Code specific issues"
        case .desktop: return "Desktop app, Dispatch, connectors"
        }
    }

    func matches(_ text: String) -> Bool {
        let lowered = text.lowercased()
        switch self {
        case .web: return lowered.contains("claude.ai")
        case .code: return lowered.contains("claude code")
        case .desktop: return lowered.contains("desktop") || lowered.contains("dispatch") || lowered.contains("connector")
        }
    }
}

// MARK: - Alert Delivery

enum StatusAlertDelivery: String, CaseIterable {
    case both = "Notifications + Dashboard"
    case notificationsOnly = "Notifications only"
    case dashboardOnly = "Dashboard only"
}

// MARK: - Incident Classification

enum IncidentClassifier {
    static func parseModels(title: String, content: String) -> Set<ClaudeModel> {
        let combined = title + " " + content
        return Set(ClaudeModel.allCases.filter { $0.matches(combined) })
    }

    static func parseSurfaces(title: String, content: String) -> Set<ClaudeSurface> {
        let combined = title + " " + content
        return Set(ClaudeSurface.allCases.filter { $0.matches(combined) })
    }

    static func isAuthIssue(title: String, content: String) -> Bool {
        let combined = (title + " " + content).lowercased()
        return combined.contains("login") || combined.contains("authenticat") ||
               combined.contains("preventing logins")
    }

    /// Summary label for display
    static func summaryLabel(for incident: ClaudeStatusIncident) -> String {
        if incident.isAuthIssue { return "Auth & Login" }
        var parts: [String] = []
        if !incident.models.isEmpty {
            parts.append(incident.models.sorted { $0.rawValue < $1.rawValue }.map(\.rawValue).joined(separator: ", "))
        }
        if !incident.surfaces.isEmpty {
            parts.append(incident.surfaces.sorted { $0.rawValue < $1.rawValue }.map(\.settingsLabel).joined(separator: ", "))
        }
        return parts.isEmpty ? "Service Issue" : parts.joined(separator: " · ")
    }
}
