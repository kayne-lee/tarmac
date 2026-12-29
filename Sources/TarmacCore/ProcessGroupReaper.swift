import Darwin
import Foundation

public struct ProcessExecutionResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum ProcessGroupError: Error, LocalizedError, Sendable {
    case spawnFailed(errno: Int32, executable: String)
    case nonZeroExit(command: String, exitCode: Int32, stderr: String)

    public var errorDescription: String? {
        switch self {
        case let .spawnFailed(code, exe):
            return "Failed to spawn '\(exe)' (errno \(code): \(String(cString: strerror(code))))"
        case let .nonZeroExit(cmd, code, stderr):
            return "Command '\(cmd)' exited with \(code): \(stderr)"
        }
    }
}

/// Manages POSIX process groups so dev servers and agent child trees can be
/// terminated deterministically without leaving zombie port-holders behind.
public enum ProcessGroupReaper {
    /// Spawns an executable in its own POSIX process group (PGID == child PID)
    /// using `posix_spawn` + `POSIX_SPAWN_SETPGROUP`, returning the child PID/PGID.
    public static func spawnIsolatedProcessGroup(
        executable: String,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String]? = nil
    ) throws -> pid_t {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }

        let flags = Int16(POSIX_SPAWN_SETPGROUP)
        posix_spawnattr_setflags(&attr, flags)
        posix_spawnattr_setpgroup(&attr, 0)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addchdir_np(&fileActions, workingDirectory)

        let argvStrings = [executable] + arguments
        var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        defer { cArgv.forEach { if let p = $0 { free(p) } } }

        let envDict = environment ?? ProcessInfo.processInfo.environment
        let envStrings = envDict.map { "\($0.key)=\($0.value)" }
        var cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer { cEnvp.forEach { if let p = $0 { free(p) } } }

        var pid: pid_t = 0
        let status = posix_spawn(&pid, executable, &fileActions, &attr, &cArgv, &cEnvp)
        if status != 0 {
            throw ProcessGroupError.spawnFailed(errno: status, executable: executable)
        }
        return pid
    }

    /// Returns true if any process in the given process group is still alive.
    public static func isProcessGroupAlive(pgid: pid_t) -> Bool {
        guard pgid > 0 else { return false }
        let res = kill(-pgid, 0)
        if res == 0 { return true }
        return errno == EPERM
    }

    /// Sends SIGTERM to the entire process group, waits up to `gracePeriodSeconds`,
    /// then escalates to SIGKILL and reaps the leader if it is our direct child.
    public static func terminateProcessGroup(
        pgid: pid_t,
        gracePeriodSeconds: TimeInterval = 1.5
    ) {
        guard pgid > 0 else { return }
        _ = kill(-pgid, SIGTERM)

        let deadline = Date().addingTimeInterval(gracePeriodSeconds)
        while Date() < deadline {
            var status: Int32 = 0
            _ = waitpid(pgid, &status, WNOHANG)
            if !isProcessGroupAlive(pgid: pgid) {
                return
            }
            usleep(50_000)
        }

        _ = kill(-pgid, SIGKILL)
        usleep(50_000)
        var status: Int32 = 0
        _ = waitpid(pgid, &status, WNOHANG)
    }

    /// Runs a short synchronous command (e.g., `git`, setup hook) and captures output.
    public static func runCommand(
        executable: String,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String]? = nil
    ) throws -> ProcessExecutionResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
        if let environment {
            process.environment = environment
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        return ProcessExecutionResult(
            exitCode: process.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errData, as: UTF8.self)
        )
    }
}
