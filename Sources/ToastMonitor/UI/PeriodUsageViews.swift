import SwiftUI

// Logic the popover and the dashboard both draw from, so the same period
// never shows two different figures.

/// What the user actually paid in a period: local billed turns, OpenRouter's
/// account spend, subscriptions spread over their cycle, and DeepSeek's
/// account billing (which replaces the matching local cost).
@MainActor
struct PeriodSpend {
    let slot: UsagePeriodSlot
    let configuration: UsagePeriodConfiguration
    let app: AppState
    let openRouter: OpenRouterClient
    let deepseek: DeepSeekBillingClient
    let cnyPerUSD: Double
    var now = Date()

    private var cost: UsageQueryService.CostQuality { app.usage(slot).cost }

    private var deepseekSpend: DeepSeekBilling.Spend? {
        deepseek.spend(for: slot, configuration: configuration, now: now)
    }

    /// Everything but DeepSeek's account billing.
    private var localUSD: Double {
        // OpenRouter's usage_daily/weekly/monthly fields are UTC windows.
        // Local billed spend uses the user's calendar period, so this takes
        // the rise in cumulative credits_usage since that start.
        let start = configuration.range(for: slot, now: now).start
        let account = app.openRouterSpend(since: start, current: openRouter.state.creditsUsage)
        // With the account connected its own figure already contains the
        // OpenRouter turns tools logged locally; never add both.
        let routed = openRouter.hasKey ? max(account, cost.openrouterActual) : cost.openrouterActual
        return max(0, cost.actual - cost.openrouterActual) + routed
            + SubscriptionMath.amortized(slot: slot, configuration: configuration,
                                         subscriptions: app.subscriptions, now: now)
    }

    var text: String {
        DeepSeekBilling.combinedSpend(localUSD: localUSD, coveredLocalUSD: cost.deepseekActual,
                                      spend: deepseekSpend, cnyPerUSD: cnyPerUSD)
    }

    /// DeepSeek account billing belongs in `text` but has not landed (or is
    /// stale) for this period. `All Time` never fetches a DeepSeek billing
    /// window, so it is never pending.
    var deepseekPending: Bool {
        slot != .all
            && deepseek.state.kind == .platform
            && (deepseekSpend == nil
                || deepseek.stale(deepseek.state.spendUpdated, error: deepseek.state.spendError, now: now))
    }
}

/// Ranks models by what the reader sees. The same model can be used by
/// several tools or logged under several ids ("deepseek-v4-flash" and
/// "deepseek/deepseek-v4-flash"), so rows merge by display name.
enum ModelRanking {
    struct Result {
        /// Largest first.
        let ranked: [(name: String, value: Int64)]
        let providers: [String: String]

        func colors() -> [String: Color] {
            TMDesign.modelColors(for: ranked.map(\.name), providersByDisplayName: providers)
        }
    }

    static func rank<Rows: Sequence>(_ rows: Rows) -> Result where Rows.Element == (model: String, value: Int64) {
        var totals: [String: Int64] = [:]
        var providers: [String: String] = [:]
        for row in rows {
            let name = ModelName.display(row.model)
            totals[name, default: 0] += row.value
            if providers[name] == nil || providers[name] == ModelProvider.other {
                providers[name] = ModelProvider.name(for: row.model)
            }
        }
        let ranked = totals.map { (name: $0.key, value: $0.value) }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.name < $1.name }
        return Result(ranked: ranked, providers: providers)
    }

    /// By tokens; rows without any are left out.
    static func rank(_ aggs: [Database.ModelAgg]) -> Result {
        rank(aggs.lazy.map {
            (model: $0.model, value: ToolKind.totalTokens(tool: $0.tool, input: $0.input, output: $0.output,
                                                          cacheRead: $0.cacheRead))
        }.filter { $0.value > 0 })
    }
}

/// The activity heatmap's grid: `count` week columns of seven day keys, the
/// last one being this week.
@MainActor
enum HeatmapWeeks {
    private static var cache: [Int: (key: String, weeks: [[Int64?]])] = [:]

    /// `future` stands in for the days of this week still to come.
    static func weeks(_ count: Int, now: Date, configuration: UsagePeriodConfiguration,
                      future: Int64?) -> [[Int64?]] {
        // Year and time zone are part of the key: the app can stay open over
        // New Year, and a zone change moves every day boundary.
        let key = "\(Calendar.app.dayKey(for: now))-\(TimeZone.current.identifier)-\(configuration.weekStart.rawValue)"
        if let cached = cache[count], cached.key == key { return cached.weeks }
        let calendar = configuration.configuredCalendar()
        let weekStart = configuration.startOfConfiguredWeek(now, calendar: calendar)
        let weeks = (0..<count).map { week in
            (0..<7).map { day -> Int64? in
                guard let date = calendar.date(byAdding: .day, value: (week - count + 1) * 7 + day, to: weekStart)
                else { return nil }
                return date > now ? future : calendar.dayKey(for: date)
            }
        }
        cache[count] = (key, weeks)
        return weeks
    }
}

/// Usage bar: fills rightward to the selected used or remaining percentage,
/// in the service's color at every usage level.
///
/// With a time mark, solid color runs to whichever comes first, usage or
/// elapsed time; the stretch between the two is one step lighter. Behind
/// time it is a darker track (headroom); past time it is a paler fill
/// (using the window faster than it passes). Either way the solid edge is
/// the time mark, so it never disappears under the fill.
struct UsageBar: View {
    /// 0…100.
    let fillPercent: Double
    let tint: Color
    var height: CGFloat = 6
    var trackOpacity = 0.09
    /// 0…1 share of the window's time already passed; nil draws a plain gauge.
    var elapsed: Double?

    var body: some View {
        let fill = min(max(fillPercent / 100, 0), 1)
        GeometryReader { geo in
            let fillWidth = fill > 0 ? max(geo.size.width * fill, height) : 0
            let timeWidth = elapsed.map { $0 > 0 ? max(geo.size.width * min($0, 1), height) : 0 }
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(trackOpacity))
                if let timeWidth, fillWidth > timeWidth {
                    Capsule()
                        .fill(tint.opacity(0.45))
                        .frame(width: fillWidth)
                    Capsule()
                        .fill(tint)
                        .frame(width: timeWidth)
                } else {
                    if let timeWidth, timeWidth > 0 {
                        Capsule()
                            .fill(Color.primary.opacity(0.12))
                            .frame(width: timeWidth)
                    }
                    Capsule()
                        .fill(tint)
                        .frame(width: fillWidth)
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// The system value-selection control: a capsule `NSSegmentedControl`, with
/// the `tabs` role on macOS 27 for the draggable Liquid Glass selection.
/// SwiftUI's own segmented picker still draws the flat pre-Liquid Glass bezel.
///
/// Set its size with `.environment(\.controlSize, …)`: SwiftUI writes the
/// environment's size into a represented control on every update, so a size
/// set on the control itself is reset and re-applied, and visibly jumps.
struct SegmentedControl<Value: Hashable>: NSViewRepresentable {
    @Binding var selection: Value
    let options: [Value]
    let title: (Value) -> String
    /// Draws icons instead; `title` then names them.
    var symbol: ((Value) -> String)?
    let accessibilityName: String
    /// Takes the width it is offered and claims none of its own. The
    /// popover's period labels are wider than a card (366 pt), and once the
    /// panel measured its content's ideal width that pushed every card past
    /// the panel's right inset.
    var fillsWidth = false

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let target = context.coordinator
        let action = #selector(Coordinator.selectionChanged(_:))
        let control: NSSegmentedControl
        if let symbol {
            control = NSSegmentedControl(
                images: options.map {
                    NSImage(systemSymbolName: symbol($0), accessibilityDescription: title($0)) ?? NSImage()
                },
                trackingMode: .selectOne, target: target, action: action)
            for (index, option) in options.enumerated() {
                control.setToolTip(title(option), forSegment: index)
            }
        } else {
            control = NSSegmentedControl(labels: options.map(title), trackingMode: .selectOne,
                                         target: target, action: action)
        }
        if fillsWidth {
            control.segmentDistribution = .fillEqually
            control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        } else {
            control.segmentDistribution = .fit
        }
        control.selectedSegment = selectedIndex
        if #available(macOS 26.0, *) {
            control.borderShape = .capsule
        }
        if #available(macOS 27.0, *) {
            control.role = .tabs
        }
        control.setAccessibilityLabel(accessibilityName)
        return control
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView control: NSSegmentedControl,
                      context: Context) -> CGSize? {
        guard fillsWidth else { return nil }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 0
        return CGSize(width: width, height: control.intrinsicContentSize.height)
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        if symbol == nil {
            for (index, option) in options.enumerated() where index < control.segmentCount {
                let label = title(option)
                if control.label(forSegment: index) != label {
                    control.setLabel(label, forSegment: index)
                    control.invalidateIntrinsicContentSize()
                }
            }
        }
        if control.selectedSegment != selectedIndex {
            control.selectedSegment = selectedIndex
        }
    }

    private var selectedIndex: Int {
        options.firstIndex(of: selection) ?? 0
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: SegmentedControl

        init(parent: SegmentedControl) { self.parent = parent }

        @objc func selectionChanged(_ sender: NSSegmentedControl) {
            guard parent.options.indices.contains(sender.selectedSegment) else { return }
            parent.selection = parent.options[sender.selectedSegment]
        }
    }
}

extension View {
    /// The system's size for a page-level value selection: extra-large
    /// (36 pt) on macOS 26 and later, large (28 pt) before.
    func primarySegmentedSize() -> some View {
        if #available(macOS 26.0, *) {
            return environment(\.controlSize, .extraLarge)
        }
        return environment(\.controlSize, .large)
    }
}
