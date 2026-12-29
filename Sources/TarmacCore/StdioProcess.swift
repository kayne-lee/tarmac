import Darwin
import Foundation
import os

/// A child process spoken to line by line over stdio. Shared by the Claude and Codex drivers.
final class StdioProcess: @unchecked Sendable {
    /// Complete stdout lines, finishing when the child closes stdout.
    let lines: AsyncStream<String>

    private let process = Process()
    private let stdin: FileHandle
    private let exitCode: AsyncStream<Int32>
    private let stderrLines = OSAllocatedUnfairLock(initialState: [String]())

    /// - Parameter tool: a command name looked up on the user's PATH, or an absolute path.
    init(tool: String, arguments: [String], workingDirectory: String, environment: [String: String]) throws {
        var environment = environment
        if tool.hasPrefix("/") {
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
        } else {
            environment["PATH"] = Self.searchPath(for: tool, inherited: environment["PATH"] ?? "")
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = [tool] + arguments
        }
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)

        let stdinPipe = Pipe(), stdoutPipe = Pipe(), stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        stdin = stdinPipe.fileHandleForWriting
        // Writing to a child that already exited must throw, not kill Tarmac with SIGPIPE.
        _ = fcntl(stdin.fileDescriptor, F_SETNOSIGPIPE, 1)

        let (exitCode, exitContinuation) = AsyncStream<Int32>.makeStream()
        self.exitCode = exitCode
        process.terminationHandler = {
            exitContinuation.yield($0.terminationStatus)
            exitContinuation.finish()
        }
        let (lines, lineContinuation) = AsyncStream<String>.makeStream()
        self.lines = lines

        try process.run()

        Self.readLines(from: stdoutPipe.fileHandleForReading, onLine: { lineContinuation.yield($0) }) {
            lineContinuation.finish()
        }
        Self.readLines(from: stderrPipe.fileHandleForReading, onLine: { [stderrLines] line in
            stderrLines.withLock { $0 = $0.suffix(19) + [line] }
        }) {}
    }

    var recentStderr: String {
        stderrLines.withLock { $0.joined(separator: "\n") }
    }

    func write(_ data: Data) throws {
        try stdin.write(contentsOf: data)
    }

    func terminate() {
        try? stdin.close()
        if process.isRunning { process.terminate() }
    }

    /// Closing the pipes is not enough: `claude` finishes its turn, tools included, without them.
    func stop() async {
        terminate()
        for _ in 0..<60 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    func waitForExit() async -> Int32 {
        for await code in exitCode { return code }
        return process.terminationStatus
    }

    /// Reads on a dedicated thread. `FileHandle.bytes` serializes reads across all handles, so one
    /// quiet session would stall every other, and its `lines` also splits on U+2028 inside JSON.
    private static func readLines(
        from handle: FileHandle,
        onLine: @escaping @Sendable (String) -> Void,
        onEnd: @escaping @Sendable () -> Void
    ) {
        Thread.detachNewThread {
            var line = Data()
            var chunk = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = read(handle.fileDescriptor, &chunk, chunk.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                let pieces = chunk[..<count].split(separator: 0x0A, omittingEmptySubsequences: false)
                for (index, piece) in pieces.enumerated() {
                    line.append(contentsOf: piece)
                    if index < pieces.count - 1 {
                        onLine(String(decoding: line, as: UTF8.self))
                        line.removeAll()
                    }
                }
            }
            if !line.isEmpty { onLine(String(decoding: line, as: UTF8.self)) }
            onEnd()
        }
    }

    /// Apps opened from Finder get a bare PATH, so ask the user's shell when the tool is not on it.
    private static func searchPath(for tool: String, inherited: String) -> String {
        let isInstalled = inherited.split(separator: ":").contains {
            FileManager.default.isExecutableFile(atPath: "\($0)/\(tool)")
        }
        return isInstalled ? inherited : (loginShellPath ?? inherited)
    }

    private static let loginShellPath: String? = {
        let marker = "__TARMAC_PATH__"
        let result = try? ProcessGroupReaper.runCommand(
            executable: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh",
            arguments: ["-lic", "/usr/bin/printf '%s%s%s' \(marker) \"$PATH\" \(marker)"],
            workingDirectory: NSHomeDirectory(),
            timeoutSeconds: 5
        )
        let parts = result?.stdout.components(separatedBy: marker) ?? []
        return parts.count == 3 ? parts[1] : nil
    }()
}
