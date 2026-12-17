import Foundation

typealias ParserSessionTotals = [String: (
    tool: String,
    input: Int64,
    output: Int64,
    reasoning: Int64,
    cacheRead: Int64,
    cacheWrite: Int64,
    cost: Double
)]

/// Minimal persistence surface used by incremental parsers. Production scans
/// use `StagedParserStateStore`: reads come from the committed database while
/// cursor/baseline writes stay in memory until the parsed rows commit.
protocol ParserStateStore: AnyObject {
    func scanState(_ source: String) -> (size: Int64, mtime: Int64, identity: Int64, context: String?)
    @discardableResult
    func setScanState(_ source: String, size: Int64, mtime: Int64,
                      identity: Int64, context: String?) -> Bool
    func sessionTotals() -> ParserSessionTotals
    @discardableResult
    func setSessionTotals(_ key: String, tool: String, input: Int64, output: Int64,
                          reasoning: Int64, cacheRead: Int64, cacheWrite: Int64,
                          cost: Double, updated: Int64) -> Bool
    /// Read-only settings lookup (e.g. baselines another importer owns).
    func setting(_ key: String) -> String?
    @discardableResult
    func setSetting(_ key: String, _ value: String?) -> Bool
    /// Stable scope token for in-memory parser caches; bumps on DB open/close/reset.
    var cacheScopeID: UInt64 { get }
    /// A source could not be read. The default does nothing; the staged store
    /// keeps the message so the collector can show it instead of an idle scan.
    func noteScanProblem(_ message: String)
    /// Marks a specific tracked source path whose read/open failed cleanly so the
    /// collector retries it on the next tick instead of caching its signature.
    func noteSkippedSourcePath(_ path: String)
    /// Runs `action` only once the enclosing transaction commits (or immediately on
    /// un-staged stores).
    func onCommit(_ action: @escaping @Sendable () -> Void)
}

extension ParserStateStore {
    var cacheScopeID: UInt64 { 0 }
    func noteScanProblem(_ message: String) {}
    func noteSkippedSourcePath(_ path: String) {}
    func onCommit(_ action: @escaping @Sendable () -> Void) { action() }
}

extension Database: ParserStateStore {}

/// In-memory write set for one source scan. Source files and database
/// baselines are checked again while holding the short commit transaction.
/// A mismatch discards the prepared result; the next tick safely replays it.
final class StagedParserStateStore: ParserStateStore {
    private struct SettingValue {
        let value: String?
    }
    private var originalSettings: [String: SettingValue] = [:]
    private var settingUpdates: [String: SettingValue] = [:]
    private struct ScanUpdate {
        let source: String
        let size: Int64
        let mtime: Int64
        let identity: Int64
        let context: String?
        let sourceStat: FileScanner.Stat
    }

    private struct TotalsUpdate {
        let key: String
        let tool: String
        let input: Int64
        let output: Int64
        let reasoning: Int64
        let cacheRead: Int64
        let cacheWrite: Int64
        let cost: Double
        let updated: Int64
    }

    private let database: Database
    private var originalScanStates: [String: (size: Int64, mtime: Int64, identity: Int64, context: String?)] = [:]
    private var originalTotals: ParserSessionTotals?
    private var scanUpdates: [String: ScanUpdate] = [:]
    private var totalsUpdates: [String: TotalsUpdate] = [:]
    private(set) var preparationIsConsistent = true
    private(set) var problem: String?
    private(set) var skippedSourcePaths: Set<String> = []
    private var commitActions: [@Sendable () -> Void] = []

    var cacheScopeID: UInt64 { database.cacheScopeID }

    private let replay: Bool
    private let originalScope: UInt64

    init(database: Database, sourcePaths: [String], replay: Bool = false) {
        self.replay = replay
        originalScope = database.cacheScopeID
        self.database = database
        // `sourcePaths` is the candidate list. Snapshotting every file made
        // one unrelated mtime change reject the whole source, including files
        // this scan did not parse.
        _ = sourcePaths
    }

    func noteScanProblem(_ message: String) {
        if problem == nil { problem = message }
    }

    func noteSkippedSourcePath(_ path: String) {
        skippedSourcePaths.insert(path)
    }

    func onCommit(_ action: @escaping @Sendable () -> Void) {
        commitActions.append(action)
    }

    func runPostCommitActions() {
        for action in commitActions { action() }
        commitActions.removeAll()
    }

    func scanState(_ source: String) -> (size: Int64, mtime: Int64, identity: Int64, context: String?) {
        if let update = scanUpdates[source] {
            return (update.size, update.mtime, update.identity, update.context)
        }
        if let original = originalScanStates[source] { return replay ? (0, 0, 0, nil) : original }
        let original = database.scanState(source)
        originalScanStates[source] = original
        return replay ? (0, 0, 0, nil) : original
    }

    @discardableResult
    func setScanState(_ source: String, size: Int64, mtime: Int64,
                      identity: Int64, context: String?) -> Bool {
        if originalScanStates[source] == nil {
            originalScanStates[source] = database.scanState(source)
        }
        guard let current = FileScanner.fileStat(source),
              Self.acceptsChange(path: source, current: current, cursor: size, observedMtime: mtime, identity: identity) else {
            preparationIsConsistent = false
            return false
        }
        scanUpdates[source] = ScanUpdate(source: source, size: size, mtime: mtime,
                                         identity: identity, context: context,
                                         sourceStat: current)
        return true
    }

    func setting(_ key: String) -> String? {
        if let update = settingUpdates[key] { return update.value }
        if let original = originalSettings[key] { return original.value }
        let value = database.setting(key)
        originalSettings[key] = SettingValue(value: value)
        return value
    }

    @discardableResult
    func setSetting(_ key: String, _ value: String?) -> Bool {
        _ = setting(key)
        settingUpdates[key] = SettingValue(value: value)
        return true
    }

    func sessionTotals() -> ParserSessionTotals {
        if let originalTotals { return applyingTotalsUpdates(to: originalTotals) }
        let totals = database.sessionTotals()
        originalTotals = totals
        return applyingTotalsUpdates(to: totals)
    }

    @discardableResult
    func setSessionTotals(_ key: String, tool: String, input: Int64, output: Int64,
                          reasoning: Int64, cacheRead: Int64, cacheWrite: Int64,
                          cost: Double, updated: Int64) -> Bool {
        guard key.split(separator: "|", maxSplits: 1).count == 2 else {
            preparationIsConsistent = false
            return false
        }
        totalsUpdates[key] = TotalsUpdate(key: key, tool: tool, input: input,
                                          output: output, reasoning: reasoning,
                                          cacheRead: cacheRead, cacheWrite: cacheWrite,
                                          cost: cost, updated: updated)
        return true
    }

    /// Runs inside `Database.inTransaction`, before prepared row inserts.
    func validateForCommit() -> Bool {
        guard database.cacheScopeID == originalScope, preparationIsConsistent, problem == nil else { return false }
        for (key, original) in originalSettings {
            guard database.setting(key) == original.value else { return false }
        }
        for update in scanUpdates.values {
            guard let now = FileScanner.fileStat(update.source),
                  Self.acceptsChange(path: update.source, current: now, cursor: update.size,
                                     observedMtime: update.mtime, identity: update.identity),
                  Self.sameScanState(database.scanState(update.source), originalScanStates[update.source])
            else { return false }
        }
        if let originalTotals {
            let current = database.sessionTotals()
            for key in totalsUpdates.keys where !Self.sameTotals(current[key], originalTotals[key]) {
                return false
            }
        }
        return true
    }

    /// Runs inside `Database.inTransaction`, after row inserts succeeded.
    func apply() -> Bool {
        for key in settingUpdates.keys.sorted() {
            guard database.setSetting(key, settingUpdates[key]?.value) else { return false }
        }
        for update in scanUpdates.values.sorted(by: { $0.source < $1.source }) {
            guard database.setScanState(update.source, size: update.size,
                                        mtime: update.mtime, identity: update.identity,
                                        context: update.context) else { return false }
        }
        for update in totalsUpdates.values.sorted(by: { $0.key < $1.key }) {
            guard database.setSessionTotals(update.key, tool: update.tool,
                                            input: update.input, output: update.output,
                                            reasoning: update.reasoning,
                                            cacheRead: update.cacheRead,
                                            cacheWrite: update.cacheWrite,
                                            cost: update.cost, updated: update.updated)
            else { return false }
        }
        return true
    }

    private func applyingTotalsUpdates(to totals: ParserSessionTotals) -> ParserSessionTotals {
        var result = totals
        for update in totalsUpdates.values {
            result[update.key] = (update.tool, update.input, update.output,
                                  update.reasoning, update.cacheRead,
                                  update.cacheWrite, update.cost)
        }
        return result
    }

    /// JSONL and zstd logs may grow while a scan is in flight. A same-size
    /// mtime change is a rewrite and is rejected. Other files (SQLite) keep
    /// the strict mtime match.
    private static func acceptsChange(path: String, current: FileScanner.Stat, cursor: Int64,
                                      observedMtime: Int64, identity: Int64) -> Bool {
        guard current.identity == identity, current.size >= cursor else { return false }
        let rewritten = current.size == cursor && current.mtime != observedMtime
        if path.hasSuffix(".jsonl") {
            // The reader accepts a complete final line with no newline, which
            // leaves the cursor at end of file. A later append then fails the
            // boundary check in isAppendOnly and replays through event dedupe.
            return !rewritten && (current.size == cursor
                || FileScanner.isLineBoundary(path: path, offset: cursor))
        }
        if path.hasSuffix(".zstd") {
            return !rewritten
        }
        return current.mtime == observedMtime
    }

    private static func sameScanState(
        _ lhs: (size: Int64, mtime: Int64, identity: Int64, context: String?),
        _ rhs: (size: Int64, mtime: Int64, identity: Int64, context: String?)?
    ) -> Bool {
        guard let rhs else { return false }
        return lhs.size == rhs.size && lhs.mtime == rhs.mtime
            && lhs.identity == rhs.identity && lhs.context == rhs.context
    }

    private static func sameTotals(
        _ lhs: (tool: String, input: Int64, output: Int64, reasoning: Int64,
                cacheRead: Int64, cacheWrite: Int64, cost: Double)?,
        _ rhs: (tool: String, input: Int64, output: Int64, reasoning: Int64,
                cacheRead: Int64, cacheWrite: Int64, cost: Double)?
    ) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (l?, r?):
            return l.tool == r.tool && l.input == r.input && l.output == r.output
                && l.reasoning == r.reasoning && l.cacheRead == r.cacheRead
                && l.cacheWrite == r.cacheWrite && l.cost == r.cost
        default: return false
        }
    }
}
