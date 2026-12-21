import AppKit
import SwiftUI

/// Deterministic state machine for AppState snapshot requests. Keeping time
/// and generation policy here makes watchdog overlap semantics testable
/// without timers, queues, or a live SwiftUI application.
struct RefreshCoordinator {
    struct Request: Equatable {
        let generation: UInt64
        let restartedByWatchdog: Bool
    }

    struct Rerun: Equatable {
        let manual: Bool
        let requested: Bool
    }

    private(set) var isInFlight = false
    private(set) var startedAt: CFAbsoluteTime = 0
    private(set) var generation: UInt64 = 0
    private var pendingManual = false
    private var pendingRefresh = false

    mutating func request(manual: Bool, now: CFAbsoluteTime,
                          watchdogSeconds: CFAbsoluteTime) -> Request? {
        var restartedByWatchdog = false
        if isInFlight {
            if now - startedAt > watchdogSeconds {
                isInFlight = false
                pendingManual = false
                pendingRefresh = false
                restartedByWatchdog = true
            } else {
                if manual { pendingManual = true }
                pendingRefresh = true
                return nil
            }
        }
        isInFlight = true
        startedAt = now
        generation &+= 1
        return Request(generation: generation,
                       restartedByWatchdog: restartedByWatchdog)
    }

    mutating func finish(generation candidate: UInt64) -> Rerun? {
        guard candidate == generation else { return nil }
        isInFlight = false
        let rerun = Rerun(manual: pendingManual, requested: pendingRefresh)
        pendingManual = false
        pendingRefresh = false
        return rerun
    }
}

/// Main-thread UI state. All aggregates arrive as a background-computed
/// Snapshot from UsageQueryService — refresh() never queries the DB directly.
@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    private struct UIState {
        var today: Database.ToolTotals
        var week: Database.ToolTotals
        var month: Database.ToolTotals
        var all: Database.ToolTotals
        var todayTokens: Int64
        var weekTokens: Int64
        var monthTokens: Int64
        var allTokens: Int64
        var byToolToday: [Database.ToolTotals]
        var byToolWeek: [Database.ToolTotals]
        var byToolMonth: [Database.ToolTotals]
        var byToolAll: [Database.ToolTotals]
        var apiValueToday: Double
        var apiValueWeek: Double
        var apiValueMonth: Double
        var apiValueAll: Double
        var costToday: UsageQueryService.CostQuality
        var costWeek: UsageQueryService.CostQuality
        var costMonth: UsageQueryService.CostQuality
        var costAll: UsageQueryService.CostQuality
        var modelAggs: [Database.ModelAgg]
        var modelAggsToday: [Database.ModelAgg]
        var modelAggsMonth: [Database.ModelAgg]
        var modelAggsAll: [Database.ModelAgg]
        var heatmap: [Int64: Int64]
        var heatmapCost: [Int64: Double]
        var subscriptions: [Database.Subscription]
        var orCreditSamples: [(ts: Int64, value: Double)]
        var deepSeekBalanceSamples: [String: [(ts: Int64, value: Double)]]
        var lastScan: Int64
        var snapshotFetchedAt: Int64

        init() {
            let zero = Database.ToolTotals(tool: "all", input: 0, output: 0,
                                           cacheRead: 0, cacheWrite: 0, cost: 0, count: 0)
            let quality = UsageQueryService.CostQuality(estimated: 0, actual: 0)
            today = zero; week = zero; month = zero; all = zero
            todayTokens = 0; weekTokens = 0; monthTokens = 0; allTokens = 0
            byToolToday = []; byToolWeek = []; byToolMonth = []; byToolAll = []
            apiValueToday = 0; apiValueWeek = 0; apiValueMonth = 0; apiValueAll = 0
            costToday = quality; costWeek = quality; costMonth = quality; costAll = quality
            modelAggs = []; modelAggsToday = []; modelAggsMonth = []; modelAggsAll = []
            heatmap = [:]; heatmapCost = [:]; subscriptions = []
            orCreditSamples = []; deepSeekBalanceSamples = [:]
            lastScan = 0; snapshotFetchedAt = 0
        }
    }
    @Published private var state = UIState()
    /// True only while a USER-initiated refresh is in flight.
    @Published private(set) var manualRefreshing = false
    /// Set at launch and after a recovery attempt.
    @Published private(set) var databaseProblem: Database.OpenProblem?
    /// Monotonic revision bumped whenever snapshot data, database state, or
    /// billing/reset settings change so secondary Dashboard views always reload.
    @Published private(set) var dataRevision: UInt64 = 0

    // Read-only views of `state`; every write goes through refresh()'s
    // single `state = next` publish.
    var today: Database.ToolTotals { state.today }
    var week: Database.ToolTotals { state.week }
    var month: Database.ToolTotals { state.month }
    var all: Database.ToolTotals { state.all }
    var todayTokens: Int64 { state.todayTokens }
    var weekTokens: Int64 { state.weekTokens }
    var monthTokens: Int64 { state.monthTokens }
    var allTokens: Int64 { state.allTokens }
    var byToolToday: [Database.ToolTotals] { state.byToolToday }
    var byToolWeek: [Database.ToolTotals] { state.byToolWeek }
    var byToolMonth: [Database.ToolTotals] { state.byToolMonth }
    var byToolAll: [Database.ToolTotals] { state.byToolAll }
    var apiValueToday: Double { state.apiValueToday }
    var apiValueWeek: Double { state.apiValueWeek }
    var apiValueMonth: Double { state.apiValueMonth }
    var apiValueAll: Double { state.apiValueAll }
    var costToday: UsageQueryService.CostQuality { state.costToday }
    var costWeek: UsageQueryService.CostQuality { state.costWeek }
    var costMonth: UsageQueryService.CostQuality { state.costMonth }
    var costAll: UsageQueryService.CostQuality { state.costAll }
    var modelAggs: [Database.ModelAgg] { state.modelAggs }
    var modelAggsToday: [Database.ModelAgg] { state.modelAggsToday }
    var modelAggsMonth: [Database.ModelAgg] { state.modelAggsMonth }
    var modelAggsAll: [Database.ModelAgg] { state.modelAggsAll }
    var heatmap: [Int64: Int64] { state.heatmap }
    var heatmapCost: [Int64: Double] { state.heatmapCost }
    var subscriptions: [Database.Subscription] { state.subscriptions }
    var lastScan: Int64 { state.lastScan }
    var snapshotFetchedAt: Int64 { state.snapshotFetchedAt }

    /// In-memory OpenRouter spend since `start`, computed from the snapshot's
    /// preloaded samples so SwiftUI views never touch SQLite during `body`.
    func openRouterSpend(since start: Int64, current: Double? = nil) -> Double {
        OpenRouterSpend.since(start, samples: state.orCreditSamples, current: current)
    }

    func orCreditSamples(since start: Int64) -> [(ts: Int64, value: Double)] {
        state.orCreditSamples.filter { $0.ts >= start }
    }

    func deepSeekBalanceSamples(currency: String, since start: Int64) -> [(ts: Int64, value: Double)] {
        (state.deepSeekBalanceSamples[currency] ?? []).filter { $0.ts >= start }
    }

    private var publishedRevision: UUID?
    private var refreshTimer: Timer?
    private var refreshCoordinator = RefreshCoordinator()
    /// When the in-flight snapshot load started. A load older than the
    /// watchdog threshold counts as stuck so the next refresh can retry;
    /// otherwise refreshInFlight stays true forever, every didCollect and
    /// timer refresh is coalesced away, and the popover freezes.
    private static let refreshWatchdogSeconds: CFAbsoluteTime = 10
    private var popoverVisible = false
    private var dashboardVisible = false
    private var foreground = false

    private init() {
        for name in [TMNotifications.popoverVisibility, TMNotifications.dashboardVisibility] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let visible = (note.object as? Bool) ?? false
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    var forceFullSnapshot = false
                    if name == TMNotifications.popoverVisibility {
                        self.popoverVisible = visible
                    } else {
                        forceFullSnapshot = visible && !self.dashboardVisible
                        self.dashboardVisible = visible
                    }
                    self.updateForeground(forceFullSnapshot: forceFullSnapshot)
                }
            }
        }
        NotificationCenter.default.addObserver(forName: Database.didResetState, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                UsageQueryService.shared.invalidateAllCaches { [weak self] in
                    guard let self else { return }
                    self.dataRevision &+= 1
                    self.refresh()
                }
            }
        }
        NotificationCenter.default.addObserver(forName: CollectorEngine.didCollect, object: nil, queue: nil) { [weak self] note in
            // Change-driven: refresh only when the scan found new data, so idle
            // scans do not run a full aggregation every second.
            if let receipt = note.object as? CollectorEngine.ScanReceipt,
               receipt.turns == 0, receipt.sessions == 0 { return }
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
        NotificationCenter.default.addObserver(forName: Database.subscriptionsDidChange, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        NotificationCenter.default.addObserver(forName: TMNotifications.usagePeriodSettingsChanged, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
    }

    func start() {
        databaseProblem = Database.shared.openProblem
        refresh()
        updateForeground()
    }

    /// Foreground = popover expanded or dashboard window visible. While the
    /// user is looking, keep the existing 5s snapshot cadence and refresh
    /// immediately on activation. When everything is hidden, retain a slower
    /// cadence as a fallback; the collector's didCollect notification still
    /// refreshes immediately when new data lands.
    private func updateForeground(forceFullSnapshot: Bool = false) {
        let fg = popoverVisible || dashboardVisible
        // At launch both flags are false. The missing timer is the signal that
        // the initial background cadence still needs to be installed.
        if fg == foreground && refreshTimer != nil {
            if forceFullSnapshot {
                refresh()
            }
            return
        }
        foreground = fg
        if let t = refreshTimer {
            t.invalidate()
            refreshTimer = nil
        }
        // Safety-net polling: didCollect already refreshes on new data; the
        // timer covers missed notifications and cache races (5s / 30s).
        let interval = TMRefreshPolicy.snapshotInterval(foreground: fg)
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
        t.tolerance = interval * 0.1
        RunLoop.main.add(t, forMode: .common)
        refreshTimer = t
        if fg {
            refresh() // activation moment: show the latest numbers instantly
        }
    }

    /// Coalesced: at most one background snapshot in flight.
    /// `manual` marks user-initiated refreshes (toolbar button) so the
    /// spinner shows only for those.
    func refresh(manual: Bool = false) {
        if manual && !manualRefreshing { manualRefreshing = true }
        guard let request = refreshCoordinator.request(
            manual: manual,
            now: CFAbsoluteTimeGetCurrent(),
            watchdogSeconds: Self.refreshWatchdogSeconds
        ) else { return }
        let generation = request.generation
        if request.restartedByWatchdog, DebugLog.enabled {
            NSLog("[ToastMonitor][refresh] watchdog reset inFlight")
        }
        if DebugLog.enabled {
            NSLog("[ToastMonitor][refresh] enter fg=%d popover=%d dashboard=%d",
                  foreground ? 1 : 0, popoverVisible ? 1 : 0, dashboardVisible ? 1 : 0)
        }

        let publish: (UsageQueryService.LightSnapshot, UsageQueryService.Snapshot?) -> Void = {
            [weak self] light, complete in
            guard let self, self.refreshCoordinator.generation == generation else { return }
            guard self.publishedRevision != light.revision else { return }
            self.publishedRevision = light.revision
            var next = self.state
            next.today = light.today
            next.week = light.week
            next.month = light.month
            next.all = light.all
            next.todayTokens = light.todayTokens
            next.weekTokens = light.weekTokens
            next.monthTokens = light.monthTokens
            next.allTokens = light.allTokens
            next.byToolToday = light.byToolToday
            next.byToolWeek = light.byToolWeek
            next.byToolMonth = light.byToolMonth
            next.byToolAll = light.byToolAll
            next.modelAggs = light.modelAggsWeek
            next.modelAggsToday = light.modelAggsToday
            next.modelAggsMonth = light.modelAggsMonth
            next.modelAggsAll = light.modelAggsAll
            next.costToday = light.costToday
            next.costWeek = light.costWeek
            next.costMonth = light.costMonth
            next.costAll = light.costAll
            next.apiValueToday = light.apiValueToday
            next.apiValueWeek = light.apiValueWeek
            next.apiValueMonth = light.apiValueMonth
            next.apiValueAll = light.apiValueAll
            next.subscriptions = light.subscriptions
            next.orCreditSamples = light.orCreditSamples
            next.deepSeekBalanceSamples = light.deepSeekBalanceSamples
            next.lastScan = light.lastScan
            next.snapshotFetchedAt = light.fetchedAt
            if let complete {
                next.heatmap = complete.heatmap
                next.heatmapCost = complete.heatmapCost
            }
            self.state = next
            self.dataRevision &+= 1
            if DebugLog.enabled {
                NSLog("[ToastMonitor][refresh] publish today=%lld (codex %lld) turns=%d",
                      light.todayTokens,
                      (light.byToolToday.first { $0.tool == "codex" }?.input ?? 0)
                        + (light.byToolToday.first { $0.tool == "codex" }?.output ?? 0),
                      light.byToolToday.reduce(0) { $0 + $1.count })
            }
        }

        let configuration = UsagePeriodSettings.shared.configuration
        if dashboardVisible {
            UsageQueryService.shared.loadSnapshot(configuration: configuration) { [weak self] snap in
                guard let self else { return }
                publish(snap.light, snap)
                self.finishRefresh(generation: generation)
            }
        } else {
            UsageQueryService.shared.loadLightSnapshot(configuration: configuration) { [weak self] light in
                guard let self else { return }
                publish(light, nil)
                self.finishRefresh(generation: generation)
            }
        }
    }

    /// The user asked for fresh numbers: every source's poller, together. Each
    /// client keeps its own opt-in and backoff checks.
    func refreshAllSources() {
        DeepSeekBillingClient.shared.refresh(force: true, bypassBackoff: true)
        refresh(manual: true)
        CollectorEngine.shared.scheduleScan(force: true)
        OpenRouterClient.shared.refresh(force: true)
        OpenCodeGoClient.shared.refresh(force: true)
        CodexQuotaClient.shared.refresh(force: true)
        ClaudeQuotaClient.shared.refresh(force: true)
        if AccountConnection.commandCode { CommandCodeQuotaClient.shared.refresh(force: true) }
        GrokQuotaClient.shared.refresh(force: true)
        AntigravityQuotaClient.shared.refresh(force: true)
        HermesRemoteClient.shared.poll()
        DeviceSync.shared.syncAll()
    }

    /// Re-reads everything after the store was replaced.
    func databaseWasReplaced() {
        PerfCollector.resetCaches()
        CollectorEngine.shared.resetCaches()
        UsageQueryService.shared.invalidateAllCaches()
        MenuBarFontSettings.shared.reloadFromDatabase()
        UsagePeriodSettings.shared.reloadFromDatabase()
        QuotaAlertManager.shared.reloadFromDatabase()
        CodexBillingModeCoordinator.shared.reloadFromDatabase()
        CodexQuotaClient.shared.reloadFromDatabase()
        ClaudeQuotaClient.shared.reloadFromDatabase()
        GrokQuotaClient.shared.reloadFromDatabase()
        AntigravityQuotaClient.shared.reloadFromDatabase()
        HermesRemoteClient.shared.reloadConfiguration()
        databaseProblem = Database.shared.openProblem
        dataRevision &+= 1
        NotificationCenter.default.post(name: TMNotifications.databaseReplaced, object: nil)
        refresh(manual: true)
        CollectorEngine.shared.scheduleScan(force: true)
    }

    private func finishRefresh(generation: UInt64) {
        guard let rerun = refreshCoordinator.finish(generation: generation) else { return }
        if !rerun.manual { manualRefreshing = false }
        if rerun.manual || rerun.requested {
            refresh(manual: rerun.manual)
        }
    }
}
