import Foundation
import Combine
import CryptoKit
import Darwin

/// Pulls Antigravity's conversation databases from another computer (for
/// example a Steam Deck) over SSH, so its usage counts like this Mac's.
///
/// rsync copies only files that changed into a private mirror under
/// Application Support; the collector then scans that mirror with the same
/// parser as the local folder. Nothing runs on the other computer besides
/// sshd and rsync, and nothing there is written. SSH uses the user's own
/// keys and ~/.ssh/config; this app never handles a password.
///
/// Turns from the mirror carry `sourceInstance` "ssh:<digest>". Antigravity
/// response ids are global, so a conversation seen on both machines still
/// counts once.
final class AntigravityRemoteSync: ObservableObject, @unchecked Sendable {
    static let shared = AntigravityRemoteSync()
    static let hostKey = "antigravity_remote_host"
    static let interval: Int64 = 300
    static let maxHostLength = 255

    struct Status: Equatable {
        var lastSync: Int64 = 0
        var syncing = false
        var error: String?
    }

    struct Mirror: Equatable {
        let root: String
        let sourceInstance: String
    }

    @Published private(set) var status = Status()

    private let queue = DispatchQueue(label: "toastmonitor.antigravity-remote", qos: .utility)
    private let lock = NSLock()
    private let publication = NSLock()
    private var running = false
    private var lastAttempt: Int64 = 0

    /// The configured `[user@]host`, or nil when off.
    var host: String? {
        let raw = Database.shared.setting(Self.hostKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty || Self.hostProblem(raw) != nil ? nil : raw
    }

    /// Why `raw` is not a usable SSH destination, or nil. Kept to the
    /// characters a user name, host name or ~/.ssh/config alias uses, so the
    /// value can never be read as an option or reach a shell.
    static func hostProblem(_ raw: String) -> String? {
        guard !raw.isEmpty else { return nil }
        guard raw.count <= maxHostLength else { return "Host is too long" }
        let isASCIIAlphaNum: (UnicodeScalar) -> Bool = { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
        }
        guard let firstScalar = raw.unicodeScalars.first, isASCIIAlphaNum(firstScalar) else {
            return "Host must start with a letter or number"
        }
        let parts = raw.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else {
            return "Use user@host, such as deck@steamdeck.local"
        }
        let allowedPart = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        for part in parts {
            guard !part.isEmpty,
                  let head = part.unicodeScalars.first, isASCIIAlphaNum(head),
                  part.unicodeScalars.allSatisfy({ allowedPart.contains($0) }) else {
                return "Use user@host, such as deck@steamdeck.local"
            }
        }
        return nil
    }

    /// Saves the destination; empty turns pulling off. The mirror is kept,
    /// and its rows stay in the database either way.
    @discardableResult
    func setHost(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.hostProblem(value) == nil else { return false }
        guard Self.saveHost(value, database: .shared) else { return false }
        lock.lock(); lastAttempt = 0; lock.unlock()
        publish { $0 = Status() }
        if !value.isEmpty { sync() }
        return true
    }

    /// Unix time from which the other computer is known to use this Mac's
    /// Google account. Unset: its usage shows in totals but never feeds the
    /// quota estimate, which belongs to this Mac's account.
    static let sameAccountKey = "antigravity_remote_same_account_since"

    static func sameAccountSince(_ raw: String?) -> Int64 {
        raw.flatMap { Int64($0) } ?? .max
    }

    static func saveHost(_ host: String, database: Database) -> Bool {
        guard hostProblem(host) == nil else { return false }
        return database.inTransaction {
            if database.setting(hostKey) == host { return true }
            return database.setSetting(hostKey, host)
                && database.setSetting(sameAccountKey, nil)
                && database.setSetting("antigravity_confirmed_device", nil)
        }
    }

    static func confirmedSince(database: Database) -> Int64 {
        guard let host = database.setting(hostKey), !host.isEmpty,
              database.setting("antigravity_confirmed_device") == digest(host) else { return .max }
        return sameAccountSince(database.setting(sameAccountKey))
    }

    var sameAccount: Bool { Self.confirmedSince(database: .shared) != .max }

    @discardableResult
    func setSameAccount(_ on: Bool) -> Bool {
        guard let host else { return false }
        let ok = Database.shared.inTransaction {
            guard self.host == host else { return false }
            return Database.shared.setSetting("antigravity_confirmed_device", on ? Self.digest(host) : nil)
                && Database.shared.setSetting(Self.sameAccountKey, on ? "\(Int64(Date().timeIntervalSince1970))" : nil)
        }
        objectWillChange.send()
        return ok
    }

    static func digest(_ host: String) -> String {
        SHA256.hash(data: Data(host.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    static func mirrorRoot(for host: String) -> String? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base.appendingPathComponent("ToastMonitor/Remote/antigravity-\(digest(host))", isDirectory: true).path
    }

    /// Hold a read lease until the collector has closed every SQLite file.
    func withReadyMirror(_ scan: (Mirror) -> Void) {
        publication.withLock {
            guard let host, let root = Self.mirrorRoot(for: host),
                  FileManager.default.fileExists(atPath: root + "/.verified") else { return }
            scan(Mirror(root: root, sourceInstance: "ssh:\(Self.digest(host))"))
        }
    }

    /// A failed pull or integrity check must leave the previous mirror intact.
    static func updateMirror(root: String, publication: NSLock,
                             transfer: (String) -> String?) -> String? {
        let fm = FileManager.default
        let target = URL(fileURLWithPath: root)
        let staging = target.deletingLastPathComponent().appendingPathComponent(".pull-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        do {
            if fm.fileExists(atPath: root) {
                try publication.withLock { try fm.copyItem(at: target, to: staging) }
            } else {
                try fm.createDirectory(at: staging, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
            }
            // SQLite's shared-memory index belongs to the prior WAL.
            for db in AntigravityParser.conversationPaths(in: staging.path)
                + [AntigravityParser.summariesPath(in: staging.path)] {
                if fm.fileExists(atPath: db + "-shm") { try fm.removeItem(atPath: db + "-shm") }
            }
            if let failure = transfer(staging.path) { return failure }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staging.path)
            var paths = AntigravityParser.conversationPaths(in: staging.path)
            let summaries = AntigravityParser.summariesPath(in: staging.path)
            if fm.fileExists(atPath: summaries) { paths.append(summaries) }
            guard !paths.isEmpty, paths.allSatisfy({
                let url = URL(fileURLWithPath: $0)
                return (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
                    && DataMaintenance.isSQLiteFile(url) && DataMaintenance.passesIntegrityCheck(url)
            }) else { return "Incomplete or unreadable SQLite mirror" }
            try Data().write(to: staging.appendingPathComponent(".verified"), options: .atomic)
            return publication.withLock {
                let flags = fm.fileExists(atPath: root) ? RENAME_SWAP : RENAME_EXCL
                return renamex_np(staging.path, root, UInt32(flags)) == 0 ? nil : "Could not publish mirror"
            }
        } catch { return "Could not stage mirror" }
    }

    /// Called every collector tick; pulls at most every `interval` seconds.
    func maybeSync() {
        let now = Int64(Date().timeIntervalSince1970)
        lock.lock()
        let due = now - lastAttempt >= Self.interval
        lock.unlock()
        if due { sync() }
    }

    func sync() {
        guard let host, let root = Self.mirrorRoot(for: host) else { return }
        lock.lock()
        if running { lock.unlock(); return }
        running = true
        lastAttempt = Int64(Date().timeIntervalSince1970)
        lock.unlock()
        publish { $0.syncing = true }

        queue.async { [self] in
            let error = Self.updateMirror(root: root, publication: publication) { staging in
                Self.pull(host: host, into: staging)
            }
            lock.lock(); running = false; lock.unlock()
            guard self.host == host else { self.sync(); return }
            let now = Int64(Date().timeIntervalSince1970)
            publish { status in
                status.syncing = false
                status.error = error
                if error == nil { status.lastSync = now }
            }
            if error == nil { _ = CollectorEngine.shared.scheduleScan() }
        }
    }

    static func rsyncArguments(host: String, root: String) -> [String] {
        [
            "-rt", "--checksum", "--delete", "--timeout=60",
            "-e", "/usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=10",
            // Only the conversation databases and their summaries. --delete
            // also drops a -wal file the other side has checkpointed away,
            // which would otherwise replay stale pages over the new file.
            "--include=/conversations/",
            "--include=/conversations/*.db",
            "--include=/conversations/*.db-wal",
            "--include=/conversation_summaries.db",
            "--include=/conversation_summaries.db-wal",
            "--exclude=*",
            "\(host):.gemini/antigravity/",
            root.hasSuffix("/") ? root : root + "/",
        ]
    }

    static let maxStderrBytes = 64 * 1024
    static let pullTimeout: TimeInterval = 90

    /// Runs a subprocess with bounded stderr capture and a hard timeout watchdog
    /// (SIGTERM -> SIGKILL) so a wedged or noisy remote cannot leak memory or
    /// hold the sync queue forever.
    static func runBoundedProcess(
        executable: String,
        arguments: [String],
        timeout: TimeInterval = pullTimeout,
        maxStderrBytes: Int = maxStderrBytes
    ) -> (status: Int32, stderr: String, timedOut: Bool)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }

        final class ErrBox: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            func append(_ chunk: Data, limit: Int) {
                lock.lock()
                let remaining = limit - data.count
                if remaining > 0 {
                    data.append(chunk.prefix(remaining))
                }
                lock.unlock()
            }
            func snapshot() -> Data {
                lock.lock(); defer { lock.unlock() }; return data
            }
        }
        let errBox = ErrBox()
        let drainDone = DispatchGroup()
        drainDone.enter()
        DispatchQueue.global(qos: .utility).async {
            let reader = errPipe.fileHandleForReading
            while let chunk = try? reader.read(upToCount: 4_096), !chunk.isEmpty {
                errBox.append(chunk, limit: maxStderrBytes)
            }
            try? reader.close()
            drainDone.leave()
        }

        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            if process.isRunning { process.terminate() }
            if exited.wait(timeout: .now() + 2) == .timedOut,
               process.isRunning, process.processIdentifier > 0 {
                Darwin.kill(process.processIdentifier, SIGKILL)
            }
        }
        process.waitUntilExit()
        _ = drainDone.wait(timeout: .now() + 2)
        let text = String(decoding: errBox.snapshot().prefix(4_096), as: UTF8.self)
        return (timedOut ? -1 : process.terminationStatus, text, timedOut)
    }

    /// Runs rsync; nil on success, else a short reason for Settings.
    private static func pull(host: String, into root: String) -> String? {
        do {
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return "Could not create the local copy"
        }
        guard let result = runBoundedProcess(executable: "/usr/bin/rsync",
                                             arguments: rsyncArguments(host: host, root: root)) else {
            return "Could not start rsync"
        }
        if result.timedOut {
            NSLog("[ToastMonitor] Antigravity remote pull timed out after %.0fs", pullTimeout)
            return "Device not reachable"
        }
        guard result.status != 0 else { return nil }
        NSLog("[ToastMonitor] Antigravity remote pull failed (%d): %@", result.status, result.stderr)
        return message(forStatus: result.status, stderr: result.stderr)
    }

    static func message(forStatus code: Int32, stderr: String) -> String {
        let lower = stderr.lowercased()
        if lower.contains("permission denied") { return "The device did not accept this Mac's SSH key" }
        if lower.contains("could not resolve") || lower.contains("no route") || lower.contains("timed out")
            || lower.contains("connection refused") || lower.contains("host is down") {
            return "Device not reachable"
        }
        if lower.contains("host key verification failed") || lower.contains("remote host identification has changed") {
            return "The device's SSH host key changed"
        }
        if lower.contains("rsync: command not found") || lower.contains("rsync: not found") || code == 127 {
            return "rsync is not installed on the device"
        }
        if lower.contains("no such file") {
            return "No Antigravity data on the device"
        }
        return "Pull failed (rsync \(code))"
    }

    private func publish(_ change: @escaping @Sendable (inout Status) -> Void) {
        DispatchQueue.main.async { [self] in
            var next = status
            change(&next)
            if next != status { status = next }
        }
    }
}
