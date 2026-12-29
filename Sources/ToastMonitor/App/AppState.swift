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

    /// One value, so a refresh publishes once.
    private struct UIState {
        var light = UsageQueryService.LightSnapshot()
        var heatmap: [Int64: Int64] = [:]
        var heatmapCost: [Int64: Double] = [:]
    }
    @Published private var state = UIState()
    /// True only while a USER-initiated refresh is in flight.
    @Published private(set) var manualRefreshing = false
    /// Set at launch and after a recovery attempt.
    @Published private(set) var databaseProblem: Database.OpenProblem?
    /// Monotonic revision bumped whenever snapshot data, database state, or
    /// billing/reset settings change so secondary Dashboard views always reload.
    @Published private(set) var dataRevision: UInt64 = 0

    func usage(_ slot: UsagePeriodSlot) -> UsageQueryService.PeriodUsage { state.light[slot] }
    var subscriptions: [Database.Subscription] { state.light.subscriptions }
    var lastScan: Int64 { state.light.lastScan }
    var fetchedAt: Int64 { state.light.fetchedAt }
    var heatmap: [Int64: Int64] { state.heatmap }
    var heatmapCost: [Int64: Double] { state.heatmapCost }

    /// In-memory OpenRouter spend since `start`, computed from the snapshot's
    /// preloaded samples so SwiftUI views never touch SQLite during `body`.
    func openRouterSpend(since start: Int64, current: Double? = nil) -> Double {
        OpenRouterSpend.since(start, samples: state.light.orCreditSamples, current: current)
    }

    func orCreditSamples(since start: Int64) -> [(ts: Int64, value: Double)] {
        state.light.orCreditSamples.filter { $0.ts >= start }
    }

    func deepSeekBalanceSamples(currency: String, since start: Int64) -> [(ts: Int64, value: Double)] {
        (state.light.deepSeekBalanceSamples[currency] ?? []).filter { $0.ts >= start }
    }

    private var publishedRevision: UUID?
    private var refreshTimer: Timer?
    private var refreshCoordinator = RefreshCoordinator()
    /// When the in-flight snapshot load started. A load older than the
    /// watchdog threshold counts as stuck so the next refresh can retry;
    /// otherwise the coordinator stays in flight forever, every didCollect and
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
            next.light = light
            if let complete {
                next.heatmap = complete.heatmap
                next.heatmapCost = complete.heatmapCost
            }
            self.state = next
            self.dataRevision &+= 1
            if DebugLog.enabled {
                NSLog("[ToastMonitor][refresh] publish today=%lld (codex %lld) turns=%d",
                      light[.today].tokens,
                      (light[.today].byTool.first { $0.tool == "codex" }?.input ?? 0)
                        + (light[.today].byTool.first { $0.tool == "codex" }?.output ?? 0),
                      light[.today].byTool.reduce(0) { $0 + $1.count })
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
        if AccountConnection.vercel { VercelTokenPassClient.shared.refresh(force: true) }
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
