import AppKit
import Foundation

/// Retry pacing for collector sources. A source that keeps failing is
/// reparsed in full on every tick because its cursor never advances, so
/// after a few failures in a row it waits out a growing delay. One failure
/// alone (a log written mid-parse) still retries on the next tick.
struct SourceRetry {
    static let failuresBeforeBackoff = 3
    private var failures: [String: Int] = [:]
    private var backoff: [String: RefreshBackoff] = [:]

    func isWaiting(_ source: String,
                   now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        (backoff[source]?.nextAllowed ?? 0) > now
    }

    mutating func failed(_ source: String,
                         now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let count = (failures[source] ?? 0) + 1
        failures[source] = count
        if count >= Self.failuresBeforeBackoff {
            backoff[source, default: RefreshBackoff()].failed(now: now)
        }
    }

    mutating func succeeded(_ source: String) {
        failures[source] = nil
        backoff[source] = nil
    }

    /// A user refresh retries every source immediately; a source that fails
    /// again resumes its growing delay.
    mutating func retryNow() {
        for key in backoff.keys { backoff[key]?.allowNow() }
    }
}

/// Orchestrates collection. The loop is 1s while a panel is open, 5s in the
/// background, 30s after an idle scan, and 60s on low power. Sleep pauses it.
/// Per-file stat checks keep an idle pass cheap and avoid FSEvents feedback
/// from SQLite sidecars.
final class CollectorEngine: @unchecked Sendable {
    struct ScanReceipt: Sendable {
        let requestID: UUID?
        let startedAt: Date
        let finishedAt: Date
        let turns: Int
        let sessions: Int
        let failedSources: [String]

        var changed: Bool { turns > 0 || sessions > 0 }
    }

    static let shared = CollectorEngine()
    static let didCollect = Notification.Name("ToastMonitorDidCollect")

    /// Parses a source without a database transaction, then validates and
    /// commits its rows plus cursor/baseline mutations in one short write.
    /// Internal so integration tests can hold `scan` open and prove ordinary
    /// database reads are not blocked by parser IO.
    static func prepareAndCommit(
        database: Database,
        scan: (any ParserStateStore) -> (turns: [TurnRecord], sessions: [SessionInfo])
    ) -> (committed: Bool, turns: [TurnRecord], sessions: [SessionInfo], problem: String?, skippedPaths: Set<String>, changedTurns: Int, changedSessions: Int) {
        let staged = StagedParserStateStore(database: database)
        let out = scan(staged)
        var changed = 0
        var changedSessions = 0
        let committed = database.inTransaction {
            guard staged.validateForCommit() else { return false }
            let result = database.insertTurnsCounting(out.turns)
            changed = result.changed
            return result.ok && database.upsertSessions(out.sessions, changed: &changedSessions)
                && (!out.turns.contains { $0.tool == .hermes } || database.addMissingHermesSessions())
                && staged.apply()
        }
        if committed {
            staged.runPostCommitActions()
        }
        return (committed, out.turns, out.sessions, staged.problem, staged.skippedSourcePaths,
                committed ? changed : 0, committed ? changedSessions : 0)
    }

    private let queue = DispatchQueue(label: "toastmonitor.collector", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var pending = false
    private var pendingCompletions: [@MainActor @Sendable (ScanReceipt) -> Void] = []
    private var started = false
    private var lastScanStart: CFAbsoluteTime = 0
    private var foreground = false
    private var popoverVisible = false
    private var dashboardVisible = false
    /// Source DBs do not use scan_state cursors; their main/WAL mtimes form
    /// an in-memory preflight watermark so idle scans avoid opening a tx.
    private var sourceSignatures: [String: String] = [:]
    private var lastScanWasIdle = false
    private var installedInterval: TimeInterval = 0
    private var pausedForSleep = false
    private var sourceRetry = SourceRetry()

    private func sourceSignature(_ path: String) -> String? {
        guard let main = FileScanner.fileStat(path) else { return nil }
        let wal = FileScanner.fileStat(path + "-wal")
        return "\(main.size):\(main.mtime):\(main.identity)|\(wal?.size ?? -1):\(wal?.mtime ?? -1)"
    }

    private func sourceChanged(_ path: String) -> Bool {
        guard let current = sourceSignature(path) else { return false }
        return sourceSignatures[path] != current
    }

    /// Logs that end in a partial line, as of the scan that could not finish
    /// them. The cursor stays before that line, so size alone reads as a change
    /// and the same bytes would be parsed and written on every tick.
    private var settledPartialTails: [String: (stat: FileScanner.Stat, cursor: Int64)] = [:]

    private func fileSourcesChanged(_ paths: [String]) -> Bool {
        paths.contains { path in
            guard let stat = FileScanner.fileStat(path) else { return false }
            let previous = Database.shared.scanState(path)
            // A rebuild moves the cursor without touching the file.
            if let settled = settledPartialTails[path], settled.cursor == previous.size,
               settled.stat.size == stat.size, settled.stat.mtime == stat.mtime,
               settled.stat.identity == stat.identity { return false }
            return previous.size != stat.size
                || previous.mtime != stat.mtime
                || previous.identity != stat.identity
        }
    }

    private func notePartialTails(_ paths: [String]) {
        for path in paths {
            guard let stat = FileScanner.fileStat(path) else { continue }
            let state = Database.shared.scanState(path)
            if state.size < stat.size, state.mtime == stat.mtime, state.identity == stat.identity {
                settledPartialTails[path] = (stat, state.size)
            } else {
                settledPartialTails[path] = nil
            }
        }
    }

    private init() {
        for name in [TMNotifications.popoverVisibility, TMNotifications.dashboardVisibility] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                guard let self else { return }
                let visible = (note.object as? Bool) ?? false
                self.queue.async { [self] in
                    if name == TMNotifications.popoverVisibility {
                        self.popoverVisible = visible
                    } else {
                        self.dashboardVisible = visible
                    }
                    self.updateForeground()
                }
            }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.pausedForSleep = true
                self.timer?.cancel()
                self.timer = nil
                self.installedInterval = 0
            }
        }
        workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.pausedForSleep = false
                self.installTimer()
                self.runScan()
            }
        }
        NotificationCenter.default.addObserver(forName: Database.didResetState, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { [weak self] in
                self?.sourceSignatures.removeAll()
                self?.settledPartialTails.removeAll()
                self?.sourceRetry = SourceRetry()
            }
        }
    }

    func resetCaches() {
        PerfCollector.resetCaches()
        AntigravityParser.resetCaches()
        CodexParser.resetCaches()
        queue.async { [weak self] in
            self?.sourceSignatures.removeAll()
            self?.settledPartialTails.removeAll()
            self?.sourceRetry = SourceRetry()
        }
    }

    private func updateForeground() {
        dispatchPrecondition(condition: .onQueue(queue))
        let visible = popoverVisible || dashboardVisible
        guard visible != foreground else { return }
        foreground = visible
        installTimer()
        if visible { runScan() }
    }

    func start() {
        queue.async { [self] in
            guard !started else { return }
            started = true
            Database.shared.open()
            runScan()
            installTimer()
        }
    }

    /// Foreground stays at 1s. Background is 5s while something is changing,
    /// 30s after an idle scan, and 60s on Low Power Mode. Sleep cancels it.
    private func desiredInterval() -> TimeInterval {
        if foreground { return 1 }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return 60 }
        if lastScanWasIdle { return 30 }
        return 5
    }

    private func installTimer() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !pausedForSleep else { return }
        let seconds = desiredInterval()
        guard timer == nil || installedInterval != seconds else { return }
        timer?.cancel()
        timer = nil
        installedInterval = seconds
        let millis = Int(seconds * 1000)
        let leeway = max(millis / 10, 1)
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .milliseconds(millis),
                        repeating: .milliseconds(millis),
                        leeway: .milliseconds(leeway))
        source.setEventHandler { [weak self] in self?.runScan() }
        source.resume()
        timer = source
    }

    /// Separates non-WAL source paths into readable, existing-but-unreadable,
    /// and vanished paths so a single rotated or unreadable file does not
    /// block ingestion of healthy sibling files.
    static func classifySourcePaths(
        _ sourcePaths: [String],
        fileManager: FileManager = .default
    ) -> (readable: [String], unreadable: [String], missing: [String]) {
        var readable: [String] = []
        var unreadable: [String] = []
        var missing: [String] = []
        for path in sourcePaths where !path.hasSuffix("-wal") {
            if !fileManager.fileExists(atPath: path) {
                missing.append(path)
            } else if fileManager.isReadableFile(atPath: path) {
                readable.append(path)
            } else {
                unreadable.append(path)
            }
        }
        return (readable, unreadable, missing)
    }

    /// Returns an identity immediately. Forced requests never disappear into
    /// the timer coalescer; their completion belongs to that exact scan.
    /// Non-forced callers that pass a completion are coalesced into the next
    /// scan rather than silently dropped.
    @discardableResult
    func scheduleScan(force: Bool = false,
                      completion: (@MainActor @Sendable (ScanReceipt) -> Void)? = nil) -> UUID {
        let requestID = UUID()
        queue.async { [self] in
            // A menu-bar refresh can arrive before interactive launch has
            // finished opening the store. open() waits on the same lock as
            // a background open, then is a no-op once the handle exists.
            if !Database.shared.isOpen { Database.shared.open() }
            // Every caller is a user refresh: retry failing sources now.
            sourceRetry.retryNow()
            if force {
                pending = false
                runScan(requestID: requestID, completion: completion)
                return
            }
            if let completion {
                pendingCompletions.append(completion)
            }
            guard !pending else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let elapsed = now - lastScanStart
            guard elapsed > 2 || !pendingCompletions.isEmpty else { return }
            let delay = elapsed > 2 ? 0.5 : max(0.5, 2.0 - elapsed)
            pending = true
            queue.asyncAfter(deadline: .now() + delay) { [self] in
                pending = false
                runScan(requestID: requestID, completion: nil)
            }
        }
        return requestID
    }

    func runScan(requestID: UUID? = nil,
                 completion: (@MainActor @Sendable (ScanReceipt) -> Void)? = nil) {
        dispatchPrecondition(condition: .onQueue(queue))
        let startedAt = Date()
        let queuedCompletions = pendingCompletions
        pendingCompletions.removeAll()
        let notifyCompletions: (ScanReceipt) -> Void = { receipt in
            Task { @MainActor in
                completion?(receipt)
                for queued in queuedCompletions { queued(receipt) }
            }
        }
        if Database.shared.openProblem != nil {
            let receipt = ScanReceipt(requestID: requestID, startedAt: startedAt,
                                      finishedAt: Date(), turns: 0,
                                      sessions: 0, failedSources: ["database"])
            notifyCompletions(receipt)
            return
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        lastScanStart = t0

        var turnCount = 0
        var sessionCount = 0
        var failedSources: [String] = []

        func ingest(_ source: String, root: String? = nil, preflight: () -> Bool,
                    sourcePaths: [String],
                    scan: (any ParserStateStore) -> (turns: [TurnRecord], sessions: [SessionInfo]),
                    signaturePath: String? = nil, signaturePaths: [String] = []) {
            let sourceStart = CFAbsoluteTimeGetCurrent()
            if sourceRetry.isWaiting(source) { return }
            let fm = FileManager.default
            let empty = sourcePaths.isEmpty || (sourcePaths.count <= 2
                && !sourcePaths.contains(where: { fm.fileExists(atPath: $0) }))
            if empty {
                if let root, fm.fileExists(atPath: root), !fm.isReadableFile(atPath: root) {
                    failedSources.append(source)
                    Task { @MainActor in
                        SourceHealthHub.shared.record(tool: source, rows: 0, failed: 1,
                                                      durationMs: 0, error: "Cannot read source directory")
                    }
                } else {
                    Task { @MainActor in SourceHealthHub.shared.recordMissing(tool: source) }
                }
                return
            }
            let classified = Self.classifySourcePaths(sourcePaths, fileManager: fm)
            let unreadableSet = Set(classified.unreadable)
            if classified.readable.isEmpty && !classified.unreadable.isEmpty {
                failedSources.append(source)
                Task { @MainActor in
                    SourceHealthHub.shared.record(tool: source, rows: 0,
                                                  failed: classified.unreadable.count,
                                                  durationMs: 0, error: "Cannot read source file")
                }
                return
            }
            if classified.readable.isEmpty && classified.unreadable.isEmpty {
                Task { @MainActor in SourceHealthHub.shared.recordMissing(tool: source) }
                return
            }
            let changed = preflight()
            guard changed else {
                let duration = (CFAbsoluteTimeGetCurrent() - sourceStart) * 1000
                if !unreadableSet.isEmpty {
                    failedSources.append(source)
                    Task { @MainActor in
                        SourceHealthHub.shared.record(tool: source, rows: 0,
                                                      failed: unreadableSet.count,
                                                      durationMs: duration,
                                                      error: "Some source files could not be read")
                    }
                } else {
                    Task { @MainActor in
                        SourceHealthHub.shared.recordIdle(tool: source, durationMs: duration)
                    }
                }
                return
            }

            let trackedSignaturePaths = [signaturePath].compactMap({ $0 }) + signaturePaths
            let preScanSignatures = Dictionary(
                uniqueKeysWithValues: trackedSignaturePaths.compactMap { path in
                    sourceSignature(path).map { (path, $0) }
                }
            )
            let prepared = Self.prepareAndCommit(database: .shared,
                                                 scan: scan)
            let turnRows = prepared.changedTurns
            let sessionRows = prepared.changedSessions
            let duration = (CFAbsoluteTimeGetCurrent() - sourceStart) * 1000
            if let problem = prepared.problem {
                failedSources.append(source)
                sourceRetry.failed(source)
                Task { @MainActor in
                    SourceHealthHub.shared.record(tool: source, rows: turnRows,
                                                  failed: max(turnRows, 1), durationMs: duration,
                                                  error: problem)
                }
                return
            }
            if !prepared.committed {
                failedSources.append(source)
                sourceRetry.failed(source)
                Task { @MainActor in
                    SourceHealthHub.shared.record(tool: source, rows: turnRows,
                                                  failed: max(turnRows, 1), durationMs: duration,
                                                  error: "Source changed or write failed — retrying")
                }
                return
            }
            sourceRetry.succeeded(source)
            notePartialTails(sourcePaths.filter { $0.hasSuffix(".jsonl") || $0.hasSuffix(".zstd") })
            let allSkipped = prepared.skippedPaths.union(unreadableSet)
            for (path, signature) in preScanSignatures where !allSkipped.contains(path) {
                sourceSignatures[path] = signature
            }
            let skipped = allSkipped.filter { fm.fileExists(atPath: $0) }.count
            if skipped > 0 {
                failedSources.append(source)
                Task { @MainActor in
                    SourceHealthHub.shared.record(tool: source, rows: turnRows, failed: skipped,
                                                  durationMs: duration, error: "Some source files could not be read")
                }
                turnCount += turnRows
                sessionCount += sessionRows
                return
            }
            if turnRows == 0 && sessionRows == 0 {
                Task { @MainActor in
                    SourceHealthHub.shared.recordIdle(tool: source, durationMs: duration)
                }
                return
            }
            turnCount += turnRows
            sessionCount += sessionRows
            Task { @MainActor in
                SourceHealthHub.shared.record(tool: source, rows: turnRows,
                                              failed: 0, durationMs: duration, error: nil)
            }
        }

        let claudeFiles = ToolKind.claude.sourceIsRemote ? []
            : (FileScanner.listFiles(ClaudeCodeParser.root, maxDepth: 4)
                + ClaudeCodeParser.listCoworkFiles())
                .filter { $0.hasSuffix(".jsonl") }
        let codexFiles = ToolKind.codex.sourceIsRemote ? []
            : FileScanner.listFiles(CodexParser.sessionsRoot, maxDepth: 4)
                .filter { $0.hasSuffix(".jsonl") }
        let dshLogFiles = (!ToolKind.dsh.sourceIsRemote && DSHParser.resolveMode() == .log)
            ? DSHParser.listSessionFiles() : []
        Database.shared.recountMiscountedUsage(
            claudePaths: claudeFiles,
            codexPaths: codexFiles,
            dshPaths: dshLogFiles)
        Database.shared.replayClaudeForCacheSplit(paths: claudeFiles)

        if !ToolKind.claude.sourceIsRemote {
            ingest("claude", root: ClaudeCodeParser.root, preflight: { self.fileSourcesChanged(claudeFiles) },
                   sourcePaths: claudeFiles) { state in
                ClaudeCodeParser.scan(knownPaths: claudeFiles, database: state)
            }
        }

        if !ToolKind.codex.sourceIsRemote {
            let rollouts = codexFiles + CodexParser.unreadArchives()
            ingest("codex", root: CodexParser.sessionsRoot, preflight: { self.fileSourcesChanged(rollouts) },
                   sourcePaths: rollouts) { state in
                CodexParser.scan(files: rollouts, database: state)
            }
        }

        if !ToolKind.opencode.sourceIsRemote {
            ingest("opencode", preflight: { self.sourceChanged(OpenCodeParser.dbPath) },
                   sourcePaths: [OpenCodeParser.dbPath, OpenCodeParser.dbPath + "-wal"],
                   scan: { OpenCodeParser.scan(database: $0) }, signaturePath: OpenCodeParser.dbPath)
        }

        let hermesDBs = HermesParser.dbPaths
        if !ToolKind.hermes.sourceIsRemote {
            ingest("hermes", root: HermesParser.home, preflight: { hermesDBs.contains { self.sourceChanged($0) } },
                   sourcePaths: hermesDBs.flatMap { [$0, $0 + "-wal"] },
                   scan: { HermesParser.scan(database: $0) }, signaturePaths: hermesDBs)

        }
        let ompFiles = FileScanner.listFiles(OmpParser.root, maxDepth: 3)
            .filter { $0.hasSuffix(".jsonl") }
        ingest("omp", root: OmpParser.root, preflight: { self.fileSourcesChanged(ompFiles) },
               sourcePaths: ompFiles) { state in
            OmpParser.scan(knownPaths: ompFiles, database: state)
        }

        let antigravityDBs = AntigravityParser.conversationPaths()
        let antigravitySignatures = antigravityDBs + AntigravityParser.summaryPaths()
        ingest("antigravity", root: AntigravityParser.home, preflight: {
                   antigravitySignatures.contains { self.sourceChanged($0) }
               },
               sourcePaths: antigravityDBs.flatMap { [$0, $0 + "-wal"] },
               scan: { AntigravityParser.scan(database: $0) },
               signaturePaths: antigravitySignatures)

        // Tools on other devices (a VPS, a Steam Deck), pulled over SSH
        // into mirrors and scanned with the local parsers.
        DeviceSync.shared.maybeSyncAll()
        DeviceSync.shared.withReadyMirrors { device, tool, root in
            // Hermes in remote-feed mode already imports from its server.
            if tool == .hermes && ToolKind.hermes.sourceIsRemote { return }
            let dbs = tool.databases(in: root)
            ingest("\(tool.rawValue)@\(device.id)", preflight: { dbs.contains { self.sourceChanged($0) } },
                   sourcePaths: dbs.flatMap { [$0, $0 + "-wal"] },
                   scan: { state in
                       switch tool {
                       case .antigravity:
                           return AntigravityParser.scan(home: root, sourceInstance: device.sourceInstance,
                                                         database: state)
                       case .hermes:
                           return HermesParser.scan(paths: dbs, sourceInstance: device.sourceInstance,
                                                    database: state)
                       }
                   },
                   signaturePaths: dbs)
        }

        // DeepSeek Harness: incremental raw event logs when a zstd CLI is
        // available, otherwise the JSON projection cache. The mode is sticky
        // (see DSHParser.resolveMode) so the two accounting paths never mix.
        switch DSHParser.resolveMode() {
        case .log:
            let dshFiles = dshLogFiles
            ingest("dsh", root: DSHParser.sessionsRoot, preflight: { self.fileSourcesChanged(dshFiles) },
                   sourcePaths: dshFiles) { state in
                DSHParser.scanLogs(knownPaths: dshFiles, database: state)
            }
        case .cache:
            ingest("dsh", preflight: { self.sourceChanged(DSHParser.projCachePath) },
                   sourcePaths: [DSHParser.projCachePath],
                   scan: { DSHParser.scanProjCache(database: $0) },
                   signaturePath: DSHParser.projCachePath)
        }

        PerfCollector.maybeRun(claudeFiles: claudeFiles, codexFiles: codexFiles, ompFiles: ompFiles)
        HermesRemoteClient.shared.maybePoll()
        // Unconditional (not gated on new turns/sessions): a week with zero
        // new usage still deserves a backup, since settings/subscriptions
        // can change independently of collector activity. Self-throttled
        // internally, so calling this every tick costs one setting read.
        DataMaintenance.maybeCreateRoutineBackupIfDue()
        Database.shared.backfillCosts()
        Database.shared.optimizeIfDue()

        if turnCount > 0 || sessionCount > 0 {
            Database.shared.setSetting("last_scan_heartbeat", "\(Int64(Date().timeIntervalSince1970))")
        }

        let idle = turnCount == 0 && sessionCount == 0 && failedSources.isEmpty
        if idle != lastScanWasIdle {
            lastScanWasIdle = idle
            installTimer()
        }

        let elapsed = CFAbsoluteTimeGetCurrent() - t0
        if turnCount > 0 || sessionCount > 0 || elapsed > 1 {
            NSLog("[ToastMonitor] scan: %d turns, %d sessions, %.1fms",
                  turnCount, sessionCount, elapsed * 1000)
        }
        let receipt = ScanReceipt(requestID: requestID, startedAt: startedAt,
                                  finishedAt: Date(), turns: turnCount,
                                  sessions: sessionCount, failedSources: failedSources)
        Task { @MainActor in
            NotificationCenter.default.post(name: Self.didCollect, object: receipt)
            completion?(receipt)
            for queued in queuedCompletions { queued(receipt) }
        }
    }
}
