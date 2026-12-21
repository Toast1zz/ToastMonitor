import Foundation

/// OpenCode Go subscription quota, from the inference API's usage endpoint
/// (`GET https://opencode.ai/zen/go/v1/usage`), the same one OpenCode's own
/// client reads. Authenticated with an OpenCode Console API key as a Bearer
/// token, scoped to the workspace by `x-opencode-org-id`. A workspace without
/// a Go subscription answers 403.
@MainActor
final class OpenCodeGoClient: ObservableObject {
    static let shared = OpenCodeGoClient()
    nonisolated static let maxWorkspaceIDLength = 128
    nonisolated static let maxAPIKeyLength = 4_096
    nonisolated static let maxResponseLength = 1_000_000
    nonisolated static let usageURL = URL(string: "https://opencode.ai/zen/go/v1/usage")!

    /// Provider names Go calls are recorded under, across the tools that use it.
    nonisolated static let providerNames = ["opencode-go", "opencodego"]

    /// Go's three windows, keyed as the popover and quota samples name them.
    enum QuotaWindow: String, CaseIterable, Sendable {
        case rolling = "5h"
        case weekly = "Weekly"
        case monthly = "Monthly"

        var seconds: Int64 {
            switch self {
            case .rolling: return 5 * 3600
            case .weekly: return 7 * 86400
            case .monthly: return 30 * 86400
            }
        }
    }

    nonisolated static let workspaceAccount = "go-workspace-id"
    nonisolated static let apiKeyAccount = "go-api-key"
    /// Earlier builds scraped the dashboard page with a session cookie.
    nonisolated static let legacyCookieAccount = "go-auth-cookie"

    nonisolated static let notConfiguredError = "Not configured"
    nonisolated static let apiKeyNeededError = "OpenCode Go now needs an API key; set it up again"
    nonisolated static let localLoginExpiredError = "OpenCode login expired; sign in again with opencode auth login"

    /// Plan caps in USD (from opencode.ai/docs/go).
    nonisolated static let rollingLimitUSD: Double = 12
    nonisolated static let weeklyLimitUSD: Double = 30
    nonisolated static let monthlyLimitUSD: Double = 60
    /// Default subscription price ($10 buys $60 of usage); editable in Settings.
    nonisolated static let monthlyPriceUSD: Double = 10

    struct State {
        var rollingPct: Double?
        var rollingReset: Int64?
        var weeklyPct: Double?
        var weeklyReset: Int64?
        var monthlyPct: Double?
        var monthlyReset: Int64?
        var lastOK: Int64 = 0
        var error: String?
        var isLoading = false
        /// Wall-clock fetch time (absolute reset = lastSync + resetInSec).
        var lastSync: Int64 = 0
    }

    typealias Credentials = (workspaceId: String, apiKey: String)

    @Published private(set) var state = State()
    @Published private(set) var configured = false

    private let database: Database
    private let session: URLSession
    /// Retained: URLSession holds its delegate weakly.
    private let redirectBlocker = NoRedirectDelegate()
    private var started = false
    private var inFlight = false
    private var refreshGeneration: UInt64 = 0
    private var backoff = RefreshBackoff()
    private let poller = ForegroundPoller()
    private var credentialsLoaded = false
    private var cachedCredentials: Credentials?
    /// Set when a keychain read/write failed with errSecInteractionNotAllowed
    /// (login keychain locked), so refresh() can say so instead of "Not
    /// configured". Reset by a successful provision/clear.
    private var keychainLocked = false
    /// A workspace is stored but no API key: a cookie-era setup to redo.
    private var needsAPIKey = false
    /// Quota comes from the OpenCode login saved on this Mac, not pasted
    /// credentials; there is nothing of ToastMonitor's to clear.
    @Published private(set) var usesLocalLogin = false
    /// The last request with the local login got a 401.
    private var renewLocalLogin = false
    private let localLoginLoader: @Sendable () -> OpenCodeLocalLogin.Login?
    private let localLoginRenewer: @Sendable () -> CLIRenewalOutcome

    init(configuration: URLSessionConfiguration? = nil, database: Database = .shared,
         localLogin: @escaping @Sendable () -> OpenCodeLocalLogin.Login? = { OpenCodeLocalLogin.load() },
         renewLocalLogin: @escaping @Sendable () -> CLIRenewalOutcome = { OpenCodeCLIRefresher.refresh() }) {
        self.database = database
        self.localLoginLoader = localLogin
        self.localLoginRenewer = renewLocalLogin
        let cfg = configuration ?? URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 40
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        // Credential-bearing request (API key) — never follow redirects.
        session = URLSession(configuration: cfg, delegate: redirectBlocker, delegateQueue: nil)
        // Credential lookup may wait for the login/keychain agent. It is
        // loaded asynchronously after the UI has started.
        configured = false
    }

    private nonisolated static let settingsQueue = DispatchQueue(label: "toastmonitor.opencodego.settings", qos: .utility)

    private func writeSettingAsync(_ key: String, _ value: String?) {
        let database = self.database
        Self.settingsQueue.async {
            _ = database.setSetting(key, value)
        }
    }

    func flushSettings() { Self.settingsQueue.sync {} }

    nonisolated static func normalizedWorkspaceID(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        guard !value.isEmpty,
              value.count <= maxWorkspaceIDLength,
              value.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return value
    }

    nonisolated static func normalizedAPIKey(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("bearer ") {
            value = String(value.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !value.isEmpty,
              value.count <= maxAPIKeyLength,
              !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0)
                  || CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return value
    }

    /// Credentials live only in the Keychain. Fail closed: when the Keychain
    /// is unavailable the app reports it instead of guessing.
    nonisolated private static func loadCredentials(database: Database)
        -> (value: Credentials?, locked: Bool, needsAPIKey: Bool) {
        // Plaintext cookies from very old builds are useless now; erase them.
        if database.setting("go_auth_cookie") != nil { database.setSetting("go_auth_cookie", nil) }
        let (wsRead, wsStatus) = KeychainStore.getWithStatus(account: workspaceAccount)
        let (keyRead, keyStatus) = KeychainStore.getWithStatus(account: apiKeyAccount)
        let locked = KeychainStore.authorizationFailures.contains(wsStatus)
            || KeychainStore.authorizationFailures.contains(keyStatus)
        guard let ws = wsRead.flatMap(Self.normalizedWorkspaceID) else {
            return (nil, locked, false)
        }
        guard let key = keyRead.flatMap(Self.normalizedAPIKey) else {
            let needsAPIKey = !locked && keyStatus == errSecItemNotFound
            if needsAPIKey { _ = KeychainStore.delete(account: legacyCookieAccount) }
            return (nil, locked, needsAPIKey)
        }
        return ((ws, key), false, false)
    }

    nonisolated private static func writeProvisionToKeychain(workspaceID: String, apiKey: String) -> (ok: Bool, locked: Bool) {
        let (oldWorkspace, oldWSStatus) = KeychainStore.getWithStatus(account: workspaceAccount)
        let (oldKey, oldKeyStatus) = KeychainStore.getWithStatus(account: apiKeyAccount)
        let wsWrite = KeychainStore.setWithStatus(workspaceID, account: workspaceAccount, allowPrompt: true)
        let keyWrite = wsWrite.ok
            ? KeychainStore.setWithStatus(apiKey, account: apiKeyAccount, allowPrompt: true)
            : (ok: false, status: errSecSuccess)
        if wsWrite.ok && keyWrite.ok {
            _ = KeychainStore.delete(account: legacyCookieAccount)
            return (true, false)
        }
        let locked = KeychainStore.authorizationFailures.contains(wsWrite.status)
            || (!wsWrite.ok ? false : KeychainStore.authorizationFailures.contains(keyWrite.status))
        if let oldWorkspace {
            _ = KeychainStore.setWithStatus(oldWorkspace, account: workspaceAccount)
        } else if wsWrite.ok && oldWSStatus == errSecItemNotFound {
            _ = KeychainStore.delete(account: workspaceAccount)
        }
        if let oldKey {
            _ = KeychainStore.setWithStatus(oldKey, account: apiKeyAccount)
        } else if keyWrite.ok && oldKeyStatus == errSecItemNotFound {
            _ = KeychainStore.delete(account: apiKeyAccount)
        }
        return (false, locked)
    }

    /// Stores only in Keychain. A locked/unavailable Keychain is an explicit
    /// provisioning failure; do not create a plaintext SQLite fallback.
    @discardableResult
    func provision(workspaceId: String, apiKey: String) -> Bool {
        guard let workspaceID = Self.normalizedWorkspaceID(workspaceId),
              let key = Self.normalizedAPIKey(apiKey) else {
            // Rejected input stores nothing, so leave the current connection
            // state alone: an error here would surface an unconfigured
            // account as a failed one.
            return false
        }
        invalidateInFlight()
        let outcome = Self.writeProvisionToKeychain(workspaceID: workspaceID, apiKey: key)
        return applyProvisionOutcome(outcome, workspaceID: workspaceID, apiKey: key)
    }

    @discardableResult
    func provisionAsync(workspaceId: String, apiKey: String) async -> Bool {
        guard let workspaceID = Self.normalizedWorkspaceID(workspaceId),
              let key = Self.normalizedAPIKey(apiKey) else {
            // Rejected input stores nothing, so leave the current connection
            // state alone: an error here would surface an unconfigured
            // account as a failed one.
            return false
        }
        invalidateInFlight()
        let outcome = await Task.detached(priority: .userInitiated) {
            Self.writeProvisionToKeychain(workspaceID: workspaceID, apiKey: key)
        }.value
        return applyProvisionOutcome(outcome, workspaceID: workspaceID, apiKey: key)
    }

    private func applyProvisionOutcome(_ outcome: (ok: Bool, locked: Bool),
                                       workspaceID: String, apiKey: String) -> Bool {
        guard outcome.ok else {
            configured = false
            keychainLocked = outcome.locked
            state.error = outcome.locked
                ? "Keychain locked or access denied; API key was not saved"
                : "Keychain write failed — API key not saved"
            return false
        }
        keychainLocked = false
        needsAPIKey = false
        cachedCredentials = (workspaceID, apiKey)
        credentialsLoaded = true
        configured = true
        state.error = nil
        writeSettingAsync("go_workspace_id", nil)
        writeSettingAsync("go_auth_cookie", nil)
        writeSettingAsync("go_cred_storage", nil)
        return true
    }

    nonisolated private static func deleteKeychainCredentials() -> Bool {
        let deletedWorkspace = KeychainStore.delete(account: workspaceAccount, allowPrompt: true)
        let deletedKey = KeychainStore.delete(account: apiKeyAccount, allowPrompt: true)
        _ = KeychainStore.delete(account: legacyCookieAccount, allowPrompt: true)
        return deletedWorkspace && deletedKey
    }

    @discardableResult
    func clear() -> Bool {
        invalidateInFlight()
        guard Self.deleteKeychainCredentials() else {
            state.error = "Keychain delete failed — credentials still stored"
            return false
        }
        applyClearSuccess()
        return true
    }

    @discardableResult
    func clearAsync() async -> Bool {
        invalidateInFlight()
        let ok = await Task.detached(priority: .userInitiated) {
            Self.deleteKeychainCredentials()
        }.value
        guard ok else {
            state.error = "Keychain delete failed — credentials still stored"
            return false
        }
        applyClearSuccess()
        return true
    }

    private func applyClearSuccess() {
        writeSettingAsync("go_workspace_id", nil)
        writeSettingAsync("go_auth_cookie", nil)
        writeSettingAsync("go_cred_storage", nil)
        cachedCredentials = nil
        credentialsLoaded = true
        configured = false
        keychainLocked = false
        needsAPIKey = false
        var cleared = State()
        cleared.error = Self.notConfiguredError
        state = cleared
        // An OpenCode login saved on this Mac takes over from the pasted one.
        refresh(force: true)
    }

    private func invalidateInFlight() {
        refreshGeneration &+= 1
        inFlight = false
        state.isLoading = false
        backoff.succeeded()
    }

    func start() {
        guard !started else { return }
        started = true
        refresh()
        poller.start(onWake: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.backoff.allowNow()
                self.refresh(force: self.state.error != nil)
            }
        }) { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    private var unconfiguredError: String {
        if keychainLocked { return "Keychain locked or access denied" }
        if needsAPIKey { return Self.apiKeyNeededError }
        return Self.notConfiguredError
    }

    func refresh(force: Bool = false) {
        guard !inFlight else { return }
        if force {
            backoff.allowNow()
            if keychainLocked { credentialsLoaded = false }
        }
        // Backoff gate: skip attempts inside the backoff window.
        if backoff.isWaiting { return }
        inFlight = true
        if credentialsLoaded {
            if let cachedCredentials {
                fetch(workspaceID: cachedCredentials.workspaceId, token: cachedCredentials.apiKey,
                      url: Self.usageURL, localLogin: false)
            } else {
                refreshFromLocalLogin()
            }
            return
        }
        let generation = refreshGeneration
        let database = self.database
        // The login Keychain may synchronously wait on securityd. Resolve the
        // pair once on a utility queue, then keep it in memory for every timer
        // and foreground refresh during this process lifetime.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let loaded = Self.loadCredentials(database: database)
            Task { @MainActor [weak self] in
                guard let self, self.refreshGeneration == generation else { return }
                self.keychainLocked = loaded.locked
                self.needsAPIKey = loaded.needsAPIKey
                self.cachedCredentials = loaded.value
                // Never freeze credentialsLoaded = true while Keychain is locked;
                // unlocking later must automatically re-read.
                self.credentialsLoaded = loaded.value != nil || !loaded.locked
                if let creds = loaded.value {
                    self.fetch(workspaceID: creds.workspaceId, token: creds.apiKey,
                               url: Self.usageURL, localLogin: false)
                } else {
                    self.refreshFromLocalLogin()
                }
            }
        }
    }

    /// No credentials were pasted: use the OpenCode login saved on this Mac.
    /// Read again on every refresh because OpenCode rotates the token.
    private func refreshFromLocalLogin() {
        let generation = refreshGeneration
        let renewFirst = renewLocalLogin
        let loadLogin = localLoginLoader
        let renew = localLoginRenewer
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var login = loadLogin()
            var renewal: CLIRenewalOutcome?
            if let current = login, renewFirst || current.isExpiring() {
                renewal = renew()
                login = loadLogin()
            }
            let renewed = renewal
            let result = login
            Task { @MainActor [weak self] in
                guard let self, self.refreshGeneration == generation else { return }
                guard let result else {
                    self.usesLocalLogin = false
                    self.inFlight = false
                    self.configured = false
                    var cleared = State()
                    cleared.error = self.unconfiguredError
                    self.state = cleared
                    return
                }
                self.usesLocalLogin = true
                self.needsAPIKey = false
                if renewed == .completed { self.renewLocalLogin = false }
                // Still expired after OpenCode had its chance: it could not
                // renew, so only a new sign-in helps.
                if result.isExpiring() {
                    self.inFlight = false
                    self.configured = true
                    self.state.isLoading = false
                    self.state.error = Self.localLoginExpiredError
                    self.backoff.failed()
                    return
                }
                self.fetch(workspaceID: result.workspaceID, token: result.token,
                           url: result.usageURL, localLogin: true)
            }
        }
    }

    private func fetch(workspaceID: String, token: String, url: URL, localLogin: Bool) {
        refreshGeneration &+= 1
        let generation = refreshGeneration
        if !localLogin { usesLocalLogin = false }
        configured = true
        state.isLoading = true
        state.error = nil
        // Keep the previous values while refreshing; new data replaces the
        // snapshot whole, so the popover row never flashes Loading. A failed
        // response still sets `error`, which the UI shows first.

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue(workspaceID, forHTTPHeaderField: "x-opencode-org-id")

        redirectBlocker.boundedDataTask(in: session, request: req,
                                        maxBytes: Self.maxResponseLength) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.refreshGeneration == generation else { return }
                self.inFlight = false
                self.state.isLoading = false
                if let err {
                    self.state.error = err.localizedDescription
                    self.backoff.failed()
                    return
                }
                guard let http = resp as? HTTPURLResponse else {
                    self.state.error = "No HTTP response"
                    self.backoff.failed()
                    return
                }
                if (300..<400).contains(http.statusCode) {
                    self.state.error = "Redirect rejected (HTTP \(http.statusCode))"
                    self.backoff.failed()
                    return
                }
                switch http.statusCode {
                case 200: break
                case 401:
                    if localLogin {
                        // A token revoked before its expiry: let OpenCode
                        // renew it on the next attempt.
                        self.renewLocalLogin = true
                        self.state.error = Self.localLoginExpiredError
                    } else {
                        self.state.error = "API key rejected (HTTP 401)"
                    }
                    self.backoff.failed()
                    return
                case 403:
                    self.state.error = localLogin
                        ? "OpenCode Go unavailable: this OpenCode workspace has no Go subscription (HTTP 403)"
                        : "OpenCode Go unavailable: no Go subscription or API key lacks workspace access (HTTP 403)"
                    self.backoff.failed()
                    return
                default:
                    self.state.error = "HTTP \(http.statusCode)"
                    self.backoff.failed()
                    return
                }
                let now = Date()
                guard let data, data.count <= Self.maxResponseLength,
                      let usage = Self.parse(data, now: now) else {
                    self.state.error = "Unexpected usage response"
                    self.backoff.failed()
                    return
                }
                self.state.rollingPct = usage.rolling.pct
                self.state.rollingReset = usage.rolling.reset
                self.state.weeklyPct = usage.weekly.pct
                self.state.weeklyReset = usage.weekly.reset
                self.state.monthlyPct = usage.monthly.pct
                self.state.monthlyReset = usage.monthly.reset
                self.state.lastOK = Int64(now.timeIntervalSince1970)
                // Only a successful fetch advances the sync clock;
                // otherwise the UI could show "just synced" over an error.
                self.state.lastSync = Int64(now.timeIntervalSince1970)
                self.state.error = nil
                self.backoff.succeeded()
                self.persist()
            }
        }.resume()
    }

    private func persist() {
        let s = state
        let snap = Database.OGSnapshot(
            ts: Int64(Date().timeIntervalSince1970),
            rollingPct: s.rollingPct, rollingReset: s.rollingReset,
            weeklyPct: s.weeklyPct, weeklyReset: s.weeklyReset,
            monthlyPct: s.monthlyPct, monthlyReset: s.monthlyReset)
        // DB write off the main actor.
        DispatchQueue.global(qos: .utility).async { [database] in
            database.insertOGSnapshot(snap)
        }
    }

    // MARK: - Parsing

    struct WindowUsage: Equatable {
        let pct: Double
        /// Seconds until the window resets, from the fetch time.
        let reset: Int64
    }

    struct Usage: Equatable {
        let rolling: WindowUsage
        let weekly: WindowUsage
        let monthly: WindowUsage
    }

    /// `{"usage":{"rolling":{"status":"ok","percent":42,"resetsAt":"2026-10-24T17:00:00.000Z"},
    /// "weekly":{…},"monthly":{…}}}`. All three windows are required.
    nonisolated static func parse(_ data: Data, now: Date = Date()) -> Usage? {
        guard data.count <= maxResponseLength,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let usage = root["usage"] as? [String: Any],
              let rolling = window(usage["rolling"], now: now),
              let weekly = window(usage["weekly"], now: now),
              let monthly = window(usage["monthly"], now: now) else { return nil }
        return Usage(rolling: rolling, weekly: weekly, monthly: monthly)
    }

    nonisolated private static func window(_ raw: Any?, now: Date) -> WindowUsage? {
        guard let dict = raw as? [String: Any],
              let pct = (dict["percent"] as? NSNumber)?.doubleValue,
              pct.isFinite, pct >= 0,
              let resetsAt = resetDate(dict["resetsAt"]) else { return nil }
        let seconds = max(0, resetsAt.timeIntervalSince(now))
        guard seconds <= 366 * 86_400 else { return nil }
        return WindowUsage(pct: min(pct, 100), reset: Int64(seconds.rounded()))
    }

    nonisolated private static func resetDate(_ raw: Any?) -> Date? {
        guard let text = raw as? String, text.count <= 64 else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text)
    }
}
