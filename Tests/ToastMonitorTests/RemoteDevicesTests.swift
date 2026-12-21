import XCTest
@testable import ToastMonitor

final class RemoteDevicesTests: XCTestCase {
    private var path = ""
    private var db: Database!

    override func setUp() {
        super.setUp()
        path = NSTemporaryDirectory() + "tm-devices-\(UUID().uuidString).db"
        db = Database.testInstance(path: path)
        db.openAt(path)
    }

    override func tearDown() {
        db.close()
        try? FileManager.default.removeItem(atPath: path)
        super.tearDown()
    }

    // MARK: Host and pull plumbing

    func testAcceptsUserAtHostAndAliases() {
        for good in ["deck@steamdeck.local", "steamdeck", "192.168.1.20", "hermes@my-vps", ""] {
            XCTAssertNil(RemoteMirror.hostProblem(good), good)
        }
    }

    func testRejectsValuesThatCouldBecomeOptionsOrShell() {
        for bad in ["-oProxyCommand=x", "deck@host;rm", "deck@host:/tmp", "a@b@c", "deck@", "host name", "$(id)"] {
            XCTAssertNotNil(RemoteMirror.hostProblem(bad), bad)
        }
    }

    func testEachToolPullsOnlyItsDatabases() {
        let ag = RemoteTool.antigravity.rsyncArguments(host: "deck@steamdeck.local", root: "/m")
        XCTAssertEqual(ag.suffix(2), ["deck@steamdeck.local:.gemini/antigravity/", "/m/"])
        XCTAssertTrue(ag.contains("--include=/conversations/*.db"))
        let hermes = RemoteTool.hermes.rsyncArguments(host: "hermes@my-vps", root: "/m/")
        XCTAssertEqual(hermes.suffix(2), ["hermes@my-vps:.hermes/", "/m/"])
        XCTAssertTrue(hermes.contains("--include=/profiles/*/state.db"))
        for args in [ag, hermes] {
            XCTAssertTrue(args.contains("--delete"))
            XCTAssertEqual(args.filter { $0.hasPrefix("--exclude") }, ["--exclude=*"])
            XCTAssertTrue(args.contains { $0.contains("BatchMode=yes") })
            XCTAssertGreaterThan(args.firstIndex(of: "--exclude=*")!,
                                 args.lastIndex { $0.hasPrefix("--include=") }!)
        }
    }

    func testMissingToolFolderIsNotAnError() {
        let stderr = "rsync: [sender] change_dir \"/home/hermes/.gemini/antigravity\" failed: No such file or directory (2)"
        XCTAssertTrue(DeviceSync.isMissingFolder(status: 23, stderr: stderr))
        XCTAssertFalse(DeviceSync.isMissingFolder(status: 255, stderr: "ssh: Could not resolve hostname"))
        XCTAssertFalse(DeviceSync.isMissingFolder(status: 23, stderr: "rsync: some files vanished"))
    }

    func testFailureMessages() {
        XCTAssertEqual(RemoteMirror.message(forStatus: 255, stderr: "ssh: connect to host steamdeck.local port 22: Operation timed out", app: "Antigravity"),
                       "Device not reachable")
        XCTAssertEqual(RemoteMirror.message(forStatus: 255, stderr: "deck@steamdeck.local: Permission denied (publickey,password).", app: "Antigravity"),
                       "The device did not accept this Mac's SSH key")
        XCTAssertEqual(RemoteMirror.message(forStatus: 127, stderr: "bash: rsync: command not found", app: "Hermes"),
                       "rsync is not installed on the device")
    }

    func testDevicesHaveSeparateMirrorsAndInstances() {
        let a = RemoteDevice(host: "deck@a"), b = RemoteDevice(host: "deck@b")
        XCTAssertNotEqual(a.sourceInstance, b.sourceInstance)
        XCTAssertNotEqual(a.mirrorRoot(for: .hermes), b.mirrorRoot(for: .hermes))
        XCTAssertNotEqual(a.mirrorRoot(for: .hermes), a.mirrorRoot(for: .antigravity))
    }

    // MARK: Quota attribution

    private func turn(_ id: String, ts: Int64, instance: String) -> TurnRecord {
        TurnRecord(tool: .antigravity, sessionID: id, project: nil, model: "gemini-4-neon", ts: ts,
                   inputTokens: 100, outputTokens: 0, cacheRead: 0, cacheWrite: 0, cost: 1,
                   sourceInstance: instance, eventID: "antigravity:\(id)")
    }

    func testEachConfirmedDeviceCountsFromItsOwnConfirmation() {
        let deck = RemoteDevice(host: "deck@steamdeck.local", tools: [.antigravity],
                                sameAccount: [SharedAccount.google.rawValue: 2_000])
        let laptop = RemoteDevice(host: "me@laptop", tools: [.antigravity])
        XCTAssertTrue(DeviceStore.update(db) { $0 = [deck, laptop] })
        XCTAssertTrue(db.insertTurns([
            turn("mac", ts: 1_000, instance: "local"),
            turn("deck-old", ts: 1_000, instance: deck.sourceInstance),
            turn("deck-new", ts: 3_000, instance: deck.sourceInstance),
            turn("laptop", ts: 3_000, instance: laptop.sourceInstance),
        ]))
        let remote = DeviceStore.sharedSince(.google, database: db)
        XCTAssertEqual(remote, [deck.sourceInstance: 2_000])
        let tokens = db.quotaCycleModelTotals(tool: "antigravity", start: 0, end: 10_000, remoteSince: remote)
            .reduce(0) { $0 + $1.tokens }
        XCTAssertEqual(tokens, 200, "this Mac plus the deck after its confirmation")
        XCTAssertEqual(DeviceStore.sharedSince(.openCodeGo, database: db), [:])
        XCTAssertEqual(DeviceStore.sharedSince(nil, database: db), [:])
    }

    func testInstanceFilterNeverInlinesUnexpectedText() {
        let filter = Database.sourceInstanceFilter(["ssh:abc123": 5, "ssh:x' OR 1=1 --": 0, "local": 0])
        XCTAssertEqual(filter, "(source_instance NOT LIKE 'ssh:%' OR (source_instance = 'ssh:abc123' AND ts >= 5))")
    }

    // MARK: Migration from the single-device settings

    func testLegacySettingsBecomeDevices() {
        XCTAssertTrue(db.setSetting("antigravity_remote_host", "deck@steamdeck.local"))
        XCTAssertTrue(db.setSetting("antigravity_remote_same_account_since", "1700000000"))
        XCTAssertTrue(db.setSetting("hermes_remote_host", "hermes@my-vps"))
        DeviceStore.migrateLegacy(db)

        let devices = DeviceStore.load(db)
        XCTAssertEqual(devices.map(\.host), ["deck@steamdeck.local", "hermes@my-vps"])
        XCTAssertEqual(devices[0].tools, [.antigravity])
        XCTAssertEqual(devices[0].sharesAccount(.google), 1_700_000_000, "pre-v2.11.1 choice is kept")
        XCTAssertEqual(devices[1].tools, [.hermes])
        XCTAssertEqual(devices[1].sharesAccount(.openCodeGo), 0)
        for key in ["antigravity_remote_host", "antigravity_remote_same_account_since", "hermes_remote_host"] {
            XCTAssertNil(db.setting(key), key)
        }
        DeviceStore.migrateLegacy(db)
        XCTAssertEqual(DeviceStore.load(db), devices, "running it again changes nothing")
    }

    func testChoiceBoundToAnotherHostIsNotCarriedOver() {
        XCTAssertTrue(db.setSetting("antigravity_remote_host", "deck@new"))
        XCTAssertTrue(db.setSetting("antigravity_remote_same_account_since", "100"))
        XCTAssertTrue(db.setSetting("antigravity_confirmed_device", RemoteMirror.digest("deck@old")))
        DeviceStore.migrateLegacy(db)
        XCTAssertNil(DeviceStore.load(db).first?.sharesAccount(.google))
    }

    func testOneMachineRunningBothToolsBecomesOneDevice() {
        XCTAssertTrue(db.setSetting("antigravity_remote_host", "me@box"))
        XCTAssertTrue(db.setSetting("hermes_remote_host", "me@box"))
        DeviceStore.migrateLegacy(db)
        XCTAssertEqual(DeviceStore.load(db).map(\.tools), [[.antigravity, .hermes]])
    }
}
