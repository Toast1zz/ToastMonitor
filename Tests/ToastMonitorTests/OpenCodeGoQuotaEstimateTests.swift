import XCTest
@testable import ToastMonitor

final class OpenCodeGoQuotaEstimateTests: XCTestCase {
    private var dir: URL!
    private var db: Database!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        db = Database.testInstance(path: dir.appendingPathComponent("test.db").path)
    }

    override func tearDown() {
        db.close()
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func turn(_ tool: ToolKind, provider: String?, ts: Int64, input: Int64) -> TurnRecord {
        TurnRecord(tool: tool, sessionID: "\(tool.rawValue)-\(ts)", project: nil, model: "glm-5.3", ts: ts,
                   inputTokens: input, outputTokens: 0, reasoningTokens: 0, cacheRead: 0, cacheWrite: 0,
                   cost: 0, provider: provider)
    }

    func testGoWindowCountsGoCallsFromEveryTool() {
        let now: Int64 = 1_800_000_000
        XCTAssertTrue(db.insertTurns([
            turn(.hermes, provider: "opencode-go", ts: now - 600, input: 1_000),
            turn(.dsh, provider: "opencodego", ts: now - 500, input: 2_000),
            turn(.opencode, provider: "OpenCode-Go", ts: now - 400, input: 4_000),
            turn(.hermes, provider: "custom", ts: now - 300, input: 8_000),
            turn(.hermes, provider: nil, ts: now - 200, input: 16_000),
        ]))
        let summary = db.quotaCycleSummary(
            source: "opencodego", tool: "", windowKey: "5h", usedPercent: 7,
            resetAt: now + 3_600, windowSeconds: 5 * 3600,
            scope: .provider(OpenCodeGoClient.providerNames), now: now)
        XCTAssertEqual(summary.localTokens, 7_000)
    }

    func testGoSamplesComeFromSnapshotsWithAbsoluteResets() {
        let ts = Int64(Date().timeIntervalSince1970)
        XCTAssertTrue(db.insertOGSnapshot(.init(ts: ts, rollingPct: 4, rollingReset: 600,
                                                weeklyPct: 10, weeklyReset: 9_000,
                                                monthlyPct: nil, monthlyReset: nil)))
        let rolling = db.quotaSamples(source: "opencodego", windowKey: "5h", since: 0)
        XCTAssertEqual(rolling.map(\.resetAt), [ts + 600])
        XCTAssertEqual(rolling.map(\.windowSeconds), [5 * 3600])
        XCTAssertEqual(rolling.map(\.usedPct), [4])
        XCTAssertTrue(db.quotaSamples(source: "opencodego", windowKey: "Monthly", since: 0).isEmpty)
    }
}
