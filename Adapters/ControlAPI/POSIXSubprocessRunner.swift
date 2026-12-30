import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct SubprocessResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data
    public let timedOut: Bool
    public let outputTruncated: Bool

    public init(exitCode: Int32, stdout: Data, stderr: Data, timedOut: Bool, outputTruncated: Bool) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.outputTruncated = outputTruncated
    }
}

public enum SubprocessRunnerError: Error, Sendable, Equatable {
    case pipeFailed(Int32)
    case spawnFailed(Int32)
    case invalidExecutable(String)
}

/// Cross-platform `posix_spawn` subprocess runner (works on BOTH iOS arm64 and Linux x86_64/arm64 without Foundation.Process).
/// - Uses fixed `argv` array (ZERO shell interpolation).
/// - Passes a minimal sanitized environment (`PATH`, `HOME`, `TMPDIR`, `LANG`, `PERSONAL_AGENT_BOOTSTRAP_ROOT`).
/// - Caps stdout/stderr reads (`maxOutputBytes`) and terminates hung children cleanly via SIGTERM -> SIGKILL.
public enum POSIXSubprocessRunner {
    public static func run(
        executable: String,
        arguments: [String],
        environment: [String: String]? = nil,
        timeoutSeconds: TimeInterval = 12,
        maxOutputBytes: Int = 524_288
    ) async throws -> SubprocessResult {
        guard executable.hasPrefix("/"), !executable.contains("\0") else {
            throw SubprocessRunnerError.invalidExecutable(executable)
        }
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let result = try runBlocking(
                        executable: executable,
                        arguments: arguments,
                        environment: environment,
                        timeoutSeconds: timeoutSeconds,
                        maxOutputBytes: maxOutputBytes
                    )
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func runBlocking(
        executable: String,
        arguments: [String],
        environment: [String: String]?,
        timeoutSeconds: TimeInterval,
        maxOutputBytes: Int
    ) throws -> SubprocessResult {
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        guard pipe(&outPipe) == 0 else {
            throw SubprocessRunnerError.pipeFailed(errno)
        }
        guard pipe(&errPipe) == 0 else {
            let e = errno
            close(outPipe[0]); close(outPipe[1])
            throw SubprocessRunnerError.pipeFailed(e)
        }

        // Prevent parent read ends from leaking into child; set non-blocking on read ends
        _ = fcntl(outPipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(errPipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(outPipe[0], F_SETFL, O_NONBLOCK)
        _ = fcntl(errPipe[0], F_SETFL, O_NONBLOCK)

        var fileActions: posix_spawn_file_actions_t? = nil
        #if os(Linux)
        var actions = posix_spawn_file_actions_t()
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_addclose(&actions, outPipe[0])
        posix_spawn_file_actions_addclose(&actions, errPipe[0])
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&actions, outPipe[1])
        posix_spawn_file_actions_addclose(&actions, errPipe[1])
        defer { posix_spawn_file_actions_destroy(&actions) }
        #else
        posix_spawn_file_actions_init(&fileActions)
        posix_spawn_file_actions_addclose(&fileActions, outPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, errPipe[0])
        posix_spawn_file_actions_adddup2(&fileActions, outPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, errPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, outPipe[1])
        posix_spawn_file_actions_addclose(&fileActions, errPipe[1])
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        #endif
        _ = fileActions

        // Build sanitized minimal environment (prevents env injection per Spec §27.3)
        let allowedEnvKeys = ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "SSL_CERT_FILE", "PERSONAL_AGENT_BOOTSTRAP_ROOT"]
        let sourceEnv = environment ?? ProcessInfo.processInfo.environment
        var envStrings: [String] = []
        for key in allowedEnvKeys {
            if let val = sourceEnv[key], !val.contains("\0") {
                envStrings.append("\(key)=\(val)")
            }
        }

        // Only forward the explicit, task-local configuration pair. Never inherit
        // these variables from the daemon or accept an arbitrary config path.
        if let environment, let home = environment["HOME"], home.hasPrefix("/"),
           !home.contains("\0"), environment["OPENCODE_CONFIG_PROJECT_DISABLE"] == "1",
           environment["OPENCODE_CONFIG"] == home + "/opencode.json" {
            envStrings.append("OPENCODE_CONFIG=\(home)/opencode.json")
            envStrings.append("OPENCODE_CONFIG_PROJECT_DISABLE=1")
        }

        let argvStrings = [executable] + arguments
        var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgv.append(nil)
        defer {
            for ptr in cArgv { free(ptr) }
        }

        var cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) }
        cEnvp.append(nil)
        defer {
            for ptr in cEnvp { free(ptr) }
        }

        var pid: pid_t = 0
        #if os(Linux)
        let spawnRC = posix_spawn(&pid, executable, &actions, nil, &cArgv, &cEnvp)
        #else
        let spawnRC = posix_spawn(&pid, executable, &fileActions, nil, &cArgv, &cEnvp)
        #endif

        // Parent closes write ends immediately
        close(outPipe[1])
        close(errPipe[1])

        guard spawnRC == 0 else {
            close(outPipe[0])
            close(errPipe[0])
            throw SubprocessRunnerError.spawnFailed(spawnRC)
        }

        defer {
            if outPipe[0] >= 0 { close(outPipe[0]) }
            if errPipe[0] >= 0 { close(errPipe[0]) }
        }

        var stdoutData = Data()
        var stderrData = Data()
        var truncated = false
        var timedOut = false
        var outOpen = true
        var errOpen = true
        var status: Int32 = 0
        var childExited = false

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var buf = [UInt8](repeating: 0, count: 4096)

        func drainPipe(_ fd: Int32, into data: inout Data, isOpen: inout Bool) {
            while isOpen {
                let n = read(fd, &buf, buf.count)
                if n > 0 {
                    let remaining = max(0, maxOutputBytes + 1 - data.count)
                    if remaining > 0 {
                        data.append(buf, count: min(n, remaining))
                    }
                    if data.count > maxOutputBytes {
                        truncated = true
                    }
                } else if n == 0 {
                    isOpen = false
                } else {
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        break
                    }
                    if errno == EINTR { continue }
                    isOpen = false
                }
            }
        }

        while outOpen || errOpen || !childExited {
            if !childExited {
                let w = waitpid(pid, &status, WNOHANG)
                if w == pid {
                    childExited = true
                }
            }

            if outOpen { drainPipe(outPipe[0], into: &stdoutData, isOpen: &outOpen) }
            if errOpen { drainPipe(errPipe[0], into: &stderrData, isOpen: &errOpen) }

            if Date() >= deadline && !childExited {
                timedOut = true
                kill(pid, SIGTERM)
                let graceEnd = Date().addingTimeInterval(0.15)
                while Date() < graceEnd {
                    if waitpid(pid, &status, WNOHANG) == pid {
                        childExited = true
                        break
                    }
                    usleep(10_000)
                }
                if !childExited {
                    kill(pid, SIGKILL)
                    _ = waitpid(pid, &status, 0)
                    childExited = true
                }
                drainPipe(outPipe[0], into: &stdoutData, isOpen: &outOpen)
                drainPipe(errPipe[0], into: &stderrData, isOpen: &errOpen)
                break
            }

            if childExited && !outOpen && !errOpen {
                break
            }

            var fds: [pollfd] = []
            if outOpen { fds.append(pollfd(fd: outPipe[0], events: Int16(POLLIN), revents: 0)) }
            if errOpen { fds.append(pollfd(fd: errPipe[0], events: Int16(POLLIN), revents: 0)) }
            if !fds.isEmpty {
                _ = fds.withUnsafeMutableBufferPointer { ptr in
                    poll(ptr.baseAddress, nfds_t(ptr.count), 20)
                }
            } else {
                usleep(10_000)
            }
        }

        if !childExited {
            _ = waitpid(pid, &status, 0)
        }

        // Standard POSIX wait status decoding
        let exitCode: Int32
        if (status & 0x7F) == 0 {
            exitCode = (status >> 8) & 0xFF
        } else {
            exitCode = 128 + (status & 0x7F)
        }

        return SubprocessResult(
            exitCode: exitCode,
            stdout: stdoutData,
            stderr: stderrData,
            timedOut: timedOut,
            outputTruncated: truncated
        )
    }
}
