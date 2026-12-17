import AppKit
import Foundation
import Combine

/// Claude subscription quota via the OAuth usage endpoint that Claude Code's
/// own status line is fed from: reads the OAuth access token Claude Code
/// already stored on this machine (never persisted anywhere in ToastMonitor
/// beyond the throttle/cache bookkeeping below) and GETs
/// https://api.anthropic.com/api/oauth/usage.
///
/// The endpoint is undocumented and not an officially supported integration
/// point — Anthropic's Consumer Terms restrict OAuth tokens from Free/Pro/Max
/// accounts to Claude Code and claude.ai. This client cannot make that
/// restriction go away; it only avoids making the traffic look worse than it
/// has to: off by default (opt-in via `setEnabled`), a conservative request
/// cadence, a cross-launch cooldown so an app restart can't reset a real
/// server-side backoff, and Retry-After-aware jittered backoff on failure.
/// Modeled after the polling discipline documented by community tools that
/// hit the same endpoint (e.g. github.com/Javis603/token-monitor).
///
/// Parsing is deliberately tolerant: window names and percent/reset field
/// names are each matched against the spellings seen in the wild, and
/// anything unrecognised leaves the state empty rather than producing a
/// guessed number.
@MainActor
final class ClaudeQuotaClient: ObservableObject {
    static let shared = ClaudeQuotaClient()
    static let maxResponseBytes = 10_000_000

    /// One rate-limit window as reported by the usage endpoint.
    struct Window: Equatable, Codable {
        var label: String      // "5h" | "weekly" | "weekly Opus"
        var usedPercent: Int   // 0...100
        var resetAt: Int64?    // unix seconds
    }

    struct State {
        var configured = false
        var planType: String?
        var fiveHour: Window?
        var sevenDay: Window?
        var sevenDayOpus: Window?
        var lastSync: Int64 = 0
        var error: String?
        /// When the next request is allowed (unix seconds; 0 = now), so the
        /// row can say when a failed fetch will be retried.
        var retryAt: TimeInterval = 0

        /// The window(s) besides the weekly one that are close enough to
        /// exhaustion to be worth flagging (5h and, rarely, a weekly-Opus
        /// window). The popover shows weekly as the primary number and
        /// these underneath, so a critical 5h window still needs its own
        /// signal — this is what puts the star on the row.
        var hasCriticalSecondaryWindow: Bool {
            [fiveHour, sevenDayOpus].compactMap { $0 }.contains { $0.usedPercent > 80 }
        }
    }

    /// Opt-in: unlike Go/OpenRouter/Command Code, this source needs no
    /// credentials the user has to paste — it reads Claude Code's login the
    /// moment it's built. Given the ToS ambiguity around third-party use of
    /// that login, requiring an explicit switch makes "this is running"
    /// something the user chose, not something that shipped on by default.
    @Published private(set) var enabled = false
    @Published private(set) var state = State()

    /// README screenshots only (`--demo`): shows made-up numbers instead of
    /// fetching anything.
    func showDemo(_ demo: State) {
        isDemo = true
        loadedPersistedState = true
        enabled = true
        state = demo
    }
    /// Set by `showDemo`; a demo client never fetches, so nothing real can
    /// replace the made-up numbers.
    private var isDemo = false

    private var timer: Timer?
    private var started = false
    private var inFlight = false
    private var refreshGeneration: UInt64 = 0

    /// Consecutive-failure counter driving the backoff schedule (reset on
    /// any success). Wall-clock based and persisted, not systemUptime-based,
    /// so a relaunch cannot discard a server-imposed backoff.
    private var backoffAttempt = 0
    private var backoffIsRateLimited = false
    private var nextAllowedRefresh: TimeInterval = 0
    /// Last attempt time (success or failure), independent of the backoff
    /// above. This is the soft cooldown that keeps passive triggers (app
    /// launch, the periodic timer, popover/dashboard becoming visible) from
    /// stacking into a burst — a `force: true` caller (the explicit refresh
    /// button) bypasses only this, never the real backoff.
    private var lastAttemptAt: TimeInterval = 0

    private let session: URLSession
    /// Retained because URLSession delegates are weak.
    private let redirectBlocker = NoRedirectDelegate()
    private let credentialLoader: @Sendable () -> Credentials?
    private let cliRefresher: @Sendable (@escaping @Sendable () -> Bool) -> CLIRenewalOutcome

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        session = URLSession(configuration: cfg, delegate: redirectBlocker, delegateQueue: nil)
        credentialLoader = { Self.loadCredentials() }
        cliRefresher = { ClaudeCLIRefresher.refresh(renewed: $0) }
        observeForeground()
    }

    private var persistsState = true

    init(forTestingWithConfiguration cfg: URLSessionConfiguration,
         credentialLoader: @escaping @Sendable () -> Credentials? = { nil },
         cliRefresher: @escaping @Sendable (@escaping @Sendable () -> Bool) -> CLIRenewalOutcome = { _ in .failed("test stub") }) {
        session = URLSession(configuration: cfg, delegate: redirectBlocker, delegateQueue: nil)
        self.credentialLoader = credentialLoader
        self.cliRefresher = cliRefresher
        loadedPersistedState = true
        persistsState = false
        enabled = true
    }

    var rejectedTokenForTesting: String? { rejectedToken }
    var hasPendingRenewalRetryForTesting: Bool { renewalRetry.hasPendingForTesting }
    var renewalFailuresForTesting: Int { renewalRetry.failures }

    func setForegroundForTesting(_ visible: Bool) {
        popoverVisible = visible
        if visible {
            foreground = true
        } else {
            updateForeground()
        }
    }

    func setErrorForTesting(_ message: String?) {
        state.error = message
    }

    func simulateRenewalFailureForTesting(outcome: CLIRenewalOutcome?) {
        renewalFailed(outcome: outcome)
    }

    func requestUsageForTesting(accessToken: String) {
        refreshGeneration &+= 1
        requestUsage(accessToken: accessToken, generation: refreshGeneration)
    }

    /// The store opens in the background at launch, and anything that touches
    /// `shared` before then would read an empty settings cache. Saved state is
    /// read on first start/toggle instead, like the other quota clients.
    private var loadedPersistedState = false

    private func loadPersistedStateIfNeeded() {
        guard !loadedPersistedState else { return }
        loadedPersistedState = true
        guard persistsState else { return }
        lastAttemptAt = 0
        backoffAttempt = 0
        backoffIsRateLimited = false
        nextAllowedRefresh = 0
        state = State()
        let now = Date().timeIntervalSince1970
        enabled = Database.shared.setting(Self.enabledSettingKey) == "1"
        if let raw = Database.shared.setting(Self.lastAttemptSettingKey),
           let v = TimeInterval(raw), v.isFinite, v >= 0 {
            lastAttemptAt = min(v, now)
        }
        if let raw = Database.shared.setting(Self.backoffUntilSettingKey),
           let v = TimeInterval(raw), v.isFinite, v >= 0 {
            if v <= now + 24 * 3600 {
                nextAllowedRefresh = v
                state.retryAt = v
            } else {
                nextAllowedRefresh = 0
                state.retryAt = 0
                persistSetting(Self.backoffUntilSettingKey, nil)
            }
        }
        loadCache()
    }

    // MARK: - Enable/disable

    nonisolated static let enabledSettingKey = "claude_quota_enabled"

    let preferenceWriter = QuotaPreferenceWriter()

    func setEnabled(_ on: Bool) {
        loadPersistedStateIfNeeded()
        guard persistsState else { applyEnabled(on); return }
        guard on != enabled || preferenceWriter.saving || preferenceWriter.error != nil else { return }
        if !on { applyEnabled(false) }
        preferenceWriter.save(key: Self.enabledSettingKey, on: on) { [weak self] saved in
            if saved && on { self?.applyEnabled(true) }
        }
    }

    func reloadFromDatabase() {
        preferenceWriter.invalidate()
        guard persistsState, !isDemo else { return }
        refreshGeneration &+= 1
        inFlight = false
        renewalRetry.reset()
        rejectedToken = nil
        loadedPersistedState = false
        loadPersistedStateIfNeeded()
        applyEnabled(enabled)
    }

    private func applyEnabled(_ on: Bool) {
        enabled = on
        if on {
            started = false
            start()
        } else {
            started = false
            timer?.invalidate()
            timer = nil
            foreground = false
            refreshGeneration &+= 1 // orphan any in-flight request's completion
            inFlight = false
            renewalRetry.reset()
            rejectedToken = nil
            state = State()
        }
    }

    // MARK: - Foreground-gated polling

    private var popoverVisible = false
    private var dashboardVisible = false
    private var foreground = false

    private func updateForeground() {
        guard enabled else { return }
        let fg = popoverVisible || dashboardVisible
        guard fg != foreground || (fg && timer == nil) else { return }
        foreground = fg
        if fg {
            startTimer(interval: Self.foregroundInterval)
            let needsImmediate = state.error != nil || state.lastSync == 0 || renewalRetry.failures > 0
            if needsImmediate { Self.clearSecurityToolBlock() }
            refresh(force: needsImmediate)
        } else {
            // No background API polling when healthy: nobody is looking at the
            // numbers. Keep any in-progress login renewal (`renewalRetry`)
            // alive, though, so closing the panel doesn't strand the login.
            timer?.invalidate()
            timer = nil
        }
    }

    private func observeForeground() {
        for name in [TMNotifications.popoverVisibility, TMNotifications.dashboardVisibility] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let visible = (note.object as? Bool) ?? false
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if name == TMNotifications.popoverVisibility {
                        self.popoverVisible = visible
                    } else {
                        self.dashboardVisible = visible
                    }
                    self.updateForeground()
                }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.enabled,
                      (self.foreground || self.state.error != nil || self.renewalRetry.failures > 0 || self.rejectedToken != nil) else { return }
                Self.clearSecurityToolBlock()
                if !self.backoffIsRateLimited {
                    self.clearBackoff()
                }
                self.refresh(force: true)
            }
        }
    }

    func start() {
        loadPersistedStateIfNeeded()
        guard enabled, !started else { return }
        started = true
        refresh()
        updateForeground()
    }

    private func startTimer(interval: TimeInterval) {
        timer?.invalidate()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    // MARK: - Refresh

    /// Passive cadence once foregrounded (app launch, popover/dashboard open,
    /// the timer): 5 minutes, matching the default community tools converged
    /// on for this same endpoint. No separate background interval — see
    /// updateForeground.
    static let foregroundInterval: TimeInterval = 5 * 60
    /// Minimum spacing between passive attempts, independent of the timer —
    /// this is what stops four different call sites (launch, timer,
    /// popover/dashboard appearing) from adding up to a burst.
    private static let minPassiveInterval: TimeInterval = 3 * 60

    private let renewalRetry = CLIRenewalRetry()
    /// The token the usage API last refused. Held in memory only.
    private var rejectedToken: String?

    /// True when the saved login can't be used until something replaces it.
    nonisolated static func needsRenewal(_ credentials: Credentials, rejectedToken: String?,
                                         now: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
        if let expiresAt = credentials.expiresAt, expiresAt <= now { return true }
        return credentials.accessToken == rejectedToken
    }

    private func renewalFailed(outcome: CLIRenewalOutcome?) {
        let rejected = rejectedToken != nil
        renewalRetry.schedule(counting: outcome != .throttled) { [weak self] in
            guard let self else { return }
            self.refresh(force: true, renewing: true,
                         retestRejected: self.renewalRetry.shouldRetestRejectedToken)
        }
        if renewalRetry.shouldReport {
            state.error = rejected
                ? "Claude login expired — run claude /login to restore"
                : "Login expired — run claude in Terminal"
        }
    }

    /// - Parameters:
    ///   - force: bypasses only the soft passive-cooldown above (used by the
    ///     explicit "Refresh" button); a real server-imposed backoff from
    ///     `nextAllowedRefresh` still applies even when forced.
    ///   - renewing: a retry of a failed login renewal. Runs through any
    ///     backoff, which covers the usage API and not the CLI, so the retry
    ///     can't stop; the usage API still waits for the backoff to end.
    func refresh(force: Bool = false, renewing: Bool = false, retestRejected: Bool = false) {
        guard enabled, !isDemo else { return }
        if inFlight {
            if renewing {
                renewalRetry.schedule(counting: false) { [weak self] in
                    guard let self else { return }
                    self.refresh(force: true, renewing: true,
                                 retestRejected: self.renewalRetry.shouldRetestRejectedToken)
                }
            }
            return
        }
        let now = Date().timeIntervalSince1970
        if !force && !renewing && renewalRetry.hasActiveRetry { return }
        guard renewing || now >= nextAllowedRefresh else { return }
        if !force, lastAttemptAt > 0, now - lastAttemptAt < Self.minPassiveInterval { return }

        if (force && !renewing) || (renewing && renewalRetry.failures > 0 && renewalRetry.failures % 3 == 0) {
            Self.clearSecurityToolBlock()
        }
        inFlight = true
        refreshGeneration &+= 1
        let generation = refreshGeneration

        // Credential lookup touches disk (and possibly the Keychain); never
        // on the main actor.
        let effectiveRejected = retestRejected ? nil : rejectedToken
        let loader = credentialLoader
        let refresher = cliRefresher
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var credentials = loader()
            var outcome: CLIRenewalOutcome?
            if let creds = credentials, Self.needsRenewal(creds, rejectedToken: effectiveRejected) {
                // Rather than give up immediately, delegate to the real
                // `claude` CLI (see ClaudeCLIRefresher) and let its own
                // startup sequence refresh the token, then re-read whatever
                // it wrote. This blocks for up to ~25s, which is exactly why
                // it happens here and not on the main actor.
                outcome = refresher {
                    loader().map { !Self.needsRenewal($0, rejectedToken: effectiveRejected) } ?? false
                }
                credentials = loader()
            }
            let resolved = credentials
            let attempted = outcome
            Task { @MainActor [weak self] in
                guard let self, self.refreshGeneration == generation else { return }
                guard let resolved else {
                    self.inFlight = false
                    if attempted != nil { self.persistLastAttempt(Date().timeIntervalSince1970) }
                    let denied = Self.lastReadWasDenied
                    let expectedLogin = renewing || self.state.configured || self.state.lastSync > 0 || denied || self.renewalRetry.failures > 0
                    if self.renewalRetry.loginUnreadable(renewing: expectedLogin, outcome: attempted, retry: { [weak self] in
                        self?.refresh(force: true, renewing: true)
                    }) { return }
                    // A denied read means the login is there and neither this
                    // app nor /usr/bin/security may decrypt it — telling the
                    // user to log in again would send them down the wrong path.
                    self.state.configured = denied
                    self.state.error = denied
                        ? "Claude login unreadable (Keychain denied access)"
                        : "Claude login not found (run claude /login to restore)"
                    return
                }
                self.state.configured = true
                if Self.needsRenewal(resolved, rejectedToken: effectiveRejected) {
                    self.persistLastAttempt(Date().timeIntervalSince1970)
                    // Still unusable even after attempting a CLI-delegated
                    // refresh (no `claude` binary found, one Gatekeeper would
                    // block, the probe couldn't complete in time, or the login
                    // is genuinely gone).
                    self.inFlight = false
                    self.renewalFailed(outcome: attempted)
                    return
                }
                if self.state.planType == nil {
                    self.state.planType = resolved.subscriptionType
                }
                guard Date().timeIntervalSince1970 >= self.nextAllowedRefresh else {
                    self.inFlight = false
                    if renewing || self.renewalRetry.failures > 0 {
                        self.renewalRetry.schedule(counting: false) { [weak self] in
                            guard let self else { return }
                            self.refresh(force: true, renewing: true,
                                         retestRejected: self.renewalRetry.shouldRetestRejectedToken)
                        }
                    }
                    return
                }
                self.persistLastAttempt(Date().timeIntervalSince1970)
                self.requestUsage(accessToken: resolved.accessToken, generation: generation,
                                  usedCLI: attempted != nil)
            }
        }
    }

    struct Credentials: Sendable {
        var accessToken: String
        var expiresAt: Int64?      // unix seconds
        var subscriptionType: String?
    }

    /// Claude Code keeps its OAuth blob either in ~/.claude/.credentials.json
    /// or, on macOS, in the login Keychain under "Claude Code-credentials".
    /// Recent Claude Code versions write only to the Keychain on macOS, so
    /// the file can be left behind stale (a revoked token that never gets
    /// cleaned up) while the Keychain holds the current one. Both sources
    /// are read and the one with the later expiry — i.e. the more recent
    /// login/refresh — wins, rather than trusting whichever happens to be
    /// tried first.
    private nonisolated static func loadCredentials() -> Credentials? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let path = home.appendingPathComponent(".claude/.credentials.json").path
        let fromFile = (try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap(parseCredentials)
        let fromKeychain = keychainCredentials().flatMap(parseCredentials)
        switch (fromFile, fromKeychain) {
        case (let f?, let k?):
            // Missing expiresAt can't be compared; prefer whichever has one.
            switch (f.expiresAt, k.expiresAt) {
            case (let fe?, let ke?): return fe >= ke ? f : k
            case (nil, .some): return k
            default: return f
            }
        case (let f?, nil): return f
        case (nil, let k?): return k
        case (nil, nil): return nil
        }
    }

    /// Service name of the login-keychain item Claude Code stores its OAuth
    /// blob in. Not ours: we only ever read it.
    nonisolated static let claudeKeychainService = "Claude Code-credentials"
    nonisolated static let maxCredentialBytes = 1_000_000

    /// Set when the credential item exists but nothing was allowed to read
    /// it without asking the user, so `refresh` can say "re-authorize"
    /// instead of the misleading "login not found".
    nonisolated private static let denialLock = NSLock()
    nonisolated(unsafe) private static var _lastReadWasDenied = false
    nonisolated static var lastReadWasDenied: Bool {
        denialLock.lock(); defer { denialLock.unlock() }; return _lastReadWasDenied
    }
    private nonisolated static func recordDenial(_ denied: Bool) {
        denialLock.lock(); _lastReadWasDenied = denied; denialLock.unlock()
    }

    /// Read the raw Claude Code credential blob from the login Keychain.
    ///
    /// Never interactive. The item belongs to Claude Code; ToastMonitor is in
    /// its ACL only while an earlier "Always Allow" still stands, and in
    /// practice that authorization does not stay put — a one-time "Allow"
    /// never persists at all, and Claude Code rewrites the item several times
    /// a day as it refreshes the token. An interactive read would raise a
    /// login-keychain password sheet from a background poll; instead an
    /// unauthorized read fails and `securityToolCredentials` recovers.
    private nonisolated static func keychainCredentials() -> Data? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: claudeKeychainService,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        let (status, item) = KeychainStore.withoutUserInteraction { () -> (OSStatus, CFTypeRef?) in
            var out: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &out)
            return (status, out)
        }
        if status == errSecSuccess, let data = item as? Data, data.count <= maxCredentialBytes {
            recordDenial(false)
            return data
        }
        guard KeychainStore.authorizationFailures.contains(status) else {
            recordDenial(false)
            return nil
        }
        guard let borrowed = securityToolCredentials() else {
            recordDenial(true)
            return nil
        }
        recordDenial(false)
        return borrowed
    }

    /// Fall back to `/usr/bin/security`, which is permanently trusted for
    /// that item: Claude Code both creates and updates it by shelling out to
    /// exactly this binary, so the tool re-earns its ACL entry on every token
    /// refresh — the entry that keeps falling off is ours, not its. Reading
    /// through it therefore stays silent without asking the user to
    /// re-authorize ToastMonitor after every refresh, and without touching
    /// the item's ACL (rewriting Claude Code's own access to fix our access
    /// would be the wrong trade).
    ///
    /// The secret comes back on stdout; nothing secret is ever in argv.
    private nonisolated static func securityToolCredentials() -> Data? {
        guard !securityToolBlocked() else { return nil }
        let result = runCapturing(path: securityToolPath,
                                  arguments: ["find-generic-password", "-s", claudeKeychainService, "-w"],
                                  timeout: securityToolTimeout,
                                  maxBytes: maxCredentialBytes)
        if result.timedOut {
            // `security` outlives the timeout when it sits on a password sheet
            // of its own — the very thing we are here to avoid — or when the
            // Mac is briefly busy. Rest the route for a while, not for the
            // rest of this launch: that left the login unreadable for days.
            markSecurityToolBlocked()
            return nil
        }
        // `security -w` terminates the value with a newline; SecItem does not.
        guard var data = result.data else { return nil }
        while let last = data.last, last == 0x0A || last == 0x0D { data.removeLast() }
        return data.isEmpty ? nil : data
    }

    nonisolated static let securityToolPath = "/usr/bin/security"
    /// Generous next to a ~10ms keychain hit, short enough that a sheet we
    /// failed to predict is gone before it can be typed into.
    nonisolated static let securityToolTimeout: TimeInterval = 3

    nonisolated private static let securityToolLock = NSLock()
    nonisolated(unsafe) private static var securityToolBlockedUntil: TimeInterval = 0
    nonisolated static let securityToolRest: TimeInterval = 15 * 60
    nonisolated static func securityToolBlocked(now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        securityToolLock.lock(); defer { securityToolLock.unlock() }; return now < securityToolBlockedUntil
    }
    nonisolated static func markSecurityToolBlocked(now: TimeInterval = Date().timeIntervalSince1970) {
        securityToolLock.lock(); securityToolBlockedUntil = now + securityToolRest; securityToolLock.unlock()
    }
    nonisolated static func clearSecurityToolBlock() {
        securityToolLock.lock(); securityToolBlockedUntil = 0; securityToolLock.unlock()
    }

    /// Runs `path` and returns its stdout, or `timedOut` if it is still alive
    /// after `timeout` — in which case it is killed rather than waited on.
    /// Output past `maxBytes` is refused rather than truncated: a partial
    /// credential blob would parse as garbage, not as an error.
    nonisolated static func runCapturing(path: String, arguments: [String],
                                         timeout: TimeInterval,
                                         maxBytes: Int) -> (data: Data?, timedOut: Bool) {
        guard FileManager.default.isExecutableFile(atPath: path) else { return (nil, false) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return (nil, false) }

        // Draining on another queue with an incremental byte cap: a child
        // parked on a sheet would otherwise wedge this thread inside read(2),
        // and oversized stdout is rejected without buffering unbounded memory.
        final class OutputBox: @unchecked Sendable {
            private let lock = NSLock()
            var data = Data()
            var overflowed = false
            func set(_ data: Data, overflowed: Bool) {
                lock.lock(); self.data = data; self.overflowed = overflowed; lock.unlock()
            }
            func get() -> (Data, Bool) {
                lock.lock(); defer { lock.unlock() }; return (data, overflowed)
            }
        }
        let box = OutputBox()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            let reader = pipe.fileHandleForReading
            var collected = Data()
            var exceeded = false
            while let chunk = try? reader.read(upToCount: 65_536), !chunk.isEmpty {
                if collected.count + chunk.count > maxBytes {
                    exceeded = true
                    if process.isRunning {
                        process.terminate()
                        Darwin.kill(process.processIdentifier, SIGKILL)
                    }
                    try? reader.close()
                    break
                }
                collected.append(chunk)
            }
            box.set(collected, overflowed: exceeded)
            drained.signal()
        }
        if drained.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if drained.wait(timeout: .now() + 1) == .timedOut {
                if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
                _ = drained.wait(timeout: .now() + 1)
            }
            process.waitUntilExit()
            return (nil, true)
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return (nil, false) }
        let (data, wasOverflowed) = box.get()
        guard !wasOverflowed, !data.isEmpty, data.count <= maxBytes else { return (nil, false) }
        return (data, false)
    }

    nonisolated static func parseCredentials(_ data: Data) -> Credentials? {
        guard data.count <= 1_000_000,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        // Claude Code nests the blob under claudeAiOauth; older/hand-written
        // files put the same fields at the top level.
        let oauth = (json["claudeAiOauth"] as? [String: Any]) ?? json
        guard let accessToken = oauth["accessToken"] as? String ?? oauth["access_token"] as? String,
              !accessToken.isEmpty, accessToken.count <= 16_384,
              accessToken.rangeOfCharacter(from: .controlCharacters) == nil else {
            return nil
        }
        // expiresAt is milliseconds since epoch in the Claude Code blob.
        var expiresAt: Int64?
        if let ms = (oauth["expiresAt"] ?? oauth["expires_at"]) as? NSNumber,
           CFGetTypeID(ms) != CFBooleanGetTypeID() {
            let d = ms.doubleValue
            if d.isFinite, d > 0 {
                expiresAt = Int64(d > 4_000_000_000 ? d / 1000 : d)
            }
        }
        var plan: String?
        if let raw = (oauth["subscriptionType"] ?? oauth["subscription_type"]) as? String,
           raw.count <= 128, raw.rangeOfCharacter(from: .controlCharacters) == nil, !raw.isEmpty {
            plan = raw
        }
        return Credentials(accessToken: accessToken, expiresAt: expiresAt, subscriptionType: plan)
    }

    private func requestUsage(accessToken: String, generation: UInt64, usedCLI: Bool = false) {
        guard let url = URL(string: "https://api.anthropic.com/api/oauth/usage") else {
            inFlight = false
            return
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "GET"
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        // Deliberately not Claude Code's own User-Agent: this is a
        // third-party tool and says so, rather than disguising its traffic
        // as the official client.
        req.setValue("ToastMonitor", forHTTPHeaderField: "User-Agent")

        redirectBlocker.boundedDataTask(in: session, request: req,
                                        maxBytes: Self.maxResponseBytes) { [weak self] data, resp, err in
            guard let self else { return }
            // This completion runs on a URLSession delegate queue; all
            // state mutations below are @MainActor-isolated.
            DispatchQueue.main.async {
                guard self.refreshGeneration == generation else { return }
                self.inFlight = false
                if let err {
                    self.state.error = err.localizedDescription
                    self.applyBackoff(retryAfterHeader: nil)
                    self.scheduleBackgroundRecoveryIfNeeded(usedCLI: usedCLI)
                    return
                }
                guard let http = resp as? HTTPURLResponse else {
                    self.state.error = "No HTTP response"
                    self.applyBackoff(retryAfterHeader: nil)
                    self.scheduleBackgroundRecoveryIfNeeded(usedCLI: usedCLI)
                    return
                }
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
                if (300..<400).contains(http.statusCode) {
                    self.state.error = "Redirect rejected (HTTP \(http.statusCode))"
                    self.applyBackoff(retryAfterHeader: retryAfter)
                    self.scheduleBackgroundRecoveryIfNeeded(usedCLI: usedCLI)
                    return
                }
                if http.statusCode == 401 {
                    if self.rejectedToken == accessToken {
                        // A periodic retest got 401 again for the exact same
                        // rejected token; keep the monotonic retry counter moving
                        // instead of resetting it into an endless 1-minute loop.
                        self.renewalFailed(outcome: .failed("HTTP 401"))
                    } else {
                        self.rejectedToken = accessToken
                        self.refresh(force: true, renewing: true)
                    }
                    return
                }
                if http.statusCode == 403 {
                    self.state.error = "Claude usage API denied (HTTP 403)"
                    self.applyBackoff(retryAfterHeader: retryAfter)
                    self.scheduleBackgroundRecoveryIfNeeded(usedCLI: usedCLI)
                    return
                }
                guard http.statusCode == 200 else {
                    switch http.statusCode {
                    case 429: self.state.error = "Rate limited by Anthropic (HTTP 429)"
                    default: self.state.error = "usage API HTTP \(http.statusCode)"
                    }
                    self.applyBackoff(retryAfterHeader: retryAfter, rateLimited: http.statusCode == 429)
                    self.scheduleBackgroundRecoveryIfNeeded(usedCLI: usedCLI)
                    return
                }
                guard http.expectedContentLength <= Self.maxResponseBytes,
                      let data, data.count <= Self.maxResponseBytes,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    self.state.error = "Failed to parse usage response"
                    self.applyBackoff(retryAfterHeader: retryAfter)
                    self.scheduleBackgroundRecoveryIfNeeded(usedCLI: usedCLI)
                    return
                }
                let parsed = Self.parseUsage(json)
                guard parsed.fiveHour != nil || parsed.sevenDay != nil || parsed.sevenDayOpus != nil else {
                    // A 200 with no window we recognise means the response
                    // shape moved; say so instead of showing a stale percent.
                    self.state.error = "usage API returned no known rate-limit window"
                    self.applyBackoff(retryAfterHeader: retryAfter)
                    self.scheduleBackgroundRecoveryIfNeeded(usedCLI: usedCLI)
                    return
                }
                if usedCLI || self.renewalRetry.failures > 0 {
                    ClaudeCLIRefresher.renewalSucceeded()
                }
                self.renewalRetry.reset()
                self.rejectedToken = nil
                self.state.fiveHour = parsed.fiveHour
                self.state.sevenDay = parsed.sevenDay
                self.state.sevenDayOpus = parsed.sevenDayOpus
                if let plan = parsed.planType { self.state.planType = plan }
                self.state.lastSync = Int64(Date().timeIntervalSince1970)
                self.state.error = nil
                self.clearBackoff()
                self.persistCache()
                self.recordQuotaSample(parsed.sevenDay.map { weekly in
                    ClaudeNonLocalEstimator.Sample(
                        ts: self.state.lastSync, weeklyPct: weekly.usedPercent,
                        weeklyReset: weekly.resetAt,
                        fiveHourPct: parsed.fiveHour?.usedPercent,
                        fiveHourReset: parsed.fiveHour?.resetAt)
                })
            }
        }.resume()
    }

    struct Usage {
        var planType: String?
        var fiveHour: Window?
        var sevenDay: Window?
        var sevenDayOpus: Window?
    }

    /// Tolerant reader for the undocumented usage payload. Windows may arrive
    /// at the top level or nested under a container key, and each carries its
    /// percentage under one of several spellings.
    nonisolated static func parseUsage(_ json: [String: Any]) -> Usage {
        let root = (json["rate_limits"] as? [String: Any])
            ?? (json["usage"] as? [String: Any])
            ?? json
        var out = Usage()
        if let raw = (json["subscription_type"] ?? json["plan_type"] ?? json["plan"]) as? String,
           raw.count <= 128, raw.rangeOfCharacter(from: .controlCharacters) == nil, !raw.isEmpty {
            out.planType = raw
        }
        out.fiveHour = window(in: root, keys: ["five_hour", "fiveHour", "5h"], label: "5h")
        out.sevenDay = window(in: root, keys: ["seven_day", "sevenDay", "7d"], label: "weekly")
        out.sevenDayOpus = window(in: root,
                                  keys: ["seven_day_opus", "sevenDayOpus", "seven_day_oauth_opus", "7d_opus"],
                                  label: "weekly Opus")
        return out
    }

    private nonisolated static func window(in root: [String: Any], keys: [String], label: String) -> Window? {
        for key in keys {
            guard let dict = root[key] as? [String: Any] else { continue }
            guard let pct = percent(dict["utilization"] ?? dict["used_percent"]
                                    ?? dict["percent_used"] ?? dict["usedPercent"]) else { continue }
            return Window(label: label, usedPercent: pct, resetAt: resetAt(dict["resets_at"] ?? dict["reset_at"]))
        }
        return nil
    }

    /// Percentages arrive as 0–100. A 0–1 fraction is not assumed: it would
    /// silently turn a 100%-used window into 1%.
    private nonisolated static func percent(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let d = number.doubleValue
        guard d.isFinite, d >= 0, d <= 100 else { return nil }
        return Int(d.rounded())
    }

    /// Reset timestamps are ISO-8601 strings here (unix seconds are accepted
    /// too, since the field is undocumented).
    private nonisolated static func resetAt(_ value: Any?) -> Int64? {
        let now = Date().timeIntervalSince1970
        func bounded(_ d: Double) -> Int64? {
            guard d.isFinite, d >= now - 366 * 86400, d <= now + 366 * 86400 else { return nil }
            return Int64(d)
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return bounded(number.doubleValue)
        }
        guard let text = value as? String, text.count <= 64 else { return nil }
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: text) { return bounded(date.timeIntervalSince1970) }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) { return bounded(date.timeIntervalSince1970) }
        return nil
    }

    // MARK: - Backoff (Retry-After aware, jittered)

    private nonisolated static let retryBaseSeconds: TimeInterval = 5
    private nonisolated static let retryMaxSeconds: TimeInterval = 5 * 60
    /// A 429 limits the whole account, which Claude Code's own usage checks
    /// share, and retrying every few minutes only keeps the limit in force.
    /// Without a Retry-After it backs off in quarter hours, up to an hour.
    private nonisolated static let rateLimitBaseSeconds: TimeInterval = 15 * 60
    private nonisolated static let rateLimitMaxSeconds: TimeInterval = 60 * 60
    private nonisolated static let maxRetryAfterSeconds: TimeInterval = 60 * 60
    private nonisolated static let retryAfterJitterCapSeconds: TimeInterval = 5

    /// Retry-After is either a delay in seconds or an HTTP-date. Anthropic's
    /// usage endpoint has been observed sending "0" (i.e. no real guidance),
    /// so a present-but-zero header still falls through to the exponential
    /// schedule below rather than permitting an immediate retry.
    nonisolated static func parseRetryAfter(_ value: String?) -> TimeInterval? {
        guard let raw = value?.trimmingCharacters(in: .whitespaces), !raw.isEmpty else { return nil }
        if let secs = Double(raw), secs.isFinite {
            return min(maxRetryAfterSeconds, max(0, secs))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: raw) else { return nil }
        return min(maxRetryAfterSeconds, max(0, date.timeIntervalSinceNow))
    }

    /// A positive Retry-After becomes the delay (plus a small jitter, so
    /// simultaneous clients don't all retry on the same tick). Otherwise:
    /// full-jitter exponential backoff — a random value between half and all
    /// of `min(retryMaxSeconds, base * 2^attempt)` — same shape as the
    /// community tools polling this same endpoint converged on, and gentler
    /// than a fixed 60s→2m→5m→15m ladder with no randomness.
    nonisolated static func computeBackoffDelay(attempt: Int, retryAfterHeader: String?,
                                                rateLimited: Bool = false) -> TimeInterval {
        if let retryAfter = parseRetryAfter(retryAfterHeader), retryAfter > 0 {
            let jitterCap = min(retryAfterJitterCapSeconds, retryAfter * 0.1)
            return retryAfter + Double.random(in: 0...max(jitterCap, 0))
        }
        let base = rateLimited ? rateLimitBaseSeconds : retryBaseSeconds
        let maximum = rateLimited ? rateLimitMaxSeconds : retryMaxSeconds
        let exponent = max(0, min(30, attempt - 1))
        let cap = min(maximum, base * pow(2, Double(exponent)))
        return (cap / 2) + Double.random(in: 0...max(cap / 2, 0))
    }

    private func scheduleBackgroundRecoveryIfNeeded(usedCLI: Bool) {
        guard !foreground,
              (usedCLI || renewalRetry.failures > 0 || rejectedToken != nil || state.lastSync == 0) else {
            return
        }
        renewalRetry.schedule(counting: false) { [weak self] in
            guard let self else { return }
            self.refresh(force: true, renewing: true,
                         retestRejected: self.renewalRetry.shouldRetestRejectedToken)
        }
    }

    private func applyBackoff(retryAfterHeader: String?, rateLimited: Bool = false) {
        backoffAttempt += 1
        backoffIsRateLimited = rateLimited
        let delay = Self.computeBackoffDelay(attempt: backoffAttempt, retryAfterHeader: retryAfterHeader,
                                             rateLimited: rateLimited)
        persistBackoffUntil(Date().timeIntervalSince1970 + delay)
    }

    private func clearBackoff() {
        backoffAttempt = 0
        backoffIsRateLimited = false
        persistBackoffUntil(0)
    }

    // MARK: - Non-local usage estimate

    /// Stores the sample the non-local token estimate is derived from
    /// (UsageQueryService turns samples into tokens). Off the main actor:
    /// SQLite may be held by the collector.
    private func recordQuotaSample(_ sample: ClaudeNonLocalEstimator.Sample?) {
        guard persistsState, let sample else { return }
        DispatchQueue.global(qos: .utility).async {
            Database.shared.insertClaudeQuotaSample(sample)
        }
    }

    // MARK: - Cross-launch persistence

    /// A relaunch must not reset a real server-imposed backoff or make the
    /// app think it hasn't checked recently when it has — both are wall-clock
    /// (not systemUptime) so they carry meaning across process restarts.
    nonisolated private static let lastAttemptSettingKey = "claude_quota_last_attempt_ts"
    nonisolated private static let backoffUntilSettingKey = "claude_quota_backoff_until_ts"
    nonisolated private static let cacheSettingKey = "claude_quota_cache_v1"

    private func persistSetting(_ key: String, _ value: String?, database: Database = .shared) {
        let scope = database.cacheScopeID
        SettingsWriteQueue.shared.async {
            _ = database.inTransaction {
                database.cacheScopeID == scope && database.setSetting(key, value)
            }
        }
    }

    private func persistLastAttempt(_ t: TimeInterval) {
        lastAttemptAt = t
        guard persistsState else { return }
        persistSetting(Self.lastAttemptSettingKey, String(t))
    }

    private func persistBackoffUntil(_ t: TimeInterval) {
        nextAllowedRefresh = t
        state.retryAt = t
        guard persistsState else { return }
        persistSetting(Self.backoffUntilSettingKey, t > 0 ? String(t) : nil)
    }

    private struct CacheBlob: Codable {
        var planType: String?
        var fiveHour: Window?
        var sevenDay: Window?
        var sevenDayOpus: Window?
        var lastSync: Int64
    }

    /// Last known good numbers, so a relaunch shows them immediately instead
    /// of a blank "Loading" row while waiting out the cooldown/backoff.
    private func persistCache() {
        guard persistsState else { return }
        let blob = CacheBlob(planType: state.planType, fiveHour: state.fiveHour,
                             sevenDay: state.sevenDay, sevenDayOpus: state.sevenDayOpus,
                             lastSync: state.lastSync)
        guard let data = try? JSONEncoder().encode(blob), let json = String(data: data, encoding: .utf8) else { return }
        persistSetting(Self.cacheSettingKey, json)
    }

    private func loadCache() {
        guard let json = Database.shared.setting(Self.cacheSettingKey),
              let data = json.data(using: .utf8),
              let blob = try? JSONDecoder().decode(CacheBlob.self, from: data) else { return }
        state.planType = blob.planType
        state.fiveHour = blob.fiveHour
        state.sevenDay = blob.sevenDay
        state.sevenDayOpus = blob.sevenDayOpus
        state.lastSync = blob.lastSync
    }
}
