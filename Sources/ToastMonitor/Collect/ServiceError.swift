import Foundation

/// Why a quota or balance request failed. Code decides by `kind`; `message`
/// is only ever shown, so rewording it can't change what the app does.
struct ServiceError: Error, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case offline
        case keychain
        case notConfigured
        case needsAPIKey
        /// The saved login or key was refused or expired.
        case rejected
        /// Sent to another address: a login page, or a Wi-Fi portal that
        /// says nothing about the key.
        case redirected
        /// These two renew when their CLI starts.
        case claudeLoginExpired, grokLoginExpired
        case claudeLoginMissing
        case rateLimited
        /// HTTP 5xx.
        case server
        case other
    }

    let kind: Kind
    let message: String

    init(_ kind: Kind, _ message: String) {
        self.kind = kind
        self.message = message
    }

    init(_ message: String) { self.init(.other, message) }

    /// The request never got an answer.
    static func transport(_ error: any Error) -> ServiceError {
        let offline: Set<URLError.Code> = [
            .notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotConnectToHost,
            .cannotFindHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff,
        ]
        let code = (error as? URLError)?.code
        return ServiceError(code.map(offline.contains) == true ? .offline : .other, error.localizedDescription)
    }

    static let noResponse = ServiceError("No HTTP response")

    static func redirect(_ status: Int) -> ServiceError {
        ServiceError(.redirected, "Redirect rejected (HTTP \(status))")
    }

    static func http(_ status: Int, _ message: String) -> ServiceError {
        switch status {
        case 401, 403: return ServiceError(.rejected, message)
        case 429: return ServiceError(.rateLimited, message)
        case 500...: return ServiceError(.server, message)
        default: return ServiceError(message)
        }
    }

    func prefixed(_ prefix: String) -> ServiceError { ServiceError(kind, prefix + message) }
}
