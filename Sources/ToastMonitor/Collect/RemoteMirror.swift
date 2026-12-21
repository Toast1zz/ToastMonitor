import Foundation
import CryptoKit
import Darwin

/// Shared plumbing for pulling another device's files over SSH: host
/// validation, a bounded subprocess runner for rsync and ssh, and a mirror
/// that is swapped in only after a complete, integrity-checked pull.
enum RemoteMirror {
    static let maxHostLength = 255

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

    static func digest(_ host: String) -> String {
        SHA256.hash(data: Data(host.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Identity of each database and its WAL, by path under `root`. rsync
    /// replaces a file it transfers, so the inode tells even when the size
    /// and the whole-second time it keeps are the same.
    private static func fingerprints(_ paths: [String], under root: String) -> [String: String] {
        func stamp(_ path: String) -> String {
            FileScanner.fileStat(path).map { "\($0.identity):\($0.size):\($0.mtime)" } ?? "-"
        }
        return Dictionary(uniqueKeysWithValues: paths.map {
            (String($0.dropFirst(root.count)), stamp($0) + "|" + stamp($0 + "-wal"))
        })
    }

    /// Names this launch's staging copies, so another launch's are recognizable.
    private static let stagingPrefix = ".pull-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString.prefix(8))"

    /// Quitting during a pull skips its cleanup and leaves a full copy behind.
    static func removeAbandonedStaging(in parent: URL) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: parent.path)) ?? []
        where name.hasPrefix(".pull-") && !name.hasPrefix(stagingPrefix) {
            try? fm.removeItem(at: parent.appendingPathComponent(name))
        }
    }

    /// A failed pull or integrity check must leave the previous mirror intact.
    /// Only databases the pull changed are checked again, and a pull that
    /// changed nothing publishes nothing, so the collector stays idle.
    static func updateMirror(root: String, publication: NSLock,
                             databases: (String) -> [String],
                             transfer: (String) -> String?) -> String? {
        let fm = FileManager.default
        let target = URL(fileURLWithPath: root)
        let parent = target.deletingLastPathComponent()
        removeAbandonedStaging(in: parent)
        let staging = parent.appendingPathComponent("\(stagingPrefix)-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        do {
            if fm.fileExists(atPath: root) {
                try publication.withLock { try fm.copyItem(at: target, to: staging) }
            } else {
                try fm.createDirectory(at: staging, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
            }
            // SQLite's shared-memory index belongs to the prior WAL.
            for db in databases(staging.path) {
                if fm.fileExists(atPath: db + "-shm") { try fm.removeItem(atPath: db + "-shm") }
            }
            let verified = fm.fileExists(atPath: staging.path + "/.verified")
                ? fingerprints(databases(staging.path), under: staging.path) : [:]
            if let failure = transfer(staging.path) { return failure }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: staging.path)
            let paths = databases(staging.path)
            let pulled = fingerprints(paths, under: staging.path)
            guard !paths.isEmpty, paths.allSatisfy({
                let url = URL(fileURLWithPath: $0)
                let name = String($0.dropFirst(staging.path.count))
                return (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
                    && (pulled[name] == verified[name]
                        || DataMaintenance.isSQLiteFile(url) && DataMaintenance.passesIntegrityCheck(url))
            }) else { return "Incomplete or unreadable SQLite mirror" }
            if pulled == verified { return nil }
            try Data().write(to: staging.appendingPathComponent(".verified"), options: .atomic)
            return publication.withLock {
                let flags = fm.fileExists(atPath: root) ? RENAME_SWAP : RENAME_EXCL
                return renamex_np(staging.path, root, UInt32(flags)) == 0 ? nil : "Could not publish mirror"
            }
        } catch { return "Could not stage mirror" }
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

    static func message(forStatus code: Int32, stderr: String, app: String) -> String {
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
            return "No \(app) data on the device"
        }
        return "Pull failed (rsync \(code))"
    }
}
