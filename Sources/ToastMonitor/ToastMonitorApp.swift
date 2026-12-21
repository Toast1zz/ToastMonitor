import SwiftUI
import AppKit
import Darwin

private func writePrivateDiagnosticsFile(_ data: Data, to outPath: String) -> Bool {
    guard !outPath.isEmpty else { return false }
    var st = stat()
    if lstat(outPath, &st) == 0 {
        guard (st.st_mode & S_IFMT) == S_IFREG else { return false }
    } else if errno != ENOENT {
        return false
    }
    let outURL = URL(fileURLWithPath: outPath)
    let parent = outURL.deletingLastPathComponent()
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue else {
        return false
    }
    let tempPath = parent.appendingPathComponent(".tm-diag-\(UUID().uuidString).tmp").path
    let fd = Darwin.open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { return false }
    let writtenOK = data.withUnsafeBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return true }
        var remaining = data.count
        var offset = 0
        while remaining > 0 {
            let n = Darwin.write(fd, base.advanced(by: offset), remaining)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return false
            }
            offset += n
            remaining -= n
        }
        return true
    }
    _ = Darwin.close(fd)
    guard writtenOK else {
        try? FileManager.default.removeItem(atPath: tempPath)
        return false
    }
    if Darwin.rename(tempPath, outPath) != 0 {
        try? FileManager.default.removeItem(atPath: tempPath)
        return false
    }
    return true
}

private let cliHelp = """
Usage: ToastMonitor [option]

General:
  --help, -h                         Show this help
  --version                          Show the app version
  --export-diagnostics PATH          Write redacted diagnostics JSON
  --probe-vault                      Report credential presence and read latency

Credentials (secret values are read from stdin):
  --set-or-key                       Store an OpenRouter API key
  --provision-or-key                 Store an OpenRouter API key
  --clear-or-key                     Remove OpenRouter credentials
  --provision-go WORKSPACE_ID        Store OpenCode Go credentials
  --clear-go                         Remove OpenCode Go credentials
  --provision-hermes URL             Configure the Hermes remote feed

UI verification:
  --render-popover PATH [HEIGHT] [--period today|week|month|all]
  --render-dashboard PATH [HEIGHT] [WIDTH] [overview|analysis|performance|plans|sessions]
  --render-settings PATH [general|appearance|sources|accounts|data|updates] [HEIGHT]
  --show-panel [--backdrop white|dark] [--appearance light|dark] [--demo] [--capture PATH]
                                     --demo: made-up data; needs TM_DATABASE_PATH
  --show-dashboard [--tab overview|analysis|performance|plans|sessions] [--appearance light|dark] [--demo] [--capture-dashboard PATH]
  --show-settings [PANE] [--appearance light|dark] [--capture-settings PATH]
  --show-dashboard --benchmark-dashboard-switches
  --verify-status-toggle
  --verify-quota-badge
"""

/// Pure AppKit entry point. No SwiftUI Scene at all: a WindowGroup or
/// Settings scene makes macOS re-open an empty window when the last window
/// closes. The
/// Dashboard is an NSWindow owned by WindowManager, the menu-bar surface is a
/// status-item NSPanel owned by PanelController — nothing needs a scene.
@main
enum ToastMonitorMain {
    @MainActor
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--help") || args.contains("-h") {
            print(cliHelp)
            return
        }
        if args.contains("--version") {
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0 (dev)"
            print("ToastMonitor \(version)")
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}

/// Process-lifetime flag: not isolated to the app delegate, so the
/// background-open cancellation check can be Sendable. Instance state
/// rather than a static var, which the concurrency gate would flag.
final class LaunchCancel: @unchecked Sendable {
    static let shared = LaunchCancel()
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }
    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor private var statusItem: NSStatusItem?
    @MainActor private var panelController: PanelController?
    @MainActor private var appStateObserver: Any?
    @MainActor private var quotaAlertObserver: Any?
    @MainActor private var menuBarFontObserver: Any?
    private lazy var quotaAlerts = QuotaAlertManager.shared
    private var debugBackdrop: NSWindow?
    /// Read secrets from stdin so they never appear in argv/`ps` output or
    /// shell history. Callers may pipe one line or an EOF-terminated value.
    private func readSecretFromStdin(_ label: String) -> String? {
        let maxBytes = 64 * 1024
        print(label, terminator: " ")
        fflush(stdout)
        var data = Data()
        while data.count <= maxBytes {
            do {
                guard let chunk = try FileHandle.standardInput.read(
                    upToCount: min(4096, maxBytes + 1 - data.count)),
                      !chunk.isEmpty else { break }
                data.append(chunk)
            } catch {
                return nil
            }
        }
        guard data.count <= maxBytes,
              let value = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }
    private func boundedRenderDimension(_ args: [String], index: Int,
                                        defaultValue: Double,
                                        range: ClosedRange<Double>,
                                        label: String) -> Double {
        guard args.indices.contains(index) else { return defaultValue }
        guard let value = Double(args[index]),
              value.isFinite, range.contains(value) else {
            print("\(label) has an invalid dimension (expected \(range.lowerBound)-\(range.upperBound))")
            exit(1)
        }
        return value
    }


    // MARK: - Crash reporting (minimal)

    /// Installs a minimal crash reporter: an Objective-C uncaught-exception
    /// handler plus C signal handlers for the fatal signals. Each writes a
    /// one-line marker to `<Application Support>/ToastMonitor/crash-<ts>.log`.
    /// Does not interfere with normal operation: the signal path restores the
    /// default disposition and re-raises so the OS still records the crash.
    private func installCrashHandlers() {
        let fm = FileManager.default
        let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("ToastMonitor", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        pruneCrashLogs(in: dir)
        // Precompute everything the signal handler writes; it must not call
        // Foundation or allocate.
        tmCrashPrepare(pathPrefix: dir.path + "/crash-", header: tmVersionLine() + "\n")

        // Objective-C exception handler: may use Foundation (normal context).
        NSSetUncaughtExceptionHandler { exception in
            let name = exception.name.rawValue
            let reason = exception.reason ?? "(no reason)"
            let stack = exception.callStackSymbols.prefix(12).joined(separator: "\n")
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent("ToastMonitor", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            let line = "\(tmVersionLine())\nuncaught exception \(name): \(reason)\n\(stack)\n"
            let path = dir.appendingPathComponent("crash-\(Int(Date().timeIntervalSince1970)).log")
            try? line.write(to: path, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
            // Returning lets the runtime terminate the app normally.
        }

        signal(SIGILL, tmCrashSignalHandler)
        signal(SIGABRT, tmCrashSignalHandler)
        signal(SIGSEGV, tmCrashSignalHandler)
        signal(SIGBUS, tmCrashSignalHandler)
        signal(SIGFPE, tmCrashSignalHandler)
    }

    private func pruneCrashLogs(in directory: URL) {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [
            .isRegularFileKey, .contentModificationDateKey
        ], options: [.skipsHiddenFiles])) ?? []
        let logs = urls.filter { url in
            url.lastPathComponent.hasPrefix("crash-") && url.pathExtension == "log"
        }.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        for url in logs {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        for url in logs.dropFirst(20) {
            try? fm.removeItem(at: url)
        }
    }


    func applicationDidFinishLaunching(_ notification: Notification) {
        installCrashHandlers()
        // Headless CLI modes (used for provisioning the keychain over SSH).
        let args = CommandLine.arguments
        if args.contains("--help") || args.contains("-h") { print(cliHelp); exit(0) }
        if args.contains("--version") {
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0 (dev)"
            print("ToastMonitor \(version)")
            exit(0)
        }
        if args.contains("--probe-vault") {
            // Exercise every credential read used during a normal launch.
            // Report presence and latency only; never write key material.
            let accounts = ["or-keys", "go-workspace-id", "go-api-key"]
            let lines = accounts.map { account in
                let started = CFAbsoluteTimeGetCurrent()
                let present = KeychainStore.get(account: account) != nil
                let elapsedMS = (CFAbsoluteTimeGetCurrent() - started) * 1_000
                return "\(account): \(present ? "present" : "unavailable") \(String(format: "%.2f", elapsedMS)) ms"
            }
            let log = lines.joined(separator: "\n")
            let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("ToastMonitor", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            let outURL = dir.appendingPathComponent("probe.log")
            _ = writePrivateDiagnosticsFile(Data(log.utf8), to: outURL.path)
            print(log)
            exit(0)
        }
        if args.contains("--set-or-key") {
            Database.shared.open()
            guard let key = readSecretFromStdin("OpenRouter API key (stdin):"),
                  OpenRouterClient.shared.setKey(key) else {
                print("key store failed (Keychain unavailable or key invalid; no plaintext fallback)")
                exit(1)
            }
            OpenRouterClient.shared.flushSettings()
            print("key stored")
            exit(0)
        }
        if args.contains("--clear-or-key") {
            Database.shared.open()
            let deleted = [KeychainStore.delete(account: "or-keys", allowPrompt: true),
                           KeychainStore.delete(account: "openrouter-key", allowPrompt: true)]
            guard !deleted.contains(false) else {
                print("key clear failed: Keychain delete failed, the key is still stored")
                exit(1)
            }
            Database.shared.setSetting("or_keys", nil)
            Database.shared.setSetting("openrouter_key", nil)
            Database.shared.setSetting("or_cred_storage", nil)
            print("key cleared (keychain + legacy settings)")
            exit(0)
        }
        if args.contains("--clear-go") {
            Database.shared.open()
            let deleted = [KeychainStore.delete(account: "go-workspace-id", allowPrompt: true),
                           KeychainStore.delete(account: "go-api-key", allowPrompt: true)]
            _ = KeychainStore.delete(account: "go-auth-cookie", allowPrompt: true)
            guard !deleted.contains(false) else {
                print("go clear failed: Keychain delete failed, credentials are still stored")
                exit(1)
            }
            Database.shared.setSetting("go_workspace_id", nil)
            Database.shared.setSetting("go_auth_cookie", nil)
            Database.shared.setSetting("go_cred_storage", nil)
            print("go credentials cleared")
            exit(0)
        }
        if args.contains("--provision-or-key") {
            Database.shared.open()
            guard let key = readSecretFromStdin("OpenRouter API key (stdin):") else {
                print("key provision failed: empty input")
                exit(1)
            }
            if OpenRouterClient.shared.provisionKey(key) {
                OpenRouterClient.shared.flushSettings()
                print("key provisioned")
                exit(0)
            }
            print("key provision failed: Keychain unavailable")
            exit(1)
        }
        if let flag = args.firstIndex(of: "--provision-go") {
            guard flag + 1 < args.count, !args[flag + 1].isEmpty else {
                print("--provision-go requires a workspace ID")
                exit(1)
            }
            Database.shared.open()
            let workspaceID = args[flag + 1]
            guard let key = readSecretFromStdin("OpenCode Go API key (stdin):") else {
                print("go provision failed: empty API key")
                exit(1)
            }
            if OpenCodeGoClient.shared.provision(workspaceId: workspaceID, apiKey: key) {
                OpenCodeGoClient.shared.flushSettings()
                print("go provisioned")
                exit(0)
            }
            print("go provision failed: Keychain unavailable or credentials invalid")
            exit(1)
        }
        if let flag = args.firstIndex(of: "--provision-hermes") {
            guard flag + 1 < args.count, !args[flag + 1].isEmpty else {
                print("--provision-hermes requires a URL")
                exit(1)
            }
            Database.shared.open()
            if HermesRemoteClient.shared.provision(url: args[flag + 1]) {
                print("hermes provisioned")
                exit(0)
            }
            print("hermes provision failed: URL must be HTTPS or private network")
            exit(1)
        }
        if let flag = args.firstIndex(of: "--export-diagnostics") {
            guard flag + 1 < args.count, !args[flag + 1].isEmpty else {
                print("--export-diagnostics requires an output path")
                exit(1)
            }
            Database.shared.open()
            let summary = Database.shared.diagnosticsSummary()
            let outPath = args[flag + 1]
            if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted]),
               writePrivateDiagnosticsFile(data, to: outPath) {
                print("diagnostics written to \(outPath)")
                exit(0)
            }
            print("diagnostics export failed")
            exit(1)
        }
        // Headless UI verification: render the popover root to a PNG.
        // Usage: ToastMonitor --render-popover /tmp/popover.png [height]
        if let flag = args.firstIndex(of: "--render-popover") {
            guard flag + 1 < args.count else { print("--render-popover requires an output path"); exit(1) }
            let outPath = args[flag + 1]
            let height = boundedRenderDimension(args, index: flag + 2,
                                                defaultValue: 620, range: 64...10_000,
                                                label: "--render-popover")
            Database.shared.open()
            AppState.shared.start()
            var renderPeriod: String?
            if let periodFlag = args.firstIndex(of: "--period"), periodFlag + 1 < args.count {
                renderPeriod = args[periodFlag + 1]
            }
            let deadline = Date().addingTimeInterval(10)
            while AppState.shared.snapshotFetchedAt == 0 && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            }
            if let renderPeriod {
                NotificationCenter.default.post(
                    name: PopoverHomeView.testPeriodNotification,
                    object: renderPeriod
                )
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            // CI sets this only for popover visual renders to keep the
            // activity grid and reset labels on a fixed reference date.
            if let unixTime = PopoverHomeView.visualReferenceUnixTime {
                print("popover visual reference unix time: \(unixTime)")
            }
            renderSnapshot(PopoverRootView().background(Color(nsColor: .windowBackgroundColor)),
                           to: outPath, height: height, width: 400)
            exit(0)
        }
        // Headless UI verification: render the dashboard to a PNG without a
        // window or Keychain access (OpenRouter/Go clients are not started).
        // Usage: ToastMonitor --render-dashboard /tmp/dash.png
        if let flag = args.firstIndex(of: "--render-dashboard") {
            guard flag + 1 < args.count else { print("--render-dashboard requires an output path"); exit(1) }
            let outPath = args[flag + 1]
            let height = boundedRenderDimension(args, index: flag + 2,
                                                defaultValue: 720, range: 200...10_000,
                                                label: "--render-dashboard height")
            let width = boundedRenderDimension(args, index: flag + 3,
                                               defaultValue: 1120, range: 320...20_000,
                                               label: "--render-dashboard width")
            let tabName = flag + 4 < args.count ? args[flag + 4] : "overview"
            let tab: DashboardView.Tab? = {
                switch tabName {
                case "analysis": return .analysis
                case "performance": return .performance
                case "plans": return .plans
                case "sessions": return .sessions
                default: return .overview
                }
            }()
            Database.shared.open()
            // The complete snapshot (model breakdown, heatmap) is only loaded
            // while the dashboard counts as visible, exactly like the window.
            // Mark it visible before the first refresh so that one refresh
            // is already the complete one.
            _ = AppState.shared
            NotificationCenter.default.post(name: TMNotifications.dashboardVisibility, object: true)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            AppState.shared.start()
            let deadline = Date().addingTimeInterval(10)
            while AppState.shared.snapshotFetchedAt == 0 && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.5))
            renderDashboard(to: outPath, height: height, width: width, tab: tab)
            exit(0)
        }

        // Headless UI verification: render one settings pane to a PNG.
        // Usage: ToastMonitor --render-settings /tmp/general.png general
        if let flag = args.firstIndex(of: "--render-settings") {
            guard flag + 1 < args.count else { print("--render-settings requires an output path"); exit(1) }
            let outPath = args[flag + 1]
            let pane = (flag + 2 < args.count ? SettingsPane(rawValue: args[flag + 2]) : nil) ?? .general
            let height = boundedRenderDimension(args, index: flag + 3,
                                                defaultValue: SettingsPaneView.maxHeight,
                                                range: 120...4_000,
                                                label: "--render-settings height")
            Database.shared.open()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            renderSnapshot(SettingsPaneView(pane: pane)
                            .frame(height: height, alignment: .top)
                            .background(Color(nsColor: .windowBackgroundColor)),
                           to: outPath, height: height, width: SettingsPaneView.width)
            exit(0)
        }

        let isSettingsVerification = args.contains("--show-settings")
        if isSettingsVerification {
            // Hermetic like --show-dashboard: no collectors, no Keychain.
            NSApp.setActivationPolicy(.accessory)
            if let ai = args.firstIndex(of: "--appearance"), ai + 1 < args.count {
                NSApp.appearance = NSAppearance(named: args[ai + 1] == "dark" ? .darkAqua : .aqua)
            }
            Database.shared.open()
            WindowManager.shared.ensureMainMenu()
            NSApp.finishLaunching()
            let flag = args.firstIndex(of: "--show-settings")!
            let pane = flag + 1 < args.count ? SettingsPane(rawValue: args[flag + 1]) : nil
            DispatchQueue.main.async {
                SettingsWindowController.shared.show(pane: pane)
                if let captureFlag = args.firstIndex(of: "--capture-settings"),
                   captureFlag + 1 < args.count {
                    let output = args[captureFlag + 1]
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        let ok = SettingsWindowController.shared.captureWindow(pane: pane ?? .general, to: output)
                        print(ok ? "captured settings \(output)" : "settings capture failed")
                        exit(ok ? 0 : 1)
                    }
                }
            }
            return
        }

        let isDashboardVerification = args.contains("--show-dashboard")
        let isPanelVerification = args.contains("--show-panel")
            || args.contains("--verify-status-toggle")
            || args.contains("--verify-quota-badge")
        // A second copy would scan and poll beside the first. The updater's
        // replacement is exempt: it starts while the old copy is on its way out.
        if !isDashboardVerification, !isPanelVerification, !args.contains("--tm-update-ready"),
           let bundleID = Bundle.main.bundleIdentifier,
           let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { $0.processIdentifier != getpid() }) {
            running.activate()
            exit(0)
        }
        NSApp.setActivationPolicy(.accessory)

        // UI verification must be hermetic. A directly executed development
        // binary has no stable code-signing requirement, so starting the
        // OpenRouter and OpenCode Go clients here would ask for three login
        // Keychain items while we're only inspecting toolbar/panel geometry.
        if isDashboardVerification || isPanelVerification {
            // Screenshots and geometry checks need a ready store on this
            // thread so the first paint already has numbers.
            Database.shared.open()
            if DemoMode.requested(args) {
                guard DemoMode.install() else {
                    print("--demo requires an isolated TM_DATABASE_PATH")
                    exit(1)
                }
            }
            AppState.shared.start()
            NSApp.finishLaunching()
            if isPanelVerification {
                if args.contains("--verify-quota-badge") {
                    guard ProcessInfo.processInfo.environment["TM_DATABASE_PATH"] != nil else {
                        print("quota badge verification requires an isolated TM_DATABASE_PATH")
                        exit(1)
                    }
                    _ = Database.shared.setSetting(QuotaAlertManager.enabledKey, nil)
                    quotaAlerts = QuotaAlertManager(readingProvider: {
                        [.init(id: "verification", name: "Verification", remaining: 0, resetAt: 4_000_000_000)]
                    })
                    quotaAlerts.start()
                }
                setupMenuBar()
                return
            }
            // --appearance light|dark, as for the panel and settings
            // captures (README screenshots).
            if let ai = args.firstIndex(of: "--appearance"), ai + 1 < args.count {
                NSApp.appearance = NSAppearance(named: args[ai + 1] == "dark" ? .darkAqua : .aqua)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                AppState.shared.refresh()
                let tab = args.firstIndex(of: "--tab").flatMap { flag -> DashboardView.Tab? in
                    guard args.indices.contains(flag + 1) else { return nil }
                    return DashboardView.Tab.allCases.first { $0.rawValue.lowercased() == args[flag + 1].lowercased() }
                }
                WindowManager.shared.show(tab: tab)
                if args.contains("--benchmark-dashboard-switches") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        for pass in 1...2 {
                            for tab in DashboardView.Tab.allCases {
                                let elapsed = WindowManager.shared.benchmarkSwitch(to: tab) ?? -1
                                print("dashboard switch pass \(pass) \(tab.rawValue): \(String(format: "%.2f", elapsed * 1_000)) ms")
                                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                            }
                        }
                        exit(0)
                    }
                }
                if let captureFlag = args.firstIndex(of: "--capture-dashboard"),
                   captureFlag + 1 < args.count {
                    let output = args[captureFlag + 1]
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        if WindowManager.shared.captureWindow(to: output) {
                            print("captured dashboard \(output)")
                        } else {
                            print("dashboard capture failed")
                        }
                    }
                }
            }
            return
        }

        KeychainStore.migrateLegacyVaultIfNeeded() // one-time: legacy vault file → login keychain
        UpdateManager.shared.consumeInstallFailure()
        // The icon and Edit menu should appear immediately. Opening the
        // store can run migrations and a rollup rebuild, which would
        // freeze the menu bar if done on this thread.
        setupMenuBar()
        // Main menu at launch so Cmd+V/C/X/W/Q work in the popover's secure
        // fields and everywhere else, not just while the dashboard is open.
        WindowManager.shared.ensureMainMenu()
        Database.shared.openInBackground(isCancelled: { LaunchCancel.shared.isCancelled }) {
            AppDelegate.startInteractiveServices(arguments: args)
        }
    }

    /// Starts collectors, quota clients, and the first snapshot after the
    /// store is open. Called on the main queue. Skipped if the user already quit.
    private static func startInteractiveServices(arguments: [String]) {
        guard !LaunchCancel.shared.isCancelled else { return }
        // Reload persisted UI settings now that Database.shared.openInBackground
        // has populated settingsCache (setupMenuBar initializes these singletons
        // before the store is open so the status item appears immediately).
        MenuBarFontSettings.shared.reloadFromDatabase()
        UsagePeriodSettings.shared.reloadFromDatabase()
        QuotaAlertManager.shared.reloadFromDatabase()
        DeviceStore.migrateLegacy()
        DeviceSync.shared.reload()
        AppState.shared.start()
        CollectorEngine.shared.start()
        OpenRouterClient.shared.start()
        OpenCodeGoClient.shared.start()
        CodexQuotaClient.shared.start()
        ClaudeQuotaClient.shared.start()
        CommandCodeQuotaClient.shared.start()
        GrokQuotaClient.shared.start()
        AntigravityQuotaClient.shared.start()
        DeepSeekBillingClient.shared.start()
        HermesRemoteClient.shared.start()
        QuotaAlertManager.shared.start()
        UpdateManager.shared.startAutoCheckIfEnabled()
        // Only acknowledge the replacement after normal startup completes.
        // The detached installer retains the previous bundle until this point.
        UpdateManager.acknowledgeLaunch(arguments: arguments)
        NotificationCenter.default.post(name: AccountsSettingsSection.quotaRowsChanged, object: nil)
        NotificationCenter.default.post(name: TMNotifications.databaseReplaced, object: nil)
        if PanelController.isPanelVisible {
            NotificationCenter.default.post(name: TMNotifications.popoverVisibility, object: true)
        }
        if WindowManager.shared.isVisible {
            NotificationCenter.default.post(name: TMNotifications.dashboardVisibility, object: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            AppState.shared.refresh()
        }
    }

    /// Renders the dashboard into a PNG via an off-screen DashboardPageController
    /// — the exact same page-hosting/native-tab-switching machinery the real
    /// window uses (WindowManager.show), not a separate SwiftUI reimplementation.
    /// Screenshots taken through this hook are therefore pixel-faithful to what
    /// the user actually sees; no window server round-trip needed.
    private func renderDashboard(to path: String, height: CGFloat = 720, width: CGFloat = 1120, tab: DashboardView.Tab? = nil) {
        let controller = DashboardPageController(initialTab: tab ?? .overview)
        let view = controller.view // triggers loadView()/viewDidLoad()
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        // Setting `.appearance` on an already-loaded view still triggers
        // viewDidChangeEffectiveAppearance() (DashboardRootView reacts to that
        // to repaint its background), so ordering relative to `.view` above
        // does not matter.
        let fileName = (path as NSString).lastPathComponent.lowercased()
        if fileName.contains("dark") {
            view.appearance = NSAppearance(named: .darkAqua)
        } else if fileName.contains("light") {
            view.appearance = NSAppearance(named: .aqua)
        }
        controller.prepareAllPages()
        if controller.selectedTab == .analysis {
            let deadline = Date().addingTimeInterval(10)
            while !controller.analysisReadyForCapture && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
            }
            guard controller.analysisReadyForCapture else {
                print("render failed: analysis data did not become ready")
                exit(1)
            }
        }
        captureAndWritePNG(view, to: path, waitForLayout: controller.selectedTab != .analysis)
    }

    private func renderSnapshot<V: View>(_ root: V, to path: String, height: CGFloat, width: CGFloat) {
        let hosting = NSHostingView(rootView: root)
        let fileName = (path as NSString).lastPathComponent.lowercased()
        if fileName.contains("dark") {
            hosting.appearance = NSAppearance(named: .darkAqua)
        } else if fileName.contains("light") {
            hosting.appearance = NSAppearance(named: .aqua)
        }
        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        captureAndWritePNG(hosting, to: path)
    }

    private func captureAndWritePNG(_ view: NSView, to path: String, waitForLayout: Bool = true) {
        view.layoutSubtreeIfNeeded()
        if waitForLayout { RunLoop.main.run(until: Date().addingTimeInterval(0.4)) }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            print("render failed: no bitmap rep")
            exit(1)
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            print("render failed: no PNG data")
            exit(1)
        }
        do {
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            print("rendered \(path)")
        } catch {
            print("render failed: cannot write \(path): \(error.localizedDescription)")
            exit(1)
        }
    }

    /// Native status item + Tusi-style borderless panel. AppKit owns the
    /// material and expanded-interface lifecycle; the panel intentionally has
    /// no NSPopover arrow.
    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        if let button = item.button {
            // Keep template rendering on the native status button so macOS
            // controls the icon color, including on inactive displays.
            button.image = MenuBarIcon.makeImage()
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(togglePanel(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.setAccessibilityLabel("ToastMonitor usage and quotas")
            updateStatusLabel(button)
            appStateObserver = AppState.shared.objectWillChange.sink { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    guard let self, let button = self.statusItem?.button else { return }
                    self.updateStatusLabel(button)
                }
            }
            quotaAlertObserver = quotaAlerts.objectWillChange.sink { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    guard let self, let button = self.statusItem?.button else { return }
                    self.updateStatusLabel(button)
                }
            }
            // The async hop reads `selection` after @Published's willSet
            // commits, so the label repaints with the newly picked font.
            menuBarFontObserver = MenuBarFontSettings.shared.objectWillChange.sink { [weak self] _ in
                DispatchQueue.main.async { [weak self] in
                    guard let self, let button = self.statusItem?.button else { return }
                    self.updateStatusLabel(button)
                }
            }
        }
        panelController = PanelController(
            statusItem: item,
            content: PopoverRootView(),
            // Start near the measured home-page size so the first
            // presentation does not visibly resize.
            size: NSSize(width: 400, height: 780)
        )
        // A borderless NSPanel owns its own visibility state. Keep the status
        // button's explicit target/action on every macOS version so a second
        // click is a real toggle. Expanded-interface sessions are intended for
        // interfaces whose lifecycle is delegated back to AppKit; combining
        // both mechanisms made an already-visible panel ignore the next click.

        // Live screenshot hooks: --show-panel shows the popover, --backdrop
        // white|dark puts a large window behind it to stand in for the desktop,
        // --capture <path> has the app save its own window as PNG (the glass
        // samples the real backdrop; screencapture is unreliable across sessions).
        let args = CommandLine.arguments
        if args.contains("--verify-quota-badge") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, let button = self.statusItem?.button, let panel = self.panelController else { exit(1) }
                let hadBadge = self.quotaAlerts.unreadCount == 1 && button.attributedTitle.string.contains("●")
                button.performClick(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    let cleared = panel.isVisible && self.quotaAlerts.unreadCount == 0
                        && !button.attributedTitle.string.contains("●")
                    button.performClick(nil)
                    self.quotaAlerts.evaluate()
                    let stayedRead = !panel.isVisible && self.quotaAlerts.unreadCount == 0
                    let restored = QuotaAlertManager(readingProvider: {
                        [.init(id: "verification", name: "Verification", remaining: 0, resetAt: 4_000_000_000)]
                    })
                    restored.evaluate()
                    let persisted = restored.unreadCount == 0
                    print("quota badge verification: appeared=\(hadBadge) cleared=\(cleared) stayedRead=\(stayedRead) persisted=\(persisted)")
                    exit(hadBadge && cleared && stayedRead && persisted ? 0 : 1)
                }
            }
        }
        if args.contains("--verify-status-toggle") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, let button = self.statusItem?.button,
                      let panel = self.panelController else {
                    print("status toggle verification failed: unavailable")
                    exit(1)
                }
                button.performClick(nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    let opened = panel.isVisible
                    button.performClick(nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        let closed = !panel.isVisible
                        print("status toggle verification: opened=\(opened) closed=\(closed)")
                        exit(opened && closed ? 0 : 1)
                    }
                }
            }
        }
        if args.contains("--show-panel") {
            debugBackdrop = nil
            // --appearance light|dark renders the panel in that appearance
            // regardless of the system setting (README screenshots).
            if let ai = args.firstIndex(of: "--appearance"), ai + 1 < args.count {
                NSApp.appearance = NSAppearance(named: args[ai + 1] == "dark" ? .darkAqua : .aqua)
            }
            if let bi = args.firstIndex(of: "--backdrop"), bi + 1 < args.count {
                let bg = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 960),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
                bg.backgroundColor = args[bi + 1] == "dark" ? .black : .white
                bg.isOpaque = true
                bg.level = .normal
                bg.orderFront(nil)
                debugBackdrop = bg
            }
            let capturePath = args.firstIndex(of: "--capture").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                guard let self, let panel = self.panelController else { return }
                // A command-line-launched accessory app has no ordinary
                // window to make it active. Activate only this hermetic UI
                // verification path so the floating panel remains attached to
                // the current Space while Computer Use connects.
                NSApp.activate(ignoringOtherApps: true)
                panel.toggle()
                if let capturePath {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        if let view = panel.panelContent,
                           let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                            view.cacheDisplay(in: view.bounds, to: rep)
                            if let data = rep.representation(using: .png, properties: [:]) {
                                try? data.write(to: URL(fileURLWithPath: capturePath))
                                print("captured \(capturePath)")
                            }
                        }
                    }
                }
            }
        }
    }


    private func updateStatusLabel(_ button: NSStatusBarButton) {
        let app = AppState.shared
        // Status bar shows ONLY today's tokens (user preference); costs live
        // in the popover.
        let text = Format.compact(app.todayTokens)

        // Defaults to the system UI font (SF Pro, tabular digits); a
        // user-picked font comes from the Appearance settings section.
        let font = MenuBarFontSettings.shared.selection.resolvedFont
        // Give the leading icon breathing room; the gap scales with the chosen font.
        let attr = NSMutableAttributedString(string: " \(text)", attributes: [
            .font: font,
        ])
        if quotaAlerts.unreadCount > 0 {
            attr.append(NSAttributedString(string: " ●", attributes: [
                .font: NSFont.systemFont(ofSize: 8, weight: .bold),
                .foregroundColor: NSColor.systemRed,
            ]))
        }
        button.attributedTitle = attr
        if let statusItem {
            statusItem.length = MenuBarIcon.statusItemLength(
                imageWidth: button.image?.size.width ?? 0,
                titleWidth: attr.size().width
            )
        }
        var access = "Today: \(text) tokens"
        if quotaAlerts.unreadCount > 0 {
            access += ", \(quotaAlerts.unreadCount) unread"
        }
        button.setAccessibilityValue(access)
    }

    @objc private func togglePanel(_ sender: Any?) {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            showStatusMenu()
            return
        }
        // AppKit sends both click-count 1 and click-count 2 for a double click.
        // Act on the first event only so a fast double click cannot immediately
        // undo its own toggle.
        if let event = NSApp.currentEvent,
           event.type == .leftMouseUp,
           event.clickCount >= 2 {
            return
        }
        panelController?.toggle()
    }

    /// Right-click (or Control-click) context menu: the popover only offers
    /// Open Dashboard/Refresh/Quit after first expanding it, so a menu-bar
    /// power user reaching for those three things has to open a whole panel
    /// just to close it again. `NSMenu.popUp` shows a standalone contextual
    /// menu without assigning `statusItem.menu` — that property, once set,
    /// makes AppKit show the menu on every click including the left one this
    /// button already uses to toggle the panel.
    private func showStatusMenu() {
        guard let button = statusItem?.button else { return }
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Dashboard", action: #selector(menuOpenDashboard), keyEquivalent: "")
            .target = self
        menu.addItem(withTitle: "Refresh Now", action: #selector(menuRefreshNow), keyEquivalent: "")
            .target = self
        menu.addItem(.separator())
        let lastScan = AppState.shared.lastScan
        let syncItem = NSMenuItem(
            title: lastScan > 0 ? "Last new usage \(Format.dateTime(lastScan))" : "No usage recorded yet",
            action: nil, keyEquivalent: "")
        syncItem.isEnabled = false
        menu.addItem(syncItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit ToastMonitor",
                     action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height + 4), in: button)
    }

    @objc private func menuOpenDashboard() {
        WindowManager.shared.show()
    }

    @objc private func menuRefreshNow() {
        AppState.shared.refreshAllSources()
    }

    func applicationWillTerminate(_ notification: Notification) {
        // The background open may still be running; do not start collectors
        // or quota clients after the user has already asked to quit.
        LaunchCancel.shared.cancel()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Dock icon click (or Cmd-Tab activate) while the dashboard is closed
    /// reopens it, matching regular app behavior once the policy is .regular.
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            WindowManager.shared.show()
        }
        return true
    }
}

// MARK: - Crash signal handler (async-signal-safe)

/// "ToastMonitor <version> (<build>)", the first line of every crash log.
private func tmVersionLine() -> String {
    let info = Bundle.main.infoDictionary
    let version = info?["CFBundleShortVersionString"] as? String ?? "?"
    let build = info?["CFBundleVersion"] as? String ?? "?"
    return "ToastMonitor \(version) (\(build))"
}

/// Buffers the signal handler writes from, allocated once in
/// `tmCrashPrepare` and never freed: raw pointers, so the handler never
/// touches a Swift array (whose accessors may allocate or check exclusivity,
/// neither async-signal-safe).
nonisolated(unsafe) private var tmCrashPath: UnsafeMutablePointer<CChar>?
nonisolated(unsafe) private var tmCrashPathPrefixLength = 0
nonisolated(unsafe) private var tmCrashText: UnsafeMutablePointer<CChar>?
nonisolated(unsafe) private var tmCrashHeaderLength = 0
/// Room after the prefix or header for a timestamp or "signal N\n" and NUL.
private let tmCrashTailRoom = 32

private func tmCrashPrepare(pathPrefix: String, header: String) {
    func copy(_ string: String) -> (UnsafeMutablePointer<CChar>, Int) {
        let bytes = Array(string.utf8)
        let buffer = UnsafeMutablePointer<CChar>.allocate(capacity: bytes.count + tmCrashTailRoom)
        for (i, b) in bytes.enumerated() { buffer[i] = CChar(bitPattern: b) }
        return (buffer, bytes.count)
    }
    (tmCrashPath, tmCrashPathPrefixLength) = copy(pathPrefix)
    (tmCrashText, tmCrashHeaderLength) = copy(header)
}

/// Appends the decimal digits of `v` (>= 0) to `buf` at `i`, returning the
/// index after the last digit. Pure integer math — safe in signal handlers.
private func tmAppendDecimal(_ v: Int64, to buf: UnsafeMutablePointer<CChar>, at i: Int) -> Int {
    var n = 1
    var t = v
    while t >= 10 { n += 1; t /= 10 }
    var pos = i + n - 1
    var x = v
    repeat {
        buf[pos] = CChar(48 + x % 10)
        x /= 10
        pos -= 1
    } while x > 0
    return i + n
}

/// Writes `<dir>/crash-<unix-ts>.log` with the version line and a
/// "signal <N>" marker, then restores the default disposition and re-raises
/// so the OS records the crash normally. Only async-signal-safe calls:
/// open/write/close/time/signal/raise plus integer math on the preallocated
/// buffers (string literals are static; iterating their utf8 never allocates).
private func tmCrashSignalHandler(_ sig: Int32) {
    if let path = tmCrashPath, let text = tmCrashText {
        var i = tmAppendDecimal(Int64(time(nil)), to: path, at: tmCrashPathPrefixLength)
        for b in ".log".utf8 {
            path[i] = CChar(bitPattern: b)
            i += 1
        }
        path[i] = 0 // NUL-terminate the path
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        if fd >= 0 {
            var j = tmCrashHeaderLength
            for b in "signal ".utf8 {
                text[j] = CChar(bitPattern: b)
                j += 1
            }
            j = tmAppendDecimal(Int64(sig), to: text, at: j)
            text[j] = 0x0A // '\n'
            _ = write(fd, text, j + 1)
            close(fd)
        }
    }
    signal(sig, SIG_DFL)
    raise(sig)
}
