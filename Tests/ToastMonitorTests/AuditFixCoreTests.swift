import XCTest
import SQLite3
@testable import ToastMonitor

final class AuditFixCoreTests: XCTestCase {
    private func isolated(_ body: (Database, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = Database.testInstance(path: dir.appendingPathComponent("test.db").path)
        defer { db.close() }
        try body(db, dir)
    }

    // MARK: - P1: legacy-derived cleanup without double-counting

    func testManualRebuildRemovesLegacyDerivedWithoutDoubleCounting() throws {
        try isolated { db, dir in
            let file = dir.appendingPathComponent("s.jsonl")
            let line = #"{"type":"assistant","sessionId":"s","message":{"id":"a","usage":{"input_tokens":100,"output_tokens":20}}}"#
            try Data((line + "\n").utf8).write(to: file)

            let legacy = TurnRecord(tool: .claude, sessionID: "s", project: nil, model: "claude-sonnet-4",
                                    ts: 100, inputTokens: 100, outputTokens: 20, cacheRead: 0, cacheWrite: 0,
                                    cost: 0, eventID: "legacy-derived:claude:s:100:100:20:1")
            XCTAssertTrue(db.insertTurns([legacy]))
            XCTAssertEqual(db.turnCount(), 1)

            XCTAssertTrue(db.resetLocalUsage(claudePaths: [file.path], codexPaths: []))
            XCTAssertEqual(db.turnCount(), 1)
            XCTAssertEqual(db.totals(from: 0, to: .max).input, 100)
            XCTAssertEqual(db.rollupMismatchCount(), 0)
        }
    }

    func testMigrationRecountRemovesLegacyDerivedAndPreservesEmptyLog() throws {
        try isolated { db, dir in
            let validFile = dir.appendingPathComponent("s1.jsonl")
            let line = #"{"type":"assistant","sessionId":"s1","message":{"id":"a","usage":{"input_tokens":50,"output_tokens":10}}}"#
            try Data((line + "\n").utf8).write(to: validFile)

            let emptyFile = dir.appendingPathComponent("s2.jsonl")
            try Data().write(to: emptyFile)

            let legacy1 = TurnRecord(tool: .claude, sessionID: "s1", project: nil, model: "claude-sonnet-4",
                                     ts: 100, inputTokens: 50, outputTokens: 10, cacheRead: 0, cacheWrite: 0,
                                     cost: 0, eventID: "legacy-derived:claude:s1:100:50:10:1")
            let legacy2 = TurnRecord(tool: .claude, sessionID: "s2", project: nil, model: "claude-sonnet-4",
                                     ts: 200, inputTokens: 75, outputTokens: 5, cacheRead: 0, cacheWrite: 0,
                                     cost: 0, eventID: "legacy-derived:claude:s2:200:75:5:2")
            XCTAssertTrue(db.insertTurns([legacy1, legacy2]))
            XCTAssertTrue(db.setSetting("usage_recount_v7", "pending"))

            db.recountMiscountedUsage(claudePaths: [validFile.path, emptyFile.path], codexPaths: [], dshPaths: [])
            XCTAssertEqual(db.setting("usage_recount_v7"), "done")
            // s1 replaced legacy-derived with claude:s1:a (1 row), s2 kept its legacy-derived row (1 row).
            XCTAssertEqual(db.turnCount(), 2)
            XCTAssertEqual(db.totals(from: 0, to: .max).input, 125)
            XCTAssertEqual(db.rollupMismatchCount(), 0)
        }
    }

    // MARK: - P2: Manual rebuild succeeds when a deleted subagent / stale event_id is absent

    func testManualRebuildNotBlockedByDeletedSubagentEventID() throws {
        try isolated { db, dir in
            let mainFile = dir.appendingPathComponent("s.jsonl")
            let line = #"{"type":"assistant","sessionId":"s","message":{"id":"main1","usage":{"input_tokens":40,"output_tokens":10}}}"#
            try Data((line + "\n").utf8).write(to: mainFile)

            let mainTurn = TurnRecord(tool: .claude, sessionID: "s", project: nil, model: "m", ts: 100,
                                      inputTokens: 40, outputTokens: 10, cacheRead: 0, cacheWrite: 0,
                                      cost: 0, eventID: "claude:s:main1")
            let deletedSubagentTurn = TurnRecord(tool: .claude, sessionID: "s", project: nil, model: "m", ts: 110,
                                                 inputTokens: 15, outputTokens: 5, cacheRead: 0, cacheWrite: 0,
                                                 cost: 0, eventID: "claude:s:subagent-pruned")
            XCTAssertTrue(db.insertTurns([mainTurn, deletedSubagentTurn]))

            // Rebuild should succeed (main file is intact) and preserve the pruned subagent row.
            XCTAssertTrue(db.resetLocalUsage(claudePaths: [mainFile.path], codexPaths: []))
            XCTAssertEqual(db.turnCount(), 2)
            XCTAssertEqual(db.totals(from: 0, to: .max).input, 55)
            XCTAssertEqual(db.rollupMismatchCount(), 0)
        }
    }

    func testManualRebuildStillRejectsEmptyLogAlongsideValidLog() throws {
        try isolated { db, dir in
            let validFile = dir.appendingPathComponent("s1.jsonl")
            let line = #"{"type":"assistant","sessionId":"s1","message":{"id":"a","usage":{"input_tokens":50,"output_tokens":10}}}"#
            try Data((line + "\n").utf8).write(to: validFile)

            let emptyFile = dir.appendingPathComponent("s2.jsonl")
            try Data().write(to: emptyFile)

            let r1 = TurnRecord(tool: .claude, sessionID: "s1", project: nil, model: "m", ts: 100,
                                inputTokens: 50, outputTokens: 10, cacheRead: 0, cacheWrite: 0,
                                cost: 0, eventID: "claude:s1:a")
            let r2 = TurnRecord(tool: .claude, sessionID: "s2", project: nil, model: "m", ts: 200,
                                inputTokens: 80, outputTokens: 10, cacheRead: 0, cacheWrite: 0,
                                cost: 0, eventID: "claude:s2:b")
            XCTAssertTrue(db.insertTurns([r1, r2]))

            XCTAssertFalse(db.resetLocalUsage(claudePaths: [validFile.path, emptyFile.path], codexPaths: []))
            XCTAssertEqual(db.turnCount(), 2)
        }
    }

    // MARK: - P2: QuotaCycleEstimator Int64 overflow safety

    func testQuotaCycleEstimatorHandlesExtremeValuesWithoutOverflow() {
        let hugeRaw = QuotaCycleEstimator.RawModelUsage(
            rawModel: "claude-opus-4-6",
            tokens: Int64.max / 2,
            apiCost: 1e-12,
            input: 0, output: 0, cacheRead: 0, cacheWrite: 0
        )
        let summary = QuotaCycleEstimator.estimate(
            source: "claude",
            windowKey: "5h",
            usedPercent: 10.0,
            resetAt: 20_000,
            windowSeconds: 18_000,
            rawModels: [hugeRaw],
            samples: [],
            intervalLocals: []
        )
        XCTAssertNil(summary.estimatedTotalTokens)
        XCTAssertNil(summary.estimatedRemainingTokens)
        XCTAssertTrue(summary.modelCapacities.isEmpty)
    }

    // MARK: - P3: exportRedacted preserves usage_period_week_start

    func testExportRedactedPreservesWeekStartSetting() throws {
        try isolated { db, dir in
            XCTAssertTrue(db.setSetting("usage_period_week_start", "sunday"))
            XCTAssertTrue(db.setSetting("usage_period_mode", "calendar"))
            XCTAssertTrue(db.setSetting("remote_feed_url", "https://secret.example/feed"))

            let exportedPath = dir.appendingPathComponent("exported.db").path
            XCTAssertTrue(db.exportRedacted(to: exportedPath))

            let exported = Database.testInstance(path: exportedPath)
            defer { exported.close() }
            XCTAssertEqual(exported.setting("usage_period_week_start"), "sunday")
            XCTAssertEqual(exported.setting("usage_period_mode"), "calendar")
            XCTAssertNil(exported.setting("remote_feed_url"))
        }
    }

    // MARK: - P3: SubscriptionMath.recordedName undated fallback & expiry

    func testSubscriptionMathRecordedNameUndatedFallbackAndPrecedence() {
        let now = Date(timeIntervalSince1970: 100_000)
        let undatedActive = Database.Subscription(
            id: 1, name: "Legacy Pro", plan: "grok",
            startDate: 0, endDate: 0, cycle: "monthly", price: 0, currency: "USD"
        )
        let undatedExpired = Database.Subscription(
            id: 2, name: "Expired Legacy", plan: "grok",
            startDate: 0, endDate: 50_000, cycle: "monthly", price: 0, currency: "USD"
        )
        let datedActive = Database.Subscription(
            id: 3, name: "SuperGrok", plan: "grok",
            startDate: 90_000, endDate: 0, cycle: "monthly", price: 30, currency: "USD"
        )
        let datedFuture = Database.Subscription(
            id: 4, name: "Future Plan", plan: "grok",
            startDate: 200_000, endDate: 0, cycle: "monthly", price: 40, currency: "USD"
        )

        XCTAssertEqual(SubscriptionMath.recordedName("grok", in: [undatedActive], now: now), "Legacy Pro")
        XCTAssertNil(SubscriptionMath.recordedName("grok", in: [undatedExpired], now: now))
        XCTAssertEqual(SubscriptionMath.recordedName("grok", in: [undatedActive, datedFuture], now: now), "Legacy Pro")
        XCTAssertEqual(SubscriptionMath.recordedName("grok", in: [undatedActive, datedActive], now: now), "SuperGrok")
    }

    // MARK: - P3: DataMaintenance.isSQLiteFile streaming header boundaries

    func testIsSQLiteFileBoundaries() throws {
        try isolated { db, dir in
            XCTAssertTrue(DataMaintenance.isSQLiteFile(URL(fileURLWithPath: db.dbPath)))

            let empty = dir.appendingPathComponent("empty.db")
            try Data().write(to: empty)
            XCTAssertFalse(DataMaintenance.isSQLiteFile(empty))

            let short = dir.appendingPathComponent("short.db")
            try Data("SQLite format 3".utf8).write(to: short) // 15 bytes, missing NUL
            XCTAssertFalse(DataMaintenance.isSQLiteFile(short))

            let wrong = dir.appendingPathComponent("wrong.db")
            try Data("Not a SQLite file at all".utf8).write(to: wrong)
            XCTAssertFalse(DataMaintenance.isSQLiteFile(wrong))

            let missing = dir.appendingPathComponent("missing.db")
            XCTAssertFalse(DataMaintenance.isSQLiteFile(missing))
        }
    }

    // MARK: - P3: sessions() fast path matches expected ordering & totals

    func testSessionsNewestFastPathMatchesOrderingAndTotals() throws {
        try isolated { db, _ in
            let s1 = SessionInfo(tool: .claude, sessionID: "s1", title: "Older", project: "p1", model: "m", created: 100, updated: 100)
            let s2 = SessionInfo(tool: .claude, sessionID: "s2", title: "Newer", project: "p2", model: "m", created: 200, updated: 300)
            let s3 = SessionInfo(tool: .codex, sessionID: "s3", title: "Middle", project: "p3", model: "m", created: 150, updated: 200)
            XCTAssertTrue(db.upsertSessions([s1, s2, s3]))
            XCTAssertTrue(db.insertTurns([
                TurnRecord(tool: .claude, sessionID: "s2", project: "p2", model: "m", ts: 250,
                           inputTokens: 120, outputTokens: 30, cacheRead: 10, cacheWrite: 0, cost: 1.5, eventID: "claude:s2:1")
            ]))

            let rows = db.sessions(sort: .newest, limit: 2)
            XCTAssertEqual(rows.map(\.sessionID), ["s2", "s3"])
            XCTAssertEqual(rows.first?.input, 120)
            XCTAssertEqual(rows.first?.output, 30)
        }
    }

    // MARK: - DeepSeek Flash alias unification (Pricing + DB -> Popover/Analysis)

    func testDeepSeekFlashAndV41FlashPricingAndAggregationUnify() throws {
        let baseCost = Pricing.estimate(model: "deepseek-v4.1-flash", input: 1_000_000, output: 1_000_000, cacheRead: 500_000, cacheWrite: 200_000)
        XCTAssertNotNil(baseCost)
        for alias in ["deepseek-flash", "deepseek/deepseek-flash", "deepseek/deepseek-v4.1-flash", "deepseek-v4-1-flash"] {
            XCTAssertEqual(
                Pricing.estimate(model: alias, input: 1_000_000, output: 1_000_000, cacheRead: 500_000, cacheWrite: 200_000),
                baseCost,
                "pricing mismatch for \(alias)"
            )
        }

        try isolated { db, _ in
            let now = Int64(Date().timeIntervalSince1970) - 60
            let t1 = TurnRecord(tool: .opencode, sessionID: "s1", project: nil, model: "deepseek-flash", ts: now,
                                inputTokens: 100, outputTokens: 20, cacheRead: 30, cacheWrite: 0, cost: 0.10, eventID: "oc:1")
            let t2 = TurnRecord(tool: .hermes, sessionID: "s2", project: nil, model: "deepseek/deepseek-v4.1-flash", ts: now,
                                inputTokens: 200, outputTokens: 40, cacheRead: 60, cacheWrite: 0, cost: 0.25, eventID: "hm:2")
            XCTAssertTrue(db.insertTurns([t1, t2]))

            let popEntries = PopoverHomeView.modelShareEntries(aggs: db.modelAggregates(from: 0, to: now + 60))
            XCTAssertEqual(popEntries.count, 1)
            XCTAssertEqual(popEntries.first?.name, "DeepSeek V4.1 Flash")
            XCTAssertEqual(popEntries.first?.value, 450)

            let analysis = UsageAnalysisView.build(
                aggs: [],
                modelAggs: db.dailyAggregatesByModel(days: 7),
                grouping: .byModel,
                range: .d7,
                modelColors: [:]
            )
            XCTAssertEqual(analysis.aggregates.count, 1)
            XCTAssertEqual(analysis.aggregates.first?.name, "DeepSeek V4.1 Flash")
            XCTAssertEqual(analysis.aggregates.first?.tokens, 450)
            XCTAssertEqual(analysis.aggregates.first?.calls, 2)
            XCTAssertEqual(analysis.aggregates.first?.cost ?? 0, 0.35, accuracy: 1e-9)
        }
    }
}
