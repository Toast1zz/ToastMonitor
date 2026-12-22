import SwiftUI

/// Overview: the period's headline figures, where the tokens went (tools and
/// models), and a year of activity, all on one screen. The period control at
/// the top drives the figures and both breakdowns; the heatmap always shows
/// the trailing year.
struct OverviewView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dashboardTabs) private var tabs
    @EnvironmentObject var app: AppState
    @ObservedObject private var health = SourceHealthHub.shared
    @ObservedObject private var orClient = OpenRouterClient.shared
    @ObservedObject private var periodSettings = UsagePeriodSettings.shared
    @ObservedObject private var deepseek = DeepSeekBillingClient.shared
    @AppStorage(DeepSeekBilling.exchangeRateKey) private var cnyPerUSD = DeepSeekBilling.defaultCNYPerUSD
    /// Page-wide: the figures and the breakdowns follow it. The heatmap (one
    /// year) is deliberately independent.
    @State private var period: UsagePeriodSlot = .today

    var body: some View {
        DashPage {
            if let problem = app.databaseProblem {
                DashCard { DatabaseProblemView(problem: problem) }
                    .dashFixedHeight()
            }
            HStack(alignment: .center, spacing: 12) {
                periodControl
                Spacer(minLength: 8)
                statusLine
            }
            DashMetricRow {
                DashMetric(label: "Tokens", value: Format.compact(usage.tokens))
                    .tmNumericTextTransition(value: Double(usage.tokens))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: usage.tokens)
                DashMetric(label: "Calls", value: Format.count(usage.totals.count))
                DashMetric(label: "Actual Spend",
                           value: spend.text,
                           problem: spend.deepseekPending ? RowProblem(
                               title: "DeepSeek billing not loaded",
                               detail: "Actual Spend leaves out DeepSeek's account billing for this period until it loads"
                                   + (deepseek.state.spendError.map { " (\($0.message))" } ?? "")
                                   + ". ToastMonitor tries again on its own.") : nil)
                DashMetric(label: "API Value", value: usage.apiValue > 0 ? Format.money(usage.apiValue) : "—")
            }
            // The breakdowns absorb the window's spare height; a long model
            // list scrolls inside its card.
            HStack(alignment: .top, spacing: DashLayout.gap) {
                DashCard("Tools") { scrolling(ShareList(items: toolItems)) }
                DashCard("Models") { scrolling(ShareList(items: modelItems)) }
            }
            .frame(minHeight: 140, maxHeight: .infinity)
            ActivityHeatmapCard(
                weeks: heatmapWeeks,
                heatmap: app.heatmap,
                heatmapCost: app.heatmapCost,
                weekdayLabels: weekdayLabels
            )
        }
        // Account-wide DeepSeek spend for this page's period. It is fetched
        // beside the popover's own period rather than by re-selecting the
        // shared one; the client only fetches while a surface is visible.
        .task(id: period) {
            while !Task.isCancelled {
                if isTabActive {
                    deepseek.loadSpendIfNeeded(for: period, configuration: periodSettings.configuration)
                }
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: TMNotifications.dashboardVisibility)) { note in
            guard (note.object as? Bool) == true, isTabActive else { return }
            deepseek.loadSpendIfNeeded(for: period, configuration: periodSettings.configuration)
        }
    }

    private func scrolling<V: View>(_ content: V) -> some View {
        ScrollView(.vertical) { content }
            .scrollIndicators(.automatic)
    }

    /// The period is a filter on this page, so it is a segmented control:
    /// four peers, one always selected, all visible.
    private var periodControl: some View {
        DashSegmented(selection: $period, options: UsagePeriodSlot.allCases,
                      title: { periodSettings.configuration.label(for: $0) },
                      accessibilityName: "Date range")
    }

    private var isTabActive: Bool {
        tabs.map { $0.active == .overview } ?? true
    }

    private var usage: UsageQueryService.PeriodUsage { app.usage(period) }

    private var spend: PeriodSpend {
        PeriodSpend(slot: period, configuration: periodSettings.configuration, app: app,
                    openRouter: orClient, deepseek: deepseek, cnyPerUSD: cnyPerUSD)
    }

    private var statusLine: some View {
        let broken = health.sources.filter { $0.error != nil }.count
        let stale = health.sources.filter { $0.error == nil && $0.isStale }.count
        let summary = TMHealthStatus(brokenCount: broken, staleCount: stale, lastScan: app.lastScan)
        return Button {
            SettingsWindowController.shared.show(pane: .sources)
        } label: {
            TMStatusPill(text: summary.text, color: summary.color, symbol: summary.symbol)
        }
        .buttonStyle(.plain)
        .help("Open Sources settings")
    }

    // MARK: - Heatmap (one year, month axis)

    /// Labels for the weekday rows: every other row, in the configured
    /// week order, so the grid reads without a legend.
    private var weekdayLabels: [String] {
        var calendar = periodSettings.configuration.configuredCalendar()
        // The interface is English; weekday names follow it, not the system.
        calendar.locale = Locale(identifier: "en_US")
        let symbols = calendar.shortWeekdaySymbols
        return (0..<7).map { row in
            row % 2 == 1 ? "" : symbols[(calendar.firstWeekday - 1 + row) % 7]
        }
    }

    private var heatmapWeeks: [[Int64?]] {
        // Days still to come are 0, distinct from a real zero-token day (drawn
        // fainter). Real keys are always positive, so 0 cannot collide.
        HeatmapWeeks.weeks(53, now: Date(), configuration: periodSettings.configuration, future: 0)
    }

    // MARK: - Attribution

    private var toolItems: [ShareItem] {
        usage.byTool.map {
            ShareItem(name: ToolKind(rawValue: $0.tool)?.displayName ?? $0.tool,
                      value: ToolKind.totalTokens($0), color: TMDesign.sourceColor($0.tool))
        }.sorted { $0.value > $1.value }
    }

    private var modelItems: [ShareItem] {
        let ranking = ModelRanking.rank(usage.models)
        let colors = ranking.colors()
        // The off-Mac Claude estimate has no model; it ranks as its own row.
        let estimates = usage.byTool.filter { ToolKind(rawValue: $0.tool) == nil }.map {
            ShareItem(name: $0.tool, value: ToolKind.totalTokens($0), color: TMDesign.sourceColor($0.tool))
        }
        let models = ranking.ranked.map {
            ShareItem(name: $0.name, value: $0.value, color: colors[$0.name] ?? TMDesign.accent)
        }
        return (models + estimates.filter { $0.value > 0 }).sorted { $0.value > $1.value }
    }
}

struct HeatmapDay: Equatable {
    let key: Int64
    let tokens: Int64
    let cost: Double
}

/// Self-contained Activity card so hovering over cells only re-renders the
/// card header readout instead of the entire Overview page.
private struct ActivityHeatmapCard: View {
    let weeks: [[Int64?]]
    let heatmap: [Int64: Int64]
    let heatmapCost: [Int64: Double]
    let weekdayLabels: [String]
    @State private var hoveredDay: HeatmapDay?

    private var thresholds: [Int64] {
        PopoverHeatmap.thresholds(weeks.joined().compactMap { $0.flatMap { heatmap[$0] } })
    }

    var body: some View {
        DashCard("Activity", trailing: { activitySummary }) {
            HeatmapGrid(
                weeks: weeks,
                heatmap: heatmap,
                heatmapCost: heatmapCost,
                thresholds: thresholds,
                weekdayLabels: weekdayLabels,
                hoveredDay: $hoveredDay
            )
        }
        .dashFixedHeight()
    }

    private var activitySummary: some View {
        let text: String
        if let h = hoveredDay {
            text = "\(Format.shortDayKey(h.key)) · \(Format.compact(h.tokens)) tokens"
                + (h.cost > 0 ? " · \(Format.money(h.cost))" : "")
        } else {
            let active = heatmap.values.filter { $0 > 0 }.count
            text = active == 0 ? "" : "\(active) active day\(active == 1 ? "" : "s") in the past year"
        }
        return Text(text)
            .font(TMType.regular(TMType.caption))
            .tmMonospacedDigit()
            .foregroundStyle(TMDesign.quiet)
            .lineLimit(1)
    }
}

/// One year of daily usage, Monday-first (or Sunday-first) columns of weeks.
/// The cell size is derived from the available width so the grid always fills
/// the card; hover is reported through `hoveredDay` so the card header, not
/// this view, shows the readout and hovering re-evaluates almost nothing.
private struct HeatmapGrid: View {
    let weeks: [[Int64?]]
    let heatmap: [Int64: Int64]
    let heatmapCost: [Int64: Double]
    /// Same quartile levels as the panel: one huge day cannot flatten the rest.
    let thresholds: [Int64]
    /// One label per weekday row, empty for rows that stay unlabeled.
    let weekdayLabels: [String]
    @Binding var hoveredDay: HeatmapDay?

    private let gutter: CGFloat = 4
    private let labelWidth: CGFloat = 30
    private let monthAxisHeight: CGFloat = 16

    var body: some View {
        let cell = cellSize(for: width)
        let gridWidth = CGFloat(weeks.count) * cell + CGFloat(max(0, weeks.count - 1)) * gutter
        let gridHeight = 7 * cell + 6 * gutter
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: gutter) {
                    Color.clear.frame(height: monthAxisHeight - gutter)
                    ForEach(0..<7, id: \.self) { row in
                        Text(weekdayLabels.indices.contains(row) ? weekdayLabels[row] : "")
                            .font(TMType.regular(TMType.micro))
                            .foregroundStyle(TMDesign.quiet)
                            .frame(width: labelWidth, height: cell, alignment: .leading)
                    }
                }
                VStack(alignment: .leading, spacing: gutter) {
                    ZStack(alignment: .topLeading) {
                        ForEach(monthLabels, id: \.index) { m in
                            Text(m.label)
                                .font(TMType.regular(TMType.micro))
                                .foregroundStyle(TMDesign.quiet)
                                .fixedSize()
                                .offset(x: CGFloat(m.index) * (cell + gutter))
                        }
                    }
                    .frame(height: monthAxisHeight - gutter, alignment: .topLeading)
                    Canvas { context, _ in
                        let stride = cell + gutter
                        for weekIndex in weeks.indices {
                            for dayIndex in 0..<7 {
                                let day = weeks[weekIndex][dayIndex]
                                let rect = CGRect(
                                    x: CGFloat(weekIndex) * stride,
                                    y: CGFloat(dayIndex) * stride,
                                    width: cell,
                                    height: cell
                                )
                                let path = Path(roundedRect: rect, cornerRadius: 3, style: .continuous)
                                let color: Color
                                if let day, day > 0 {
                                    let tokenCount = heatmap[day] ?? 0
                                    let level = PopoverHeatmap.level(tokenCount, thresholds: thresholds)
                                    color = level > 0
                                        ? TMDesign.accent.opacity(PopoverHeatmap.levelOpacity[level - 1])
                                        : Color.primary.opacity(0.07)
                                } else {
                                    color = Color.primary.opacity(day == 0 ? 0.03 : 0.07)
                                }
                                context.fill(path, with: .color(color))
                            }
                        }
                    }
                    .frame(width: max(gridWidth, 1), height: max(gridHeight, 1))
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        updateHover(phase, cell: cell)
                    }
                }
            }
            .frame(height: monthAxisHeight + gridHeight, alignment: .topLeading)
            heatLegend
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { width = proxy.size.width }
                    .onChange(of: proxy.size.width) { width = $0 }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Activity heatmap")
        .accessibilityValue(Text(accessibilitySummary))
    }

    /// Card width, measured after layout; the cell size derives from it.
    @State private var width: CGFloat = 0

    private func cellSize(for width: CGFloat) -> CGFloat {
        guard !weeks.isEmpty else { return 10 }
        let gaps = CGFloat(max(0, weeks.count - 1)) * gutter
        return max(8, floor((width - labelWidth - gaps) / CGFloat(weeks.count)))
    }

    private var accessibilitySummary: String {
        let activeDays = heatmap.values.filter { $0 > 0 }.count
        guard activeDays > 0 else { return "No usage data" }
        let total = heatmap.values.reduce(Int64(0), +)
        return "\(activeDays) day\(activeDays == 1 ? "" : "s") with usage, \(Format.full(total)) tokens total"
    }

    /// First week whose Monday falls in a new month gets that month's label
    /// (shared MonthAxis logic; January carries the 2-digit year so the year
    /// boundary is visible in a 53-week span). Ticks are computed over each
    /// week's first real day key, then remapped back to week indices.
    private var monthLabels: [(index: Int, label: String)] {
        var weekKeys: [Int64] = []
        var weekIndices: [Int] = []
        for (wi, week) in weeks.enumerated() {
            guard let first = week.first(where: { ($0 ?? 0) > 0 }), let key = first else { continue }
            weekKeys.append(key)
            weekIndices.append(wi)
        }
        let ticks = MonthAxis.ticks(days: weekKeys).map { (weekIndices[$0.index], $0.label) }
        // A label needs about three columns; drop one that the next month's
        // label would overprint (the partial first month of the grid).
        return ticks.enumerated().filter { i, tick in
            i + 1 >= ticks.count || ticks[i + 1].0 - tick.0 >= 3
        }.map(\.element)
    }

    private var heatLegend: some View {
        HStack(spacing: 4) {
            Spacer()
            Text("Less")
                .font(TMType.regular(TMType.micro))
                .foregroundStyle(TMDesign.quiet)
            ForEach(0..<5, id: \.self) { level in
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .fill(level == 0
                          ? Color.primary.opacity(0.07)
                          : TMDesign.accent.opacity(PopoverHeatmap.levelOpacity[level - 1]))
                    .frame(width: 12, height: 12)
                    .accessibilityHidden(true)
            }
            Text("More")
                .font(TMType.regular(TMType.micro))
                .foregroundStyle(TMDesign.quiet)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Legend")
        .accessibilityValue("Less to more")
    }

    private func updateHover(_ phase: HoverPhase, cell: CGFloat) {
        switch phase {
        case .active(let point):
            let stride = cell + gutter
            guard stride > 0 else { hoveredDay = nil; return }
            let week = Int(point.x / stride)
            let day = Int(point.y / stride)
            guard weeks.indices.contains(week), (0..<7).contains(day),
                  point.x - CGFloat(week) * stride <= cell,
                  point.y - CGFloat(day) * stride <= cell,
                  let key = weeks[week][day], key > 0 else {
                if hoveredDay != nil { hoveredDay = nil }
                return
            }
            let next = HeatmapDay(key: key, tokens: heatmap[key] ?? 0, cost: heatmapCost[key] ?? 0)
            if hoveredDay != next { hoveredDay = next }
        case .ended:
            hoveredDay = nil
        }
    }
}
