import Foundation
import Combine

/// Codex subscription quota via the official ChatGPT backend usage endpoint
/// (same approach as CodexBar / steipete): reads the OAuth token from
/// ~/.codex/auth.json (never persisted anywhere in ToastMonitor) and GETs
/// https://chatgpt.com/backend-api/wham/usage.
///
/// The token lives only in memory for the request; failures are explicit
/// states, never guessed numbers.
@MainActor
final class CodexQuotaClient: ObservableObject {
    static let shared = CodexQuotaClient()
    static let maxResponseBytes = 10_000_000
    nonisolated static let enabledSettingKey = "codex_quota_enabled"
    struct Window: Equatable {
        var usedPercent: Int
        var windowSeconds: Int?
        var resetAt: Int64?

        var shortLabel: String {
            Self.shortLabel(for: windowSeconds)
        }

        var longLabel: String {
            Self.longLabel(for: windowSeconds)
        }

        static func shortLabel(for seconds: Int?) -> String {
            guard let s = seconds else { return "Limit" }
            if s >= 28 * 86400 { return "Monthly" }
            if s >= 7 * 86400 { return "Weekly" }
            if s >= 86400 { return "\(s / 86400)d" }
            if s >= 3600 { return "\(s / 3600)h" }
            return "Limit"
        }

        static func longLabel(for seconds: Int?) -> String {
            guard let s = seconds else { return "limit" }
            if s >= 28 * 86400 { return "monthly" }
            if s >= 7 * 86400 { return "weekly" }
            if s >= 86400 { return "every \(s / 86400) days" }
            if s >= 3600 { return "every \(s / 3600) hours" }
            return "limit"
        }
    }

    struct State {
        var planType: String?
        var primaryPct: Int?       // primary_window used_percent
        var windowSeconds: Int?    // primary_window limit_window_seconds (e.g. 18000 = 5h)
        var resetAt: Int64?        // primary_window reset_at (unix seconds)
        var secondary: Window?     // secondary_window (e.g. 604800 = weekly)
        var lastSync: Int64 = 0
        var error: String?

        var primary: Window? {
            guard let primaryPct else { return nil }
            return Window(usedPercent: primaryPct, windowSeconds: windowSeconds, resetAt: resetAt)
        }

        var windows: [Window] {
            [primary, secondary].compactMap { $0 }
        }
    }

    struct ParsedUsage: Equatable {
        var planType: String?
        var primary: Window
        var secondary: Window?
    }

    private nonisolated static func boundedPercent(_ value: NSNumber?) -> Int? {
        guard let value, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        let d = value.doubleValue
        guard d.isFinite, d >= 0, d <= 100 else { return nil }
        return Int(d.rounded())
    }

    private nonisolated static func boundedWindow(_ value: NSNumber?) -> Int? {
        guard let value, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        let d = value.doubleValue
        guard d.isFinite, d >= 0, d <= 366 * 86400 else { return nil }
        return Int(d.rounded())
    }

    private nonisolated static func boundedReset(_ value: NSNumber?, now: TimeInterval = Date().timeIntervalSince1970) -> Int64? {
        guard let value, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
        let d = value.doubleValue
        guard d.isFinite, d >= now - 10 * 365 * 86400, d <= now + 366 * 86400 else { return nil }
        return Int64(d)
    }

    private nonisolated static func parseWindow(_ dict: [String: Any], now: TimeInterval) -> Window? {
        guard let pct = boundedPercent(dict["used_percent"] as? NSNumber) else { return nil }
        let windowSeconds = boundedWindow(dict["limit_window_seconds"] as? NSNumber)
        let resetAt = boundedReset(dict["reset_at"] as? NSNumber, now: now)
            ?? boundedWindow(dict["reset_after_seconds"] as? NSNumber).map { Int64(now) + Int64($0) }
        return Window(usedPercent: pct, windowSeconds: windowSeconds, resetAt: resetAt)
    }

    struct ParseError: Error, Equatable {
        let message: String
    }

    nonisolated static func parseUsageJSON(_ json: [String: Any],
                                           now: TimeInterval = Date().timeIntervalSince1970) -> Result<ParsedUsage, ParseError> {
        guard let rl = json["rate_limit"] as? [String: Any],
              let pw = rl["primary_window"] as? [String: Any] else {
            return .failure(ParseError(message: "Usage API returned no rate-limit window"))
        }
        guard let primary = parseWindow(pw, now: now) else {
            return .failure(ParseError(message: "Usage API returned invalid rate-limit percent"))
        }
        let secondary = (rl["secondary_window"] as? [String: Any]).flatMap { parseWindow($0, now: now) }
        let planType: String?
        if let rawPlan = json["plan_type"] as? String,
           rawPlan.count <= 128,
           rawPlan.rangeOfCharacter(from: .controlCharacters) == nil {
            planType = rawPlan
        } else {
            planType = nil
        }
        return .success(ParsedUsage(planType: planType, primary: primary, secondary: secondary))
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

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        session = URLSession(configuration: cfg, delegate: redirectBlocker, delegateQueue: nil)
    }


    @Published private(set) var enabled = false
    private var loadedPreference = false

    let preferenceWriter = QuotaPreferenceWriter()

    func setEnabled(_ on: Bool) {
        guard on != enabled || preferenceWriter.saving || preferenceWriter.error != nil else { return }
        if !on { applyEnabled(false) }
        preferenceWriter.save(key: Self.enabledSettingKey, on: on) { [weak self] saved in
            if saved && on { self?.applyEnabled(true) }
        }
    }

    func reloadFromDatabase() {
        preferenceWriter.invalidate()
        let on = Database.shared.setting(Self.enabledSettingKey) == "1"
        applyEnabled(on)
    }

    private func applyEnabled(_ on: Bool) {
        loadedPreference = true
        guard on != enabled else {
            if on && !started { start() }
            return
        }
        enabled = on
        if on {
            started = false
            start()
        } else {
            started = false
            poller.stop()
            refreshGeneration &+= 1
            inFlight = false
            backoff.succeeded()
            state = State()
        }
    }

    func start() {
        if !loadedPreference {
            enabled = Database.shared.setting(Self.enabledSettingKey) == "1"
            loadedPreference = true
        }
        guard enabled, !started else { return }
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

    func refresh(force: Bool = false) {
        guard enabled, !inFlight else { return }
        if force { backoff.allowNow() }
        // Backoff gate: skip attempts inside the backoff window.
        if backoff.isWaiting { return }
        inFlight = true
        refreshGeneration &+= 1
        let generation = refreshGeneration

        // Dashboard visibility and native toolbar actions must never perform
        // synchronous disk I/O on the main actor.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let accessToken = Self.loadAccessToken()
            Task { @MainActor [weak self] in
                guard let self, self.refreshGeneration == generation else { return }
                guard let accessToken else {
                    self.inFlight = false
                    self.state.error = "Codex login not found (sign in with codex to restore)"
                    return
                }
                self.requestUsage(accessToken: accessToken, generation: generation)
            }
        }
    }

    private nonisolated static func loadAccessToken() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let authPath = home.appendingPathComponent(".codex/auth.json").path

        guard let data = try? Data(contentsOf: URL(fileURLWithPath: authPath)),
              data.count <= 1_000_000,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = json["tokens"] as? [String: Any],
              let accessToken = tokens["access_token"] as? String,
              !accessToken.isEmpty, accessToken.count <= 16_384,
              accessToken.rangeOfCharacter(from: .controlCharacters) == nil else {
            return nil
        }
        return accessToken
    }

    private func requestUsage(accessToken: String, generation: UInt64) {
        guard let url = URL(string: "https://chatgpt.com/backend-api/wham/usage") else {
            inFlight = false
            return
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = "GET"
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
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
                guard http.statusCode == 200 else {
                    self.state.error = (http.statusCode == 401 || http.statusCode == 403)
                        ? "Codex login expired — reconfigure (sign in with codex to restore)"
                        : "usage API HTTP \(http.statusCode)"
                    self.backoff.failed()
                    return
                }
                guard http.expectedContentLength <= 10_000_000,
                      let data, data.count <= 10_000_000,
                      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    self.state.error = "Failed to parse usage response"
                    self.backoff.failed()
                    return
                }
                let now = Date().timeIntervalSince1970
                switch Self.parseUsageJSON(json, now: now) {
                case .failure(let error):
                    self.state.error = error.message
                    self.backoff.failed()
                case .success(let parsed):
                    self.state.planType = parsed.planType
                    self.state.primaryPct = parsed.primary.usedPercent
                    self.state.windowSeconds = parsed.primary.windowSeconds
                    self.state.resetAt = parsed.primary.resetAt
                    self.state.secondary = parsed.secondary
                    self.state.lastSync = Int64(now)
                    self.state.error = nil
                    self.backoff.succeeded()
                    let ts = Int64(now)
                    var samples: [QuotaCycleEstimator.Sample] = [
                        .init(source: "codex", windowKey: parsed.primary.shortLabel, ts: ts,
                              usedPct: Double(parsed.primary.usedPercent),
                              resetAt: parsed.primary.resetAt,
                              windowSeconds: parsed.primary.windowSeconds.map(Int64.init)),
                    ]
                    if let sec = parsed.secondary {
                        samples.append(.init(source: "codex", windowKey: sec.shortLabel, ts: ts,
                                             usedPct: Double(sec.usedPercent),
                                             resetAt: sec.resetAt,
                                             windowSeconds: sec.windowSeconds.map(Int64.init)))
                    }
                    let toStore = samples
                    DispatchQueue.global(qos: .utility).async {
                        Database.shared.insertQuotaSamples(toStore)
                    }
                }
            }
        }.resume()
    }

}

/// Display name for the Codex quota row. A user-set name wins; otherwise the
/// plan the usage API reports, then the plan implied by the subscription's
/// price, then plain "ChatGPT".
enum CodexPlanName {
    static let customNameKey = "codexDisplayName"

    static func resolve(custom: String?, apiPlan: String?,
                        subscription: Database.Subscription?) -> String {
        if let custom = custom?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return custom
        }
        if let tier = tier(apiPlan: apiPlan) ?? subscription.flatMap(tier(subscription:)) {
            return "ChatGPT \(tier)"
        }
        return "ChatGPT"
    }

    /// ChatGPT `plan_type` values; unknown ones are title-cased as-is.
    static func tier(apiPlan: String?) -> String? {
        guard let raw = apiPlan?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else { return nil }
        switch raw {
        case "free": return "Free"
        case "go": return "Go"
        case "plus": return "Plus"
        case "pro": return "Pro"
        // OpenAI renamed Team to Business; the API still says "team".
        case "team", "business": return "Business"
        case "enterprise": return "Enterprise"
        case "edu", "education": return "Edu"
        default:
            return raw.split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == " " })
                .map { $0.prefix(1).uppercased() + $0.dropFirst() }
                .joined(separator: " ")
        }
    }

    /// Monthly price bands: Go is under $14, Plus around $20 (with local tax
    /// up to ~$25), Pro $200. Business is per-seat and overlaps Plus, so it
    /// is left to the API or a custom name.
    static func tier(subscription: Database.Subscription) -> String? {
        let monthly = SubscriptionMath.monthlyPrice(subscription)
        guard monthly.isFinite, monthly > 0 else { return nil }
        if monthly < 14 { return "Go" }
        if monthly < 100 { return "Plus" }
        return "Pro"
    }
}
