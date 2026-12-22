# Database Backup & Migration Strategy

Version: 2026-08-09

## 1. Current state

- Real DB: `~/Library/Application Support/ToastMonitor/toastmonitor.db` (WAL, `user_version = 8`).
- Contains: `turns`, `sessions`, `scan_state`, `session_totals`, `openrouter_snapshots`, `opencodego_snapshots` (no longer written), `subscriptions`, `settings`, `claude_quota_samples`, `turn_rollup`, `perf_samples`, `perf_cursors`, `deepseek_balance_samples`.
- Migrations must never delete or reset the user's database; when the user explicitly starts a rebuild, a protected backup must be created first and rolled back on failure.

## 2. Backup & restore

- The app's backup directory is `~/Library/Application Support/ToastMonitor/Backups/` with directory permissions 0700; compressed backup files (`.db.lzfse`) are 0600 (written via temp file and atomically renamed after header/footer verification).
- `DataMaintenance.createBackup(label:)` uses an online SQLite backup snapshot and keeps the 4 most recent weekly backups plus 10 operation backups (pre-rebuild and pre-restore backups included); `exportDatabase(to:)` exports a full snapshot and sets the target file to 0600.
- A protected backup is always created before a rebuild or restore; on failure the original database is never further modified.

## 3. Manual diagnostics

Export/diagnostic files go to a user-chosen path with permissions kept at 0600; exports never include Keychain keys/cookies and never record prompts.

## 4. Migration mechanism

- Each `PRAGMA user_version` step runs in its own `BEGIN IMMEDIATE` transaction (`migrationStep`), version stamp included, so a failed step is rolled back and retried on the next start.
- A new table goes into `ensureBaseTables`, which also recreates tables an old store lacks. A new column goes into the table there and into a step with the idempotent `ensureColumn`. The database uses a recursive lock so migration/collection transactions can call it safely. The `turns` legacy unique-constraint rebuild and event-index creation run together in one `BEGIN IMMEDIATE` transaction.
- Replay of each historical version should start the app against an old-schema copy and verify `user_version`, key tables and duplicate-event counts; CI's migration replay gate covers representative old versions.
