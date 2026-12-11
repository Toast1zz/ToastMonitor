import XCTest
@testable import ToastMonitor

final class CodexPlanNameTests: XCTestCase {
    private func sub(_ price: Double, cycle: String = "monthly") -> Database.Subscription {
        Database.Subscription(id: 1, name: "ChatGPT", plan: "openai", startDate: 0,
                              cycle: cycle, price: price, currency: "USD")
    }

    func testCustomNameWins() {
        XCTAssertEqual(CodexPlanName.resolve(custom: "  Work Codex ", apiPlan: "pro", subscription: sub(20)),
                       "Work Codex")
    }

    func testBlankCustomNameFallsBackToDetection() {
        XCTAssertEqual(CodexPlanName.resolve(custom: "   ", apiPlan: "pro", subscription: nil), "ChatGPT Pro")
    }

    func testAPIPlanBeatsPrice() {
        XCTAssertEqual(CodexPlanName.resolve(custom: nil, apiPlan: "pro", subscription: sub(20)), "ChatGPT Pro")
        XCTAssertEqual(CodexPlanName.resolve(custom: nil, apiPlan: "team", subscription: sub(20)), "ChatGPT Business")
        XCTAssertEqual(CodexPlanName.resolve(custom: nil, apiPlan: "free_workspace", subscription: nil),
                       "ChatGPT Free Workspace")
    }

    func testPriceBandsWhenAPIUnknown() {
        XCTAssertEqual(CodexPlanName.resolve(custom: nil, apiPlan: nil, subscription: sub(8)), "ChatGPT Go")
        XCTAssertEqual(CodexPlanName.resolve(custom: nil, apiPlan: nil, subscription: sub(20)), "ChatGPT Plus")
        XCTAssertEqual(CodexPlanName.resolve(custom: nil, apiPlan: "", subscription: sub(23.5)), "ChatGPT Plus")
        XCTAssertEqual(CodexPlanName.resolve(custom: nil, apiPlan: nil, subscription: sub(200)), "ChatGPT Pro")
        XCTAssertEqual(CodexPlanName.resolve(custom: nil, apiPlan: nil, subscription: sub(2_400, cycle: "yearly")),
                       "ChatGPT Pro")
        XCTAssertEqual(CodexPlanName.resolve(custom: nil, apiPlan: nil, subscription: sub(240, cycle: "yearly")),
                       "ChatGPT Plus")
    }

    func testNothingKnownIsPlainChatGPT() {
        XCTAssertEqual(CodexPlanName.resolve(custom: nil, apiPlan: nil, subscription: nil), "ChatGPT")
        XCTAssertEqual(CodexPlanName.resolve(custom: nil, apiPlan: nil, subscription: sub(0)), "ChatGPT")
    }

    func testParseUsageJSONParsesPrimaryAndSecondaryWindows() throws {
        let now: TimeInterval = 1_800_000_000
        let json: [String: Any] = [
            "plan_type": "plus",
            "rate_limit": [
                "primary_window": [
                    "used_percent": 15,
                    "limit_window_seconds": 18_000,
                    "reset_at": 1_800_010_000,
                ],
                "secondary_window": [
                    "used_percent": 42,
                    "limit_window_seconds": 604_800,
                    "reset_at": 1_800_500_000,
                ],
            ],
        ]
        let parsed = try CodexQuotaClient.parseUsageJSON(json, now: now).get()
        XCTAssertEqual(parsed.planType, "plus")
        XCTAssertEqual(parsed.primary, .init(usedPercent: 15, windowSeconds: 18_000, resetAt: 1_800_010_000))
        XCTAssertEqual(parsed.secondary, .init(usedPercent: 42, windowSeconds: 604_800, resetAt: 1_800_500_000))
        XCTAssertEqual(parsed.primary.shortLabel, "5h")
        XCTAssertEqual(parsed.secondary?.shortLabel, "Weekly")
    }

    func testParseUsageJSONHandlesMissingOrNullSecondaryWindow() throws {
        let now: TimeInterval = 1_800_000_000
        let json: [String: Any] = [
            "plan_type": "plus",
            "rate_limit": [
                "primary_window": [
                    "used_percent": 20,
                    "limit_window_seconds": 18_000,
                    "reset_after_seconds": 3_600,
                ],
                "secondary_window": NSNull(),
            ],
        ]
        let parsed = try CodexQuotaClient.parseUsageJSON(json, now: now).get()
        XCTAssertEqual(parsed.primary, .init(usedPercent: 20, windowSeconds: 18_000, resetAt: 1_800_003_600))
        XCTAssertNil(parsed.secondary)
    }
}
