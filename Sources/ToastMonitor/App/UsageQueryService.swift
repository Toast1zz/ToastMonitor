import Foundation

/// Off-main-thread aggregation facade.
/// UI state loads one Snapshot per refresh; no view touches the DB directly
/// for aggregates, and no long query ever runs on the main thread.
final class UsageQueryService: @unchecked Sendable {
    static let shared = UsageQueryService()

    private let database: Database
    private let queue: DispatchQueue

    struct CostQuality: Sendable {
        var estimated: Double
        var actual: Double
        var deepseekActual: Double = 0
        var openrouterActual: Double = 0
    }

    /// Fields needed by the status bar and popover. Dashboard-only model and
    /// calendar data is intentionally absent so a lightweight refresh never
    /// performs the annual aggregation queries.
    /// Everything shown for one period.
    struct PeriodUsage: Sendable {
        var totals: Database.ToolTotals = aggregate([])
        /// `byTool`'s tokens, the off-Mac Claude estimate included.
        var tokens: Int64 = 0
        var byTool: [Database.ToolTotals] = []
        var models: [Database.ModelAgg] = []
        var cost = CostQuality(estimated: 0, actual: 0)
        /// All tools' turns (Hermes included) at API list prices.
        var apiValue: Double = 0
    }

    struct LightSnapshot: Sendable {
        var periods: [UsagePeriodSlot: PeriodUsage] = [:]
        var subscriptions: [Database.Subscription] = []
        var orCreditSamples: [(ts: Int64, value: Double)] = []
        var deepSeekBalanceSamples: [String: [(ts: Int64, value: Double)]] = [:]
        var lastScan: Int64 = 0
        var fetchedAt: Int64 = 0
        let revision = UUID()

        subscript(slot: UsagePeriodSlot) -> PeriodUsage { periods[slot] ?? PeriodUsage() }
    }

    /// Complete dashboard snapshot. `light` is computed once and reused,
    /// avoiding a second round of status/popover aggregate work.
    struct Snapshot: Sendable {
        var light: LightSnapshot
        var heatmap: [Int64: Int64]
        var heatmapCost: [Int64: Double]
    }

    /// Snapshot cache keyed by dataVersionKey: while the DB is unchanged,
    /// polling and didCollect refreshes reuse it instead of re-aggregating.
    private var cachedLight: (key: String, snapshot: LightSnapshot)?
    private var cachedSnapshot: (key: String, snapshot: Snapshot)?
    /// Daily aggregate / heatmap cache, same keying, so the popover's
    /// minute ticker does not rerun the 371-day GROUP BY.
    private var cachedDailyAggs: (key: String, aggs: [Database.DayAgg])?
    private var cachedDailyAggsByModel: (key: String, aggs: [(day: Int64, model: String, input: Int64, output: Int64, cacheRead: Int64, cost: Double, count: Int64, totalTokens: Int64, cacheWrite: Int64)])?
    private var cachedPerfPoints: (key: String, points: [PerfPoint])?
    /// Estimated Claude tokens used outside this Mac. Recomputed only when a
    /// new quota sample lands or every 5 minutes — not on every new turn,
    /// since it scans all local Claude turns since the first sample. Keep
    /// `dataVersionKey` out of the key; a rebuild or restore clears it.
    private var cachedElsewhere: (key: String, estimate: ClaudeNonLocalEstimator.TokenEstimate?)?
    private var lightComputations = 0
    private var fullComputations = 0
    private var dailyComputations = 0
    private var elsewhereComputations = 0

    private let currentDate: @Sendable () -> Date

    init(database: Database = .shared,
         queue: DispatchQueue = DispatchQueue(label: "toastmonitor.queries", qos: .userInitiated),
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.database = database
        self.queue = queue
        self.currentDate = now
    }

    struct CacheDiagnostics: Equatable {
        let lightComputations: Int
        let fullComputations: Int
        let dailyComputations: Int
        let elsewhereComputations: Int
    }

    func cacheDiagnostics() -> CacheDiagnostics {
        queue.sync {
            CacheDiagnostics(lightComputations: lightComputations,
                             fullComputations: fullComputations,
                             dailyComputations: dailyComputations,
                             elsewhereComputations: elsewhereComputations)
        }
    }

    /// Drop usage aggregates after a setting that changes their meaning commits.
    /// Queue ordering ensures an already-running query cannot repopulate stale
    /// snapshots after this invalidation. Completion runs on the main actor.
    func invalidateBillingModeCaches(completion: @escaping @MainActor @Sendable () -> Void) {
        queue.async {
            self.cachedLight = nil
            self.cachedSnapshot = nil
            self.cachedDailyAggs = nil
            self.cachedDailyAggsByModel = nil
            DispatchQueue.main.async { completion() }
        }
    }

    func invalidateAllCaches(completion: (@MainActor @Sendable () -> Void)? = nil) {
        queue.async {
            self.cachedLight = nil
            self.cachedSnapshot = nil
            self.cachedDailyAggs = nil
            self.cachedDailyAggsByModel = nil
            self.cachedPerfPoints = nil
            self.cachedElsewhere = nil
            if let completion {
                DispatchQueue.main.async { completion() }
            }
        }
    }
    func loadSnapshot(configuration: UsagePeriodConfiguration = UsagePeriodConfiguration(),
                      completion: @escaping @MainActor @Sendable (Snapshot) -> Void) {
        queue.async {
            let now = self.currentDate()
            let key = self.cacheKey(configuration: configuration, now: now)
            if let c = self.cachedSnapshot, c.key == key {
                DispatchQueue.main.async { completion(c.snapshot) }
                return
            }
            let snap = self.compute(configuration: configuration, now: now)
            self.cachedSnapshot = (key, snap)
            self.cachedLight = (key, snap.light)
            DispatchQueue.main.async { completion(snap) }
        }
    }
    func loadLightSnapshot(configuration: UsagePeriodConfiguration = UsagePeriodConfiguration(),
                           completion: @escaping @MainActor @Sendable (LightSnapshot) -> Void) {
        queue.async {
            let now = self.currentDate()
            let key = self.cacheKey(configuration: configuration, now: now)
            if DebugLog.enabled {
                NSLog("[ToastMonitor][query] light key=%@ cached=%@", key, self.cachedLight?.key ?? "-")
            }
            if let c = self.cachedLight, c.key == key {
                DispatchQueue.main.async { completion(c.snapshot) }
                return
            }
            let snap = self.computeLight(configuration: configuration, now: now)
            self.cachedLight = (key, snap)
            DispatchQueue.main.async { completion(snap) }
        }
    }

    func loadDailyAggs(days: Int, completion: @escaping @MainActor @Sendable ([Database.DayAgg]) -> Void) {
        queue.async {
            let now = self.currentDate()
            let key = "\(self.cacheKey(configuration: .init(), now: now))|days=\(days)"
            if let c = self.cachedDailyAggs, c.key == key {
                DispatchQueue.main.async { completion(c.aggs) }
                return
            }
            let aggs = self.database.dailyAggregates(days: days, now: now)
            self.dailyComputations += 1
            self.cachedDailyAggs = (key, aggs)
            DispatchQueue.main.async { completion(aggs) }
        }
    }


    /// One year of day (yyyymmdd) -> primary tokens for the popover. The
    /// dashboard gets its heatmap from AppState's complete snapshot; the
    /// popover only refreshes the light snapshot, so it queries this itself.
    func loadHeatmap(days: Int = 371, completion: @escaping @MainActor @Sendable ([Int64: Int64]) -> Void) {
        loadDailyAggs(days: days) { aggs in
            completion(Self.buildHeatmap(aggs: aggs))
        }
    }

    func loadTurnsWithQuality(sessionTool: String, sessionID: String,
                              completion: @escaping @MainActor @Sendable ([(ts: Int64, model: String?, input: Int64, output: Int64, cacheRead: Int64, cacheWrite: Int64, cost: Double, costQuality: String)]) -> Void) {
        queue.async {
            let turns = self.database.turnsWithQuality(sessionTool: sessionTool, sessionID: sessionID)
            DispatchQueue.main.async { completion(turns) }
        }
    }

    func loadSessions(tool: ToolKind?, search: String = "", sort: Database.SessionSortOrder = .newest,
                      limit: Int = 500,
                      completion: @escaping @MainActor @Sendable ([Database.SessionRow], Int) -> Void) {
        queue.async {
            let sessions = self.database.sessions(tool: tool, search: search, sort: sort, limit: limit)
            let total = self.database.sessionCount(tool: tool, search: search)
            DispatchQueue.main.async { completion(sessions, total) }
        }
    }

    func loadPerfPoints(days: Int, completion: @escaping @MainActor @Sendable ([PerfPoint]) -> Void) {
        queue.async {
            let todayKey = Calendar.app.dayKey(for: self.currentDate())
            let key = "\(self.database.dataVersionKey())|day=\(todayKey)|days=\(days)"
            if let c = self.cachedPerfPoints, c.key == key {
                DispatchQueue.main.async { completion(c.points) }
                return
            }
            let points = self.database.perfPoints(days: days)
            self.cachedPerfPoints = (key, points)
            DispatchQueue.main.async { completion(points) }
        }
    }

    /// Days from the first recorded turn through today, at least one.
    func loadAllTimeDays(completion: @escaping @MainActor @Sendable (Int) -> Void) {
        queue.async {
            let calendar = Calendar.app
            let today = calendar.startOfDay(for: self.currentDate())
            let days = self.database.firstTurnTs().map { ts -> Int in
                let first = calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(ts)))
                return (calendar.dateComponents([.day], from: first, to: today).day ?? 0) + 1
            } ?? 1
            let clamped = max(days, 1)
            DispatchQueue.main.async { completion(clamped) }
        }
    }

    func loadDailyAggsByModel(days: Int, completion: @escaping @MainActor @Sendable ([(day: Int64, model: String, input: Int64, output: Int64, cacheRead: Int64, cost: Double, count: Int64, totalTokens: Int64, cacheWrite: Int64)]) -> Void) {
        queue.async {
            let now = self.currentDate()
            let key = "\(self.cacheKey(configuration: .init(), now: now))|days=\(days)"
            if let c = self.cachedDailyAggsByModel, c.key == key {
                DispatchQueue.main.async { completion(c.aggs) }
                return
            }
            let aggs = self.database.dailyAggregatesByModel(days: days, now: now)
            self.cachedDailyAggsByModel = (key, aggs)
            DispatchQueue.main.async { completion(aggs) }
        }
    }
    private func cacheKey(configuration: UsagePeriodConfiguration, now: Date) -> String {
        let nowTs = Int64(now.timeIntervalSince1970)
        let settled = elsewhereSettledKey(now: nowTs)
        let futureTick = database.hasTurnsAfter(nowTs) ? "f:\(nowTs)" : "p"
        return "\(database.dataVersionKey())|\(settled)|\(futureTick)|\(configuration.cacheKey(now: now))"
    }

    /// The newest quota interval joins the estimate once its ingest margin
    /// passes. No DB write marks that moment, so it has to be in the keys.
    private func elsewhereSettledKey(now: Int64) -> String {
        database.claudeQuotaSampleLatestTs() <= now - ClaudeNonLocalEstimator.ingestMarginSeconds
            ? "settled" : "pending"
    }

    private func computeLight(configuration: UsagePeriodConfiguration,
                              now: Date) -> LightSnapshot {
        lightComputations += 1
        let nowTs = Int64(now.timeIntervalSince1970)
        // Claude usage that left no local transcript (Cowork, claude.ai,
        // other machines), estimated from the shared quota, joins the token
        // totals and the per-source rows as its own labelled row. The other
        // figures (calls, input/output split, cost) stay local-only.
        let elsewhere = claudeElsewhereEstimate(now: nowTs)
        var periods: [UsagePeriodSlot: PeriodUsage] = [:]
        for slot in UsagePeriodSlot.allCases {
            let range = configuration.range(for: slot, now: now)
            // The grouped rows already contain every total; deriving the
            // period's totals avoids another aggregate scan.
            let local = database.totalsByTool(from: range.start, to: range.end)
            var byTool = local
            if let tokens = elsewhere?.tokens(from: range.start, to: range.end), tokens > 0 {
                byTool.append(Database.ToolTotals(tool: ClaudeNonLocalEstimator.estimateToolLabel,
                                                  input: tokens, output: 0, cacheRead: 0,
                                                  cacheWrite: 0, cost: 0, count: 0))
            }
            let cost = database.costBreakdown(from: range.start, to: range.end)
            periods[slot] = PeriodUsage(
                totals: Self.aggregate(local),
                tokens: Self.totalTokens(byTool),
                byTool: byTool,
                models: database.modelAggregates(from: range.start, to: range.end),
                cost: CostQuality(estimated: cost.estimated, actual: cost.actual,
                                  deepseekActual: cost.deepseekActual, openrouterActual: cost.openrouterActual),
                apiValue: database.apiValue(from: range.start, to: range.end))
        }
        let dsBalances: [String: [(ts: Int64, value: Double)]] = [
            "CNY": database.deepSeekBalances(currency: "CNY", since: nowTs - BalanceRunway.lookback),
            "USD": database.deepSeekBalances(currency: "USD", since: nowTs - BalanceRunway.lookback),
        ]
        return LightSnapshot(
            periods: periods,
            subscriptions: database.subscriptions(),
            orCreditSamples: database.orCreditUsage(since: 0),
            deepSeekBalanceSamples: dsBalances,
            lastScan: database.lastScanTime(),
            fetchedAt: nowTs)
    }

    private func compute(configuration: UsagePeriodConfiguration, now: Date) -> Snapshot {
        fullComputations += 1
        let light = computeLight(configuration: configuration, now: now)
        let annualAggs = database.dailyAggregates(days: 371, now: now)
        return Snapshot(
            light: light,
            // The overview renders 53 weeks (up to 371 calendar days).
            heatmap: Self.buildHeatmap(aggs: annualAggs),
            heatmapCost: Self.buildCostHeatmap(aggs: annualAggs))
    }

    /// Caller runs on `queue`.
    private func claudeElsewhereEstimate(now: Int64) -> ClaudeNonLocalEstimator.TokenEstimate? {
        let key = "\(database.claudeQuotaSampleMarker())|\(elsewhereSettledKey(now: now))|\(now / 300)"
        if let cached = cachedElsewhere, cached.key == key { return cached.estimate }
        elsewhereComputations += 1
        let samples = database.claudeQuotaSamples(since: now - Database.claudeQuotaSampleRetention)
        let estimate = ClaudeNonLocalEstimator.tokenEstimate(
            samples: samples,
            localIntervalTotals: database.claudeLocalIntervalTotals(samples: samples),
            now: now)
        cachedElsewhere = (key, estimate)
        return estimate
    }

    private static func aggregate(_ rows: [Database.ToolTotals]) -> Database.ToolTotals {
        rows.reduce(Database.ToolTotals(tool: "all", input: 0, output: 0,
                                        cacheRead: 0, cacheWrite: 0, cost: 0, count: 0)) {
            Database.ToolTotals(tool: "all", input: $0.input + $1.input,
                                output: $0.output + $1.output,
                                cacheRead: $0.cacheRead + $1.cacheRead,
                                cacheWrite: $0.cacheWrite + $1.cacheWrite,
                                cost: $0.cost + $1.cost,
                                count: $0.count + $1.count)
        }
    }

    /// Primary token measure: input + output + cache reads (Codex input
    /// already includes cache reads; see ToolKind.totalTokens).
    private static func totalTokens(_ rows: [Database.ToolTotals]) -> Int64 {
        rows.reduce(Int64(0)) { $0 + (ToolKind(rawValue: $1.tool)?.totalTokens($1) ?? ($1.input + $1.output)) }
    }

    /// day(yyyymmdd) -> primary tokens (see totalTokens), for the last 371 days.
    private static func buildHeatmap(aggs: [Database.DayAgg]) -> [Int64: Int64] {
        var out: [Int64: Int64] = [:]
        for a in aggs {
            out[a.day, default: 0] += ToolKind(rawValue: a.tool)?.totalTokens(input: a.input, output: a.output, cacheRead: a.cacheRead)
                ?? (a.input + a.output)
        }
        return out
    }

    /// day(yyyymmdd) -> cost, for the last 371 days (estimate semantics).
    private static func buildCostHeatmap(aggs: [Database.DayAgg]) -> [Int64: Double] {
        var out: [Int64: Double] = [:]
        for a in aggs {
            out[a.day, default: 0] += a.cost
        }
        return out
    }
}
