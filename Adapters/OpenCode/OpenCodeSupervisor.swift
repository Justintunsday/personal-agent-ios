import Foundation
import PersonalAgentContracts
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct OpenCodeSupervisorConfig: Sendable, Equatable {
    public let executablePath: String
    public let baseWorkDirectory: String
    public let runtimePATH: String
    public let cleanupWorkspaceAfterRun: Bool
    public let maxOutputBytes: Int

    public init(
        executablePath: String = "/usr/local/bin/opencode",
        baseWorkDirectory: String = NSTemporaryDirectory(),
        runtimePATH: String = "/usr/local/bin:/usr/bin:/bin",
        cleanupWorkspaceAfterRun: Bool = true,
        maxOutputBytes: Int = 524_288
    ) {
        self.executablePath = executablePath
        self.baseWorkDirectory = baseWorkDirectory
        self.runtimePATH = runtimePATH
        self.cleanupWorkspaceAfterRun = cleanupWorkspaceAfterRun
        self.maxOutputBytes = maxOutputBytes
    }
}

public struct OpenCodeExecutionResult: Sendable, Equatable {
    public let taskID: String
    public let exitCode: Int32
    public let timedOut: Bool
    public let outputTruncated: Bool
    public let events: [OpenCodeTaskEvent]
    public let finalText: String?
    public let workspacePath: String
    public let durationMs: Double

    public init(
        taskID: String,
        exitCode: Int32,
        timedOut: Bool,
        outputTruncated: Bool,
        events: [OpenCodeTaskEvent],
        finalText: String?,
        workspacePath: String,
        durationMs: Double
    ) {
        self.taskID = taskID
        self.exitCode = exitCode
        self.timedOut = timedOut
        self.outputTruncated = outputTruncated
        self.events = events
        self.finalText = finalText
        self.workspacePath = workspacePath
        self.durationMs = durationMs
    }
}

public enum OpenCodeSupervisorError: Error, Sendable, Equatable {
    case concurrencyLimitReached
    case invalidExecutable(String)
    case emptyPrompt
    case workspaceCreationFailed(String)
}

/// Fault-tolerant JSONL parser for `opencode run --standalone --format json` stdout streams.
public enum OpenCodeEventParser {
    public static func parseJSONLines(_ data: Data) -> [OpenCodeTaskEvent] {
        guard let raw = String(data: data, encoding: .utf8), !raw.isEmpty else {
            return []
        }
        var events: [OpenCodeTaskEvent] = []
        for rawSub in raw.split(whereSeparator: \.isNewline) {
            let line = String(rawSub).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                events.append(OpenCodeTaskEvent(type: "non_json", text: line, toolName: nil, rawLine: line))
                continue
            }
            let type = (obj["type"] as? String) ?? "unknown"
            let part = obj["part"] as? [String: Any]
            let text = (obj["text"] as? String)
                ?? (part?["text"] as? String)
                ?? (obj["content"] as? String)
                ?? (obj["message"] as? String)
            let toolName = (obj["tool"] as? String)
                ?? (part?["tool"] as? String)
                ?? (obj["name"] as? String)
            events.append(OpenCodeTaskEvent(type: type, text: text, toolName: toolName, rawLine: line))
        }
        return events
    }

    public static func extractFinalText(from events: [OpenCodeTaskEvent]) -> String? {
        let texts = events.compactMap { event -> String? in
            guard event.type == "text" || event.type == "result" || event.type == "assistant" else {
                return nil
            }
            guard let t = event.text?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else {
                return nil
            }
            return t
        }
        guard !texts.isEmpty else { return nil }
        return texts.joined(separator: "\n")
    }
}

/// On-demand headless OpenCode 2.6.7 supervisor implementing Spec §6.2, §11.3, §15.3, §23.2.
/// - ZERO resident idle processes (`activeProcessCount == 0` whenever idle).
/// - Strict concurrency = 1 (never launches parallel heavy Node.js runtimes).
/// - Isolated per-task `0700` workspace (`HOME` & `TMPDIR` confined; global config, SSH keys, API secrets, and IRB credentials NEVER inherited).
/// - Uses `POSIXSubprocessRunner` (`posix_spawn` with fixed argv `["run", "--standalone", "--format", "json", prompt]`, zero shell).
public actor OpenCodeSupervisor {
    public let config: OpenCodeSupervisorConfig
    public private(set) var activeProcessCount: Int = 0
    public private(set) var totalRunsCompleted: Int = 0

    public init(config: OpenCodeSupervisorConfig = OpenCodeSupervisorConfig()) {
        self.config = config
    }

    public func runHeadlessTask(_ request: OpenCodeTaskRequest) async throws -> OpenCodeExecutionResult {
        guard activeProcessCount == 0 else {
            throw OpenCodeSupervisorError.concurrencyLimitReached
        }
        let prompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            throw OpenCodeSupervisorError.emptyPrompt
        }
        guard config.executablePath.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: config.executablePath) else {
            throw OpenCodeSupervisorError.invalidExecutable(config.executablePath)
        }

        // Create strictly isolated 0700 task workspace & tmpdir
        let safeTaskSlug = request.taskID.replacingOccurrences(
            of: "[^A-Za-z0-9_-]",
            with: "_",
            options: .regularExpression
        )
        let workspaceURL = URL(fileURLWithPath: config.baseWorkDirectory, isDirectory: true)
            .appendingPathComponent("opencode-task-\(safeTaskSlug)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let tmpURL = workspaceURL.appendingPathComponent("tmp", isDirectory: true)

        do {
            try FileManager.default.createDirectory(at: tmpURL, withIntermediateDirectories: true)
            _ = chmod(workspaceURL.path, mode_t(0o700))
            _ = chmod(tmpURL.path, mode_t(0o700))
            // Write restricted OpenCode config inside isolated HOME so global tools/shell stay disabled
            let isolatedConfig: [String: Any] = [
                "$schema": "https://opencode.ai/config.json",
                "permission": [
                    "bash": "deny",
                    "edit": "deny",
                    "webfetch": "deny"
                ],
                "allowed_restricted_mcp_tools": request.allowedTools
            ]
            let cfgData = try JSONSerialization.data(withJSONObject: isolatedConfig, options: [.sortedKeys, .prettyPrinted])
            let cfgURL = workspaceURL.appendingPathComponent("opencode.json")
            try cfgData.write(to: cfgURL, options: .atomic)
            _ = chmod(cfgURL.path, mode_t(0o600))
        } catch {
            throw OpenCodeSupervisorError.workspaceCreationFailed(error.localizedDescription)
        }

        activeProcessCount += 1
        let startNs = DispatchTime.now().uptimeNanoseconds
        defer {
            activeProcessCount = max(0, activeProcessCount - 1)
            if config.cleanupWorkspaceAfterRun {
                try? FileManager.default.removeItem(at: workspaceURL)
            }
        }

        // Minimal sanitized env ONLY: no host API keys, no IRB secrets, no SSH_AUTH_SOCK, no OPENCODE_SERVER_PASSWORD
        let sanitizedEnv: [String: String] = [
            "PATH": config.runtimePATH,
            "HOME": workspaceURL.path,
            // OpenCode 2.6.7 otherwise discovers the caller's project config.
            "OPENCODE_CONFIG": workspaceURL.appendingPathComponent("opencode.json").path,
            "OPENCODE_CONFIG_PROJECT_DISABLE": "1",
            "TMPDIR": tmpURL.path,
            "LANG": "en_US.UTF-8"
        ]

        let timeout = max(1.0, min(request.maxDurationSeconds, 300.0))
        let subprocessResult = try await POSIXSubprocessRunner.run(
            executable: config.executablePath,
            arguments: ["run", "--standalone", "--format", "json", prompt],
            environment: sanitizedEnv,
            timeoutSeconds: timeout,
            maxOutputBytes: config.maxOutputBytes
        )

        let durationMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
        let events = OpenCodeEventParser.parseJSONLines(subprocessResult.stdout)
        let finalText = OpenCodeEventParser.extractFinalText(from: events)
        totalRunsCompleted += 1

        return OpenCodeExecutionResult(
            taskID: request.taskID,
            exitCode: subprocessResult.exitCode,
            timedOut: subprocessResult.timedOut,
            outputTruncated: subprocessResult.outputTruncated,
            events: events,
            finalText: finalText,
            workspacePath: workspaceURL.path,
            durationMs: durationMs
        )
    }
}
