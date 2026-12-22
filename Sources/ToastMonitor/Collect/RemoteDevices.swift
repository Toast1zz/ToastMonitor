import Foundation
import Combine

/// A subscription whose quota another device may share with this Mac. Usage
/// from a device counts toward a quota estimate only for the accounts the
/// user confirmed for that device; otherwise it shows in totals only.
enum SharedAccount: String, Codable, CaseIterable, Sendable {
    case google

    var displayName: String {
        switch self {
        case .google: return "Google"
        }
    }

    /// The account behind a quota estimate's `source`.
    init?(quotaSource: String) {
        switch quotaSource {
        case "antigravity": self = .google
        default: return nil
        }
    }
}

/// A tool whose data can be pulled from another device.
enum RemoteTool: String, Codable, CaseIterable, Sendable {
    case antigravity
    case hermes

    var kind: ToolKind {
        switch self {
        case .antigravity: return .antigravity
        case .hermes: return .hermes
        }
    }

    /// Accounts this tool's usage can bill against.
    var accounts: [SharedAccount] {
        switch self {
        case .antigravity: return [.google]
        case .hermes: return []
        }
    }

    /// The tool's folder under the remote home directory.
    var remoteFolder: String {
        switch self {
        case .antigravity: return ".gemini/"
        case .hermes: return ".hermes/"
        }
    }

    /// Only the databases the parser reads; `.gemini` also holds sign-in
    /// tokens, which must never be named here. --delete also drops a -wal file
    /// the other side has checkpointed away, which would otherwise replay
    /// stale pages over the new file.
    var includes: [String] {
        switch self {
        case .antigravity:
            return AntigravityParser.folders.flatMap { folder in
                ["/\(folder)/", "/\(folder)/conversations/",
                 "/\(folder)/conversations/*.db", "/\(folder)/conversations/*.db-wal",
                 "/\(folder)/conversation_summaries.db", "/\(folder)/conversation_summaries.db-wal"]
            }
        case .hermes:
            return ["/state.db", "/state.db-wal", "/profiles/", "/profiles/*/",
                    "/profiles/*/state.db", "/profiles/*/state.db-wal"]
        }
    }

    func databases(in root: String) -> [String] {
        switch self {
        case .antigravity:
            return AntigravityParser.conversationPaths(in: root) + AntigravityParser.summaryPaths(in: root)
        case .hermes:
            return HermesParser.dbPaths(in: root)
        }
    }

    /// Mirrors made before the `agy` command was supported held the app's
    /// folder at their top level. Moving it in place saves pulling it again.
    func upgradeMirrorLayout(in root: String) {
        guard self == .antigravity else { return }
        let fm = FileManager.default
        let app = (root as NSString).appendingPathComponent(AntigravityParser.folders[0])
        guard !fm.fileExists(atPath: app),
              fm.fileExists(atPath: (root as NSString).appendingPathComponent("conversations")),
              (try? fm.createDirectory(atPath: app, withIntermediateDirectories: true)) != nil else { return }
        for name in ["conversations", "conversation_summaries.db", "conversation_summaries.db-wal"] {
            try? fm.moveItem(atPath: (root as NSString).appendingPathComponent(name),
                             toPath: (app as NSString).appendingPathComponent(name))
        }
        try? fm.removeItem(atPath: (root as NSString).appendingPathComponent("conversation_summaries.db-shm"))
    }

    func rsyncArguments(host: String, root: String) -> [String] {
        ["-rt", "--checksum", "--delete", "--timeout=60",
         "-e", "/usr/bin/ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=10"]
            + includes.map { "--include=\($0)" }
            + ["--exclude=*", "\(host):\(remoteFolder)", root.hasSuffix("/") ? root : root + "/"]
    }
}

/// Another computer whose AI tools count like this Mac's: a VPS running
/// Hermes, a Steam Deck running Antigravity.
struct RemoteDevice: Codable, Equatable, Identifiable, Sendable {
    /// `[user@]host` or an ~/.ssh/config alias.
    var host: String
    /// Tools found on the device by the last pull.
    var tools: [RemoteTool] = []
    /// Account → Unix time from which this device is known to use this
    /// Mac's account for it.
    var sameAccount: [String: Int64] = [:]

    var id: String { RemoteMirror.digest(host) }
    /// Turns pulled from the device carry this, so they stay apart from
    /// this Mac's own.
    var sourceInstance: String { "ssh:\(id)" }

    func sharesAccount(_ account: SharedAccount) -> Int64? { sameAccount[account.rawValue] }

    func mirrorRoot(for tool: RemoteTool) -> String? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return base.appendingPathComponent("ToastMonitor/Remote/\(tool.rawValue)-\(id)", isDirectory: true).path
    }
}

/// The device list, kept as one JSON setting.
enum DeviceStore {
    static let key = "remote_devices"
    private static let lock = NSLock()

    static func load(_ database: Database = .shared) -> [RemoteDevice] {
        guard let raw = database.setting(key), let data = raw.data(using: .utf8),
              let devices = try? JSONDecoder().decode([RemoteDevice].self, from: data) else { return [] }
        return devices.filter { RemoteMirror.hostProblem($0.host) == nil && !$0.host.isEmpty }
    }

    /// Read-modify-write under one lock so the UI and the sync queue never
    /// overwrite each other's changes.
    @discardableResult
    static func update(_ database: Database = .shared, _ change: (inout [RemoteDevice]) -> Void) -> Bool {
        lock.withLock {
            var devices = load(database)
            let before = devices
            change(&devices)
            guard devices != before else { return true }
            guard let data = try? JSONEncoder().encode(devices),
                  let json = String(data: data, encoding: .utf8) else { return false }
            return database.setSetting(key, devices.isEmpty ? nil : json)
        }
    }

    /// Source instance → since, for every device that shares `account`.
    static func sharedSince(_ account: SharedAccount?, database: Database = .shared) -> [String: Int64] {
        guard let account else { return [:] }
        var out: [String: Int64] = [:]
        for device in load(database) {
            if let since = device.sharesAccount(account) { out[device.sourceInstance] = since }
        }
        return out
    }

    /// Settings from before the device list: Antigravity's "another
    /// computer" and Hermes's server each kept one host. Both become
    /// devices with the same choices, then the old keys go away.
    static func migrateLegacy(_ database: Database = .shared) {
        let agHost = database.setting("antigravity_remote_host")?.trimmingCharacters(in: .whitespaces) ?? ""
        let hermesHost = database.setting("hermes_remote_host")?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !agHost.isEmpty || !hermesHost.isEmpty else { return }
        // Before v2.11.1 the Antigravity choice was only a start time; from
        // v2.11.1 it was also bound to the host it was made for.
        var googleSince: Int64?
        if let raw = database.setting("antigravity_remote_same_account_since"), let since = Int64(raw),
           !agHost.isEmpty {
            let bound = database.setting("antigravity_confirmed_device")
            if bound == nil || bound == RemoteMirror.digest(agHost) { googleSince = since }
        }
        let ok = update(database) { devices in
            func upsert(_ host: String, _ edit: (inout RemoteDevice) -> Void) {
                guard !host.isEmpty, RemoteMirror.hostProblem(host) == nil else { return }
                if let i = devices.firstIndex(where: { $0.host == host }) {
                    edit(&devices[i])
                } else {
                    var device = RemoteDevice(host: host)
                    edit(&device)
                    devices.append(device)
                }
            }
            upsert(agHost) { device in
                if !device.tools.contains(.antigravity) { device.tools.append(.antigravity) }
                if let googleSince { device.sameAccount[SharedAccount.google.rawValue] = googleSince }
            }
            upsert(hermesHost) { device in
                if !device.tools.contains(.hermes) { device.tools.append(.hermes) }
            }
        }
        guard ok else { return }
        for key in ["antigravity_remote_host", "antigravity_remote_same_account_since",
                    "antigravity_confirmed_device", "hermes_remote_host"] {
            database.setSetting(key, nil)
        }
    }
}

/// Pulls every device's tool data into private mirrors under Application
/// Support; the collector scans them with the local parsers. Nothing runs on
/// the device besides sshd and rsync, and nothing there is written. SSH uses
/// the user's own keys and ~/.ssh/config; this app never handles a password.
final class DeviceSync: ObservableObject, @unchecked Sendable {
    static let shared = DeviceSync()
    static let interval: Int64 = 300

    struct Status: Equatable {
        var lastSync: Int64 = 0
        var syncing = false
        var error: String?
    }

    /// Device id → status of its latest pull.
    @Published private(set) var statuses: [String: Status] = [:]
    /// The device list, mirrored for the UI.
    @Published private(set) var devices: [RemoteDevice] = []

    private let queue = DispatchQueue(label: "toastmonitor.device-sync", qos: .utility)
    private let lock = NSLock()
    /// Held while a mirror is swapped in or scanned.
    private let publication = NSLock()
    private var running: Set<String> = []
    private var lastAttempt: [String: Int64] = [:]

    func reload() {
        let list = DeviceStore.load()
        DispatchQueue.main.async { [self] in
            if devices != list { devices = list }
        }
    }

    /// Adds a device and pulls it at once. Returns why it was refused.
    func add(host raw: String) -> String? {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.isEmpty { return "Enter an SSH host" }
        if let problem = RemoteMirror.hostProblem(host) { return problem }
        if DeviceStore.load().contains(where: { $0.host == host }) { return "Already added" }
        guard DeviceStore.update(.shared, { $0.append(RemoteDevice(host: host)) }) else { return "Save failed" }
        reload()
        sync(RemoteDevice(host: host).id)
        return nil
    }

    /// Stops pulling the device. Usage already imported stays.
    @discardableResult
    func remove(_ id: String) -> Bool {
        let ok = DeviceStore.update { $0.removeAll { $0.id == id } }
        reload()
        DispatchQueue.main.async { [self] in statuses[id] = nil }
        return ok
    }

    @discardableResult
    func setSameAccount(_ id: String, _ account: SharedAccount, _ on: Bool) -> Bool {
        let now = Int64(Date().timeIntervalSince1970)
        let ok = DeviceStore.update { devices in
            guard let i = devices.firstIndex(where: { $0.id == id }) else { return }
            devices[i].sameAccount[account.rawValue] = on ? now : nil
        }
        reload()
        return ok
    }

    /// Hold a read lease on each ready mirror until the collector has closed
    /// every SQLite file in it.
    func withReadyMirrors(_ scan: (RemoteDevice, RemoteTool, String) -> Void) {
        publication.withLock {
            for device in DeviceStore.load() {
                for tool in device.tools {
                    guard let root = device.mirrorRoot(for: tool),
                          FileManager.default.fileExists(atPath: root + "/.verified") else { continue }
                    scan(device, tool, root)
                }
            }
        }
    }

    /// Called every collector tick; pulls each device at most every `interval` seconds.
    func maybeSyncAll() {
        let now = Int64(Date().timeIntervalSince1970)
        for device in DeviceStore.load() {
            lock.lock()
            let due = now - (lastAttempt[device.id] ?? 0) >= Self.interval
            lock.unlock()
            if due { sync(device.id) }
        }
    }

    /// An explicit refresh: every device now, whatever the interval says.
    func syncAll() {
        for device in DeviceStore.load() { sync(device.id) }
    }

    func sync(_ id: String) {
        guard let device = DeviceStore.load().first(where: { $0.id == id }) else { return }
        lock.lock()
        if running.contains(id) { lock.unlock(); return }
        running.insert(id)
        lastAttempt[id] = Int64(Date().timeIntervalSince1970)
        lock.unlock()
        publish(id) { $0.syncing = true }

        queue.async { [self] in
            var found: [RemoteTool] = []
            var failure: String?
            for tool in RemoteTool.allCases {
                guard let root = device.mirrorRoot(for: tool) else { continue }
                switch Self.pull(tool, host: device.host, root: root, publication: publication) {
                case .pulled: found.append(tool)
                case .absent: continue
                case .failed(let reason):
                    failure = failure ?? reason
                    // Keep a tool seen before: its mirror still holds data.
                    if device.tools.contains(tool) { found.append(tool) }
                }
            }
            lock.lock(); running.remove(id); lock.unlock()
            DeviceStore.update { devices in
                guard let i = devices.firstIndex(where: { $0.id == id }) else { return }
                devices[i].tools = found
            }
            reload()
            let now = Int64(Date().timeIntervalSince1970)
            let error = failure ?? (found.isEmpty ? "No supported tools found" : nil)
            let pulled = failure == nil
            publish(id) { status in
                status.syncing = false
                status.error = error
                if pulled { status.lastSync = now }
            }
            if !found.isEmpty { _ = CollectorEngine.shared.scheduleScan() }
        }
    }

    enum PullResult: Equatable {
        case pulled
        case absent
        case failed(String)
    }

    /// One tool's pull. A device without the tool's data is not an error.
    static func pull(_ tool: RemoteTool, host: String, root: String, publication: NSLock) -> PullResult {
        var absent = false
        let error = RemoteMirror.updateMirror(root: root, publication: publication,
                                              databases: tool.databases(in:)) { staging in
            tool.upgradeMirrorLayout(in: staging)
            guard let result = BoundedProcess.run(
                executable: "/usr/bin/rsync", arguments: tool.rsyncArguments(host: host, root: staging),
                timeout: RemoteMirror.pullTimeout, maxStderrBytes: RemoteMirror.maxStderrBytes) else {
                return "Could not start rsync"
            }
            if result.timedOut {
                NSLog("[ToastMonitor] %@ pull timed out after %.0fs", tool.rawValue, RemoteMirror.pullTimeout)
                return "Device not reachable"
            }
            guard result.status != 0 else {
                // Installed and signed in, but never used: nothing to import.
                absent = tool.databases(in: staging).isEmpty
                return absent ? "absent" : nil
            }
            if isMissingFolder(status: result.status, stderr: result.stderr) {
                absent = true
                return "absent"
            }
            NSLog("[ToastMonitor] %@ pull failed (%d): %@", tool.rawValue, result.status, result.stderr)
            return RemoteMirror.message(forStatus: result.status, stderr: result.stderr,
                                        app: tool.kind.displayName)
        }
        if absent { return .absent }
        if let error { return .failed(error) }
        return .pulled
    }

    /// rsync reports a missing source folder as a partial transfer (23)
    /// with "No such file or directory" for the folder itself.
    static func isMissingFolder(status: Int32, stderr: String) -> Bool {
        status == 23 && stderr.lowercased().contains("no such file or directory")
    }

    private func publish(_ id: String, _ change: @escaping @Sendable (inout Status) -> Void) {
        DispatchQueue.main.async { [self] in
            var next = statuses[id] ?? Status()
            change(&next)
            if statuses[id] != next { statuses[id] = next }
        }
    }
}
