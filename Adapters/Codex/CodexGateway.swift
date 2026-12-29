import Foundation
import PersonalAgentContracts
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public struct CodexExecutionSummary: Sendable, Equatable {
    public let localTaskID: String
    public let threadID: String?
    public let turnID: String?
    public let exitCode: Int32
    public let timedOut: Bool
    public let events: [CodexExecEvent]
    public let diffSummary: String?
    public let testsPassed: Bool?
    public let requiresUserApproval: Bool
    public let durationMs: Double

    public init(
        localTaskID: String,
        threadID: String?,
        turnID: String?,
        exitCode: Int32,
        timedOut: Bool,
        events: [CodexExecEvent],
        diffSummary: String?,
        testsPassed: Bool?,
        requiresUserApproval: Bool,
        durationMs: Double
    ) {
        self.localTaskID = localTaskID
        self.threadID = threadID
        self.turnID = turnID
        self.exitCode = exitCode
        self.timedOut = timedOut
        self.events = events
        self.diffSummary = diffSummary
        self.testsPassed = testsPassed
        self.requiresUserApproval = requiresUserApproval
        self.durationMs = durationMs
    }
}

public enum CodexTaskOutcome: Sendable, Equatable {
    case reviewableBundleOnly(CodexReviewableTaskBundle)
    case executed(CodexExecutionSummary)
    case deniedPolicy(code: String, reason: String)
}

/// Spec §11.5 Codex CLI Entitlement & Isolation Auditor.
/// Community RootHide Codex ports frequently carry `platform-application`, `no-sandbox`,
/// `storage.AppBundles`, and `storage.AppDataContainers`. Running as UID 501 alone does NOT
/// establish a safe boundary; automated execution stays blocked unless zero dangerous
/// entitlements exist AND enforceable OS isolation is empirically proven.
public enum CodexEntitlementAuditor {
    public static func auditEntitlementsXML(
        _ plistXML: String,
        binaryPath: String,
        enforceableOSIsolationProven: Bool = false
    ) -> CodexIsolationAuditReport {
        var found: [CodexDangerousEntitlement] = []
        for entitlement in CodexDangerousEntitlement.allCases {
            if plistXML.contains(entitlement.rawValue) {
                found.append(entitlement)
            }
        }
        let summary: String
        if !found.isEmpty {
            let names = found.map(\.rawValue).joined(separator: ", ")
            summary = "检测到高风险权限签名（\(names)）；仅非 root（UID 501）或独立 HOME 无法构成安全隔离边界，已禁用自动执行并降级为人工可审核任务包（Spec §11.5）。"
        } else if !enforceableOSIsolationProven {
            summary = "未检测到已知高风险权限键，但目标设备尚未完成可强制执行的 OS 级隔离实测，自动执行保持禁用（Spec §11.5）。"
        } else {
            summary = "已通过权限签名审计且具备经证实的 OS 级隔离边界，允许在受限工作区内按需执行。"
        }
        return CodexIsolationAuditReport(
            binaryPath: binaryPath,
            dangerousEntitlementsFound: found,
            enforceableOSIsolationProven: enforceableOSIsolationProven,
            summary: summary
        )
    }

    public static func auditBinary(
        atPath binaryPath: String,
        entitlementsPlistPath: String? = nil,
        enforceableOSIsolationProven: Bool = false
    ) -> CodexIsolationAuditReport {
        var foundSet = Set<CodexDangerousEntitlement>()

        if let plistPath = entitlementsPlistPath,
           let plistData = FileManager.default.contents(atPath: plistPath),
           let plistStr = String(data: plistData, encoding: .utf8) {
            for entitlement in CodexDangerousEntitlement.allCases where plistStr.contains(entitlement.rawValue) {
                foundSet.insert(entitlement)
            }
        }

        // Byte-level scan (immune to Mach-O embedded NUL bytes) across full binary or trailing 4 MiB code signature region
        if let binData = FileManager.default.contents(atPath: binaryPath) {
            let sample = binData.count > 4 * 1024 * 1024 ? binData.suffix(4 * 1024 * 1024) : binData
            for entitlement in CodexDangerousEntitlement.allCases {
                let needle = Data(entitlement.rawValue.utf8)
                if sample.range(of: needle) != nil {
                    foundSet.insert(entitlement)
                }
            }
        }

        let orderedFound = CodexDangerousEntitlement.allCases.filter { foundSet.contains($0) }
        let summary: String
        if !orderedFound.isEmpty {
            let names = orderedFound.map(\.rawValue).joined(separator: ", ")
            summary = "在二进制/签名中检测到高风险权限键（\(names)）；已禁用 Codex 自动执行并降级为人工可审核任务包（Spec §11.5）。"
        } else if !enforceableOSIsolationProven {
            summary = "二进制字节扫描未发现已知高风险权限键，但目标设备尚未完成可强制执行的 OS 级隔离实测，自动执行保持禁用（Spec §11.5）。"
        } else {
            summary = "二进制字节扫描与 OS 级隔离证明均已通过，允许在受限工作区内按需执行。"
        }
        return CodexIsolationAuditReport(
            binaryPath: binaryPath,
            dangerousEntitlementsFound: orderedFound,
            enforceableOSIsolationProven: enforceableOSIsolationProven,
            summary: summary
        )
    }
}

/// Spec §11.4 JSON-RPC 2.0 wire formatter for `codex app-server` and fault-tolerant parser for `codex exec --json`.
public enum CodexWireProtocol {
    public static func makeJSONRPCRequest(
        id: String,
        method: CodexAppServerMethod,
        params: [String: JSONValue]
    ) throws -> Data {
        let envelope: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "id": .string(id),
            "method": .string(method.rawValue),
            "params": .object(params)
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(envelope)
        data.append(0x0A) // NDJSON stdio newline framing
        return data
    }

    public static func parseExecJSONLines(_ data: Data) -> [CodexExecEvent] {
        guard let raw = String(data: data, encoding: .utf8), !raw.isEmpty else {
            return []
        }
        var events: [CodexExecEvent] = []
        for rawSub in raw.split(whereSeparator: \.isNewline) {
            let line = String(rawSub).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            guard let lineData = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                events.append(CodexExecEvent(type: "non_json", message: line, rawLine: line))
                continue
            }
            let type = (obj["type"] as? String) ?? "unknown"
            let threadID = (obj["thread_id"] as? String) ?? (obj["threadId"] as? String)
            let turnID = (obj["turn_id"] as? String) ?? (obj["turnId"] as? String)
            let message = (obj["message"] as? String) ?? (obj["text"] as? String)
            let diffSummary = (obj["diff_summary"] as? String) ?? (obj["diff"] as? String)
            let testsPassed = obj["tests_passed"] as? Bool
            let requiresApproval = (obj["requires_approval"] as? Bool) ?? (type == "approval_request")
            events.append(CodexExecEvent(
                type: type,
                threadID: threadID,
                turnID: turnID,
                message: message,
                diffSummary: diffSummary,
                testsPassed: testsPassed,
                requiresApproval: requiresApproval,
                rawLine: line
            ))
        }
        return events
    }
}

/// Phase 5 Local Codex CLI Gateway implementing Spec §11.4, §11.5, §15.3, §23.2.
/// - Maintains `activeProcessCount == 0` at idle and enforces concurrency = 1.
/// - Hard-blocks autonomous git push, public repo creation, PR merge, and software publishing.
/// - Enforces workspace root containment (blocks traversal/outside repo writes).
/// - When `auditReport.automatedExecutionAllowed == false`, NEVER spawns `codex`; emits a
///   structured `CodexReviewableTaskBundle` for explicit human review (Spec §11.5).
public actor CodexExecutionGateway {
    public private(set) var activeProcessCount: Int = 0
    public private(set) var latestAuditReport: CodexIsolationAuditReport?
    private var sessionMappingsByTaskID: [String: CodexSessionMapping] = [:]
    private let baseWorkDirectory: String
    private let runtimePATH: String

    public init(
        baseWorkDirectory: String = NSTemporaryDirectory(),
        runtimePATH: String = "/usr/local/bin:/usr/bin:/bin"
    ) {
        self.baseWorkDirectory = baseWorkDirectory
        self.runtimePATH = runtimePATH
    }

    public func mapping(forLocalTaskID taskID: String) -> CodexSessionMapping? {
        sessionMappingsByTaskID[taskID]
    }

    public func submitDevelopmentTask(
        _ spec: CodexDevelopmentTaskSpec,
        auditReport: CodexIsolationAuditReport,
        executablePath: String? = nil
    ) async -> CodexTaskOutcome {
        self.latestAuditReport = auditReport

        // 1. Spec §11.4: Hard-block autonomous git push / PR merge / release / public repo creation
        if spec.allowGitPush || spec.allowCreatePublicRepo || spec.allowMergePR || spec.allowReleasePublish {
            return .deniedPolicy(
                code: "codex_autonomous_publish_forbidden",
                reason: "按规范 §11.4，Codex CLI 默认禁止自动推送 Git、创建公开仓库、合并 PR 或发布软件。"
            )
        }

        // 2. Enforce strict workspace containment (prevent unauthorized repo/directory escape)
        let rootURL = URL(fileURLWithPath: spec.writableWorkspaceRoot).standardizedFileURL.resolvingSymlinksInPath()
        let repoURL = URL(fileURLWithPath: spec.repositoryPath).standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard repoURL.path == rootURL.path || repoURL.path.hasPrefix(rootPrefix) else {
            return .deniedPolicy(
                code: "codex_workspace_escape_blocked",
                reason: "目标仓库路径（\(repoURL.path)）超出授权工作区边界（\(rootURL.path)），已拒绝执行。"
            )
        }

        // 3. Spec §11.5 Isolation Gate: without proven OS isolation, NEVER spawn Codex — output reviewable task bundle!
        guard auditReport.automatedExecutionAllowed else {
            let bundle = CodexReviewableTaskBundle(
                localTaskID: spec.localTaskID,
                isolationReason: auditReport.summary,
                repositoryPath: repoURL.path,
                branchName: spec.branchName,
                taskSummary: spec.taskDescription,
                recommendedManualCommands: [
                    "git -C \(repoURL.path) status -sb",
                    "git -C \(repoURL.path) checkout -b \(spec.branchName)",
                    "# 请在人工复核隔离边界后，手动运行 codex exec --json 或在受控开发机执行"
                ],
                blockedAutomaticActions: [
                    "codex_automated_execution",
                    "git_push",
                    "create_public_repo",
                    "merge_pr",
                    "publish_release",
                    "device_system_settings_mutation"
                ]
            )
            return .reviewableBundleOnly(bundle)
        }

        // 4. Concurrency = 1 + isolated 0700 runtime dir + sanitized env
        guard activeProcessCount == 0 else {
            return .deniedPolicy(code: "codex_concurrency_limit", reason: "重型执行器并发上限为 1，请等待当前开发任务结束。")
        }
        guard let binPath = executablePath,
              binPath.hasPrefix("/"),
              FileManager.default.isExecutableFile(atPath: binPath) else {
            return .deniedPolicy(code: "codex_binary_unavailable", reason: "未检测到可执行的 Codex CLI 二进制路径。")
        }

        let safeSlug = spec.localTaskID.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression)
        let isolatedHome = URL(fileURLWithPath: baseWorkDirectory, isDirectory: true)
            .appendingPathComponent("codex-home-\(safeSlug)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let isolatedTmp = isolatedHome.appendingPathComponent("tmp", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: isolatedTmp, withIntermediateDirectories: true)
            _ = chmod(isolatedHome.path, mode_t(0o700))
            _ = chmod(isolatedTmp.path, mode_t(0o700))
        } catch {
            return .deniedPolicy(code: "codex_workspace_init_failed", reason: "创建隔离目录失败：\(error.localizedDescription)")
        }

        activeProcessCount += 1
        let startNs = DispatchTime.now().uptimeNanoseconds
        defer {
            activeProcessCount = max(0, activeProcessCount - 1)
            try? FileManager.default.removeItem(at: isolatedHome)
        }

        let sanitizedEnv: [String: String] = [
            "PATH": runtimePATH,
            "HOME": isolatedHome.path,
            "TMPDIR": isolatedTmp.path,
            "LANG": "en_US.UTF-8"
        ]

        // Scoped task prompt containing ONLY spec-authorized fields (Spec §11.4)
        var scopedPrompt = "Repo: \(repoURL.path)\nBranch: \(spec.branchName)\nTask: \(spec.taskDescription)"
        if let errCtx = spec.relevantErrorContext, !errCtx.isEmpty {
            scopedPrompt += "\nErrors: \(errCtx)"
        }
        scopedPrompt += "\nConstraints: Do NOT git push, merge PR, publish, or modify outside \(rootURL.path)."

        do {
            let result = try await POSIXSubprocessRunner.run(
                executable: binPath,
                arguments: ["exec", "--json", scopedPrompt],
                environment: sanitizedEnv,
                timeoutSeconds: max(5.0, min(spec.maxDurationSeconds, 600.0))
            )
            let durationMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0
            let events = CodexWireProtocol.parseExecJSONLines(result.stdout)
            let threadID = events.compactMap(\.threadID).last
            let turnID = events.compactMap(\.turnID).last
            let diffSummary = events.compactMap(\.diffSummary).last
            let testsPassed = events.compactMap(\.testsPassed).last
            let needsApproval = events.contains(where: \.requiresApproval)

            if let threadID, let turnID {
                sessionMappingsByTaskID[spec.localTaskID] = CodexSessionMapping(
                    localTaskID: spec.localTaskID,
                    threadID: threadID,
                    turnID: turnID,
                    workspaceRoot: rootURL.path
                )
            }

            return .executed(CodexExecutionSummary(
                localTaskID: spec.localTaskID,
                threadID: threadID,
                turnID: turnID,
                exitCode: result.exitCode,
                timedOut: result.timedOut,
                events: events,
                diffSummary: diffSummary,
                testsPassed: testsPassed,
                requiresUserApproval: needsApproval,
                durationMs: durationMs
            ))
        } catch {
            return .deniedPolicy(code: "codex_spawn_failed", reason: "启动 Codex CLI 失败：\(error)")
        }
    }
}
