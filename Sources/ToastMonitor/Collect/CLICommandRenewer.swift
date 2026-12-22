import Foundation

/// Renews a saved login by running the service's real CLI instead of calling
/// its token endpoint: a refresh rotates the refresh token, so only the CLI
/// that owns it may do it. The CLI renews an expired access token before
/// anything else, under its own lock, and ToastMonitor then reads the file
/// again. (Claude Code needs a terminal session: see `ClaudeCLIRefresher`.)
struct CLICommandRenewer: Sendable {
    /// `grok models` fetches the model catalog and exits: no chat turn, no
    /// TUI, no PTY. Access tokens last about six hours.
    static let grok = CLICommandRenewer(name: "grok", arguments: ["models"], timeout: 20)
    /// Loading the model list resolves the OpenCode login. `--standalone` runs
    /// a private server that exits with the command, so no background service
    /// is left running.
    static let openCode = CLICommandRenewer(name: "opencode", arguments: ["models", "--standalone"], timeout: 30)

    let name: String
    let arguments: [String]
    let timeout: TimeInterval
    private let gate = CLIRenewalGate()

    private init(name: String, arguments: [String], timeout: TimeInterval) {
        self.name = name
        self.arguments = arguments
        self.timeout = timeout
    }

    /// Blocks for up to `timeout`; never call it on the main actor.
    func refresh() -> CLIRenewalOutcome {
        guard gate.begin() else { return .throttled }
        let outcome = run(binary: nil)
        if case .failed(let reason) = outcome {
            NSLog("[ToastMonitor][renewal] %@ failed: %@", name, reason)
        }
        return outcome
    }

    func run(binary: String?) -> CLIRenewalOutcome {
        guard let binary = binary ?? ClaudeCLIRefresher.locateBinary(named: name) else {
            return .failed("binary not found")
        }
        // Same Gatekeeper reason as ClaudeCLIRefresher: a quarantined build
        // that is not notarized would raise a dialog on every attempt.
        guard !ClaudeCLIRefresher.launchBlocked(binary) else { return .failed("blocked by Gatekeeper") }
        // Never inside one of the user's projects: no project config, no
        // trust prompt.
        guard let result = BoundedProcess.run(executable: binary, arguments: arguments, timeout: timeout,
                                              directory: FileManager.default.temporaryDirectory) else {
            return .failed("could not launch")
        }
        if result.timedOut { return .failed("timed out after \(Int(timeout))s") }
        return result.status == 0 ? .completed : .failed("exit \(result.status)")
    }
}
