import SwiftUI
import Charts

/// Claude Code usage history — session, weekly, daily and heatmap views
/// built from locally recorded quota snapshots.
struct StatsView: View {
    @EnvironmentObject var store: AppStore
    let onBack: () -> Void

    @State private var quotaRange = "today"
    @State private var quotaHoveredIndex: Int? = nil
    @State private var quotaHoveredCell: String? = nil
    @State private var quotaDailyPage = 0
    @State private var quotaSessionsPage = 0
    @State private var quotaHeatmapPage = 0
    @State private var hoveredBarLabel: String? = nil
    @State private var mouseLocation: CGPoint = .zero
    @ObservedObject private var quotaService = ClaudeQuotaService.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                headerRow
                claudeQuotaHistorySection
            }
            .padding(16)
            .frame(maxWidth: 680).frame(maxWidth: .infinity)
        }
    }

    // MARK: - Header

    private var headerRow: some View {
        HStack(spacing: 10) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.secondary)
                    .frame(width: 26, height: 26)
                    .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(PlainHandCursorButtonStyle())

            Text("Usage history")
                .font(.system(size: 17, weight: .semibold))

            Spacer()

            if !quotaService.history.isEmpty {
                Text("\(quotaService.history.count) snapshots")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
            }
        }
    }

    // MARK: - Claude Code Quota History

    @ViewBuilder
    private var claudeQuotaHistorySection: some View {
        let entries = quotaService.history

        // Current status cards
        if let current = quotaService.currentQuota {
            HStack(spacing: 8) {
                if let session = current.session {
                    quotaMiniStat(label: "Session", pct: session.percentUsed, countdown: session.resetCountdown)
                }
                if let week = current.weekAll {
                    quotaMiniStat(label: "Weekly", pct: week.percentUsed, countdown: week.resetCountdown)
                }
                quotaMiniStatText(label: "Peak hours",
                    text: ClaudePeakHours.localRangeString(),
                    sub: "Weekdays · \(TimeZone.current.abbreviation() ?? "local")")
            }
        }

        if !entries.isEmpty {
            quotaRangePicker
        }

        if entries.isEmpty {
            VStack(spacing: 12) {
                Spacer().frame(height: 20)
                Image(systemName: "chart.line.uptrend.xyaxis")
                    .font(.system(size: 36, weight: .light)).foregroundColor(.purple.opacity(0.3))
                Text("No quota history yet").font(.system(size: 15, weight: .semibold)).foregroundColor(.gray.opacity(0.6))
                Text("Orbit logs your Claude Code usage every 30 minutes.\nCheck back soon.")
                    .font(.system(size: 12)).foregroundColor(.gray.opacity(0.4))
                    .multilineTextAlignment(.center).frame(maxWidth: 300)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else if quotaRange == "today" {
            quotaTodayView(entries)
        } else if quotaRange == "sessions" {
            quotaSessionsChart(entries)
        } else if quotaRange == "daily" {
            quotaDailyChart(entries)
        } else if quotaRange == "weekly" {
            quotaWeeklyChart(entries)
        } else {
            quotaHeatmapView(entries)
        }
    }

    /// Switches between the recorded views. Each answers a different question:
    /// what is happening right now, how hard individual sessions ran, day to day
    /// totals, the weekly limit, and which hours get used across the month.
    private var quotaRangePicker: some View {
        makeSegmentedPicker(
            ["today", "sessions", "daily", "weekly", "heatmap"],
            selection: $quotaRange,
            labels: ["Today", "Sessions", "Daily", "Weekly", "Heatmap"]
        ) { _ in
            // Each view paginates independently; start from the most recent.
            quotaDailyPage = 0
            quotaSessionsPage = 0
            quotaHeatmapPage = 0
            quotaHoveredIndex = nil
            quotaHoveredCell = nil
        }
    }

    private func quotaMiniStat(label: String, pct: Double, countdown: String?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.uppercased()).font(.system(size: 10, weight: .medium)).foregroundColor(.gray.opacity(0.5)).tracking(0.3)
            Text("\(Int(pct))%").font(.system(size: 22, weight: .bold)).foregroundColor(quotaColorForPct(pct))
            if let cd = countdown {
                HStack(spacing: 2) {
                    Image(systemName: "arrow.counterclockwise").font(.system(size: 8))
                    Text(cd).font(.system(size: 10, weight: .medium))
                }.foregroundColor(.gray.opacity(0.4))
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.gray.opacity(0.1), lineWidth: 1))
    }

    private func quotaMiniStatText(label: String, text: String, sub: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.uppercased()).font(.system(size: 10, weight: .medium)).foregroundColor(.gray.opacity(0.5)).tracking(0.3)
            Text(text).font(.system(size: 15, weight: .bold)).foregroundColor(.purple.opacity(0.8))
            Text(sub).font(.system(size: 10)).foregroundColor(.gray.opacity(0.4))
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.gray.opacity(0.1), lineWidth: 1))
    }

    // MARK: - Quota Today View

    private func quotaTodayView(_ entries: [QuotaHistoryEntry]) -> some View {
        let todayStr = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date()) }()

        // Find sessions that are relevant to today:
        // 1. Snapshots dated today, OR
        // 2. Sessions whose resetsAt is today or later (started yesterday, spills into today)
        let todayStart = Calendar.current.startOfDay(for: Date())
        let relevantEntries = entries.filter { entry in
            if (entry.dateString ?? "") == todayStr { return true }
            if let resetsAt = entry.sessionResetsAt, resetsAt >= todayStart { return true }
            return false
        }.sorted { $0.timestamp < $1.timestamp }

        if relevantEntries.isEmpty {
            return AnyView(
                VStack(spacing: 8) {
                    Spacer().frame(height: 20)
                    Text("No sessions today yet").font(.system(size: 13)).foregroundColor(.gray.opacity(0.5))
                    Text("First snapshot will appear within 30 minutes.")
                        .font(.system(size: 11)).foregroundColor(.gray.opacity(0.35))
                    Spacer()
                }.frame(maxWidth: .infinity)
            )
        }

        // Group by sessionResetsAt rounded to 30-min blocks — prevents near-identical
        // reset times (e.g. 5:55 vs 6:00) from creating duplicate sessions
        let sessionGroups = Dictionary(grouping: relevantEntries) { entry -> String in
            if let r = entry.sessionResetsAt { return "\(Int(round(r.timeIntervalSince1970 / 3600)))" }
            return "unknown"
        }

        // Sort sessions by their first snapshot timestamp, filtering out empty (0%) sessions
        let sortedSessions = sessionGroups.values
            .filter { snaps in
                let lastPct = snaps.sorted { $0.timestamp < $1.timestamp }.last?.sessionPercent ?? 0
                return lastPct > 0
            }
            .sorted { ($0.first?.timestamp ?? .distantPast) < ($1.first?.timestamp ?? .distantPast) }

        // Identify active session (resetsAt is in the future)
        let now = Date()
        let activeResetsAt = sortedSessions.last?.first?.sessionResetsAt

        let timeFmt = DateFormatter()
        timeFmt.dateFormat = "h:mma"

        return AnyView(
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(sortedSessions.enumerated()), id: \.offset) { sIdx, session in
                    let isActive = session.first?.sessionResetsAt == activeResetsAt &&
                        (activeResetsAt ?? .distantPast) > now
                    quotaTodaySessionRow(
                        session: session,
                        isCurrentSession: isActive,
                        timeFmt: timeFmt
                    )
                }

                // Legend
                HStack(spacing: 14) {
                    HStack(spacing: 4) {
                        Circle().fill(Color.orange).frame(width: 6, height: 6)
                        Text("Peak (\(ClaudePeakHours.localRangeString()) \(TimeZone.current.abbreviation() ?? ""))")
                            .font(.system(size: 10, weight: .medium)).foregroundColor(.gray.opacity(0.5))
                    }
                    HStack(spacing: 4) {
                        Rectangle().fill(Color.red.opacity(0.4)).frame(width: 1.5, height: 10)
                        Text("80% limit")
                            .font(.system(size: 10, weight: .medium)).foregroundColor(.gray.opacity(0.5))
                    }
                }
            }
        )
    }

    private func quotaTodaySessionRow(session: [QuotaHistoryEntry], isCurrentSession: Bool, timeFmt: DateFormatter) -> some View {
        let first = session.first!
        let last = session.last!
        let finalPct = last.sessionPercent ?? 0
        let hasPeak = session.contains { $0.isPeakHour == true }
        let startTime = timeFmt.string(from: first.timestamp).lowercased()
        let resetTime = (first.sessionResetsAt.map { timeFmt.string(from: $0).lowercased() })
            ?? timeFmt.string(from: last.timestamp).lowercased()

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("\(startTime) → \(resetTime)")
                    .font(.system(size: 11, weight: .medium)).foregroundColor(.gray.opacity(0.6))
                if hasPeak {
                    HStack(spacing: 3) {
                        Circle().fill(Color.orange).frame(width: 5, height: 5)
                        Text("PEAK").font(.system(size: 8, weight: .bold)).foregroundColor(.orange)
                    }
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                }
                if isCurrentSession {
                    Text("ACTIVE").font(.system(size: 8, weight: .bold))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color.purple.opacity(0.1), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundColor(.purple)
                }
                Spacer()
                Text("\(Int(finalPct))%")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(quotaColorForPct(finalPct))
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4).fill(Color.gray.opacity(0.08))
                    RoundedRectangle(cornerRadius: 4).fill(quotaBarColor(finalPct))
                        .frame(width: max(0, geo.size.width * min(1, finalPct / 100)))
                    Rectangle().fill(Color.red.opacity(0.4)).frame(width: 1.5)
                        .offset(x: geo.size.width * 0.8)
                }
            }
            .frame(height: 10)
        }
        .padding(10)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10).stroke(
                isCurrentSession ? Color.purple.opacity(0.2) : Color.gray.opacity(0.08),
                lineWidth: isCurrentSession ? 1.5 : 1
            )
        )
    }

    // MARK: - Quota Daily Bar Chart

    struct QuotaDayBar: Identifiable {
        let id: String; let label: String; let avg: Double; let peak: Double; let hasPeak: Bool; let count: Int
        let snapshots: [QuotaHistoryEntry]
    }

    private func quotaDailyChart(_ entries: [QuotaHistoryEntry]) -> some View {
        let grouped = Dictionary(grouping: entries) { entry -> String in
            if let ds = entry.dateString { return ds }
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: entry.timestamp)
        }
        let sortedDates = grouped.keys.sorted()
        let perPage = 14
        let totalPages = max(1, (sortedDates.count + perPage - 1) / perPage)
        let endIdx = max(0, sortedDates.count - quotaDailyPage * perPage)
        let startIdx = max(0, endIdx - perPage)
        let visibleDates = Array(sortedDates[startIdx..<endIdx])

        let dayBars: [QuotaDayBar] = visibleDates.map { dateStr in
            let snaps = grouped[dateStr] ?? []
            let vals = snaps.compactMap(\.sessionPercent)
            let avg = vals.isEmpty ? 0 : vals.reduce(0, +) / Double(vals.count)
            let peak = vals.max() ?? 0
            let hasPeak = snaps.contains { $0.isPeakHour == true }
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
            let date = f.date(from: dateStr)
            let cal = Calendar.current
            let label: String
            if let d = date {
                if cal.isDateInToday(d) { label = "Today" }
                else { let df = DateFormatter(); df.dateFormat = "EEE"; label = df.string(from: d) }
            } else { label = String(dateStr.suffix(5)) }
            return QuotaDayBar(id: dateStr, label: label, avg: avg, peak: peak, hasPeak: hasPeak, count: snaps.count, snapshots: snaps)
        }

        return VStack(alignment: .leading, spacing: 8) {
            if totalPages > 1 {
                HStack {
                    Button { quotaDailyPage = min(totalPages - 1, quotaDailyPage + 1) } label: {
                        Label("Earlier", systemImage: "chevron.left").font(.system(size: 11, weight: .medium))
                            .foregroundColor(quotaDailyPage >= totalPages - 1 ? .gray.opacity(0.2) : .gray)
                    }.buttonStyle(PlainHandCursorButtonStyle()).disabled(quotaDailyPage >= totalPages - 1)
                    Spacer()
                    Text("\(visibleDates.count) of \(sortedDates.count) days").font(.system(size: 11)).foregroundColor(.gray.opacity(0.3))
                    Spacer()
                    Button { quotaDailyPage = max(0, quotaDailyPage - 1) } label: {
                        Label("Later", systemImage: "chevron.right").font(.system(size: 11, weight: .medium))
                            .foregroundColor(quotaDailyPage <= 0 ? .gray.opacity(0.2) : .gray)
                    }.buttonStyle(PlainHandCursorButtonStyle()).disabled(quotaDailyPage <= 0)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                // Chart with Y-axis
                HStack(alignment: .bottom, spacing: 0) {
                    // Y-axis labels
                    VStack(alignment: .trailing, spacing: 0) {
                        Text("100%").font(.system(size: 8)).foregroundColor(.gray.opacity(0.35))
                        Spacer()
                        Text("80%").font(.system(size: 8)).foregroundColor(.red.opacity(0.4))
                        Spacer()
                        Text("50%").font(.system(size: 8)).foregroundColor(.gray.opacity(0.35))
                        Spacer()
                        Text("0%").font(.system(size: 8)).foregroundColor(.gray.opacity(0.35))
                    }
                    .frame(width: 28, height: 160)

                    // Chart area
                    GeometryReader { geo in
                        let count = max(dayBars.count, 1)
                        let spacing: CGFloat = 4
                        let barW = max(12, (geo.size.width - CGFloat(count - 1) * spacing) / CGFloat(count))
                        let chartH = geo.size.height

                        ZStack(alignment: .bottomLeading) {
                            // Grid lines
                            ForEach([0.0, 0.25, 0.5, 0.8, 1.0], id: \.self) { frac in
                                Rectangle().fill(frac == 0.8 ? Color.red.opacity(0.25) : Color.gray.opacity(0.06))
                                    .frame(height: frac == 0.8 ? 1 : 0.5)
                                    .offset(y: -(chartH * frac))
                            }

                            HStack(alignment: .bottom, spacing: spacing) {
                                ForEach(Array(dayBars.enumerated()), id: \.element.id) { idx, bar in
                                    quotaDailyBar(bar: bar, idx: idx, barW: barW, chartH: chartH)
                                }
                            }
                        }
                    }
                    .frame(height: 160)
                }

                // X-axis labels
                HStack(spacing: 4) {
                    Spacer().frame(width: 28)
                    ForEach(dayBars) { bar in
                        Text(bar.label).font(.system(size: 9)).foregroundColor(.gray.opacity(0.5)).frame(maxWidth: .infinity)
                    }
                }

                // Legend
                HStack(spacing: 14) {
                    Spacer()
                    HStack(spacing: 4) {
                        Rectangle().fill(Color.red.opacity(0.3)).frame(width: 14, height: 1)
                        Text("80% threshold").font(.system(size: 10, weight: .medium)).foregroundColor(.gray.opacity(0.45))
                    }
                    HStack(spacing: 4) {
                        Circle().fill(Color.orange.opacity(0.7)).frame(width: 6, height: 6)
                        Text("Peak hours").font(.system(size: 10, weight: .medium)).foregroundColor(.gray.opacity(0.45))
                    }
                }
            }
            .padding(14).background(Color.white, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.gray.opacity(0.15), lineWidth: 1))
        }
    }

    private func quotaDailyBar(bar: QuotaDayBar, idx: Int, barW: CGFloat, chartH: CGFloat) -> some View {
        let barH = max(2, chartH * CGFloat(bar.avg) / 100)
        let isHov = quotaHoveredIndex == idx
        return VStack(spacing: 0) {
            if bar.hasPeak { Circle().fill(Color.orange.opacity(0.7)).frame(width: 5, height: 5).padding(.bottom, 2) }
            RoundedRectangle(cornerRadius: 3).fill(quotaBarColor(bar.avg))
                .frame(width: barW, height: barH)
                .opacity(quotaHoveredIndex != nil && !isHov ? 0.35 : 1)
        }
        .frame(height: chartH, alignment: .bottom)
        .contentShape(Rectangle())
        .onHover { h in quotaHoveredIndex = h ? idx : nil }
        .overlay(alignment: .top) {
            if isHov {
                quotaDailyTooltip(bar: bar)
                    .allowsHitTesting(false)
                    .fixedSize()
            }
        }
    }

    private func quotaDailyTooltip(bar: QuotaDayBar) -> some View {
        // Group snapshots by session window (sessionResetsAt)
        let sessionGroups = Dictionary(grouping: bar.snapshots.filter { $0.sessionResetsAt != nil }) { snap -> String in
            "\(Int(round(snap.sessionResetsAt!.timeIntervalSince1970 / 3600)))"
        }
        let sortedSessions = sessionGroups.keys.sorted()
        let timeFmt = DateFormatter()
        timeFmt.dateFormat = "h:mma"

        return VStack(alignment: .leading, spacing: 4) {
            Text(bar.id).font(.system(size: 10, weight: .semibold))
            Text("\(Int(bar.avg))% avg").font(.system(size: 14, weight: .bold)).foregroundColor(quotaColorForPct(bar.avg))
            if bar.hasPeak {
                HStack(spacing: 3) {
                    Circle().fill(Color.orange).frame(width: 5, height: 5)
                    Text("Peak hours").font(.system(size: 9, weight: .medium)).foregroundColor(.orange)
                }
            }

            if sortedSessions.count > 0 {
                Divider().padding(.vertical, 2)
                Text("\(sortedSessions.count) session\(sortedSessions.count == 1 ? "" : "s")")
                    .font(.system(size: 9, weight: .medium)).foregroundColor(.gray.opacity(0.5))

                ForEach(Array(sortedSessions.prefix(5).enumerated()), id: \.offset) { _, key in
                    let snaps = sessionGroups[key] ?? []
                    let finalPct = snaps.last?.sessionPercent ?? 0
                    let hasPeak = snaps.contains { $0.isPeakHour == true }
                    let startStr = timeFmt.string(from: snaps.first!.timestamp).lowercased()

                    HStack(spacing: 4) {
                        Text(startStr).font(.system(size: 9)).foregroundColor(.gray.opacity(0.5))
                            .frame(width: 44, alignment: .leading)
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 2).fill(Color.gray.opacity(0.08)).frame(height: 6)
                            GeometryReader { geo in
                                RoundedRectangle(cornerRadius: 2).fill(quotaBarColor(finalPct))
                                    .frame(width: max(0, geo.size.width * finalPct / 100), height: 6)
                            }.frame(height: 6)
                        }.frame(width: 60)
                        Text("\(Int(finalPct))%").font(.system(size: 9, weight: .semibold))
                            .foregroundColor(quotaColorForPct(finalPct))
                            .frame(width: 26, alignment: .trailing)
                        if hasPeak {
                            Circle().fill(Color.orange).frame(width: 4, height: 4)
                        }
                    }
                }
            }
        }
        .padding(10).background(Color.white, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.15), lineWidth: 1))
        .shadow(color: .black.opacity(0.08), radius: 6, y: 3).offset(y: -10)
    }

    // MARK: - Quota Sessions Chart (historical sessions as bars with day brackets)

    private func quotaSessionsChart(_ entries: [QuotaHistoryEntry]) -> some View {
        // Group all entries by sessionResetsAt rounded to 30-min blocks to merge near-identical sessions
        let sessionGroups = Dictionary(grouping: entries.filter { $0.sessionResetsAt != nil }) { entry -> String in
            "\(Int(round(entry.sessionResetsAt!.timeIntervalSince1970 / 3600)))"
        }

        struct SessionBar: Identifiable {
            let id: String; let date: Date; let dateStr: String; let dayLabel: String
            let startTime: String; let endTime: String
            let finalPct: Double; let hasPeak: Bool; let snapCount: Int
            let isActive: Bool
        }

        let now = Date()
        let timeFmt = DateFormatter(); timeFmt.dateFormat = "h:mma"
        let dateFmt = DateFormatter(); dateFmt.dateFormat = "yyyy-MM-dd"

        let allSessions: [SessionBar] = sessionGroups.compactMap { key, snaps in
            let sorted = snaps.sorted { $0.timestamp < $1.timestamp }
            guard let first = sorted.first, let last = sorted.last else { return nil }
            let finalPct = last.sessionPercent ?? 0
            // Filter out empty sessions (0% usage)
            if finalPct <= 0 { return nil }
            let resetsAt = first.sessionResetsAt
            let isActive = resetsAt.map { $0 > now } ?? false

            // Assign session to the day it starts (first snapshot)
            let assignDate = first.timestamp
            let dateStr = dateFmt.string(from: assignDate)
            let date = dateFmt.date(from: dateStr) ?? first.timestamp
            let cal = Calendar.current
            let dayLabel: String
            if cal.isDateInToday(date) { dayLabel = "Today" }
            else if cal.isDateInYesterday(date) { dayLabel = "Yest" }
            else { let df = DateFormatter(); df.dateFormat = "EEE"; dayLabel = df.string(from: date) }

            return SessionBar(
                id: key, date: first.timestamp, dateStr: dateStr, dayLabel: dayLabel,
                startTime: timeFmt.string(from: first.timestamp).lowercased(),
                endTime: resetsAt.map { timeFmt.string(from: $0).lowercased() } ?? "",
                finalPct: finalPct,
                hasPeak: snaps.contains { $0.isPeakHour == true },
                snapCount: snaps.count,
                isActive: isActive
            )
        }.sorted { $0.date < $1.date }

        let perPage = 20
        let totalPages = max(1, (allSessions.count + perPage - 1) / perPage)
        let endIdx = max(0, allSessions.count - quotaSessionsPage * perPage)
        let startIdx = max(0, endIdx - perPage)
        let visible = Array(allSessions[startIdx..<endIdx])

        // Group visible sessions by day for brackets
        let dayGroups: [(day: String, dateStr: String, count: Int)] = {
            var result: [(day: String, dateStr: String, count: Int)] = []
            var currentDay: String?
            var currentCount = 0
            var currentLabel = ""
            for s in visible {
                if s.dateStr != currentDay {
                    if let cd = currentDay { result.append((day: currentLabel, dateStr: cd, count: currentCount)) }
                    currentDay = s.dateStr; currentLabel = s.dayLabel; currentCount = 1
                } else {
                    currentCount += 1
                }
            }
            if let cd = currentDay { result.append((day: currentLabel, dateStr: cd, count: currentCount)) }
            return result
        }()

        return VStack(alignment: .leading, spacing: 8) {
            if totalPages > 1 {
                HStack {
                    Button { quotaSessionsPage = min(totalPages - 1, quotaSessionsPage + 1) } label: {
                        Label("Earlier", systemImage: "chevron.left").font(.system(size: 11, weight: .medium))
                            .foregroundColor(quotaSessionsPage >= totalPages - 1 ? .gray.opacity(0.2) : .gray)
                    }.buttonStyle(PlainHandCursorButtonStyle()).disabled(quotaSessionsPage >= totalPages - 1)
                    Spacer()
                    Text("\(visible.count) of \(allSessions.count) sessions").font(.system(size: 11)).foregroundColor(.gray.opacity(0.3))
                    Spacer()
                    Button { quotaSessionsPage = max(0, quotaSessionsPage - 1) } label: {
                        Label("Later", systemImage: "chevron.right").font(.system(size: 11, weight: .medium))
                            .foregroundColor(quotaSessionsPage <= 0 ? .gray.opacity(0.2) : .gray)
                    }.buttonStyle(PlainHandCursorButtonStyle()).disabled(quotaSessionsPage <= 0)
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .bottom, spacing: 0) {
                    // Y-axis
                    VStack(alignment: .trailing, spacing: 0) {
                        Text("100%").font(.system(size: 8)).foregroundColor(.gray.opacity(0.35))
                        Spacer()
                        Text("80%").font(.system(size: 8)).foregroundColor(.red.opacity(0.4))
                        Spacer()
                        Text("50%").font(.system(size: 8)).foregroundColor(.gray.opacity(0.35))
                        Spacer()
                        Text("0%").font(.system(size: 8)).foregroundColor(.gray.opacity(0.35))
                    }.frame(width: 28, height: 160)

                    GeometryReader { geo in
                        let barW = max(10, min(28, (geo.size.width - CGFloat(visible.count - 1) * 3) / CGFloat(max(visible.count, 1))))
                        let chartH: CGFloat = 160

                        VStack(spacing: 0) {
                            // Chart
                            ZStack(alignment: .bottomLeading) {
                                ForEach([0.0, 0.5, 0.8, 1.0], id: \.self) { frac in
                                    Rectangle().fill(frac == 0.8 ? Color.red.opacity(0.25) : Color.gray.opacity(0.06))
                                        .frame(height: frac == 0.8 ? 1 : 0.5)
                                        .offset(y: -(chartH * frac))
                                }

                                HStack(alignment: .bottom, spacing: 3) {
                                    ForEach(Array(visible.enumerated()), id: \.element.id) { idx, session in
                                        let barH = max(2, chartH * CGFloat(session.finalPct) / 100)
                                        let isHov = quotaHoveredIndex == idx
                                        VStack(spacing: 0) {
                                            if session.isActive {
                                                Image(systemName: "arrowtriangle.down.fill")
                                                    .font(.system(size: 6)).foregroundColor(.purple)
                                                    .padding(.bottom, 1)
                                            } else if session.hasPeak {
                                                Circle().fill(Color.orange).frame(width: 4, height: 4).padding(.bottom, 1)
                                            }
                                            RoundedRectangle(cornerRadius: 2)
                                                .fill(session.isActive ? Color.purple.opacity(0.6) : quotaBarColor(session.finalPct))
                                                .frame(width: barW, height: barH)
                                                .opacity(quotaHoveredIndex != nil && !isHov ? 0.35 : 1)
                                        }
                                        .frame(height: chartH, alignment: .bottom)
                                        .contentShape(Rectangle())
                                        .onHover { h in quotaHoveredIndex = h ? idx : nil }
                                        .overlay(alignment: .top) {
                                            if isHov {
                                                VStack(alignment: .leading, spacing: 3) {
                                                    HStack(spacing: 4) {
                                                        Text("\(session.dayLabel) · \(session.startTime) → \(session.endTime)")
                                                            .font(.system(size: 10, weight: .semibold))
                                                        if session.isActive {
                                                            Text("ACTIVE").font(.system(size: 7, weight: .bold))
                                                                .padding(.horizontal, 4).padding(.vertical, 1)
                                                                .background(Color.purple.opacity(0.1), in: RoundedRectangle(cornerRadius: 3))
                                                                .foregroundColor(.purple)
                                                        }
                                                    }
                                                    Text("\(Int(session.finalPct))%")
                                                        .font(.system(size: 14, weight: .bold))
                                                        .foregroundColor(quotaColorForPct(session.finalPct))
                                                    if session.hasPeak {
                                                        HStack(spacing: 3) {
                                                            Circle().fill(Color.orange).frame(width: 4, height: 4)
                                                            Text("Peak hours").font(.system(size: 9)).foregroundColor(.orange)
                                                        }
                                                    }
                                                }
                                                .padding(8).background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.15), lineWidth: 1))
                                                .shadow(color: .black.opacity(0.08), radius: 6, y: 3).offset(y: -8)
                                                .allowsHitTesting(false).fixedSize()
                                            }
                                        }
                                    }
                                }
                            }
                            .frame(height: chartH)

                            // Day brackets — same GeometryReader, same barW
                            HStack(spacing: 0) {
                                ForEach(Array(dayGroups.enumerated()), id: \.offset) { gi, group in
                                    let isToday = group.day == "Today"
                                    let bracketW = CGFloat(group.count) * barW + CGFloat(max(0, group.count - 1)) * 3
                                    VStack(spacing: 2) {
                                        Rectangle().fill(isToday ? Color.purple.opacity(0.4) : Color.gray.opacity(0.35))
                                            .frame(height: 2)
                                        Text(group.day).font(.system(size: 10, weight: .bold))
                                            .foregroundColor(isToday ? .purple : .gray.opacity(0.7))
                                        Text(quotaShortDate(group.dateStr)).font(.system(size: 8, weight: .medium))
                                            .foregroundColor(isToday ? .purple.opacity(0.5) : .gray.opacity(0.4))
                                    }
                                    .padding(.vertical, 3)
                                    .frame(width: bracketW)
                                    .background(isToday ? Color.purple.opacity(0.03) : Color.clear)
                                    if gi < dayGroups.count - 1 {
                                        Rectangle().fill(Color.gray.opacity(0.2)).frame(width: 1, height: 32)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                        }
                    }.frame(height: 198)
                }

                // Legend
                HStack(spacing: 14) {
                    Spacer()
                    HStack(spacing: 4) {
                        Rectangle().fill(Color.red.opacity(0.3)).frame(width: 14, height: 1)
                        Text("80% threshold").font(.system(size: 10, weight: .medium)).foregroundColor(.gray.opacity(0.45))
                    }
                    HStack(spacing: 4) {
                        Circle().fill(Color.orange).frame(width: 6, height: 6)
                        Text("Peak hours").font(.system(size: 10, weight: .medium)).foregroundColor(.gray.opacity(0.45))
                    }
                    HStack(spacing: 4) {
                        Image(systemName: "arrowtriangle.down.fill").font(.system(size: 6)).foregroundColor(.purple)
                        Text("Active").font(.system(size: 10, weight: .medium)).foregroundColor(.gray.opacity(0.45))
                    }
                }.padding(.top, 6)
            }
            .padding(14).background(Color.white, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.gray.opacity(0.15), lineWidth: 1))
        }
    }

    // MARK: - Quota Weekly Chart (shows weekly quota %, not session avg)

    private func quotaWeeklyChart(_ entries: [QuotaHistoryEntry]) -> some View {
        // Group entries by actual quota reset cycles, not ISO weeks.
        // A new week starts when weekAllPercent drops significantly (>15 points).

        struct WeekData: Identifiable {
            let id: String; let weekLabel: String; let weekStart: Date
            let maxWeeklyPct: Double; let avgWeeklyPct: Double; let snapCount: Int
        }

        let sorted = entries.filter { $0.weekAllPercent != nil }.sorted { $0.timestamp < $1.timestamp }
        var weekBuckets: [[QuotaHistoryEntry]] = []
        var currentBucket: [QuotaHistoryEntry] = []
        var prevPct: Double?

        for entry in sorted {
            let pct = entry.weekAllPercent ?? 0
            // Detect weekly reset: significant drop in percentage
            if let prev = prevPct, pct < prev - 15, !currentBucket.isEmpty {
                weekBuckets.append(currentBucket)
                currentBucket = []
            }
            currentBucket.append(entry)
            prevPct = pct
        }
        if !currentBucket.isEmpty { weekBuckets.append(currentBucket) }

        let df = DateFormatter(); df.dateFormat = "d MMM"
        let weeks: [WeekData] = weekBuckets.enumerated().map { idx, snaps in
            let weekPcts = snaps.compactMap(\.weekAllPercent)
            let maxPct = weekPcts.max() ?? 0
            let avgPct = weekPcts.isEmpty ? 0 : weekPcts.reduce(0, +) / Double(weekPcts.count)
            let weekStart = snaps.first?.timestamp ?? Date()
            return WeekData(id: "week-\(idx)", weekLabel: df.string(from: weekStart), weekStart: weekStart,
                maxWeeklyPct: maxPct, avgWeeklyPct: avgPct, snapCount: snaps.count)
        }

        let perPage = 8
        let totalPages = max(1, (weeks.count + perPage - 1) / perPage)
        let endIdx = max(0, weeks.count - quotaHeatmapPage * perPage)
        let startIdx = max(0, endIdx - perPage)
        let visible = Array(weeks[startIdx..<endIdx])

        return VStack(alignment: .leading, spacing: 8) {
            if totalPages > 1 {
                HStack {
                    Button { quotaHeatmapPage = min(totalPages - 1, quotaHeatmapPage + 1) } label: {
                        Label("Earlier", systemImage: "chevron.left").font(.system(size: 11, weight: .medium))
                            .foregroundColor(quotaHeatmapPage >= totalPages - 1 ? .gray.opacity(0.2) : .gray)
                    }.buttonStyle(PlainHandCursorButtonStyle()).disabled(quotaHeatmapPage >= totalPages - 1)
                    Spacer()
                    Text("\(visible.count) of \(weeks.count) weeks").font(.system(size: 11)).foregroundColor(.gray.opacity(0.3))
                    Spacer()
                    Button { quotaHeatmapPage = max(0, quotaHeatmapPage - 1) } label: {
                        Label("Later", systemImage: "chevron.right").font(.system(size: 11, weight: .medium))
                            .foregroundColor(quotaHeatmapPage <= 0 ? .gray.opacity(0.2) : .gray)
                    }.buttonStyle(PlainHandCursorButtonStyle()).disabled(quotaHeatmapPage <= 0)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .bottom, spacing: 0) {
                    VStack(alignment: .trailing, spacing: 0) {
                        Text("100%").font(.system(size: 8)).foregroundColor(.gray.opacity(0.35))
                        Spacer()
                        Text("80%").font(.system(size: 8)).foregroundColor(.red.opacity(0.4))
                        Spacer()
                        Text("50%").font(.system(size: 8)).foregroundColor(.gray.opacity(0.35))
                        Spacer()
                        Text("0%").font(.system(size: 8)).foregroundColor(.gray.opacity(0.35))
                    }.frame(width: 28, height: 160)

                    GeometryReader { geo in
                        let barW = max(28, min(56, (geo.size.width - CGFloat(visible.count - 1) * 8) / CGFloat(max(visible.count, 1))))
                        let chartH = geo.size.height

                        ZStack(alignment: .bottomLeading) {
                            ForEach([0.0, 0.5, 0.8, 1.0], id: \.self) { frac in
                                Rectangle().fill(frac == 0.8 ? Color.red.opacity(0.25) : Color.gray.opacity(0.06))
                                    .frame(height: frac == 0.8 ? 1 : 0.5)
                                    .offset(y: -(chartH * frac))
                            }

                            HStack(alignment: .bottom, spacing: 8) {
                                ForEach(Array(visible.enumerated()), id: \.element.id) { idx, week in
                                    let barH = max(2, chartH * CGFloat(week.maxWeeklyPct) / 100)
                                    let isHov = quotaHoveredIndex == idx
                                    RoundedRectangle(cornerRadius: 3).fill(quotaBarColor(week.maxWeeklyPct))
                                        .frame(width: barW, height: barH)
                                        .opacity(quotaHoveredIndex != nil && !isHov ? 0.35 : 1)
                                        .frame(height: chartH, alignment: .bottom)
                                        .contentShape(Rectangle())
                                        .onHover { h in quotaHoveredIndex = h ? idx : nil }
                                        .overlay(alignment: .top) {
                                            if isHov {
                                                VStack(alignment: .leading, spacing: 3) {
                                                    Text("Week of \(week.weekLabel)").font(.system(size: 10, weight: .semibold))
                                                    Text("\(Int(week.maxWeeklyPct))% weekly quota")
                                                        .font(.system(size: 14, weight: .bold))
                                                        .foregroundColor(quotaColorForPct(week.maxWeeklyPct))
                                                    Text("\(week.snapCount) snapshots").font(.system(size: 10)).foregroundColor(.gray.opacity(0.5))
                                                }
                                                .padding(10).background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.15), lineWidth: 1))
                                                .shadow(color: .black.opacity(0.08), radius: 6, y: 3).offset(y: -8)
                                                .allowsHitTesting(false).fixedSize()
                                            }
                                        }
                                }
                            }
                        }
                    }.frame(height: 160)
                }

                HStack(spacing: 8) {
                    Spacer().frame(width: 28)
                    ForEach(visible) { week in
                        Text("Wk \(week.weekLabel)").font(.system(size: 9)).foregroundColor(.gray.opacity(0.5))
                            .frame(maxWidth: .infinity)
                    }
                }

                HStack(spacing: 14) {
                    Spacer()
                    HStack(spacing: 4) {
                        Rectangle().fill(Color.red.opacity(0.3)).frame(width: 14, height: 1)
                        Text("80% weekly limit").font(.system(size: 10, weight: .medium)).foregroundColor(.gray.opacity(0.45))
                    }
                }
            }
            .padding(14).background(Color.white, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.gray.opacity(0.15), lineWidth: 1))
        }
    }




    // MARK: - Quota Heatmap (calendar-style sessions)

    struct CalendarSession: Identifiable {
        let id: String
        let startHour: Double
        let endHour: Double
        let peakPercent: Double
        let crossesPeak: Bool
        let isActive: Bool
    }

    private func quotaHeatmapView(_ entries: [QuotaHistoryEntry]) -> some View {
        let grouped = Dictionary(grouping: entries) { entry -> String in
            if let ds = entry.dateString { return ds }
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: entry.timestamp)
        }
        let allDates = grouped.keys.sorted()
        let perPage = 7
        let totalPages = max(1, (allDates.count + perPage - 1) / perPage)
        let endIdx = max(0, allDates.count - quotaHeatmapPage * perPage)
        let startIdx = max(0, endIdx - perPage)
        let visibleDates = Array(allDates[startIdx..<endIdx])
        let sessionsByDate = buildCalendarSessions(visibleDates: visibleDates, grouped: grouped)
        let ptPerHour: CGFloat = 12

        return VStack(alignment: .leading, spacing: 8) {
            // Pagination
            HStack {
                Button { quotaHeatmapPage = min(totalPages - 1, quotaHeatmapPage + 1) } label: {
                    Label("Earlier", systemImage: "chevron.left").font(.system(size: 11, weight: .medium))
                        .foregroundColor(quotaHeatmapPage >= totalPages - 1 ? .gray.opacity(0.2) : .gray)
                }.buttonStyle(PlainHandCursorButtonStyle()).disabled(quotaHeatmapPage >= totalPages - 1)
                Spacer()
                Text("\(visibleDates.count) days").font(.system(size: 11)).foregroundColor(.gray.opacity(0.3))
                Spacer()
                Button { quotaHeatmapPage = max(0, quotaHeatmapPage - 1) } label: {
                    Label("Later", systemImage: "chevron.right").font(.system(size: 11, weight: .medium))
                        .foregroundColor(quotaHeatmapPage <= 0 ? .gray.opacity(0.2) : .gray)
                }.buttonStyle(PlainHandCursorButtonStyle()).disabled(quotaHeatmapPage <= 0)
            }

            // Grid
            HStack(alignment: .top, spacing: 0) {
                // Time axis
                VStack(alignment: .trailing, spacing: 0) {
                    Color.clear.frame(height: 28) // header spacer
                    ForEach([0,3,6,9,12,15,18,21], id: \.self) { h in
                        let isPeak = ClaudePeakHours.isPeak(localHour: h, isWeekday: true)
                        Text(quotaFmtHour(h))
                            .font(.system(size: 10, weight: isPeak ? .bold : .medium))
                            .foregroundColor(isPeak ? .orange.opacity(0.9) : .gray.opacity(0.45))
                            .frame(height: ptPerHour * 3, alignment: .top)
                    }
                }
                .frame(width: 30)

                // Day columns
                ForEach(visibleDates, id: \.self) { dateStr in
                    VStack(spacing: 0) {
                        // Header
                        VStack(spacing: 1) {
                            Text(quotaDayLabel(dateStr))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(quotaIsToday(dateStr) ? .purple : .gray.opacity(0.6))
                            Text(quotaShortDate(dateStr))
                                .font(.system(size: 9)).foregroundColor(.gray.opacity(0.35))
                        }.frame(height: 28)

                        // Column
                        ZStack(alignment: .top) {
                            // Grid background — per-hour peak shading, 3-hour grid lines
                            VStack(spacing: 0) {
                                ForEach(0..<24, id: \.self) { h in
                                    let isPeak = ClaudePeakHours.isPeak(localHour: h, isWeekday: true)
                                    Rectangle()
                                        .fill(isPeak ? Color.orange.opacity(0.07) : Color.gray.opacity(0.015))
                                        .frame(height: ptPerHour)
                                        .overlay(h % 3 == 0 ? Rectangle().fill(Color.gray.opacity(0.15)).frame(height: 1) : nil, alignment: .top)
                                }
                            }

                            // Sessions
                            ForEach(sessionsByDate[dateStr] ?? []) { s in
                                heatmapSessionBlock(s, ptPerHour: ptPerHour)
                            }

                            // Now line
                            if quotaIsToday(dateStr) {
                                let nowFrac = Double(Calendar.current.component(.hour, from: Date())) + Double(Calendar.current.component(.minute, from: Date())) / 60.0
                                VStack(spacing: 0) {
                                    Color.clear.frame(height: CGFloat(nowFrac) * ptPerHour)
                                    Rectangle().fill(Color.purple).frame(height: 2)
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                        .frame(height: ptPerHour * 24)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 2)
                }
            }
            .padding(12).background(Color.white, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.gray.opacity(0.12), lineWidth: 1))

            // Legend
            HStack(spacing: 10) {
                legendDot(quotaHeatColor(10), "<30%")
                legendDot(quotaHeatColor(50), "30–70%")
                legendDot(quotaHeatColor(80), "70–85%")
                legendDot(quotaHeatColor(92), ">85%")
                Spacer()
                HStack(spacing: 3) {
                    Rectangle().fill(Color.orange.opacity(0.12)).frame(width: 10, height: 10).cornerRadius(2)
                    Text("Peak (\(ClaudePeakHours.localRangeString()))").font(.system(size: 9)).foregroundColor(.gray.opacity(0.4))
                }
                HStack(spacing: 3) {
                    Rectangle().fill(Color.purple).frame(width: 10, height: 1.5)
                    Text("Now").font(.system(size: 9)).foregroundColor(.gray.opacity(0.4))
                }
            }
        }
    }

    private func legendDot(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 3) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            Text(label).font(.system(size: 9)).foregroundColor(.gray.opacity(0.4))
        }
    }

    private func buildCalendarSessions(visibleDates: [String], grouped: [String: [QuotaHistoryEntry]]) -> [String: [CalendarSession]] {
        var result: [String: [CalendarSession]] = [:]
        let cal = Calendar.current
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        let nowH = Double(cal.component(.hour, from: Date())) + Double(cal.component(.minute, from: Date())) / 60.0
        let todayStr = f.string(from: Date())

        for dateStr in visibleDates {
            let dayEntries = grouped[dateStr] ?? []
            let bySession = Dictionary(grouping: dayEntries.filter { $0.sessionResetsAt != nil }) {
                "\(Int(round($0.sessionResetsAt!.timeIntervalSince1970 / 3600)))"
            }

            var sessions: [CalendarSession] = []
            for (key, sessionEntries) in bySession {
                guard let resetsAt = sessionEntries.first?.sessionResetsAt else { continue }
                let maxPct = sessionEntries.compactMap { $0.sessionPercent }.max() ?? 0
                let hasPeak = sessionEntries.contains { $0.isPeakHour == true }

                let sessionStart = resetsAt.addingTimeInterval(-5 * 3600)
                let startDateStr = f.string(from: sessionStart)
                let resetsDateStr = f.string(from: resetsAt)
                let crossesMidnight = startDateStr != resetsDateStr

                let startH = Double(cal.component(.hour, from: sessionStart)) + Double(cal.component(.minute, from: sessionStart)) / 60.0
                let resetsH = Double(cal.component(.hour, from: resetsAt)) + Double(cal.component(.minute, from: resetsAt)) / 60.0

                // Session belongs to this column if it started on this date OR resets on this date
                if startDateStr != dateStr && resetsDateStr != dateStr { continue }

                var blockStart: Double
                var blockEnd: Double
                var isActive: Bool

                if crossesMidnight {
                    if dateStr == startDateStr {
                        // Today's column shows the start portion (startH → midnight)
                        blockStart = startH
                        blockEnd = 24.0
                        isActive = dateStr == todayStr && nowH >= startH
                        if isActive { blockEnd = nowH }
                    } else {
                        // Tomorrow's column shows the end portion (midnight → resetsH)
                        blockStart = 0.0
                        blockEnd = resetsH
                        isActive = dateStr == todayStr && nowH < resetsH
                        if isActive { blockEnd = nowH }
                    }
                } else {
                    // Normal same-day session
                    blockStart = startH
                    blockEnd = resetsH
                    if blockEnd <= blockStart { blockEnd = 24.0 }
                    isActive = dateStr == todayStr && nowH >= blockStart && nowH < blockEnd
                    if isActive { blockEnd = nowH }
                }

                sessions.append(CalendarSession(
                    id: "\(dateStr)_\(key)",
                    startHour: max(0, blockStart), endHour: min(24, blockEnd),
                    peakPercent: maxPct, crossesPeak: hasPeak, isActive: isActive
                ))
            }
            result[dateStr] = sessions.sorted { $0.startHour < $1.startHour }
        }
        return result
    }

    @ViewBuilder
    private func heatmapSessionBlock(_ s: CalendarSession, ptPerHour: CGFloat) -> some View {
        let y = CGFloat(s.startHour) * ptPerHour
        let h = max(8, CGFloat(s.endHour - s.startHour) * ptPerHour)
        let color = quotaHeatColor(s.peakPercent)
        let textColor = quotaColorForPct(s.peakPercent)

        VStack(spacing: 0) {
            Color.clear.frame(height: y)
            RoundedRectangle(cornerRadius: 4)
                .fill(color)
                .frame(height: h)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(textColor.opacity(0.35), lineWidth: 1))
                .overlay {
                    if h > 16 {
                        Text("\(Int(s.peakPercent))%")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(textColor)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if s.isActive {
                        HStack(spacing: 2) {
                            Circle().fill(Color.purple).frame(width: 5, height: 5)
                        }
                        .padding(4)
                    }
                }
                .padding(.horizontal, 4)
            Spacer(minLength: 0)
        }
    }

    // MARK: - Quota Helpers

    private func quotaColorForPct(_ pct: Double) -> Color {
        if pct < 30 { return .green }
        if pct < 50 { return Color(hex: "7FB84E") }
        if pct < 70 { return .orange }
        if pct < 85 { return Color(hex: "D85A30") }
        return .red
    }

    private func quotaBarColor(_ pct: Double) -> Color {
        if pct < 30 { return .green.opacity(0.6) }
        if pct < 50 { return Color(hex: "7FB84E").opacity(0.7) }
        if pct < 70 { return .orange.opacity(0.7) }
        if pct < 85 { return Color(hex: "D85A30").opacity(0.7) }
        return .red.opacity(0.7)
    }

    private func quotaHeatColor(_ pct: Double) -> Color {
        if pct < 15 { return Color.green.opacity(0.1) }
        if pct < 30 { return Color.green.opacity(0.2) }
        if pct < 50 { return Color.green.opacity(0.35) }
        if pct < 70 { return Color.orange.opacity(0.3) }
        if pct < 85 { return Color.orange.opacity(0.5) }
        return Color.red.opacity(0.4)
    }

    private func quotaFmtHour(_ h: Int) -> String {
        let hr = h % 24
        if hr == 0 { return "12a" }
        if hr < 12 { return "\(hr)a" }
        if hr == 12 { return "12p" }
        return "\(hr - 12)p"
    }

    private func quotaDayLabel(_ dateStr: String) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        guard let date = f.date(from: dateStr) else { return dateStr }
        if Calendar.current.isDateInToday(date) { return "Today" }
        let df = DateFormatter(); df.dateFormat = "EEE"; return df.string(from: date)
    }

    private func quotaShortDate(_ dateStr: String) -> String {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        guard let date = f.date(from: dateStr) else { return "" }
        let df = DateFormatter(); df.dateFormat = "d/M"; return df.string(from: date)
    }

    private func quotaIsToday(_ dateStr: String) -> Bool {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        guard let date = f.date(from: dateStr) else { return false }
        return Calendar.current.isDateInToday(date)
    }


    // MARK: - Helpers

    private func makeSegmentedPicker(_ options: [String], selection: Binding<String>, labels: [String]? = nil, onChange: @escaping (String) -> Void = { _ in }) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.element) { i, opt in
                let label = labels?[i] ?? opt.capitalized
                Button {
                    selection.wrappedValue = opt; onChange(opt)
                } label: {
                    Text(label)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(selection.wrappedValue == opt ? .primary : .gray.opacity(0.5))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(selection.wrappedValue == opt ? Color.white : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                        .shadow(color: selection.wrappedValue == opt ? .black.opacity(0.06) : .clear, radius: 1, y: 1)
                }
                .buttonStyle(PlainHandCursorButtonStyle())
            }
        }
        .padding(2)
        .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
    }
}
