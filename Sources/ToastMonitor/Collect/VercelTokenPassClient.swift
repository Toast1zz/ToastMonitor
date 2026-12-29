import Combine
import Foundation

/// Vercel Token Pass quota from AI Gateway's documented `GET /v1/credits`.
///
/// The pass is shared by the whole Vercel team, so the figures cover every
/// member and key, not only this Mac. The API key lives only in the macOS
/// Keychain and is read once per refresh.
///
/// Failures keep the last good reading and are labelled stale.
@MainActor
final class VercelTokenPassClient: ObservableObject {
    static let shared = VercelTokenPassClient()
    nonisolated static let keychainAccount = "vercel-ai-gateway-key"
    nonisolated static let creditsURL = URL(string: "https://ai-gateway.vercel.sh/v1/credits")!
    nonisolated static let maxResponseBytes = 1_000_000
    nonisolated static let windowSeconds: Int64 = 5 * 3600

    /// One reading of the pass.
    struct Pass: Equatable, Sendable {
        /// Nil on Token Pass Plus, which has no 5-hour limit.
        var fiveHourUsedPercent: Double?
        var fiveHourResetAt: Int64?
        /// Nil when the response does not say how large the allowance is.
        var monthlyUsedPercent: Double?
        var monthlyRemaining: Double
        var monthlyResetAt: Int64?
    }

    struct State: Equatable {
        var configured = false
        /// Nil after a successful sync means the team has no active pass.
        var pass: Pass?
        var lastSync: Int64 = 0
        var error: ServiceError?
        var isLoading = false

        var hasNoPlan: Bool { lastSync > 0 && pass == nil && error == nil }
    }

    @Published private(set) var state = State()
    private var started = false
    private var inFlight = false
    private var refreshGeneration: UInt64 = 0
    private var backoff = RefreshBackoff()
    private let poller = ForegroundPoller()
    private let session: URLSession
    /// Retained because URLSession delegates are weak.
    private let redirectBlocker = NoRedirectDelegate()

    init(configuration: URLSessionConfiguration? = nil) {
        let cfg = configuration ?? URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        session = URLSession(configuration: cfg, delegate: redirectBlocker, delegateQueue: nil)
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

    // MARK: - Provisioning

    /// Saves the key in the Keychain and queries at once.
    func provision(apiKey raw: String) async -> Bool {
        guard let key = OpenCodeGoClient.normalizedAPIKey(raw) else {
            state.error = ServiceError("Invalid API key")
            return false
        }
        let account = Self.keychainAccount
        let result = await Task.detached(priority: .userInitiated) {
            KeychainStore.setWithStatus(key, account: account, allowPrompt: true)
        }.value
        guard result.ok else {
            state.error = ServiceError(.keychain, KeychainStore.authorizationFailures.contains(result.status)
                ? "Keychain locked or access denied — key not saved"
                : "Keychain write failed — key not saved")
            return false
        }
        invalidateInFlight()
        // The new key may belong to another team, so its numbers start over.
        state = State()
        state.configured = true
        refresh()
        return true
    }

    func clear() async -> Bool {
        invalidateInFlight()
        let account = Self.keychainAccount
        let deleted = await Task.detached(priority: .userInitiated) {
            KeychainStore.delete(account: account, allowPrompt: true)
        }.value
        guard deleted else {
            state.error = ServiceError(.keychain, "Keychain delete failed — key still stored")
            return false
        }
        // A refresh may have started while the Keychain was busy.
        invalidateInFlight()
        state = State()
        return true
    }

    private func invalidateInFlight() {
        refreshGeneration &+= 1
        inFlight = false
        state.isLoading = false
        backoff.succeeded()
    }

    // MARK: - Refresh

    func refresh(force: Bool = false) {
        guard !inFlight else { return }
        if force { backoff.allowNow() }
        if backoff.isWaiting { return }
        inFlight = true
        refreshGeneration &+= 1
        let generation = refreshGeneration
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let (key, status) = KeychainStore.getWithStatus(account: Self.keychainAccount)
            let locked = KeychainStore.authorizationFailures.contains(status)
            Task { @MainActor [weak self] in
                guard let self, self.refreshGeneration == generation else { return }
                guard let key else {
                    self.inFlight = false
                    self.state.configured = false
                    self.state.error = locked
                        ? ServiceError(.keychain, "Keychain locked or access denied — reauthorize to refresh")
                        : nil
                    return
                }
                self.state.configured = true
                self.request(key: key, generation: generation)
            }
        }
    }

    private func request(key: String, generation: UInt64) {
        state.isLoading = true
        var request = URLRequest(url: Self.creditsURL, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: 15)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        redirectBlocker.boundedDataTask(in: session, request: request,
                                        maxBytes: Self.maxResponseBytes) { [weak self] data, response, error in
            let result = Self.result(data: data, response: response, error: error)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.refreshGeneration == generation else { return }
                self.inFlight = false
                self.apply(result)
            }
        }.resume()
    }

    private func apply(_ result: Result<Pass?, ServiceError>) {
        state.isLoading = false
        switch result {
        case .success(let pass):
            backoff.succeeded()
            state.pass = pass
            state.lastSync = Int64(Date().timeIntervalSince1970)
            state.error = nil
        case .failure(let error):
            backoff.failed()
            state.error = error
        }
    }

    // MARK: - Parsing

    nonisolated static func result(data: Data?, response: URLResponse?, error: Error?)
        -> Result<Pass?, ServiceError> {
        if let error { return .failure(.transport(error)) }
        guard let http = response as? HTTPURLResponse else { return .failure(.noResponse) }
        if (300..<400).contains(http.statusCode) { return .failure(.redirect(http.statusCode)) }
        guard (200..<300).contains(http.statusCode) else {
            return .failure(.http(http.statusCode, "Vercel AI Gateway HTTP \(http.statusCode)"))
        }
        guard let data else { return .failure(.noResponse) }
        return parse(data)
    }

    /// `.success(nil)` means the team has no active pass.
    nonisolated static func parse(_ data: Data) -> Result<Pass?, ServiceError> {
        let unexpected = ServiceError("Unexpected response from Vercel AI Gateway")
        guard let body = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawPass = body["token_pass"] ?? (body["balance"] == nil ? nil : NSNull()) else {
            return .failure(unexpected)
        }
        if rawPass is NSNull { return .success(nil) }
        guard let pass = rawPass as? [String: Any] else { return .failure(unexpected) }
        // Documented: null while the gateway cannot read the balance.
        guard let remaining = CommandCodeQuotaClient.boundedAmount(pass["remaining"]) else {
            return .failure(ServiceError(.server, "Vercel could not read the Token Pass balance"))
        }

        var reading = Pass(monthlyRemaining: remaining, monthlyResetAt: timestamp(pass["resets_at"]))
        // `granted` is sent but not documented. Without it, the window limit
        // gives the allowance: it is always 20% of the month.
        var granted = CommandCodeQuotaClient.boundedAmount(pass["granted"])
        if let rawWindow = pass["window"], !(rawWindow is NSNull) {
            guard let window = rawWindow as? [String: Any],
                  let limit = CommandCodeQuotaClient.boundedAmount(window["limit"]), limit > 0,
                  let used = CommandCodeQuotaClient.boundedAmount(window["used"]) else {
                return .failure(unexpected)
            }
            reading.fiveHourUsedPercent = min(used / limit * 100, 100)
            reading.fiveHourResetAt = timestamp(window["resets_at"])
            granted = granted ?? limit * 5
        }
        // The top-level `total_used` is not used here: it is the team's
        // lifetime AI Gateway spend, not this month's.
        reading.monthlyUsedPercent = CommandCodeQuotaClient.computeUsed(remaining: remaining, total: granted)?.percent
        return .success(reading)
    }

    private nonisolated static func timestamp(_ value: Any?) -> Int64? {
        (value as? String).flatMap(ISODate.parse).map { Int64($0.timeIntervalSince1970) }
    }
}
