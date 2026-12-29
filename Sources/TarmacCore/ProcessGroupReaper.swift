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
    case timedOut(command: String, seconds: TimeInterval)

    public var errorDescription: String? {
        switch self {
        case let .spawnFailed(code, exe):
            return "Failed to spawn '\(exe)' (errno \(code): \(String(cString: strerror(code))))"
        case let .nonZeroExit(cmd, code, stderr):
            return "Command '\(cmd)' exited with \(code): \(stderr)"
        case let .timedOut(cmd, seconds):
            return "Command '\(cmd)' did not finish within \(Int(seconds))s and was stopped"
        }
    }
}

/// Manages POSIX process groups so dev servers and agent child trees can be
/// terminated deterministically without leaving zombie port-holders behind.
public enum ProcessGroupReaper {
    /// Spawns an executable in its own POSIX process group (PGID == child PID)
    /// using `posix_spawn` + `POSIX_SPAWN_SETPGROUP`, returning the child PID/PGID.
    /// stdin is `/dev/null`; output goes to the given files, or `/dev/null`.
    public static func spawnIsolatedProcessGroup(
        executable: String,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String]? = nil,
        stdoutPath: String = "/dev/null",
        stderrPath: String = "/dev/null"
    ) throws -> pid_t {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }

        let flags = Int16(
            POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        )
        posix_spawnattr_setflags(&attr, flags)
        // Dispatch threads block SIGTERM and children inherit that, which would force a SIGKILL.
        var noSignals = sigset_t(), allSignals = sigset_t()
        sigemptyset(&noSignals)
        sigfillset(&allSignals)
        posix_spawnattr_setsigmask(&attr, &noSignals)
        posix_spawnattr_setsigdefault(&attr, &allSignals)
        posix_spawnattr_setpgroup(&attr, 0)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addchdir_np(&fileActions, workingDirectory)
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, stdoutPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, stderrPath, O_WRONLY | O_CREAT | O_APPEND, 0o600)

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

    /// `kill(-1)` signals every process the user owns, and our own group would take Tarmac down.
    private static func isSignallable(_ pgid: pid_t) -> Bool {
        pgid > 1 && pgid != getpgrp()
    }

    /// Start time (seconds since epoch) of a live or not-yet-reaped process. Together with the
    /// pid this identifies a process, because the kernel reuses pids.
    public static func startTime(of pid: pid_t) -> Double? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        // arg 1 also finds zombies, i.e. children that exited but were not waited for.
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 1, &info, size) == size else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
    }

    /// Returns true if any process in the given process group is still alive.
    public static func isProcessGroupAlive(pgid: pid_t) -> Bool {
        guard isSignallable(pgid) else { return false }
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
        guard isSignallable(pgid) else { return }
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

    /// Runs a synchronous command (e.g., `git`, setup hook) and captures output.
    /// Output goes to files, not pipes: a chatty command cannot deadlock, and a background child
    /// that inherits the descriptors cannot keep us waiting after the command itself exits.
    public static func runCommand(
        executable: String,
        arguments: [String],
        workingDirectory: String,
        environment: [String: String]? = nil,
        timeoutSeconds: TimeInterval = 600,
        stopsBackgroundChildren: Bool = false
    ) throws -> ProcessExecutionResult {
        let outputBase = FileManager.default.temporaryDirectory
            .appendingPathComponent("tarmac-cmd-\(UUID().uuidString)").path
        let stdoutPath = outputBase + ".out"
        let stderrPath = outputBase + ".err"
        defer {
            unlink(stdoutPath)
            unlink(stderrPath)
        }

        let pid = try spawnIsolatedProcessGroup(
            executable: executable,
            arguments: arguments,
            workingDirectory: workingDirectory,
            environment: environment,
            stdoutPath: stdoutPath,
            stderrPath: stderrPath
        )

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var status: Int32 = 0
        while true {
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid { break }
            if waited == -1, errno != EINTR {
                throw ProcessGroupError.spawnFailed(errno: errno, executable: executable)
            }
            if Date() >= deadline {
                terminateProcessGroup(pgid: pid)
                throw ProcessGroupError.timedOut(
                    command: ([executable] + arguments).joined(separator: " "),
                    seconds: timeoutSeconds
                )
            }
            usleep(5_000)
        }

        if stopsBackgroundChildren, isProcessGroupAlive(pgid: pid) {
            terminateProcessGroup(pgid: pid)
        }

        let signal = status & 0x7f
        func read(_ path: String) -> String {
            String(decoding: FileManager.default.contents(atPath: path) ?? Data(), as: UTF8.self)
        }
        return ProcessExecutionResult(
            exitCode: signal == 0 ? (status >> 8) & 0xff : 128 + signal,
            stdout: read(stdoutPath),
            stderr: read(stderrPath)
        )
    }
}
