import Foundation
import Combine
import CryptoKit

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
        guard let first = raw.first, first.isLetter || first.isNumber else {
            return "Host must start with a letter or number"
        }
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_@")
        guard raw.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              raw.filter({ $0 == "@" }).count <= 1, !raw.hasSuffix("@") else {
            return "Use user@host, such as deck@steamdeck.local"
        }
        return nil
    }

    /// Saves the destination; empty turns pulling off. The mirror is kept,
    /// and its rows stay in the database either way.
    @discardableResult
    func setHost(_ raw: String) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.hostProblem(value) == nil else { return false }
        Database.shared.setSetting(Self.hostKey, value)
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

    var sameAccount: Bool {
        Self.sameAccountSince(Database.shared.setting(Self.sameAccountKey)) != .max
    }

    /// Turning it on counts the other computer's usage from now on only;
    /// earlier usage stays out, since it may have been another account.
    func setSameAccount(_ on: Bool) {
        Database.shared.setSetting(Self.sameAccountKey,
                                   on ? "\(Int64(Date().timeIntervalSince1970))" : "")
        objectWillChange.send()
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

    /// The mirror to scan, or nil when off or while rsync is writing to it.
    var readyMirror: Mirror? {
        guard let host, let root = Self.mirrorRoot(for: host) else { return nil }
        lock.lock(); let busy = running; lock.unlock()
        guard !busy, FileManager.default.fileExists(atPath: root) else { return nil }
        return Mirror(root: root, sourceInstance: "ssh:\(Self.digest(host))")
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
            let error = Self.pull(host: host, into: root)
            lock.lock(); running = false; lock.unlock()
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
            "-a", "--delete", "--timeout=60",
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

    /// Runs rsync; nil on success, else a short reason for Settings.
    private static func pull(host: String, into root: String) -> String? {
        do {
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return "Could not create the local copy"
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/rsync")
        process.arguments = rsyncArguments(host: host, root: root)
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return "Could not start rsync"
        }
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        // 24: a file vanished mid-transfer (a conversation was deleted);
        // everything else arrived.
        guard process.terminationStatus != 0, process.terminationStatus != 24 else { return nil }
        let text = String(decoding: errData.prefix(4_096), as: UTF8.self)
        NSLog("[ToastMonitor] Antigravity remote pull failed (%d): %@", process.terminationStatus, text)
        return message(forStatus: process.terminationStatus, stderr: text)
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
