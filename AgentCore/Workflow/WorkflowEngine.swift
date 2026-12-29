import Foundation
import PersonalAgentContracts
import PersonalAgentPlatform
import PersonalAgentAdapters

/// Result of launching or resuming an L2 deterministic multi-step workflow (Spec §9.1, §10.3, §26 Phase 2).
public struct WorkflowExecutionOutcome: Sendable, Equatable {
    public let task: TaskRecord
    public let steps: [TaskStepRecord]
    public let receipts: [ExecutionReceipt]
    public let pendingApproval: ApprovalRequestRecord?
    public let finalMessage: MessageRecord?
    public let usedLocalPrivacySynthesis: Bool

    public init(
        task: TaskRecord,
        steps: [TaskStepRecord],
        receipts: [ExecutionReceipt],
        pendingApproval: ApprovalRequestRecord? = nil,
        finalMessage: MessageRecord? = nil,
        usedLocalPrivacySynthesis: Bool = false
    ) {
        self.task = task
        self.steps = steps
        self.receipts = receipts
        self.pendingApproval = pendingApproval
        self.finalMessage = finalMessage
        self.usedLocalPrivacySynthesis = usedLocalPrivacySynthesis
    }
}

/// Deterministic L2 Multi-Step Workflow Engine (Spec §9.1 L2, §10.3, §26 Phase 2).
/// - Runs independent P0 read steps in parallel (`withTaskGroup`), preserving verified results when sibling steps fail.
/// - Enforces outbound privacy boundaries (Spec §10.3, §14.1): NEVER forwards private calendar/reminders/files to cloud models
///   unless explicit `ProviderDataAuthorization` grants those categories; falls back to local deterministic composition.
/// - Pauses at `AwaitingApproval` before ANY P2 sensitive write (e.g. `reminders.create`) with exact target & parameters.
/// - Resumes deterministically after approval, performs independent readback, and commits ONE unique final reply via `ReplyCoordinator`.
public actor WorkflowEngine {
    public static let readOnlyOperations: Set<String> = [
        "device.info", "settings.get", "weather.current", "weather.forecast",
        "alarms.list", "calendar.list", "calendar.events",
        "reminders.lists", "reminders.list", "files.list", "files.read"
    ]

    private struct SuspendedWorkflow: Sendable {
        let taskID: String
        let conversationID: String
        let initiatingMessageID: String
        let userGoal: String
        let reasoningModel: String?
        let providerID: String?
        let modelID: String?
        let localOnly: Bool
        let allowDiagnosticUnverified: Bool
        var stepRecords: [TaskStepRecord]
        var proposals: [ActionProposal]
        var receiptsByStepIndex: [Int: ExecutionReceipt]
        var currentStepIndex: Int
        var synthesisSummary: String
        var usedLocalPrivacySynthesis: Bool
    }

    private let store: SQLiteStore
    private let scheduler: TaskScheduler
    private let policyEngine: PolicyEngine
    private let capabilityRegistry: CapabilityRegistry
    private let broker: any ExecutionBrokerProtocol
    private let replyCoordinator: ReplyCoordinator
    private let eventBus: AgentEventBus

    private var suspendedByApprovalID: [String: SuspendedWorkflow] = [:]

    public init(
        store: SQLiteStore,
        scheduler: TaskScheduler,
        policyEngine: PolicyEngine,
        capabilityRegistry: CapabilityRegistry,
        broker: any ExecutionBrokerProtocol,
        replyCoordinator: ReplyCoordinator,
        eventBus: AgentEventBus
    ) {
        self.store = store
        self.scheduler = scheduler
        self.policyEngine = policyEngine
        self.capabilityRegistry = capabilityRegistry
        self.broker = broker
        self.replyCoordinator = replyCoordinator
        self.eventBus = eventBus
    }

    public func hasPendingWorkflow(approvalID: String) -> Bool {
        suspendedByApprovalID[approvalID] != nil
    }

    public func clearPendingWorkflow(forTaskID taskID: String) {
        suspendedByApprovalID = suspendedByApprovalID.filter { $0.value.taskID != taskID }
    }

    /// Starts a deterministic multi-step workflow from L1 `workflowProposals`.
    public func runWorkflow(
        taskID: String,
        conversationID: String,
        initiatingMessageID: String,
        userGoal: String,
        proposals: [ActionProposal],
        reasoningModel: String?,
        providerID: String?,
        modelID: String?,
        flashClient: (any FlashModelClientProtocol)?,
        flashAPIKey: String?,
        localOnly: Bool,
        allowDiagnosticUnverified: Bool
    ) async throws -> WorkflowExecutionOutcome {
        guard !proposals.isEmpty else {
            let failedTask = try await scheduler.transition(taskID: taskID, to: .failed, errorReason: "empty_workflow")
            let attr = ExecutionAttribution(reasoningModel: reasoningModel, reasoningLocation: reasoningModel != nil ? .remoteCloud : .localDevice, executionLocation: .localDevice, verificationStatus: .failed)
            let final = try await replyCoordinator.finalizeReply(
                conversationID: conversationID,
                taskID: taskID,
                initiatingMessageID: initiatingMessageID,
                source: .localSystem,
                content: "工作流缺少可执行步骤，已安全取消。",
                attribution: attr
            )
            return WorkflowExecutionOutcome(task: failedTask, steps: [], receipts: [], finalMessage: final.message)
        }

        // Persist initial TaskStepRecords (Spec §12.1)
        var stepRecords: [TaskStepRecord] = []
        var readIndices: [Int] = []
        var writeIndices: [Int] = []
        for (idx, prop) in proposals.enumerated() {
            let isRead = Self.readOnlyOperations.contains(prop.targetCapability)
            if isRead {
                readIndices.append(idx)
            } else {
                writeIndices.append(idx)
            }
            let deps: [String] = isRead ? [] : readIndices.map { stepRecords[$0].id }
            let step = TaskStepRecord(
                taskID: taskID,
                stepIndex: idx,
                operation: prop.targetCapability,
                status: .queued,
                dependsOnStepIDs: deps,
                detail: prop.intent
            )
            try await store.upsertTaskStep(step)
            stepRecords.append(step)
        }

        // Move task Planning -> Queued -> Running
        _ = try await scheduler.transition(taskID: taskID, to: .queued, summary: "已创建 \(proposals.count) 步本地工作流")
        _ = try await scheduler.transition(taskID: taskID, to: .running, summary: "正在并行执行只读查询步骤")

        // Phase A: Execute independent P0 read steps in parallel (Spec §10.3, §15.3 max 3 concurrent)
        var receiptsByIndex: [Int: ExecutionReceipt] = [:]
        if !readIndices.isEmpty {
            let readResults = await executeReadStepsInParallel(
                taskID: taskID,
                indices: readIndices,
                proposals: proposals,
                allowDiagnosticUnverified: allowDiagnosticUnverified
            )
            for (idx, stepState, detail, receipt) in readResults {
                stepRecords[idx].status = stepState
                stepRecords[idx].detail = detail
                stepRecords[idx].updatedAt = Date()
                try await store.upsertTaskStep(stepRecords[idx])
                if let receipt {
                    receiptsByIndex[idx] = receipt
                    await eventBus.publish(kind: .toolReceipt, conversationID: conversationID, taskID: taskID, receipt: receipt)
                }
            }
        }

        // Phase B: Outbound privacy gate before any synthesis (Spec §10.3, §14.1)
        let (synthesisText, usedLocalPrivacy) = await synthesizeReadFindings(
            taskID: taskID,
            userGoal: userGoal,
            proposals: proposals,
            stepRecords: stepRecords,
            receiptsByIndex: receiptsByIndex,
            providerID: providerID,
            modelID: modelID,
            flashClient: flashClient,
            flashAPIKey: flashAPIKey,
            localOnly: localOnly
        )

        // Phase C: Advance through mutating steps (pausing at AwaitingApproval when required)
        let workflowState = SuspendedWorkflow(
            taskID: taskID,
            conversationID: conversationID,
            initiatingMessageID: initiatingMessageID,
            userGoal: userGoal,
            reasoningModel: reasoningModel,
            providerID: providerID,
            modelID: modelID,
            localOnly: localOnly,
            allowDiagnosticUnverified: allowDiagnosticUnverified,
            stepRecords: stepRecords,
            proposals: proposals,
            receiptsByStepIndex: receiptsByIndex,
            currentStepIndex: writeIndices.first ?? proposals.count,
            synthesisSummary: synthesisText,
            usedLocalPrivacySynthesis: usedLocalPrivacy
        )

        return try await advanceMutatingSteps(workflow: workflowState, writeIndices: writeIndices, approvedStepApprovalID: nil)
    }

    /// Resumes a suspended multi-step workflow after the user explicitly approves a pending P2/P1 write step.
    public func resumeAfterApproval(approval: ApprovalRequestRecord) async throws -> WorkflowExecutionOutcome {
        guard let workflow = suspendedByApprovalID.removeValue(forKey: approval.id) else {
            throw IPCErrorPayload(code: "workflow_context_missing", message: "工作流上下文不存在或已失效，请重新发起。")
        }
        let remainingWrites = (workflow.currentStepIndex..<workflow.proposals.count).filter {
            !Self.readOnlyOperations.contains(workflow.proposals[$0].targetCapability)
        }
        return try await advanceMutatingSteps(
            workflow: workflow,
            writeIndices: remainingWrites,
            approvedStepApprovalID: approval.id
        )
    }

    /// Handles user rejection of a mutating step in a multi-step workflow without discarding verified read results.
    public func handleApprovalRejected(approval: ApprovalRequestRecord) async throws -> WorkflowExecutionOutcome {
        guard var workflow = suspendedByApprovalID.removeValue(forKey: approval.id) else {
            throw IPCErrorPayload(code: "workflow_context_missing", message: "未找到关联的工作流上下文。")
        }

        let rejectedIdx = workflow.currentStepIndex
        if rejectedIdx < workflow.stepRecords.count {
            workflow.stepRecords[rejectedIdx].status = .cancelled
            workflow.stepRecords[rejectedIdx].detail = "用户拒绝执行：\(approval.title)"
            workflow.stepRecords[rejectedIdx].updatedAt = Date()
            try await store.upsertTaskStep(workflow.stepRecords[rejectedIdx])
        }
        // Cancel any subsequent unexecuted write steps
        for idx in (rejectedIdx + 1)..<workflow.stepRecords.count {
            if !Self.readOnlyOperations.contains(workflow.proposals[idx].targetCapability) {
                workflow.stepRecords[idx].status = .cancelled
                workflow.stepRecords[idx].detail = "前置写入步骤被拒绝，后续写入已取消"
                workflow.stepRecords[idx].updatedAt = Date()
                try await store.upsertTaskStep(workflow.stepRecords[idx])
            }
        }

        let hasCompletedRead = workflow.stepRecords.contains { $0.status == .succeeded }
        let terminalState: TaskState = hasCompletedRead ? .partial : .cancelled
        let updatedTask = try await scheduler.transition(
            taskID: workflow.taskID,
            to: terminalState,
            summary: hasCompletedRead ? "只读查询已完成，写入步骤已按你的决定取消" : "工作流写入已取消",
            errorReason: "user_rejected_workflow_write"
        )

        let receipts = workflow.receiptsByStepIndex.keys.sorted().compactMap { workflow.receiptsByStepIndex[$0] }
        let replyText = formatFinalWorkflowReply(workflow: workflow, rejectedTitle: approval.title)
        let attr = buildAttribution(workflow: workflow, receipts: receipts)
        let final = try await replyCoordinator.finalizeReply(
            conversationID: workflow.conversationID,
            taskID: workflow.taskID,
            initiatingMessageID: workflow.initiatingMessageID,
            source: .tool,
            content: replyText,
            attribution: attr
        )
        return WorkflowExecutionOutcome(
            task: updatedTask,
            steps: workflow.stepRecords,
            receipts: receipts,
            pendingApproval: nil,
            finalMessage: final.message,
            usedLocalPrivacySynthesis: workflow.usedLocalPrivacySynthesis
        )
    }

    // MARK: - Private Parallel Read Execution & Sequential Write Execution

    private func executeReadStepsInParallel(
        taskID: String,
        indices: [Int],
        proposals: [ActionProposal],
        allowDiagnosticUnverified: Bool
    ) async -> [(index: Int, state: TaskState, detail: String, receipt: ExecutionReceipt?)] {
        let policy = policyEngine
        let registry = capabilityRegistry
        let execBroker = broker
        let sched = scheduler

        // Batch into chunks of at most 3 to enforce Spec §15.3 max concurrent read-only budget
        var allResults: [(Int, TaskState, String, ExecutionReceipt?)] = []
        var offset = 0
        while offset < indices.count {
            let chunk = Array(indices[offset..<min(offset + 3, indices.count)])
            offset += 3
            let chunkResults = await withTaskGroup(of: (Int, TaskState, String, ExecutionReceipt?).self) { group in
                for idx in chunk {
                    let proposal = proposals[idx]
                    group.addTask {
                        do {
                            try await sched.acquireReadOnlySlot()
                        } catch {
                            return (idx, .failed, "只读并发队列已满", nil)
                        }
                        defer { Task { await sched.releaseReadOnlySlot() } }

                        let subSetting = proposal.parameters["setting"]?.stringValue
                        let capability = await registry.lookup(operation: proposal.targetCapability, subSetting: subSetting)
                        let decision = await policy.evaluateActionProposal(
                            proposal: proposal,
                            taskID: taskID,
                            capability: capability,
                            explicitUserApprovalID: nil,
                            allowDiagnosticUnverified: allowDiagnosticUnverified
                        )
                        switch decision {
                        case .allow(_, let permit, let normalizedParams, _):
                            let receipt = await execBroker.execute(BrokerExecuteRequest(
                                taskID: taskID,
                                operation: proposal.targetCapability,
                                parameters: normalizedParams,
                                permit: permit,
                                allowDiagnosticUnverified: allowDiagnosticUnverified
                            ))
                            let state: TaskState
                            switch receipt.status {
                            case .verified: state = .succeeded
                            case .partial: state = .partial
                            case .unavailable, .error: state = .failed
                            }
                            let detail = receipt.status == .verified
                                ? "已验证（\(receipt.source)）"
                                : "未成功（\(receipt.reason ?? receipt.status.rawValue)）"
                            return (idx, state, detail, receipt)

                        case .deny(_, let code, let reason):
                            return (idx, .failed, "策略拒绝[\(code)]：\(reason)", nil)

                        case .requireApproval(_, _, _, _, let impact):
                            return (idx, .failed, "缺少隐私读取授权：\(impact)", nil)
                        }
                    }
                }
                var collected: [(Int, TaskState, String, ExecutionReceipt?)] = []
                for await item in group {
                    collected.append(item)
                }
                return collected
            }
            allResults.append(contentsOf: chunkResults)
        }
        return allResults.sorted { $0.0 < $1.0 }
    }

    private func advanceMutatingSteps(
        workflow initialWorkflow: SuspendedWorkflow,
        writeIndices: [Int],
        approvedStepApprovalID: String?
    ) async throws -> WorkflowExecutionOutcome {
        var workflow = initialWorkflow
        var currentApprovalID = approvedStepApprovalID

        for idx in writeIndices {
            workflow.currentStepIndex = idx
            let proposal = workflow.proposals[idx]
            let subSetting = proposal.parameters["setting"]?.stringValue
            let capability = await capabilityRegistry.lookup(operation: proposal.targetCapability, subSetting: subSetting)

            let decision = await policyEngine.evaluateActionProposal(
                proposal: proposal,
                taskID: workflow.taskID,
                capability: capability,
                explicitUserApprovalID: currentApprovalID,
                allowDiagnosticUnverified: workflow.allowDiagnosticUnverified
            )
            // Only apply explicit user approval to the exact step that was approved!
            currentApprovalID = nil

            switch decision {
            case .requireApproval(let risk, let normalizedParams, let targetResource, let title, let impact):
                let canonicalJSON = try JSONValue.object(normalizedParams).canonicalJSONString()
                let approval = ApprovalRequestRecord(
                    taskID: workflow.taskID,
                    conversationID: workflow.conversationID,
                    operation: proposal.targetCapability,
                    targetResource: targetResource,
                    normalizedParamsJSON: canonicalJSON,
                    riskLevel: risk,
                    title: title,
                    impactDescription: impact,
                    expiresAt: Date().addingTimeInterval(300)
                )
                try await store.upsertApproval(approval)

                workflow.proposals[idx] = ActionProposal(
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
                workflow.stepRecords[idx].status = .awaitingApproval
                workflow.stepRecords[idx].detail = "等待本人确认：\(title)"
                workflow.stepRecords[idx].updatedAt = Date()
                try await store.upsertTaskStep(workflow.stepRecords[idx])

                suspendedByApprovalID[approval.id] = workflow

                let pausedTask = try await scheduler.transition(
                    taskID: workflow.taskID,
                    to: .awaitingApproval,
                    summary: "前期查询已完成，等待确认写入：\(title)"
                )
                await eventBus.publish(
                    kind: .approvalRequired,
                    conversationID: workflow.conversationID,
                    taskID: workflow.taskID,
                    task: pausedTask,
                    approval: approval
                )
                let receipts = workflow.receiptsByStepIndex.keys.sorted().compactMap { workflow.receiptsByStepIndex[$0] }
                return WorkflowExecutionOutcome(
                    task: pausedTask,
                    steps: workflow.stepRecords,
                    receipts: receipts,
                    pendingApproval: approval,
                    finalMessage: nil,
                    usedLocalPrivacySynthesis: workflow.usedLocalPrivacySynthesis
                )

            case .allow(_, let permit, let normalizedParams, let targetResource):
                // If task was paused at AwaitingApproval, transition AwaitingApproval -> Queued -> Running
                if let currentTask = try await store.getTask(id: workflow.taskID), currentTask.state == .awaitingApproval {
                    _ = try await scheduler.transition(taskID: workflow.taskID, to: .queued, summary: "已获确认，排队执行 \(proposal.targetCapability)")
                    _ = try await scheduler.transition(taskID: workflow.taskID, to: .running, summary: "正在执行 \(proposal.targetCapability)")
                }

                try await scheduler.acquireResourceLock(targetResource)
                defer { Task { await scheduler.releaseResourceLock(targetResource) } }

                workflow.stepRecords[idx].status = .running
                workflow.stepRecords[idx].updatedAt = Date()
                try await store.upsertTaskStep(workflow.stepRecords[idx])

                let receipt = await broker.execute(BrokerExecuteRequest(
                    taskID: workflow.taskID,
                    operation: proposal.targetCapability,
                    parameters: normalizedParams,
                    permit: permit,
                    allowDiagnosticUnverified: workflow.allowDiagnosticUnverified
                ))
                workflow.receiptsByStepIndex[idx] = receipt
                await eventBus.publish(kind: .toolReceipt, conversationID: workflow.conversationID, taskID: workflow.taskID, receipt: receipt)

                let stepState: TaskState
                switch receipt.status {
                case .verified: stepState = .succeeded
                case .partial:
                    stepState = (receipt.payload["outcome_unknown"]?.boolValue == true) ? .unknown : .partial
                case .unavailable, .error:
                    stepState = .failed
                }
                workflow.stepRecords[idx].status = stepState
                workflow.stepRecords[idx].detail = receipt.status == .verified
                    ? "已写入并完成独立回读验证（\(receipt.source)）"
                    : "结果：\(receipt.status.rawValue)（\(receipt.reason ?? "未验证")）"
                workflow.stepRecords[idx].updatedAt = Date()
                try await store.upsertTaskStep(workflow.stepRecords[idx])

                // Spec §15.2: If a mutating write enters Unknown, halt remaining writes immediately — NEVER blind-retry!
                if stepState == .unknown {
                    break
                }

            case .deny(_, let code, let reason):
                workflow.stepRecords[idx].status = .failed
                workflow.stepRecords[idx].detail = "策略拒绝[\(code)]：\(reason)"
                workflow.stepRecords[idx].updatedAt = Date()
                try await store.upsertTaskStep(workflow.stepRecords[idx])
            }
        }

        // Finalize workflow state honestly (Spec §10.3, §15.1)
        if let cur = try await store.getTask(id: workflow.taskID), cur.state == .running {
            _ = try await scheduler.transition(taskID: workflow.taskID, to: .verifying, summary: "正在汇总各步骤验证结果")
        }

        let hasUnknown = workflow.stepRecords.contains { $0.status == .unknown }
        let succeededCount = workflow.stepRecords.filter { $0.status == .succeeded }.count
        let finalTaskState: TaskState
        if hasUnknown {
            finalTaskState = .unknown
        } else if succeededCount == workflow.stepRecords.count {
            finalTaskState = .succeeded
        } else if succeededCount > 0 {
            finalTaskState = .partial
        } else {
            finalTaskState = .failed
        }

        let summaryLine = "完成 \(succeededCount)/\(workflow.stepRecords.count) 步"
        let updatedTask = try await scheduler.transition(
            taskID: workflow.taskID,
            to: finalTaskState,
            summary: summaryLine,
            errorReason: finalTaskState == .succeeded ? nil : (hasUnknown ? "write_outcome_unknown" : "partial_or_failed_steps")
        )

        let receipts = workflow.receiptsByStepIndex.keys.sorted().compactMap { workflow.receiptsByStepIndex[$0] }
        let replyText = formatFinalWorkflowReply(workflow: workflow, rejectedTitle: nil)
        let attr = buildAttribution(workflow: workflow, receipts: receipts)
        let final = try await replyCoordinator.finalizeReply(
            conversationID: workflow.conversationID,
            taskID: workflow.taskID,
            initiatingMessageID: workflow.initiatingMessageID,
            source: .tool,
            content: replyText,
            attribution: attr
        )

        return WorkflowExecutionOutcome(
            task: updatedTask,
            steps: workflow.stepRecords,
            receipts: receipts,
            pendingApproval: nil,
            finalMessage: final.message,
            usedLocalPrivacySynthesis: workflow.usedLocalPrivacySynthesis
        )
    }

    // MARK: - Spec §10.3 Outbound Privacy Gate & Deterministic Local Composition

    private func synthesizeReadFindings(
        taskID: String,
        userGoal: String,
        proposals: [ActionProposal],
        stepRecords: [TaskStepRecord],
        receiptsByIndex: [Int: ExecutionReceipt],
        providerID: String?,
        modelID: String?,
        flashClient: (any FlashModelClientProtocol)?,
        flashAPIKey: String?,
        localOnly: Bool
    ) async -> (summary: String, usedLocalPrivacySynthesis: Bool) {
        var collectedCategories: Set<DataCategory> = [.ordinaryMessage, .minimalContext]
        for receipt in receiptsByIndex.values where receipt.status == .verified {
            switch receipt.operation {
            case "calendar.list", "calendar.events":
                collectedCategories.insert(.privateCalendar)
            case "reminders.lists", "reminders.list":
                collectedCategories.insert(.reminders)
            case "files.list", "files.read":
                collectedCategories.insert(.fileContent)
            case "weather.current", "weather.forecast":
                collectedCategories.insert(.preciseLocation)
            default:
                break
            }
        }

        let localSummary = buildDeterministicLocalSynthesis(
            userGoal: userGoal,
            stepRecords: stepRecords,
            receiptsByIndex: receiptsByIndex
        )

        // Check whether collected sensitive read data is authorized to leave the device (Spec §10.3, §14.1)
        guard !localOnly,
              let providerID, let modelID,
              let flashClient, let apiKey = flashAPIKey, !apiKey.isEmpty else {
            return (localSummary, true)
        }

        let outbound = await policyEngine.evaluateOutboundSharing(
            providerID: providerID,
            modelID: modelID,
            requestedCategories: collectedCategories,
            rawUserMessage: nil,
            localOnlyRequested: localOnly
        )

        guard case .allowed = outbound else {
            // Spec §10.3: Private data (e.g. calendar events) NOT authorized for cloud sharing -> keep strictly on-device!
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: taskID,
                category: "privacy_outbound",
                action: "workflow_synthesis",
                decision: "kept_local_by_policy",
                actor: "workflow_engine",
                detail: "categories=\(collectedCategories.map(\.rawValue).sorted().joined(separator: ","))"
            ))
            return (localSummary, true)
        }

        // Authorized: compose concise structured context for Flash summary, falling back to local summary on error
        let prompt = """
        请根据以下已核验的本机查询结果，为用户目标「\(userGoal)」生成简明中文建议（仅陈述事实，不得编造缺失信息）：
        \(localSummary)
        """
        do {
            let res = try await flashClient.completeDecision(
                messages: [
                    FlashMessage(role: "system", content: "你是个人助手总结层，请以 ANSWER: 开头输出简洁中文建议。"),
                    FlashMessage(role: "user", content: prompt)
                ],
                userMessageID: taskID,
                apiKey: apiKey,
                onAnswerDelta: { _ in }
            )
            if let text = res.decision.answerText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return (text, false)
            }
        } catch {
            // Fall back honestly to deterministic local synthesis
        }
        return (localSummary, true)
    }

    private func buildDeterministicLocalSynthesis(
        userGoal: String,
        stepRecords: [TaskStepRecord],
        receiptsByIndex: [Int: ExecutionReceipt]
    ) -> String {
        var lines: [String] = []
        var eventSummaries: [String] = []
        var weatherSummary: String?
        var weatherFailedReason: String?
        var rainLikely = false
        var tempMin: Double?

        for idx in stepRecords.indices {
            let step = stepRecords[idx]
            guard Self.readOnlyOperations.contains(step.operation) else { continue }
            guard let receipt = receiptsByIndex[idx] else {
                if step.operation.hasPrefix("weather.") {
                    weatherFailedReason = step.detail ?? "天气查询未成功"
                }
                continue
            }

            if receipt.operation == "calendar.events" && receipt.status == .verified {
                if let events = receipt.payload["events"]?.arrayValue {
                    for ev in events {
                        let title = ev.objectValue?["title"]?.stringValue ?? "未命名日程"
                        let start = ev.objectValue?["start"]?.stringValue ?? ""
                        let loc = ev.objectValue?["location"]?.stringValue
                        let locSuffix = loc.map { "（地点：\($0)）" } ?? ""
                        eventSummaries.append("• \(start) \(title)\(locSuffix)")
                    }
                }
            } else if receipt.operation.hasPrefix("weather.") {
                if receipt.status == .verified {
                    let cond = receipt.payload["condition"]?.stringValue ?? receipt.payload["summary"]?.stringValue ?? "晴/多云"
                    let temp = receipt.payload["temperature_c"]?.doubleValue ?? receipt.payload["temp_c"]?.doubleValue
                    let rainPct = receipt.payload["rain_probability"]?.intValue ?? receipt.payload["precipitation_probability"]?.intValue ?? 0
                    tempMin = temp
                    if rainPct >= 40 || cond.contains("雨") || cond.lowercased().contains("rain") {
                        rainLikely = true
                    }
                    let tempStr = temp.map { String(format: "%.0f°C", $0) } ?? "温度未知"
                    weatherSummary = "\(cond)，气温 \(tempStr)，降水概率 \(rainPct)%"
                } else {
                    weatherFailedReason = receipt.reason ?? receipt.status.rawValue
                }
            }
        }

        if !eventSummaries.isEmpty {
            lines.append("📅 **已核验日程（\(eventSummaries.count) 项）**：\n" + eventSummaries.joined(separator: "\n"))
        }
        if let weatherSummary {
            lines.append("🌤️ **天气情况**：\(weatherSummary)")
        } else if let weatherFailedReason {
            lines.append("⚠️ **天气查询失败/不可用**：\(weatherFailedReason)（已保留日程结果，未编造天气数据）。")
        }

        // Deterministic practical departure advice
        var adviceItems: [String] = []
        if !eventSummaries.isEmpty {
            adviceItems.append("建议提前 15–30 分钟出发并确认会议资料与设备电量")
        }
        if rainLikely {
            adviceItems.append("降水概率较高，请携带雨伞并预留通勤余量")
        }
        if let t = tempMin, t <= 12 {
            adviceItems.append("气温偏低，注意添衣保暖")
        } else if let t = tempMin, t >= 30 {
            adviceItems.append("气温较高，注意防晒补水")
        }
        if adviceItems.isEmpty {
            adviceItems.append("已整理可用查询信息，出门前请核对随身物品与日程时间")
        }
        lines.append("🧭 **出门建议**：" + adviceItems.joined(separator: "；") + "。")
        return lines.joined(separator: "\n\n")
    }

    private func formatFinalWorkflowReply(workflow: SuspendedWorkflow, rejectedTitle: String?) -> String {
        var sections: [String] = []
        if !workflow.synthesisSummary.isEmpty {
            sections.append(workflow.synthesisSummary)
        }
        if workflow.usedLocalPrivacySynthesis {
            sections.append("🔒 *隐私保护说明：私人日历/本地数据未授权外发云模型，以上整合建议已在本机确定性生成（Spec §10.3）。*")
        }

        var completedLines: [String] = []
        var incompleteLines: [String] = []
        for step in workflow.stepRecords {
            let line = "- 第 \(step.stepIndex + 1) 步 `\(step.operation)` [\(step.status.rawValue)]：\(step.detail ?? "")"
            if step.status == .succeeded {
                completedLines.append(line)
            } else {
                incompleteLines.append(line)
            }
        }

        if !completedLines.isEmpty {
            sections.append("✅ **已完成步骤**：\n" + completedLines.joined(separator: "\n"))
        }
        if let rejectedTitle {
            sections.append("⏹️ **未执行写入**：已按你的决定拒绝「\(rejectedTitle)」。")
        }
        if !incompleteLines.isEmpty {
            sections.append("⚠️ **未完成/异常步骤**：\n" + incompleteLines.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n\n")
    }

    private func buildAttribution(workflow: SuspendedWorkflow, receipts: [ExecutionReceipt]) -> ExecutionAttribution {
        let tools = workflow.stepRecords.map(\.operation)
        let hasFixture = receipts.contains { $0.executionLocality == .fixtureIsolated }
        let locality: ExecutionLocality = hasFixture
            ? .fixtureIsolated
            : (workflow.usedLocalPrivacySynthesis ? .localDevice : .hybridRemoteReasoningLocalExecution)
        let overallVerification: VerificationStatus
        if receipts.isEmpty {
            overallVerification = .unavailable
        } else if receipts.allSatisfy({ $0.status == .verified }) {
            overallVerification = hasFixture ? .fixtureTested : (receipts.first?.verificationStatus ?? .implemented)
        } else {
            overallVerification = .partial
        }
        return ExecutionAttribution(
            reasoningModel: workflow.usedLocalPrivacySynthesis ? nil : workflow.reasoningModel,
            reasoningLocation: workflow.usedLocalPrivacySynthesis ? .localDevice : (workflow.reasoningModel != nil ? .remoteCloud : .localDevice),
            executionLocation: locality,
            actualTools: tools,
            verificationStatus: overallVerification
        )
    }
}
