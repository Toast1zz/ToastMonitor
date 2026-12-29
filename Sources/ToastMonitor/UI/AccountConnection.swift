import Foundation

/// Whether each quota/balance account counts as connected. The popover and
/// the dashboard share these definitions so the same account never reads
/// "Not configured" on one surface while showing numbers on the other.
///
/// Cached numbers count as connected: `configured` is only set once the
/// credential read finishes, and an account with data must not fold away
/// (or show as unconfigured) while that async read is in flight or when the
/// Keychain is locked.
@MainActor
enum AccountConnection {
    static var claude: Bool {
        let quota = ClaudeQuotaClient.shared
        return quota.enabled
            && (quota.state.configured || quota.state.sevenDay != nil
                || quota.state.lastSync > 0 || quota.state.error != nil)
    }

    enum OpenCodeGoState: Equatable {
        case connected
        case keychainLocked
        case needsAPIKey
        case failed
        case notConfigured

        var isConnected: Bool {
            switch self {
            case .connected, .keychainLocked, .needsAPIKey, .failed: return true
            case .notConfigured: return false
            }
        }
    }

    static func openCodeGoState(configured: Bool, error: ServiceError?) -> OpenCodeGoState {
        if configured {
            return error == nil ? .connected : .failed
        }
        switch error?.kind {
        case nil, .notConfigured: return .notConfigured
        case .needsAPIKey: return .needsAPIKey
        case .keychain: return .keychainLocked
        default: return .failed
        }
    }

    static func openCodeGo(configured: Bool, lastSync: Int64, error: ServiceError?) -> Bool {
        openCodeGoState(configured: configured, error: error).isConnected || lastSync > 0
    }

    static func openCodeGoRowStatus(configured: Bool, error: ServiceError?) -> String {
        switch openCodeGoState(configured: configured, error: error) {
        case .keychainLocked: return "Keychain locked"
        case .needsAPIKey: return "API key needed"
        case .failed: return "Error"
        case .notConfigured, .connected: return "Not configured"
        }
    }

    static func openCodeGoSettingsStatus(configured: Bool, error: ServiceError?) -> String {
        switch openCodeGoState(configured: configured, error: error) {
        case .connected: return "Connected"
        case .needsAPIKey: return "API key needed"
        case .keychainLocked, .failed: return "Error"
        case .notConfigured: return "Not connected"
        }
    }

    static var openCodeGo: Bool {
        let client = OpenCodeGoClient.shared
        return openCodeGo(configured: client.configured, lastSync: client.state.lastSync, error: client.state.error)
    }

    static func codex(subscriptions: [Database.Subscription], now: Date = Date()) -> Bool {
        let subscribed = SubscriptionMath.activeCodexSubscription(in: subscriptions, now: now) != nil
        return subscribed || (CodexQuotaClient.shared.enabled && CodexQuotaClient.shared.state.lastSync > 0)
    }

    /// A failing source (expired cookie, locked Keychain) is still a connected
    /// one — its card has to stay visible to show the error.
    static var commandCode: Bool {
        let state = CommandCodeQuotaClient.shared.state
        return state.configured || state.lastSync > 0 || state.monthlyUsedPercent != nil
            || (state.error.map { $0.kind != .notConfigured } ?? false)
    }

    /// Connected once `grok login` left a token; an expired one stays
    /// connected so the card can say so.
    static var grok: Bool {
        let client = GrokQuotaClient.shared
        return client.enabled && (client.state.configured || client.state.lastSync > 0)
    }

    /// Connected once Antigravity has run on this Mac; a closed app stays
    /// connected so its card keeps the last reading.
    static var antigravity: Bool {
        let client = AntigravityQuotaClient.shared
        return client.enabled && (client.state.configured || client.state.lastSync > 0)
    }

    /// A failing key stays connected so its row can show the error.
    static var vercel: Bool {
        let state = VercelTokenPassClient.shared.state
        return state.configured || state.lastSync > 0 || state.error != nil
    }

    static var openRouter: Bool { OpenRouterClient.shared.hasKey }

    static var deepSeek: Bool { DeepSeekBillingClient.shared.state.kind != nil }
}
