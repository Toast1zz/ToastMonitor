import AppKit
import Charts
import SwiftUI

/// Analysis: one control bar (metric, range, grouping), summary figures, a
/// per-day stacked bar chart and the aggregate table. Charts are Swift Charts,
/// so axes, grid lines, VoiceOver and Audio Graphs are the system's.
struct UsageAnalysisView: View {
    @EnvironmentObject private var app: AppState
    @Environment(\.dashboardActiveTab) private var activeTab
    var readinessChanged: ((Bool) -> Void)? = nil
    enum Range: String, CaseIterable, Identifiable {
        case d7 = "7 Days"
        case d30 = "30 Days"
        case d90 = "90 Days"
        case all = "All Time"
        var id: String { rawValue }
        /// Nil for All Time, whose length is however long the history is.
        var days: Int? {
            switch self {
            case .d7: 7
            case .d30: 30
            case .d90: 90
            case .all: nil
            }
        }
    }

    enum Grouping: String, CaseIterable, Identifiable {
        case byTool = "By Tool"
        case byModel = "By Model"
        var id: String { rawValue }
    }

    enum Metric: String, CaseIterable, Identifiable {
        case tokens = "Tokens"
        case cost = "Cost"
        var id: String { rawValue }
    }

    enum SortColumn {
        case tokens, calls, cost, cache
    }

    struct TableSort: Equatable {
        var column: SortColumn
        var ascending: Bool
    }

    @State private var range: Range = .d30
    @State private var grouping: Grouping = .byTool
    @State private var metric: Metric = .tokens
    /// Derived chart/table inputs, rebuilt once per data arrival — never per
    /// body evaluation. nil until the first load completes.
    @State private var analysis: AnalysisData?
    @State private var loadID = UUID()
    @State private var exportError: String?
    @State private var isLoading = true
    @State private var needsReload = false
    @State private var hoveredDay: Int64?
    @State private var hoveredName: String?
    @State private var sort: TableSort?
    /// Model -> color, assigned by usage rank so distinct models always get
    /// distinct palette entries (hash-based mapping collided).
    @State private var modelColors: [String: Color] = [:]

    // MARK: - Derived data (rebuilt only when data arrives)

    /// Normalized row: (day, groupKey, input, output, cacheRead, cost, calls)
    private struct Row {
        let day: Int64
        let key: String
        let input: Int64
        let output: Int64
        let cacheRead: Int64
        let cost: Double
        let count: Int64
        let totalTokens: Int64?
        let cacheWrite: Int64
    }

    /// One bar segment: a day's value for one tool/model.
    struct ChartPoint: Identifiable {
        let dayKey: Int64
        let date: Date
        let label: String
        let color: Color
        let value: Double
        var id: String { "\(dayKey)|\(label)" }
    }

    struct AggregateRow {
        let name: String
        let tokens: Int64
        let calls: Int64
        let cost: Double
        let ratio: Double
        let color: Color
        /// Share of prompt tokens read from cache, 0…1; nil with no prompt.
        let cacheRate: Double?
    }

    /// Every derived chart/table input, built in one pass over the raw rows
    /// when data arrives; old values keep rendering while range/grouping change.
    struct AnalysisData {
        let grouping: Grouping
        let range: Range
        /// Days in the window, today included.
        let days: Int
        let tokenPoints: [ChartPoint]
        let costPoints: [ChartPoint]
        let tokenByDay: [Int64: [ChartPoint]]
        let costByDay: [Int64: [ChartPoint]]
        /// Display labels and colors, most-used first: the chart's color scale.
        let labels: [String]
        let colors: [Color]
        let aggregates: [AggregateRow]
        /// What the CSV export writes: raw ids, not merged display names.
        let csvRows: [AnalysisCSVRow]
        let dayCount: Int
        let totalTokens: Int64
        let totalCost: Double
        let totalCalls: Int64
        /// The full requested window, so days without usage still occupy
        /// their place on the time axis.
        let xDomain: ClosedRange<Date>
    }

    var body: some View {
        DashPage {
            controlBar
            if let data = analysis {
                summary(data)
                DashCard(metric == .tokens ? "Tokens per Day" : "Estimated Cost per Day",
                         trailing: { legend }) {
                    chart(data)
                }
                DashCard("Details") { aggTable }
                    .dashFixedHeight()
            } else if isLoading {
                ProgressView("Loading analysis…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("No data in this range")
                    .font(TMType.regular(TMType.body))
                    .foregroundStyle(TMDesign.quiet)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { load(showSpinner: analysis == nil) }
        .onChange(of: range) { _ in load(showSpinner: true) }
        .onChange(of: grouping) { _ in load(showSpinner: true) }
        .onChange(of: app.dataRevision) { _ in
            guard isTabActive else {
                needsReload = true
                return
            }
            load(showSpinner: analysis == nil)
        }
        .onChange(of: activeTab) { _ in
            if isTabActive, needsReload {
                load(showSpinner: analysis == nil)
            }
        }
        .alert("Export failed", isPresented: Binding(
            get: { exportError != nil },
            set: { if !$0 { exportError = nil } })) {
                Button("OK", role: .cancel) { exportError = nil }
            } message: {
                Text(exportError ?? "The CSV could not be written.")
            }
    }

    /// Three peer choices, each a segmented control whose segments name
    /// themselves; nothing needs a caption.
    private var controlBar: some View {
        HStack(alignment: .center, spacing: 12) {
            DashSegmented(selection: $metric, options: Metric.allCases,
                          title: { $0.rawValue }, accessibilityName: "Metric")
            Spacer(minLength: 8)
            if isLoading, analysis != nil {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Updating analysis")
            }
            DashSegmented(selection: $range, options: Range.allCases,
                          title: { $0.rawValue }, accessibilityName: "Range")
            DashSegmented(selection: $grouping, options: Grouping.allCases,
                          title: { $0.rawValue }, accessibilityName: "Grouping")
            Button(action: exportCSV) {
                Image(systemName: "square.and.arrow.up")
            }
            .tmGlassButton(circle: true, extraLarge: true)
            .disabled(analysis == nil || isLoading)
            .help("Export current analysis as CSV")
            .accessibilityLabel("Export current analysis as CSV")
        }
    }

    private func exportCSV() {
        guard let analysis else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "ToastMonitor-\(analysis.range.rawValue.replacingOccurrences(of: " ", with: "-"))-\(analysis.grouping.rawValue.replacingOccurrences(of: " ", with: "-" )).csv"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var lines = ["range,grouping,name,tokens,calls,estimated_cost,share"]
        for row in analysis.csvRows {
            let textFields = [analysis.range.rawValue, analysis.grouping.rawValue, row.name]
                .map { Self.csvField($0) }
            let numberFields = [String(row.tokens), String(row.calls),
                                String(format: "%.6f", row.cost), String(format: "%.6f", row.ratio)]
                .map { Self.csvField($0, text: false) }
            lines.append((textFields + numberFields).joined(separator: ","))
        }
        do {
            try (lines.joined(separator: "\n") + "\n")
                .write(to: url, atomically: true, encoding: .utf8)
        } catch {
            exportError = error.localizedDescription
        }
    }

    static func csvField(_ value: String, text: Bool = true) -> String {
        var escaped = value
        if text {
            let leading = value.prefix(while: { $0.isWhitespace })
            let first = value.dropFirst(leading.count).first
            let formula = first.map { "=+-@".contains($0) } ?? false
            let control = leading.unicodeScalars.contains { $0.value == 9 || $0.value == 13 }
            if formula || control { escaped = "'" + value }
        }
        guard escaped.contains(",") || escaped.contains("\"") || escaped.contains("\n") || escaped.contains("\r") else { return escaped }
        return "\"\(escaped.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    private func summary(_ data: AnalysisData) -> some View {
        let daily = data.dayCount > 0 ? data.totalTokens / Int64(data.dayCount) : 0
        return DashMetricRow {
            DashMetric(label: "Tokens", value: Format.compact(data.totalTokens))
            DashMetric(label: "Estimated Cost",
                       value: (data.totalCost <= 0 && data.totalTokens > 0) ? "—" : Format.moneyShort(data.totalCost))
            DashMetric(label: "Daily Avg Tokens", value: Format.compact(daily))
            DashMetric(label: "Calls", value: Format.count(data.totalCalls))
        }
    }

    private var isTabActive: Bool {
        activeTab == nil || activeTab == .analysis
    }

    private func load(showSpinner: Bool) {
        let requestID = UUID()
        loadID = requestID
        needsReload = false
        if showSpinner {
            isLoading = true
            readinessChanged?(false)
        }
        let grouping = self.grouping
        let range = self.range
        let existingColors = self.modelColors
        if let days = range.days {
            loadWindow(days: days, grouping: grouping, range: range, existingColors: existingColors,
                       showSpinner: showSpinner, requestID: requestID)
        } else {
            UsageQueryService.shared.loadAllTimeDays { days in
                guard loadID == requestID else { return }
                loadWindow(days: days, grouping: grouping, range: range, existingColors: existingColors,
                           showSpinner: showSpinner, requestID: requestID)
            }
        }
    }

    private func loadWindow(days: Int, grouping: Grouping, range: Range, existingColors: [String: Color],
                            showSpinner: Bool, requestID: UUID) {
        if grouping == .byTool {
            UsageQueryService.shared.loadDailyAggs(days: days) { aggs in
                guard loadID == requestID else { return }
                DispatchQueue.global(qos: .userInitiated).async {
                    let built = Self.build(aggs: aggs, modelAggs: [],
                                           grouping: grouping, range: range, days: days,
                                           modelColors: existingColors)
                    DispatchQueue.main.async {
                        guard loadID == requestID else { return }
                        isLoading = false
                        self.analysis = built
                        if showSpinner || (self.hoveredDay.map { built.tokenByDay[$0] == nil && built.costByDay[$0] == nil } ?? false) {
                            self.hoveredDay = nil
                        }
                        readinessChanged?(true)
                    }
                }
            }
        } else {
            UsageQueryService.shared.loadDailyAggsByModel(days: days) { aggs in
                guard loadID == requestID else { return }
                DispatchQueue.global(qos: .userInitiated).async {
                    let colors = Self.assignModelColors(aggs)
                    let built = Self.build(aggs: [], modelAggs: aggs,
                                           grouping: grouping, range: range, days: days,
                                           modelColors: colors)
                    DispatchQueue.main.async {
                        guard loadID == requestID else { return }
                        isLoading = false
                        self.modelColors = colors
                        self.analysis = built
                        if showSpinner || (self.hoveredDay.map { built.tokenByDay[$0] == nil && built.costByDay[$0] == nil } ?? false) {
                            self.hoveredDay = nil
                        }
                        readinessChanged?(true)
                    }
                }
            }
        }
    }

    /// Rank models by total tokens (descending) and hand each the next
    /// palette color — the top model gets the first color, no collisions.
    nonisolated private static func assignModelColors(_ aggs: [(day: Int64, model: String, input: Int64, output: Int64, cacheRead: Int64, cost: Double, count: Int64, totalTokens: Int64, cacheWrite: Int64)]) -> [String: Color] {
        var totals: [String: Int64] = [:]
        var providersByDisplay: [String: String] = [:]
        for row in aggs {
            let display = ModelName.display(row.model)
            totals[display, default: 0] += row.totalTokens
            let provider = ModelProvider.name(for: row.model)
            if providersByDisplay[display] == nil || providersByDisplay[display] == ModelProvider.other {
                providersByDisplay[display] = provider
            }
        }
        let ranked = totals.sorted { $0.value > $1.value }.map(\.key)
        return TMDesign.modelColors(for: ranked, providersByDisplayName: providersByDisplay)
    }


    nonisolated private static func date(fromDayKey key: Int64) -> Date? {
        var c = DateComponents()
        c.year = Int(key) / 10_000
        c.month = (Int(key) / 100) % 100
        c.day = Int(key % 100)
        return Calendar.app.date(from: c)
    }

    /// The day at `index` slices from the start of the window, if in range.
    private static func dayKey(forIndex index: Int, in data: AnalysisData) -> Int64? {
        guard index >= 0, index < data.days,
              let date = Calendar.app.date(byAdding: .day, value: index, to: data.xDomain.lowerBound)
        else { return nil }
        return dayKey(for: date)
    }

    private static func dayKey(for date: Date) -> Int64 {
        let c = Calendar.app.dateComponents([.year, .month, .day], from: date)
        return Int64((c.year ?? 0) * 10_000 + (c.month ?? 0) * 100 + (c.day ?? 0))
    }

    /// One pass: per-day × name token sums, per-name totals and per-day cost —
    /// every chart and table input.
    nonisolated static func build(aggs: [Database.DayAgg],
                                  modelAggs: [(day: Int64, model: String, input: Int64, output: Int64, cacheRead: Int64, cost: Double, count: Int64, totalTokens: Int64, cacheWrite: Int64)],
                                  grouping: Grouping,
                                  range: Range,
                                  days windowDays: Int? = nil,
                                  modelColors: [String: Color]) -> AnalysisData {
        let rows: [Row] = grouping == .byTool
            ? aggs.map { Row(day: $0.day, key: $0.tool, input: $0.input, output: $0.output, cacheRead: $0.cacheRead, cost: $0.cost, count: $0.count, totalTokens: nil, cacheWrite: $0.cacheWrite) }
            : modelAggs.map { Row(day: $0.day, key: ModelName.display($0.model), input: $0.input, output: $0.output, cacheRead: $0.cacheRead, cost: $0.cost, count: $0.count, totalTokens: $0.totalTokens, cacheWrite: $0.cacheWrite) }

        var dayTokens: [Int64: [String: Int64]] = [:]
        var dayCost: [Int64: [String: Double]] = [:]
        var tokensByName: [String: Int64] = [:]
        var callsByName: [String: Int64] = [:]
        var costByName: [String: Double] = [:]
        var cacheReadByName: [String: Int64] = [:]
        var inputByName: [String: Int64] = [:]
        for r in rows {
            let v = tokenValue(r, grouping: grouping)
            // Every prompt token: input as the totals count it (everything
            // but output, which covers tools that fold cache reads into
            // input) plus cache writes, which were read fresh, not from cache.
            inputByName[r.key, default: 0] += max(v - max(r.output, 0), 0) + max(r.cacheWrite, 0)
            cacheReadByName[r.key, default: 0] += max(r.cacheRead, 0)
            let safeCost = r.cost.isFinite && r.cost > 0 ? r.cost : 0
            dayTokens[r.day, default: [:]][r.key, default: 0] += v
            tokensByName[r.key, default: 0] += v
            callsByName[r.key, default: 0] += max(r.count, 0)
            costByName[r.key, default: 0] += safeCost
            if safeCost > 0 { dayCost[r.day, default: [:]][r.key, default: 0] += safeCost }
        }

        let orderedNames = tokensByName.sorted { $0.value > $1.value }.map(\.key)
        // Models past the legend share one gray: more colors than the legend
        // can name leave segments nobody can identify. The table lists them all.
        // Fold any model whose display name collides with `otherLabel` into the
        // tail bucket using a sentinel key so Swift Charts never sees duplicate keys.
        let chartCandidates = grouping == .byModel ? orderedNames.filter { $0 != otherLabel } : orderedNames
        let chartedNames = grouping == .byModel ? Array(chartCandidates.prefix(legendLimit)) : orderedNames
        let charted = Set(chartedNames)
        func chartKey(_ name: String) -> String { charted.contains(name) ? name : otherBucketKey }
        let dayOrder = Set(rows.map(\.day)).sorted()
        let totalTokens = tokensByName.values.reduce(0, +)

        func label(_ key: String) -> String {
            if key == otherBucketKey { return otherLabel }
            return grouping == .byTool ? (ToolKind(rawValue: key)?.displayName ?? key) : key
        }

        var tokenPoints: [ChartPoint] = []
        var costPoints: [ChartPoint] = []
        for d in dayOrder {
            guard let date = date(fromDayKey: d) else { continue }
            var tokens: [String: Double] = [:]
            var cost: [String: Double] = [:]
            for name in orderedNames {
                let targetKey = chartKey(name)
                tokens[targetKey, default: 0] += Double(dayTokens[d]?[name] ?? 0)
                cost[targetKey, default: 0] += dayCost[d]?[name] ?? 0
            }
            for key in chartedNames + [otherBucketKey] {
                let c = key == otherBucketKey ? otherColor : color(for: key, grouping: grouping, modelColors: modelColors)
                if let v = tokens[key], v > 0 {
                    tokenPoints.append(ChartPoint(dayKey: d, date: date, label: label(key),
                                                  color: c, value: v))
                }
                if let v = cost[key], v > 0 {
                    costPoints.append(ChartPoint(dayKey: d, date: date, label: label(key),
                                                 color: c, value: v))
                }
            }
        }

        // CSV keeps the raw ids, one row per id, so an export can be matched
        // back to the logs and the price table.
        let csvRows: [AnalysisCSVRow]
        if grouping == .byTool {
            csvRows = orderedNames.compactMap { name in
                let tokens = tokensByName[name] ?? 0
                guard tokens > 0 || (callsByName[name] ?? 0) > 0 else { return nil }
                return AnalysisCSVRow(name: name, tokens: tokens, calls: callsByName[name] ?? 0,
                                      cost: costByName[name] ?? 0,
                                      ratio: totalTokens > 0 ? Double(tokens) / Double(totalTokens) : 0)
            }
        } else {
            csvRows = AnalysisCSVRow.perModelID(modelAggs)
        }

        let aggregates: [AggregateRow] = orderedNames.compactMap { name in
            let tokens = tokensByName[name] ?? 0
            guard tokens > 0 || (callsByName[name] ?? 0) > 0 else { return nil }
            return AggregateRow(name: name,
                                tokens: tokens,
                                calls: callsByName[name] ?? 0,
                                cost: costByName[name] ?? 0,
                                ratio: totalTokens > 0 ? Double(tokens) / Double(totalTokens) : 0,
                                color: color(for: name, grouping: grouping, modelColors: modelColors),
                                cacheRate: (inputByName[name] ?? 0) > 0
                                    ? min(Double(cacheReadByName[name] ?? 0) / Double(inputByName[name]!), 1)
                                    : nil)
        }

        let calendar = Calendar.app
        let today = calendar.startOfDay(for: Date())
        let days = max(windowDays ?? range.days ?? 1, 1)
        let first = calendar.date(byAdding: .day, value: -(days - 1), to: today) ?? today
        let end = calendar.date(byAdding: .day, value: 1, to: today) ?? today
        let hasOther = orderedNames.contains { !charted.contains($0) }
        let chartedAggregates = aggregates.filter { charted.contains($0.name) }

        return AnalysisData(grouping: grouping,
                            range: range,
                            days: days,
                            tokenPoints: tokenPoints,
                            costPoints: costPoints,
                            tokenByDay: Dictionary(grouping: tokenPoints, by: \.dayKey),
                            costByDay: Dictionary(grouping: costPoints, by: \.dayKey),
                            labels: chartedAggregates.map { label($0.name) } + (hasOther ? [otherLabel] : []),
                            colors: chartedAggregates.map(\.color) + (hasOther ? [otherColor] : []),
                            aggregates: aggregates,
                            csvRows: csvRows,
                            dayCount: dayOrder.count,
                            totalTokens: totalTokens,
                            totalCost: costByName.values.reduce(0, +),
                            totalCalls: callsByName.values.reduce(0, +),
                            xDomain: first...end)
    }

    nonisolated private static let legendLimit = 5
    nonisolated private static let otherBucketKey = "\u{0}__other__"
    nonisolated private static let otherLabel = "Other"
    nonisolated private static let otherColor = Color.primary.opacity(0.25)

    nonisolated private static func tokenValue(_ row: Row, grouping: Grouping) -> Int64 {
        if grouping == .byTool {
            return ToolKind.totalTokens(tool: row.key, input: row.input, output: row.output, cacheRead: row.cacheRead)
        }
        return row.totalTokens ?? 0
    }

    nonisolated private static func color(for name: String, grouping: Grouping, modelColors: [String: Color]) -> Color {
        if grouping == .byTool {
            return TMDesign.sourceColor(name)
        }
        // Model colors are pre-assigned by usage rank (assignModelColors), so a
        // model has one color everywhere; a newly seen model gets the first.
        return modelColors[name] ?? TMDesign.modelPalette[0]
    }

    /// Grouping of the data on screen (follows the old grouping until new data lands).
    private var displayGrouping: Grouping {
        analysis?.grouping ?? grouping
    }

    private func displayName(for name: String) -> String {
        displayGrouping == .byTool
            ? (ToolKind(rawValue: name)?.displayName ?? name)
            : name
    }

    // MARK: - Chart (stacked per day; tokens and cost share one chart)

    private func chart(_ data: AnalysisData) -> some View {
        let points = metric == .tokens ? data.tokenPoints : data.costPoints
        let byDay = metric == .tokens ? data.tokenByDay : data.costByDay
        let axisUnit = DashDayAxis.unit(days: data.days)
        let metricName = metric.rawValue
        let groupName = displayGrouping == .byTool ? "Tool" : "Model"
        var lastSegmentByDay: [Int64: String] = [:]
        for p in points where p.value > 0 {
            lastSegmentByDay[p.dayKey] = p.id
        }
        let topSegmentIDs = Set(lastSegmentByDay.values)
        return Group {
            if points.isEmpty {
                Text(metric == .tokens ? "No data in this range" : "No estimated cost in this range")
                    .font(TMType.regular(TMType.body))
                    .foregroundStyle(TMDesign.quiet)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Chart {
                    ForEach(points) { p in
                        BarMark(x: .value("Day", p.date, unit: .day),
                                y: .value(metricName, p.value),
                                width: .ratio(0.74))
                            .foregroundStyle(by: .value(groupName, p.label))
                            .clipShape(DashBarSegmentShape(topRadius: topSegmentIDs.contains(p.id) ? 2.5 : 0))
                    }
                    if let key = hoveredDay, let date = Self.date(fromDayKey: key), byDay[key] != nil {
                        RuleMark(x: .value("Day", date, unit: .day))
                            .lineStyle(StrokeStyle(lineWidth: 1))
                            .foregroundStyle(Color.primary.opacity(0.14))
                    }
                }
                .chartForegroundStyleScale(domain: data.labels, range: data.colors)
                .chartLegend(.hidden)
                .chartXScale(domain: data.xDomain)
                .chartXAxis {
                    // Labels on meaningful days, centered under that day's bar.
                    AxisMarks(values: DashDayAxis.ticks(in: data.xDomain)) { value in
                        AxisTick(centered: false, length: 4, stroke: StrokeStyle(lineWidth: 1))
                            .foregroundStyle(TMDesign.quiet.opacity(0.6))
                        AxisValueLabel(centered: false, anchor: .top) {
                            if let date = value.as(Date.self) { DashDayAxisLabel(date: date, unit: axisUnit) }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5))
                            .foregroundStyle(Color.primary.opacity(0.14))
                        AxisValueLabel {
                            if let v = value.as(Double.self) {
                                let clamped = v.isFinite ? Int64(min(max(v.rounded(), 0), Double(Int64.max / 2))) : 0
                                Text(metric == .tokens ? Format.compact(clamped) : Format.moneyShort(v))
                                    .font(TMType.regular(TMType.caption))
                                    .tmMonospacedDigit()
                                    .foregroundStyle(TMDesign.quiet)
                            }
                        }
                    }
                }
                .chartOverlay { proxy in
                    GeometryReader { geo in
                        let plot = geo[proxy.plotAreaFrame]
                        // Each day owns an equal slice of the plot area, so the
                        // pointer maps to a day without asking the axis.
                        let dayWidth = plot.width / CGFloat(max(data.days, 1))
                        ZStack(alignment: .topLeading) {
                            Color.clear
                                .contentShape(Rectangle())
                                .onContinuousHover { phase in
                                    switch phase {
                                    case .active(let location):
                                        guard dayWidth > 0 else { hoveredDay = nil; return }
                                        let index = Int(floor((location.x - plot.origin.x) / dayWidth))
                                        let next = Self.dayKey(forIndex: index, in: data)
                                            .flatMap { byDay[$0] != nil ? $0 : nil }
                                        if hoveredDay != next { hoveredDay = next }
                                    case .ended:
                                        hoveredDay = nil
                                    }
                                }
                            if let key = hoveredDay, let segments = byDay[key],
                               let date = Self.date(fromDayKey: key) {
                                let index = Calendar.app.dateComponents(
                                    [.day], from: data.xDomain.lowerBound, to: date).day ?? 0
                                let centerX = plot.origin.x + (CGFloat(index) + 0.5) * dayWidth
                                let calloutWidth: CGFloat = 210
                                let gap: CGFloat = 10
                                let onRight = centerX + gap + calloutWidth <= geo.size.width
                                let xPos = onRight
                                    ? min(centerX + gap, max(0, geo.size.width - calloutWidth))
                                    : max(0, centerX - gap - calloutWidth)
                                dayCallout(key: key, segments: segments)
                                    .frame(width: calloutWidth)
                                    .offset(x: xPos, y: plot.origin.y + 4)
                                    .allowsHitTesting(false)
                            }
                        }
                    }
                }
                // The chart takes whatever height the window leaves.
                .frame(minHeight: 150, maxHeight: .infinity)
                .accessibilityLabel(metric == .tokens ? "Tokens per day" : "Estimated cost per day")
            }
        }
    }

    /// The hovered day, Health-style: a callout above the bar with the day's
    /// total and its split.
    private func dayCallout(key: Int64, segments: [ChartPoint]) -> some View {
        let total = segments.reduce(0) { $0 + $1.value }
        func text(_ v: Double) -> String {
            guard metric == .tokens else { return v > 0 ? Format.money(v) : "—" }
            let clamped = v.isFinite ? min(max(v, Double(Int64.min / 2)), Double(Int64.max / 2)) : 0
            return Format.compact(Int64(clamped))
        }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(Format.shortDayKey(key))
                    .font(TMType.regular(TMType.caption))
                    .foregroundStyle(TMDesign.quiet)
                Spacer(minLength: 0)
                Text(text(total))
                    .font(TMType.semibold(TMType.body))
                    .tmMonospacedDigit()
            }
            ForEach(segments.sorted { $0.value > $1.value }) { seg in
                HStack(spacing: 6) {
                    Circle().fill(seg.color).frame(width: 7, height: 7)
                    Text(seg.label)
                        .font(TMType.regular(TMType.caption))
                        .lineLimit(1)
                    Spacer(minLength: 12)
                    Text(text(seg.value))
                        .font(TMType.regular(TMType.caption))
                        .tmMonospacedDigit()
                        .foregroundStyle(TMDesign.quiet)
                }
            }
        }
        .padding(10)
        .frame(width: 210)
        .dashChartCallout()
    }

    // MARK: - Aggregate table

    private var aggTable: some View {
        let rows = Self.sortedAggregates(analysis?.aggregates ?? [], by: sort)
        return Group {
            if rows.isEmpty {
                Text("No data")
                    .font(TMType.regular(TMType.body))
                    .foregroundStyle(TMDesign.quiet)
            } else {
                // Up to six rows at full height; more scroll inside the card
                // so the chart keeps its share of the page.
                ScrollView(.vertical) { detailsGrid(rows) }
                    .overlayScrollers()
                    .frame(height: Self.detailsHeaderHeight
                           + CGFloat(min(rows.count, 6)) * Self.detailsRowHeight)
            }
        }
    }

    private static let detailsHeaderHeight: CGFloat = 26
    private static let detailsRowHeight: CGFloat = 38

    /// Strict weak ordering with deterministic tie-breaking by name; missing
    /// `cacheRate` values always sort last regardless of direction.
    nonisolated static func sortedAggregates(_ rows: [AggregateRow], by sort: TableSort?) -> [AggregateRow] {
        guard let sort else { return rows }
        return rows.sorted { a, b in
            switch sort.column {
            case .tokens:
                if a.tokens != b.tokens { return sort.ascending ? a.tokens < b.tokens : a.tokens > b.tokens }
            case .calls:
                if a.calls != b.calls { return sort.ascending ? a.calls < b.calls : a.calls > b.calls }
            case .cost:
                if a.cost != b.cost { return sort.ascending ? a.cost < b.cost : a.cost > b.cost }
            case .cache:
                switch (a.cacheRate, b.cacheRate) {
                case let (x?, y?) where x != y:
                    return sort.ascending ? x < y : x > y
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    break
                }
            }
            return a.name < b.name
        }
    }

    private func sortHeader(_ title: String, _ column: SortColumn) -> some View {
        let active = sort?.column == column
        let ascending = sort?.ascending ?? false
        return Button {
            sort = active
                ? TableSort(column: column, ascending: !ascending)
                : TableSort(column: column, ascending: false)
        } label: {
            // The title alone sets the width, so it ends where the numbers
            // under it end; the sort chevron hangs into the column gap.
            Text(title)
                .lineLimit(1)
                .overlay(alignment: .trailing) {
                    Image(systemName: active && ascending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .opacity(active ? 1 : 0)
                        .alignmentGuide(.trailing) { $0[.leading] - 3 }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(active ? (ascending ? "Ascending" : "Descending") : "")
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func detailsGrid(_ rows: [AggregateRow]) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 24) {
                Button { sort = nil } label: {
                    Text(displayGrouping == .byTool ? "Tool" : "Model")
                        .lineLimit(1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Reset to default ranking by tokens")
                .frame(maxWidth: .infinity, alignment: .leading)
                sortHeader("Tokens", .tokens)
                    .frame(width: 72, alignment: .trailing)
                sortHeader("Calls", .calls)
                    .frame(width: 64, alignment: .trailing)
                sortHeader("Cost", .cost)
                    .frame(width: 76, alignment: .trailing)
                sortHeader("Cache", .cache)
                    .frame(width: 56, alignment: .trailing)
                Text("Share")
                    .frame(width: 150, alignment: .leading)
            }
            .font(TMType.medium(TMType.caption))
            .foregroundStyle(TMDesign.quiet)
            .padding(.horizontal, 6)
            .frame(height: Self.detailsHeaderHeight, alignment: .top)

            ForEach(rows, id: \.name) { r in
                Divider()
                HStack(spacing: 24) {
                    HStack(spacing: 8) {
                        Circle().fill(r.color).frame(width: 8, height: 8)
                        Text(displayName(for: r.name))
                            .font(TMType.regular(TMType.body))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text(Format.compact(r.tokens))
                        .font(TMType.medium(TMType.body))
                        .frame(width: 72, alignment: .trailing)
                    Text(Format.count(r.calls))
                        .foregroundStyle(TMDesign.quiet)
                        .frame(width: 64, alignment: .trailing)
                    Text(r.cost > 0 ? Format.moneyShort(r.cost) : "—")
                        .foregroundStyle(TMDesign.quiet)
                        .frame(width: 76, alignment: .trailing)
                    Text(r.cacheRate.map { "\(Int(($0 * 100).rounded()))%" } ?? "—")
                        .foregroundStyle(TMDesign.quiet)
                        .frame(width: 56, alignment: .trailing)
                    HStack(spacing: 8) {
                        DashUsageBar(fillPercent: r.ratio * 100, tint: r.color, height: 5)
                            .frame(width: 84)
                        Text(String(format: "%.1f%%", r.ratio * 100))
                            .foregroundStyle(TMDesign.quiet)
                            .frame(width: 46, alignment: .trailing)
                    }
                    .frame(width: 150, alignment: .leading)
                }
                .font(TMType.regular(TMType.body))
                .tmMonospacedDigit()
                .padding(.horizontal, 6)
                .frame(height: Self.detailsRowHeight - 1)
                .contentShape(Rectangle())
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hoveredName == r.name ? Color.primary.opacity(0.05) : Color.clear)
                )
                .onHover { inside in
                    if inside { hoveredName = r.name }
                    else if hoveredName == r.name { hoveredName = nil }
                }
            }
        }
        .padding(.trailing, 4)
    }

    // MARK: - Legend

    private var legend: some View {
        // The chart's own scale, so every color on it is named here.
        let labels = analysis?.labels ?? []
        let colors = analysis?.colors ?? []
        return HStack(spacing: 14) {
            ForEach(Array(zip(labels, colors).enumerated()), id: \.offset) { _, item in
                HStack(spacing: 5) {
                    Circle().fill(item.1).frame(width: 8, height: 8)
                    Text(item.0)
                        .font(TMType.regular(TMType.caption))
                        .foregroundStyle(TMDesign.quiet)
                        .lineLimit(1)
                }
            }
        }
    }
}

/// One CSV line of the Analysis export.
struct AnalysisCSVRow: Equatable {
    let name: String
    let tokens: Int64
    let calls: Int64
    let cost: Double
    let ratio: Double

    /// One row per raw model id (never merged by display name), most-used
    /// first, so an export can be matched back to the logs and price table.
    static func perModelID(
        _ aggs: [(day: Int64, model: String, input: Int64, output: Int64, cacheRead: Int64, cost: Double, count: Int64, totalTokens: Int64, cacheWrite: Int64)]
    ) -> [AnalysisCSVRow] {
        var tokens: [String: Int64] = [:], calls: [String: Int64] = [:], cost: [String: Double] = [:]
        for m in aggs {
            tokens[m.model, default: 0] += m.totalTokens
            calls[m.model, default: 0] += max(m.count, 0)
            cost[m.model, default: 0] += max(m.cost, 0)
        }
        let total = tokens.values.reduce(0, +)
        return tokens.filter { $0.value > 0 || (calls[$0.key] ?? 0) > 0 }
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map { id, t in
                AnalysisCSVRow(name: id, tokens: t, calls: calls[id] ?? 0, cost: cost[id] ?? 0,
                               ratio: total > 0 ? Double(t) / Double(total) : 0)
            }
    }
}
