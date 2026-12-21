import AppKit
import Combine
import Foundation
import Network

enum MonotonicClock {
    /// Continuous monotonic uptime (advances across system sleep on Darwin).
    static func now() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }
}

/// Failure backoff shared by the quota clients: after a failed refresh the
/// next attempt waits 1, 2, 4, 8, then 15 minutes; a success resets the
/// schedule. Measured on continuous monotonic time so sleep advances backoff.
struct RefreshBackoff {
    private var delay: TimeInterval = 0
    private(set) var nextAllowed: TimeInterval = 0

    func isWaiting(now: TimeInterval = MonotonicClock.now()) -> Bool { now < nextAllowed }
    var isWaiting: Bool { isWaiting() }

    mutating func failed(now: TimeInterval = MonotonicClock.now()) {
        delay = min(max(delay, 60), 15 * 60)
        nextAllowed = now + delay
        delay *= 2
    }

    mutating func succeeded() {
        delay = 0
        nextAllowed = 0
    }

    /// Lifts the current wait but keeps the delay, so another failure
    /// continues the schedule instead of starting over.
    mutating func allowNow() { nextAllowed = 0 }
}

/// Detects the moment the network comes back after being unavailable.
/// The first report only records the starting state.
struct NetworkRecovery {
    private var satisfied: Bool?

    mutating func update(satisfied now: Bool) -> Bool {
        defer { satisfied = now }
        return now && satisfied == false
    }
}

/// One shared path monitor for every quota client. Posts `didRecover` on the
/// main queue when the network becomes usable again, so clients waiting out
/// a failure backoff (offline errors during a Wi-Fi switch) retry at once
/// instead of sitting on stale numbers for up to 15 minutes.
final class NetworkRecoveryMonitor: @unchecked Sendable {
    static let didRecover = Notification.Name("tmNetworkDidRecover")
    static let shared = NetworkRecoveryMonitor()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "ToastMonitor.NetworkRecoveryMonitor")
    private var recovery = NetworkRecovery()

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            // Runs on `queue`, so `recovery` is never touched concurrently.
            guard self.recovery.update(satisfied: path.status == .satisfied) else { return }
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didRecover, object: nil)
            }
        }
        monitor.start(queue: queue)
    }
}

/// Refresh timer for a quota client: the foreground cadence while the
/// popover or dashboard is visible, the background cadence otherwise, and an
/// immediate refresh when either becomes visible, the Mac wakes or the
/// network comes back. Main thread only.
@MainActor
final class ForegroundPoller {
    private var popoverVisible = false
    private var dashboardVisible = false
    private var foreground = false
    private var timer: Timer?
    private var tick: (() -> Void)?
    private var onWake: (() -> Void)?
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []

    init() {
        for name in [TMNotifications.popoverVisibility, TMNotifications.dashboardVisibility] {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let visible = (note.object as? Bool) ?? false
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if name == TMNotifications.popoverVisibility {
                        self.popoverVisible = visible
                    } else {
                        self.dashboardVisible = visible
                    }
                    self.update()
                }
            }
            observers.append(token)
        }
        let wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.tick != nil else { return }
                if let onWake = self.onWake {
                    onWake()
                } else if self.foreground {
                    self.tick?()
                }
            }
        }
        workspaceObservers.append(wakeToken)
        // Network recovery lifts the failure backoff exactly like a wake.
        _ = NetworkRecoveryMonitor.shared
        let recoveryToken = NotificationCenter.default.addObserver(
            forName: NetworkRecoveryMonitor.didRecover, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.tick != nil else { return }
                if let onWake = self.onWake {
                    onWake()
                } else {
                    self.tick?()
                }
            }
        }
        observers.append(recoveryToken)
    }

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        for token in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
    }

    /// Installs the timer; `tick` runs on the main thread on every fire.
    func start(onWake: (() -> Void)? = nil, tick: @escaping () -> Void) {
        self.onWake = onWake
        guard self.tick == nil else { return }
        self.tick = tick
        update()
    }

    private func update() {
        guard let tick else { return }
        let fg = popoverVisible || dashboardVisible
        // The first call installs the timer even though visibility is unchanged.
        guard fg != foreground || timer == nil else { return }
        foreground = fg
        timer?.invalidate()
        let t = Timer(timeInterval: TMRefreshPolicy.quotaInterval(foreground: fg), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick?()
            }
        }
        t.tolerance = TMRefreshPolicy.quotaInterval(foreground: fg) * 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
        if fg { tick() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        tick = nil
        onWake = nil
        foreground = false
    }
}


/// Serialize preference changes and discard superseded completions, including
/// completions from a store that has since been restored.
@MainActor
final class QuotaPreferenceWriter: ObservableObject {
    private var revision = 0
    @Published private(set) var saving = false
    @Published private(set) var error: String?
    private(set) var requested = false

    func invalidate() {
        revision &+= 1
        saving = false
        error = nil
    }

    func save(key: String, on: Bool, defaultOn: Bool = false, database: Database = .shared,
              completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        revision &+= 1
        requested = on
        saving = true
        error = nil
        let ticket = revision
        let scope = database.cacheScopeID
        let value: String? = on == defaultOn ? nil : (on ? "1" : "0")
        SettingsWriteQueue.shared.async { [weak self] in
            let saved = database.inTransaction {
                database.cacheScopeID == scope && database.setSetting(key, value)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revision == ticket else { return }
                self.saving = false
                guard database.cacheScopeID == scope else { return }
                if !saved {
                    self.error = on ? "Could not save. Quota reading stayed off."
                        : "Stopped for this session. Could not save. Retry before restarting."
                }
                completion(saved)
            }
        }
    }
}
