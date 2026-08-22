import SwiftUI

// MARK: - Claude Status Card (Dashboard)

struct ClaudeStatusCardView: View {
    @ObservedObject var statusService: ClaudeStatusService

    var body: some View {
        if statusService.showDashboard && !statusService.activeIncidents.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                // Header
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14))
                        .foregroundColor(.orange)
                    Text("Claude Status")
                        .font(.system(size: 13, weight: .semibold))
                    Spacer()
                    if let lastChecked = statusService.lastChecked {
                        Text(lastChecked, style: .relative)
                            .font(.system(size: 9))
                            .foregroundColor(.gray.opacity(0.4))
                    }
                }

                // Incidents
                ForEach(statusService.activeIncidents.prefix(3)) { incident in
                    HStack(spacing: 8) {
                        phaseBadge(incident.phase)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(incident.title)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(2)

                            HStack(spacing: 4) {
                                Text(IncidentClassifier.summaryLabel(for: incident))
                                    .font(.system(size: 9, weight: .medium))
                            }
                            .foregroundColor(.gray.opacity(0.5))
                        }

                        Spacer()

                        VStack(alignment: .trailing, spacing: 4) {
                            Button {
                                statusService.dismissIncident(incident.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundColor(.gray.opacity(0.3))
                            }
                            .buttonStyle(.plain)

                            Text(incident.updated, style: .relative)
                                .font(.system(size: 10))
                                .foregroundColor(.gray.opacity(0.4))
                        }
                    }
                }
            }
            .padding(14)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.orange.opacity(0.25), lineWidth: 1.5))
        }
    }

    private func phaseBadge(_ phase: IncidentPhase) -> some View {
        Text(phase.label)
            .font(.system(size: 8, weight: .bold))
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .foregroundColor(.white)
            .background(phaseColor(phase), in: RoundedRectangle(cornerRadius: 4))
    }

    private func phaseColor(_ phase: IncidentPhase) -> Color {
        switch phase {
        case .investigating, .identified: return .red.opacity(0.8)
        case .monitoring, .update: return .orange.opacity(0.8)
        case .resolved: return .green.opacity(0.7)
        }
    }
}

// MARK: - Claude Status Row (Menu Bar Popover)

struct ClaudeStatusPopoverRow: View {
    @ObservedObject var statusService: ClaudeStatusService

    var body: some View {
        if statusService.showDashboard && !statusService.activeIncidents.isEmpty {
            VStack(spacing: 5) {
                ForEach(statusService.activeIncidents.prefix(2)) { incident in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(dotColor(incident.phase))
                            .frame(width: 6, height: 6)
                        Text(incident.title)
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                        Spacer()
                        Text(incident.phase.label)
                            .font(.system(size: 8, weight: .bold))
                            .foregroundColor(dotColor(incident.phase))
                    }
                }
            }
            .padding(8)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.2), lineWidth: 1))
        }
    }

    private func dotColor(_ phase: IncidentPhase) -> Color {
        switch phase {
        case .investigating, .identified: return .red
        case .monitoring, .update: return .orange
        case .resolved: return .green
        }
    }
}
