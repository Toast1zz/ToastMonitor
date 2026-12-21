import XCTest
import SQLite3
@testable import ToastMonitor

/// Regressions found by the 2026-12-22 audit that no other suite covers.
final class FullAuditTests: XCTestCase {
    private var dir: URL!
    private var db: Database!

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tm-full-audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("tm.db").path
        db = Database.testInstance(path: path)
        db.openAt(path)
    }

    override func tearDown() {
        db.close()
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0) -> Date {
        Calendar.app.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func subscription(start: Date, end: Date? = nil, cycle: String, price: Double) -> Database.Subscription {
        .init(id: 1, name: "Plan", plan: "openai", startDate: Int64(start.timeIntervalSince1970),
              endDate: end.map { Int64($0.timeIntervalSince1970) } ?? 0,
              cycle: cycle, price: price, currency: "USD")
    }

    // MARK: Calendar and subscriptions

    /// A Buddhist or Japanese system calendar would otherwise shift every day key.
    func testDayKeysUseTheGregorianCalendar() {
        XCTAssertEqual(Calendar.app.identifier, .gregorian)
        XCTAssertEqual(Calendar.app.timeZone, Calendar.current.timeZone)
        XCTAssertEqual(Calendar.app.firstWeekday, Calendar.current.firstWeekday)
    }

    func testOnlyASubscriptionThatOutlivesTheCycleRenews() throws {
        let start = date(2026, 12, 1), now = date(2026, 12, 10)
        func renews(end: Date?) throws -> Bool {
            try XCTUnwrap(SubscriptionMath.cycleInfo(start: Int64(start.timeIntervalSince1970),
                                                     end: end.map { Int64($0.timeIntervalSince1970) } ?? 0,
                                                     cycle: "monthly", now: now)).renews
        }
        XCTAssertTrue(try renews(end: nil))
        XCTAssertTrue(try renews(end: date(2027, 3, 1)))
        XCTAssertFalse(try renews(end: date(2026, 12, 20)))
        XCTAssertFalse(try renews(end: date(2027, 1, 1)), "ends exactly when the cycle does")
    }

    func testMonthlyPriceOfEveryCycle() {
        let start = date(2026, 1, 1)
        XCTAssertEqual(SubscriptionMath.monthlyPrice(subscription(start: start, cycle: "monthly", price: 20)), 20)
        XCTAssertEqual(SubscriptionMath.monthlyPrice(subscription(start: start, cycle: "yearly", price: 240)), 20)
        XCTAssertEqual(SubscriptionMath.monthlyPrice(subscription(start: start, cycle: "weekly", price: 6)), 26)
        // $6 a week is a Plus-sized plan, not a $6 one.
        XCTAssertEqual(CodexPlanName.tier(subscription: subscription(start: start, cycle: "weekly", price: 6)), "Plus")
    }

    func testCodexWindowOfAMonthIsMonthly() {
        XCTAssertEqual(CodexQuotaClient.Window.shortLabel(for: 30 * 86400), "Monthly")
        XCTAssertEqual(CodexQuotaClient.Window.shortLabel(for: 28 * 86400), "Monthly")
        XCTAssertEqual(CodexQuotaClient.Window.shortLabel(for: 7 * 86400), "Weekly")
        XCTAssertEqual(CodexQuotaClient.Window.shortLabel(for: 5 * 3600), "5h")
    }

    // MARK: Store

    /// A later snapshot of the same message can report a larger one-hour share.
    func testGrowingOneHourCacheWriteIsStored() {
        func turn(_ oneHour: Int64?) -> TurnRecord {
            TurnRecord(tool: .claude, sessionID: "s", project: nil, model: "claude-opus-5-5", ts: 1_000,
                       inputTokens: 10, outputTokens: 10, cacheRead: 0, cacheWrite: 1_000, cacheWrite1h: oneHour,
                       cost: 1, eventID: "m1", usageMerge: .keepGreater)
        }
        for share: Int64? in [nil, 100, 1_000, 400] { XCTAssertTrue(db.insertTurns([turn(share)])) }
        XCTAssertEqual(db.turnCount(), 1)
        var handle: OpaquePointer?, stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dir.appendingPathComponent("tm.db").path, &handle, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(sqlite3_prepare_v2(handle, "SELECT cache_write_1h FROM turns;", -1, &stmt, nil), SQLITE_OK)
        defer { sqlite3_finalize(stmt) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int64(stmt, 0), 1_000)
    }

    /// Hermes can drop a session's row while its usage stays.
    func testHermesUsageWithoutASessionRowStillListsTheSession() {
        let turn = TurnRecord(tool: .hermes, sessionID: "gone", project: nil, model: "gpt-6-sol", ts: 5_000,
                              inputTokens: 10, outputTokens: 5, cacheRead: 0, cacheWrite: 0, cost: 0, eventID: "h1")
        let result = CollectorEngine.prepareAndCommit(database: db) { _ in ([turn], []) }
        XCTAssertTrue(result.committed)
        XCTAssertEqual(db.sessions(tool: .hermes).map(\.sessionID), ["gone"])
    }

    /// The upkeep used to run only when OpenRouter was connected.
    func testUpkeepRunsWithoutOpenRouterAndOncePerWeek() {
        db.optimizeIfDue()
        XCTAssertNotNil(db.setting("vacuum_last"))
        let recent = "\(Int64(Date().timeIntervalSince1970) - 86400)"
        XCTAssertTrue(db.setSetting("vacuum_last", recent))
        db.optimizeIfDue()
        XCTAssertEqual(db.setting("vacuum_last"), recent)
    }

    /// Harness rewrites a session into a new log version when it upgrades.
    func testMigratedHarnessSessionCountsEachStepOnce() throws {
        func step(_ n: Int, _ input: Int) -> String {
            #"{"type":"assistant/message","seq":\#(n),"time":\#(1793012262429 + n),"data":{"turn":1,"step":\#(n),"message":{"role":"assistant","content":[],"source":{"kind":"model","provider":"p","model":"gpt-6.1-sol"}},"usage":{"inputTokens":\#(input),"outputTokens":13}}}"#
        }
        func scan(_ name: String, version: Int, _ steps: [String]) throws {
            let path = dir.appendingPathComponent(name).path
            let head = #"{"type":"session","version":\#(version),"id":"session-m","createdAt":1793012227102,"cwd":"/tmp/p"}"#
            try (([head] + steps).joined(separator: "\n") + "\n").write(toFile: path, atomically: true, encoding: .utf8)
            XCTAssertTrue(db.insertTurns(DSHParser.scanLogs(knownPaths: [path], database: db).turns))
        }
        try scan("session.v3.jsonl", version: 3, [step(1, 100), step(2, 200)])
        XCTAssertEqual(db.turnCount(), 2)
        try scan("session.v4.jsonl", version: 4, [step(1, 100), step(2, 200), step(3, 300)])
        XCTAssertEqual(db.turnCount(), 3)
    }

    /// Quitting mid-pull used to leave a full copy of the mirror behind for good.
    func testPullRemovesStagingLeftByAnEarlierLaunch() throws {
        let abandoned = dir.appendingPathComponent(".pull-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
        var duringPull: [String] = []
        _ = RemoteMirror.updateMirror(root: dir.appendingPathComponent("mirror").path, publication: NSLock(),
                                      databases: { _ in [] }) { staging in
            // A second pull running at the same time must not remove this one's copy.
            RemoteMirror.removeAbandonedStaging(in: self.dir)
            duringPull = [abandoned.path, staging].filter { FileManager.default.fileExists(atPath: $0) }
            return "stop"
        }
        XCTAssertEqual(duringPull.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains { $0.hasPrefix(".pull-") })
    }
}
