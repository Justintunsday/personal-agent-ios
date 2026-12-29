import Foundation
import PersonalAgentContracts

/// Optional On-Device Local Model Gateway implementing Spec §4.3 & §31 honesty rules.
/// - Never claims arbitrary offline natural language understanding when no device-verified local model exists.
/// - Enforces device verification + peak memory budget checks before reporting `.ready`.
/// - Provides strictly bounded deterministic local command matching for offline-only read queries.
public actor LocalModelRuntimeGateway {
    private var configuredProfile: LocalModelProfile?
    private let maxMemoryBudgetMB: Int

    public init(profile: LocalModelProfile? = nil, maxMemoryBudgetMB: Int = 1024) {
        self.configuredProfile = profile
        self.maxMemoryBudgetMB = maxMemoryBudgetMB
    }

    public func configure(profile: LocalModelProfile?) {
        self.configuredProfile = profile
    }

    public func evaluateAvailability() -> LocalModelAvailability {
        guard let profile = configuredProfile else {
            return .unconfigured(
                honestExplanation: "未安装经目标设备验收的端侧模型；离线仅本机模式仅支持确定性已授权操作，不宣称任意自然语言理解（Spec §4.3, §31）。"
            )
        }
        guard profile.deviceVerified else {
            return .unverifiedOnDevice(
                profile: profile,
                reason: "端侧模型 \(profile.modelID) 尚未完成目标 iPhone 内存、热压与结构化 JSON 输出真机验收（Spec §31）。"
            )
        }
        guard profile.estimatedPeakMemoryMB <= maxMemoryBudgetMB else {
            return .memoryBudgetExceeded(profile: profile, maxAllowedMB: maxMemoryBudgetMB)
        }
        return .ready(profile: profile)
    }

    /// Strictly bounded deterministic offline router for P0 read-only checks (NEVER guesses writes!).
    public func matchDeterministicOfflineRead(utterance: String, messageID: String) -> ActionProposal? {
        let normalized = utterance.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let deviceInfoTriggers = ["设备信息", "查看设备信息", "当前设备状态", "device info", "system info"]
        if deviceInfoTriggers.contains(where: { normalized == $0 || normalized == "帮我\($0)" }) {
            return ActionProposal(
                messageID: messageID,
                intent: "offline deterministic device info read",
                targetCapability: "device.info",
                parameters: [:],
                modelSuggestedRisk: .p0ReadOnly
            )
        }
        return nil
    }
}

/// Unified Phase 5 System Entry Gateway for Siri Native Bridge, App Intents / Shortcuts,
/// Widget, and Live Activity (Spec §19.4, §22, §26 Phase 5).
/// - Guarantees that Siri Native Bridge NEVER connects directly to a root OpenCode backend.
/// - Routes every system entry invocation strictly through `agentd` (`AgentOrchestrator`) + `PolicyEngine`.
/// - Enforces lock-screen privacy redaction for Siri summaries, Widgets, and Live Activities.
public actor SystemEntryGateway {
    private let store: SQLiteStore

    public init(store: SQLiteStore) {
        self.store = store
    }

    public func handleInvocation(
        _ invocation: SystemEntryInvocation,
        orchestrator: AgentOrchestrator
    ) async throws -> SystemEntryResponse {
        let trimmed = invocation.utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw IPCErrorPayload(code: "empty_system_entry_utterance", message: "系统入口指令不能为空。")
        }

        // Synchronize device lock posture into authoritative PolicyEngine before routing (Spec §17.2)
        let previousLockState = await orchestrator.policyEngine.isDeviceLocked()
        if invocation.isDeviceLocked {
            await orchestrator.policyEngine.setDeviceLocked(true)
        }
        defer {
            let restore = previousLockState
            let policy = orchestrator.policyEngine
            if invocation.isDeviceLocked && !restore {
                Task { await policy.setDeviceLocked(false) }
            }
        }

        let convID = invocation.conversationID ?? "conv-system-entry-\(invocation.source.rawValue)"
        let submitReq = SubmitMessageRequest(
            conversationID: convID,
            clientMessageID: "sysentry:\(invocation.source.rawValue):\(invocation.requestID)",
            text: trimmed,
            preferences: MessageRoutingPreferences(localOnly: invocation.localOnly)
        )
        let result = try await orchestrator.submitMessage(submitReq)

        // Ensure lock state is restored deterministically before returning
        if invocation.isDeviceLocked && !previousLockState {
            await orchestrator.policyEngine.setDeviceLocked(false)
        }

        let pendingApproval = result.pendingApproval
        let spoken: String
        let lockSafe: String

        if let approval = pendingApproval {
            spoken = "该操作（\(approval.title)）需要你打开个人助手并明确确认后才会执行。"
            lockSafe = "个人助手有一项操作需要解锁后确认。"
        } else if let reply = result.assistantMessage?.content, !reply.isEmpty {
            spoken = reply
            lockSafe = "个人助手已处理你的请求，解锁后可查看详情。"
        } else if let task = result.task, task.state == .waitingExternal {
            spoken = "已提交异步任务，完成后将通知你。"
            lockSafe = "个人助手有一项任务正在后台进行。"
        } else {
            spoken = "个人助手已收到请求。"
            lockSafe = "个人助手已收到请求。"
        }

        try? await store.appendAuditEvent(AuditEventRecord(
            taskID: result.task?.id,
            category: "system_entry",
            action: invocation.source.rawValue,
            decision: pendingApproval != nil ? "routed_agentd_awaiting_approval" : "routed_agentd",
            actor: "system_entry_gateway",
            detail: "routed_via=agentd direct_root_backend=false locked=\(invocation.isDeviceLocked) task_state=\(result.task?.state.rawValue ?? "none")"
        ))

        return SystemEntryResponse(
            requestID: invocation.requestID,
            source: invocation.source,
            routedViaAgentd: true,
            directRootBackendUsed: false,
            spokenSummary: invocation.isDeviceLocked ? lockSafe : spoken,
            lockScreenSafeSummary: lockSafe,
            requiresAppOpenForApproval: pendingApproval != nil,
            pendingApprovalID: pendingApproval?.id,
            taskID: result.task?.id,
            taskState: result.task?.state
        )
    }

    /// Generates privacy-safe Widget & Live Activity snapshots (Spec §19.4, §22).
    /// Lock-screen text NEVER leaks private conversation text, calendar contents, or Dot replies.
    public func buildLiveActivitySnapshot(now: Date = Date()) async throws -> LiveActivityTaskStateSnapshot {
        let activeTasks = try await store.listTasks(activeOnly: true, limit: 50)
        let pendingApprovals = try await store.listPendingApprovals()
        let waitingDotCount = activeTasks.filter { $0.executor == .dot && $0.state == .waitingExternal }.count
        let primary = activeTasks.first

        let unlockedBanner: String
        if !pendingApprovals.isEmpty {
            unlockedBanner = "待确认操作：\(pendingApprovals[0].title)（共 \(pendingApprovals.count) 项）"
        } else if let primary {
            unlockedBanner = "\(primary.title)（\(primary.state.rawValue)）"
        } else {
            unlockedBanner = "当前无运行中任务"
        }

        let lockSafe: String
        if !pendingApprovals.isEmpty {
            lockSafe = "个人助手：\(pendingApprovals.count) 项操作待解锁确认"
        } else if !activeTasks.isEmpty {
            lockSafe = "个人助手：\(activeTasks.count) 项任务进行中"
        } else {
            lockSafe = "个人助手：空闲"
        }

        return LiveActivityTaskStateSnapshot(
            activeTaskCount: activeTasks.count,
            pendingApprovalCount: pendingApprovals.count,
            waitingDotTaskCount: waitingDotCount,
            primaryTaskID: primary?.id,
            primaryTaskState: primary?.state,
            unlockedBannerText: unlockedBanner,
            lockScreenSafeText: lockSafe,
            updatedAt: now
        )
    }
}
