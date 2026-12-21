import Foundation
import SQLite3
import Darwin

/// NULL-safe SQLite text read. `String(cString:)` crashes when the column is NULL.
enum SQLiteText {
    static func column(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let stmt,
              sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let raw = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: raw)
    }
}

/// Read-only connection to another app's SQLite database.
///
/// A WAL database whose owner has quit has no `-wal`/`-shm` files (SQLite
/// deletes them on the last close). A read-only connection cannot create
/// `-shm`, so every query then fails with SQLITE_CANTOPEN. With nothing left
/// in a WAL there is nothing to miss, so reopening with `immutable=1` reads
/// the main file directly. A writer that starts mid-read at worst makes this
/// read fail, and the next scan reads normally through its WAL.
enum SQLiteReadOnly {
    static func open(_ path: String) -> OpaquePointer? {
        let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard let db = connect(resolvedPath, flags: SQLITE_OPEN_READONLY) else { return nil }
        let probeRC = probe(db)
        if probeRC == SQLITE_DONE { return db }
        sqlite3_close(db)
        guard probeRC == SQLITE_CANTOPEN else { return nil }
        // Only fall back to immutable=1 when no non-empty WAL exists; an active
        // WAL file holds uncheckpointed writes that immutable=1 would ignore.
        // If -wal exists but cannot be read or stat fails with anything other
        // than ENOENT (e.g. EACCES/ENOTDIR), refuse immutable=1.
        let walPath = resolvedPath + "-wal"
        var walStat = stat()
        if stat(walPath, &walStat) == 0 {
            if walStat.st_size > 0 || Darwin.access(walPath, R_OK) != 0 {
                return nil
            }
        } else if errno != ENOENT {
            return nil
        }
        let uri = URL(fileURLWithPath: resolvedPath).absoluteString + "?immutable=1"
        guard let immutable = connect(uri, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI) else { return nil }
        guard probe(immutable) == SQLITE_DONE else {
            sqlite3_close(immutable)
            return nil
        }
        return immutable
    }

    private static func connect(_ name: String, flags: Int32) -> OpaquePointer? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(name, &db, flags, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, 2000)
        return db
    }

    /// The first statement is what touches the WAL index, so opening alone
    /// cannot tell a readable file from one missing its `-shm`.
    private static func probe(_ db: OpaquePointer) -> Int32 {
        var stmt: OpaquePointer?
        let prepared = sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master LIMIT 1;", -1, &stmt, nil)
        defer { sqlite3_finalize(stmt) }
        guard prepared == SQLITE_OK else { return prepared }
        let rc = sqlite3_step(stmt)
        return rc == SQLITE_ROW ? SQLITE_DONE : rc
    }
}

/// Thread-safe SQLite store. WAL mode, single writer, batched transactions.
final class Database: @unchecked Sendable {
    static let shared = Database()
    static let subscriptionsDidChange = Notification.Name("ToastMonitorSubscriptionsDidChange")
    static let didResetState = Notification.Name("ToastMonitorDatabaseDidResetState")

    private var db: OpaquePointer?
    /// Recursive so inTransaction bodies can call locked writers directly.
    private let lock = NSRecursiveLock()
    /// Any failed write inside the current transaction aborts the whole ingest.
    /// Duplicate conflicts are intentionally ignored by the turns UPSERT,
    /// but prepare/step/ALTER/commit errors must never be silently committed.
    private var transactionWriteError = false
    private var startupHadError = false
    /// Why the store cannot be used, after an open. An empty database is not
    /// a problem; this is what keeps a broken one from looking like a fresh install.
    enum OpenProblem: Equatable, Sendable {
        case damaged(String)
        case readOnly(String)
    }
    private let stateLock = NSLock()
    private var _openProblem: OpenProblem?
    private(set) var openProblem: OpenProblem? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _openProblem }
        set { stateLock.lock(); defer { stateLock.unlock() }; _openProblem = newValue }
    }
    private var _isOpen = false
    private var _cacheScopeID: UInt64 = 0
    /// Monotonically incremented on open, close, clear, and restore so
    /// in-memory parser caches scoped by Database identity never leak across DB switches.
    var cacheScopeID: UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }; return _cacheScopeID
    }
    private struct SettingCacheChange {
        let value: String?
    }
    private var pendingSettingsCache: [String: SettingCacheChange]?
    /// Balance-series updates made inside `inTransaction`, applied only after COMMIT.
    private var pendingSeriesOps: [() -> Void]?
    typealias ScanState = (size: Int64, mtime: Int64, identity: Int64, context: String?)
    private var scanStatesCache: [String: ScanState]?
    private var _dbPath: String = ""
    private(set) var dbPath: String {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _dbPath }
        set { stateLock.lock(); defer { stateLock.unlock() }; _dbPath = newValue }
    }
    /// In-memory mirror of the `settings` key/value table. A UI-thread read
    /// (a Toggle's Binding.get evaluated every body pass, a stale check on
    /// window resign, an onAppear batch) would otherwise acquire `lock` and
    /// run a SQLite query — contending with whatever long write (a collector
    /// scan, a repair) currently holds that lock. Reads go through this cache
    /// instead and never touch `lock` or SQLite. Populated once per open()/
    /// restore() (see loadSettingsCache, called from openLocked); every write
    /// through setSetting keeps it in sync. bumpDataVersion and the
    /// dataVersionKey()/diagnosticsSummary() readers intentionally bypass this
    /// cache — they touch `data_version`/key names directly via SQL and are
    /// never read back through `setting()`.
    private let settingsCache = SettingsCacheStore()
    /// Balance charts read these without taking `lock`, so a popover refresh
    /// does not wait on a collector write. Writers update the series while
    /// they already hold `lock`, then take `seriesLock`. Readers take only
    /// `seriesLock`.
    private let seriesLock = NSLock()
    private var orCreditSeries: [(ts: Int64, value: Double)] = []
    private var deepSeekSeries: [String: [(ts: Int64, value: Double)]] = [:]

    private init() {}

    /// Opens (creating if needed) the store under Application Support.
    func open() {
        lock.lock(); defer { lock.unlock() }
        guard db == nil else { return }

        // Hermetic screenshot/benchmark hooks can point the singleton at a
        // throwaway store without reading or mutating the user's real data.
        if let override = ProcessInfo.processInfo.environment["TM_DATABASE_PATH"],
           !override.isEmpty {
            openLocked(override)
            return
        }
        let fm = FileManager.default
        guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            let message = "Could not locate the Application Support directory."
            NSLog("[ToastMonitor] DB open failed: %@", message)
            openProblem = .damaged(message)
            return
        }
        let dir = base.appendingPathComponent("ToastMonitor", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        openLocked(dir.appendingPathComponent("toastmonitor.db").path)
    }

    /// Opens at an explicit path — tests use a temp file, never the real store.
    func openAt(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        guard db == nil else { return }
        openLocked(path)
    }

    /// Opens the store on a background queue, then invokes `completion` on
    /// the main queue. Interactive launch uses this so migrations and a
    /// rollup rebuild do not freeze the menu bar. CLI flags and screenshot
    /// hooks keep the synchronous `open()` / `openAt(_:)`. Idempotent: a
    /// second call while already open still delivers `completion` on main.
    func openInBackground(
        path: String? = nil,
        queue: DispatchQueue = DispatchQueue.global(qos: .userInitiated),
        isCancelled: @escaping @Sendable () -> Bool = { false },
        completion: @escaping @MainActor @Sendable () -> Void
    ) {
        queue.async { [self] in
            if let path, !path.isEmpty {
                self.openAt(path)
            } else {
                self.open()
            }
            Task { @MainActor in
                guard !isCancelled() else { return }
                completion()
            }
        }
    }

    /// True once a handle is open. Writers already no-op when this is false;
    /// collectors that can run before the interactive launch finishes should
    /// call `open()` first, which waits if a background open holds the lock.
    var isOpen: Bool {
        stateLock.lock(); defer { stateLock.unlock() }; return _isOpen
    }

    var isReadableOpen: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        guard _isOpen else { return false }
        if case .damaged? = _openProblem { return false }
        return true
    }

    var isHealthyOpen: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _isOpen && _openProblem == nil
    }

    /// Test helper: isolated instance on a throwaway path.
    static func testInstance(path: String) -> Database {
        let d = Database()
        d.openAt(path)
        return d
    }

    /// Closes the underlying SQLite handle. Safe to call more than once:
    /// after the first close the handle is nil and later calls are no-ops.
    /// Tests call this in teardown so temp db/-wal/-shm files can be removed.
    private var lastBackfillAttempt: Int64 = 0
    private var lastPruneAttempt: Int64 = 0
    private var lastVacuumAttempt: Int64 = 0

    func close() {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return }
        // close_v2 returns immediately and finishes the close once any
        // leftover statements are finalized, instead of failing with
        // SQLITE_BUSY and leaving a live handle after we drop our pointer.
        sqlite3_close_v2(db)
        self.db = nil
        stateLock.lock()
        _isOpen = false
        _cacheScopeID &+= 1
        stateLock.unlock()
        totalsCache = nil
        scanStatesCache = nil
        pendingSettingsCache = nil
        pendingSeriesOps = nil
        lastBackfillAttempt = 0
        lastPruneAttempt = 0
        lastVacuumAttempt = 0
        settingsCache.load([])
        seriesLock.lock()
        orCreditSeries = []
        deepSeekSeries = [:]
        seriesLock.unlock()
    }

    private func openLocked(_ path: String, verifyRollup: Bool = false) {
        startupHadError = false
        scanStatesCache = nil
        totalsCache = nil
        pendingSettingsCache = nil
        pendingSeriesOps = nil
        lastBackfillAttempt = 0
        lastPruneAttempt = 0
        lastVacuumAttempt = 0
        let fm = FileManager.default
        let dir = (path as NSString).deletingLastPathComponent
        // Create with the private mode up front (attributesForDirectory) so
        // there is no window where the dir/file is world-readable.
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        // Usage metadata can reveal project names; keep the store private to
        // the current user even when the directory pre-existed.
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        dbPath = path

        var handle: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open the file"
            NSLog("[ToastMonitor] DB open failed: %@", message)
            openProblem = .damaged(message)
            if let handle { sqlite3_close(handle) }
            return
        }
        db = handle
        stateLock.lock()
        _isOpen = true
        _cacheScopeID &+= 1
        stateLock.unlock()
        sqlite3_busy_timeout(db, 3000) // WAL writers don't block, but reads
                                       // during a long migration would fail
                                       // fast without this; wait up to 3s.
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dbPath)
        let onDiskVersion = userVersion()
        if onDiskVersion > Self.schemaVersion {
            let message = "Database schema v\(onDiskVersion) is newer than supported schema v\(Self.schemaVersion)."
            NSLog("[ToastMonitor] %@", message)
            startupHadError = true
            openProblem = .damaged(message)
            return
        }
        if sqlite3_db_readonly(db, "main") == 1 {
            loadSettingsCache()
            reloadBalanceSeries()
            openProblem = .readOnly("The database file is read-only.")
            return
        }
        exec("PRAGMA journal_mode=WAL;")
        exec("PRAGMA synchronous=NORMAL;")
        exec("PRAGMA foreign_keys=ON;")
        migrate()
        ensureBaseTables()
        migrateDropLegacyTurnsUnique()
        ensurePostMigrationIndexes()
        loadSettingsCache()
        reloadBalanceSeries()
        // OpenCode upstream stored `model` as a JSON object
        // ({"id":...,"providerID":...}) in some versions; normalize any
        // already-imported rows once (idempotent, no-op afterwards).
        // Gated by a one-time flag: the UPDATE scans the whole sessions +
        // turns tables, which stalls startup on large stores if run on every
        // launch.
        if setting("model_json_normalized") != "1" {
            let normalized = execChecked("""
            UPDATE sessions SET model = json_extract(model, '$.id')
            WHERE model IS NOT NULL AND model LIKE '{%' AND json_valid(model) = 1;
            UPDATE turns SET model = json_extract(model, '$.id')
            WHERE model IS NOT NULL AND model LIKE '{%' AND json_valid(model) = 1;
            """)
            if normalized {
                setSetting("model_json_normalized", "1")
            }
        }
        if setting("sessions_updated_repaired_v1") != "1" {
            let repaired = execChecked("""
            UPDATE sessions SET updated = created
            WHERE updated = 0 AND created > 0;
            """)
            if repaired {
                _ = setSetting("sessions_updated_repaired_v1", "1")
            }
        }
        // Relabel before ensureRollup so a one-time rebuild picks up the
        // new cost_quality groups instead of firing per-row triggers.
        _ = relabelOmpProviderCostsLocked()
        // Last: every migration above may rebuild or rewrite `turns`, and a
        // restored file may carry a stale rollup. Install, then verify.
        ensureRollup(forceVerify: verifyRollup)
        openProblem = usabilityProblem()
    }

    /// Reads the schema and takes the write lock, without changing anything.
    private func usabilityProblem() -> OpenProblem? {
        guard let db else { return .damaged("Could not open the file") }
        var stmt: OpaquePointer?
        let readable = sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM sqlite_master;", -1, &stmt, nil) == SQLITE_OK
            && sqlite3_step(stmt) == SQLITE_ROW
        let readError = String(cString: sqlite3_errmsg(db))
        sqlite3_finalize(stmt)
        guard readable else { return .damaged(readError) }
        if sqlite3_db_readonly(db, "main") == 1 { return .readOnly("The database file is read-only.") }
        if startupHadError {
            return .damaged("Database initialization or migration failed.")
        }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            let code = sqlite3_errcode(db)
            let message = String(cString: sqlite3_errmsg(db))
            // Another writer holding the lock is ordinary, not a broken store.
            if code == SQLITE_BUSY || code == SQLITE_LOCKED { return nil }
            return code == SQLITE_READONLY ? .readOnly(message) : .damaged(message)
        }
        sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
        return nil
    }

    /// Recovery from a store that cannot be opened: validates `source` first in
    /// staging, moves the damaged files aside cleanly (restoring them if copy fails),
    /// then opens `source` in its place or starts empty.
    func replaceUnusableStore(with source: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        let targetDir = URL(fileURLWithPath: dbPath).deletingLastPathComponent()
        let workspace = fm.temporaryDirectory.appendingPathComponent("tm-recover-\(UUID().uuidString)")
        do {
            try fm.createDirectory(at: workspace, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        } catch { return false }
        defer { try? fm.removeItem(at: workspace) }

        var stagedSourcePath: String?
        if let source {
            let localStage = targetDir.appendingPathComponent(".tm-recover-\(UUID().uuidString).db").path
            guard Self.copySQLite(from: source, to: localStage) else {
                NSLog("[ToastMonitor] recovery candidate copy failed")
                return false
            }
            let probe = Database()
            probe.openAt(localStage)
            let reference = Database.testInstance(path: workspace.appendingPathComponent("reference.db").path)
            let usable = probe.openProblem == nil && probe.isUsable(comparedTo: reference)
            reference.close()
            probe.close()
            guard usable else {
                for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: localStage + suffix) }
                NSLog("[ToastMonitor] recovery candidate failed schema/integrity validation")
                return false
            }
            for suffix in ["-wal", "-shm"] { try? fm.removeItem(atPath: localStage + suffix) }
            stagedSourcePath = localStage
        }

        close()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date()) + "-" + String(UUID().uuidString.prefix(8))
        var movedBackups: [(original: String, damaged: String)] = []
        do {
            for suffix in ["", "-wal", "-shm"] where fm.fileExists(atPath: dbPath + suffix) {
                let damaged = "\(dbPath).damaged-\(stamp)\(suffix)"
                try fm.moveItem(atPath: dbPath + suffix, toPath: damaged)
                movedBackups.append((dbPath + suffix, damaged))
            }
            if let stagedSourcePath {
                try fm.moveItem(atPath: stagedSourcePath, toPath: dbPath)
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dbPath)
            }
        } catch {
            if let stagedSourcePath {
                for suffix in ["", "-wal", "-shm"] { try? fm.removeItem(atPath: stagedSourcePath + suffix) }
            }
            for pair in movedBackups {
                if !fm.fileExists(atPath: pair.original) {
                    try? fm.moveItem(atPath: pair.damaged, toPath: pair.original)
                }
            }
            openLocked(dbPath)
            NSLog("[ToastMonitor] store replacement failed: %@", error.localizedDescription)
            return false
        }
        openLocked(dbPath, verifyRollup: true)
        bumpDataVersion()
        return openProblem == nil
    }
    /// Older stores can report user_version=1 while missing tables that were
    /// created by the original bootstrap. Recreate absent tables before
    /// column migrations so startup never leaves a half-usable database.
    private func ensureBaseTables() {
        guard db != nil else { return }
        guard execChecked("""
        CREATE TABLE IF NOT EXISTS turns (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          tool TEXT NOT NULL,
          session_id TEXT NOT NULL,
          project TEXT,
          model TEXT,
          ts INTEGER NOT NULL,
          input_tokens INTEGER NOT NULL DEFAULT 0,
          output_tokens INTEGER NOT NULL DEFAULT 0,
          reasoning_tokens INTEGER NOT NULL DEFAULT 0,
          cache_read INTEGER NOT NULL DEFAULT 0,
          cache_write INTEGER NOT NULL DEFAULT 0,
          cache_write_1h INTEGER,
          cost REAL NOT NULL DEFAULT 0,
          provider TEXT,
          source_instance TEXT NOT NULL DEFAULT 'local',
          pricing_version TEXT,
          event_id TEXT,
          cost_quality TEXT NOT NULL DEFAULT 'estimated'
        );
        CREATE TABLE IF NOT EXISTS sessions (
          tool TEXT NOT NULL,
          session_id TEXT NOT NULL,
          title TEXT,
          project TEXT,
          model TEXT,
          created INTEGER NOT NULL DEFAULT 0,
          updated INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY(tool, session_id)
        );
        CREATE TABLE IF NOT EXISTS scan_state (
          source TEXT PRIMARY KEY,
          size INTEGER NOT NULL DEFAULT 0,
          mtime INTEGER NOT NULL DEFAULT 0,
          identity INTEGER NOT NULL DEFAULT 0,
          context TEXT,
          last_scan INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS session_totals (
          tool TEXT NOT NULL,
          session_id TEXT NOT NULL,
          input INTEGER NOT NULL DEFAULT 0,
          output INTEGER NOT NULL DEFAULT 0,
          reasoning INTEGER NOT NULL DEFAULT 0,
          cache_read INTEGER NOT NULL DEFAULT 0,
          cache_write INTEGER NOT NULL DEFAULT 0,
          cost REAL NOT NULL DEFAULT 0,
          updated INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY(tool, session_id)
        );
        CREATE TABLE IF NOT EXISTS openrouter_snapshots (
          ts INTEGER PRIMARY KEY,
          usage REAL NOT NULL DEFAULT 0,
          usage_daily REAL NOT NULL DEFAULT 0,
          usage_weekly REAL NOT NULL DEFAULT 0,
          usage_monthly REAL NOT NULL DEFAULT 0,
          limit_amount REAL,
          limit_remaining REAL,
          limit_reset TEXT,
          is_free_tier INTEGER NOT NULL DEFAULT 0,
          credits_total REAL,
          credits_usage REAL,
          account_usage REAL,
          account_balance REAL,
          is_management_key INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS opencodego_snapshots (
          ts INTEGER PRIMARY KEY,
          rolling_pct REAL,
          rolling_reset INTEGER,
          weekly_pct REAL,
          weekly_reset INTEGER,
          monthly_pct REAL,
          monthly_reset INTEGER
        );
        CREATE TABLE IF NOT EXISTS subscriptions (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          plan TEXT NOT NULL DEFAULT '',
          start_date INTEGER NOT NULL DEFAULT 0,
          end_date INTEGER NOT NULL DEFAULT 0,
          cycle TEXT NOT NULL DEFAULT 'monthly',
          price REAL NOT NULL DEFAULT 0,
          currency TEXT NOT NULL DEFAULT 'USD'
        );
        CREATE TABLE IF NOT EXISTS settings (
          k TEXT PRIMARY KEY,
          v TEXT
        );
        CREATE TABLE IF NOT EXISTS claude_quota_samples (
          ts INTEGER PRIMARY KEY,
          weekly_pct INTEGER NOT NULL,
          weekly_reset INTEGER,
          five_hour_pct INTEGER,
          five_hour_reset INTEGER
        );
        CREATE TABLE IF NOT EXISTS perf_samples (
          tool TEXT NOT NULL,
          key TEXT NOT NULL,
          model TEXT,
          request_ms INTEGER,
          first_ms INTEGER,
          last_ms INTEGER,
          output_tokens INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY (tool, key)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS perf_cursors (
          source TEXT PRIMARY KEY,
          size INTEGER NOT NULL,
          identity INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS deepseek_balance_samples (
          ts INTEGER NOT NULL,
          currency TEXT NOT NULL,
          amount REAL NOT NULL,
          PRIMARY KEY (ts, currency)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS quota_samples (
          source TEXT NOT NULL,
          window_key TEXT NOT NULL,
          ts INTEGER NOT NULL,
          used_pct REAL NOT NULL,
          reset_at INTEGER,
          window_seconds INTEGER,
          PRIMARY KEY (source, window_key, ts)
        ) WITHOUT ROWID;
        """) else {
            NSLog("[ToastMonitor] base table bootstrap failed")
            return
        }
    }

    private func ensurePostMigrationIndexes() {
        exec("""
        CREATE INDEX IF NOT EXISTS idx_turns_ts ON turns(ts);
        CREATE INDEX IF NOT EXISTS idx_turns_tool ON turns(tool, ts);
        CREATE INDEX IF NOT EXISTS idx_turns_session ON turns(tool, session_id);
        CREATE INDEX IF NOT EXISTS idx_turns_source ON turns(tool, source_instance, ts);
        CREATE INDEX IF NOT EXISTS idx_turns_backfill ON turns(id) WHERE cost = 0 AND tool != 'hermes' AND model IS NOT NULL AND model != '';
        CREATE INDEX IF NOT EXISTS idx_turns_unversioned ON turns(id) WHERE pricing_version IS NULL AND cost_quality = 'estimated' AND tool != 'hermes';
        CREATE INDEX IF NOT EXISTS idx_sessions_updated ON sessions(tool, updated);
        CREATE INDEX IF NOT EXISTS idx_perf_first ON perf_samples(first_ms) WHERE first_ms IS NOT NULL;
        CREATE INDEX IF NOT EXISTS idx_perf_incomplete ON perf_samples(request_ms) WHERE first_ms IS NULL;
        """)
    }


    /// Rebuilds `turns` without the legacy compound UNIQUE constraint
    /// when SQLite's autoindex for it is still present. Data is preserved;
    /// the event_id index becomes the sole dedupe authority.
    private func migrateDropLegacyTurnsUnique() {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            startupHadError = true
            return
        }
        // Databases created by versions before event_id/cost_quality existed
        // need the columns added before the table rebuild can copy rows.
        for (name, decl) in [("event_id", "TEXT"),
                             ("cost_quality", "TEXT NOT NULL DEFAULT 'estimated'"),
                             ("cache_read", "INTEGER NOT NULL DEFAULT 0"),
                             ("cache_write", "INTEGER NOT NULL DEFAULT 0"),
                             ("reasoning_tokens", "INTEGER NOT NULL DEFAULT 0"),
                             ("provider", "TEXT"),
                             ("source_instance", "TEXT NOT NULL DEFAULT 'local'"),
                             ("pricing_version", "TEXT"),
                             ("cache_write_1h", "INTEGER")] {
            var colStmt: OpaquePointer?
            let check = "SELECT COUNT(*) FROM pragma_table_info('turns') WHERE name='\(name)';"
            guard sqlite3_prepare_v2(db, check, -1, &colStmt, nil) == SQLITE_OK else {
                rollbackOrPoison()
                startupHadError = true
                return
            }
            var exists = false
            if sqlite3_step(colStmt) == SQLITE_ROW { exists = sqlite3_column_int(colStmt, 0) > 0 }
            sqlite3_finalize(colStmt)
            if !exists && !execChecked("ALTER TABLE turns ADD COLUMN \(name) \(decl);") {
                rollbackOrPoison()
                startupHadError = true
                return
            }
        }
        var stmt: OpaquePointer?
        var n = 0
        if sqlite3_prepare_v2(db, "SELECT n FROM _tm_detect LIMIT 1;", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW { n = Int(sqlite3_column_int64(stmt, 0)) }
            sqlite3_finalize(stmt)
        } else {
            // The temporary detector only exists for the connection that ran
            // the migration. Older databases may have been created before it
            // existed, so inspect the durable schema as a fallback.
            if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='sqlite_autoindex_turns_1';", -1, &stmt, nil) == SQLITE_OK {
                if sqlite3_step(stmt) == SQLITE_ROW { n = Int(sqlite3_column_int64(stmt, 0)) }
                sqlite3_finalize(stmt)
            }
        }

        // Fresh installs (and already-migrated DBs) have the event_id column:
        // just make sure the dedupe index exists.
        if n == 0 {
            // A buggy pre-release may already contain duplicate event IDs.
            // Keep every row and make the later row's identity deterministic
            // before creating the unique index.
            let repairDuplicates = """
            UPDATE turns SET event_id = event_id || ':dedup:' || id
            WHERE event_id IS NOT NULL AND EXISTS (
              SELECT 1 FROM turns t2
              WHERE t2.tool = turns.tool AND t2.event_id = turns.event_id AND t2.id < turns.id
            );
            """
            if !execChecked(repairDuplicates)
                || !execChecked("CREATE UNIQUE INDEX IF NOT EXISTS idx_turns_event ON turns(tool, event_id) WHERE event_id IS NOT NULL;") {
                rollbackOrPoison()
                startupHadError = true
            } else if sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK {
                rollbackOrPoison()
                startupHadError = true
            }
            return
        }

        let statements = [
            "ALTER TABLE turns RENAME TO turns_legacy;",
            """
            CREATE TABLE turns (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              tool TEXT NOT NULL,
              session_id TEXT NOT NULL,
              project TEXT,
              model TEXT,
              ts INTEGER NOT NULL,
              input_tokens INTEGER NOT NULL DEFAULT 0,
              output_tokens INTEGER NOT NULL DEFAULT 0,
              reasoning_tokens INTEGER NOT NULL DEFAULT 0,
              cache_read INTEGER NOT NULL DEFAULT 0,
              cache_write INTEGER NOT NULL DEFAULT 0,
              cache_write_1h INTEGER,
              cost REAL NOT NULL DEFAULT 0,
              provider TEXT,
              source_instance TEXT NOT NULL DEFAULT 'local',
              pricing_version TEXT,
              event_id TEXT,
              cost_quality TEXT NOT NULL DEFAULT 'estimated'
            );
            """,
            """
            INSERT INTO turns (id, tool, session_id, project, model, ts, input_tokens, output_tokens, reasoning_tokens, cache_read, cache_write, cache_write_1h, cost, provider, source_instance, pricing_version, event_id, cost_quality)
              SELECT id, tool, session_id, project, model, ts, input_tokens, output_tokens, reasoning_tokens, cache_read, cache_write, cache_write_1h, cost, provider, source_instance, pricing_version, event_id, cost_quality FROM turns_legacy;
            """,
            """
            UPDATE turns SET
              event_id = 'legacy-derived:' || tool || ':' || session_id || ':' || ts || ':' || input_tokens || ':' || output_tokens || ':' || id,
              cost_quality = CASE WHEN tool='hermes' THEN 'unknown' ELSE COALESCE(NULLIF(cost_quality, ''), 'estimated') END
              WHERE event_id IS NULL;
            """,
            """
            UPDATE turns SET event_id = event_id || ':dedup:' || id
            WHERE event_id IS NOT NULL AND EXISTS (
              SELECT 1 FROM turns t2
              WHERE t2.tool = turns.tool AND t2.event_id = turns.event_id AND t2.id < turns.id
            );
            """,
            "DROP TABLE turns_legacy;",
            "CREATE INDEX IF NOT EXISTS idx_turns_ts ON turns(ts);",
            "CREATE INDEX IF NOT EXISTS idx_turns_tool ON turns(tool, ts);",
            // The legacy rebuild drops the fresh-install idx_turns_session
            // with turns_legacy; recreate it or session lookups go full-scan.
            "CREATE INDEX IF NOT EXISTS idx_turns_session ON turns(tool, session_id);",
            "CREATE UNIQUE INDEX IF NOT EXISTS idx_turns_event ON turns(tool, event_id) WHERE event_id IS NOT NULL;",
            "CREATE INDEX IF NOT EXISTS idx_turns_backfill ON turns(id) WHERE cost = 0 AND tool != 'hermes' AND model IS NOT NULL AND model != '';",
            "CREATE INDEX IF NOT EXISTS idx_turns_unversioned ON turns(id) WHERE pricing_version IS NULL AND cost_quality = 'estimated' AND tool != 'hermes';",
            "CREATE INDEX IF NOT EXISTS idx_turns_source ON turns(tool, source_instance, ts);",
            "CREATE INDEX IF NOT EXISTS idx_sessions_updated ON sessions(tool, updated);"
        ]
        for sql in statements {
            var err: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
                let msg = err.map { String(cString: $0) } ?? "unknown"
                NSLog("[ToastMonitor] turns rebuild step failed: %@ (rolling back)", msg)
                if let err { sqlite3_free(err) }
                rollbackOrPoison()
                startupHadError = true
                return
            }
        }
        if sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK {
            rollbackOrPoison()
            startupHadError = true
            return
        }
        NSLog("[ToastMonitor] turns table rebuilt without legacy UNIQUE")
    }

    private func migrate() {
        // Versioned migrations: schema version tracked in
        // PRAGMA user_version; each version runs once, in order.
        // Captured before any step runs. A fresh file is 0; an upgrade is
        // whatever the last shipped schema wrote. `previousVersion` below is
        // read again after v1 and is 1 for both.
        let versionAtOpen = userVersion()
        let current = versionAtOpen
        if current < 1 {
            guard let db else { return }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
                startupHadError = true
                return
            }
            let ok = execChecked("""
            CREATE TABLE IF NOT EXISTS turns (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          tool TEXT NOT NULL,
          session_id TEXT NOT NULL,
          project TEXT,
          model TEXT,
          ts INTEGER NOT NULL,
          input_tokens INTEGER NOT NULL DEFAULT 0,
          output_tokens INTEGER NOT NULL DEFAULT 0,
          reasoning_tokens INTEGER NOT NULL DEFAULT 0,
          cache_read INTEGER NOT NULL DEFAULT 0,
          cache_write INTEGER NOT NULL DEFAULT 0,
          cache_write_1h INTEGER,
          cost REAL NOT NULL DEFAULT 0,
          provider TEXT,
          source_instance TEXT NOT NULL DEFAULT 'local',
          pricing_version TEXT,
          event_id TEXT,
          cost_quality TEXT NOT NULL DEFAULT 'estimated'
        );
        CREATE INDEX IF NOT EXISTS idx_turns_ts ON turns(ts);
        CREATE INDEX IF NOT EXISTS idx_turns_tool ON turns(tool, ts);
        CREATE INDEX IF NOT EXISTS idx_turns_session ON turns(tool, session_id);
        -- Partial index for the cost backfill scan: only rows that still
        -- need pricing, so the 60s backfill never full-scans the table.
        CREATE INDEX IF NOT EXISTS idx_turns_backfill
          ON turns(id) WHERE cost = 0 AND tool != 'hermes'
                       AND model IS NOT NULL AND model != '';

        CREATE TABLE IF NOT EXISTS sessions (
          tool TEXT NOT NULL,
          session_id TEXT NOT NULL,
          title TEXT,
          project TEXT,
          model TEXT,
          created INTEGER NOT NULL DEFAULT 0,
          updated INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY(tool, session_id)
        );
        -- Recent-session ordering: sessions() sorts by updated DESC.
        -- Created after the sessions table (the earlier position referenced
        -- a table that may not exist yet on fresh installs).
        CREATE INDEX IF NOT EXISTS idx_sessions_updated ON sessions(tool, updated);

        CREATE TABLE IF NOT EXISTS scan_state (
          source TEXT PRIMARY KEY,
          size INTEGER NOT NULL DEFAULT 0,
          mtime INTEGER NOT NULL DEFAULT 0,
          identity INTEGER NOT NULL DEFAULT 0,
          context TEXT,
          last_scan INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS session_totals (
          tool TEXT NOT NULL,
          session_id TEXT NOT NULL,
          input INTEGER NOT NULL DEFAULT 0,
          output INTEGER NOT NULL DEFAULT 0,
          cache_read INTEGER NOT NULL DEFAULT 0,
          cache_write INTEGER NOT NULL DEFAULT 0,
          cost REAL NOT NULL DEFAULT 0,
          updated INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY(tool, session_id)
        );

        CREATE TABLE IF NOT EXISTS openrouter_snapshots (
          ts INTEGER PRIMARY KEY,
          usage REAL NOT NULL DEFAULT 0,
          usage_daily REAL NOT NULL DEFAULT 0,
          usage_weekly REAL NOT NULL DEFAULT 0,
          usage_monthly REAL NOT NULL DEFAULT 0,
          limit_amount REAL,
          limit_remaining REAL,
          limit_reset TEXT,
          is_free_tier INTEGER NOT NULL DEFAULT 0,
          credits_total REAL,
          credits_usage REAL,
          account_usage REAL,
          account_balance REAL,
          is_management_key INTEGER NOT NULL DEFAULT 0
        );

        CREATE TABLE IF NOT EXISTS opencodego_snapshots (
          ts INTEGER PRIMARY KEY,
          rolling_pct REAL,
          rolling_reset INTEGER,
          weekly_pct REAL,
          weekly_reset INTEGER,
          monthly_pct REAL,
          monthly_reset INTEGER
        );

        CREATE TABLE IF NOT EXISTS subscriptions (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          plan TEXT NOT NULL DEFAULT '',
          start_date INTEGER NOT NULL DEFAULT 0,
          end_date INTEGER NOT NULL DEFAULT 0,
          cycle TEXT NOT NULL DEFAULT 'monthly',
          price REAL NOT NULL DEFAULT 0,
          currency TEXT NOT NULL DEFAULT 'USD'
        );

        -- Rebuild id=0 rows with real auto-increment ids.
        INSERT INTO subscriptions (name, plan, start_date, cycle, price, currency)
        SELECT name, plan, start_date, cycle, price, currency FROM subscriptions WHERE id=0;
        DELETE FROM subscriptions WHERE id=0;

        -- The event_id unique index is created AFTER the legacy table
        -- rebuild (see migrateDropLegacyTurnsUnique) — on legacy schemas the
        -- column does not exist yet and index creation would abort the batch.

        -- The legacy table-level UNIQUE(tool, session_id, ts,
        -- input, output) must go — it still swallows distinct events that
        -- share the same second and token counts. Rebuild the table without it.
        -- (Detected by the presence of SQLite's autoindex for that constraint.)
        CREATE TEMP TABLE IF NOT EXISTS _tm_detect (n INTEGER);
        DELETE FROM _tm_detect;
        INSERT INTO _tm_detect SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='sqlite_autoindex_turns_1';
        -- The actual rebuild runs below in Swift (conditional, in a transaction).

        CREATE TABLE IF NOT EXISTS settings (
          k TEXT PRIMARY KEY,
          v TEXT
        );
        """) && setUserVersion(1)
            if ok {
                if sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK {
                    rollbackOrPoison()
                    startupHadError = true
                    return
                }
            } else {
                rollbackOrPoison()
                startupHadError = true
                return
            }
        }
        // Old stores can lack tables the steps below alter, and a failed step
        // now stops the run, so recreate them first.
        ensureBaseTables()
        var currentVersion = userVersion()
        if currentVersion < 3 {
            guard let db else { return }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
                startupHadError = true
                return
            }
            transactionWriteError = false
            ensureColumn("reasoning_tokens", "INTEGER NOT NULL DEFAULT 0", table: "turns")
            ensureColumn("provider", "TEXT", table: "turns")
            ensureColumn("source_instance", "TEXT NOT NULL DEFAULT 'local'", table: "turns")
            ensureColumn("pricing_version", "TEXT", table: "turns")
            ensureColumn("context", "TEXT", table: "scan_state")
            ensureColumn("identity", "INTEGER NOT NULL DEFAULT 0", table: "scan_state")
            ensureColumn("end_date", "INTEGER NOT NULL DEFAULT 0", table: "subscriptions")
            ensureColumn("reasoning", "INTEGER NOT NULL DEFAULT 0", table: "session_totals")
            let ok = !transactionWriteError
                && execChecked("CREATE INDEX IF NOT EXISTS idx_turns_source ON turns(tool, source_instance, ts);")
                && setUserVersion(3)
            if ok && sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK {
                transactionWriteError = false
                currentVersion = 3
            } else {
                rollbackOrPoison()
                setUserVersion(currentVersion)
                transactionWriteError = false
                startupHadError = true
                return
            }
        }
        // v4: openrouter_snapshots account columns, added here once rather
        // than probed on every snapshot insert.
        if currentVersion < 4 {
            guard let db else { return }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
                startupHadError = true
                return
            }
            transactionWriteError = false
            ensureColumn("credits_total", "REAL", table: "openrouter_snapshots")
            ensureColumn("credits_usage", "REAL", table: "openrouter_snapshots")
            ensureColumn("account_usage", "REAL", table: "openrouter_snapshots")
            ensureColumn("account_balance", "REAL", table: "openrouter_snapshots")
            ensureColumn("is_management_key", "INTEGER NOT NULL DEFAULT 0", table: "openrouter_snapshots")
            let ok = !transactionWriteError && setUserVersion(4)
            if ok && sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK {
                transactionWriteError = false
                currentVersion = 4
            } else {
                rollbackOrPoison()
                setUserVersion(currentVersion)
                transactionWriteError = false
                startupHadError = true
                return
            }
        }
        // v5: per-call timing (time to first token, output speed). Kept apart
        // from `turns` so its merge-by-request upserts never touch usage rows,
        // with its own cursors so a first run backfills existing transcripts.
        if currentVersion < 5 {
            guard let db else { return }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
                startupHadError = true
                return
            }
            let ok = execChecked("""
            CREATE TABLE IF NOT EXISTS perf_samples (
              tool TEXT NOT NULL,
              key TEXT NOT NULL,
              model TEXT,
              request_ms INTEGER,
              first_ms INTEGER,
              last_ms INTEGER,
              output_tokens INTEGER NOT NULL DEFAULT 0,
              PRIMARY KEY (tool, key)
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS idx_perf_first ON perf_samples(first_ms) WHERE first_ms IS NOT NULL;
            CREATE INDEX IF NOT EXISTS idx_perf_incomplete ON perf_samples(request_ms) WHERE first_ms IS NULL;
            CREATE TABLE IF NOT EXISTS perf_cursors (
              source TEXT PRIMARY KEY,
              size INTEGER NOT NULL,
              identity INTEGER NOT NULL DEFAULT 0
            );
            """) && setUserVersion(5)
            if ok && sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK {
                currentVersion = 5
            } else {
                rollbackOrPoison()
                setUserVersion(currentVersion)
                startupHadError = true
                return
            }
        }
        // v6: DeepSeek balance history. Its API has no spend history for
        // API-key logins, so the burn rate comes from how the balance falls.
        if currentVersion < 6 {
            guard let db else { return }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
                startupHadError = true
                return
            }
            let ok = execChecked("""
            CREATE TABLE IF NOT EXISTS deepseek_balance_samples (
              ts INTEGER NOT NULL,
              currency TEXT NOT NULL,
              amount REAL NOT NULL,
              PRIMARY KEY (ts, currency)
            ) WITHOUT ROWID;
            """) && setUserVersion(6)
            if ok && sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK {
                currentVersion = 6
            } else {
                rollbackOrPoison()
                setUserVersion(currentVersion)
                startupHadError = true
                return
            }
        }
        // v7 does not delete rows. The collector rebuilds only the sessions
        // whose logs are still on disk. `usage_recount_v7` stays pending
        // until that rescan runs. Codex and Grok quota were on for every
        // database that already existed; a fresh install leaves them unset.
        if currentVersion < 7 {
            guard let db else { return }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
                startupHadError = true
                return
            }
            var sql = """
            CREATE TABLE IF NOT EXISTS settings (
              k TEXT PRIMARY KEY,
              v TEXT
            );
            INSERT INTO settings (k, v) VALUES ('usage_recount_v7', 'pending')
            ON CONFLICT(k) DO UPDATE SET v=excluded.v;
            """
            if versionAtOpen > 0 {
                sql += """
                INSERT INTO settings (k, v) VALUES ('codex_quota_enabled', '1')
                ON CONFLICT(k) DO NOTHING;
                INSERT INTO settings (k, v) VALUES ('grok_quota_enabled', '1')
                ON CONFLICT(k) DO NOTHING;
                """
            }
            let ok = execChecked(sql) && setUserVersion(7)
            if ok && sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK {
                currentVersion = 7
            } else {
                rollbackOrPoison()
                setUserVersion(currentVersion)
                startupHadError = true
                return
            }
        }
        // v8: the one-hour share of Claude cache writes. NULL means not known
        // yet; `cache_split_replay` has the collector read logs still on disk
        // to fill it. Rows whose log is gone stay NULL and keep their cost.
        if currentVersion < 8 {
            guard let db else { return }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
                startupHadError = true
                return
            }
            transactionWriteError = false
            ensureColumn("cache_write_1h", "INTEGER", table: "turns")
            let ok = !transactionWriteError && execChecked("""
            INSERT INTO settings (k, v) VALUES ('cache_split_replay', 'pending')
            ON CONFLICT(k) DO UPDATE SET v=excluded.v;
            """) && setUserVersion(8)
            if ok && sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK {
                transactionWriteError = false
                currentVersion = 8
            } else {
                rollbackOrPoison()
                setUserVersion(currentVersion)
                transactionWriteError = false
                startupHadError = true
                return
            }
        }
    }

    /// The user_version the last migration step sets.
    static let schemaVersion: Int32 = 8

    private func userVersion() -> Int32 {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        var v: Int32 = 0
        if sqlite3_step(stmt) == SQLITE_ROW { v = sqlite3_column_int(stmt, 0) }
        sqlite3_finalize(stmt)
        return v
    }

    @discardableResult
    private func setUserVersion(_ v: Int32) -> Bool {
        guard let db else { return false }
        let sql = "PRAGMA user_version = \(v);"
        return sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    private func exec(_ sql: String) {
        _ = execChecked(sql)
    }

    @discardableResult
    private func execChecked(_ sql: String) -> Bool {
        guard let db else { return false }
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            startupHadError = true
            if let err { NSLog("[ToastMonitor] SQL error: %s", err); sqlite3_free(err) }
            return false
        }
        return true
    }

    private func markTransactionWriteFailure() {
        guard let db, sqlite3_get_autocommit(db) == 0 else { return }
        transactionWriteError = true
    }

    // MARK: - Scans

    /// Inserts turn rows. Duplicates are ignored (by event_id when present,
    /// otherwise by the legacy compound key). Transaction-aware: joins an
    /// outer `inTransaction` instead of committing independently.
    /// Returns false when the write failed (caller should roll back).
    @discardableResult
    func insertTurns(_ turns: [TurnRecord]) -> Bool {
        insertTurnsCounting(turns).ok
    }

    @discardableResult
    func insertTurnsCounting(_ turns: [TurnRecord], replay: Bool = false) -> (ok: Bool, changed: Int, changedByTool: [String: Int]) {
        lock.lock(); defer { lock.unlock() }
        guard !turns.isEmpty else { return (true, 0, [:]) }
        guard let db else { return (false, 0, [:]) }
        let inTx = sqlite3_get_autocommit(db) == 0
        if !inTx {
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return (false, 0, [:]) }
        }

        let columns = """
          tool, session_id, project, model, ts, input_tokens, output_tokens,
          reasoning_tokens, cache_read, cache_write, cost, provider,
          source_instance, pricing_version, event_id, cost_quality, cache_write_1h
        """
        let insertSQL = """
        INSERT INTO turns (\(columns)) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(tool, event_id) WHERE event_id IS NOT NULL DO UPDATE SET
          cache_write_1h = excluded.cache_write_1h,
          cost = CASE WHEN excluded.input_tokens = turns.input_tokens
                       AND excluded.output_tokens = turns.output_tokens
                       AND excluded.reasoning_tokens = turns.reasoning_tokens
                       AND excluded.cache_read = turns.cache_read
                       AND excluded.cache_write = turns.cache_write
                       AND COALESCE(excluded.model, '') = COALESCE(turns.model, '')
                      THEN excluded.cost ELSE turns.cost END,
          pricing_version = CASE WHEN excluded.input_tokens = turns.input_tokens
                                  AND excluded.output_tokens = turns.output_tokens
                                  AND excluded.reasoning_tokens = turns.reasoning_tokens
                                  AND excluded.cache_read = turns.cache_read
                                  AND excluded.cache_write = turns.cache_write
                                  AND COALESCE(excluded.model, '') = COALESCE(turns.model, '')
                                 THEN excluded.pricing_version ELSE NULL END,
          cost_quality = CASE WHEN excluded.input_tokens = turns.input_tokens
                               AND excluded.output_tokens = turns.output_tokens
                               AND excluded.reasoning_tokens = turns.reasoning_tokens
                               AND excluded.cache_read = turns.cache_read
                               AND excluded.cache_write = turns.cache_write
                               AND COALESCE(excluded.model, '') = COALESCE(turns.model, '')
                              THEN excluded.cost_quality ELSE turns.cost_quality END
        WHERE turns.cache_write_1h IS NULL AND excluded.cache_write_1h IS NOT NULL
        ON CONFLICT DO NOTHING;
        """
        // Partial unique index: (tool, event_id) WHERE event_id IS NOT NULL.
        let greaterSQL = """
        INSERT INTO turns (\(columns)) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(tool, event_id) WHERE event_id IS NOT NULL DO UPDATE SET
          cache_write_1h = COALESCE(MAX(turns.cache_write_1h, excluded.cache_write_1h),
                                    turns.cache_write_1h, excluded.cache_write_1h),
          input_tokens = MAX(turns.input_tokens, excluded.input_tokens),
          output_tokens = MAX(turns.output_tokens, excluded.output_tokens),
          reasoning_tokens = MAX(turns.reasoning_tokens, excluded.reasoning_tokens),
          cache_read = MAX(turns.cache_read, excluded.cache_read),
          cache_write = MAX(turns.cache_write, excluded.cache_write),
          ts = CASE WHEN (excluded.input_tokens + excluded.output_tokens + excluded.reasoning_tokens + excluded.cache_read + excluded.cache_write)
                         >= (turns.input_tokens + turns.output_tokens + turns.reasoning_tokens + turns.cache_read + turns.cache_write)
                    THEN excluded.ts ELSE turns.ts END,
          cost = CASE WHEN (excluded.input_tokens + excluded.output_tokens + excluded.reasoning_tokens + excluded.cache_read + excluded.cache_write)
                           >= (turns.input_tokens + turns.output_tokens + turns.reasoning_tokens + turns.cache_read + turns.cache_write)
                      THEN excluded.cost ELSE turns.cost END,
          model = CASE WHEN (excluded.input_tokens + excluded.output_tokens + excluded.reasoning_tokens + excluded.cache_read + excluded.cache_write)
                            >= (turns.input_tokens + turns.output_tokens + turns.reasoning_tokens + turns.cache_read + turns.cache_write)
                       THEN COALESCE(excluded.model, turns.model) ELSE COALESCE(turns.model, excluded.model) END,
          -- A mix of both snapshots has no stored cost to match it: clear the
          -- revision so the backfill reprices the merged tokens.
          pricing_version = CASE
            WHEN excluded.input_tokens >= turns.input_tokens AND excluded.output_tokens >= turns.output_tokens
             AND excluded.reasoning_tokens >= turns.reasoning_tokens AND excluded.cache_read >= turns.cache_read
             AND excluded.cache_write >= turns.cache_write
             AND (turns.cache_write_1h IS NULL OR COALESCE(excluded.cache_write_1h, -1) >= turns.cache_write_1h) THEN excluded.pricing_version
            WHEN turns.input_tokens >= excluded.input_tokens AND turns.output_tokens >= excluded.output_tokens
             AND turns.reasoning_tokens >= excluded.reasoning_tokens AND turns.cache_read >= excluded.cache_read
             AND turns.cache_write >= excluded.cache_write
             AND (excluded.cache_write_1h IS NULL OR COALESCE(turns.cache_write_1h, -1) >= excluded.cache_write_1h) THEN turns.pricing_version
            ELSE NULL END,
          cost_quality = CASE WHEN (excluded.input_tokens + excluded.output_tokens + excluded.reasoning_tokens + excluded.cache_read + excluded.cache_write)
                                   >= (turns.input_tokens + turns.output_tokens + turns.reasoning_tokens + turns.cache_read + turns.cache_write)
                              THEN excluded.cost_quality ELSE turns.cost_quality END
        WHERE excluded.input_tokens > turns.input_tokens
           OR excluded.output_tokens > turns.output_tokens
           OR excluded.reasoning_tokens > turns.reasoning_tokens
           OR excluded.cache_read > turns.cache_read
           OR excluded.cache_write > turns.cache_write
           OR (turns.cache_write_1h IS NULL AND excluded.cache_write_1h IS NOT NULL);
        """
        let replaceSQL = """
        INSERT INTO turns (\(columns)) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        ON CONFLICT(tool, event_id) WHERE event_id IS NOT NULL DO UPDATE SET
          session_id = excluded.session_id,
          project = COALESCE(excluded.project, turns.project),
          model = COALESCE(excluded.model, turns.model),
          ts = excluded.ts,
          input_tokens = excluded.input_tokens,
          output_tokens = excluded.output_tokens,
          reasoning_tokens = excluded.reasoning_tokens,
          cache_read = excluded.cache_read,
          cache_write = excluded.cache_write,
          cost = excluded.cost,
          provider = COALESCE(excluded.provider, turns.provider),
          pricing_version = excluded.pricing_version,
          cost_quality = excluded.cost_quality,
          cache_write_1h = COALESCE(excluded.cache_write_1h, turns.cache_write_1h)
        WHERE excluded.input_tokens != turns.input_tokens
           OR excluded.output_tokens != turns.output_tokens
           OR excluded.reasoning_tokens != turns.reasoning_tokens
           OR excluded.cache_read != turns.cache_read
           OR excluded.cache_write != turns.cache_write
           OR excluded.cost != turns.cost
           OR COALESCE(excluded.model, '') != COALESCE(turns.model, '')
           OR (turns.cache_write_1h IS NULL AND excluded.cache_write_1h IS NOT NULL)
           OR (excluded.cache_write_1h IS NOT NULL AND turns.cache_write_1h IS NOT NULL AND excluded.cache_write_1h != turns.cache_write_1h);
        """
        let removeDerivedSQL = """
        DELETE FROM turns
        WHERE tool=?
          AND event_id>='derived:' AND event_id<'derived;'
          AND event_id<>?
          AND session_id=? AND ts=? AND input_tokens=? AND output_tokens=?
          AND cache_read=? AND cache_write=? AND COALESCE(model, '')=?;
        """
        var insertStmt: OpaquePointer?
        var greaterStmt: OpaquePointer?
        var replaceStmt: OpaquePointer?
        var removeDerivedStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, insertSQL, -1, &insertStmt, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, greaterSQL, -1, &greaterStmt, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, replaceSQL, -1, &replaceStmt, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, removeDerivedSQL, -1, &removeDerivedStmt, nil) == SQLITE_OK else {
            sqlite3_finalize(insertStmt)
            sqlite3_finalize(greaterStmt)
            sqlite3_finalize(replaceStmt)
            sqlite3_finalize(removeDerivedStmt)
            if !inTx { rollbackOrPoison() }
            markTransactionWriteFailure()
            return (false, 0, [:])
        }

        func bind(_ stmt: OpaquePointer?, _ t: TurnRecord, _ eid: String) {
            sqlite3_bind_text(stmt, 1, (t.tool.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, (t.sessionID as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, (t.project as NSString?)?.utf8String ?? nil, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, (t.model as NSString?)?.utf8String ?? nil, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 5, t.ts)
            sqlite3_bind_int64(stmt, 6, t.inputTokens)
            sqlite3_bind_int64(stmt, 7, t.outputTokens)
            sqlite3_bind_int64(stmt, 8, t.reasoningTokens)
            sqlite3_bind_int64(stmt, 9, t.cacheRead)
            sqlite3_bind_int64(stmt, 10, t.cacheWrite)
            sqlite3_bind_double(stmt, 11, t.cost)
            sqlite3_bind_text(stmt, 12, (t.provider as NSString?)?.utf8String ?? nil, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 13, (t.sourceInstance as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 14, (t.pricingVersion as NSString?)?.utf8String ?? nil, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 15, (eid as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 16, (t.costQuality as NSString).utf8String, -1, SQLITE_TRANSIENT)
            if let write1h = t.cacheWrite1h { sqlite3_bind_int64(stmt, 17, write1h) } else { sqlite3_bind_null(stmt, 17) }
        }

        var ok = true
        var changedCount = 0
        var changedByTool: [String: Int] = [:]
        var anyExistingModified = false
        for t in turns {
            let eid = t.eventID ?? "derived:\(t.tool.rawValue):\(t.sessionID):\(t.ts):\(t.inputTokens):\(t.outputTokens):\(t.cacheRead):\(t.cacheWrite):\(t.model ?? "")"
            let stmt: OpaquePointer? = switch replay ? .replace : t.usageMerge {
            case .ignore: insertStmt
            case .keepGreater: greaterStmt
            case .replace: replaceStmt
            }
            bind(stmt, t, eid)
            if sqlite3_step(stmt) != SQLITE_DONE {
                ok = false
                markTransactionWriteFailure()
            } else {
                let c = Int(sqlite3_changes(db))
                if c > 0 {
                    changedCount += c
                    changedByTool[t.tool.rawValue, default: 0] += c
                    if replay || t.usageMerge != .ignore {
                        anyExistingModified = true
                    }
                }
            }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)

            if t.eventID != nil {
                sqlite3_bind_text(removeDerivedStmt, 1, (t.tool.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(removeDerivedStmt, 2, (eid as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(removeDerivedStmt, 3, (t.sessionID as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(removeDerivedStmt, 4, t.ts)
                sqlite3_bind_int64(removeDerivedStmt, 5, t.inputTokens)
                sqlite3_bind_int64(removeDerivedStmt, 6, t.outputTokens)
                sqlite3_bind_int64(removeDerivedStmt, 7, t.cacheRead)
                sqlite3_bind_int64(removeDerivedStmt, 8, t.cacheWrite)
                sqlite3_bind_text(removeDerivedStmt, 9, ((t.model ?? "") as NSString).utf8String, -1, SQLITE_TRANSIENT)
                if sqlite3_step(removeDerivedStmt) != SQLITE_DONE {
                    ok = false
                    markTransactionWriteFailure()
                } else if sqlite3_changes(db) > 0 {
                    anyExistingModified = true
                }
                sqlite3_reset(removeDerivedStmt)
                sqlite3_clear_bindings(removeDerivedStmt)
            }
        }
        sqlite3_finalize(insertStmt)
        sqlite3_finalize(greaterStmt)
        sqlite3_finalize(replaceStmt)
        sqlite3_finalize(removeDerivedStmt)
        if ok && anyExistingModified { bumpDataVersion() }
        if !inTx {
            if ok && sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK {
                return (true, changedCount, changedByTool)
            }
            rollbackOrPoison()
            return (false, 0, [:])
        }
        return (ok, ok ? changedCount : 0, ok ? changedByTool : [:])
    }

    /// Runs a body inside one transaction. When the body returns false the
    /// transaction is rolled back and no cursor/watermark may advance.
    /// Nested calls (body invoking inTransaction again) join the outer
    /// transaction instead of starting a second one.
    func inTransaction(_ body: () -> Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return false }
        let joined = sqlite3_get_autocommit(db) == 0
        if joined {
            // Already inside an outer transaction: participate, don't commit.
            let ok = body()
            if !ok { markTransactionWriteFailure() }
            return ok
        }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return false }
        transactionWriteError = false
        pendingSettingsCache = [:]
        pendingSeriesOps = []
        defer { pendingSeriesOps = nil }
        let ok = body()
        if ok && !transactionWriteError {
            if sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK {
                pendingSeriesOps?.forEach { $0() }
                for (key, change) in pendingSettingsCache ?? [:] {
                    settingsCache.set(key, change.value)
                }
                pendingSettingsCache = nil
                return true
            }
            pendingSettingsCache = nil
            totalsCache = nil
            scanStatesCache = nil
            NSLog("[ToastMonitor] ingestion COMMIT failed")
            if sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) != SQLITE_OK {
                // Both COMMIT and ROLLBACK failed (persistent I/O error): the
                // connection is stuck in an open transaction. Every later
                // inTransaction would silently JOIN it and lose its writes,
                // so poison the connection instead — subsequent operations
                // fail loudly until the next open().
                NSLog("[ToastMonitor] ROLLBACK failed too; poisoning connection")
                sqlite3_close_v2(db)
                self.db = nil
                stateLock.lock(); _isOpen = false; _cacheScopeID &+= 1; stateLock.unlock()
            }
        } else {
            pendingSettingsCache = nil
            totalsCache = nil
            scanStatesCache = nil
            NSLog("[ToastMonitor] ingestion transaction rolled back")
            if sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) != SQLITE_OK {
                NSLog("[ToastMonitor] ROLLBACK failed; poisoning connection")
                sqlite3_close_v2(db)
                self.db = nil
                stateLock.lock(); _isOpen = false; _cacheScopeID &+= 1; stateLock.unlock()
            }
        }
        return false
    }

    /// Rolls back the current transaction; if ROLLBACK itself fails the
    /// connection is stuck in an open transaction and every later write
    /// would silently join (and lose) it — poison the connection instead
    /// (close + nil), mirroring inTransaction's failure handling. Callers
    /// must hold the lock and be inside an open transaction.
    private func rollbackOrPoison() {
        totalsCache = nil
        scanStatesCache = nil
        guard let db else { return }
        if sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) != SQLITE_OK {
            NSLog("[ToastMonitor] ROLLBACK failed; poisoning connection")
            sqlite3_close_v2(db)
            self.db = nil
            stateLock.lock(); _isOpen = false; _cacheScopeID &+= 1; stateLock.unlock()
        }
    }

    @discardableResult
    func upsertSessions(_ sessions: [SessionInfo]) -> Bool {
        var changed = 0
        return upsertSessions(sessions, changed: &changed)
    }

    func upsertSessions(_ sessions: [SessionInfo], changed: inout Int) -> Bool {
        changed = 0
        lock.lock(); defer { lock.unlock() }
        guard !sessions.isEmpty else { return true }
        guard let db else { return false }
        let inTx = sqlite3_get_autocommit(db) == 0
        if !inTx {
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return false }
        }
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO sessions (tool, session_id, title, project, model, created, updated)
        VALUES (?,?,?,?,?,?,?)
        ON CONFLICT(tool, session_id) DO UPDATE SET
          title=COALESCE(NULLIF(excluded.title, ''), sessions.title),
          project=COALESCE(NULLIF(excluded.project, ''), sessions.project),
          model=COALESCE(NULLIF(excluded.model, ''), sessions.model),
          created=CASE
            WHEN sessions.created=0 THEN excluded.created
            WHEN excluded.created=0 THEN sessions.created
            ELSE MIN(sessions.created, excluded.created)
          END,
          updated=MAX(sessions.updated, excluded.updated)
        WHERE (NULLIF(excluded.title, '') IS NOT NULL AND excluded.title IS NOT sessions.title)
           OR (NULLIF(excluded.project, '') IS NOT NULL AND excluded.project IS NOT sessions.project)
           OR (NULLIF(excluded.model, '') IS NOT NULL AND excluded.model IS NOT sessions.model)
           OR (excluded.created > 0 AND (sessions.created = 0 OR excluded.created < sessions.created))
           OR excluded.updated > sessions.updated;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            if !inTx { rollbackOrPoison() }
            markTransactionWriteFailure()
            return false
        }
        var ok = true
        for s in sessions {
            let effectiveUpdated = s.updated == 0 && s.created > 0 ? s.created : s.updated
            sqlite3_bind_text(stmt, 1, (s.tool.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, (s.sessionID as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, (s.title as NSString?)?.utf8String ?? nil, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 4, (s.project as NSString?)?.utf8String ?? nil, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 5, (s.model as NSString?)?.utf8String ?? nil, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 6, s.created)
            sqlite3_bind_int64(stmt, 7, effectiveUpdated)
            let rc = sqlite3_step(stmt)
            if rc != SQLITE_DONE {
                NSLog("[ToastMonitor] upsertSessions failed rc=%d", rc)
                ok = false
                markTransactionWriteFailure()
            } else { changed += Int(sqlite3_changes(db)) }
            sqlite3_reset(stmt)
        }
        sqlite3_finalize(stmt)
        if ok && changed > 0 { bumpDataVersion() }
        if !inTx {
            if ok {
                if sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK { ok = false; rollbackOrPoison() }
            } else { rollbackOrPoison() }
        }
        return ok
    }

    /// Current cumulative totals per session (for delta-based parsers).
    private var totalsCache: (key: String, value: [String: (tool: String, input: Int64, output: Int64, reasoning: Int64, cacheRead: Int64, cacheWrite: Int64, cost: Double)])?

    func sessionTotals() -> [String: (tool: String, input: Int64, output: Int64, reasoning: Int64, cacheRead: Int64, cacheWrite: Int64, cost: Double)] {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return [:] }
        // session_totals is read on every foreground scan (1s); a heavy
        // user can have tens of thousands of rows. Cache by dataVersionKey —
        // writers invalidate explicitly, so the cache always matches the
        // committed rows.
        let key = dataVersionKey()
        if let c = totalsCache, c.key == key { return c.value }
        var out: [String: (tool: String, input: Int64, output: Int64, reasoning: Int64, cacheRead: Int64, cacheWrite: Int64, cost: Double)] = [:]
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT tool, session_id, input, output, reasoning, cache_read, cache_write, cost FROM session_totals;", -1, &stmt, nil) == SQLITE_OK else { return out }
        defer { sqlite3_finalize(stmt) }
        var rc: Int32 = SQLITE_OK
        while true {
            rc = sqlite3_step(stmt)
            guard rc == SQLITE_ROW else { break }
            guard let tool = SQLiteText.column(stmt, 0), let sid = SQLiteText.column(stmt, 1) else { continue }
            let k = "\(tool)|\(sid)"
            out[k] = (tool, sqlite3_column_int64(stmt, 2), sqlite3_column_int64(stmt, 3),
                      sqlite3_column_int64(stmt, 4), sqlite3_column_int64(stmt, 5),
                      sqlite3_column_int64(stmt, 6), sqlite3_column_double(stmt, 7))
        }
        guard rc == SQLITE_DONE else { return [:] }
        if sqlite3_get_autocommit(db) != 0 {
            totalsCache = (key, out)
        }
        return out
    }

    @discardableResult
    func setSessionTotals(_ key: String, tool: String, input: Int64, output: Int64,
                          reasoning: Int64 = 0, cacheRead: Int64, cacheWrite: Int64,
                          cost: Double, updated: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return false }
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { markTransactionWriteFailure(); return false }
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO session_totals (tool, session_id, input, output, reasoning, cache_read, cache_write, cost, updated)
        VALUES (?,?,?,?,?,?,?,?,?)
        ON CONFLICT(tool, session_id) DO UPDATE SET
          input=excluded.input, output=excluded.output, reasoning=excluded.reasoning,
          cache_read=excluded.cache_read, cache_write=excluded.cache_write,
          cost=excluded.cost, updated=excluded.updated;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { markTransactionWriteFailure(); return false }
        sqlite3_bind_text(stmt, 1, (parts[0] as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (parts[1] as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 3, input)
        sqlite3_bind_int64(stmt, 4, output)
        sqlite3_bind_int64(stmt, 5, reasoning)
        sqlite3_bind_int64(stmt, 6, cacheRead)
        sqlite3_bind_int64(stmt, 7, cacheWrite)
        sqlite3_bind_double(stmt, 8, cost)
        sqlite3_bind_int64(stmt, 9, updated)
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        if rc != SQLITE_DONE { markTransactionWriteFailure(); return false }
        // Invalidate the totals cache: this write is not yet reflected
        // in dataVersionKey until the surrounding transaction commits, so the
        // writer must drop the cached rows explicitly.
        totalsCache = nil
        return true
    }

    func scanStates() -> [String: ScanState] {
        lock.lock(); defer { lock.unlock() }
        return scanStatesLocked()
    }

    private func scanStatesLocked() -> [String: ScanState] {
        if let scanStatesCache { return scanStatesCache }
        guard let db else { return [:] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT source, size, mtime, identity, context FROM scan_state;", -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        var out: [String: ScanState] = [:]
        var rc: Int32 = SQLITE_OK
        while true {
            rc = sqlite3_step(stmt)
            guard rc == SQLITE_ROW else { break }
            guard let source = SQLiteText.column(stmt, 0) else { continue }
            out[source] = (sqlite3_column_int64(stmt, 1), sqlite3_column_int64(stmt, 2),
                           sqlite3_column_int64(stmt, 3),
                           SQLiteText.column(stmt, 4))
        }
        guard rc == SQLITE_DONE else { return [:] }
        if sqlite3_get_autocommit(db) != 0 {
            scanStatesCache = out
        }
        return out
    }

    func scanState(_ source: String) -> ScanState {
        lock.lock(); defer { lock.unlock() }
        return scanStatesLocked()[source] ?? (0, 0, 0, nil)
    }

    @discardableResult
    func setScanState(_ source: String, size: Int64, mtime: Int64, identity: Int64 = 0, context: String? = nil) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return false }
        var stmt: OpaquePointer?
        let sql = "INSERT INTO scan_state (source, size, mtime, identity, context, last_scan) VALUES (?,?,?,?,?,?) ON CONFLICT(source) DO UPDATE SET size=excluded.size, mtime=excluded.mtime, identity=excluded.identity, context=excluded.context, last_scan=excluded.last_scan;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { markTransactionWriteFailure(); return false }
        sqlite3_bind_text(stmt, 1, (source as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, size)
        sqlite3_bind_int64(stmt, 3, mtime)
        sqlite3_bind_int64(stmt, 4, identity)
        sqlite3_bind_text(stmt, 5, (context as NSString?)?.utf8String ?? nil, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 6, Int64(Date().timeIntervalSince1970))
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        if rc != SQLITE_DONE { markTransactionWriteFailure(); return false }
        scanStatesCache = nil
        return true
    }

    /// Deletes `legacy-derived:<tool>:<session>:` rows only for sessions whose
    /// logs just produced replacement rows in `replayUsage`. Caller holds `lock`
    /// and an open transaction.
    private func deleteLegacyDerivedTurns(for sessions: Set<String>) -> Bool {
        guard let db, !sessions.isEmpty else { return true }
        var stmt: OpaquePointer?
        let sql = """
        DELETE FROM turns
        WHERE tool = ? AND event_id >= ? AND event_id < ?;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            markTransactionWriteFailure()
            return false
        }
        defer { sqlite3_finalize(stmt) }
        for pair in sessions {
            let parts = pair.split(separator: "|", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let tool = String(parts[0])
            let sid = String(parts[1])
            guard !sid.isEmpty, !sid.contains(":"), !sid.contains(";") else { continue }
            let lower = "legacy-derived:\(tool):\(sid):"
            let upper = "legacy-derived:\(tool):\(sid);"
            sqlite3_bind_text(stmt, 1, (tool as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, (lower as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, (upper as NSString).utf8String, -1, SQLITE_TRANSIENT)
            if sqlite3_step(stmt) != SQLITE_DONE {
                markTransactionWriteFailure()
                return false
            }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        return true
    }

    /// Parse before opening the transaction. Replace only events the logs
    /// actually reproduce. A filename never authorizes deleting a session.
    private func replayUsage(claude: [String], codex: [String], dsh: [String], migration: Bool) -> Bool {
        let paths = claude + codex + dsh
        let priorStates = scanStates()
        let staged = StagedParserStateStore(database: self, sourcePaths: [], replay: true)
        if migration && staged.setting("usage_recount_v7") != "pending" { return true }
        for tool in [ToolKind.claude, .codex, .dsh] { _ = staged.setting(tool.sourceKey) }
        var turns: [TurnRecord] = []
        var sessions: [SessionInfo] = []
        func add(_ batch: (turns: [TurnRecord], sessions: [SessionInfo])) {
            turns += batch.turns
            sessions += batch.sessions
        }
        if !claude.isEmpty { add(ClaudeCodeParser.scan(knownPaths: claude, database: staged)) }
        if !codex.isEmpty { add(CodexParser.scan(files: codex, database: staged)) }
        if !dsh.isEmpty { add(DSHParser.scanLogs(knownPaths: dsh, database: staged)) }
        guard staged.problem == nil, staged.skippedSourcePaths.isEmpty else { return false }
        if !migration {
            // Do not acknowledge a partial or truncated manual replay. The
            // original cursors and counts remain available for a later retry.
            guard !turns.isEmpty, paths.allSatisfy({ path in
                guard let stat = FileScanner.fileStat(path) else { return false }
                if let prior = priorStates[path], prior.size > 0, stat.size < prior.size {
                    return false
                }
                let state = staged.scanState(path)
                return state.size == stat.size && state.identity == stat.identity
            }) else { return false }
        }
        let replayedSessions = Set(turns.map { "\($0.tool.rawValue)|\($0.sessionID)" })
        let committed = inTransaction {
            guard staged.validateForCommit() else { return false }
            if !migration {
                let preview = previewLocalRebuild(claudePaths: claude, codexPaths: codex)
                guard let db else { return false }
                let targets = rebuildTargets(claudePaths: claude, codexPaths: codex)
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "SELECT DISTINCT tool, session_id FROM turns WHERE tool IN ('claude','codex') AND source_instance='local' AND (event_id LIKE 'claude:%' OR event_id LIKE 'codex:%' OR event_id LIKE 'legacy-derived:claude:%' OR event_id LIKE 'legacy-derived:codex:%');", -1, &stmt, nil) == SQLITE_OK else { return false }
                defer { sqlite3_finalize(stmt) }
                var rc = sqlite3_step(stmt)
                var matchedSessions = 0
                while rc == SQLITE_ROW {
                    let tool = SQLiteText.column(stmt, 0) ?? ""
                    let sid = SQLiteText.column(stmt, 1) ?? ""
                    let targetsForTool = tool == "claude" ? targets.claude : targets.codex
                    if targetsForTool.contains(sid) {
                        guard replayedSessions.contains("\(tool)|\(sid)") else { return false }
                        matchedSessions += 1
                    }
                    rc = sqlite3_step(stmt)
                }
                guard rc == SQLITE_DONE, matchedSessions > 0 || preview.turns == 0 else { return false }
            }
            guard insertTurnsCounting(turns, replay: true).ok,
                  deleteLegacyDerivedTurns(for: replayedSessions),
                  upsertSessions(sessions), staged.apply() else { return false }
            if migration && !setSetting("usage_recount_v7", "done") { return false }
            bumpDataVersion()
            return true
        }
        if committed { staged.runPostCommitActions() }
        return committed
    }

    func recountMiscountedUsage(claudePaths: [String], codexPaths: [String], dshPaths: [String]) {
        guard setting("usage_recount_v7") == "pending" else { return }
        // On a fresh store the regular incremental importer will read
        // everything once. There is no historical usage to correct.
        if turnCount() == 0 { _ = setSetting("usage_recount_v7", "done"); return }
        let codex = codexPaths.filter { CodexParser.recountSessionID(path: $0, context: scanState($0).context) != nil }
        let dsh = dshPaths.filter { DSHParser.recountSessionID(path: $0, context: scanState($0).context) != nil }
        _ = replayUsage(claude: claudePaths, codex: codex, dsh: dsh, migration: true)
    }

    /// One-shot after the v8 migration: rewinds every Claude log so its rows
    /// pick up the one-hour cache share. Event ids keep the replay from adding
    /// rows, and the sessions are not deleted first as in a rebuild.
    func replayClaudeForCacheSplit(paths: [String]) {
        lock.lock(); defer { lock.unlock() }
        guard setting("cache_split_replay") == "pending" else { return }
        _ = inTransaction {
            for path in paths where !setScanState(path, size: 0, mtime: 0, identity: 0, context: nil) {
                return false
            }
            return setSetting("cache_split_replay", "done")
        }
    }

    /// Fills in costs that were never computed: a model the table has since
    /// learned, or tokens merged from two snapshots. A cost already stored is
    /// history and stays when `Pricing.version` changes, except for
    /// `Pricing.correctedModels`, whose old entries were simply wrong. Claude
    /// rows with an unknown one-hour share are not repriced, because the
    /// five-minute rate would understate them. Unknown models are stamped so a
    /// cost of zero is not selected again until the table changes; a known
    /// model whose computed price is also zero gets `Pricing.zeroCostStamp`.
    /// One-time, idempotent: older Oh My Pi rows stored the provider's
    /// `usage.cost.total` but always labelled it `estimated`. Only rows with
    /// a stored positive cost are relabelled; cost values are not changed
    /// and no rows are deleted. Zero-cost estimated rows stay estimated
    /// because the old parser used 0 both for "no bill" and "missing".
    @discardableResult
    func relabelOmpProviderCosts(force: Bool = false) -> Int {
        lock.lock(); defer { lock.unlock() }
        return relabelOmpProviderCostsLocked(force: force)
    }

    private func relabelOmpProviderCostsLocked(force: Bool = false) -> Int {
        guard let db else { return 0 }
        if !force, setting("omp_actual_cost_quality_v1") == "1" { return 0 }
        let sql = """
        UPDATE turns SET cost_quality = 'actual'
        WHERE tool = 'omp' AND cost_quality = 'estimated' AND cost > 0;
        """
        guard execChecked(sql) else { return 0 }
        let changed = Int(sqlite3_changes(db))
        if changed > 0 { bumpDataVersion() }
        _ = setSetting("omp_actual_cost_quality_v1", "1")
        return changed
    }

    static let routineBackfillSelectSQL = """
    SELECT id, model, input_tokens, output_tokens, cache_read, cache_write, tool, cost_quality, cache_write_1h,
           0
    FROM turns
    WHERE cost = 0 AND tool != 'hermes' AND model IS NOT NULL AND model != ''
      AND (
        (cost_quality = 'estimated' AND (pricing_version IS NULL OR pricing_version != ?))
        OR (cost_quality = 'unknown' AND (pricing_version IS NULL OR pricing_version != ?))
      );
    """

    func backfillCosts() {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return }
        let now = Int64(Date().timeIntervalSince1970)
        let last = max(Int64(setting("backfill_costs_last") ?? "0") ?? 0, lastBackfillAttempt)
        if last > 0, now - last < 60 { return }
        lastBackfillAttempt = now

        typealias BackfillRow = (id: Int64, model: String, input: Int64, output: Int64, cr: Int64, cw: Int64, includesCache: Bool, quality: String, cw1h: Int64, alreadyPriced: Bool)
        var rows: [BackfillRow] = []
        var seenIDs = Set<Int64>()

        func collectRows(_ stmt: OpaquePointer?) {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let id = sqlite3_column_int64(stmt, 0)
                guard seenIDs.insert(id).inserted, let model = SQLiteText.column(stmt, 1) else { continue }
                rows.append((id,
                             model,
                             sqlite3_column_int64(stmt, 2), sqlite3_column_int64(stmt, 3),
                             sqlite3_column_int64(stmt, 4), sqlite3_column_int64(stmt, 5),
                             SQLiteText.column(stmt, 6) == "codex",
                             SQLiteText.column(stmt, 7) ?? "estimated",
                             sqlite3_column_int64(stmt, 8),
                             sqlite3_column_int(stmt, 9) != 0))
            }
        }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, Self.routineBackfillSelectSQL, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(stmt, 1, (Pricing.zeroCostStamp as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (Pricing.version as NSString).utf8String, -1, SQLITE_TRANSIENT)
        collectRows(stmt)
        sqlite3_finalize(stmt)

        // Always reprice unversioned (`pricing_version IS NULL`) estimated rows
        // left behind by mixed `.keepGreater` merges or split upgrades even after
        // `pricing_correction_applied` has already completed.
        let unversionedSelect = """
        SELECT id, model, input_tokens, output_tokens, cache_read, cache_write, tool, cost_quality, cache_write_1h, 0
        FROM turns
        WHERE pricing_version IS NULL AND cost_quality = 'estimated' AND tool != 'hermes'
          AND cost != 0 AND model IS NOT NULL AND model != '';
        """
        var unversionedStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, unversionedSelect, -1, &unversionedStmt, nil) == SQLITE_OK else { return }
        collectRows(unversionedStmt)
        sqlite3_finalize(unversionedStmt)

        let needsCorrectionPass = setting("pricing_correction_applied") != Pricing.correctionRevision
            && !Pricing.correctedModels.isEmpty
        if needsCorrectionPass {
            let corrected = Pricing.correctedModels.map { _ in "model LIKE ?" }.joined(separator: " OR ")
            let correctionSelect = """
            SELECT id, model, input_tokens, output_tokens, cache_read, cache_write, tool, cost_quality, cache_write_1h,
                   pricing_version IS NOT NULL AND cost != 0
            FROM turns
            WHERE tool != 'hermes' AND model IS NOT NULL AND model != ''
              AND cost != 0
              AND cost_quality = 'estimated'
              AND (tool != 'claude' OR cache_write = 0 OR cache_write_1h IS NOT NULL)
              AND (pricing_version < ? AND (\(corrected)));
            """
            var corrStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, correctionSelect, -1, &corrStmt, nil) == SQLITE_OK else { return }
            sqlite3_bind_text(corrStmt, 1, (Pricing.correctionRevision as NSString).utf8String, -1, SQLITE_TRANSIENT)
            for (index, pattern) in Pricing.correctedModels.enumerated() {
                sqlite3_bind_text(corrStmt, Int32(index + 2), (pattern as NSString).utf8String, -1, SQLITE_TRANSIENT)
            }
            collectRows(corrStmt)
            sqlite3_finalize(corrStmt)
        }

        guard !rows.isEmpty else {
            _ = setSetting("backfill_costs_last", "\(now)")
            if needsCorrectionPass {
                _ = setSetting("pricing_correction_applied", Pricing.correctionRevision)
            }
            return
        }

        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else { return }
        let priced = "UPDATE turns SET cost=?, pricing_version=?, cost_quality=CASE WHEN cost_quality='unknown' THEN 'estimated' ELSE cost_quality END WHERE id=?;"
        let stamp = "UPDATE turns SET pricing_version=? WHERE id=?;"
        var pricedStmt: OpaquePointer?
        var stampStmt: OpaquePointer?
        var ok = sqlite3_prepare_v2(db, priced, -1, &pricedStmt, nil) == SQLITE_OK
            && sqlite3_prepare_v2(db, stamp, -1, &stampStmt, nil) == SQLITE_OK
        if ok {
            for r in rows {
                // A correction fixes a wrong table entry. The long-context
                // charge is a newer rule, and history does not take it on.
                let skipsLongContext = r.alreadyPriced
                    && Pricing.price(for: r.model)?.longPromptThreshold == Pricing.longContextThreshold
                if let cost = Pricing.estimate(model: r.model, input: r.input, output: r.output,
                                               cacheRead: r.cr, cacheWrite: r.cw - min(r.cw1h, r.cw),
                                               inputIncludesCache: r.includesCache,
                                               cacheWrite1h: min(r.cw1h, r.cw),
                                               longPrompt: skipsLongContext ? false : nil) {
                    let revision = cost == 0 ? Pricing.zeroCostStamp : Pricing.version
                    sqlite3_bind_double(pricedStmt, 1, cost)
                    sqlite3_bind_text(pricedStmt, 2, (revision as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_int64(pricedStmt, 3, r.id)
                    if sqlite3_step(pricedStmt) != SQLITE_DONE { ok = false }
                    sqlite3_reset(pricedStmt)
                    sqlite3_clear_bindings(pricedStmt)
                } else {
                    sqlite3_bind_text(stampStmt, 1, (Pricing.version as NSString).utf8String, -1, SQLITE_TRANSIENT)
                    sqlite3_bind_int64(stampStmt, 2, r.id)
                    if sqlite3_step(stampStmt) != SQLITE_DONE { ok = false }
                    sqlite3_reset(stampStmt)
                    sqlite3_clear_bindings(stampStmt)
                }
                if !ok { break }
            }
        }
        sqlite3_finalize(pricedStmt)
        sqlite3_finalize(stampStmt)
        if ok && sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK {
            bumpDataVersion()
            _ = setSetting("backfill_costs_last", "\(now)")
            if needsCorrectionPass {
                _ = setSetting("pricing_correction_applied", Pricing.correctionRevision)
            }
            return
        }
        rollbackOrPoison()
    }

    // MARK: - Settings

    /// Reads the full settings table into the in-memory cache once, at the
    /// end of openLocked (fresh install and restore alike). Caller must
    /// already hold `lock` (openLocked's caller does) and `db` must be open.
    /// A NULL `v` row is skipped, so `setting()` returns nil for it rather
    /// than an empty string.
    private func loadSettingsCache() {
        guard let db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT k, v FROM settings WHERE v IS NOT NULL;", -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        var pairs: [(String, String)] = []
        var rc: Int32 = SQLITE_OK
        while true {
            rc = sqlite3_step(stmt)
            guard rc == SQLITE_ROW else { break }
            guard let kc = sqlite3_column_text(stmt, 0), let vc = sqlite3_column_text(stmt, 1) else { continue }
            pairs.append((String(cString: kc), String(cString: vc)))
        }
        guard rc == SQLITE_DONE else { return }
        settingsCache.load(pairs)
    }

    /// Caller holds `lock`. Replaces the in-memory balance series from the tables.
    private func reloadBalanceSeries() {
        guard let db else { return }
        var credits: [(ts: Int64, value: Double)] = []
        var stmt: OpaquePointer?
        var creditsOK = false
        if sqlite3_prepare_v2(db, "SELECT ts, credits_usage FROM openrouter_snapshots WHERE credits_usage IS NOT NULL ORDER BY ts;", -1, &stmt, nil) == SQLITE_OK {
            var rc: Int32 = SQLITE_OK
            while true {
                rc = sqlite3_step(stmt)
                guard rc == SQLITE_ROW else { break }
                credits.append((sqlite3_column_int64(stmt, 0), sqlite3_column_double(stmt, 1)))
            }
            creditsOK = (rc == SQLITE_DONE)
            sqlite3_finalize(stmt)
        }
        var balances: [String: [(ts: Int64, value: Double)]] = [:]
        stmt = nil
        var balancesOK = false
        if sqlite3_prepare_v2(db, "SELECT ts, currency, amount FROM deepseek_balance_samples ORDER BY ts;", -1, &stmt, nil) == SQLITE_OK {
            var rc: Int32 = SQLITE_OK
            while true {
                rc = sqlite3_step(stmt)
                guard rc == SQLITE_ROW else { break }
                let currency = SQLiteText.column(stmt, 1) ?? ""
                balances[currency, default: []].append((sqlite3_column_int64(stmt, 0), sqlite3_column_double(stmt, 2)))
            }
            balancesOK = (rc == SQLITE_DONE)
            sqlite3_finalize(stmt)
        }
        seriesLock.lock()
        if creditsOK { orCreditSeries = credits }
        if balancesOK { deepSeekSeries = balances }
        seriesLock.unlock()
    }

    private func noteORCredit(ts: Int64, value: Double?) {
        applySeries { [self] in
            seriesLock.lock()
            defer { seriesLock.unlock() }
            if let last = orCreditSeries.last, last.ts >= ts {
                orCreditSeries.removeAll { $0.ts == ts }
            }
            if let value {
                let needsSort = (orCreditSeries.last?.ts ?? Int64.min) > ts
                orCreditSeries.append((ts, value))
                if needsSort { orCreditSeries.sort { $0.ts < $1.ts } }
            }
        }
    }

    private func noteDeepSeek(currency: String, ts: Int64, amount: Double) {
        applySeries { [self] in
            seriesLock.lock()
            defer { seriesLock.unlock() }
            var rows = deepSeekSeries[currency] ?? []
            if let last = rows.last, last.ts >= ts {
                rows.removeAll { $0.ts == ts }
            }
            let needsSort = (rows.last?.ts ?? Int64.min) > ts
            rows.append((ts, amount))
            if needsSort { rows.sort { $0.ts < $1.ts } }
            deepSeekSeries[currency] = rows
        }
    }

    /// Runs now outside a transaction; inside one, waits for COMMIT so a
    /// rollback never leaves a point the tables do not have.
    private func applySeries(_ op: @escaping () -> Void) {
        if pendingSeriesOps != nil {
            pendingSeriesOps?.append(op)
        } else {
            op()
        }
    }

    /// Cache-only read — never touches `lock` or SQLite (see settingsCache's
    /// doc comment). Safe to call from any thread, including the main actor,
    /// without risking contention with a long-held write lock.
    func setting(_ key: String) -> String? {
        settingsCache.get(key)
    }

    @discardableResult
    func setSetting(_ key: String, _ value: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return false }
        var stmt: OpaquePointer?
        if let value {
            let sql = "INSERT INTO settings (k, v) VALUES (?,?) ON CONFLICT(k) DO UPDATE SET v=excluded.v;"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { markTransactionWriteFailure(); return false }
            sqlite3_bind_text(stmt, 1, (key as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, (value as NSString).utf8String, -1, SQLITE_TRANSIENT)
        } else {
            guard sqlite3_prepare_v2(db, "DELETE FROM settings WHERE k=?;", -1, &stmt, nil) == SQLITE_OK else { markTransactionWriteFailure(); return false }
            sqlite3_bind_text(stmt, 1, (key as NSString).utf8String, -1, SQLITE_TRANSIENT)
        }
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        if rc != SQLITE_DONE { markTransactionWriteFailure(); return false }
        switch key {
        case "backfill_costs_last": lastBackfillAttempt = Int64(value ?? "0") ?? 0
        case "snapshot_prune_last": lastPruneAttempt = Int64(value ?? "0") ?? 0
        case "vacuum_last": lastVacuumAttempt = Int64(value ?? "0") ?? 0
        default: break
        }
        // Nested inTransaction calls join the outer transaction and share it.
        if pendingSettingsCache != nil {
            pendingSettingsCache?[key] = SettingCacheChange(value: value)
        } else if sqlite3_get_autocommit(db) == 0 {
            // An external transaction owner controls durability; don't expose
            // its uncommitted write through this process-local cache.
        } else {
            settingsCache.set(key, value)
        }
        return true
    }

    // MARK: - Queries (UI)

    struct ToolTotals: Sendable {
        var tool: String
        var input: Int64
        var output: Int64
        var cacheRead: Int64
        var cacheWrite: Int64
        var cost: Double
        var count: Int64
    }

    struct DayAgg: Sendable {
        let day: Int64      // yyyymmdd as int
        let tool: String
        let input: Int64
        let output: Int64
        let cacheRead: Int64
        let cost: Double
        let count: Int64
        /// All cache writes; `cache_write` already includes the one-hour ones.
        var cacheWrite: Int64 = 0
    }

    struct ModelAgg: Identifiable, Sendable {
        let tool: String
        let model: String
        let input: Int64
        let output: Int64
        let cacheRead: Int64
        let cost: Double
        let count: Int64

        var id: String { "\(tool)|\(model)" }
    }

    enum SessionSortOrder: String, Sendable {
        case newest
        case tokens
        case cost
    }

    struct SessionRow: Hashable, Identifiable {
        let tool: String
        let sessionID: String
        let title: String?
        let project: String?
        let model: String?
        let created: Int64
        let updated: Int64
        let input: Int64
        let output: Int64
        let cacheRead: Int64
        let cost: Double
        let count: Int64
        var hasKnownCost: Bool = true

        var id: String { "\(tool)|\(sessionID)" }
    }

    struct ORSnapshot: Identifiable, Sendable {
        let ts: Int64
        let usage: Double
        let usageDaily: Double
        let usageWeekly: Double
        let usageMonthly: Double
        let limit: Double?
        let limitRemaining: Double?
        let limitReset: String?
        let isFreeTier: Bool
        let creditsTotal: Double?
        let creditsUsage: Double?
        let accountUsage: Double?
        let accountBalance: Double?
        let isManagementKey: Bool

        var id: Int64 { ts }
    }

    /// Totals within [from, to] (unix seconds), optionally per tool.
    func totals(from: Int64, to: Int64, tool: ToolKind? = nil) -> ToolTotals {
        lock.lock(); defer { lock.unlock() }
        var out = ToolTotals(tool: tool?.rawValue ?? "all", input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: 0, count: 0)
        guard let db else { return out }
        // Codex billed inside a ChatGPT/Codex subscription is covered by the
        // subscription's fixed cost; its estimated API price must not also
        // appear as variable spend (subscriptions pay subscriptions, API pays
        // API). Tokens stay counted; only the cost sum is zeroed.
        var sql = "SELECT SUM(input_tokens), SUM(output_tokens), SUM(cache_read), SUM(cache_write), \(costSum), SUM(n) FROM (\(usageSource))"
        if tool != nil { sql += " WHERE tool=?5" }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        bindUsageRange(stmt, from: from, to: to)
        if let tool { sqlite3_bind_text(stmt, 5, (tool.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT) }
        if sqlite3_step(stmt) == SQLITE_ROW {
            out.input = sqlite3_column_int64(stmt, 0)
            out.output = sqlite3_column_int64(stmt, 1)
            out.cacheRead = sqlite3_column_int64(stmt, 2)
            out.cacheWrite = sqlite3_column_int64(stmt, 3)
            out.cost = sqlite3_column_double(stmt, 4)
            out.count = sqlite3_column_int64(stmt, 5)
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// True when the user declared Codex usage is covered by a ChatGPT/Codex
    /// subscription (setting `codex_billing_mode` = "subscription"). In that
    /// mode Codex estimated costs are excluded from variable spend.
    func codexBilledBySubscription() -> Bool {
        setting("codex_billing_mode") == "subscription"
    }

    /// Every cost total: Codex covered by a subscription costs nothing extra.
    private var costSum: String {
        codexBilledBySubscription() ? "SUM(CASE WHEN tool='codex' THEN 0.0 ELSE cost END)" : "SUM(cost)"
    }

    func totalsByTool(from: Int64, to: Int64) -> [ToolTotals] {
        lock.lock(); defer { lock.unlock() }
        var out: [ToolTotals] = []
        guard let db else { return out }
        var stmt: OpaquePointer?
        // Codex cost is covered by a ChatGPT/Codex subscription: keep the
        // token row but zero its cost so it cannot appear as API spend.
        let codexCovered = codexBilledBySubscription()
        let costSum = codexCovered
            ? "SUM(CASE WHEN tool = 'codex' THEN 0.0 ELSE cost END)"
            : "SUM(cost)"
        let sql = """
        SELECT tool, SUM(input_tokens), SUM(output_tokens), SUM(cache_read), SUM(cache_write), \(costSum), SUM(n)
        FROM (\(usageSource)) GROUP BY tool ORDER BY \(costSum) DESC;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        bindUsageRange(stmt, from: from, to: to)
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let tool = SQLiteText.column(stmt, 0) else { continue }
            let cost = sqlite3_column_double(stmt, 5)
            out.append(ToolTotals(
                tool: tool,
                input: sqlite3_column_int64(stmt, 1),
                output: sqlite3_column_int64(stmt, 2),
                cacheRead: sqlite3_column_int64(stmt, 3),
                cacheWrite: sqlite3_column_int64(stmt, 4),
                cost: cost,
                count: sqlite3_column_int64(stmt, 6)))
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Per-day aggregates: day = local yyyymmdd int.
    func dailyAggregates(days: Int, now: Date = Date()) -> [DayAgg] {
        lock.lock(); defer { lock.unlock() }
        var out: [DayAgg] = []
        guard let db else { return out }
        let from = startOfDay(daysAgo: days - 1, now: now)
        var stmt: OpaquePointer?
        let sql = """
        SELECT CAST(strftime('%Y%m%d', bucket, 'unixepoch', 'localtime') AS INTEGER) AS day, tool,
               SUM(input_tokens), SUM(output_tokens), SUM(cache_read), \(costSum), SUM(n),
               SUM(cache_write)
        FROM (\(usageSource)) GROUP BY day, tool;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        bindUsageRange(stmt, from: from, to: Int64(now.timeIntervalSince1970))
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(DayAgg(
                day: sqlite3_column_int64(stmt, 0),
                tool: SQLiteText.column(stmt, 1) ?? "",
                input: sqlite3_column_int64(stmt, 2),
                output: sqlite3_column_int64(stmt, 3),
                cacheRead: sqlite3_column_int64(stmt, 4),
                cost: sqlite3_column_double(stmt, 5),
                count: sqlite3_column_int64(stmt, 6),
                cacheWrite: sqlite3_column_int64(stmt, 7)))
        }
        sqlite3_finalize(stmt)
        return out
    }

    func modelAggregates(from: Int64, to: Int64) -> [ModelAgg] {
        lock.lock(); defer { lock.unlock() }
        var out: [ModelAgg] = []
        guard let db else { return out }
        var stmt: OpaquePointer?
        let sql = """
        SELECT tool, COALESCE(NULLIF(model,''), '(unknown)'), SUM(input_tokens), SUM(output_tokens), SUM(cache_read), \(costSum), SUM(n)
        FROM (\(usageSource)) GROUP BY tool, model ORDER BY \(costSum) DESC;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        bindUsageRange(stmt, from: from, to: to)
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(ModelAgg(
                tool: SQLiteText.column(stmt, 0) ?? "",
                model: SQLiteText.column(stmt, 1) ?? "",
                input: sqlite3_column_int64(stmt, 2),
                output: sqlite3_column_int64(stmt, 3),
                cacheRead: sqlite3_column_int64(stmt, 4),
                cost: sqlite3_column_double(stmt, 5),
                count: sqlite3_column_int64(stmt, 6)))
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// A session with neither a date nor usage is a stub from the source's
    /// own index; it is not listed.
    private static let listedSession = "(s.updated > 0 OR EXISTS (SELECT 1 FROM turns t WHERE t.tool=s.tool AND t.session_id=s.session_id))"

    private static func escapeSQLLike(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    private static func sessionSearchFilter(
        tool: ToolKind?,
        search: String
    ) -> (sql: String, bindings: [String]) {
        var clauses: [String] = []
        var bindings: [String] = []
        if let tool {
            clauses.append("s.tool=?")
            bindings.append(tool.rawValue)
        }
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            let escaped = escapeSQLLike(q.lowercased())
            let exactPattern = "%\(escaped)%"
            let modelPattern = "%\(escaped.replacingOccurrences(of: " ", with: "%").replacingOccurrences(of: "-", with: ".").replacingOccurrences(of: "_", with: "."))%"
            let matchedTools = ToolKind.allCases.filter {
                $0.displayName.localizedCaseInsensitiveContains(q)
                    || $0.rawValue.localizedCaseInsensitiveContains(q)
            }.map { "'\($0.rawValue)'" }
            let toolMatchSQL = matchedTools.isEmpty ? "" : " OR s.tool IN (\(matchedTools.joined(separator: ",")))"
            clauses.append(
                "(LOWER(COALESCE(s.title,'')) LIKE ? ESCAPE '\\' OR LOWER(COALESCE(s.project,'')) LIKE ? ESCAPE '\\' OR REPLACE(REPLACE(LOWER(COALESCE(s.model,'')),'-','.'),'_','.') LIKE ? ESCAPE '\\' OR LOWER(s.session_id) LIKE ? ESCAPE '\\' OR LOWER(s.tool) LIKE ? ESCAPE '\\'\(toolMatchSQL))"
            )
            bindings.append(contentsOf: [exactPattern, exactPattern, modelPattern, exactPattern, exactPattern])
        }
        let sql = clauses.isEmpty ? "" : " AND " + clauses.joined(separator: " AND ")
        return (sql, bindings)
    }

    func sessionCount(tool: ToolKind? = nil, search: String = "") -> Int {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return 0 }
        let filter = Self.sessionSearchFilter(tool: tool, search: search)
        var stmt: OpaquePointer?
        let sql = "SELECT COUNT(*) FROM sessions s WHERE \(Self.listedSession)\(filter.sql);"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        for (offset, value) in filter.bindings.enumerated() {
            sqlite3_bind_text(stmt, Int32(offset + 1), (value as NSString).utf8String, -1, SQLITE_TRANSIENT)
        }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    private func hasUndatedSessions() -> Bool {
        guard let db else { return true }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM sessions WHERE updated <= 0 LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
            return true
        }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    func sessions(tool: ToolKind? = nil, search: String = "", sort: SessionSortOrder = .newest, limit: Int = 100) -> [SessionRow] {
        lock.lock(); defer { lock.unlock() }
        var out: [SessionRow] = []
        guard let db else { return out }
        let filter = Self.sessionSearchFilter(tool: tool, search: search)
        // A source that keeps no session date falls back to its last turn.
        let codexSub = codexBilledBySubscription()
        let cost = codexSub ? "SUM(CASE WHEN t.tool='codex' THEN 0.0 ELSE t.cost END)" : "SUM(t.cost)"
        let knownCostExpr = codexSub
            ? "CASE WHEN s.tool IN ('codex','hermes') THEN 0 ELSE COUNT(CASE WHEN t.cost_quality IN ('actual','estimated') THEN 1 END) END"
            : "CASE WHEN s.tool='hermes' THEN 0 ELSE COUNT(CASE WHEN t.cost_quality IN ('actual','estimated') THEN 1 END) END"
        let sql: String
        if sort == .newest && !hasUndatedSessions() {
            // Fast path: every session has a positive `updated` timestamp, so
            // pre-limiting candidates before joining `turns` avoids scanning
            // and grouping the full turns table.
            sql = """
            WITH recent AS (
              SELECT s.tool, s.session_id, s.title, s.project, s.model, s.created, s.updated
              FROM sessions s
              WHERE s.updated > 0\(filter.sql)
              ORDER BY s.updated DESC, s.session_id ASC
              LIMIT ?
            )
            SELECT s.tool, s.session_id, s.title, s.project, s.model, s.created,
                   s.updated AS last_seen,
                   COALESCE(SUM(t.input_tokens),0), COALESCE(SUM(t.output_tokens),0), COALESCE(SUM(t.cache_read),0), COALESCE(\(cost),0), COUNT(t.id), \(knownCostExpr)
            FROM recent s LEFT JOIN turns t ON t.tool=s.tool AND t.session_id=s.session_id
            GROUP BY s.tool, s.session_id
            ORDER BY last_seen DESC, s.session_id ASC;
            """
        } else {
            let orderClause: String = switch sort {
            case .newest:
                "ORDER BY last_seen DESC, s.session_id ASC"
            case .tokens:
                "ORDER BY (CASE WHEN s.tool='codex' THEN COALESCE(SUM(t.input_tokens),0)+COALESCE(SUM(t.output_tokens),0) ELSE COALESCE(SUM(t.input_tokens),0)+COALESCE(SUM(t.output_tokens),0)+COALESCE(SUM(t.cache_read),0) END) DESC, last_seen DESC"
            case .cost:
                "ORDER BY COALESCE(\(cost),0) DESC, last_seen DESC"
            }
            sql = """
            SELECT s.tool, s.session_id, s.title, s.project, s.model, s.created,
                   CASE WHEN s.updated > 0 THEN s.updated ELSE COALESCE(MAX(t.ts), 0) END AS last_seen,
                   COALESCE(SUM(t.input_tokens),0), COALESCE(SUM(t.output_tokens),0), COALESCE(SUM(t.cache_read),0), COALESCE(\(cost),0), COUNT(t.id), \(knownCostExpr)
            FROM sessions s LEFT JOIN turns t ON t.tool=s.tool AND t.session_id=s.session_id
            WHERE \(Self.listedSession)\(filter.sql)
            GROUP BY s.tool, s.session_id \(orderClause) LIMIT ?;
            """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        var idx: Int32 = 1
        for value in filter.bindings {
            sqlite3_bind_text(stmt, idx, (value as NSString).utf8String, -1, SQLITE_TRANSIENT)
            idx += 1
        }
        sqlite3_bind_int64(stmt, idx, Int64(limit))
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(SessionRow(
                tool: SQLiteText.column(stmt, 0) ?? "",
                sessionID: SQLiteText.column(stmt, 1) ?? "",
                title: colStr(stmt, 2),
                project: colStr(stmt, 3),
                model: colStr(stmt, 4),
                created: sqlite3_column_int64(stmt, 5),
                updated: sqlite3_column_int64(stmt, 6),
                input: sqlite3_column_int64(stmt, 7),
                output: sqlite3_column_int64(stmt, 8),
                cacheRead: sqlite3_column_int64(stmt, 9),
                cost: sqlite3_column_double(stmt, 10),
                count: sqlite3_column_int64(stmt, 11),
                hasKnownCost: sqlite3_column_int64(stmt, 12) > 0))
        }
        sqlite3_finalize(stmt)
        return out
    }

    func turnsWithQuality(sessionTool: String, sessionID: String, limit: Int = 200) -> [(ts: Int64, model: String?, input: Int64, output: Int64, cacheRead: Int64, cacheWrite: Int64, cost: Double, costQuality: String)] {
        lock.lock(); defer { lock.unlock() }
        var out: [(ts: Int64, model: String?, input: Int64, output: Int64, cacheRead: Int64, cacheWrite: Int64, cost: Double, costQuality: String)] = []
        guard let db else { return out }
        var stmt: OpaquePointer?
        let codexSub = sessionTool == "codex" && codexBilledBySubscription()
        let cost = codexSub ? "0.0" : "cost"
        let quality = (codexSub || sessionTool == "hermes") ? "'unknown'" : "cost_quality"
        let sql = """
        SELECT ts, model, input_tokens, output_tokens, cache_read, cache_write, \(cost), \(quality)
        FROM turns WHERE tool=? AND session_id=? ORDER BY ts DESC LIMIT ?;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        sqlite3_bind_text(stmt, 1, (sessionTool as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (sessionID as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 3, Int64(limit))
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((sqlite3_column_int64(stmt, 0), colStr(stmt, 1),
                        sqlite3_column_int64(stmt, 2), sqlite3_column_int64(stmt, 3),
                        sqlite3_column_int64(stmt, 4), sqlite3_column_int64(stmt, 5),
                        sqlite3_column_double(stmt, 6), SQLiteText.column(stmt, 7) ?? "unknown"))
        }
        sqlite3_finalize(stmt)
        return out
    }

    func turns(sessionTool: String, sessionID: String, limit: Int = 200) -> [(ts: Int64, model: String?, input: Int64, output: Int64, cacheRead: Int64, cacheWrite: Int64, cost: Double)] {
        turnsWithQuality(sessionTool: sessionTool, sessionID: sessionID, limit: limit).map {
            ($0.ts, $0.model, $0.input, $0.output, $0.cacheRead, $0.cacheWrite, $0.cost)
        }
    }

    func orSnapshots(limit: Int = 500) -> [ORSnapshot] {
        lock.lock(); defer { lock.unlock() }
        var out: [ORSnapshot] = []
        guard let db else { return out }
        var stmt: OpaquePointer?
        let sql = """
        SELECT ts, usage, usage_daily, usage_weekly, usage_monthly, limit_amount, limit_remaining,
               limit_reset, is_free_tier, credits_total, credits_usage, account_usage, account_balance, is_management_key
        FROM openrouter_snapshots ORDER BY ts DESC LIMIT ?;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        sqlite3_bind_int64(stmt, 1, Int64(limit))
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(ORSnapshot(
                ts: sqlite3_column_int64(stmt, 0),
                usage: sqlite3_column_double(stmt, 1),
                usageDaily: sqlite3_column_double(stmt, 2),
                usageWeekly: sqlite3_column_double(stmt, 3),
                usageMonthly: sqlite3_column_double(stmt, 4),
                limit: sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 5),
                limitRemaining: sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 6),
                limitReset: colStr(stmt, 7),
                isFreeTier: sqlite3_column_int(stmt, 8) != 0,
                creditsTotal: sqlite3_column_type(stmt, 9) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 9),
                creditsUsage: sqlite3_column_type(stmt, 10) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 10),
                accountUsage: sqlite3_column_type(stmt, 11) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 11),
                accountBalance: sqlite3_column_type(stmt, 12) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 12),
                isManagementKey: sqlite3_column_int(stmt, 13) != 0))
        }
        sqlite3_finalize(stmt)
        return out
    }
    /// Deletes quota-snapshot rows older than 400 days, so a
    /// long-running poller cannot grow the tables without bound. Internal so
    /// tests can drive the DELETE deterministically; the insert paths throttle
    /// it to once per hour via the `snapshot_prune_last` setting.
    func pruneOldSnapshots(now: Int64) {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return }
        let cutoff = now - 400 * 86400
        for table in ["openrouter_snapshots", "opencodego_snapshots", "deepseek_balance_samples"] {
            var stmt: OpaquePointer?
            let sql = "DELETE FROM \(table) WHERE ts < ?;"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { continue }
            sqlite3_bind_int64(stmt, 1, cutoff)
            if sqlite3_step(stmt) != SQLITE_DONE { markTransactionWriteFailure() }
            sqlite3_finalize(stmt)
        }
        reloadBalanceSeries()
    }

    /// Throttled entry point used by insertORSnapshot/insertOGSnapshot: the
    /// DELETE runs at most once per hour (same pattern as backfillCosts).
    /// Caller must hold the lock.
    private func pruneSnapshotsIfDue() {
        let now = Int64(Date().timeIntervalSince1970)
        let last = max(Int64(setting("snapshot_prune_last") ?? "0") ?? 0, lastPruneAttempt)
        if last > 0, now - last < 3600 { return }
        lastPruneAttempt = now
        pruneOldSnapshots(now: now)
        _ = setSetting("snapshot_prune_last", "\(now)")
    }

    /// Weekly WAL checkpoint + VACUUM. Deletes/updates (clearAllData,
    /// snapshot prune, resetLocalUsage) never shrink the SQLite file, so a
    /// long-running store grows unbounded. Gated weekly AND on file size so
    /// small stores skip the work entirely. Caller must hold the lock; it is
    /// invoked from the snapshot-insert path that already gates hourly.
    private func optimizeIfDue() {
        let now = Int64(Date().timeIntervalSince1970)
        let last = max(Int64(setting("vacuum_last") ?? "0") ?? 0, lastVacuumAttempt)
        if last > 0, now - last < 7 * 86400 { return }
        lastVacuumAttempt = now
        // TRUNCATE checkpoint folds the WAL back into the main file.
        exec("PRAGMA wal_checkpoint(TRUNCATE);")
        if sqlite3_get_autocommit(db) != 0, !dbPath.isEmpty,
           let size = (try? FileManager.default.attributesOfItem(atPath: dbPath)[.size]) as? Int64,
           size > 32 * 1024 * 1024 {
            var err: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, "VACUUM;", nil, nil, &err) != SQLITE_OK {
                if let err { NSLog("[ToastMonitor] VACUUM failed: %s", err); sqlite3_free(err) }
            }
        }
        _ = setSetting("vacuum_last", "\(now)")
    }

    @discardableResult
    func insertORSnapshot(_ s: ORSnapshot) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return false }
        var stmt: OpaquePointer?
        let sql = """
        INSERT OR REPLACE INTO openrouter_snapshots
        (ts, usage, usage_daily, usage_weekly, usage_monthly, limit_amount, limit_remaining, limit_reset, is_free_tier, credits_total, credits_usage, account_usage, account_balance, is_management_key)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { markTransactionWriteFailure(); return false }
        sqlite3_bind_int64(stmt, 1, s.ts)
        sqlite3_bind_double(stmt, 2, s.usage)
        sqlite3_bind_double(stmt, 3, s.usageDaily)
        sqlite3_bind_double(stmt, 4, s.usageWeekly)
        sqlite3_bind_double(stmt, 5, s.usageMonthly)
        if let v = s.limit { sqlite3_bind_double(stmt, 6, v) } else { sqlite3_bind_null(stmt, 6) }
        if let v = s.limitRemaining { sqlite3_bind_double(stmt, 7, v) } else { sqlite3_bind_null(stmt, 7) }
        sqlite3_bind_text(stmt, 8, (s.limitReset as NSString?)?.utf8String ?? nil, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(stmt, 9, s.isFreeTier ? 1 : 0)
        if let v = s.creditsTotal { sqlite3_bind_double(stmt, 10, v) } else { sqlite3_bind_null(stmt, 10) }
        if let v = s.creditsUsage { sqlite3_bind_double(stmt, 11, v) } else { sqlite3_bind_null(stmt, 11) }
        if let v = s.accountUsage { sqlite3_bind_double(stmt, 12, v) } else { sqlite3_bind_null(stmt, 12) }
        if let v = s.accountBalance { sqlite3_bind_double(stmt, 13, v) } else { sqlite3_bind_null(stmt, 13) }
        sqlite3_bind_int(stmt, 14, s.isManagementKey ? 1 : 0)
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        if rc != SQLITE_DONE { markTransactionWriteFailure(); return false }
        noteORCredit(ts: s.ts, value: s.creditsUsage)
        pruneSnapshotsIfDue()
        optimizeIfDue()
        return true
    }

    /// Adds a column if the table lacks it (idempotent migration).
    /// NOTE: caller must already hold the recursive lock.
    private func ensureColumn(_ name: String, _ decl: String, table: String) {
        guard let db else { return }
        var stmt: OpaquePointer?
        let check = "SELECT COUNT(*) FROM pragma_table_info('\(table)') WHERE name='\(name)';"
        guard sqlite3_prepare_v2(db, check, -1, &stmt, nil) == SQLITE_OK else {
            markTransactionWriteFailure()
            return
        }
        var exists = false
        let rc = sqlite3_step(stmt)
        if rc == SQLITE_ROW {
            exists = sqlite3_column_int(stmt, 0) > 0
        } else {
            markTransactionWriteFailure()
            sqlite3_finalize(stmt)
            return
        }
        sqlite3_finalize(stmt)
        guard !exists else { return }
        if sqlite3_exec(db, "ALTER TABLE \(table) ADD COLUMN \(name) \(decl);", nil, nil, nil) != SQLITE_OK {
            markTransactionWriteFailure()
        }
    }

    // MARK: - Claude quota samples (non-local usage estimate)

    /// Same retention as the other quota snapshots: the samples also back
    /// the estimated non-local tokens in period totals, so dropping them
    /// early would make month/all-time totals shrink.
    static let claudeQuotaSampleRetention: Int64 = 400 * 86400

    @discardableResult
    func insertClaudeQuotaSample(_ sample: ClaudeNonLocalEstimator.Sample) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return false }
        var stmt: OpaquePointer?
        let sql = """
        INSERT OR REPLACE INTO claude_quota_samples
        (ts, weekly_pct, weekly_reset, five_hour_pct, five_hour_reset) VALUES (?,?,?,?,?);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_int64(stmt, 1, sample.ts)
        sqlite3_bind_int64(stmt, 2, Int64(sample.weeklyPct))
        if let v = sample.weeklyReset { sqlite3_bind_int64(stmt, 3, v) } else { sqlite3_bind_null(stmt, 3) }
        if let v = sample.fiveHourPct { sqlite3_bind_int64(stmt, 4, Int64(v)) } else { sqlite3_bind_null(stmt, 4) }
        if let v = sample.fiveHourReset { sqlite3_bind_int64(stmt, 5, v) } else { sqlite3_bind_null(stmt, 5) }
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        guard rc == SQLITE_DONE else { return false }
        var prune: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM claude_quota_samples WHERE ts < ?;", -1, &prune, nil) == SQLITE_OK {
            sqlite3_bind_int64(prune, 1, sample.ts - Self.claudeQuotaSampleRetention)
            _ = sqlite3_step(prune)
            sqlite3_finalize(prune)
        }
        return true
    }

    /// Cheap change marker for the samples table (count + newest ts).
    func claudeQuotaSampleMarker() -> String {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return "" }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*), COALESCE(MAX(ts),0) FROM claude_quota_samples;",
                                 -1, &stmt, nil) == SQLITE_OK else { return "" }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return "" }
        return "\(sqlite3_column_int64(stmt, 0)):\(sqlite3_column_int64(stmt, 1))"
    }

    func claudeQuotaSampleLatestTs() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(ts),0) FROM claude_quota_samples;",
                                 -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(stmt, 0)
    }

    func claudeQuotaSamples(since: Int64) -> [ClaudeNonLocalEstimator.Sample] {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return [] }
        var stmt: OpaquePointer?
        let sql = """
        SELECT ts, weekly_pct, weekly_reset, five_hour_pct, five_hour_reset
        FROM claude_quota_samples WHERE ts >= ? ORDER BY ts;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, since)
        func optional(_ i: Int32) -> Int64? {
            sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, i)
        }
        var out: [ClaudeNonLocalEstimator.Sample] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(.init(ts: sqlite3_column_int64(stmt, 0),
                             weeklyPct: Int(sqlite3_column_int64(stmt, 1)),
                             weeklyReset: optional(2),
                             fiveHourPct: optional(3).map(Int.init),
                             fiveHourReset: optional(4)))
        }
        return out
    }

    /// Aggregates every Claude turn once into adjacent sample intervals.
    /// Caller supplies timestamp-ordered samples. Turn rows use idx_turns_tool
    /// and are swept in timestamp order; auxiliary storage is O(samples).
    func claudeLocalIntervalTotals(samples: [ClaudeNonLocalEstimator.Sample])
        -> [ClaudeNonLocalEstimator.LocalIntervalTotals] {
        guard samples.count > 1 else { return [] }
        lock.lock(); defer { lock.unlock() }
        guard let db else { return [] }

        let intervalCount = samples.count - 1
        var freshDiff = [Int64](repeating: 0, count: intervalCount + 1)
        var totalByInterval = [Int64](repeating: 0, count: intervalCount)
        var costByInterval = [Double](repeating: 0, count: intervalCount)
        var unpricedByInterval = [Int64](repeating: 0, count: intervalCount)
        var stmt: OpaquePointer?
        let sql = """
        SELECT ts, input_tokens + output_tokens + cache_write,
               input_tokens + output_tokens + cache_read, cost
        FROM turns
        WHERE tool = 'claude' AND ts >= ? AND ts <= ?
        ORDER BY ts;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, samples[0].ts - ClaudeNonLocalEstimator.serverLagSeconds)
        sqlite3_bind_int64(stmt, 2, samples[intervalCount].ts)

        func lowerBoundEnd(_ ts: Int64) -> Int {
            var lo = 1, hi = samples.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if samples[mid].ts < ts { lo = mid + 1 } else { hi = mid }
            }
            return lo - 1
        }
        func upperBoundStart(_ ts: Int64) -> Int {
            var lo = 0, hi = intervalCount
            while lo < hi {
                let mid = (lo + hi) / 2
                if samples[mid].ts <= ts { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }
        while true {
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_ROW else {
                guard rc == SQLITE_DONE else { return [] }
                break
            }
            let ts = sqlite3_column_int64(stmt, 0)
            let fresh = max(sqlite3_column_int64(stmt, 1), 0)
            let total = max(sqlite3_column_int64(stmt, 2), 0)
            let cost = sqlite3_column_double(stmt, 3)

            let firstFreshInterval = lowerBoundEnd(ts)
            let afterLastFreshInterval = upperBoundStart(ts + ClaudeNonLocalEstimator.serverLagSeconds)
            if firstFreshInterval < intervalCount,
               firstFreshInterval < afterLastFreshInterval {
                freshDiff[firstFreshInterval] += fresh
                freshDiff[afterLastFreshInterval] -= fresh
            }

            let totalInterval = lowerBoundEnd(ts)
            if totalInterval < intervalCount,
               samples[totalInterval].ts < ts {
                totalByInterval[totalInterval] += total
                if cost > 0 {
                    costByInterval[totalInterval] += cost
                } else {
                    unpricedByInterval[totalInterval] += total
                }
            }
        }
        var out: [ClaudeNonLocalEstimator.LocalIntervalTotals] = []
        out.reserveCapacity(intervalCount)
        var freshRunning: Int64 = 0
        for i in 0..<intervalCount {
            freshRunning += freshDiff[i]
            out.append(.init(freshTokens: freshRunning, totalTokens: totalByInterval[i],
                             cost: costByInterval[i], unpricedTokens: unpricedByInterval[i]))
        }
        return out
    }

    // MARK: - Generic quota samples & per-cycle usage

    static let quotaSampleRetention: Int64 = 90 * 86400

    @discardableResult
    func insertQuotaSamples(_ samples: [QuotaCycleEstimator.Sample]) -> Bool {
        guard !samples.isEmpty else { return true }
        lock.lock(); defer { lock.unlock() }
        guard let db else { return false }
        var stmt: OpaquePointer?
        let sql = """
        INSERT OR REPLACE INTO quota_samples
        (source, window_key, ts, used_pct, reset_at, window_seconds)
        VALUES (?,?,?,?,?,?);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        var maxTsByKey: [String: (source: String, windowKey: String, ts: Int64)] = [:]
        for s in samples {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_text(stmt, 1, (s.source as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, (s.windowKey as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 3, s.ts)
            sqlite3_bind_double(stmt, 4, s.usedPct)
            if let v = s.resetAt { sqlite3_bind_int64(stmt, 5, v) } else { sqlite3_bind_null(stmt, 5) }
            if let v = s.windowSeconds { sqlite3_bind_int64(stmt, 6, v) } else { sqlite3_bind_null(stmt, 6) }
            guard sqlite3_step(stmt) == SQLITE_DONE else { return false }
            let k = "\(s.source)|\(s.windowKey)"
            if let prev = maxTsByKey[k] {
                if s.ts > prev.ts { maxTsByKey[k] = (s.source, s.windowKey, s.ts) }
            } else {
                maxTsByKey[k] = (s.source, s.windowKey, s.ts)
            }
        }
        var prune: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM quota_samples WHERE source = ? AND window_key = ? AND ts < ?;",
                              -1, &prune, nil) == SQLITE_OK {
            defer { sqlite3_finalize(prune) }
            for entry in maxTsByKey.values {
                sqlite3_reset(prune)
                sqlite3_clear_bindings(prune)
                sqlite3_bind_text(prune, 1, (entry.source as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(prune, 2, (entry.windowKey as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(prune, 3, entry.ts - Self.quotaSampleRetention)
                _ = sqlite3_step(prune)
            }
        }
        return true
    }

    func quotaSamples(source: String, windowKey: String, since: Int64) -> [QuotaCycleEstimator.Sample] {
        // Claude's 5h and Weekly history already lives in claude_quota_samples;
        // read it directly so capacity calibration works on day 1.
        if source == "claude" && (windowKey == "5h" || windowKey == "Weekly") {
            return claudeQuotaSamples(since: since).compactMap { s in
                if windowKey == "5h" {
                    guard let pct = s.fiveHourPct else { return nil }
                    return QuotaCycleEstimator.Sample(
                        source: "claude", windowKey: "5h", ts: s.ts,
                        usedPct: Double(pct), resetAt: s.fiveHourReset, windowSeconds: 5 * 3600
                    )
                } else {
                    return QuotaCycleEstimator.Sample(
                        source: "claude", windowKey: "Weekly", ts: s.ts,
                        usedPct: Double(s.weeklyPct), resetAt: s.weeklyReset, windowSeconds: 7 * 86400
                    )
                }
            }
        }
        if source == "opencodego", let window = OpenCodeGoClient.QuotaWindow(rawValue: windowKey) {
            return openCodeGoQuotaSamples(window: window, since: since)
        }
        lock.lock(); defer { lock.unlock() }
        guard let db else { return [] }
        var stmt: OpaquePointer?
        let sql = """
        SELECT ts, used_pct, reset_at, window_seconds
        FROM quota_samples
        WHERE source = ? AND window_key = ? AND ts >= ?
        ORDER BY ts;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (source as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, (windowKey as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 3, since)
        var out: [QuotaCycleEstimator.Sample] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let resetAt = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 2)
            let winSec = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 3)
            out.append(.init(source: source, windowKey: windowKey,
                             ts: sqlite3_column_int64(stmt, 0),
                             usedPct: sqlite3_column_double(stmt, 1),
                             resetAt: resetAt,
                             windowSeconds: winSec))
        }
        return out
    }

    /// Turns pulled from another device count toward this Mac's quota only
    /// from the time in `remoteSince` (source instance → since) on: before
    /// the user says that device uses the same account, its usage may belong
    /// to a different quota.
    func quotaCycleModelTotals(tool: String, start: Int64, end: Int64,
                               modelFilter: [String]? = nil,
                               remoteSince: [String: Int64] = [:]) -> [QuotaCycleEstimator.RawModelUsage] {
        quotaCycleModelTotals(scope: .tool(tool), start: start, end: end,
                              modelFilter: modelFilter, remoteSince: remoteSince)
    }

    /// `source_instance` filter: this Mac's turns, plus each confirmed
    /// device's from its confirmation on. Values are inlined: instances are
    /// hex digests (anything else is dropped) and times are integers.
    static func sourceInstanceFilter(_ remoteSince: [String: Int64]) -> String {
        let hex = CharacterSet(charactersIn: "0123456789abcdef")
        let devices = remoteSince.keys.sorted().compactMap { instance -> String? in
            let digest = instance.dropFirst("ssh:".count)
            guard instance.hasPrefix("ssh:"), !digest.isEmpty,
                  digest.unicodeScalars.allSatisfy(hex.contains), let since = remoteSince[instance] else { return nil }
            return " OR (source_instance = '\(instance)' AND ts >= \(since))"
        }
        return "(source_instance NOT LIKE 'ssh:%'" + devices.joined() + ")"
    }

    func quotaCycleModelTotals(scope: QuotaUsageScope, start: Int64, end: Int64,
                               modelFilter: [String]? = nil,
                               remoteSince: [String: Int64] = [:]) -> [QuotaCycleEstimator.RawModelUsage] {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return [] }
        var stmt: OpaquePointer?
        let sql = """
        SELECT COALESCE(model, ''), SUM(\(ToolKind.totalTokensSQL)), SUM(cost),
               SUM(input_tokens), SUM(output_tokens), SUM(cache_read),
               SUM(cache_write)
        FROM turns
        WHERE \(scope.predicate) AND ts >= ? AND ts < ?
          AND \(Self.sourceInstanceFilter(remoteSince))
        GROUP BY model;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (scope.bindValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, start)
        sqlite3_bind_int64(stmt, 3, end)
        var out: [QuotaCycleEstimator.RawModelUsage] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let rawModel = SQLiteText.column(stmt, 0) ?? ""
            guard !rawModel.isEmpty else { continue }
            guard QuotaCycleEstimator.matchesModelFilter(rawModel, filter: modelFilter) else { continue }
            let tokens = sqlite3_column_int64(stmt, 1)
            let cost = sqlite3_column_double(stmt, 2)
            if tokens > 0 || cost > 0 {
                out.append(.init(rawModel: rawModel, tokens: tokens, apiCost: cost,
                                 input: sqlite3_column_int64(stmt, 3),
                                 output: sqlite3_column_int64(stmt, 4),
                                 cacheRead: sqlite3_column_int64(stmt, 5),
                                 cacheWrite: sqlite3_column_int64(stmt, 6)))
            }
        }
        return out
    }

    func quotaIntervalLocalTotals(tool: String, samples: [QuotaCycleEstimator.Sample],
                                  modelFilter: [String]? = nil,
                                  remoteSince: [String: Int64] = [:]) -> [QuotaCycleEstimator.IntervalLocal] {
        quotaIntervalLocalTotals(scope: .tool(tool), samples: samples, modelFilter: modelFilter,
                                 remoteSince: remoteSince)
    }

    func quotaIntervalLocalTotals(scope: QuotaUsageScope, samples: [QuotaCycleEstimator.Sample],
                                  modelFilter: [String]? = nil,
                                  remoteSince: [String: Int64] = [:]) -> [QuotaCycleEstimator.IntervalLocal] {
        guard samples.count > 1 else { return [] }
        lock.lock(); defer { lock.unlock() }
        guard let db else { return [] }
        let intervalCount = samples.count - 1
        var tokensByInterval = [Int64](repeating: 0, count: intervalCount)
        var costByInterval = [Double](repeating: 0, count: intervalCount)
        var stmt: OpaquePointer?
        let sql = """
        SELECT ts, COALESCE(model, ''), \(ToolKind.totalTokensSQL), cost
        FROM turns
        WHERE \(scope.predicate) AND ts >= ? AND ts <= ?
          AND \(Self.sourceInstanceFilter(remoteSince))
        ORDER BY ts;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (scope.bindValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, samples[0].ts)
        sqlite3_bind_int64(stmt, 3, samples[intervalCount].ts)

        var idx = 0
        while sqlite3_step(stmt) == SQLITE_ROW {
            let ts = sqlite3_column_int64(stmt, 0)
            while idx < intervalCount && ts > samples[idx + 1].ts {
                idx += 1
            }
            guard idx < intervalCount else { break }
            guard ts >= samples[idx].ts else { continue }
            if let modelFilter {
                let rawModel = SQLiteText.column(stmt, 1) ?? ""
                guard QuotaCycleEstimator.matchesModelFilter(rawModel, filter: modelFilter) else { continue }
            }
            tokensByInterval[idx] += max(0, sqlite3_column_int64(stmt, 2))
            costByInterval[idx] += max(0, sqlite3_column_double(stmt, 3))
        }
        return (0..<intervalCount).map {
            QuotaCycleEstimator.IntervalLocal(tokens: tokensByInterval[$0], apiCost: costByInterval[$0])
        }
    }

    func quotaCycleSummary(
        source: String,
        tool: String,
        windowKey: String,
        usedPercent: Double,
        resetAt: Int64,
        windowSeconds: Int64,
        modelFilter: [String]? = nil,
        scope: QuotaUsageScope? = nil,
        now: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> QuotaCycleEstimator.CycleSummary {
        let scope = scope ?? .tool(tool)
        lock.lock(); defer { lock.unlock() }
        let windowStart = resetAt - windowSeconds
        let remote = DeviceStore.sharedSince(SharedAccount(quotaSource: source), database: self)
        // Match the token numerator to the quota reading, even when
        // the collector has already imported more recent calls.
        let cutoff = now == .max ? now : now + 1
        let rawModels = quotaCycleModelTotals(scope: scope, start: windowStart, end: min(resetAt, cutoff),
                                              modelFilter: modelFilter, remoteSince: remote)
        let since = now - QuotaCycleEstimator.calibrationLookbackSeconds
        let recentModels = quotaCycleModelTotals(scope: scope, start: since, end: cutoff,
                                                 modelFilter: modelFilter, remoteSince: remote)
        let samples = quotaSamples(source: source, windowKey: windowKey, since: since).filter { $0.ts <= now }
        let locals = quotaIntervalLocalTotals(scope: scope, samples: samples, modelFilter: modelFilter,
                                              remoteSince: remote)
        return QuotaCycleEstimator.estimate(
            source: source,
            windowKey: windowKey,
            usedPercent: usedPercent,
            resetAt: resetAt,
            windowSeconds: windowSeconds,
            rawModels: rawModels,
            recentModels: recentModels,
            samples: samples,
            intervalLocals: locals,
            inputIncludesCache: ToolKind(rawValue: tool)?.cacheIncludedInInput ?? false
        )
    }

    // MARK: - OpenCode Go quota snapshots

    struct OGSnapshot: Identifiable, Sendable {
        let ts: Int64
        let rollingPct: Double?
        let rollingReset: Int64?
        let weeklyPct: Double?
        let weeklyReset: Int64?
        let monthlyPct: Double?
        let monthlyReset: Int64?

        var id: Int64 { ts }
    }

    @discardableResult
    func insertOGSnapshot(_ s: OGSnapshot) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return false }
        var stmt: OpaquePointer?
        let sql = """
        INSERT OR REPLACE INTO opencodego_snapshots
        (ts, rolling_pct, rolling_reset, weekly_pct, weekly_reset, monthly_pct, monthly_reset)
        VALUES (?,?,?,?,?,?,?);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { markTransactionWriteFailure(); return false }
        sqlite3_bind_int64(stmt, 1, s.ts)
        if let v = s.rollingPct { sqlite3_bind_double(stmt, 2, v) } else { sqlite3_bind_null(stmt, 2) }
        if let v = s.rollingReset { sqlite3_bind_int64(stmt, 3, v) } else { sqlite3_bind_null(stmt, 3) }
        if let v = s.weeklyPct { sqlite3_bind_double(stmt, 4, v) } else { sqlite3_bind_null(stmt, 4) }
        if let v = s.weeklyReset { sqlite3_bind_int64(stmt, 5, v) } else { sqlite3_bind_null(stmt, 5) }
        if let v = s.monthlyPct { sqlite3_bind_double(stmt, 6, v) } else { sqlite3_bind_null(stmt, 6) }
        if let v = s.monthlyReset { sqlite3_bind_int64(stmt, 7, v) } else { sqlite3_bind_null(stmt, 7) }
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        if rc != SQLITE_DONE { markTransactionWriteFailure(); return false }
        pruneSnapshotsIfDue()
        return true
    }

    /// Go's history lives in opencodego_snapshots, one row per fetch with
    /// all three windows; resets are stored relative to the fetch time.
    func openCodeGoQuotaSamples(window: OpenCodeGoClient.QuotaWindow,
                                since: Int64) -> [QuotaCycleEstimator.Sample] {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return [] }
        let (pct, reset) = switch window {
        case .rolling: ("rolling_pct", "rolling_reset")
        case .weekly: ("weekly_pct", "weekly_reset")
        case .monthly: ("monthly_pct", "monthly_reset")
        }
        var stmt: OpaquePointer?
        let sql = """
        SELECT ts, \(pct), \(reset) FROM opencodego_snapshots
        WHERE ts >= ? AND \(pct) IS NOT NULL AND \(reset) IS NOT NULL
        ORDER BY ts;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, since)
        var out: [QuotaCycleEstimator.Sample] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let ts = sqlite3_column_int64(stmt, 0)
            out.append(.init(source: "opencodego", windowKey: window.rawValue, ts: ts,
                             usedPct: sqlite3_column_double(stmt, 1),
                             resetAt: ts + sqlite3_column_int64(stmt, 2),
                             windowSeconds: window.seconds))
        }
        return out
    }

    func ogSnapshots(limit: Int = 200) -> [OGSnapshot] {
        lock.lock(); defer { lock.unlock() }
        var out: [OGSnapshot] = []
        guard let db else { return out }
        var stmt: OpaquePointer?
        let sql = """
        SELECT ts, rolling_pct, rolling_reset, weekly_pct, weekly_reset, monthly_pct, monthly_reset
        FROM opencodego_snapshots ORDER BY ts DESC LIMIT ?;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        sqlite3_bind_int64(stmt, 1, Int64(limit))
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(OGSnapshot(
                ts: sqlite3_column_int64(stmt, 0),
                rollingPct: optDouble(stmt, 1), rollingReset: optInt(stmt, 2),
                weeklyPct: optDouble(stmt, 3), weeklyReset: optInt(stmt, 4),
                monthlyPct: optDouble(stmt, 5), monthlyReset: optInt(stmt, 6)))
        }
        sqlite3_finalize(stmt)
        return out
    }

    private func optDouble(_ stmt: OpaquePointer?, _ idx: Int32) -> Double? {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, idx)
    }

    private func optInt(_ stmt: OpaquePointer?, _ idx: Int32) -> Int64? {
        sqlite3_column_type(stmt, idx) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, idx)
    }

    // MARK: - Subscriptions (fixed-cost side)

    struct Subscription: Identifiable, Equatable, Sendable {
        let id: Int64
        var name: String
        var plan: String      // "" | "go" | "openrouter" | "claude" | "openai" | "grok" | "google"
        var startDate: Int64  // unix seconds
        var endDate: Int64 = 0 // 0 = active; unix seconds when it ended/stops
        var cycle: String     // "monthly" | "yearly"
        var price: Double
        var currency: String
    }

    func subscriptions() -> [Subscription] {
        lock.lock(); defer { lock.unlock() }
        var out: [Subscription] = []
        guard let db else { return out }
        var stmt: OpaquePointer?
        let sql = "SELECT id, name, plan, start_date, end_date, cycle, price, currency FROM subscriptions ORDER BY start_date;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return out }
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(Subscription(
                id: sqlite3_column_int64(stmt, 0),
                name: SQLiteText.column(stmt, 1) ?? "",
                plan: SQLiteText.column(stmt, 2) ?? "",
                startDate: sqlite3_column_int64(stmt, 3),
                endDate: sqlite3_column_int64(stmt, 4),
                cycle: SQLiteText.column(stmt, 5) ?? "",
                price: sqlite3_column_double(stmt, 6),
                currency: SQLiteText.column(stmt, 7) ?? ""))
        }
        sqlite3_finalize(stmt)
        return out
    }

    @discardableResult
    func upsertSubscription(_ s: Subscription) -> Bool {
        let updated: Bool = {
            lock.lock(); defer { lock.unlock() }
            guard let db else { return false }
            // Persistence-layer validation: the UI constrains inputs, but the DB
            // must not accept values that would crash calendar math or produce
            // meaningless records (negative price, absurd magnitude, end < start,
            // unknown cycle).
            guard s.price.isFinite, s.price >= 0, s.price < 1_000_000,
                  s.startDate > 0,
                  s.endDate == 0 || s.endDate > s.startDate,
                  s.cycle == "monthly" || s.cycle == "yearly" || s.cycle == "weekly",
                  s.startDate < 4_102_444_800 else { // year 2100
                return false
            }
            var stmt: OpaquePointer?
            if s.id == 0 {
                // New record: let SQLite assign the id.
                let sql = "INSERT INTO subscriptions (name, plan, start_date, end_date, cycle, price, currency) VALUES (?,?,?,?,?,?,?);"
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { markTransactionWriteFailure(); return false }
                sqlite3_bind_text(stmt, 1, (s.name as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, (s.plan as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_int64(stmt, 3, s.startDate)
                sqlite3_bind_int64(stmt, 4, s.endDate)
                sqlite3_bind_text(stmt, 5, (s.cycle as NSString).utf8String, -1, SQLITE_TRANSIENT)
                sqlite3_bind_double(stmt, 6, s.price)
                sqlite3_bind_text(stmt, 7, (s.currency as NSString).utf8String, -1, SQLITE_TRANSIENT)
                let rc = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
                guard rc == SQLITE_DONE else { markTransactionWriteFailure(); return false }
                bumpDataVersion()
                return true
            }
            let sql = """
            INSERT INTO subscriptions (id, name, plan, start_date, end_date, cycle, price, currency)
            VALUES (?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET name=excluded.name, plan=excluded.plan,
              start_date=excluded.start_date, end_date=excluded.end_date,
              cycle=excluded.cycle, price=excluded.price, currency=excluded.currency;
            """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { markTransactionWriteFailure(); return false }
            sqlite3_bind_int64(stmt, 1, s.id)
            sqlite3_bind_text(stmt, 2, (s.name as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, (s.plan as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 4, s.startDate)
            sqlite3_bind_int64(stmt, 5, s.endDate)
            sqlite3_bind_text(stmt, 6, (s.cycle as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_double(stmt, 7, s.price)
            sqlite3_bind_text(stmt, 8, (s.currency as NSString).utf8String, -1, SQLITE_TRANSIENT)
            let rc = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            guard rc == SQLITE_DONE else { markTransactionWriteFailure(); return false }
            bumpDataVersion()
            return true
        }()
        if updated {
            NotificationCenter.default.post(name: Self.subscriptionsDidChange, object: nil)
        }
        return updated
    }

    @discardableResult
    func deleteSubscription(id: Int64) -> Bool {
        let deleted: Bool = {
            lock.lock(); defer { lock.unlock() }
            guard let db else { return false }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "DELETE FROM subscriptions WHERE id=?;", -1, &stmt, nil) == SQLITE_OK else { markTransactionWriteFailure(); return false }
            sqlite3_bind_int64(stmt, 1, id)
            let rc = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            guard rc == SQLITE_DONE else { markTransactionWriteFailure(); return false }
            bumpDataVersion()
            return true
        }()
        if deleted {
            NotificationCenter.default.post(name: Self.subscriptionsDidChange, object: nil)
        }
        return deleted
    }

    /// Cumulative `credits_usage` series at or after `start` (epoch-filtered).
    func orCreditUsage(since start: Int64) -> [(ts: Int64, value: Double)] {
        let epoch = Int64(setting(Self.openRouterCreditsEpochKey) ?? "0") ?? 0
        seriesLock.lock(); defer { seriesLock.unlock() }
        return orCreditSeries.filter { $0.ts >= start && (epoch == 0 || $0.ts >= epoch) }
    }

    /// Account credit spent after `start` on the local clock. Uses the last
    /// reading before `start` as the baseline so a local Today/Week/Month is
    /// not mixed with OpenRouter's UTC `usage_daily` windows.
    func openRouterSpend(since start: Int64, current: Double? = nil) -> Double {
        let epoch = Int64(setting(Self.openRouterCreditsEpochKey) ?? "0") ?? 0
        seriesLock.lock()
        let samples = epoch > 0 ? orCreditSeries.filter { $0.ts >= epoch } : orCreditSeries
        seriesLock.unlock()
        return OpenRouterSpend.since(start, samples: samples, current: current)
    }

    static let openRouterCreditsEpochKey = "or_credits_epoch"

    /// Starts a new credits_usage series, typically when the OpenRouter
    /// key set is replaced. Earlier samples belong to a previous account
    /// and must not be subtracted from (or added to) the new total.
    @discardableResult
    func beginOpenRouterCreditSeries(at ts: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
        let epoch = max(ts, 0)
        lock.lock(); defer { lock.unlock() }
        if let db {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM openrouter_snapshots WHERE ts >= ?;", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int64(stmt, 1, epoch)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
        let ok = setSetting(Self.openRouterCreditsEpochKey, "\(epoch)")
        if ok {
            seriesLock.lock()
            orCreditSeries.removeAll { $0.ts >= epoch }
            seriesLock.unlock()
            bumpDataVersion()
        }
        return ok
    }

    /// Records a DeepSeek balance reading. Unchanged readings are stored at
    /// most every 10 minutes; that is enough to measure how time passes.
    func insertDeepSeekBalance(currency: String, amount: Double, ts: Int64 = Int64(Date().timeIntervalSince1970)) {
        lock.lock(); defer { lock.unlock() }
        guard let db, amount.isFinite else { return }
        let epoch = Int64(setting(Self.deepSeekBalanceEpochKey) ?? "0") ?? 0
        var stmt: OpaquePointer?
        let lastSQL = "SELECT ts, amount FROM deepseek_balance_samples WHERE currency = ? AND ts >= ? ORDER BY ts DESC LIMIT 1;"
        if sqlite3_prepare_v2(db, lastSQL, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (currency as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_int64(stmt, 2, epoch)
            if sqlite3_step(stmt) == SQLITE_ROW,
               ts - sqlite3_column_int64(stmt, 0) < 600,
               sqlite3_column_double(stmt, 1) == amount {
                sqlite3_finalize(stmt)
                return
            }
            sqlite3_finalize(stmt)
        }
        let sql = "INSERT OR REPLACE INTO deepseek_balance_samples (ts, currency, amount) VALUES (?,?,?);"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { markTransactionWriteFailure(); return }
        sqlite3_bind_int64(stmt, 1, ts)
        sqlite3_bind_text(stmt, 2, (currency as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 3, amount)
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        guard rc == SQLITE_DONE else {
            markTransactionWriteFailure()
            return
        }
        noteDeepSeek(currency: currency, ts: ts, amount: amount)
        pruneSnapshotsIfDue()
    }

    static let deepSeekBalanceEpochKey = "deepseek_balance_epoch"

    /// Starts a new DeepSeek balance runway series when switching or disconnecting accounts.
    @discardableResult
    func beginDeepSeekBalanceSeries(at ts: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
        let epoch = max(ts, 0)
        lock.lock(); defer { lock.unlock() }
        if let db {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM deepseek_balance_samples WHERE ts >= ?;", -1, &stmt, nil) == SQLITE_OK {
                sqlite3_bind_int64(stmt, 1, epoch)
                _ = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
        let ok = setSetting(Self.deepSeekBalanceEpochKey, "\(epoch)")
        if ok {
            seriesLock.lock()
            for currency in Array(deepSeekSeries.keys) {
                deepSeekSeries[currency]?.removeAll { $0.ts >= epoch }
            }
            seriesLock.unlock()
            bumpDataVersion()
        }
        return ok
    }

    /// DeepSeek balance readings in `currency` since `start`, oldest first.
    func deepSeekBalances(currency: String, since start: Int64) -> [(ts: Int64, value: Double)] {
        let epoch = Int64(setting(Self.deepSeekBalanceEpochKey) ?? "0") ?? 0
        seriesLock.lock(); defer { seriesLock.unlock() }
        return (deepSeekSeries[currency] ?? []).filter { $0.ts >= start && (epoch == 0 || $0.ts >= epoch) }
    }

    /// Daily aggregates grouped by (day, model) for the model grouping view.
    func dailyAggregatesByModel(days: Int, now: Date = Date()) -> [(day: Int64, model: String, input: Int64, output: Int64, cacheRead: Int64, cost: Double, count: Int64, totalTokens: Int64, cacheWrite: Int64)] {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return [] }
        let since = startOfDay(daysAgo: max(days - 1, 0), now: now)
        var stmt: OpaquePointer?
        let sql = """
        SELECT CAST(strftime('%Y%m%d', bucket, 'unixepoch', 'localtime') AS INTEGER) AS day,
               COALESCE(NULLIF(model, ''), '(unknown)') AS model,
               SUM(input_tokens), SUM(output_tokens), SUM(cache_read), \(costSum), SUM(n), SUM(\(ToolKind.totalTokensSQL)) AS total_tokens,
               SUM(cache_write)
        FROM (\(usageSource)) GROUP BY day, model ORDER BY day;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        bindUsageRange(stmt, from: since, to: Int64(now.timeIntervalSince1970))
        var out: [(Int64, String, Int64, Int64, Int64, Double, Int64, Int64, Int64)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((sqlite3_column_int64(stmt, 0),
                        SQLiteText.column(stmt, 1) ?? "(unknown)",
                        sqlite3_column_int64(stmt, 2),
                        sqlite3_column_int64(stmt, 3),
                        sqlite3_column_int64(stmt, 4),
                        sqlite3_column_double(stmt, 5),
                        sqlite3_column_int64(stmt, 6),
                        sqlite3_column_int64(stmt, 7),
                        sqlite3_column_int64(stmt, 8)))
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Cost breakdown by quality: estimated vs actual variable
    /// spend. Hermes is excluded because its traffic is billed inside
    /// OCG/OpenRouter/Codex plans.
    func costBreakdown(from: Int64, to: Int64) -> (estimated: Double, actual: Double, deepseekActual: Double, openrouterActual: Double) {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return (0, 0, 0, 0) }
        var stmt: OpaquePointer?
        let codexCovered = codexBilledBySubscription()
        let codexFilter = codexCovered ? "AND NOT (tool='codex' AND cost_quality='estimated')" : ""
        let sql = """
        SELECT
          COALESCE(SUM(CASE WHEN cost_quality='estimated' THEN cost ELSE 0 END), 0),
          COALESCE(SUM(CASE WHEN cost_quality='actual' THEN cost ELSE 0 END), 0),
          COALESCE(SUM(CASE WHEN cost_quality='actual' AND deepseek THEN cost ELSE 0 END), 0),
          COALESCE(SUM(CASE WHEN cost_quality='actual' AND openrouter THEN cost ELSE 0 END), 0)
        FROM (\(usageSource)) WHERE tool != 'hermes' \(codexFilter);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return (0, 0, 0, 0) }
        bindUsageRange(stmt, from: from, to: to)
        var out = (0.0, 0.0, 0.0, 0.0)
        if sqlite3_step(stmt) == SQLITE_ROW {
            out.0 = sqlite3_column_double(stmt, 0)
            out.1 = sqlite3_column_double(stmt, 1)
            out.2 = sqlite3_column_double(stmt, 2)
            out.3 = sqlite3_column_double(stmt, 3)
        }
        sqlite3_finalize(stmt)
        return out
    }

    func apiValue(from: Int64, to: Int64, tool: String? = nil) -> Double {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        let sql = """
        SELECT model, SUM(input_tokens), SUM(output_tokens), SUM(cache_read), SUM(cache_write), tool,
               SUM(cache_write_1h), long_prompt
        FROM (\(usageSource)) \(tool != nil ? "WHERE tool = ?5" : "")
        GROUP BY tool, model, codex_clamped, long_prompt;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        bindUsageRange(stmt, from: from, to: to)
        if let tool {
            sqlite3_bind_text(stmt, 5, (tool as NSString).utf8String, -1, SQLITE_TRANSIENT)
        }
        var total = 0.0
        while sqlite3_step(stmt) == SQLITE_ROW {
            let model = SQLiteText.column(stmt, 0)
            let cacheWrite = sqlite3_column_int64(stmt, 4)
            let write1h = min(sqlite3_column_int64(stmt, 6), cacheWrite)
            guard let cost = Pricing.estimate(model: model,
                                              input: sqlite3_column_int64(stmt, 1),
                                              output: sqlite3_column_int64(stmt, 2),
                                              cacheRead: sqlite3_column_int64(stmt, 3),
                                              cacheWrite: cacheWrite - write1h,
                                              inputIncludesCache: SQLiteText.column(stmt, 5) == "codex",
                                              cacheWrite1h: write1h,
                                              longPrompt: sqlite3_column_int(stmt, 7) != 0) else { continue }
            total += cost
        }
        sqlite3_finalize(stmt)
        return total
    }

    // MARK: - queries

    func turnCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM turns;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        var n = 0
        if sqlite3_step(stmt) == SQLITE_ROW { n = Int(sqlite3_column_int64(stmt, 0)) }
        sqlite3_finalize(stmt)
        return n
    }

    struct LocalRebuildPreview: Equatable, Sendable {
        /// Sessions whose log is still on disk. These are re-read.
        var turns: Int
        var sessions: Int
        var tokens: Int64
        /// History whose log is gone. A rebuild leaves it untouched.
        var keptTurns = 0
        var keptSessions = 0
        var keptTokens: Int64 = 0
    }

    /// Session ids a rebuild removes, and the logs to read again. Codex files
    /// without a usable id stay out of both, as in the v7 recount: replaying
    /// them without deleting their rows is not safe.
    private func rebuildTargets(claudePaths: [String], codexPaths: [String])
        -> (claude: Set<String>, codex: Set<String>, reset: [String]) {
        let claude = Set(claudePaths.compactMap { ClaudeCodeParser.recountSessionID(path: $0) })
        var codex = Set<String>()
        var reset = claudePaths
        for path in codexPaths {
            guard let sid = CodexParser.recountSessionID(path: path, context: scanState(path).context) else { continue }
            codex.insert(sid)
            reset.append(path)
        }
        return (claude, codex, reset)
    }

    func previewLocalRebuild(claudePaths: [String], codexPaths: [String]) -> LocalRebuildPreview {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return .init(turns: 0, sessions: 0, tokens: 0) }
        let targets = rebuildTargets(claudePaths: claudePaths, codexPaths: codexPaths)
        let sql = """
        SELECT tool, session_id, COUNT(*),
               COALESCE(SUM(input_tokens + output_tokens + CASE WHEN tool='codex' THEN 0 ELSE cache_read END),0),
               COALESCE(SUM(CASE WHEN (tool='claude' AND (event_id LIKE 'claude:%' OR event_id LIKE 'legacy-derived:claude:%'))
                                   OR (tool='codex' AND (event_id LIKE 'codex:%' OR event_id LIKE 'legacy-derived:codex:%'))
                                 THEN 1 ELSE 0 END), 0),
               COALESCE(SUM(CASE WHEN (tool='claude' AND (event_id LIKE 'claude:%' OR event_id LIKE 'legacy-derived:claude:%'))
                                   OR (tool='codex' AND (event_id LIKE 'codex:%' OR event_id LIKE 'legacy-derived:codex:%'))
                                 THEN (input_tokens + output_tokens + CASE WHEN tool='codex' THEN 0 ELSE cache_read END)
                                 ELSE 0 END), 0)
        FROM turns WHERE tool IN ('claude','codex') GROUP BY tool, session_id;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return .init(turns: 0, sessions: 0, tokens: 0) }
        defer { sqlite3_finalize(stmt) }
        var out = LocalRebuildPreview(turns: 0, sessions: 0, tokens: 0)
        while sqlite3_step(stmt) == SQLITE_ROW {
            let sid = SQLiteText.column(stmt, 1) ?? ""
            let turns = Int(sqlite3_column_int64(stmt, 2))
            let tokens = sqlite3_column_int64(stmt, 3)
            let localTurns = Int(sqlite3_column_int64(stmt, 4))
            let localTokens = sqlite3_column_int64(stmt, 5)
            let targeted = SQLiteText.column(stmt, 0) == "codex" ? targets.codex : targets.claude
            if targeted.contains(sid) && localTurns > 0 {
                out.turns += localTurns
                out.sessions += 1
                out.tokens += localTokens
                let nonLocalTurns = turns - localTurns
                let nonLocalTokens = tokens - localTokens
                if nonLocalTurns > 0 {
                    out.keptTurns += nonLocalTurns
                    out.keptTokens += nonLocalTokens
                }
            } else {
                out.keptTurns += turns
                out.keptSessions += 1
                out.keptTokens += tokens
            }
        }
        return out
    }

    func resetLocalUsage(claudePaths: [String], codexPaths: [String]) -> Bool {
        replayUsage(claude: claudePaths, codex: codexPaths, dsh: [], migration: false)
    }

    /// Clears usage/history tables without touching settings or credentials.
    /// The caller must create a protected backup first. Any failed statement
    /// rolls back; if rollback itself fails, this connection is poisoned.
    func clearAllData() -> Bool {
        let cleared: Bool = {
            lock.lock(); defer { lock.unlock() }
            guard let db else { return false }
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
                return false
            }
            let tables = [
                "turns", "sessions", "scan_state", "session_totals",
                "openrouter_snapshots", "opencodego_snapshots", "subscriptions",
                "claude_quota_samples", "quota_samples", "perf_samples", "perf_cursors",
                "deepseek_balance_samples",
                // Resets the AUTOINCREMENT counters for turns/subscriptions so
                // re-imported ids start from 1 again.
                "sqlite_sequence"
            ]
            for table in tables {
                guard sqlite3_exec(db, "DELETE FROM \(table);", nil, nil, nil) == SQLITE_OK else {
                    rollbackOrPoison()
                    return false
                }
            }
            let transientSettingsSQL = """
            DELETE FROM settings
            WHERE k IN (
              'opencode_row_watermark',
              'last_scan_heartbeat',
              'claude_quota_cache_v1',
              'claude_quota_last_attempt_ts',
              'claude_quota_backoff_until_ts',
              'or_credits_epoch',
              'deepseek_balance_epoch'
            )
            OR k GLOB 'opencode_perf_pending_*'
            OR k LIKE 'antigravity_gen_%'
            OR k LIKE 'remote_watermark_%';
            """
            guard sqlite3_exec(db, transientSettingsSQL, nil, nil, nil) == SQLITE_OK else {
                rollbackOrPoison()
                return false
            }
            guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
                rollbackOrPoison()
                return false
            }
            loadSettingsCache()
            lastBackfillAttempt = 0
            lastPruneAttempt = 0
            lastVacuumAttempt = 0
            // Deletes do not move MAX(id), so the turns key component alone would
            // not change; bump the version stamp so snapshot caches invalidate.
            // Subscriptions were wiped: mirror the subscription write paths and
            // re-notify the UI.
            bumpDataVersion()
            scanStatesCache = nil
            totalsCache = nil
            stateLock.lock(); _cacheScopeID &+= 1; stateLock.unlock()
            seriesLock.lock()
            orCreditSeries = []
            deepSeekSeries = [:]
            seriesLock.unlock()
            PerfCollector.resetCaches()
            AntigravityParser.resetCaches()
            CodexParser.resetCaches()
            return true
        }()
        if cleared {
            NotificationCenter.default.post(name: Self.didResetState, object: nil)
            NotificationCenter.default.post(name: Self.subscriptionsDidChange, object: nil)
        }
        return cleared
    }

    func backup(to destination: String, overwrite: Bool = true) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return false }
        let fm = FileManager.default
        if !overwrite {
            let descriptor = Darwin.open(destination, O_RDWR | O_CREAT | O_EXCL, 0o600)
            guard descriptor >= 0 else { return false }
            Darwin.close(descriptor)
        }
        var completed = false
        defer {
            if !overwrite && !completed { try? fm.removeItem(atPath: destination) }
        }
        // Pre-create with the private mode so the sqlite3 open never exposes
        // a umask-default (0644) file; opening without SQLITE_OPEN_CREATE
        // then cannot widen permissions either. An existing destination is
        // left untouched (export targets) — only its mode is re-asserted.
        if !fm.fileExists(atPath: destination) {
            guard fm.createFile(atPath: destination, contents: nil,
                                attributes: [.posixPermissions: 0o600]) else { return false }
        }
        var target: OpaquePointer?
        guard sqlite3_open_v2(destination, &target, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let target else {
            if let target { sqlite3_close(target) }
            return false
        }
        defer { sqlite3_close(target) }
        guard Self.copyContents(from: db, to: target) else { return false }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination)
        completed = true
        return true
    }

    func exportRedacted(to destination: String) -> Bool {
        let fm = FileManager.default
        let parent = URL(fileURLWithPath: destination).deletingLastPathComponent()
        let workspace = parent.appendingPathComponent(".tm-export-\(UUID().uuidString)")
        do {
            try fm.createDirectory(at: workspace, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
        } catch { return false }
        defer { try? fm.removeItem(at: workspace) }
        let raw = workspace.appendingPathComponent("raw.db").path
        let compact = workspace.appendingPathComponent("compact.db").path
        guard backup(to: raw) else { return false }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(raw, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            if let handle { sqlite3_close(handle) }
            return false
        }
        defer { sqlite3_close(handle) }
        // A portable usage export contains no machine-specific cursors,
        // endpoint settings or route baselines. Managed backups stay intact.
        let redact = """
        DELETE FROM settings WHERE k NOT IN ('codex_billing_mode','usage_period_mode','usage_period_week_start',
            'usage_recount_v7','cache_split_replay');
        DELETE FROM scan_state;
        DELETE FROM perf_cursors;
        DELETE FROM session_totals;
        UPDATE turns SET event_id='export:' || id, source_instance='export';
        """
        guard sqlite3_exec(handle, redact, nil, nil, nil) == SQLITE_OK else { return false }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "VACUUM INTO ?;", -1, &statement, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, (compact as NSString).utf8String, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(statement) == SQLITE_DONE else { return false }
        do { try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: compact) }
        catch { return false }
        guard DataMaintenance.isSafeExportDestination(URL(fileURLWithPath: destination), databasePath: dbPath) else {
            return false
        }
        return Darwin.rename(compact, destination) == 0
    }

    func restore(from source: String, beforeReplace: (() -> String?)? = nil) -> Bool {
        let restored: Bool = {
            lock.lock(); defer { lock.unlock() }
            guard db != nil, source != dbPath else { return false }
            let fm = FileManager.default
            let workspace = fm.temporaryDirectory.appendingPathComponent("tm-restore-\(UUID().uuidString)")
            do {
                try fm.createDirectory(at: workspace, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
            } catch { return false }
            defer { try? fm.removeItem(at: workspace) }
            let candidatePath = workspace.appendingPathComponent("candidate.db").path
            guard Self.copySQLite(from: source, to: candidatePath) else {
                NSLog("[ToastMonitor] restore candidate copy failed")
                return false
            }
            let candidate = Database()
            candidate.dbPath = candidatePath
            var inspection: OpaquePointer?
            guard sqlite3_open_v2(candidatePath, &inspection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
                if let inspection { sqlite3_close(inspection) }
                return false
            }
            candidate.db = inspection
            let version = candidate.userVersion()
            let tablesExist = Self.preMigrationRestoreTables.allSatisfy { !candidate.columnTypes(in: $0).isEmpty }
            candidate.close()
            guard (0...Self.schemaVersion).contains(version), tablesExist else {
                NSLog("[ToastMonitor] restore source rejected: schema=%d tables=%d", version, tablesExist)
                return false
            }
            candidate.openAt(candidatePath)
            defer { candidate.close() }
            let reference = Database.testInstance(path: workspace.appendingPathComponent("reference.db").path)
            defer { reference.close() }
            guard candidate.isUsable(comparedTo: reference) else { return false }
            candidate.close()

            // Always stage an uncompressed SQLite copy inside `workspace` for
            // in-place rollback: `beforeReplace` (DataMaintenance) returns a
            // compressed `.db.lzfse` archive that sqlite3_open_v2 cannot read.
            let rollbackPath = workspace.appendingPathComponent("pre-restore-rollback.db").path
            guard backup(to: rollbackPath) else { return false }
            if let beforeReplace {
                guard beforeReplace() != nil else { return false }
            } else {
                let recovery = dbPath + ".pre-restore-\(UUID().uuidString).db"
                guard backup(to: recovery) else { return false }
            }
            guard replaceContents(from: candidatePath) else {
                NSLog("[ToastMonitor] restore replacement failed")
                return false
            }
            close()
            openLocked(dbPath, verifyRollup: true)
            guard isUsable(comparedTo: reference) else {
                if db != nil {
                    let replaced = replaceContents(from: rollbackPath)
                    close()
                    if !replaced {
                        Self.replaceFilesFromRollback(rollbackPath: rollbackPath, dbPath: dbPath)
                    }
                } else {
                    Self.replaceFilesFromRollback(rollbackPath: rollbackPath, dbPath: dbPath)
                }
                openLocked(dbPath, verifyRollup: true)
                return false
            }
            bumpDataVersion()
            stateLock.lock(); _cacheScopeID &+= 1; stateLock.unlock()
            PerfCollector.resetCaches()
            AntigravityParser.resetCaches()
            CodexParser.resetCaches()
            return true
        }()
        if restored {
            NotificationCenter.default.post(name: Self.didResetState, object: nil)
            NotificationCenter.default.post(name: Self.subscriptionsDidChange, object: nil)
        }
        return restored
    }

    private static func replaceFilesFromRollback(rollbackPath: String, dbPath: String) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rollbackPath) else { return }
        let staged = dbPath + ".rollback-\(UUID().uuidString)"
        guard (try? fm.copyItem(atPath: rollbackPath, toPath: staged)) != nil else { return }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged)
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(atPath: dbPath + suffix)
        }
        if Darwin.rename(staged, dbPath) != 0 {
            try? fm.removeItem(atPath: staged)
        }
    }

    private static let preMigrationRestoreTables = ["turns", "sessions", "scan_state", "session_totals",
                                                    "openrouter_snapshots", "opencodego_snapshots", "subscriptions", "settings"]
    private static let restoreTables = ["turns", "sessions", "scan_state", "session_totals",
                                        "openrouter_snapshots", "opencodego_snapshots", "subscriptions", "settings",
                                        "claude_quota_samples", "perf_samples", "perf_cursors", "deepseek_balance_samples"]

    private struct ColumnMeta {
        let type: String
        let notNull: Bool
        let hasDefault: Bool
    }

    private func columnInfo(in table: String) -> [String: ColumnMeta] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &statement, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(statement) }
        var columns: [String: ColumnMeta] = [:]
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let name = SQLiteText.column(statement, 1) else { continue }
            columns[name] = ColumnMeta(
                type: (SQLiteText.column(statement, 2) ?? "").uppercased(),
                notNull: sqlite3_column_int(statement, 3) != 0,
                hasDefault: sqlite3_column_type(statement, 4) != SQLITE_NULL
            )
        }
        return columns
    }

    private func columnTypes(in table: String) -> [String: String] {
        columnInfo(in: table).mapValues(\.type)
    }

    private func isUsable(comparedTo reference: Database) -> Bool {
        guard db != nil, !startupHadError, userVersion() == Self.schemaVersion else {
            NSLog("[ToastMonitor] restore readiness failed: open=%d startupError=%d schema=%d", db != nil, startupHadError, userVersion())
            return false
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA integrity_check;", -1, &statement, nil) == SQLITE_OK else { return false }
        let valid = sqlite3_step(statement) == SQLITE_ROW
            && SQLiteText.column(statement, 0) == "ok"
        sqlite3_finalize(statement)
        guard valid else { return false }
        for table in Self.restoreTables {
            let expected = reference.columnInfo(in: table)
            let actual = columnInfo(in: table)
            guard !expected.isEmpty, expected.allSatisfy({ actual[$0.key]?.type == $0.value.type }) else {
                NSLog("[ToastMonitor] restore schema mismatch: %@", table)
                return false
            }
            // Any extra NOT NULL column without a default would cause inserts to fail.
            guard actual.allSatisfy({ expected[$0.key] != nil || !$0.value.notNull || $0.value.hasDefault }) else {
                NSLog("[ToastMonitor] restore unexpected required column in %@", table)
                return false
            }
            let query = "SELECT \(expected.keys.sorted().joined(separator: ",")) FROM \(table) LIMIT 0;"
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return false }
            let ready = sqlite3_step(statement) == SQLITE_DONE
            sqlite3_finalize(statement)
            guard ready else { return false }
        }
        return true
    }

    private static func copySQLite(from source: String, to destination: String) -> Bool {
        guard let origin = SQLiteReadOnly.open(source) else { return false }
        defer { sqlite3_close(origin) }
        guard sqlite3_exec(origin, "PRAGMA query_only=ON;", nil, nil, nil) == SQLITE_OK else { return false }
        guard FileManager.default.createFile(atPath: destination, contents: nil,
                                             attributes: [.posixPermissions: 0o600]) else { return false }
        var target: OpaquePointer?
        guard sqlite3_open_v2(destination, &target, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            if let target { sqlite3_close(target) }
            return false
        }
        defer { sqlite3_close(target) }
        return copyContents(from: origin, to: target)
    }

    private func replaceContents(from source: String) -> Bool {
        guard let db else { return false }
        guard let origin = SQLiteReadOnly.open(source) else { return false }
        defer { sqlite3_close(origin) }
        guard sqlite3_exec(origin, "PRAGMA query_only=ON;", nil, nil, nil) == SQLITE_OK else { return false }
        return Self.copyContents(from: origin, to: db)
    }

    private static func copyContents(from origin: OpaquePointer?, to target: OpaquePointer?) -> Bool {
        guard let backup = sqlite3_backup_init(target, "main", origin, "main") else { return false }
        var step: Int32
        var retries = 0
        repeat {
            step = sqlite3_backup_step(backup, -1)
            if step == SQLITE_BUSY || step == SQLITE_LOCKED {
                if retries >= 100 { break }
                retries += 1
                sqlite3_sleep(10)
            }
        } while step == SQLITE_BUSY || step == SQLITE_LOCKED
        let finish = sqlite3_backup_finish(backup)
        if step != SQLITE_DONE || finish != SQLITE_OK {
            NSLog("[ToastMonitor] SQLite snapshot failed: step=%d finish=%d target=%s origin=%s",
                  step, finish, sqlite3_errmsg(target), sqlite3_errmsg(origin))
        }
        return step == SQLITE_DONE && finish == SQLITE_OK
    }

    /// Sanitized diagnostics: table counts, model distribution, cost quality,
    /// settings KEY NAMES ONLY (never values — no secrets leave the device).
    func diagnosticsSummary() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return ["error": "db not open"] }
        var out: [String: Any] = [:]
        func count(_ table: String) -> Int {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(table);", -1, &stmt, nil) == SQLITE_OK else { return -1 }
            var n = 0
            if sqlite3_step(stmt) == SQLITE_ROW { n = Int(sqlite3_column_int64(stmt, 0)) }
            sqlite3_finalize(stmt)
            return n
        }
        out["turns"] = count("turns")
        out["sessions"] = count("sessions")
        out["subscriptions"] = count("subscriptions")
        out["or_snapshots"] = count("openrouter_snapshots")
        out["go_snapshots"] = count("opencodego_snapshots")
        out["scan_state_entries"] = count("scan_state")
        out["user_version"] = userVersion()

        var stmt: OpaquePointer?
        var models: [[String: Any]] = []
        if sqlite3_prepare_v2(db, "SELECT COALESCE(model,'(nil)'), COUNT(*) FROM turns GROUP BY model ORDER BY 2 DESC LIMIT 10;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                models.append(["model": SQLiteText.column(stmt, 0) ?? "(nil)",
                               "count": Int(sqlite3_column_int64(stmt, 1))])
            }
            sqlite3_finalize(stmt)
        }
        out["top_models"] = models

        var quality: [String: Int] = [:]
        if sqlite3_prepare_v2(db, "SELECT cost_quality, COUNT(*) FROM turns GROUP BY cost_quality;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                quality[SQLiteText.column(stmt, 0) ?? ""] = Int(sqlite3_column_int64(stmt, 1))
            }
            sqlite3_finalize(stmt)
        }
        out["cost_quality"] = quality

        var rawKeys: [String] = []
        if sqlite3_prepare_v2(db, "SELECT k FROM settings ORDER BY k;", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let key = SQLiteText.column(stmt, 0) { rawKeys.append(key) }
            }
            sqlite3_finalize(stmt)
        }
        var redactedKeys: [String] = []
        var hermesRoutesCount = 0
        var antigravityGenCount = 0
        for key in rawKeys {
            if key.hasPrefix("hm_d|") {
                hermesRoutesCount += 1
            } else if key.hasPrefix("antigravity_gen_") {
                antigravityGenCount += 1
            } else {
                redactedKeys.append(key)
            }
        }
        if hermesRoutesCount > 0 { redactedKeys.append("hm_d|<redacted> (\(hermesRoutesCount) keys)") }
        if antigravityGenCount > 0 { redactedKeys.append("antigravity_gen_<redacted> (\(antigravityGenCount) keys)") }
        out["settings_keys"] = redactedKeys // names/summaries only, never values or URLs/session IDs
        return out
    }

    // MARK: - helpers

    private func colStr(_ stmt: OpaquePointer?, _ idx: Int32) -> String? {
        SQLiteText.column(stmt, idx)
    }

    private func startOfDay(daysAgo: Int, now: Date = Date()) -> Int64 {
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        guard let day = cal.date(byAdding: .day, value: -daysAgo, to: today) else {
            return Int64(today.timeIntervalSince1970)
        }
        return Int64(day.timeIntervalSince1970)
    }

    func lastScanTime() -> Int64 {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT MAX(last_scan) FROM scan_state;", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        var out: Int64 = 0
        if sqlite3_step(stmt) == SQLITE_ROW { out = sqlite3_column_int64(stmt, 0) }
        sqlite3_finalize(stmt)
        // CollectorEngine stamps a heartbeat on every scan (idle or not);
        // take the newer of the two so the UI reports real freshness.
        let beat = Int64(setting("last_scan_heartbeat") ?? "0") ?? 0
        return max(out, beat)
    }

    /// Cheap data-version stamp: every write that changes a snapshot (turns,
    /// quota snapshots, subscriptions, scan heartbeat) shows up in a count or
    /// max timestamp, so snapshot caches recompute only when it changes.
    /// Includes the local date so "today" rolls over at midnight.
    /// turns uses MAX(id) (O(1)) rather than COUNT(*): inserts grow it but
    /// deletes do not, so clearAllData/resetLocalUsage/restore must bump
    /// `data_version` explicitly.
    /// When the first turn was recorded, or nil with no turns.
    func firstTurnTs() -> Int64? {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT MIN(ts) FROM turns;", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_type(stmt, 0) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(stmt, 0)
    }

    func hasTurnsAfter(_ ts: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM turns WHERE ts > ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, ts)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    func dataVersionKey() -> String {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return "closed" }
        var stmt: OpaquePointer?
        let sql = """
        SELECT (SELECT COALESCE(MAX(id),0) || ':' || COALESCE(MAX(ts),0) FROM turns)
            || '|' || (SELECT COUNT(*) || ':' || COALESCE(MAX(ts),0) FROM opencodego_snapshots)
            || '|' || (SELECT COUNT(*) || ':' || COALESCE(MAX(ts),0) FROM openrouter_snapshots)
            || '|' || (SELECT COUNT(*) || ':' || COALESCE(MAX(ts),0) FROM deepseek_balance_samples)
            || '|' || (SELECT COUNT(*) || ':' || COALESCE(MAX(id),0) FROM subscriptions)
            || '|' || (SELECT COUNT(*) || ':' || COALESCE(MAX(ts),0) FROM claude_quota_samples)
            || '|' || COALESCE((SELECT v FROM settings WHERE k='or_credits_epoch'), '0')
            || '|' || COALESCE((SELECT v FROM settings WHERE k='deepseek_balance_epoch'), '0')
            || '|' || (SELECT COALESCE(MAX(CAST(v AS INTEGER)),0) FROM settings WHERE k='last_scan_heartbeat')
            || '|' || (SELECT COALESCE(MAX(CAST(v AS INTEGER)),0) FROM settings WHERE k='data_version')
            || '|' || (SELECT strftime('%Y%m%d', 'now', 'localtime'));
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return "err" }
        var out = "err"
        if sqlite3_step(stmt) == SQLITE_ROW, let cstr = sqlite3_column_text(stmt, 0) {
            out = String(cString: cstr)
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Bumps `data_version` for writes that change neither COUNT nor MAX(id)
    /// (updates, deletes), so snapshot caches invalidate.
    private func bumpDataVersion() {
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = """
        INSERT INTO settings (k, v) VALUES ('data_version', '1')
        ON CONFLICT(k) DO UPDATE SET v = CAST(v AS INTEGER) + 1;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    // MARK: - Aggregate rollup

    /// `turn_rollup` holds per-15-minute sums of `turns`, so period totals
    /// read a few thousand pre-summed rows instead of every turn ever
    /// recorded. SQLite triggers maintain it on every INSERT/UPDATE/DELETE,
    /// so no Swift write path can forget to update it. 15 minutes divides
    /// every real UTC offset, so each bucket lies inside one local day and
    /// day grouping stays exact in any time zone.
    static let rollupBucketSeconds: Int64 = 900
    /// Bump when the rollup table or trigger definitions change.
    private static let rollupSchemaVersion = "7"

    /// Test hook: false routes every aggregate through raw `turns` rows, the
    /// reference the rollup path must match exactly.
    var aggregatesUseRollup = true

    /// Grouping key of a `turns` row (qualified by `row`, e.g. NEW/OLD).
    private static func rollupKey(_ row: String) -> [String] {
        ["\(row).ts - ((\(row).ts % 900) + 900) % 900",
         "\(row).tool",
         "COALESCE(\(row).model, '')",
         "\(row).model IS NULL",
         "\(row).cost_quality",
         "COALESCE(lower(trim(\(row).provider)) = 'deepseek', 0)",
         "COALESCE(lower(trim(\(row).provider)) = 'openrouter', 0)",
         "CASE WHEN \(row).tool = 'codex' AND \(row).input_tokens < \(row).cache_read THEN 1 ELSE 0 END",
         longPromptSQL(row)]
    }

    /// Whether a row's prompt is in its model's long tier. It is part of the
    /// key because a sum of many prompts cannot tell afterwards. Limited to the
    /// models that have a tier, so other rows do not split. Same prompt as
    /// `Pricing.estimate`: Codex input already includes its cache reads.
    private static func longPromptSQL(_ row: String) -> String {
        let prompt = """
        CASE WHEN \(row).tool = 'codex' THEN MAX(\(row).input_tokens, \(row).cache_read) \
        ELSE \(row).input_tokens + \(row).cache_read END + \(row).cache_write
        """
        let longContext = """
        ((\(row).model LIKE '%gpt-6.3-astra%' OR \(row).model LIKE '%gpt-6.2-astra%' \
        OR \(row).model LIKE '%gpt-6.1-sol%' OR \(row).model LIKE '%gpt-6.1-terra%' \
        OR \(row).model LIKE '%gpt-6-astra%' OR \(row).model LIKE '%gpt-6-sol%' OR \(row).model LIKE '%gpt-6-luna%' \
        OR \(row).model LIKE '%gpt-5.6%' OR \(row).model LIKE '%gpt-5.5%' OR \(row).model LIKE '%gpt-5.4%') \
        AND \(row).model NOT LIKE '%mini%' AND \(row).model NOT LIKE '%nano%' AND \(row).model NOT LIKE '%cyber%')
        """
        return """
        COALESCE(((\(row).model LIKE '%haiku-5-5%' OR \(row).model LIKE '%haiku-5.5%') \
        AND \(prompt) > \(Pricing.longPromptThreshold)) \
        OR (\(longContext) AND \(prompt) > \(Pricing.longContextThreshold)), 0)
        """
    }

    /// `cache_write_1h` is NULL until known, and sums treat that as zero.
    private static func rollupValue(_ row: String, _ column: String) -> String {
        column == "cache_write_1h" ? "COALESCE(\(row).\(column), 0)" : "\(row).\(column)"
    }

    private static let rollupKeyColumns = ["bucket", "tool", "model", "model_null", "cost_quality", "deepseek", "openrouter", "codex_clamped", "long_prompt"]
    private static let rollupSumColumns = ["input_tokens", "output_tokens", "cache_read", "cache_write", "cost", "cache_write_1h"]

    private static func rollupMatch(_ row: String) -> String {
        zip(rollupKeyColumns, rollupKey(row)).map { "\($0) = (\($1))" }.joined(separator: " AND ")
    }

    private static func rollupAdd(_ row: String) -> String {
        let columns = (rollupKeyColumns + rollupSumColumns + ["n"]).joined(separator: ", ")
        let values = (rollupKey(row) + rollupSumColumns.map { rollupValue(row, $0) } + ["1"]).joined(separator: ", ")
        let updates = (rollupSumColumns + ["n"]).map { "\($0) = \($0) + excluded.\($0)" }.joined(separator: ", ")
        return """
        INSERT INTO turn_rollup (\(columns)) VALUES (\(values))
          ON CONFLICT(\(rollupKeyColumns.joined(separator: ", "))) DO UPDATE SET \(updates);
        """
    }

    private static func rollupRemove(_ row: String) -> String {
        let updates = (rollupSumColumns.map { "\($0) = \($0) - \(rollupValue(row, $0))" } + ["n = n - 1"])
            .joined(separator: ", ")
        return """
        UPDATE turn_rollup SET \(updates) WHERE \(rollupMatch(row));
        DELETE FROM turn_rollup WHERE \(rollupMatch(row)) AND n <= 0;
        """
    }

    private static var rollupSchemaSQL: String {
        let watched = (["ts", "tool", "model", "provider", "cost_quality"] + rollupSumColumns)
            .joined(separator: ", ")
        return """
        CREATE TABLE turn_rollup (
          bucket INTEGER NOT NULL,
          tool TEXT NOT NULL,
          model TEXT NOT NULL,
          model_null INTEGER NOT NULL,
          cost_quality TEXT NOT NULL,
          deepseek INTEGER NOT NULL,
          openrouter INTEGER NOT NULL,
          codex_clamped INTEGER NOT NULL,
          long_prompt INTEGER NOT NULL,
          input_tokens INTEGER NOT NULL,
          output_tokens INTEGER NOT NULL,
          cache_read INTEGER NOT NULL,
          cache_write INTEGER NOT NULL,
          cost REAL NOT NULL,
          cache_write_1h INTEGER NOT NULL,
          n INTEGER NOT NULL,
          PRIMARY KEY (\(rollupKeyColumns.joined(separator: ", ")))
        ) WITHOUT ROWID;
        CREATE TRIGGER turn_rollup_insert AFTER INSERT ON turns BEGIN
        \(rollupAdd("NEW"))
        END;
        CREATE TRIGGER turn_rollup_delete AFTER DELETE ON turns BEGIN
        \(rollupRemove("OLD"))
        END;
        CREATE TRIGGER turn_rollup_update AFTER UPDATE OF \(watched) ON turns BEGIN
        \(rollupRemove("OLD"))
        \(rollupAdd("NEW"))
        END;
        """
    }

    private static var rollupRebuildSQL: String {
        let key = rollupKey("turns")
        let groups = (1...key.count).map(String.init).joined(separator: ", ")
        return """
        DELETE FROM turn_rollup;
        INSERT INTO turn_rollup (\((rollupKeyColumns + rollupSumColumns + ["n"]).joined(separator: ", ")))
        SELECT \(key.joined(separator: ", ")), \(rollupSumColumns.map { "SUM(\(rollupValue("turns", $0)))" }.joined(separator: ", ")), COUNT(*)
        FROM turns GROUP BY \(groups);
        """
    }

    private func execRollupSQL(_ sql: String) -> Bool {
        guard let db else { return false }
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            if let err { NSLog("[ToastMonitor] rollup SQL error: %s", err); sqlite3_free(err) }
            return false
        }
        return true
    }

    /// Lightweight signature of `turns` metadata + `turn_rollup` totals so
    /// unchanged reopens skip the full-table `rollupMismatchCount()` scan while
    /// still catching external edits or writes since the last verification.
    private func rollupVerificationSignature() -> String? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        let sql = """
        SELECT (SELECT COUNT(*) || ':' || COALESCE(MAX(id), 0) FROM turns)
            || '|' || COALESCE((SELECT v FROM settings WHERE k='data_version'), '0')
            || '|' || (SELECT COUNT(*) || ':' || COALESCE(SUM(n), 0) || ':' || COALESCE(SUM(input_tokens), 0)
                           || ':' || COALESCE(SUM(output_tokens), 0) || ':' || COALESCE(SUM(cache_read), 0)
                           || ':' || COALESCE(SUM(cache_write), 0) FROM turn_rollup);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let raw = SQLiteText.column(stmt, 0) else { return nil }
        return "\(Self.rollupSchemaVersion)|\(raw)"
    }

    /// Installs the rollup on first run or after a definition change, and
    /// otherwise checks it against `turns`, rebuilding on any mismatch.
    private func ensureRollup(forceVerify: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return }
        aggregatesUseRollup = true
        if setting("turn_rollup_schema") != Self.rollupSchemaVersion || !rollupTriggersPresent() {
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
                aggregatesUseRollup = false
                return
            }
            let ok = execRollupSQL("""
                DROP TRIGGER IF EXISTS turn_rollup_insert;
                DROP TRIGGER IF EXISTS turn_rollup_delete;
                DROP TRIGGER IF EXISTS turn_rollup_update;
                DROP TABLE IF EXISTS turn_rollup;
                """)
                && execRollupSQL(Self.rollupSchemaSQL)
                && execRollupSQL(Self.rollupRebuildSQL)
                && setSetting("turn_rollup_schema", Self.rollupSchemaVersion)
            if !ok || sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK {
                rollbackOrPoison()
                settingsCache.set("turn_rollup_schema", nil)
                aggregatesUseRollup = false
                NSLog("[ToastMonitor] rollup install failed; aggregates read raw turns")
            } else {
                settingsCache.set("turn_rollup_schema", Self.rollupSchemaVersion)
                if let sig = rollupVerificationSignature() {
                    _ = setSetting("turn_rollup_verified", sig)
                }
            }
            return
        }
        if !forceVerify, let sig = rollupVerificationSignature(),
           setting("turn_rollup_verified") == sig {
            return
        }
        let mismatches = rollupMismatchCount()
        guard mismatches != 0 else {
            if let sig = rollupVerificationSignature() {
                _ = setSetting("turn_rollup_verified", sig)
            }
            return
        }
        NSLog("[ToastMonitor] rollup drift in %d groups; rebuilding", mismatches)
        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            aggregatesUseRollup = false
            return
        }
        if !execRollupSQL(Self.rollupRebuildSQL) || sqlite3_exec(db, "COMMIT;", nil, nil, nil) != SQLITE_OK {
            rollbackOrPoison()
            aggregatesUseRollup = false
        } else if let sig = rollupVerificationSignature() {
            _ = setSetting("turn_rollup_verified", sig)
        }
    }

    private func rollupTriggersPresent() -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        let sql = """
        SELECT COUNT(*) FROM sqlite_master
        WHERE (type='trigger' AND name IN ('turn_rollup_insert','turn_rollup_delete','turn_rollup_update'))
           OR (type='table' AND name='turn_rollup');
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_int(stmt, 0) == 4
    }

    /// Number of rollup groups whose sums differ from the raw `turns` rows
    /// (0 = consistent, -1 = check failed). Cost is REAL, so it is compared
    /// with a tolerance far below one displayed cent.
    func rollupMismatchCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return -1 }
        let keys = Self.rollupKeyColumns.joined(separator: ", ")
        let rawKey = zip(Self.rollupKey("turns"), Self.rollupKeyColumns)
            .map { "\($0) AS \($1)" }.joined(separator: ", ")
        let sums = Self.rollupSumColumns
        let sql = """
        SELECT COUNT(*) FROM (
          SELECT \(sums.map { "SUM(\($0)) AS \($0)" }.joined(separator: ", ")), SUM(n) AS n FROM (
            SELECT \(rawKey), \(sums.map { "\(Self.rollupValue("turns", $0)) AS \($0)" }.joined(separator: ", ")), 1 AS n FROM turns
            UNION ALL
            SELECT \(keys), \(sums.map { "-\($0)" }.joined(separator: ", ")), -n FROM turn_rollup
          ) GROUP BY \(keys)
        ) WHERE n <> 0 OR input_tokens <> 0 OR output_tokens <> 0
             OR cache_read <> 0 OR cache_write <> 0 OR cache_write_1h <> 0 OR abs(cost) > 1e-6;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return -1 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : -1
    }

    /// Row source for aggregates over ts in [?3, ?4]: whole buckets in
    /// [?1, ?2) come from `turn_rollup`, the partial edges from raw `turns`.
    /// When the rollup is disabled (or failed to install), reads raw `turns`
    /// directly without touching `turn_rollup`.
    private var usageSource: String {
        let rawCols = """
        SELECT ts - ((ts % 900) + 900) % 900 AS bucket, tool, model, cost_quality,
               COALESCE(lower(trim(provider)) = 'deepseek', 0) AS deepseek,
               COALESCE(lower(trim(provider)) = 'openrouter', 0) AS openrouter,
               CASE WHEN tool = 'codex' AND input_tokens < cache_read THEN 1 ELSE 0 END AS codex_clamped,
               input_tokens, output_tokens, cache_read, cache_write, cost, 1 AS n,
               COALESCE(cache_write_1h, 0) AS cache_write_1h, \(Self.longPromptSQL("turns")) AS long_prompt
        FROM turns
        """
        guard aggregatesUseRollup else {
            return "\(rawCols) WHERE ts >= ?3 AND ts <= ?4 AND ?1 IS NOT NULL AND ?2 IS NOT NULL"
        }
        return """
        SELECT bucket, tool, CASE WHEN model_null THEN NULL ELSE model END AS model,
               cost_quality, deepseek, openrouter, codex_clamped, input_tokens, output_tokens, cache_read, cache_write, cost, n,
               cache_write_1h, long_prompt
        FROM turn_rollup WHERE bucket >= ?1 AND bucket < ?2
        UNION ALL
        \(rawCols) WHERE ts >= ?3 AND ts < ?1
        UNION ALL
        \(rawCols) WHERE ts >= ?2 AND ts <= ?4
        """
    }

    /// Whole-bucket span [lo, hi) inside [from, to]. With no whole bucket
    /// (or the rollup disabled) both are to+1, so the raw branch covers all.
    static func rollupSpan(from: Int64, to: Int64, useRollup: Bool = true) -> (lo: Int64, hi: Int64) {
        let b = rollupBucketSeconds
        let from = max(min(from, Int64.max / 4), -(Int64.max / 4))
        let to = max(min(to, Int64.max / 4), -(Int64.max / 4))
        func floorBucket(_ x: Int64) -> Int64 { x - ((x % b) + b) % b }
        let lo = floorBucket(from) == from ? from : floorBucket(from) + b
        let hi = floorBucket(to + 1)
        guard useRollup, lo < hi else { return (to + 1, to + 1) }
        return (lo, hi)
    }

    // MARK: - Performance samples

    /// Merges samples into perf_samples: the first non-null request/first-token
    /// time wins, the last-token time and token count only grow.
    @discardableResult
    func upsertPerfSamples(_ samples: [PerfSample]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !samples.isEmpty else { return true }
        guard let db else { return false }
        let sql = """
        INSERT INTO perf_samples (tool, key, model, request_ms, first_ms, last_ms, output_tokens)
        VALUES (?,?,?,?,?,?,?)
        ON CONFLICT(tool, key) DO UPDATE SET
          model = COALESCE(model, excluded.model),
          request_ms = COALESCE(request_ms, excluded.request_ms),
          first_ms = COALESCE(first_ms, excluded.first_ms),
          last_ms = CASE WHEN last_ms IS NULL THEN excluded.last_ms
                         WHEN excluded.last_ms IS NULL THEN last_ms
                         ELSE MAX(last_ms, excluded.last_ms) END,
          output_tokens = MAX(output_tokens, excluded.output_tokens)
        WHERE (model IS NULL AND excluded.model IS NOT NULL)
           OR (request_ms IS NULL AND excluded.request_ms IS NOT NULL)
           OR (first_ms IS NULL AND excluded.first_ms IS NOT NULL)
           OR (excluded.last_ms IS NOT NULL AND (last_ms IS NULL OR excluded.last_ms > last_ms))
           OR excluded.output_tokens > output_tokens;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            markTransactionWriteFailure()
            return false
        }
        defer { sqlite3_finalize(stmt) }
        func bind(_ index: Int32, _ value: Int64?) {
            if let value { sqlite3_bind_int64(stmt, index, value) } else { sqlite3_bind_null(stmt, index) }
        }
        var ok = true
        var changed = false
        for s in samples {
            sqlite3_bind_text(stmt, 1, (s.tool.rawValue as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 2, (s.key as NSString).utf8String, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(stmt, 3, (s.model as NSString?)?.utf8String ?? nil, -1, SQLITE_TRANSIENT)
            bind(4, s.requestMs)
            bind(5, s.firstTokenMs)
            bind(6, s.lastMs)
            sqlite3_bind_int64(stmt, 7, s.outputTokens)
            if sqlite3_step(stmt) != SQLITE_DONE {
                ok = false
                markTransactionWriteFailure()
            } else if sqlite3_changes(db) > 0 { changed = true }
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        if ok && changed { bumpDataVersion() }
        return ok
    }

    /// Calls whose first token was never seen (no streamed timing) can never
    /// become measurable once their response has been fully read.
    func pruneIncompletePerfSamples(before cutoffMs: Int64) {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return }
        var stmt: OpaquePointer?
        let sql = "DELETE FROM perf_samples WHERE first_ms IS NULL AND COALESCE(last_ms, request_ms, 0) < ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_int64(stmt, 1, cutoffMs)
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    func perfCursor(_ source: String) -> (size: Int64, identity: Int64)? {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT size, identity FROM perf_cursors WHERE source=?;", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (source as NSString).utf8String, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return (sqlite3_column_int64(stmt, 0), sqlite3_column_int64(stmt, 1))
    }

    @discardableResult
    func setPerfCursor(_ source: String, size: Int64, identity: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return false }
        var stmt: OpaquePointer?
        let sql = "INSERT INTO perf_cursors (source, size, identity) VALUES (?,?,?) ON CONFLICT(source) DO UPDATE SET size=excluded.size, identity=excluded.identity;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            markTransactionWriteFailure()
            return false
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, (source as NSString).utf8String, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(stmt, 2, size)
        sqlite3_bind_int64(stmt, 3, identity)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            markTransactionWriteFailure()
            return false
        }
        return true
    }

    /// Measured calls of the last `days` days. Time to first token needs the
    /// request time; speed needs enough output to outweigh timing granularity.
    func perfPoints(days: Int) -> [PerfPoint] {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return [] }
        let sinceMs = startOfDay(daysAgo: max(days - 1, 0)) * 1000
        let sql = """
        SELECT CAST(strftime('%Y%m%d', first_ms / 1000, 'unixepoch', 'localtime') AS INTEGER),
               tool, COALESCE(NULLIF(model, ''), '(unknown)'),
               CASE WHEN request_ms IS NOT NULL AND first_ms > request_ms
                         AND first_ms - request_ms < 300000
                    THEN first_ms - request_ms END,
               CASE WHEN output_tokens >= ? AND last_ms - first_ms >= ?
                    THEN output_tokens * 1000.0 / (last_ms - first_ms) END,
               CASE WHEN output_tokens >= ? AND request_ms IS NOT NULL
                         AND first_ms >= request_ms
                         AND first_ms - request_ms < 300000
                         AND last_ms >= first_ms
                         AND last_ms - request_ms >= ?
                    THEN output_tokens * 1000.0 / (last_ms - request_ms) END
        FROM perf_samples
        WHERE first_ms >= ? AND COALESCE(model, '') <> '<synthetic>';
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, PerfStats.minOutputTokens)
        sqlite3_bind_int64(stmt, 2, PerfStats.minGenerationMs)
        sqlite3_bind_int64(stmt, 3, PerfStats.minOutputTokens)
        sqlite3_bind_int64(stmt, 4, PerfStats.minGenerationMs)
        sqlite3_bind_int64(stmt, 5, sinceMs)
        var out: [PerfPoint] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let rawTTFT = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 3)
            let ttft = rawTTFT.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            let rawTPS = sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 4)
            let tps = rawTPS.flatMap { $0.isFinite && $0 > 0 && $0 <= 1_000_000 ? $0 : nil }
            let rawE2ETPS = sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 5)
            let e2eTPS = rawE2ETPS.flatMap { $0.isFinite && $0 > 0 && $0 <= 1_000_000 ? $0 : nil }
            guard ttft != nil || tps != nil || e2eTPS != nil else { continue }
            out.append(PerfPoint(day: sqlite3_column_int64(stmt, 0),
                                 tool: SQLiteText.column(stmt, 1) ?? "",
                                 model: SQLiteText.column(stmt, 2) ?? "",
                                 ttftMs: ttft, tokensPerSecond: tps,
                                 endToEndTokensPerSecond: e2eTPS))
        }
        return out
    }

    private func bindUsageRange(_ stmt: OpaquePointer?, from: Int64, to: Int64) {
        let to = min(to, Int64.max / 4)
        let span = Self.rollupSpan(from: from, to: to, useRollup: aggregatesUseRollup)
        sqlite3_bind_int64(stmt, 1, span.lo)
        sqlite3_bind_int64(stmt, 2, span.hi)
        sqlite3_bind_int64(stmt, 3, from)
        sqlite3_bind_int64(stmt, 4, to)
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Backing store for Database.settingsCache: a plain dictionary behind its
/// own lock, deliberately separate from Database's own `lock` (the SQLite
/// write mutex) so a settings read can never block on — or be blocked by —
/// a long-running write transaction.
private final class SettingsCacheStore: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    func load(_ pairs: [(String, String)]) {
        lock.lock(); defer { lock.unlock() }
        values = Dictionary(pairs, uniquingKeysWith: { _, new in new })
    }

    func get(_ key: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return values[key]
    }

    func set(_ key: String, _ value: String?) {
        lock.lock(); defer { lock.unlock() }
        if let value {
            values[key] = value
        } else {
            values.removeValue(forKey: key)
        }
    }
}
