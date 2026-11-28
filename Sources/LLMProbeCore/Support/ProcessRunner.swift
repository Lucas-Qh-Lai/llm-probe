import Foundation

/// Runs a short-lived local command and captures its output.
///
/// Used only to read local databases through the system `sqlite3` binary, which
/// keeps the app dependency-free. Nothing is written and nothing leaves the Mac.
public enum ProcessRunner {
    public struct Output: Sendable {
        public var status: Int32
        public var stdout: String
        public var stderr: String
        public var timedOut: Bool

        public var isSuccess: Bool { !timedOut && status == 0 }
    }

    private final class PipeAccumulator: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func append(_ chunk: Data) {
            lock.lock()
            data.append(chunk)
            lock.unlock()
        }

        func snapshot() -> Data {
            lock.lock()
            let copy = data
            lock.unlock()
            return copy
        }
    }

    private final class TimeoutFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func trigger() {
            lock.lock()
            value = true
            lock.unlock()
        }

        var isTriggered: Bool {
            lock.lock()
            let current = value
            lock.unlock()
            return current
        }
    }

    public static func run(_ launchPath: String, _ arguments: [String], timeout: TimeInterval = 10) -> Output? {
        guard FileManager.default.isExecutableFile(atPath: launchPath) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        // Keep the environment minimal so no credentials leak into a child process.
        var environment = ProcessInfo.processInfo.environment
        for key in environment.keys where key.lowercased().contains("key") || key.lowercased().contains("token")
            || key.lowercased().contains("secret") || key.lowercased().contains("password") {
            environment.removeValue(forKey: key)
        }
        process.environment = environment

        let stdoutBuffer = PipeAccumulator()
        let stderrBuffer = PipeAccumulator()
        let pipeGroup = DispatchGroup()

        pipeGroup.enter()
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                pipeGroup.leave()
            } else {
                stdoutBuffer.append(chunk)
            }
        }

        pipeGroup.enter()
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                pipeGroup.leave()
            } else {
                stderrBuffer.append(chunk)
            }
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            return nil
        }

        let timedOut = TimeoutFlag()
        let watchdog = DispatchWorkItem {
            if process.isRunning {
                timedOut.trigger()
                process.terminate()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)

        process.waitUntilExit()
        watchdog.cancel()
        _ = pipeGroup.wait(timeout: .now() + 2.0)
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil

        return Output(
            status: process.terminationStatus,
            stdout: String(data: stdoutBuffer.snapshot(), encoding: .utf8) ?? "",
            stderr: String(data: stderrBuffer.snapshot(), encoding: .utf8) ?? "",
            timedOut: timedOut.isTriggered
        )
    }

    public static let sqlitePath = "/usr/bin/sqlite3"
}
