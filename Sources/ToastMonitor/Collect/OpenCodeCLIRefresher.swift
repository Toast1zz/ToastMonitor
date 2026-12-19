import Foundation

/// Renews the OpenCode account login by running the real `opencode` CLI
/// instead of ToastMonitor calling OpenCode's token endpoint itself: a
/// refresh rotates the refresh token, so only OpenCode may do it.
///
/// Loading the model list resolves the OpenCode login, and OpenCode renews
/// an access token that is about to expire before using it, under its own
/// lock, then saves it to opencode.db. `--standalone` runs a private server
/// that exits with the command, so no background service is left running.
enum OpenCodeCLIRefresher {
    private static let timeout: TimeInterval = 30
    private static let gate = CLIRenewalGate()

    /// Blocks for up to `timeout`; never call it on the main actor.
    nonisolated static func refresh() -> CLIRenewalOutcome {
        guard gate.begin() else { return .throttled }
        let outcome = run(binary: nil)
        if case .failed(let reason) = outcome {
            NSLog("[ToastMonitor][renewal] opencode failed: %@", reason)
        }
        return outcome
    }

    nonisolated static func run(binary: String?) -> CLIRenewalOutcome {
        guard let binary = binary ?? ClaudeCLIRefresher.locateBinary(named: "opencode") else {
            return .failed("binary not found")
        }
        guard !ClaudeCLIRefresher.launchBlocked(binary) else { return .failed("blocked by Gatekeeper") }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["models", "--standalone"]
        // Never inside one of the user's projects: no project config.
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return .failed("launch: \(error.localizedDescription)")
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning { process.terminate() }
            if exited.wait(timeout: .now() + 2) == .timedOut,
               process.isRunning, process.processIdentifier > 0 {
                kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
            return .failed("timed out after \(Int(timeout))s")
        }
        process.waitUntilExit()
        return process.terminationStatus == 0 ? .completed : .failed("exit \(process.terminationStatus)")
    }
}
