import XCTest
@testable import ToastMonitor

final class AntigravityRemoteSyncTests: XCTestCase {
    func testAcceptsUserAtHostAndAliases() {
        XCTAssertNil(AntigravityRemoteSync.hostProblem("deck@steamdeck.local"))
        XCTAssertNil(AntigravityRemoteSync.hostProblem("steamdeck"))
        XCTAssertNil(AntigravityRemoteSync.hostProblem("192.168.1.20"))
        XCTAssertNil(AntigravityRemoteSync.hostProblem(""))
    }

    func testRejectsValuesThatCouldBecomeOptionsOrShell() {
        for bad in ["-oProxyCommand=x", "deck@host;rm", "deck@host:/tmp", "a@b@c", "deck@", "host name", "$(id)"] {
            XCTAssertNotNil(AntigravityRemoteSync.hostProblem(bad), bad)
        }
    }

    func testPullsOnlyConversationDatabasesIntoTheMirror() {
        let args = AntigravityRemoteSync.rsyncArguments(host: "deck@steamdeck.local", root: "/m")
        XCTAssertEqual(args.suffix(2), ["deck@steamdeck.local:.gemini/antigravity/", "/m/"])
        XCTAssertTrue(args.contains("--delete"))
        XCTAssertEqual(args.filter { $0.hasPrefix("--exclude") }, ["--exclude=*"])
        XCTAssertTrue(args.contains { $0.contains("BatchMode=yes") })
    }

    func testMirrorIsPerHost() {
        XCTAssertNotEqual(AntigravityRemoteSync.digest("deck@a"), AntigravityRemoteSync.digest("deck@b"))
    }

    func testFailureMessages() {
        XCTAssertEqual(AntigravityRemoteSync.message(forStatus: 255, stderr: "ssh: connect to host steamdeck.local port 22: Operation timed out"),
                       "Device not reachable")
        XCTAssertEqual(AntigravityRemoteSync.message(forStatus: 255, stderr: "deck@steamdeck.local: Permission denied (publickey,password)."),
                       "The device did not accept this Mac's SSH key")
        XCTAssertEqual(AntigravityRemoteSync.message(forStatus: 127, stderr: "bash: rsync: command not found"),
                       "rsync is not installed on the device")
    }
}

final class AntigravityRemoteQuotaTests: XCTestCase {
    func testOtherComputerUsageCountsTowardQuotaOnlyAfterSameAccount() throws {
        let path = NSTemporaryDirectory() + "tm-remote-quota-\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = Database.testInstance(path: path)
        db.openAt(path)
        func turn(_ id: String, ts: Int64, instance: String) -> TurnRecord {
            TurnRecord(tool: .antigravity, sessionID: "s", project: nil, model: "gemini-4-neon", ts: ts,
                       inputTokens: 100, outputTokens: 0, cacheRead: 0, cacheWrite: 0, cost: 1,
                       sourceInstance: instance, eventID: "antigravity:\(id)")
        }
        XCTAssertTrue(db.setSetting(AntigravityRemoteSync.hostKey, "deck"))
        XCTAssertTrue(db.insertTurns([
            turn("mac", ts: 1_000, instance: "local"),
            turn("deck-old", ts: 1_000, instance: "ssh:" + AntigravityRemoteSync.digest("deck")),
            turn("deck-new", ts: 3_000, instance: "ssh:" + AntigravityRemoteSync.digest("deck")),
        ]))
        func tokens(_ since: Int64) -> Int64 {
            db.quotaCycleModelTotals(tool: "antigravity", start: 0, end: 10_000,
                                     otherComputerSince: since).reduce(0) { $0 + $1.tokens }
        }
        XCTAssertEqual(tokens(.max), 100)
        XCTAssertEqual(tokens(2_000), 200)
        XCTAssertEqual(AntigravityRemoteSync.sameAccountSince(nil), .max)
        XCTAssertEqual(AntigravityRemoteSync.sameAccountSince(""), .max)
        XCTAssertEqual(AntigravityRemoteSync.sameAccountSince("2000"), 2_000)
    }
}
