import Foundation
import SQLite3

/// Hermes parser: $HERMES_HOME/state.db (or ~/.hermes/state.db).
/// Schema varies by version — we introspect columns and adapt.
/// No-ops when Hermes is not installed locally.
enum HermesParser {

    static var home: String {
        if let h = ProcessInfo.processInfo.environment["HERMES_HOME"], !h.isEmpty { return h }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hermes").path
    }

    /// The default profile's store.
    static var dbPath: String { (home as NSString).appendingPathComponent("state.db") }

    /// Every profile's store: the default one, then `profiles/<name>/state.db`
    /// (each named profile keeps its own sessions and usage).
    static var dbPaths: [String] { dbPaths(in: home) }

    /// The stores under a Hermes home folder, local or a pulled mirror.
    static func dbPaths(in home: String) -> [String] {
        let fm = FileManager.default
        let profiles = (home as NSString).appendingPathComponent("profiles")
        let named = ((try? fm.contentsOfDirectory(atPath: profiles)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .sorted()
            .map { ((profiles as NSString).appendingPathComponent($0) as NSString)
                .appendingPathComponent("state.db") }
        let main = (home as NSString).appendingPathComponent("state.db")
        return ([main] + named).filter { fm.fileExists(atPath: $0) }
    }

    struct SessionRow {
        let id: String
        let title: String?
        let createdAt: Int64
        let updatedAt: Int64
        let input: Int64
        let output: Int64
    }

    static func scan(database: any ParserStateStore = Database.shared) -> (turns: [TurnRecord], sessions: [SessionInfo]) {
        guard !ToolKind.hermes.sourceIsRemote else { return ([], []) }
        return scan(paths: dbPaths, database: database)
    }

    /// Usage baselines are keyed by session, model and route, not by file,
    /// so a store moved to another machine (Hermes on a VPS) resumes from
    /// what was already counted here instead of counting it twice.
    static func scan(paths: [String], sourceInstance: String = "local",
                     database: any ParserStateStore) -> (turns: [TurnRecord], sessions: [SessionInfo]) {
        var turns: [TurnRecord] = []
        var sessions: [SessionInfo] = []
        for path in paths {
            let out = scan(path: path, sourceInstance: sourceInstance, database: database)
            turns += out.turns
            sessions += out.sessions
        }
        return (turns, sessions)
    }

    private static func scan(path: String, sourceInstance: String,
                             database: any ParserStateStore) -> (turns: [TurnRecord], sessions: [SessionInfo]) {
        guard let db = SQLiteReadOnly.open(path) else {
            database.noteScanProblem("Hermes database could not be opened")
            return ([], [])
        }
        defer { sqlite3_close(db) }

        var hasMessages = false
        var hasSessions = false
        var hasUsage = false
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table';", -1, &stmt, nil) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            database.noteScanProblem("Hermes database schema could not be read")
            return ([], [])
        }
        var schemaRC: Int32 = SQLITE_OK
        while true {
            schemaRC = sqlite3_step(stmt)
            guard schemaRC == SQLITE_ROW else { break }
            guard let name = SQLiteText.column(stmt, 0) else { continue }
            if name == "messages" { hasMessages = true }
            if name == "sessions" { hasSessions = true }
            if name == "session_model_usage" { hasUsage = true }
        }
        sqlite3_finalize(stmt)
        guard schemaRC == SQLITE_DONE else {
            database.noteScanProblem("Hermes database schema read interrupted (SQLite \(schemaRC))")
            return ([], [])
        }
        guard hasMessages || hasSessions || hasUsage else { return ([], []) }

        // Column introspection for messages.
        var tokenCols: [String: String] = [:] // kind -> column name
        var sessionCol: String? = nil
        var timeCols: [String] = []
        if hasMessages {
            let cols = columns(of: "messages", db: db)
            for c in cols {
                switch c {
                case "token_in", "input_tokens", "tokens_in", "prompt_tokens": tokenCols["input"] = c
                case "token_out", "output_tokens", "tokens_out", "completion_tokens": tokenCols["output"] = c
                case "session_id", "session": sessionCol = c
                case "created_at", "timestamp", "ts": timeCols.append(c)
                default: break
                }
            }
        }

        var sessions: [SessionInfo] = []
        var turns: [TurnRecord] = []
        func sec(_ value: Int64) -> Int64 {
            value > 1_000_000_000_000 ? value / 1000 : value
        }

        if hasSessions {
            let cols = columns(of: "sessions", db: db)
            let idCol = cols.contains("id") ? "id" : (cols.contains("session_id") ? "session_id" : "")
            if !idCol.isEmpty {
                var titleCol = "NULL"
                if cols.contains("title") { titleCol = "title" }
                var createdCol = "0", updatedCol = "0"
                if let name = ["started_at", "created_at"].first(where: cols.contains) { createdCol = name }
                if let name = ["last_activity_at", "updated_at"].first(where: cols.contains) { updatedCol = name }
                let sql = "SELECT \(idCol), \(titleCol), \(createdCol), \(updatedCol) FROM sessions;"
                if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                    var stepRC: Int32 = SQLITE_OK
                    while true {
                        stepRC = sqlite3_step(stmt)
                        guard stepRC == SQLITE_ROW else { break }
                        guard let sid = SQLiteText.column(stmt, 0) else { continue }
                        let title = SQLiteText.column(stmt, 1)
                        let created = sec(sqlite3_column_int64(stmt, 2))
                        let updated = sec(sqlite3_column_int64(stmt, 3))
                        sessions.append(SessionInfo(tool: .hermes, sessionID: sid, title: title,
                                                    project: nil, model: nil, created: created, updated: updated))
                    }
                    if stepRC != SQLITE_DONE {
                        database.noteScanProblem("Hermes sessions read interrupted (SQLite \(stepRC))")
                        sqlite3_finalize(stmt)
                        return ([], [])
                    }
                } else {
                    database.noteScanProblem("Hermes sessions query prepare failed")
                    sqlite3_finalize(stmt)
                    return ([], [])
                }
                sqlite3_finalize(stmt)
            }
        }

        // Current Hermes keeps cumulative usage per (session, model, billing
        // route); per-message token columns only exist in old versions.
        if hasUsage {
            turns += scanUsage(db: db, sourceInstance: sourceInstance, database: database)
            return (turns, sessions)
        }

        // Per-message token usage when columns exist (legacy schema).
        if hasMessages, let inCol = tokenCols["input"], let outCol = tokenCols["output"], let sCol = sessionCol {
            guard let timeCol = timeCols.first else {
                // We can still expose session metadata, but cannot place
                // usage on a trustworthy day without a message timestamp.
                return (turns, sessions)
            }
            let sql = "SELECT \(sCol), \(inCol), \(outCol), \(timeCol) FROM messages WHERE (\(inCol) IS NOT NULL AND \(inCol) > 0) OR (\(outCol) IS NOT NULL AND \(outCol) > 0);"
            var perSession: [String: (input: Int64, output: Int64, lastTs: Int64)] = [:]
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                var stepRC: Int32 = SQLITE_OK
                while true {
                    stepRC = sqlite3_step(stmt)
                    guard stepRC == SQLITE_ROW else { break }
                    guard let sid = SQLiteText.column(stmt, 0) else { continue }
                    // Corrupt/partially migrated rows must never create
                    // negative token deltas downstream.
                    let input = FileScanner.tokenCount(sqlite3_column_int64(stmt, 1))
                    let output = FileScanner.tokenCount(sqlite3_column_int64(stmt, 2))
                    let ts = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? 0 : sec(sqlite3_column_int64(stmt, 3))
                    var agg = perSession[sid] ?? (0, 0, 0)
                    agg.input = min(agg.input + input, TurnRecord.maxTokens)
                    agg.output = min(agg.output + output, TurnRecord.maxTokens)
                    if ts > agg.lastTs { agg.lastTs = ts }
                    perSession[sid] = agg
                }
                if stepRC != SQLITE_DONE {
                    database.noteScanProblem("Hermes messages read interrupted (SQLite \(stepRC))")
                    sqlite3_finalize(stmt)
                    return ([], [])
                }
            } else {
                database.noteScanProblem("Hermes messages query prepare failed")
                sqlite3_finalize(stmt)
                return ([], [])
            }
            sqlite3_finalize(stmt)

            let prevTotals = database.sessionTotals()
            for (sid, agg) in perSession {
                let key = "hermes|\(sid)"
                let prev = prevTotals[key]
                if let prev {
                    let dIn = max(agg.input - FileScanner.tokenCount(prev.input), 0)
                    let dOut = max(agg.output - FileScanner.tokenCount(prev.output), 0)
                    if dIn > 0 || dOut > 0 {
                        turns.append(TurnRecord(tool: .hermes, sessionID: sid, project: nil, model: nil,
                                                ts: agg.lastTs > 0 ? agg.lastTs : Int64(Date().timeIntervalSince1970),
                                                inputTokens: dIn, outputTokens: dOut,
                                                cacheRead: 0, cacheWrite: 0, cost: 0,
                                                eventID: "hermes-local:\(sid):\(agg.lastTs):\(agg.input):\(agg.output)", costQuality: "unknown"))
                    }
                } else if agg.input > 0 || agg.output > 0 {
                    turns.append(TurnRecord(tool: .hermes, sessionID: sid, project: nil, model: nil,
                                            ts: agg.lastTs > 0 ? agg.lastTs : Int64(Date().timeIntervalSince1970),
                                            inputTokens: agg.input, outputTokens: agg.output,
                                            cacheRead: 0, cacheWrite: 0, cost: 0,
                                            eventID: "hermes-local:\(sid):\(agg.lastTs):\(agg.input):\(agg.output)", costQuality: "unknown"))
                }
                // Baseline is the HIGH-WATER MARK per counter: a source
                // rollback must not lower the origin, or the regrowth beyond
                // the old peak would be re-counted.
                database.setSessionTotals(key, tool: "hermes",
                                         input: max(prev?.input ?? 0, agg.input),
                                         output: max(prev?.output ?? 0, agg.output),
                                         reasoning: 0,
                                         cacheRead: 0, cacheWrite: 0, cost: 0, updated: agg.lastTs)
            }
        }
        return (turns, sessions)
    }

    /// Deltas from `session_model_usage`, the same cumulative rows the VPS
    /// feed exports. Baselines are shared with the remote importer, so
    /// switching the Hermes source never recounts a session.
    private static func scanUsage(db: OpaquePointer?, sourceInstance: String,
                                  database: any ParserStateStore) -> [TurnRecord] {
        guard let colList = columnsChecked(of: "session_model_usage", db: db) else {
            database.noteScanProblem("Hermes session_model_usage schema read failed")
            return []
        }
        let cols = Set(colList)
        let required = ["session_id", "input_tokens", "output_tokens", "last_seen"]
        guard required.allSatisfy(cols.contains) else { return [] }
        func col(_ name: String, _ fallback: String) -> String { cols.contains(name) ? name : fallback }
        let sql = """
        SELECT session_id, \(col("model", "NULL")), \(col("billing_provider", "NULL")),
               \(col("billing_base_url", "NULL")), input_tokens, output_tokens,
               \(col("reasoning_tokens", "0")), \(col("cache_read_tokens", "0")),
               \(col("cache_write_tokens", "0")), \(col("first_seen", "last_seen")), last_seen
        FROM session_model_usage;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            database.noteScanProblem("Hermes usage query prepare failed")
            return []
        }
        defer { sqlite3_finalize(stmt) }

        func text(_ i: Int32) -> String? {
            SQLiteText.column(stmt, i)
        }
        func seconds(_ i: Int32) -> Int64 {
            let v = sqlite3_column_double(stmt, i)
            guard v.isFinite, v > 0, v < 1e17 else { return 0 }
            return Int64(v > 1_000_000_000_000 ? v / 1000 : v)
        }
        // Hermes keeps separate rows per billing mode and task (title
        // generation, approval, compression) under one route. They add up to
        // the route's usage, and the stored baseline is the route's high-water
        // mark, so the part an older scan missed arrives as an ordinary delta.
        struct Route {
            let sid: String
            let model: String?
            let provider: String?
            var input: Int64
            var output: Int64
            var reasoning: Int64
            var cacheRead: Int64
            var cacheWrite: Int64
            var firstSeen: Int64
            var lastSeen: Int64
        }
        var routes: [String: Route] = [:]
        var stepRC: Int32 = SQLITE_OK
        while true {
            stepRC = sqlite3_step(stmt)
            guard stepRC == SQLITE_ROW else { break }
            guard let sid = text(0), !sid.isEmpty else { continue }
            let model = text(1)
            let provider = text(2)
            let key = HermesUsageBaseline.key(session: sid, model: model, provider: provider, baseURL: text(3))
            let firstRaw = seconds(9)
            let last = seconds(10)
            let first: Int64
            if firstRaw > 0 && last > 0 {
                first = min(firstRaw, last)
            } else {
                first = firstRaw > 0 ? firstRaw : last
            }
            var route = routes[key] ?? Route(sid: sid, model: model, provider: provider, input: 0, output: 0,
                                             reasoning: 0, cacheRead: 0, cacheWrite: 0, firstSeen: first, lastSeen: last)
            func add(_ total: Int64, _ column: Int32) -> Int64 {
                min(total + FileScanner.tokenCount(sqlite3_column_int64(stmt, column)), TurnRecord.maxTokens)
            }
            route.input = add(route.input, 4)
            route.output = add(route.output, 5)
            route.reasoning = add(route.reasoning, 6)
            route.cacheRead = add(route.cacheRead, 7)
            route.cacheWrite = add(route.cacheWrite, 8)
            route.firstSeen = first > 0 && (route.firstSeen == 0 || first < route.firstSeen) ? first : route.firstSeen
            route.lastSeen = max(route.lastSeen, last)
            routes[key] = route
        }
        guard stepRC == SQLITE_DONE else {
            database.noteScanProblem("Hermes usage read interrupted (SQLite \(stepRC))")
            return []
        }

        var turns: [TurnRecord] = []
        var totals = database.sessionTotals()
        for key in routes.keys.sorted() {
            guard let route = routes[key] else { continue }
            let sid = route.sid
            let model = route.model
            let provider = route.provider
            let current = HermesUsageBaseline.Counters(input: route.input, output: route.output,
                                                       reasoning: route.reasoning, cacheRead: route.cacheRead,
                                                       cacheWrite: route.cacheWrite)
            let lastSeen = route.lastSeen
            let firstSeen = route.firstSeen
            let localKey = HermesUsageBaseline.localTotalsKey(key)
            let local: [Int64] = totals[localKey].map { [$0.input, $0.output, $0.reasoning, $0.cacheRead, $0.cacheWrite, 0] } ?? []
            let prev = HermesUsageBaseline.merge(current: current, baselines: [local,
                HermesUsageBaseline.parse(database.setting(key))])
            let step = HermesUsageBaseline.advance(current: current, prev: prev)
            let d = step.delta
            if d.input > 0 || d.output > 0 || d.reasoning > 0 || d.cacheRead > 0 || d.cacheWrite > 0 {
                // A first sighting is the session's whole history: date it
                // to the session start, not to now.
                var ts = step.isFirst && firstSeen > 0 ? firstSeen : lastSeen
                if ts < minPlausibleTimestamp {
                    // Corrupt or reset timestamps (e.g. a migrated store):
                    // Hermes session ids start with their creation time.
                    ts = sessionStart(fromID: sid) ?? Int64(Date().timeIntervalSince1970)
                }
                turns.append(TurnRecord(tool: .hermes, sessionID: sid, project: nil, model: model,
                                        ts: ts,
                                        inputTokens: d.input, outputTokens: d.output,
                                        reasoningTokens: d.reasoning,
                                        cacheRead: d.cacheRead, cacheWrite: d.cacheWrite, cost: 0,
                                        provider: provider, sourceInstance: sourceInstance,
                                        eventID: "hermes-local:\(key):\(current.input):\(current.output):\(current.reasoning):\(current.cacheRead):\(current.cacheWrite)",
                                        costQuality: "unknown"))
            }
            let b = step.base
            let encoded = HermesUsageBaseline.encode(b)
            if database.setting(key) != encoded {
                database.setSetting(key, encoded)
            }
            let stored = totals[localKey]
            if stored?.input != b.input || stored?.output != b.output || stored?.reasoning != b.reasoning
                || stored?.cacheRead != b.cacheRead || stored?.cacheWrite != b.cacheWrite {
                database.setSessionTotals(localKey, tool: "hermes", input: b.input, output: b.output,
                                          reasoning: b.reasoning, cacheRead: b.cacheRead,
                                          cacheWrite: b.cacheWrite, cost: 0, updated: lastSeen)
                totals[localKey] = ("hermes", b.input, b.output, b.reasoning, b.cacheRead, b.cacheWrite, 0)
            }
        }
        return turns
    }

    /// Anything before 2001 is not a real Hermes timestamp.
    private static let minPlausibleTimestamp: Int64 = 1_000_000_000

    /// Parses the `YYYYMMDD_HHMMSS_` prefix of a Hermes session id (local time).
    static func sessionStart(fromID id: String) -> Int64? {
        let parts = id.split(separator: "_", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, parts[0].count == 8, parts[1].count == 6 else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMddHHmmss"
        guard let d = f.date(from: String(parts[0]) + String(parts[1])) else { return nil }
        return Int64(d.timeIntervalSince1970)
    }

    private static func columns(of table: String, db: OpaquePointer?) -> [String] {
        columnsChecked(of: table, db: db) ?? []
    }

    private static func columnsChecked(of table: String, db: OpaquePointer?) -> [String]? {
        var out: [String] = []
        var stmt: OpaquePointer?
        let sql = "PRAGMA table_info(\(table));"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        var stepRC: Int32 = SQLITE_OK
        while true {
            stepRC = sqlite3_step(stmt)
            guard stepRC == SQLITE_ROW else { break }
            if let name = SQLiteText.column(stmt, 1) { out.append(name) }
        }
        sqlite3_finalize(stmt)
        guard stepRC == SQLITE_DONE else { return nil }
        return out
    }
}

/// Hermes reports usage as cumulative counters per (session, model, billing
/// route). Both the local parser and the remote feed turn them into deltas
/// against a stored high-water baseline under the same key, and each reads
/// the other's baseline, so a session is counted once whichever source is on.
enum HermesUsageBaseline {
    struct Counters: Equatable {
        var input: Int64
        var output: Int64
        var reasoning: Int64
        var cacheRead: Int64
        var cacheWrite: Int64

        init(input: Int64, output: Int64, reasoning: Int64, cacheRead: Int64, cacheWrite: Int64) {
            self.input = FileScanner.tokenCount(input)
            self.output = FileScanner.tokenCount(output)
            self.reasoning = FileScanner.tokenCount(reasoning)
            self.cacheRead = FileScanner.tokenCount(cacheRead)
            self.cacheWrite = FileScanner.tokenCount(cacheWrite)
        }
    }

    /// Remote baselines live in settings under this key. base_url is
    /// normalized because Hermes flips its trailing slash on route changes.
    static func key(session: String, model: String?, provider: String?, baseURL: String?) -> String {
        let url = (baseURL ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "hm_d|\(session)|\(model ?? "")|\(provider ?? "")|\(url)"
    }

    /// Local baselines live in session_totals (tool "hermes").
    static func localTotalsKey(_ key: String) -> String { "hermes|usage|\(key)" }

    static func parse(_ stored: String?) -> [Int64] {
        (stored ?? "").split(separator: ",").map { Int64($0) ?? 0 }
    }

    static func encode(_ base: Counters) -> String {
        [base.input, base.output, base.reasoning, base.cacheRead, base.cacheWrite, 0]
            .map(String.init).joined(separator: ",")
    }

    static func merge(current: Counters, baselines: [[Int64]]) -> [Int64] {
        let normalized = baselines.compactMap { raw -> [Int64]? in
            let values = raw.map { FileScanner.tokenCount($0) }
            if values.count == 6 { return values }
            guard values.count == 5 else { return nil }
            let reasoning = min(current.reasoning, max(values[0], 0))
            return [max(values[0] - reasoning, 0), values[1], reasoning, values[2], values[3], 0]
        }
        guard let first = normalized.first else { return [] }
        return normalized.dropFirst().reduce(first) { merged, values in
            zip(merged, values).map { max($0, $1) }
        }
    }

    /// `prev` is a stored baseline: 6 values, or the legacy 5 whose input
    /// included reasoning; anything else means the key was never seen.
    static func advance(current c: Counters, prev: [Int64]) -> (delta: Counters, base: Counters, isFirst: Bool) {
        let prev = prev.map { FileScanner.tokenCount($0) }
        switch prev.count {
        case 6:
            let delta = Counters(input: max(c.input - prev[0], 0), output: max(c.output - prev[1], 0),
                                 reasoning: max(c.reasoning - prev[2], 0),
                                 cacheRead: max(c.cacheRead - prev[3], 0),
                                 cacheWrite: max(c.cacheWrite - prev[4], 0))
            let base = Counters(input: max(c.input, prev[0]), output: max(c.output, prev[1]),
                                reasoning: max(c.reasoning, prev[2]),
                                cacheRead: max(c.cacheRead, prev[3]),
                                cacheWrite: max(c.cacheWrite, prev[4]))
            return (delta, base, false)
        case 5:
            // Claim the legacy baseline without replaying historical
            // reasoning as a new delta.
            let delta = Counters(input: max(c.input + c.reasoning - prev[0], 0),
                                 output: max(c.output - prev[1], 0), reasoning: 0,
                                 cacheRead: max(c.cacheRead - prev[2], 0),
                                 cacheWrite: max(c.cacheWrite - prev[3], 0))
            return (delta, c, false)
        default:
            return (c, c, true)
        }
    }
}
