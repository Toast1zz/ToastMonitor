import XCTest
import SQLite3
import Darwin
@testable import ToastMonitor

final class AuditFixCollectTests: XCTestCase {

    private func isolated(_ body: (Database, URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tm-audit-collect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = Database.testInstance(path: dir.appendingPathComponent("test.db").path)
        defer { db.close() }
        try body(db, dir)
    }

    // MARK: - 1. AntigravityRemoteSync.hostProblem option injection

    func testHostProblemBlocksInjectionAfterAtAndLeadingPunctuation() {
        let rejected = [
            "u@-Jproxy",
            "u@-Fcfg",
            "u@-Sctrl",
            "u@.host",
            ".host",
            "-host",
            "@host",
            "user@",
            "u@a@b",
            "u@host:22",
            "u@host/path",
            "u@-Jproxy.example.com",
        ]
        for bad in rejected {
            XCTAssertNotNil(AntigravityRemoteSync.hostProblem(bad), "Expected rejection for: \(bad)")
        }

        let accepted = [
            "",
            "steamdeck",
            "deck@steamdeck.local",
            "user_1@my-host.internal",
            "192.168.1.20",
            "a.b@host-01",
        ]
        for good in accepted {
            XCTAssertNil(AntigravityRemoteSync.hostProblem(good), "Expected acceptance for: \(good)")
        }
    }

    // MARK: - 2. AntigravityRemoteSync bounded stderr & timeout watchdog

    func testRunBoundedProcessCapsStderrAndEnforcesTimeout() {
        let noisy = AntigravityRemoteSync.runBoundedProcess(
            executable: "/bin/sh",
            arguments: ["-c", "head -c 131072 /dev/zero | tr '\\0' 'x' >&2; exit 2"],
            timeout: 5,
            maxStderrBytes: 8_192
        )
        XCTAssertNotNil(noisy)
        XCTAssertEqual(noisy?.timedOut, false)
        XCTAssertEqual(noisy?.status, 2)
        XCTAssertLessThanOrEqual(noisy?.stderr.utf8.count ?? Int.max, 4_096)

        let t0 = Date()
        let hung = AntigravityRemoteSync.runBoundedProcess(
            executable: "/bin/sleep",
            arguments: ["10"],
            timeout: 0.25,
            maxStderrBytes: 4_096
        )
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertNotNil(hung)
        XCTAssertEqual(hung?.timedOut, true)
        XCTAssertLessThan(elapsed, 4.0)
    }

    // MARK: - 3. CommandCodeQuotaClient empty cookie rejection

    func testCommandCodeNormalizedCookieRejectsEmptyAndWhitespace() {
        XCTAssertNil(CommandCodeQuotaClient.normalizedCookie(""))
        XCTAssertNil(CommandCodeQuotaClient.normalizedCookie("   \n\t  "))
        XCTAssertNil(CommandCodeQuotaClient.normalizedCookie("tok\r\nX-Test: 1"))
        XCTAssertEqual(
            CommandCodeQuotaClient.normalizedCookie("bare-token-123"),
            "__Secure-commandcode_prod_.session_token=bare-token-123"
        )
        XCTAssertEqual(
            CommandCodeQuotaClient.normalizedCookie("custom=value"),
            "custom=value"
        )
    }

    // MARK: - 4. PerfCollector OpenCode pending TTL eviction & cap

    func testOpenCodePerfPendingEvictsExpiredAndCapsCount() throws {
        try isolated { db, dir in
            PerfCollector.resetCaches()
            let srcPath = dir.appendingPathComponent("opencode.db").path
            var src: OpaquePointer?
            XCTAssertEqual(sqlite3_open(srcPath, &src), SQLITE_OK)
            defer { sqlite3_close(src) }
            func exec(_ sql: String) {
                XCTAssertEqual(sqlite3_exec(src, sql, nil, nil, nil), SQLITE_OK)
            }
            let nowMs: Int64 = 1_800_000_000_000
            let oldMs = nowMs - PerfCollector.openCodePendingMaxAgeMs - 60_000
            let recentMs = nowMs - 10_000
            exec("""
            CREATE TABLE message(id TEXT PRIMARY KEY, time_updated INTEGER, data TEXT);
            CREATE TABLE part(message_id TEXT, data TEXT);
            INSERT INTO message VALUES ('old-msg', \(oldMs),
              '{"role":"assistant","modelID":"m","time":{"created":\(oldMs - 1000),"completed":\(oldMs)},"tokens":{"output":10}}');
            INSERT INTO message VALUES ('recent-msg', \(recentMs),
              '{"role":"assistant","modelID":"m","time":{"created":\(recentMs - 1000),"completed":\(recentMs)},"tokens":{"output":10}}');
            """)

            PerfCollector.scanOpenCode(database: db, path: srcPath, nowMs: nowMs)
            let pendingKey = "opencode_perf_pending_" + EventIdentity.digest([srcPath])
            let rawPending = db.setting(pendingKey)
            XCTAssertNotNil(rawPending)
            let decoded = try JSONDecoder().decode([String].self, from: Data((rawPending ?? "[]").utf8))
            XCTAssertEqual(decoded, ["recent-msg"])

            // Insert > openCodePendingMaxCount recent incomplete messages and verify cap.
            var inserts = "BEGIN;"
            for i in 0..<(PerfCollector.openCodePendingMaxCount + 40) {
                let ts = recentMs + Int64(i) + 1
                inserts += """
                INSERT INTO message VALUES ('cap-\(i)', \(ts),
                  '{"role":"assistant","modelID":"m","time":{"created":\(ts - 100),"completed":\(ts)},"tokens":{"output":5}}');
                """
            }
            inserts += "COMMIT;"
            exec(inserts)
            PerfCollector.resetCaches()
            PerfCollector.scanOpenCode(database: db, path: srcPath, nowMs: nowMs + 500)
            let cappedRaw = db.setting(pendingKey) ?? "[]"
            let capped = try JSONDecoder().decode([String].self, from: Data(cappedRaw.utf8))
            XCTAssertEqual(capped.count, PerfCollector.openCodePendingMaxCount)

            // Once everything ages past openCodePendingMaxAgeMs, pending clears.
            PerfCollector.resetCaches()
            let futureMs = nowMs + PerfCollector.openCodePendingMaxAgeMs + 120_000
            exec("UPDATE message SET time_updated = \(recentMs + 1) WHERE id = 'recent-msg';")
            PerfCollector.scanOpenCode(database: db, path: srcPath, nowMs: futureMs)
            XCTAssertNil(db.setting(pendingKey))
        }
    }

    // MARK: - 5. HermesRemoteClient in-flight config change race

    private final class RacingFeedURLProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var firstRequestEntered: DispatchSemaphore?
        nonisolated(unsafe) static var releaseFirstRequest: DispatchSemaphore?
        nonisolated(unsafe) static var responsesByHost: [String: Data] = [:]
        nonisolated(unsafe) static var requestedHosts: [String] = []
        static let lock = NSLock()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url, let host = url.host else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            Self.lock.lock()
            let isFirst = Self.requestedHosts.isEmpty
            Self.requestedHosts.append(host)
            let body = Self.responsesByHost[host] ?? Data("{\"schema\":1,\"rows\":[]}".utf8)
            let entered = Self.firstRequestEntered
            let release = Self.releaseFirstRequest
            Self.lock.unlock()

            if isFirst {
                entered?.signal()
                _ = release?.wait(timeout: .now() + 5)
            }
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    func testHermesRemoteClientDiscardsStaleInFlightResponseOnConfigChange() throws {
        try isolated { db, _ in
            let now = Int64(Date().timeIntervalSince1970) - 60
            let oldPayload = try JSONSerialization.data(withJSONObject: [
                "schema": 1,
                "rows": [[
                    "tool": "claude",
                    "session_id": "s-old",
                    "model": "claude-sonnet-4-6",
                    "first_seen": now,
                    "last_seen": now,
                    "input_tokens": 111,
                    "output_tokens": 22,
                    "event_id": "stale-old-turn",
                ]],
            ])
            let newPayload = try JSONSerialization.data(withJSONObject: [
                "schema": 1,
                "rows": [[
                    "tool": "claude",
                    "session_id": "s-new",
                    "model": "claude-sonnet-4-6",
                    "first_seen": now,
                    "last_seen": now,
                    "input_tokens": 333,
                    "output_tokens": 44,
                    "event_id": "fresh-new-turn",
                ]],
            ])

            let firstEntered = DispatchSemaphore(value: 0)
            let releaseFirst = DispatchSemaphore(value: 0)
            RacingFeedURLProtocol.lock.lock()
            RacingFeedURLProtocol.firstRequestEntered = firstEntered
            RacingFeedURLProtocol.releaseFirstRequest = releaseFirst
            RacingFeedURLProtocol.responsesByHost = [
                "old.example.test": oldPayload,
                "new.example.test": newPayload,
            ]
            RacingFeedURLProtocol.requestedHosts = []
            RacingFeedURLProtocol.lock.unlock()
            defer {
                releaseFirst.signal()
                RacingFeedURLProtocol.lock.lock()
                RacingFeedURLProtocol.firstRequestEntered = nil
                RacingFeedURLProtocol.releaseFirstRequest = nil
                RacingFeedURLProtocol.responsesByHost = [:]
                RacingFeedURLProtocol.requestedHosts = []
                RacingFeedURLProtocol.lock.unlock()
            }

            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [RacingFeedURLProtocol.self]
            let client = HermesRemoteClient(forTestingWithConfiguration: config, database: db)

            XCTAssertTrue(db.setSetting(ToolKind.claude.sourceKey, "remote"))
            XCTAssertTrue(client.provision(url: "https://old.example.test/usage.json", database: db))

            let done = expectation(description: "poll completes with updated config")
            client.poll {
                done.fulfill()
            }

            XCTAssertEqual(firstEntered.wait(timeout: .now() + 5), .success)
            XCTAssertTrue(client.provision(url: "https://new.example.test/usage.json", database: db))
            releaseFirst.signal()

            wait(for: [done], timeout: 5)

            // Only the new feed's turn should be persisted; the stale in-flight response must be discarded.
            let totals = db.totals(from: 0, to: now + 3600, tool: .claude)
            XCTAssertEqual(totals.input, 333)
            XCTAssertEqual(totals.output, 44)
        }
    }

    // MARK: - 6. CollectorEngine single missing/unreadable file isolation & SourceHealthHub.recordMissing

    func testClassifySourcePathsSeparatesReadableUnreadableAndMissing() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tm-classify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let good = dir.appendingPathComponent("good.jsonl").path
        let bad = dir.appendingPathComponent("bad.jsonl").path
        let gone = dir.appendingPathComponent("gone.jsonl").path
        let wal = dir.appendingPathComponent("ignored.db-wal").path
        try Data("{\"a\":1}\n".utf8).write(to: URL(fileURLWithPath: good))
        try Data("{\"b\":2}\n".utf8).write(to: URL(fileURLWithPath: bad))
        try Data().write(to: URL(fileURLWithPath: wal))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: bad)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bad) }

        let classified = CollectorEngine.classifySourcePaths([good, bad, gone, wal])
        XCTAssertEqual(classified.readable, [good])
        XCTAssertEqual(classified.missing, [gone])
        if geteuid() != 0 {
            XCTAssertEqual(classified.unreadable, [bad])
        }
    }

    func testPrepareAndCommitIngestsHealthyFileWhenSiblingIsMissing() throws {
        try isolated { db, dir in
            let good = dir.appendingPathComponent("session-good.jsonl").path
            let gone = dir.appendingPathComponent("session-gone.jsonl").path
            let line = """
            {"type":"assistant","sessionId":"s-good","timestamp":"2026-12-10T10:00:00Z","message":{"id":"msg-1","model":"claude-sonnet-4-6","usage":{"input_tokens":50,"output_tokens":25}}}\n
            """
            try Data(line.utf8).write(to: URL(fileURLWithPath: good))

            let result = CollectorEngine.prepareAndCommit(
                database: db,
                sourcePaths: [good, gone]
            ) { state in
                ClaudeCodeParser.scan(knownPaths: [good, gone], database: state)
            }
            XCTAssertTrue(result.committed)
            XCTAssertNil(result.problem)
            XCTAssertEqual(result.changedTurns, 1)
            XCTAssertEqual(db.turnCount(), 1)
        }
    }

    @MainActor
    func testSourceHealthHubRecordMissingAndRecovery() {
        let tool = "audit-missing-test-\(UUID().uuidString)"
        let hub = SourceHealthHub.shared
        hub.recordMissing(tool: tool)
        let missing = hub.sources.first { $0.tool == tool }
        XCTAssertEqual(missing?.missing, true)
        XCTAssertEqual(missing?.lastScan, 0)
        XCTAssertEqual(missing?.lastRows, 0)
        XCTAssertNil(missing?.error)

        hub.record(tool: tool, rows: 3, failed: 0, durationMs: 12, error: nil)
        let recovered = hub.sources.first { $0.tool == tool }
        XCTAssertEqual(recovered?.missing, false)
        XCTAssertEqual(recovered?.lastRows, 3)
        XCTAssertGreaterThan(recovered?.lastScan ?? 0, 0)
    }
}
