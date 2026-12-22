import XCTest
@testable import ToastMonitor

final class RowProblemTests: XCTestCase {
    func testOfflineIsExplainedAsConnectionNotRawError() {
        let p = RowProblem.from(service: "X Subscription Premium", error: .transport(URLError(.notConnectedToInternet)))
        XCTAssertEqual(p.title, "X Subscription Premium can’t connect")
        XCTAssertFalse(p.detail.contains("Internet connection appears"))
        XCTAssertFalse(p.opensSettings)
    }

    func testClaudeExpiredPointsToTerminal() {
        let p = RowProblem.from(service: "Claude Pro", error: ServiceError(.claudeLoginExpired, "Login expired — run claude in Terminal"))
        XCTAssertEqual(p.title, "Claude login expired")
        XCTAssertTrue(p.detail.contains("run claude"))
        XCTAssertFalse(p.opensSettings)
    }

    func testGrokExpiredPointsToTerminal() {
        let p = RowProblem.from(service: "X Subscription Premium", error: GrokQuotaClient.expired)
        XCTAssertEqual(p.title, "Grok login expired")
        XCTAssertTrue(p.detail.contains("run grok"))
        XCTAssertFalse(p.opensSettings)
    }

    func testRejectedLoginOffersSettings() {
        let p = RowProblem.from(service: "OpenCode Go", error: .http(401, "HTTP 401"))
        XCTAssertTrue(p.opensSettings)
    }

    func testRedirectRejectionOffersSettingsWithAccountKey() {
        let p = RowProblem.from(service: "OpenCode Go", error: .redirect(302), accountKey: "go")
        XCTAssertEqual(p.title, "OpenCode Go sign-in needs attention")
        XCTAssertTrue(p.opensSettings)
        XCTAssertEqual(p.accountKey, "go")
    }

    func testUnknownErrorKeepsItsText() {
        let p = RowProblem.from(service: "Codex", error: ServiceError("Unexpected response shape"))
        XCTAssertEqual(p.title, "Codex couldn’t refresh")
        XCTAssertTrue(p.detail.hasPrefix("Unexpected response shape"))
    }

    /// A server's own words end up in the message; they must not change what
    /// the row says or offers.
    func testMessageTextDoesNotDecideTheProblem() {
        let p = RowProblem.from(service: "OpenRouter",
                                error: ServiceError(.rejected, "Invalid key (401) — session timed out, keychain offline"),
                                accountKey: "router")
        XCTAssertEqual(p.title, "OpenRouter sign-in needs attention")
        XCTAssertTrue(p.opensSettings)
    }

    func testTransportErrorsAreOfflineOnlyWhenUnreachable() {
        for code in [URLError.Code.timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost] {
            XCTAssertEqual(ServiceError.transport(URLError(code)).kind, .offline)
        }
        // URLSession hands the error over as an NSError.
        XCTAssertEqual(ServiceError.transport(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)).kind, .offline)
        XCTAssertEqual(ServiceError.transport(URLError(.secureConnectionFailed)).kind, .other)
        XCTAssertEqual(DeepSeekBilling.Failure.network.serviceError.kind, .offline)
    }

    func testHTTPStatusKinds() {
        XCTAssertEqual(ServiceError.http(403, "").kind, .rejected)
        XCTAssertEqual(ServiceError.http(429, "").kind, .rateLimited)
        XCTAssertEqual(ServiceError.http(503, "").kind, .server)
        XCTAssertEqual(ServiceError.http(404, "").kind, .other)
    }
}
