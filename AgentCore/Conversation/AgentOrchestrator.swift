import Foundation
import PersonalAgentContracts
import PersonalAgentPlatform
import PersonalAgentAdapters

/// Unified `agentd` orchestration core handling all 16 Spec §6.5 interfaces,
/// L0->L1(Flash)->Policy->Broker(agent-execd)->Verify->ReplyCoordinator pipeline,
/// and full T0–T10 monotonic latency instrumentation (Spec §23.3).
public actor AgentOrchestrator {
    public let store: SQLiteStore
    public let eventBus: AgentEventBus
    public let policyEngine: PolicyEngine
    public let capabilityRegistry: CapabilityRegistry
    public let scheduler: TaskScheduler
    public let replyCoordinator: ReplyCoordinator
    public let memoryService: MemoryService
    public let brokerEngine: ExecutionBrokerEngine
    public let healthChecker: RuntimeHealthChecker
    public let contextBuilder: ContextBuilder
    public let semanticGuard: SemanticSafetyGuard

    public let daemonGenerationID: String
    public let ipcTransportLabel: String

    private var flashClient: (any FlashModelClientProtocol)?
    private var flashAPIKeyProvider: @Sendable () -> String?
    private let openCodeBoundary = OpenCodeAdapterBoundary()
    private let codexBoundary = CodexAdapterBoundary()
    private let dotBoundary = DotAdapterBoundary()

    // Track pending proposals awaiting user confirmation so ApproveAction executes exact approved params
    private var pendingProposalsByApprovalID: [String: (proposal: ActionProposal, reasoningModel: String?, allowDiagnosticUnverified: Bool)] = [:]

    public init(
        store: SQLiteStore,
        eventBus: AgentEventBus,
        policyEngine: PolicyEngine,
        capabilityRegistry: CapabilityRegistry,
        scheduler: TaskScheduler,
        replyCoordinator: ReplyCoordinator,
        memoryService: MemoryService,
        brokerEngine: ExecutionBrokerEngine,
        healthChecker: RuntimeHealthChecker,
        daemonGenerationID: String,
        ipcTransportLabel: String = "protected_unix_domain_socket",
        flashClient: (any FlashModelClientProtocol)? = nil,
        flashAPIKeyProvider: @escaping @Sendable () -> String? = { ProcessInfo.processInfo.environment["FLASH_API_KEY"] }
    ) {
        self.store = store
        self.eventBus = eventBus
        self.policyEngine = policyEngine
        self.capabilityRegistry = capabilityRegistry
        self.scheduler = scheduler
        self.replyCoordinator = replyCoordinator
        self.memoryService = memoryService
        self.brokerEngine = brokerEngine
        self.healthChecker = healthChecker
        self.contextBuilder = ContextBuilder()
        self.semanticGuard = SemanticSafetyGuard()
        self.daemonGenerationID = daemonGenerationID
        self.ipcTransportLabel = ipcTransportLabel
        self.flashClient = flashClient
        self.flashAPIKeyProvider = flashAPIKeyProvider
    }

    public func configureFlash(client: (any FlashModelClientProtocol)?, apiKeyProvider: (@Sendable () -> String?)? = nil) {
        self.flashClient = client
        if let apiKeyProvider {
            self.flashAPIKeyProvider = apiKeyProvider
        }
    }

    // MARK: - 1. SubmitMessage (Spec §6.5, §10.1, §10.2)

    public func submitMessage(_ request: SubmitMessageRequest, allowDiagnosticUnverified: Bool = false) async throws -> SubmitMessageResponse {
        let t0Ns = DispatchTime.now().uptimeNanoseconds
        func elapsedMs() -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - t0Ns) / 1_000_000.0
        }

        var trace = TelemetryTrace(requestID: request.clientMessageID)
        trace.t0UserSentMs = 0

        let trimmed = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw IPCErrorPayload(code: "empty_message", message: "消息内容不能为空。")
        }

        // Ensure conversation exists
        let conversationID: String
        if let providedID = request.conversationID, !providedID.isEmpty {
            conversationID = providedID
            if try await store.getConversation(id: providedID) == nil {
                let title = String(trimmed.prefix(28))
                try await store.upsertConversation(ConversationRecord(id: providedID, title: title))
            }
        } else {
            let newConv = ConversationRecord(title: String(trimmed.prefix(28)))
            try await store.upsertConversation(newConv)
            conversationID = newConv.id
        }

        // Atomic user message persistence + clientMessageID idempotency deduplication (Spec §10.1, §16.3)
        let incomingMsg = MessageRecord(
            conversationID: conversationID,
            clientMessageID: request.clientMessageID,
            source: .user,
            content: trimmed
        )
        let (persistedUserMsg, insertedNew) = try await store.insertUserMessageIdempotent(incomingMsg)
        trace.t1PersistedMs = elapsedMs()

        if !insertedNew {
            // Duplicate clientMessageID: return existing response without re-running model or tools!
            let existingTask = try await store.getTaskByInitiatingMessage(messageID: persistedUserMsg.id)
            var existingAssistant: MessageRecord?
            if let finalRec = try await store.getFinalResponse(initiatingMessageID: persistedUserMsg.id) {
                existingAssistant = try await store.getMessage(id: finalRec.assistantMessageID)
            }
            let pendingApprovals = try await store.listPendingApprovals(conversationID: conversationID)
                .filter { $0.taskID == existingTask?.id }
            let receipts = existingTask != nil ? (try? await store.listReceipts(taskID: existingTask!.id)) ?? [] : []
            trace.outcomeStatus = "deduplicated"
            trace.t10UIPresentedMs = elapsedMs()
            return SubmitMessageResponse(
                conversationID: conversationID,
                userMessage: persistedUserMsg,
                assistantMessage: existingAssistant,
                task: existingTask,
                pendingApproval: pendingApprovals.first,
                receipt: receipts.last,
                deduplicated: true,
                trace: trace
            )
        }

        await eventBus.publish(
            kind: .messageAccepted,
            conversationID: conversationID,
            messageID: persistedUserMsg.id,
            message: persistedUserMsg
        )

        // Acquire per-conversation generation slot (Spec §15.3)
        try await scheduler.acquireConversationSlot(conversationID)
        defer { Task { await scheduler.releaseConversationSlot(conversationID) } }

        // Create authoritative Task record
        let task = try await scheduler.createTask(TaskRecord(
            conversationID: conversationID,
            initiatingMessageID: persistedUserMsg.id,
            idempotencyKey: "msg:\(conversationID):\(request.clientMessageID)",
            title: String(trimmed.prefix(40)),
            goal: trimmed,
            state: .received,
            executor: .flash
        ))
        _ = try await scheduler.transition(taskID: task.id, to: .planning)

        // Enforce explicit routing preferences that target disabled Phase 3-5 executors honestly (Spec §22.3, §26)
        if request.preferences.preferDot {
            return try await finalizePhaseDisabledExecutor(
                conversationID: conversationID,
                userMessage: persistedUserMsg,
                taskID: task.id,
                executorName: "OpenAI Dot (dots-bridge)",
                detail: "Dot 长期后台任务集成将在 Phase 3 开放。当前阶段保持普通对话与本地操作完全独立可用。",
                trace: &trace,
                elapsedMs: elapsedMs
            )
        }
        if request.preferences.preferCodex {
            return try await finalizePhaseDisabledExecutor(
                conversationID: conversationID,
                userMessage: persistedUserMsg,
                taskID: task.id,
                executorName: "Codex CLI",
                detail: "Codex CLI 自动执行在 Phase 5 之前保持禁用，且按规范 §11.5 需先完成越狱环境权限隔离实测。",
                trace: &trace,
                elapsedMs: elapsedMs
            )
        }

        // Build minimal permission-filtered context (Spec §13.5)
        let recentMessages = try await store.listMessages(conversationID: conversationID, limit: 16)
            .filter { $0.id != persistedUserMsg.id }
        let candidateMemories = try await store.searchMemories(query: trimmed, limit: 10)
        let capabilities = await capabilityRegistry.allCapabilities()
        let activeTasks = try await store.listTasks(conversationID: conversationID, activeOnly: true, limit: 5)

        // Determine whether external Flash provider is configured & authorized
        guard let flash = flashClient else {
            let text = request.preferences.localOnly
                ? "当前处于仅本机模式，且未配置已验证的端侧语义模型。按规范要求，无法声称可进行任意离线自然语言理解；请配置 Flash 服务授权或使用确定性功能入口。"
                : "尚未配置 Flash 语义模型服务。请在“模型与设置”中填写 Flash API 地址与 Key，并完成首次数据外发授权。"
            let updatedTask = try await scheduler.transition(taskID: task.id, to: .failed, errorReason: "flash_not_configured")
            let attr = ExecutionAttribution(
                reasoningModel: nil,
                reasoningLocation: .localDevice,
                executionLocation: .localDevice,
                verificationStatus: .unavailable
            )
            let final = try await replyCoordinator.finalizeReply(
                conversationID: conversationID,
                taskID: task.id,
                initiatingMessageID: persistedUserMsg.id,
                source: .localSystem,
                content: text,
                attribution: attr
            )
            trace.outcomeStatus = "flash_not_configured"
            trace.t10UIPresentedMs = elapsedMs()
            try? await store.saveTelemetryTrace(trace)
            return SubmitMessageResponse(
                conversationID: conversationID,
                userMessage: persistedUserMsg,
                assistantMessage: final.message,
                task: updatedTask,
                trace: trace
            )
        }

        let providerGrants = (try? await store.listProviderAuthorizations(activeOnly: true)) ?? []
        let allowMemoryShare = providerGrants.first(where: {
            $0.providerID == flash.config.providerID && $0.modelID == flash.config.modelID
        })?.allowedCategories.contains(.longTermMemory) ?? false

        let builtContext = contextBuilder.build(
            currentUserMessage: trimmed,
            recentMessages: recentMessages,
            candidateMemories: candidateMemories,
            capabilities: capabilities,
            activeTasks: activeTasks,
            targetModelScope: flash.config.providerID,
            allowLongTermMemorySharing: allowMemoryShare
        )
        trace.t2ContextBuiltMs = elapsedMs()

        // Spec §14.1–§14.3: Enforce outbound privacy & provider authorization BEFORE calling Flash!
        let outboundCheck = await policyEngine.evaluateOutboundSharing(
            providerID: flash.config.providerID,
            modelID: flash.config.modelID,
            requestedCategories: builtContext.includedCategories,
            rawUserMessage: trimmed,
            localOnlyRequested: request.preferences.localOnly
        )
        if case .denied(let code, let reason) = outboundCheck {
            let updatedTask = try await scheduler.transition(taskID: task.id, to: .failed, errorReason: code)
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: task.id,
                category: "privacy_outbound",
                action: "flash_request",
                decision: "blocked_\(code)",
                actor: "policy_engine",
                detail: reason
            ))
            let attr = ExecutionAttribution(
                reasoningModel: nil,
                reasoningLocation: .localDevice,
                executionLocation: .localDevice,
                verificationStatus: .unavailable
            )
            let final = try await replyCoordinator.finalizeReply(
                conversationID: conversationID,
                taskID: task.id,
                initiatingMessageID: persistedUserMsg.id,
                source: .localSystem,
                content: reason,
                attribution: attr
            )
            trace.outcomeStatus = "outbound_blocked_\(code)"
            trace.t10UIPresentedMs = elapsedMs()
            try? await store.saveTelemetryTrace(trace)
            return SubmitMessageResponse(
                conversationID: conversationID,
                userMessage: persistedUserMsg,
                assistantMessage: final.message,
                task: updatedTask,
                trace: trace
            )
        }

        guard let apiKey = flashAPIKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty else {
            let updatedTask = try await scheduler.transition(taskID: task.id, to: .failed, errorReason: "flash_api_key_missing")
            let attr = ExecutionAttribution(reasoningLocation: .localDevice, executionLocation: .localDevice, verificationStatus: .unavailable)
            let final = try await replyCoordinator.finalizeReply(
                conversationID: conversationID,
                taskID: task.id,
                initiatingMessageID: persistedUserMsg.id,
                source: .localSystem,
                content: "未检测到 Flash API Key（请保存在本机 Keychain 中）。",
                attribution: attr
            )
            trace.outcomeStatus = "missing_api_key"
            trace.t10UIPresentedMs = elapsedMs()
            try? await store.saveTelemetryTrace(trace)
            return SubmitMessageResponse(conversationID: conversationID, userMessage: persistedUserMsg, assistantMessage: final.message, task: updatedTask, trace: trace)
        }

        // Single Flash model request for both chat streaming and structured decision (Spec §9.4, §10.1)
        let draftAssistantID = UUID().uuidString
        trace.t3ModelRequestMs = elapsedMs()
        let bus = eventBus
        let flashResult: FlashCompletionResult
        do {
            flashResult = try await flash.completeDecision(
                messages: builtContext.messages,
                userMessageID: persistedUserMsg.id,
                apiKey: apiKey,
                onAnswerDelta: { delta in
                    await bus.publish(
                        kind: .assistantStreamDelta,
                        conversationID: conversationID,
                        taskID: task.id,
                        messageID: draftAssistantID,
                        textDelta: delta
                    )
                }
            )
        } catch {
            let safeError = SecretRedactor.redact(String(describing: error), knownSecrets: [apiKey])
            let updatedTask = try await scheduler.transition(taskID: task.id, to: .failed, errorReason: "flash_error")
            let attr = ExecutionAttribution(
                reasoningModel: flash.config.modelID,
                reasoningLocation: .remoteCloud,
                executionLocation: .localDevice,
                verificationStatus: .failed
            )
            let final = try await replyCoordinator.finalizeReply(
                conversationID: conversationID,
                taskID: task.id,
                initiatingMessageID: persistedUserMsg.id,
                source: .localSystem,
                content: "Flash 模型请求失败，未执行任何设备操作（错误：\(safeError)）。",
                attribution: attr
            )
            trace.outcomeStatus = "flash_error"
            trace.t10UIPresentedMs = elapsedMs()
            try? await store.saveTelemetryTrace(trace)
            return SubmitMessageResponse(conversationID: conversationID, userMessage: persistedUserMsg, assistantMessage: final.message, task: updatedTask, trace: trace)
        }

        if let ttft = flashResult.firstTokenLatencyMs {
            trace.t4FirstTokenMs = (trace.t3ModelRequestMs ?? 0) + ttft
        }
        trace.t5DecisionCompleteMs = elapsedMs()
        trace.executorUsed = "flash:\(flashResult.modelID)"

        // Defensive post-model SemanticSafetyGuard (Spec §9.3, §17.8, §27.1)
        let guardOutcome = semanticGuard.verify(userMessage: trimmed, decision: flashResult.decision)
        let decision = guardOutcome.decision
        if guardOutcome.downgraded {
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: task.id,
                category: "semantic_guard",
                action: flashResult.decision.kind.rawValue,
                decision: "downgraded_to_\(decision.kind.rawValue)",
                actor: "semantic_safety_guard",
                detail: guardOutcome.guardReason ?? "safety_downgrade"
            ))
        }

        // Dispatch strictly by StructuredDecision.kind (Spec §9.2)
        switch decision.kind {
        case .answer:
            let replyText = decision.answerText?.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty == false ? decision.answerText! : "好的。"
            let updatedTask = try await scheduler.transition(taskID: task.id, to: .succeeded, summary: "普通对话完成")
            let attr = ExecutionAttribution(
                reasoningModel: flashResult.modelID,
                reasoningLocation: .remoteCloud,
                executionLocation: .remoteCloud,
                actualTools: [],
                verificationStatus: .implemented
            )
            let final = try await replyCoordinator.finalizeReply(
                conversationID: conversationID,
                taskID: task.id,
                initiatingMessageID: persistedUserMsg.id,
                existingDraftMessageID: draftAssistantID,
                source: .flash,
                content: replyText,
                attribution: attr
            )
            trace.outcomeStatus = "answered"
            trace.t10UIPresentedMs = elapsedMs()
            try? await store.saveTelemetryTrace(trace)
            return SubmitMessageResponse(
                conversationID: conversationID,
                userMessage: persistedUserMsg,
                assistantMessage: final.message,
                task: updatedTask,
                trace: trace
            )

        case .clarify:
            let question = decision.clarificationQuestion ?? decision.answerText ?? "请补充更多具体细节，确认后再执行。"
            let updatedTask = try await scheduler.transition(taskID: task.id, to: .needClarification, summary: question)
            let attr = ExecutionAttribution(
                reasoningModel: flashResult.modelID,
                reasoningLocation: .remoteCloud,
                executionLocation: .localDevice,
                verificationStatus: .implemented
            )
            let final = try await replyCoordinator.finalizeReply(
                conversationID: conversationID,
                taskID: task.id,
                initiatingMessageID: persistedUserMsg.id,
                source: .flash,
                content: question,
                attribution: attr
            )
            trace.outcomeStatus = "need_clarification"
            trace.t10UIPresentedMs = elapsedMs()
            try? await store.saveTelemetryTrace(trace)
            return SubmitMessageResponse(
                conversationID: conversationID,
                userMessage: persistedUserMsg,
                assistantMessage: final.message,
                task: updatedTask,
                trace: trace
            )

        case .remember:
            if request.preferences.doNotSaveMemory {
                let updatedTask = try await scheduler.transition(taskID: task.id, to: .succeeded, summary: "已跳过保存记忆")
                let attr = ExecutionAttribution(reasoningModel: flashResult.modelID, reasoningLocation: .remoteCloud, executionLocation: .localDevice, verificationStatus: .implemented)
                let final = try await replyCoordinator.finalizeReply(
                    conversationID: conversationID,
                    taskID: task.id,
                    initiatingMessageID: persistedUserMsg.id,
                    source: .localSystem,
                    content: "你已开启“不保存本次记忆”，因此未写入本地记忆库。",
                    attribution: attr
                )
                trace.outcomeStatus = "memory_skipped_by_preference"
                trace.t10UIPresentedMs = elapsedMs()
                try? await store.saveTelemetryTrace(trace)
                return SubmitMessageResponse(conversationID: conversationID, userMessage: persistedUserMsg, assistantMessage: final.message, task: updatedTask, trace: trace)
            }
            let content = decision.memoryCandidate ?? trimmed
            let saved = try await memoryService.createOrUpdate(
                UpdateMemoryRequest(
                    tier: decision.memoryTier ?? .longTerm,
                    content: content,
                    sensitivity: .normal,
                    allowedModelScopes: ["local"],
                    confirmationStatus: .confirmed,
                    reason: "user_requested_remember"
                ),
                sourceMessageID: persistedUserMsg.id
            )
            let updatedTask = try await scheduler.transition(taskID: task.id, to: .succeeded, summary: "已保存本机记忆")
            let attr = ExecutionAttribution(reasoningModel: flashResult.modelID, reasoningLocation: .remoteCloud, executionLocation: .localDevice, actualTools: ["memory.save"], verificationStatus: .implemented)
            let final = try await replyCoordinator.finalizeReply(
                conversationID: conversationID,
                taskID: task.id,
                initiatingMessageID: persistedUserMsg.id,
                source: .localSystem,
                content: "已在本机记忆库中记住：\(saved.content)（默认仅限本机使用，你随时可在“记忆”页修改或删除）。",
                attribution: attr
            )
            trace.outcomeStatus = "memory_saved"
            trace.t10UIPresentedMs = elapsedMs()
            try? await store.saveTelemetryTrace(trace)
            return SubmitMessageResponse(conversationID: conversationID, userMessage: persistedUserMsg, assistantMessage: final.message, task: updatedTask, trace: trace)

        case .cancelTask:
            if let targetID = decision.targetTaskID, let _ = try await store.getTask(id: targetID) {
                let cancelRes = try await cancelTask(CancelTaskRequest(taskID: targetID, reason: "user_requested_cancel"))
                let updatedTask = try await scheduler.transition(taskID: task.id, to: .succeeded, summary: "已处理取消请求")
                let attr = ExecutionAttribution(reasoningModel: flashResult.modelID, reasoningLocation: .remoteCloud, executionLocation: .localDevice, verificationStatus: .implemented)
                let final = try await replyCoordinator.finalizeReply(
                    conversationID: conversationID,
                    taskID: task.id,
                    initiatingMessageID: persistedUserMsg.id,
                    source: .localSystem,
                    content: cancelRes.note,
                    attribution: attr
                )
                trace.outcomeStatus = "cancelled_target_task"
                trace.t10UIPresentedMs = elapsedMs()
                try? await store.saveTelemetryTrace(trace)
                return SubmitMessageResponse(conversationID: conversationID, userMessage: persistedUserMsg, assistantMessage: final.message, task: updatedTask, trace: trace)
            }
            let updatedTask = try await scheduler.transition(taskID: task.id, to: .needClarification)
            let attr = ExecutionAttribution(reasoningModel: flashResult.modelID, reasoningLocation: .remoteCloud, executionLocation: .localDevice, verificationStatus: .implemented)
            let final = try await replyCoordinator.finalizeReply(
                conversationID: conversationID,
                taskID: task.id,
                initiatingMessageID: persistedUserMsg.id,
                source: .localSystem,
                content: "请指定你要取消的具体任务，或在任务卡片上点击“取消”。",
                attribution: attr
            )
            trace.outcomeStatus = "cancel_need_target"
            trace.t10UIPresentedMs = elapsedMs()
            try? await store.saveTelemetryTrace(trace)
            return SubmitMessageResponse(conversationID: conversationID, userMessage: persistedUserMsg, assistantMessage: final.message, task: updatedTask, trace: trace)

        case .proposeAction:
            guard let proposal = decision.actionProposal else {
                let updatedTask = try await scheduler.transition(taskID: task.id, to: .failed, errorReason: "missing_proposal")
                let attr = ExecutionAttribution(reasoningModel: flashResult.modelID, reasoningLocation: .remoteCloud, executionLocation: .localDevice, verificationStatus: .failed)
                let final = try await replyCoordinator.finalizeReply(
                    conversationID: conversationID,
                    taskID: task.id,
                    initiatingMessageID: persistedUserMsg.id,
                    source: .localSystem,
                    content: "决策结果缺少具体操作参数，已安全放弃执行。",
                    attribution: attr
                )
                trace.outcomeStatus = "missing_proposal"
                trace.t10UIPresentedMs = elapsedMs()
                try? await store.saveTelemetryTrace(trace)
                return SubmitMessageResponse(conversationID: conversationID, userMessage: persistedUserMsg, assistantMessage: final.message, task: updatedTask, trace: trace)
            }
            return try await handleActionProposal(
                proposal: proposal,
                conversationID: conversationID,
                userMessage: persistedUserMsg,
                taskID: task.id,
                reasoningModel: flashResult.modelID,
                allowDiagnosticUnverified: allowDiagnosticUnverified,
                trace: &trace,
                elapsedMs: elapsedMs
            )

        case .proposeWorkflow, .delegate, .continueTask:
            let targetDesc = decision.delegateTarget?.rawValue ?? decision.kind.rawValue
            let updatedTask = try await scheduler.transition(taskID: task.id, to: .needClarification, summary: "高级执行器尚未在 Phase 1 启用")
            let attr = ExecutionAttribution(reasoningModel: flashResult.modelID, reasoningLocation: .remoteCloud, executionLocation: .localDevice, verificationStatus: .unavailable)
            let final = try await replyCoordinator.finalizeReply(
                conversationID: conversationID,
                taskID: task.id,
                initiatingMessageID: persistedUserMsg.id,
                source: .localSystem,
                content: "该请求涉及 \(targetDesc)（多步骤工作流或专业执行器），计划在 Phase 2–5 按阶段启用。当前阶段仅开放单步本机只读查询与经确认的可逆系统操作。",
                attribution: attr
            )
            trace.outcomeStatus = "deferred_to_later_phase"
            trace.t10UIPresentedMs = elapsedMs()
            try? await store.saveTelemetryTrace(trace)
            return SubmitMessageResponse(conversationID: conversationID, userMessage: persistedUserMsg, assistantMessage: final.message, task: updatedTask, trace: trace)
        }
    }

    // MARK: - Action Proposal Policy -> Approval / Broker Execution

    private func handleActionProposal(
        proposal: ActionProposal,
        conversationID: String,
        userMessage: MessageRecord,
        taskID: String,
        reasoningModel: String?,
        allowDiagnosticUnverified: Bool,
        trace: inout TelemetryTrace,
        elapsedMs: () -> Double
    ) async throws -> SubmitMessageResponse {
        let subSetting = proposal.parameters["setting"]?.stringValue
        let capability = await capabilityRegistry.lookup(operation: proposal.targetCapability, subSetting: subSetting)

        let policyDecision = await policyEngine.evaluateActionProposal(
            proposal: proposal,
            taskID: taskID,
            capability: capability,
            explicitUserApprovalID: nil,
            allowDiagnosticUnverified: allowDiagnosticUnverified
        )
        trace.t6PolicyPassedMs = elapsedMs()

        switch policyDecision {
        case .deny(_, let code, let reason):
            let updatedTask = try await scheduler.transition(taskID: taskID, to: .failed, errorReason: code)
            let attr = ExecutionAttribution(
                reasoningModel: reasoningModel,
                reasoningLocation: reasoningModel != nil ? .remoteCloud : .localDevice,
                executionLocation: .localDevice,
                actualTools: [proposal.targetCapability],
                verificationStatus: .unavailable
            )
            let final = try await replyCoordinator.finalizeReply(
                conversationID: conversationID,
                taskID: taskID,
                initiatingMessageID: userMessage.id,
                source: .localSystem,
                content: "操作未执行：\(reason)",
                attribution: attr
            )
            trace.outcomeStatus = "policy_denied_\(code)"
            trace.t10UIPresentedMs = elapsedMs()
            try? await store.saveTelemetryTrace(trace)
            return SubmitMessageResponse(
                conversationID: conversationID,
                userMessage: userMessage,
                assistantMessage: final.message,
                task: updatedTask,
                trace: trace
            )

        case .requireApproval(let risk, let normalizedParams, let targetResource, let title, let impact):
            let canonicalJSON = try JSONValue.object(normalizedParams).canonicalJSONString()
            let approval = ApprovalRequestRecord(
                taskID: taskID,
                conversationID: conversationID,
                operation: proposal.targetCapability,
                targetResource: targetResource,
                normalizedParamsJSON: canonicalJSON,
                riskLevel: risk,
                title: title,
                impactDescription: impact,
                expiresAt: Date().addingTimeInterval(300)
            )
            try await store.upsertApproval(approval)
            let updatedProposal = ActionProposal(
                messageID: proposal.messageID,
                intent: proposal.intent,
                targetCapability: proposal.targetCapability,
                parameters: normalizedParams,
                targetReference: targetResource,
                missingParameters: [],
                expectedOutcome: proposal.expectedOutcome,
                suggestedExecutor: .executionBroker,
                requiredDataScopes: proposal.requiredDataScopes,
                modelSuggestedRisk: risk
            )
            pendingProposalsByApprovalID[approval.id] = (updatedProposal, reasoningModel, allowDiagnosticUnverified)

            let updatedTask = try await scheduler.transition(
                taskID: taskID,
                to: .awaitingApproval,
                summary: "等待本人确认：\(title)"
            )
            await eventBus.publish(
                kind: .approvalRequired,
                conversationID: conversationID,
                taskID: taskID,
                task: updatedTask,
                approval: approval
            )
            trace.outcomeStatus = "awaiting_approval"
            trace.t10UIPresentedMs = elapsedMs()
            try? await store.saveTelemetryTrace(trace)
            return SubmitMessageResponse(
                conversationID: conversationID,
                userMessage: userMessage,
                assistantMessage: nil,
                task: updatedTask,
                pendingApproval: approval,
                trace: trace
            )

        case .allow(_, let permit, let normalizedParams, let targetResource):
            return try await executePermittedAction(
                conversationID: conversationID,
                userMessage: userMessage,
                taskID: taskID,
                operation: proposal.targetCapability,
                normalizedParams: normalizedParams,
                targetResource: targetResource,
                permit: permit,
                reasoningModel: reasoningModel,
                allowDiagnosticUnverified: allowDiagnosticUnverified,
                trace: &trace,
                elapsedMs: elapsedMs
            )
        }
    }

    private func executePermittedAction(
        conversationID: String,
        userMessage: MessageRecord,
        taskID: String,
        operation: String,
        normalizedParams: [String: JSONValue],
        targetResource: String,
        permit: SingleUsePermit,
        reasoningModel: String?,
        allowDiagnosticUnverified: Bool,
        trace: inout TelemetryTrace,
        elapsedMs: () -> Double
    ) async throws -> SubmitMessageResponse {
        _ = try await scheduler.transition(taskID: taskID, to: .queued)
        try await scheduler.acquireResourceLock(targetResource)
        defer { Task { await scheduler.releaseResourceLock(targetResource) } }

        _ = try await scheduler.transition(taskID: taskID, to: .running)
        trace.t7ToolStartedMs = elapsedMs()

        let brokerRequest = BrokerExecuteRequest(
            taskID: taskID,
            operation: operation,
            parameters: normalizedParams,
            permit: permit,
            allowDiagnosticUnverified: allowDiagnosticUnverified
        )
        let receipt = await brokerEngine.execute(brokerRequest)
        trace.t8SystemCallDoneMs = elapsedMs()

        _ = try await scheduler.transition(taskID: taskID, to: .verifying)
        trace.t9ReadbackVerifiedMs = elapsedMs()

        let finalTaskState: TaskState
        switch receipt.status {
        case .verified: finalTaskState = .succeeded
        case .partial:
            finalTaskState = (receipt.payload["outcome_unknown"]?.boolValue == true) ? .unknown : .partial
        case .unavailable, .error:
            finalTaskState = .failed
        }
        let updatedTask = try await scheduler.transition(
            taskID: taskID,
            to: finalTaskState,
            summary: "\(operation): \(receipt.status.rawValue)",
            errorReason: receipt.reason
        )

        await eventBus.publish(
            kind: .toolReceipt,
            conversationID: conversationID,
            taskID: taskID,
            receipt: receipt
        )

        let replyText = ReplyCoordinator.formatReceiptReply(receipt: receipt, reasoningModel: reasoningModel)
        let locality: ExecutionLocality = (receipt.executionLocality == .fixtureIsolated)
            ? .fixtureIsolated
            : (reasoningModel != nil ? .hybridRemoteReasoningLocalExecution : .localDevice)

        let attr = ExecutionAttribution(
            reasoningModel: reasoningModel,
            reasoningLocation: reasoningModel != nil ? .remoteCloud : .localDevice,
            executionLocation: locality,
            actualTools: [operation],
            verificationStatus: receipt.verificationStatus,
            observedAt: receipt.observedAt
        )

        let final = try await replyCoordinator.finalizeReply(
            conversationID: conversationID,
            taskID: taskID,
            initiatingMessageID: userMessage.id,
            source: .tool,
            content: replyText,
            attribution: attr
        )

        trace.executorUsed = "agent_execd:\(receipt.backend.rawValue)"
        trace.outcomeStatus = finalTaskState.rawValue
        trace.t10UIPresentedMs = elapsedMs()
        try? await store.saveTelemetryTrace(trace)

        return SubmitMessageResponse(
            conversationID: conversationID,
            userMessage: userMessage,
            assistantMessage: final.message,
            task: updatedTask,
            receipt: receipt,
            trace: trace
        )
    }

    // MARK: - Remaining 15 Required Local IPC Methods (Spec §6.5)

    public func subscribeEvents(_ request: SubscribeEventsRequest) async -> SubscribeEventsResponse {
        let result = await eventBus.events(
            afterSequence: request.afterSequence,
            conversationID: request.conversationID,
            limit: request.limit
        )
        return SubscribeEventsResponse(events: result.events, latestSequence: result.latestSequence)
    }

    public func getConversation(_ request: GetConversationRequest) async throws -> GetConversationResponse {
        guard let conv = try await store.getConversation(id: request.conversationID) else {
            throw IPCErrorPayload(code: "conversation_not_found", message: "未找到会话 \(request.conversationID)")
        }
        let msgs = try await store.listMessages(conversationID: conv.id, limit: request.limit)
        let pending = try await store.listPendingApprovals(conversationID: conv.id)
        return GetConversationResponse(conversation: conv, messages: msgs, pendingApprovals: pending)
    }

    public func listConversations(_ request: ListConversationsRequest) async throws -> ListConversationsResponse {
        let list = try await store.listConversations(query: request.query, limit: request.limit)
        return ListConversationsResponse(conversations: list)
    }

    public func getTask(_ request: GetTaskRequest) async throws -> GetTaskResponse {
        guard let task = try await store.getTask(id: request.taskID) else {
            throw IPCErrorPayload(code: "task_not_found", message: "未找到任务 \(request.taskID)")
        }
        let events = try await store.listTaskEvents(taskID: task.id)
        let receipts = try await store.listReceipts(taskID: task.id)
        return GetTaskResponse(task: task, steps: [], events: events, receipts: receipts)
    }

    public func listTasks(_ request: ListTasksRequest) async throws -> ListTasksResponse {
        let tasks = try await store.listTasks(
            conversationID: request.conversationID,
            activeOnly: request.activeOnly,
            limit: request.limit
        )
        return ListTasksResponse(tasks: tasks)
    }

    public func cancelTask(_ request: CancelTaskRequest) async throws -> CancelTaskResponse {
        guard let task = try await store.getTask(id: request.taskID) else {
            throw IPCErrorPayload(code: "task_not_found", message: "未找到任务 \(request.taskID)")
        }
        if task.state.isTerminal {
            return CancelTaskResponse(
                task: task,
                remoteStopConfirmed: true,
                note: "任务已处于终态（\(task.state.rawValue)），无需重复取消。"
            )
        }
        let cancelled: TaskRecord
        if task.state == .running || task.state == .waitingExternal {
            _ = try await scheduler.transition(taskID: task.id, to: .cancelling, errorReason: request.reason ?? "user_cancelled")
            cancelled = try await scheduler.transition(taskID: task.id, to: .cancelled, errorReason: request.reason ?? "user_cancelled")
        } else {
            cancelled = try await scheduler.transition(taskID: task.id, to: .cancelled, errorReason: request.reason ?? "user_cancelled")
        }
        // Also cancel any pending approvals attached to this task
        let pending = try await store.listPendingApprovals(conversationID: task.conversationID).filter { $0.taskID == task.id }
        for var approval in pending {
            approval.status = .rejected
            approval.resolvedAt = Date()
            try await store.upsertApproval(approval)
            pendingProposalsByApprovalID.removeValue(forKey: approval.id)
        }
        // Commit final cancellation notice so any late external reply cannot overwrite it (Spec §16.3, §21.1)
        let attr = ExecutionAttribution(reasoningLocation: .localDevice, executionLocation: .localDevice, verificationStatus: .implemented)
        _ = try? await replyCoordinator.finalizeReply(
            conversationID: task.conversationID,
            taskID: task.id,
            initiatingMessageID: task.initiatingMessageID,
            source: .localSystem,
            content: "已停止本机调度并取消任务“\(task.title)”。",
            attribution: attr
        )
        let isLocal = task.executor != .dot
        return CancelTaskResponse(
            task: cancelled,
            remoteStopConfirmed: isLocal,
            note: isLocal ? "已确认停止本地任务调度。" : "已停止本地调度；外部远端停止状态需独立确认（Spec §21.1）。"
        )
    }

    public func approveAction(_ request: ApprovalDecisionRequest) async throws -> ApprovalDecisionResponse {
        guard var approval = try await store.getApproval(id: request.approvalID) else {
            throw IPCErrorPayload(code: "approval_not_found", message: "未找到确认请求 \(request.approvalID)")
        }
        guard approval.status == .pending else {
            throw IPCErrorPayload(code: "approval_already_resolved", message: "该确认请求已处理（\(approval.status.rawValue)）。")
        }
        guard approval.expiresAt > Date() else {
            approval.status = .expired
            approval.resolvedAt = Date()
            try await store.upsertApproval(approval)
            throw IPCErrorPayload(code: "approval_expired", message: "确认请求已过期，请重新发起。")
        }

        approval.status = .approved
        approval.resolvedAt = Date()
        try await store.upsertApproval(approval)
        await eventBus.publish(kind: .approvalResolved, conversationID: approval.conversationID, taskID: approval.taskID, approval: approval)

        guard let pending = pendingProposalsByApprovalID.removeValue(forKey: approval.id),
              let task = try await store.getTask(id: approval.taskID),
              let userMsg = try await store.getMessage(id: task.initiatingMessageID) else {
            throw IPCErrorPayload(code: "approval_context_missing", message: "服务已重启或原操作上下文已失效，为安全起见拒绝执行，请重新发起。")
        }

        let subSetting = pending.proposal.parameters["setting"]?.stringValue
        let capability = await capabilityRegistry.lookup(operation: pending.proposal.targetCapability, subSetting: subSetting)
        let recheck = await policyEngine.evaluateActionProposal(
            proposal: pending.proposal,
            taskID: task.id,
            capability: capability,
            explicitUserApprovalID: approval.id,
            allowDiagnosticUnverified: pending.allowDiagnosticUnverified
        )

        var trace = TelemetryTrace(requestID: "approve:\(approval.id)")
        let startNs = DispatchTime.now().uptimeNanoseconds
        let elapsed = { Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1_000_000.0 }

        switch recheck {
        case .allow(_, let permit, let normalizedParams, let targetResource):
            let res = try await executePermittedAction(
                conversationID: approval.conversationID,
                userMessage: userMsg,
                taskID: task.id,
                operation: pending.proposal.targetCapability,
                normalizedParams: normalizedParams,
                targetResource: targetResource,
                permit: permit,
                reasoningModel: pending.reasoningModel,
                allowDiagnosticUnverified: pending.allowDiagnosticUnverified,
                trace: &trace,
                elapsedMs: elapsed
            )
            return ApprovalDecisionResponse(
                approval: approval,
                task: res.task,
                assistantMessage: res.assistantMessage,
                receipt: res.receipt
            )

        case .deny(_, let code, let reason):
            let failedTask = try await scheduler.transition(taskID: task.id, to: .cancelled, errorReason: code)
            let attr = ExecutionAttribution(reasoningLocation: .localDevice, executionLocation: .localDevice, verificationStatus: .unavailable)
            let final = try await replyCoordinator.finalizeReply(
                conversationID: approval.conversationID,
                taskID: task.id,
                initiatingMessageID: userMsg.id,
                source: .localSystem,
                content: "确认复核未通过，未执行操作：\(reason)",
                attribution: attr
            )
            return ApprovalDecisionResponse(approval: approval, task: failedTask, assistantMessage: final.message)

        case .requireApproval:
            throw IPCErrorPayload(code: "approval_recheck_failed", message: "复核未能签发执行授权。")
        }
    }

    public func rejectAction(_ request: ApprovalDecisionRequest) async throws -> ApprovalDecisionResponse {
        guard var approval = try await store.getApproval(id: request.approvalID) else {
            throw IPCErrorPayload(code: "approval_not_found", message: "未找到确认请求 \(request.approvalID)")
        }
        guard approval.status == .pending else {
            throw IPCErrorPayload(code: "approval_already_resolved", message: "该确认请求已处理。")
        }
        approval.status = .rejected
        approval.resolvedAt = Date()
        try await store.upsertApproval(approval)
        pendingProposalsByApprovalID.removeValue(forKey: approval.id)
        await eventBus.publish(kind: .approvalResolved, conversationID: approval.conversationID, taskID: approval.taskID, approval: approval)

        let cancelledTask = try await scheduler.transition(taskID: approval.taskID, to: .cancelled, errorReason: "user_rejected_approval")
        var assistantMessage: MessageRecord?
        if let userMsg = try await store.getMessage(id: cancelledTask.initiatingMessageID) {
            let attr = ExecutionAttribution(reasoningLocation: .localDevice, executionLocation: .localDevice, verificationStatus: .implemented)
            let final = try await replyCoordinator.finalizeReply(
                conversationID: approval.conversationID,
                taskID: cancelledTask.id,
                initiatingMessageID: userMsg.id,
                source: .approval,
                content: "已按你的决定拒绝，未执行“\(approval.title)”。",
                attribution: attr
            )
            assistantMessage = final.message
        }
        try? await store.appendAuditEvent(AuditEventRecord(
            taskID: approval.taskID,
            category: "approval",
            action: approval.operation,
            decision: "user_rejected",
            actor: "user",
            detail: approval.targetResource
        ))
        return ApprovalDecisionResponse(approval: approval, task: cancelledTask, assistantMessage: assistantMessage)
    }

    public func getCapabilities(_ request: GetCapabilitiesRequest) async -> GetCapabilitiesResponse {
        let caps = await capabilityRegistry.allCapabilities(prefix: request.operationPrefix)
        return GetCapabilitiesResponse(capabilities: caps)
    }

    public func getMemory(_ request: GetMemoryRequest) async throws -> GetMemoryResponse {
        let items = try await memoryService.listOrSearch(query: request.query, tier: request.tier, limit: request.limit)
        return GetMemoryResponse(items: items)
    }

    public func updateMemory(_ request: UpdateMemoryRequest) async throws -> MemoryItem {
        try await memoryService.createOrUpdate(request)
    }

    public func deleteMemory(_ request: DeleteMemoryRequest) async throws -> DeleteMemoryResponse {
        try await memoryService.delete(id: request.id)
    }

    public func getPermissions() async throws -> GetPermissionsResponse {
        let preAuths = try await store.listPreAuthorizations(includeRevoked: false)
        let providerAuths = try await store.listProviderAuthorizations(activeOnly: true)
        let pending = try await store.listPendingApprovals()
        let audits = try await store.listAuditEvents(limit: 50)
        return GetPermissionsResponse(
            preAuthorizations: preAuths,
            providerAuthorizations: providerAuths,
            pendingApprovals: pending,
            recentAuditEvents: audits
        )
    }

    public func revokePermission(_ request: RevokePermissionRequest) async throws -> RevokePermissionResponse {
        let revoked: Bool
        switch request.kind {
        case "pre_authorization":
            revoked = try await store.revokePreAuthorization(id: request.permissionID)
        case "provider_authorization":
            revoked = try await store.revokeProviderAuthorization(id: request.permissionID)
        default:
            throw IPCErrorPayload(code: "invalid_permission_kind", message: "未知授权类型：\(request.kind)")
        }
        try? await store.appendAuditEvent(AuditEventRecord(
            category: "permission_revoked",
            action: request.kind,
            decision: revoked ? "revoked" : "not_found",
            actor: "user",
            detail: request.permissionID
        ))
        return RevokePermissionResponse(revoked: revoked)
    }

    public func getDiagnostics() async -> DiagnosticsSnapshot {
        let env = healthChecker.captureSnapshot(
            daemonGenerationID: daemonGenerationID,
            ipcTransport: ipcTransportLabel,
            ipcHealthy: true
        )
        let activeTasks = (try? await store.listTasks(activeOnly: true, limit: 100)) ?? []
        let pendingApprovals = (try? await store.listPendingApprovals()) ?? []
        let caps = await capabilityRegistry.allCapabilities()
        let executableCount = caps.filter { $0.flags.isExecutableInNormalMode }.count
        let traces = (try? await store.recentTelemetryTraces(limit: 20)) ?? []
        let journalMode = (try? await store.currentJournalMode()) ?? "unknown"

        return DiagnosticsSnapshot(
            environment: env,
            activeTasksCount: activeTasks.count,
            pendingApprovalsCount: pendingApprovals.count,
            capabilitiesTotal: caps.count,
            capabilitiesExecutable: executableCount,
            flashConfigured: flashClient != nil,
            flashProviderID: flashClient?.config.providerID,
            openCodeRunningProcesses: openCodeBoundary.activeProcessCount,
            codexRunningProcesses: codexBoundary.activeProcessCount,
            recentTraces: traces,
            sqliteJournalMode: journalMode,
            memoryResidentBytes: RuntimeHealthChecker.currentResidentMemoryBytes()
        )
    }

    private func finalizePhaseDisabledExecutor(
        conversationID: String,
        userMessage: MessageRecord,
        taskID: String,
        executorName: String,
        detail: String,
        trace: inout TelemetryTrace,
        elapsedMs: () -> Double
    ) async throws -> SubmitMessageResponse {
        let updatedTask = try await scheduler.transition(taskID: taskID, to: .failed, errorReason: "executor_not_enabled_in_phase1")
        let attr = ExecutionAttribution(reasoningLocation: .localDevice, executionLocation: .localDevice, verificationStatus: .unavailable)
        let final = try await replyCoordinator.finalizeReply(
            conversationID: conversationID,
            taskID: taskID,
            initiatingMessageID: userMessage.id,
            source: .localSystem,
            content: "\(executorName) 当前不可用：\(detail)",
            attribution: attr
        )
        trace.outcomeStatus = "executor_disabled_phase1"
        trace.t10UIPresentedMs = elapsedMs()
        try? await store.saveTelemetryTrace(trace)
        return SubmitMessageResponse(
            conversationID: conversationID,
            userMessage: userMessage,
            assistantMessage: final.message,
            task: updatedTask,
            trace: trace
        )
    }
}
