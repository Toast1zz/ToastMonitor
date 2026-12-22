import XCTest
import SQLite3
@testable import ToastMonitor

/// The `agy` command keeps its data beside the Antigravity app's.
final class AntigravityCLITests: XCTestCase {
    private var dir: URL!
    private var home: String { dir.appendingPathComponent(".gemini").path }
    private var db: Database!

    override func setUpWithError() throws {
        try super.setUpWithError()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("tm-agy-\(UUID().uuidString)")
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

    private func varint(_ v: UInt64) -> [UInt8] {
        var v = v, out: [UInt8] = []
        repeat {
            var b = UInt8(v & 0x7f); v >>= 7
            if v != 0 { b |= 0x80 }
            out.append(b)
        } while v != 0
        return out
    }
    private func field(_ n: Int, _ v: UInt64) -> [UInt8] { varint(UInt64(n << 3)) + varint(v) }
    private func field(_ n: Int, _ bytes: [UInt8]) -> [UInt8] {
        varint(UInt64(n << 3 | 2)) + varint(UInt64(bytes.count)) + bytes
    }

    /// One finished call per response id, 100 input tokens each.
    private func writeConversation(_ cascade: String, in folder: String, base: String? = nil,
                                   responses: [String]) throws {
        let folderURL = URL(fileURLWithPath: base ?? home).appendingPathComponent(folder + "/conversations")
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let path = folderURL.appendingPathComponent(cascade + ".db").path
        try? FileManager.default.removeItem(atPath: path)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        XCTAssertEqual(sqlite3_exec(handle, "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER);",
                                    nil, nil, nil), SQLITE_OK)
        for (idx, response) in responses.enumerated() {
            let usage = field(2, 100) + field(3, 10) + field(11, Array(response.utf8))
            let chat = field(4, usage) + field(11, field(1, 1)) + field(12, field(1, 1))
                + field(19, Array("gemini-4-neon".utf8))
            let hex = field(1, chat).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(sqlite3_exec(handle, "INSERT INTO gen_metadata VALUES (\(idx), X'\(hex)', 0);",
                                        nil, nil, nil), SQLITE_OK)
        }
    }

    private func importAll(instance: String = "local") {
        let result = CollectorEngine.prepareAndCommit(database: db) {
            AntigravityParser.scan(home: self.home, sourceInstance: instance, database: $0)
        }
        XCTAssertTrue(result.committed)
        XCTAssertNil(result.problem)
    }

    func testEveryProgramCountsAndBackupDoesNot() throws {
        try writeConversation("app", in: "antigravity", responses: ["r1"])
        try writeConversation("cli", in: "antigravity-cli", responses: ["r2", "r3"])
        try writeConversation("ide", in: "antigravity-ide", responses: ["r4"])
        try writeConversation("old", in: "antigravity-backup", responses: ["r5"])
        importAll()
        XCTAssertEqual(db.turnCount(), 4)
        importAll()
        XCTAssertEqual(db.turnCount(), 4)
    }

    /// The IDE copies a conversation, then both copies go their own way.
    func testCopiedConversationCountsSharedCallsOnceAndLaterCallsInBoth() throws {
        try writeConversation("same", in: "antigravity", responses: ["a", "b", "app-only"])
        try writeConversation("same", in: "antigravity-ide", responses: ["a", "b", "ide-only"])
        importAll()
        XCTAssertEqual(db.turnCount(), 4)
        try writeConversation("same", in: "antigravity-ide", responses: ["a", "b", "ide-only", "ide-later"])
        importAll()
        XCTAssertEqual(db.turnCount(), 5)
    }

    func testAppKeepsItsExistingCursorKey() {
        XCTAssertEqual(AntigravityParser.watermarkKey("abc"), "antigravity_gen_v2_local_abc")
        XCTAssertNotEqual(AntigravityParser.watermarkKey("abc", folder: "antigravity-cli"),
                          AntigravityParser.watermarkKey("abc"))
    }

    func testGeminiAppsServerIsTrusted() {
        XCTAssertTrue(AntigravityQuotaClient.isServerExecutable(path: "/Applications/Gemini.app/Contents/Helpers/agy"))
        XCTAssertTrue(AntigravityQuotaClient.isServerExecutable(
            path: "/Applications/Antigravity.app/Contents/Resources/bin/language_server"))
        XCTAssertFalse(AntigravityQuotaClient.isServerExecutable(path: "/usr/local/bin/agyle"))
        XCTAssertFalse(AntigravityQuotaClient.isServerExecutable(path: "/tmp/agy/server"))
    }

    func testNewestLiveServerWinsAcrossFolders() throws {
        for (folder, pid, age) in [("antigravity", 101, 60.0), ("antigravity-cli", 102, 0.0)] {
            let daemon = URL(fileURLWithPath: home).appendingPathComponent(folder + "/daemon")
            try FileManager.default.createDirectory(at: daemon, withIntermediateDirectories: true)
            let file = daemon.appendingPathComponent("hub_1.json")
            try Data(#"{"pid":\#(pid),"httpPort":1234,"csrfToken":"t"}"#.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)],
                                                  ofItemAtPath: file.path)
        }
        let dirs = AntigravityParser.roots(in: home).map { URL(fileURLWithPath: $0).appendingPathComponent("daemon") }
        XCTAssertEqual(AntigravityQuotaClient.findHub(in: dirs, isValidProcess: { _ in true })?.pid, 102)
        XCTAssertEqual(AntigravityQuotaClient.findHub(in: dirs, isValidProcess: { $0 == 101 })?.pid, 101)
    }

    // MARK: Device mirror

    /// Runs the real rsync with the tool's own filters, from a local folder.
    private func pull(from source: String, to mirror: String) -> String? {
        RemoteMirror.updateMirror(root: mirror, publication: NSLock(),
                                  databases: RemoteTool.antigravity.databases(in:)) { staging in
            RemoteTool.antigravity.upgradeMirrorLayout(in: staging)
            var args = RemoteTool.antigravity.rsyncArguments(host: "unused", root: staging)
            let ssh = args.firstIndex(of: "-e")!
            args.removeSubrange(ssh...(ssh + 1))
            args[args.count - 2] = source + "/"
            let result = BoundedProcess.run(executable: "/usr/bin/rsync", arguments: args, timeout: 30)
            return result?.status == 0 ? nil : "rsync failed: \(result?.stderr ?? "-")"
        }
    }

    func testMirrorTakesDatabasesAndNeverSignInTokens() throws {
        try writeConversation("app", in: "antigravity", responses: ["r1"])
        try writeConversation("cli", in: "antigravity-cli", responses: ["r2"])
        try writeConversation("old", in: "antigravity-backup", responses: ["r3"])
        for name in ["oauth-token", "antigravity-cli/antigravity-oauth-token", "antigravity-cli/conversations/x.json"] {
            try Data("secret".utf8).write(to: URL(fileURLWithPath: home + "/" + name))
        }
        let mirror = dir.appendingPathComponent("mirror").path
        XCTAssertNil(pull(from: home, to: mirror))
        let files = try FileManager.default.subpathsOfDirectory(atPath: mirror).filter { !$0.hasSuffix("-shm") }
        XCTAssertEqual(Set(files), [".verified", "antigravity", "antigravity/conversations",
                                    "antigravity/conversations/app.db", "antigravity-cli",
                                    "antigravity-cli/conversations", "antigravity-cli/conversations/cli.db"])
    }

    func testOlderMirrorIsMovedToTheNewLayout() throws {
        try writeConversation("app", in: "antigravity", responses: ["r1"])
        let mirror = dir.appendingPathComponent("mirror").path
        try FileManager.default.createDirectory(atPath: mirror, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: home + "/antigravity/conversations", toPath: mirror + "/conversations")
        XCTAssertNil(pull(from: home, to: mirror))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mirror + "/conversations"))
        XCTAssertEqual(AntigravityParser.conversationPaths(in: mirror), [mirror + "/antigravity/conversations/app.db"])
    }

    func testPullWithoutChangesPublishesNothing() throws {
        try writeConversation("app", in: "antigravity", responses: ["r1"])
        let mirror = dir.appendingPathComponent("mirror").path
        XCTAssertNil(pull(from: home, to: mirror))
        let copy = mirror + "/antigravity/conversations/app.db"
        let first = FileScanner.fileStat(copy)?.identity
        XCTAssertNil(pull(from: home, to: mirror))
        XCTAssertEqual(FileScanner.fileStat(copy)?.identity, first)
        try writeConversation("app", in: "antigravity", responses: ["r1", "r2"])
        XCTAssertNil(pull(from: home, to: mirror))
        XCTAssertNotEqual(FileScanner.fileStat(copy)?.identity, first)
        XCTAssertEqual(AntigravityParser.readGenerations(path: copy, after: -1)?.count, 2)
    }
}
