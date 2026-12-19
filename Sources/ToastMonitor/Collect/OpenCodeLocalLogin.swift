import Foundation
import SQLite3

/// The OpenCode account login the OpenCode CLI or desktop app saved on this
/// Mac (`opencode auth login` → OpenCode), read straight from its database
/// so OpenCode Go needs nothing pasted.
///
/// OpenCode keeps logins in the `credential` table of opencode.db. The one
/// it uses for an integration is the active row, else the newest. The row's
/// JSON `value` is either an OAuth login
/// (`{"type":"oauth","access":…,"refresh":…,"expires":<ms>,"metadata":{"orgID":…,"server":…}}`)
/// or an API key (`{"type":"key","key":…,"metadata":{…}}`). `metadata.orgID`
/// is the workspace the login chose.
///
/// Read-only: ToastMonitor never writes OpenCode's database and never
/// refreshes the token itself. A refresh rotates the refresh token, so doing
/// it here would sign OpenCode out; `OpenCodeCLIRefresher` lets OpenCode do it.
enum OpenCodeLocalLogin {
    nonisolated static let integrationID = "opencode"
    nonisolated static let defaultServer = "https://opencode.ai/console"
    nonisolated static let maxValueLength = 64 * 1024
    /// OpenCode itself refreshes a token this close to expiry.
    nonisolated static let expiryMargin: TimeInterval = 5 * 60

    struct Login: Equatable {
        let workspaceID: String
        let token: String
        /// Access-token expiry; nil for an API key or a token with no lifetime.
        let expires: Date?
        let usageURL: URL

        func isExpiring(now: Date = Date()) -> Bool {
            guard let expires else { return false }
            return expires.timeIntervalSince(now) <= OpenCodeLocalLogin.expiryMargin
        }
    }

    /// nil when OpenCode is not installed, has no OpenCode login, or the login
    /// lacks a workspace.
    nonisolated static func load(path: String = OpenCodeParser.dbPath) -> Login? {
        guard FileManager.default.fileExists(atPath: path),
              let db = SQLiteReadOnly.open(path) else { return nil }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        let sql = """
        SELECT value FROM credential WHERE integration_id = ?
        ORDER BY active DESC, time_created DESC, id DESC LIMIT 1;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, integrationID, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_ROW,
              let value = SQLiteText.column(stmt, 0) else { return nil }
        return parse(value)
    }

    nonisolated static func parse(_ value: String) -> Login? {
        guard value.utf8.count <= maxValueLength,
              let data = value.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = root["type"] as? String else { return nil }
        let metadata = root["metadata"] as? [String: Any] ?? [:]
        guard let orgID = metadata["orgID"] as? String,
              let workspaceID = OpenCodeGoClient.normalizedWorkspaceID(orgID),
              let usageURL = usageURL(server: metadata["server"] as? String) else { return nil }
        switch type {
        case "oauth":
            guard let access = (root["access"] as? String).flatMap(OpenCodeGoClient.normalizedAPIKey) else { return nil }
            let expiresMS = (root["expires"] as? NSNumber)?.doubleValue ?? 0
            let expires = expiresMS > 0 && expiresMS.isFinite ? Date(timeIntervalSince1970: expiresMS / 1000) : nil
            return Login(workspaceID: workspaceID, token: access, expires: expires, usageURL: usageURL)
        case "key":
            guard let key = (root["key"] as? String).flatMap(OpenCodeGoClient.normalizedAPIKey) else { return nil }
            return Login(workspaceID: workspaceID, token: key, expires: nil, usageURL: usageURL)
        default:
            return nil
        }
    }

    /// Go's usage endpoint lives on the Console's origin. Logins saved before
    /// August 2026 name the retired console.opencode.ai host, which OpenCode
    /// maps onto the default server.
    nonisolated static func usageURL(server raw: String?) -> URL? {
        var server = raw ?? defaultServer
        if let range = server.range(of: #"^https://console\.opencode\.ai(?=/|$)"#, options: .regularExpression) {
            server.replaceSubrange(range, with: defaultServer)
        }
        guard let url = URL(string: server), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.port = url.port
        components.path = "/zen/go/v1/usage"
        return components.url
    }
}
