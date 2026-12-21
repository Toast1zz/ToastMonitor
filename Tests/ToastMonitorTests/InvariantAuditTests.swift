import XCTest
import SQLite3
@testable import ToastMonitor

final class InvariantAuditTests: XCTestCase {
    private func isolated(_ body: (Database, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = Database.testInstance(path: dir.appendingPathComponent("test.db").path)
        defer { db.close() }
        try body(db, dir)
    }

    func testRetryAfterFailedBackup() throws {
        try isolated { db, dir in
            let bad = dir.appendingPathComponent("file")
            try Data().write(to: bad)
            DataMaintenance.maybeCreateRoutineBackupIfDue(database: db, backupDirectory: bad)
            XCTAssertNil(db.setting("routine_backup_last"))
            let good = dir.appendingPathComponent("good")
            DataMaintenance.maybeCreateRoutineBackupIfDue(database: db, backupDirectory: good)
            XCTAssertEqual(DataMaintenance.availableBackups(in: good).count, 1)
            XCTAssertNotNil(DataMaintenance.createBackup(database: db, backupDirectory: good))
        }
    }

    func testUnreadableHistorySurvivesEmptyLog() throws {
        try isolated { db, dir in
            let path = dir.appendingPathComponent("abc.jsonl")
            try Data().write(to: path)
            let row = TurnRecord(tool: .claude, sessionID: "abc", project: nil, model: "m", ts: 100,
                                 inputTokens: 100, outputTokens: 0, cacheRead: 0, cacheWrite: 0,
                                 cost: 0, eventID: "claude:abc:1")
            XCTAssertTrue(db.insertTurns([row]))
            XCTAssertEqual(db.turnCount(), 1)
            _ = db.resetLocalUsage(claudePaths: [path.path], codexPaths: [])
            let replay = ClaudeCodeParser.scan(knownPaths: [path.path], database: db)
            XCTAssertTrue(db.insertTurns(replay.turns))
            XCTAssertEqual(db.turnCount(), 1)
        }
    }

    func testFutureUsageExcludedFromDaily() throws {
        try isolated { db, _ in
            let now = Int64(Date().timeIntervalSince1970)
            let row = TurnRecord(tool: .codex, sessionID: "abc", project: nil, model: "m", ts: now + 3600,
                                 inputTokens: 100, outputTokens: 0, cacheRead: 0, cacheWrite: 0, cost: 0)
            XCTAssertTrue(db.insertTurns([row]))
            XCTAssertEqual(db.totals(from: 0, to: now).input, 0)
            XCTAssertEqual(db.dailyAggregates(days: 7).reduce(0) { $0 + $1.input }, 0)
            XCTAssertEqual(db.dailyAggregatesByModel(days: 7).reduce(0) { $0 + $1.input }, 0)
        }
    }

    func testFuturePlanDoesNotOverrideCurrent() {
        let now = Date(timeIntervalSince1970: 100000)
        func plan(_ id: String) -> Database.Subscription {
            .init(id: 1, name: "Future", plan: id, startDate: 200000, endDate: 0,
                  cycle: "monthly", price: 1, currency: "USD")
        }
        XCTAssertEqual(GrokQuotaClient.plan(subscriptions: [plan("grok")], apiPlan: "Current", now: now), "Current")
        XCTAssertEqual(AntigravityQuotaClient.plan(subscriptions: [plan("google")], apiPlan: "Current", now: now), "Current")
    }

    func testOnlyConfirmedDeviceCounts() throws {
        try isolated { db, _ in
            let rows = ["a", "b"].map { host in
                TurnRecord(tool: .antigravity, sessionID: host, project: nil, model: "m", ts: 3000,
                           inputTokens: 100, outputTokens: 0, cacheRead: 0, cacheWrite: 0, cost: 1,
                           sourceInstance: "ssh:" + RemoteMirror.digest(host), eventID: "antigravity:" + host)
            }
            XCTAssertTrue(db.insertTurns(rows))
            let usage = db.quotaCycleModelTotals(tool: "antigravity", start: 0, end: 4000,
                                                 remoteSince: ["ssh:" + RemoteMirror.digest("a"): 2000])
            XCTAssertEqual(usage.reduce(0) { $0 + $1.tokens }, 100)
        }
    }

    func testMigrationMustKeepEmptyLogHistory() throws {
        try isolated { db, dir in
            let path = dir.appendingPathComponent("abc.jsonl")
            try Data().write(to: path)
            let row = TurnRecord(tool: .claude, sessionID: "abc", project: nil, model: "m", ts: 100,
                                 inputTokens: 100, outputTokens: 0, cacheRead: 0, cacheWrite: 0,
                                 cost: 0, eventID: "claude:abc:1")
            XCTAssertTrue(db.insertTurns([row]))
            XCTAssertTrue(db.setSetting("usage_recount_v7", "pending"))
            db.recountMiscountedUsage(claudePaths: [path.path], codexPaths: [], dshPaths: [])
            XCTAssertEqual(db.turnCount(), 1)
        }
    }

    func testLateOpenCodeParts() throws {
        try isolated { db, dir in
            let path = dir.appendingPathComponent("source.db").path
            var src: OpaquePointer?
            XCTAssertEqual(sqlite3_open(path, &src), SQLITE_OK)
            defer { sqlite3_close(src) }
            let t = Int64(Date().timeIntervalSince1970 * 1000) - 9000
            func exec(_ sql: String) { XCTAssertEqual(sqlite3_exec(src, sql, nil, nil, nil), SQLITE_OK) }
            exec("""
            CREATE TABLE message(id TEXT PRIMARY KEY, time_updated INTEGER, data TEXT);
            CREATE TABLE part(message_id TEXT, data TEXT);
            INSERT INTO message VALUES ('m', \(t+3000),
             '{"role":"assistant","modelID":"m","time":{"created":\(t),"completed":\(t+3000)},"tokens":{"output":100}}');
            """)
            PerfCollector.scanOpenCode(database: db, path: path)
            exec("""
            INSERT INTO part VALUES ('m','{"type":"step-start"}');
            INSERT INTO part VALUES ('m','{"type":"text","time":{"start":\(t+1000),"end":\(t+3000)}}');
            """)
            PerfCollector.scanOpenCode(database: db, path: path)
            XCTAssertEqual(db.perfPoints(days: 2).count, 1)
            exec("UPDATE message SET time_updated=time_updated+1;")
            PerfCollector.scanOpenCode(database: db, path: path)
            XCTAssertEqual(db.perfPoints(days: 2).count, 1)
        }
    }
}

extension InvariantAuditTests {
    func testTruncatedReplayCannotReplacePartialHistory() throws {
        try isolated { db, dir in
            let file = dir.appendingPathComponent("s.jsonl")
            let one = #"{"type":"assistant","sessionId":"s","message":{"id":"a","usage":{"input_tokens":2,"output_tokens":1}}}"#
            let two = one.replacingOccurrences(of: #""id":"a""#, with: #""id":"b""#)
            try Data((one + "\n" + two + "\n").utf8).write(to: file)
            XCTAssertTrue(db.resetLocalUsage(claudePaths: [file.path], codexPaths: []))
            let cursor = db.scanState(file.path)
            XCTAssertEqual(db.turnCount(), 2)
            try Data((one + "\n").utf8).write(to: file)
            XCTAssertFalse(db.resetLocalUsage(claudePaths: [file.path], codexPaths: []))
            XCTAssertEqual(db.scanState(file.path).size, cursor.size)
            XCTAssertEqual(db.turnCount(), 2)
            XCTAssertEqual(db.rollupMismatchCount(), 0)
        }
    }

    func testBackupLimitKeepsRecoverableOriginal() throws {
        try isolated { db, dir in
            let source = dir.appendingPathComponent("backup.db")
            let target = source.appendingPathExtension("lzfse")
            XCTAssertTrue(db.backup(to: source.path))
            XCTAssertFalse(DataMaintenance.compress(source, to: target, limit: 100))
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            XCTAssertTrue(DataMaintenance.passesIntegrityCheck(source))
        }
    }

    func testMirrorPublicationRejectsPartialAndCorruptCopies() throws {
        try isolated { db, dir in
            let mirror = dir.appendingPathComponent("mirror").path
            let lock = NSLock()
            func publish() -> String? {
                RemoteMirror.updateMirror(root: mirror, publication: lock,
                                          databases: RemoteTool.antigravity.databases(in:)) { staging in
                    try? FileManager.default.createDirectory(atPath: staging + "/antigravity-cli",
                                                             withIntermediateDirectories: true)
                    return db.backup(to: AntigravityParser.summariesPath(in: staging + "/antigravity-cli"))
                        ? nil : "backup failed"
                }
            }
            XCTAssertTrue(db.setSetting("sentinel", "original"))
            XCTAssertNil(publish())
            let target = AntigravityParser.summariesPath(in: mirror + "/antigravity-cli")
            let original = try Data(contentsOf: URL(fileURLWithPath: target))
            for failed in [true, false] {
                let result = RemoteMirror.updateMirror(root: mirror, publication: lock,
                                                       databases: RemoteTool.antigravity.databases(in:)) { staging in
                    try? Data("broken".utf8).write(to: URL(fileURLWithPath: AntigravityParser.summariesPath(in: staging + "/antigravity-cli")))
                    return failed ? "transfer failed" : nil
                }
                XCTAssertNotNil(result)
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target)), original)
            }
            XCTAssertTrue(db.setSetting("sentinel", "new"))
            XCTAssertNil(publish())
            XCTAssertNotEqual(try Data(contentsOf: URL(fileURLWithPath: target)), original)
        }
    }

    func testChangingHostRevokesQuotaAttributionAndKeepsIndependentCursors() throws {
        try isolated { db, _ in
            // A confirmation belongs to one device; another host is another device.
            XCTAssertTrue(DeviceStore.update(db) { $0 = [RemoteDevice(host: "one", sameAccount: ["google": 120])] })
            XCTAssertEqual(DeviceStore.sharedSince(.google, database: db), ["ssh:" + RemoteMirror.digest("one"): 120])
            XCTAssertTrue(DeviceStore.update(db) { $0 = [RemoteDevice(host: "two")] })
            XCTAssertEqual(DeviceStore.sharedSince(.google, database: db), [:])
            XCTAssertNotEqual(AntigravityParser.watermarkKey("abc", instance: "ssh:a"),
                              AntigravityParser.watermarkKey("abc", instance: "ssh:b"))
        }
    }

    @MainActor func testClearingFeedSwitchesSourcesBackToLocal() throws {
        try isolated { db, _ in
            let remote = HermesRemoteClient.shared
            XCTAssertTrue(remote.provision(url: "https://example.invalid/feed", database: db))
            for tool in ToolKind.allCases where tool.supportsRemoteSource {
                XCTAssertTrue(db.setSetting(tool.sourceKey, "remote"))
            }
            let revision = db.setting("feed_revision")
            XCTAssertTrue(remote.provision(url: nil, database: db))
            XCTAssertNil(db.setting("remote_feed_url"))
            XCTAssertNotEqual(revision, db.setting("feed_revision"))
            for tool in ToolKind.allCases where tool.supportsRemoteSource {
                XCTAssertEqual(db.setting(tool.sourceKey) ?? tool.defaultSource, "local")
            }
        }
    }

    @MainActor func testPreferenceLastWriteWinsAndFailuresAreReported() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let db = Database.testInstance(path: url.path)
        defer { db.close(); try? FileManager.default.removeItem(at: url) }
        let writer = QuotaPreferenceWriter()
        let key = "test_permission"
        writer.save(key: key, on: true, database: db) { _ in XCTFail("superseded") }
        let result: Bool = await withCheckedContinuation { continuation in
            writer.save(key: key, on: false, database: db) { continuation.resume(returning: $0) }
        }
        XCTAssertTrue(result)
        XCTAssertNil(db.setting(key))
        db.close()
        let failed: Bool = await withCheckedContinuation { continuation in
            writer.save(key: key, on: true, database: db) { continuation.resume(returning: $0) }
        }
        XCTAssertFalse(failed)
        XCTAssertNotNil(writer.error)
    }
}

extension InvariantAuditTests {
    func testRebuildCursorFailureRollsBackNewUsage() throws {
        try isolated { db, dir in
            let path = dir.appendingPathComponent("s.jsonl")
            let one = #"{"type":"assistant","sessionId":"s","message":{"id":"a","usage":{"input_tokens":2,"output_tokens":1}}}"#
            try Data((one + "\n").utf8).write(to: path)
            XCTAssertTrue(db.resetLocalUsage(claudePaths: [path.path], codexPaths: []))
            let old = db.scanState(path.path)
            var raw: OpaquePointer?
            XCTAssertEqual(sqlite3_open(db.dbPath, &raw), SQLITE_OK)
            defer { sqlite3_close(raw) }
            XCTAssertEqual(sqlite3_exec(raw, """
                CREATE TRIGGER reject_cursor BEFORE INSERT ON scan_state
                BEGIN SELECT RAISE(ABORT,'forced failure'); END;
                """, nil, nil, nil), SQLITE_OK)
            try Data((one.replacingOccurrences(of: "tokens\":2", with: "tokens\":200") + "\n").utf8).write(to: path)
            XCTAssertFalse(db.resetLocalUsage(claudePaths: [path.path], codexPaths: []))
            XCTAssertEqual(db.totals(from: 0, to: .max).input, 2)
            XCTAssertEqual(db.scanState(path.path).size, old.size)
            XCTAssertEqual(db.rollupMismatchCount(), 0)
        }
    }

    func testCollectorCountsCommittedChangesRatherThanReplayedRows() throws {
        try isolated { db, _ in
            let turn = TurnRecord(tool: .claude, sessionID: "s", project: nil, model: "m", ts: 10,
                                  inputTokens: 1, outputTokens: 2, cacheRead: 0, cacheWrite: 0,
                                  cost: 0, eventID: "claude:s:1")
            let session = SessionInfo(tool: .claude, sessionID: "s", title: nil, project: nil, model: "m",
                                      created: 10, updated: 10)
            for count in [1, 0] {
                let result = CollectorEngine.prepareAndCommit(database: db) { _ in
                    ([turn], [session])
                }
                XCTAssertTrue(result.committed)
                XCTAssertEqual(result.changedTurns, count)
                XCTAssertEqual(result.changedSessions, count)
            }
        }
    }
}
