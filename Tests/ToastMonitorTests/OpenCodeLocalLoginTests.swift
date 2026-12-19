import XCTest
import SQLite3
@testable import ToastMonitor

final class OpenCodeLocalLoginTests: XCTestCase {
    private var dir: URL!
    private var db: Database!
    private var previousRead: ((String, Bool) -> (OSStatus, String?))?

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tm-oc-login-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        db = Database.testInstance(path: dir.appendingPathComponent("test.db").path)
        previousRead = KeychainStore.readImpl
        KeychainStore.readImpl = { _, _ in (errSecItemNotFound, nil) }
    }

    override func tearDown() {
        KeychainStore.readImpl = previousRead
        LocalLoginMockURLProtocol.handler = nil
        db.close()
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    /// Resets must fall inside the parser's 366-day window.
    private var usageJSON: String {
        let reset = ISO8601DateFormatter().string(from: Date().addingTimeInterval(5 * 3600))
        return """
        {"usage":{"rolling":{"status":"ok","percent":5,"resetsAt":"\(reset)"},
        "weekly":{"status":"ok","percent":10,"resetsAt":"\(reset)"},
        "monthly":{"status":"ok","percent":20,"resetsAt":"\(reset)"}}}
        """
    }

    func testParsesOAuthLogin() {
        let login = OpenCodeLocalLogin.parse(#"""
        {"type":"oauth","methodID":"device","access":"at-1","refresh":"rt-1","expires":4102444800000,
         "metadata":{"orgID":"wrk_abc","orgName":"Mine"}}
        """#)
        XCTAssertEqual(login?.workspaceID, "wrk_abc")
        XCTAssertEqual(login?.token, "at-1")
        XCTAssertEqual(login?.expires, Date(timeIntervalSince1970: 4_102_444_800))
        XCTAssertEqual(login?.usageURL.absoluteString, "https://opencode.ai/zen/go/v1/usage")
    }

    func testParsesKeyLoginAndRejectsUnusableOnes() {
        let key = OpenCodeLocalLogin.parse(#"{"type":"key","key":"sk-1","metadata":{"orgID":"wrk_k"}}"#)
        XCTAssertEqual(key?.token, "sk-1")
        XCTAssertNil(key?.expires)
        XCTAssertFalse(key!.isExpiring())

        XCTAssertNil(OpenCodeLocalLogin.parse(#"{"type":"key","key":"sk-1"}"#), "no workspace")
        XCTAssertNil(OpenCodeLocalLogin.parse(#"{"type":"external","methodID":"x","metadata":{"orgID":"w"}}"#))
        XCTAssertNil(OpenCodeLocalLogin.parse(#"{"type":"oauth","access":"","expires":0,"metadata":{"orgID":"w"}}"#))
        XCTAssertNil(OpenCodeLocalLogin.parse("not json"))
    }

    func testUsageURLFollowsServerAndRefusesPlainHTTP() {
        XCTAssertEqual(OpenCodeLocalLogin.usageURL(server: nil)?.absoluteString,
                       "https://opencode.ai/zen/go/v1/usage")
        XCTAssertEqual(OpenCodeLocalLogin.usageURL(server: "https://console.opencode.ai")?.absoluteString,
                       "https://opencode.ai/zen/go/v1/usage")
        XCTAssertEqual(OpenCodeLocalLogin.usageURL(server: "https://oc.example.com:8443/console")?.absoluteString,
                       "https://oc.example.com:8443/zen/go/v1/usage")
        XCTAssertNil(OpenCodeLocalLogin.usageURL(server: "http://opencode.ai/console"))
        XCTAssertNil(OpenCodeLocalLogin.usageURL(server: "https://user:pw@opencode.ai/console"))
    }

    func testExpiringUsesFiveMinuteMargin() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let url = URL(string: "https://opencode.ai/zen/go/v1/usage")!
        XCTAssertTrue(OpenCodeLocalLogin.Login(workspaceID: "w", token: "t",
                                               expires: now.addingTimeInterval(240), usageURL: url).isExpiring(now: now))
        XCTAssertFalse(OpenCodeLocalLogin.Login(workspaceID: "w", token: "t",
                                                expires: now.addingTimeInterval(600), usageURL: url).isExpiring(now: now))
    }

    func testLoadsActiveOpenCodeCredentialFromDatabase() throws {
        let path = dir.appendingPathComponent("opencode.db").path
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &handle), SQLITE_OK)
        let sql = """
        CREATE TABLE credential (id TEXT PRIMARY KEY, integration_id TEXT, label TEXT NOT NULL, value TEXT NOT NULL,
          connector_id TEXT, method_id TEXT, active INTEGER, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL);
        INSERT INTO credential VALUES ('cred_1','opencode','old','{"type":"key","key":"sk-old","metadata":{"orgID":"wrk_old"}}',NULL,NULL,0,1,1);
        INSERT INTO credential VALUES ('cred_2','opencode','on','{"type":"key","key":"sk-on","metadata":{"orgID":"wrk_on"}}',NULL,NULL,1,2,2);
        INSERT INTO credential VALUES ('cred_3','opencode','new','{"type":"key","key":"sk-new","metadata":{"orgID":"wrk_new"}}',NULL,NULL,0,3,3);
        INSERT INTO credential VALUES ('cred_4','opencode-go','go','{"type":"key","key":"sk-go"}',NULL,NULL,1,4,4);
        """
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)

        let login = OpenCodeLocalLogin.load(path: path)
        XCTAssertEqual(login?.workspaceID, "wrk_on", "the active login wins over a newer inactive one")
        XCTAssertEqual(login?.token, "sk-on")
        XCTAssertNil(OpenCodeLocalLogin.load(path: dir.appendingPathComponent("missing.db").path))
    }

    private func session() -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [LocalLoginMockURLProtocol.self]
        return cfg
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<100 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @MainActor
    func testClientUsesLocalLoginWhenNothingIsPasted() async throws {
        let lock = NSLock()
        var seen: URLRequest?
        let body = Data(usageJSON.utf8)
        LocalLoginMockURLProtocol.handler = { request in
            lock.withLock { seen = request }
            return (200, ["Content-Type": "application/json"], body)
        }
        let url = URL(string: "https://opencode.ai/zen/go/v1/usage")!
        let login = OpenCodeLocalLogin.Login(workspaceID: "wrk_local", token: "at-local",
                                             expires: Date().addingTimeInterval(3600), usageURL: url)
        let client = OpenCodeGoClient(configuration: session(), database: db,
                                      localLogin: { login }, renewLocalLogin: {
                                          XCTFail("a fresh token must not start the CLI"); return .completed
                                      })
        client.refresh()
        try await waitUntil { client.state.lastOK > 0 || client.state.error != nil }
        XCTAssertNil(client.state.error)
        XCTAssertTrue(client.configured)
        XCTAssertTrue(client.usesLocalLogin)
        XCTAssertEqual(client.state.rollingPct, 5)
        let request = lock.withLock { seen }
        XCTAssertEqual(request?.url, url)
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer at-local")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "x-opencode-org-id"), "wrk_local")
    }

    @MainActor
    func testExpiringTokenIsRenewedByOpenCodeThenReread() async throws {
        let lock = NSLock()
        let renewed = LockedBox(false)
        var tokens: [String] = []
        let body = Data(usageJSON.utf8)
        LocalLoginMockURLProtocol.handler = { request in
            lock.withLock { tokens.append(request.value(forHTTPHeaderField: "Authorization") ?? "") }
            return (200, ["Content-Type": "application/json"], body)
        }
        let url = URL(string: "https://opencode.ai/zen/go/v1/usage")!
        let client = OpenCodeGoClient(
            configuration: session(), database: db,
            localLogin: {
                renewed.value
                        ? OpenCodeLocalLogin.Login(workspaceID: "w", token: "at-new",
                                                   expires: Date().addingTimeInterval(3600), usageURL: url)
                        : OpenCodeLocalLogin.Login(workspaceID: "w", token: "at-old",
                                                   expires: Date().addingTimeInterval(-60), usageURL: url)
            },
            renewLocalLogin: { renewed.value = true; return .completed })
        client.refresh()
        try await waitUntil { client.state.lastOK > 0 || client.state.error != nil }
        XCTAssertNil(client.state.error)
        XCTAssertEqual(lock.withLock { tokens }, ["Bearer at-new"], "an expired token is never sent")
    }

    @MainActor
    func testLoginOpenCodeCannotRenewAsksForNewSignIn() async throws {
        LocalLoginMockURLProtocol.handler = { _ in
            XCTFail("an expired token is never sent")
            return (500, [:], Data())
        }
        let url = URL(string: "https://opencode.ai/zen/go/v1/usage")!
        let stale = OpenCodeLocalLogin.Login(workspaceID: "w", token: "at-old",
                                             expires: Date().addingTimeInterval(-60), usageURL: url)
        let client = OpenCodeGoClient(configuration: session(), database: db,
                                      localLogin: { stale }, renewLocalLogin: { .failed("exit 1") })
        client.refresh()
        try await waitUntil { client.state.error != nil }
        XCTAssertEqual(client.state.error, OpenCodeGoClient.localLoginExpiredError)
        XCTAssertTrue(client.configured)
        XCTAssertEqual(AccountConnection.openCodeGoSettingsStatus(configured: client.configured,
                                                                  error: client.state.error), "Error")
    }

    @MainActor
    func testRejectedLocalTokenIsRenewedOnNextAttempt() async throws {
        let renewals = LockedBox(0)
        let status = LockedBox(401)
        let body = Data(usageJSON.utf8)
        LocalLoginMockURLProtocol.handler = { _ in
            let code = status.value
            return (code, ["Content-Type": "application/json"], code == 200 ? body : Data())
        }
        let url = URL(string: "https://opencode.ai/zen/go/v1/usage")!
        let login = OpenCodeLocalLogin.Login(workspaceID: "w", token: "at",
                                             expires: Date().addingTimeInterval(3600), usageURL: url)
        let client = OpenCodeGoClient(configuration: session(), database: db,
                                      localLogin: { login },
                                      renewLocalLogin: { renewals.value += 1; status.value = 200; return .completed })
        client.refresh()
        try await waitUntil { client.state.error != nil }
        XCTAssertEqual(client.state.error, OpenCodeGoClient.localLoginExpiredError)
        XCTAssertEqual(renewals.value, 0)

        client.refresh(force: true)
        try await waitUntil { client.state.lastOK > 0 }
        XCTAssertNil(client.state.error)
        XCTAssertEqual(renewals.value, 1)
    }

    @MainActor
    func testPastedCredentialsWinOverLocalLogin() async throws {
        KeychainStore.readImpl = { account, _ in
            if account == "go-workspace-id" { return (errSecSuccess, "wrk_pasted") }
            if account == "go-api-key" { return (errSecSuccess, "sk-pasted") }
            return (errSecItemNotFound, nil)
        }
        let lock = NSLock()
        var seen: URLRequest?
        let body = Data(usageJSON.utf8)
        LocalLoginMockURLProtocol.handler = { request in
            lock.withLock { seen = request }
            return (200, ["Content-Type": "application/json"], body)
        }
        let url = URL(string: "https://opencode.ai/zen/go/v1/usage")!
        let login = OpenCodeLocalLogin.Login(workspaceID: "wrk_local", token: "at-local", expires: nil, usageURL: url)
        let client = OpenCodeGoClient(configuration: session(), database: db,
                                      localLogin: { login }, renewLocalLogin: { .throttled })
        client.refresh()
        try await waitUntil { client.state.lastOK > 0 || client.state.error != nil }
        XCTAssertFalse(client.usesLocalLogin)
        XCTAssertEqual(lock.withLock { seen }?.value(forHTTPHeaderField: "x-opencode-org-id"), "wrk_pasted")
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

private final class LocalLoginMockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, [String: String], Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (code, headers, body) = Self.handler?(request) ?? (500, [:], Data())
        let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
