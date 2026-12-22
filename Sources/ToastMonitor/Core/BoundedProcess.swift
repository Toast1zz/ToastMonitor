import Foundation

enum BoundedProcess {
    /// Runs a subprocess with bounded stderr capture and a hard timeout watchdog
    /// (SIGTERM -> SIGKILL) so a wedged or noisy remote cannot leak memory or
    /// hold a queue forever. Nil when it could not start; status -1 on a
    /// timeout. Without `maxStderrBytes` its output is discarded.
    static func run(
        executable: String,
        arguments: [String],
        timeout: TimeInterval,
        maxStderrBytes: Int = 0,
        directory: URL? = nil
    ) -> (status: Int32, stderr: String, timedOut: Bool)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let directory { process.currentDirectoryURL = directory }
        let errPipe = maxStderrBytes > 0 ? Pipe() : nil
        process.standardError = errPipe ?? FileHandle.nullDevice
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
        if let reader = errPipe?.fileHandleForReading {
            drainDone.enter()
            DispatchQueue.global(qos: .utility).async {
                while let chunk = try? reader.read(upToCount: 4_096), !chunk.isEmpty {
                    errBox.append(chunk, limit: maxStderrBytes)
                }
                try? reader.close()
                drainDone.leave()
            }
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
}
