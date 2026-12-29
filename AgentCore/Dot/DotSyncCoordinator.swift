import Foundation
import PersonalAgentContracts
import PersonalAgentAdapters

/// Adaptive sync interval state per Spec §20.6.
public enum DotSyncMode: Sendable, Equatable {
    case foregroundActive
    case backgroundActive
    case idlePushEnabled
    case failureBackoff(consecutiveFailures: Int)
}

public struct DotSubmissionOutcome: Sendable, Equatable {
    public let task: TaskRecord
    public let externalRun: ExternalRunRecord
    public let outbox: OutboxRecord
    public let deliveryStatus: DotDeliveryStatus
    public let replyStatus: DotReplyStatus
    public let latencyBreakdown: DotLatencyBreakdown

    public init(
        task: TaskRecord,
        externalRun: ExternalRunRecord,
        outbox: OutboxRecord,
        deliveryStatus: DotDeliveryStatus,
        replyStatus: DotReplyStatus,
        latencyBreakdown: DotLatencyBreakdown
    ) {
        self.task = task
        self.externalRun = externalRun
        self.outbox = outbox
        self.deliveryStatus = deliveryStatus
        self.replyStatus = replyStatus
        self.latencyBreakdown = latencyBreakdown
    }
}

public struct DotSyncCycleSummary: Sendable, Equatable {
    public let fetchedCount: Int
    public let newlyProcessedCount: Int
    public let duplicateIgnoredCount: Int
    public let lateReplyIgnoredCount: Int
    public let ackedCursor: Int?
    public let ackFailed: Bool
    public let reconciledTasksCount: Int
    public let notificationsDelivered: Int
    public let notificationsSuppressedByQuietHours: Int

    public init(
        fetchedCount: Int,
        newlyProcessedCount: Int,
        duplicateIgnoredCount: Int,
        lateReplyIgnoredCount: Int,
        ackedCursor: Int?,
        ackFailed: Bool,
        reconciledTasksCount: Int,
        notificationsDelivered: Int,
        notificationsSuppressedByQuietHours: Int
    ) {
        self.fetchedCount = fetchedCount
        self.newlyProcessedCount = newlyProcessedCount
        self.duplicateIgnoredCount = duplicateIgnoredCount
        self.lateReplyIgnoredCount = lateReplyIgnoredCount
        self.ackedCursor = ackedCursor
        self.ackFailed = ackFailed
        self.reconciledTasksCount = reconciledTasksCount
        self.notificationsDelivered = notificationsDelivered
        self.notificationsSuppressedByQuietHours = notificationsSuppressedByQuietHours
    }
}

public struct DotProactiveNotificationRecord: Sendable, Equatable {
    public let taskID: String?
    public let title: String
    public let lockScreenSafeBody: String
    public let fullBody: String
    public let suppressedByQuietHours: Bool
    public let createdAt: Date
}

/// Phase 3 Reliable Dot Sync & Outbox/Inbox Coordinator implementing Spec §11.6, §19.4, §20.3–§20.6, §26 Phase 3.
/// - Enforces local outbound privacy consent (`ProviderDataAuthorization`) + secret pre-flight scan BEFORE sending to Dot.
/// - Strictly separates `delivery_status` from `reply_status` (HTTP 202 / `accepted` NEVER equals completion!).
/// - Outbox-first idempotent submission: persists task + stable idempotency key + outbox before network call.
/// - Transactional Inbox commit BEFORE ACK: if ACK fails, redelivered messages are deduplicated in SQLite with 0 duplicate replies.
/// - Late replies arriving after `CancelTask` NEVER overwrite the cancelled final response (`ReplyCoordinator`).
/// - Dot replies NEVER receive automatic local device execution privilege (Spec §11.6).
public actor DotSyncCoordinator {
    private let store: SQLiteStore
    private let scheduler: TaskScheduler
    private let policyEngine: PolicyEngine
    private let replyCoordinator: ReplyCoordinator
    private let eventBus: AgentEventBus

    private var bridgeClient: (any DotsBridgeClientProtocol)?
    private var apiKeyProvider: @Sendable () -> String?
    private var quietHoursPolicy: QuietHoursPolicy
    private var notificationLog: [DotProactiveNotificationRecord] = []
    private var latencyByTaskID: [String: (submittedNs: UInt64, breakdown: DotLatencyBreakdown)] = [:]

    public init(
        store: SQLiteStore,
        scheduler: TaskScheduler,
        policyEngine: PolicyEngine,
        replyCoordinator: ReplyCoordinator,
        eventBus: AgentEventBus,
        bridgeClient: (any DotsBridgeClientProtocol)? = nil,
        apiKeyProvider: @escaping @Sendable () -> String? = { ProcessInfo.processInfo.environment["DOTS_BRIDGE_API_KEY"] },
        quietHoursPolicy: QuietHoursPolicy = QuietHoursPolicy()
    ) {
        self.store = store
        self.scheduler = scheduler
        self.policyEngine = policyEngine
        self.replyCoordinator = replyCoordinator
        self.eventBus = eventBus
        self.bridgeClient = bridgeClient
        self.apiKeyProvider = apiKeyProvider
        self.quietHoursPolicy = quietHoursPolicy
    }

    public func configure(
        client: (any DotsBridgeClientProtocol)?,
        apiKeyProvider: (@Sendable () -> String?)? = nil
    ) {
        self.bridgeClient = client
        if let apiKeyProvider { self.apiKeyProvider = apiKeyProvider }
    }

    public func setQuietHoursPolicy(_ policy: QuietHoursPolicy) {
        self.quietHoursPolicy = policy
    }

    public func isConfigured() -> Bool {
        bridgeClient != nil
    }

    public func deliveredNotifications() -> [DotProactiveNotificationRecord] {
        notificationLog
    }

    public func latencyBreakdown(forTaskID taskID: String) -> DotLatencyBreakdown? {
        latencyByTaskID[taskID]?.breakdown
    }

    /// Spec §20.6 adaptive polling / exponential backoff interval calculator.
    public static func recommendedSyncIntervalSeconds(for mode: DotSyncMode) -> TimeInterval {
        switch mode {
        case .foregroundActive:
            return 1.0
        case .backgroundActive:
            return 10.0
        case .idlePushEnabled:
            return 60.0
        case .failureBackoff(let failures):
            let clamped = max(0, min(failures, 9))
            return min(300.0, pow(2.0, Double(clamped)))
        }
    }

    // MARK: - Spec §20.4 Outbox-First Idempotent Submission

    public func submitLongRunningTask(
        taskID: String,
        conversationID: String,
        initiatingMessageID: String,
        promptText: String,
        requestedCategories: Set<DataCategory> = [.ordinaryMessage, .minimalContext],
        localOnlyRequested: Bool = false
    ) async throws -> DotSubmissionOutcome {
        guard let client = bridgeClient else {
            throw IPCErrorPayload(code: "dot_not_configured", message: "尚未配置 dots-bridge 服务地址与密钥。")
        }
        guard let apiKey = apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty else {
            throw IPCErrorPayload(code: "dot_api_key_missing", message: "未检测到 dots-bridge API Key。")
        }

        // Spec §14.1–§14.3 & §26 Phase 3: Enforce outbound privacy & secret blocking BEFORE touching Dot!
        let outboundDecision = await policyEngine.evaluateOutboundSharing(
            providerID: client.config.providerID,
            modelID: client.config.modelID,
            requestedCategories: requestedCategories,
            rawUserMessage: promptText,
            localOnlyRequested: localOnlyRequested
        )
        if case .denied(let code, let reason) = outboundDecision {
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: taskID,
                category: "privacy_outbound",
                action: "dot_submit",
                decision: "blocked_\(code)",
                actor: "dot_sync_coordinator",
                detail: reason
            ))
            throw IPCErrorPayload(code: code, message: reason)
        }

        // 1–3. Create stable idempotency key & persist Outbox BEFORE calling bridge (Spec §20.4)
        let idempotencyKey = "dot:\(conversationID):\(initiatingMessageID)"
        let payloadObj: [String: String] = [
            "text": promptText,
            "channel": client.config.channel,
            "task_id": taskID
        ]
        let payloadData = try JSONSerialization.data(withJSONObject: payloadObj, options: [.sortedKeys])
        let payloadJSON = String(decoding: payloadData, as: UTF8.self)

        var outbox: OutboxRecord
        if let existing = try await store.getOutbox(targetService: "dot", idempotencyKey: idempotencyKey) {
            outbox = existing
        } else {
            outbox = OutboxRecord(
                taskID: taskID,
                targetService: "dot",
                idempotencyKey: idempotencyKey,
                payloadJSON: payloadJSON,
                status: "pending",
                attemptCount: 0
            )
            try await store.upsertOutbox(outbox)
        }

        // Transition task Planning -> Queued -> Running
        if let cur = try await store.getTask(id: taskID), cur.state == .planning {
            _ = try await scheduler.transition(taskID: taskID, to: .queued, summary: "已写入 Outbox，准备提交至 Dot")
            _ = try await scheduler.transition(taskID: taskID, to: .running, summary: "正在通过 dots-bridge 提交任务")
        }

        // 4. Submit to dots-bridge with stable idempotencyKey (HTTP 202 = queued, NOT complete!)
        let submitStartNs = DispatchTime.now().uptimeNanoseconds
        outbox.attemptCount += 1
        outbox.updatedAt = Date()
        let status: DotMessageStatus
        do {
            status = try await client.submitMessage(
                text: promptText,
                channel: client.config.channel,
                subscriptionID: client.config.subscriptionID,
                metadata: [
                    "source": "personal-agent-ios",
                    "local_task_id": taskID,
                    "conversation_id": conversationID
                ],
                idempotencyKey: idempotencyKey,
                apiKey: apiKey
            )
        } catch let err as DotsBridgeClientError where err.isRetryable {
            // Spec §20.4 Step 7: Unknown network outcome keeps Outbox in `unknown_network` for reconciliation (no duplicate task)
            outbox.status = "unknown_network"
            try await store.upsertOutbox(outbox)
            _ = try await scheduler.transition(taskID: taskID, to: .unknown, errorReason: "dot_submit_network_unknown")
            throw IPCErrorPayload(code: "dot_submit_network_unknown", message: "提交至 dots-bridge 时发生网络不确定错误，已保留原幂等键等待对账，不会重复创建任务。")
        }

        let submitElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - submitStartNs) / 1_000_000.0
        let delivery = status.parsedDeliveryStatus
        let reply = status.parsedReplyStatus

        // 5. Persist remote request_id in Outbox & ExternalRunRecord (Spec §12.3, §20.3, §20.4)
        outbox.status = "submitted"
        outbox.remoteRequestID = status.requestID
        outbox.updatedAt = Date()
        try await store.upsertOutbox(outbox)

        let externalRun = ExternalRunRecord(
            taskID: taskID,
            executor: .dot,
            externalSessionID: client.config.channel,
            externalRequestID: status.requestID,
            deliveryStatus: delivery.rawValue,
            replyStatus: reply.rawValue
        )
        try await store.upsertExternalRun(externalRun)

        // Task enters WaitingExternal while Dot runs asynchronously (does NOT block ordinary Flash chat!)
        let waitingTask = try await scheduler.transition(
            taskID: taskID,
            to: .waitingExternal,
            summary: "已提交至 Dot（request=\(status.requestID.prefix(12))，投递=\(delivery.rawValue)，回复=\(reply.rawValue)）。等待期间可继续普通对话。",
            eventMessage: "Dot submitted delivery=\(delivery.rawValue) reply=\(reply.rawValue) req=\(status.requestID)"
        )

        let breakdown = DotLatencyBreakdown(
            taskID: taskID,
            remoteRequestID: status.requestID,
            submitAcceptedMs: submitElapsedMs
        )
        latencyByTaskID[taskID] = (submitStartNs, breakdown)

        try? await store.appendAuditEvent(AuditEventRecord(
            taskID: taskID,
            category: "dot_bridge",
            action: "submit_message",
            decision: "submitted_\(delivery.rawValue)",
            actor: "dot_sync_coordinator",
            detail: "remote_request_id=\(status.requestID) delivery=\(delivery.rawValue) reply=\(reply.rawValue)"
        ))

        return DotSubmissionOutcome(
            task: waitingTask,
            externalRun: externalRun,
            outbox: outbox,
            deliveryStatus: delivery,
            replyStatus: reply,
            latencyBreakdown: breakdown
        )
    }

    // MARK: - Spec §20.5 Transactional Inbox Receive -> Commit -> ACK & Recovery Reconciliation

    public func syncOnce(now: Date = Date()) async throws -> DotSyncCycleSummary {
        guard let client = bridgeClient else {
            throw IPCErrorPayload(code: "dot_not_configured", message: "尚未配置 dots-bridge。")
        }
        guard let apiKey = apiKeyProvider()?.trimmingCharacters(in: .whitespacesAndNewlines), !apiKey.isEmpty else {
            throw IPCErrorPayload(code: "dot_api_key_missing", message: "缺少 dots-bridge API Key。")
        }

        let consumerID = client.config.consumerID
        let channel = client.config.channel

        // 1. Resolve authoritative cursor (max of remote consumer cursor & local SQLite cursor)
        let localCursor = try await store.getDotConsumerCursor(consumerID: consumerID, channel: channel)
        let remoteCursor = (try? await client.getConsumerCursor(consumerID: consumerID, channel: channel, apiKey: apiKey)) ?? localCursor
        let fetchAfter = min(localCursor, remoteCursor)

        // 2. Pull new messages strictly bound to consumer's channel (Spec §20.5)
        let received = try await client.listReceived(after: fetchAfter, limit: 100, channel: channel, apiKey: apiKey)

        var newlyProcessed = 0
        var duplicates = 0
        var lateIgnored = 0
        var maxCommittedSeq: Int?
        var notifDelivered = 0
        var notifSuppressed = 0

        for msg in received {
            let result = try await processReceivedMessage(msg, channel: channel, now: now)
            switch result {
            case .processed(let notified, let suppressed):
                newlyProcessed += 1
                if notified { notifDelivered += 1 }
                if suppressed { notifSuppressed += 1 }
            case .duplicate:
                duplicates += 1
            case .lateAfterCancelOrFinalized:
                lateIgnored += 1
            }
            // Only advance maxCommittedSeq AFTER local SQLite commit succeeded!
            maxCommittedSeq = max(maxCommittedSeq ?? msg.sequence, msg.sequence)
        }

        // 6 & 7. ACK remote bridge ONLY AFTER all local DB transactions succeeded!
        // If ACK fails, local Inbox dedup guarantees safe redelivery on the next cycle.
        var ackedCursor: Int?
        var ackFailed = false
        if let seq = maxCommittedSeq {
            try await store.saveDotConsumerCursor(consumerID: consumerID, channel: channel, sequence: seq)
            do {
                ackedCursor = try await client.acknowledgeReceived(
                    consumerID: consumerID,
                    sequence: seq,
                    channel: channel,
                    apiKey: apiKey
                )
            } catch {
                ackFailed = true
                try? await store.appendAuditEvent(AuditEventRecord(
                    category: "dot_bridge",
                    action: "ack_cursor",
                    decision: "ack_failed_safe_for_redelivery",
                    actor: "dot_sync_coordinator",
                    detail: "seq=\(seq) err=\(SecretRedactor.redact(String(describing: error)))"
                ))
            }
        }

        // 9. Reconcile any WaitingExternal tasks whose status may have updated directly on GET /api/messages/{id}
        let reconciledCount = await reconcileWaitingExternalTasks(client: client, apiKey: apiKey, now: now)

        return DotSyncCycleSummary(
            fetchedCount: received.count,
            newlyProcessedCount: newlyProcessed,
            duplicateIgnoredCount: duplicates,
            lateReplyIgnoredCount: lateIgnored,
            ackedCursor: ackedCursor,
            ackFailed: ackFailed,
            reconciledTasksCount: reconciledCount,
            notificationsDelivered: notifDelivered,
            notificationsSuppressedByQuietHours: notifSuppressed
        )
    }

    // MARK: - Private Message Handlers

    private enum MessageProcessResult {
        case processed(notified: Bool, suppressed: Bool)
        case duplicate
        case lateAfterCancelOrFinalized
    }

    private func processReceivedMessage(
        _ msg: DotReceivedMessage,
        channel: String,
        now: Date
    ) async throws -> MessageProcessResult {
        let rawPayload = (try? String(decoding: JSONEncoder().encode(msg), as: UTF8.self)) ?? "{}"
        let inbox = InboxRecord(
            service: "dot",
            account: "default",
            channel: msg.channel,
            externalMessageID: msg.id,
            sequence: msg.sequence,
            payloadJSON: rawPayload
        )

        switch msg.kind {
        case .progress:
            guard let reqID = msg.requestID, var run = try await store.getExternalRun(byRemoteRequestID: reqID),
                  let task = try await store.getTask(id: run.taskID) else {
                let inserted = try await store.commitExternalInboxAtomically(inbox: inbox)
                return inserted ? .processed(notified: false, suppressed: false) : .duplicate
            }
            let event = TaskEventRecord(
                taskID: task.id,
                eventType: "dot_progress",
                state: task.state,
                message: SecretRedactor.redact(msg.text)
            )
            let inserted = try await store.commitExternalInboxAtomically(inbox: inbox, taskEvent: event)
            guard inserted else { return .duplicate }

            run.deliveryStatus = DotDeliveryStatus.accepted.rawValue
            run.replyStatus = DotReplyStatus.pending.rawValue
            run.updatedAt = now
            try await store.upsertExternalRun(run)

            if var timing = latencyByTaskID[task.id], timing.breakdown.firstProgressMs == nil {
                timing.breakdown.firstProgressMs = Double(DispatchTime.now().uptimeNanoseconds - timing.submittedNs) / 1_000_000.0
                latencyByTaskID[task.id] = timing
            }
            return .processed(notified: false, suppressed: false)

        case .reply:
            guard let reqID = msg.requestID, var run = try await store.getExternalRun(byRemoteRequestID: reqID),
                  let task = try await store.getTask(id: run.taskID) else {
                let inserted = try await store.commitExternalInboxAtomically(inbox: inbox)
                return inserted ? .processed(notified: false, suppressed: false) : .duplicate
            }

            let event = TaskEventRecord(
                taskID: task.id,
                eventType: "dot_reply_received",
                state: task.state,
                message: "Received Dot final reply seq=\(msg.sequence)"
            )
            let inserted = try await store.commitExternalInboxAtomically(inbox: inbox, taskEvent: event)
            guard inserted else { return .duplicate }

            // Spec §16.3, §26 Phase 3: Late reply after CancelTask or already finalized MUST NOT overwrite!
            if task.state == .cancelled || task.state.isTerminal {
                try? await store.appendAuditEvent(AuditEventRecord(
                    taskID: task.id,
                    category: "dot_bridge",
                    action: "late_reply_dropped",
                    decision: "ignored_terminal_task",
                    actor: "dot_sync_coordinator",
                    detail: "task_state=\(task.state.rawValue) msg_id=\(msg.id)"
                ))
                return .lateAfterCancelOrFinalized
            }

            // Spec §11.6: Dot reply NEVER auto-executes local device actions!
            // If Dot suggests a local device mutation, strip automatic execution and annotate as requiring explicit user confirmation.
            let safeReplyContent = annotateUntrustedExternalProposals(in: msg.text)

            run.deliveryStatus = DotDeliveryStatus.accepted.rawValue
            run.replyStatus = DotReplyStatus.replied.rawValue
            run.updatedAt = now
            try await store.upsertExternalRun(run)

            if task.state == .waitingExternal || task.state == .running {
                _ = try await scheduler.transition(taskID: task.id, to: .verifying, summary: "正在核验并提交 Dot 最终回复")
            }
            let succeededTask = try await scheduler.transition(
                taskID: task.id,
                to: .succeeded,
                summary: "Dot 长期任务已完成回复（seq=\(msg.sequence)）"
            )

            let attr = ExecutionAttribution(
                reasoningModel: "openai-dot",
                reasoningLocation: .remoteCloud,
                executionLocation: .remoteCloud,
                actualTools: ["dot.bridge"],
                verificationStatus: .implemented,
                observedAt: now
            )
            let final = try await replyCoordinator.finalizeReply(
                conversationID: succeededTask.conversationID,
                taskID: succeededTask.id,
                initiatingMessageID: succeededTask.initiatingMessageID,
                source: .dot,
                content: safeReplyContent,
                attribution: attr
            )
            guard final.wasNewlyCommitted else {
                return .lateAfterCancelOrFinalized
            }

            if var timing = latencyByTaskID[task.id] {
                timing.breakdown.finalReplyMs = Double(DispatchTime.now().uptimeNanoseconds - timing.submittedNs) / 1_000_000.0
                latencyByTaskID[task.id] = timing
            }

            let (notified, suppressed) = recordProactiveNotification(
                taskID: succeededTask.id,
                title: "Dot 任务已完成",
                fullBody: safeReplyContent,
                now: now
            )
            return .processed(notified: notified, suppressed: suppressed)

        case .cancel:
            guard let reqID = msg.requestID, var run = try await store.getExternalRun(byRemoteRequestID: reqID),
                  let task = try await store.getTask(id: run.taskID) else {
                let inserted = try await store.commitExternalInboxAtomically(inbox: inbox)
                return inserted ? .processed(notified: false, suppressed: false) : .duplicate
            }
            let event = TaskEventRecord(
                taskID: task.id,
                eventType: "dot_cancelled",
                state: .cancelled,
                message: "Dot cancelled request \(reqID)" + (msg.supersededBy.map { " superseded_by=\($0)" } ?? "")
            )
            let inserted = try await store.commitExternalInboxAtomically(inbox: inbox, taskEvent: event)
            guard inserted else { return .duplicate }

            run.deliveryStatus = DotDeliveryStatus.cancelled.rawValue
            run.replyStatus = DotReplyStatus.cancelled.rawValue
            run.updatedAt = now
            try await store.upsertExternalRun(run)

            if !task.state.isTerminal {
                if task.state == .waitingExternal || task.state == .running {
                    _ = try await scheduler.transition(taskID: task.id, to: .cancelling, errorReason: "dot_remote_cancelled")
                }
                let cancelled = try await scheduler.transition(taskID: task.id, to: .cancelled, errorReason: "dot_remote_cancelled")
                let attr = ExecutionAttribution(reasoningLocation: .remoteCloud, executionLocation: .localDevice, verificationStatus: .implemented)
                _ = try await replyCoordinator.finalizeReply(
                    conversationID: cancelled.conversationID,
                    taskID: cancelled.id,
                    initiatingMessageID: cancelled.initiatingMessageID,
                    source: .dot,
                    content: "远端 Dot 请求已取消（\(msg.text)）。",
                    attribution: attr
                )
            }
            return .processed(notified: false, suppressed: false)

        case .push:
            // Proactive Dot push message -> route to dedicated "Dot 主动通知" conversation atomically with Inbox dedup!
            let pushConvID = "conv-dot-push-\(channel)"
            if try await store.getConversation(id: pushConvID) == nil {
                try await store.upsertConversation(ConversationRecord(id: pushConvID, title: "Dot 主动通知"))
            }
            let safeBody = annotateUntrustedExternalProposals(in: msg.text)
            let pushMessage = MessageRecord(
                conversationID: pushConvID,
                source: .dot,
                content: safeBody,
                attribution: ExecutionAttribution(
                    reasoningModel: "openai-dot",
                    reasoningLocation: .remoteCloud,
                    executionLocation: .remoteCloud,
                    actualTools: ["dot.push"],
                    verificationStatus: .implemented,
                    observedAt: now
                ),
                isStreaming: false
            )
            let inserted = try await store.commitExternalInboxAtomically(inbox: inbox, pushMessage: pushMessage)
            guard inserted else { return .duplicate }

            await eventBus.publish(
                kind: .assistantFinalized,
                conversationID: pushConvID,
                messageID: pushMessage.id,
                message: pushMessage
            )
            let (notified, suppressed) = recordProactiveNotification(
                taskID: nil,
                title: "Dot 主动消息",
                fullBody: safeBody,
                now: now
            )
            return .processed(notified: notified, suppressed: suppressed)
        }
    }

    /// Reconciles active WaitingExternal Dot tasks directly via `GET /api/messages/{id}` (Spec §20.3, §20.5 step 9).
    private func reconcileWaitingExternalTasks(
        client: any DotsBridgeClientProtocol,
        apiKey: String,
        now: Date
    ) async -> Int {
        let waitingRuns = (try? await store.listWaitingExternalRuns(executor: .dot)) ?? []
        var reconciled = 0
        for var run in waitingRuns {
            guard let reqID = run.externalRequestID,
                  let status = try? await client.getMessage(requestID: reqID, apiKey: apiKey) else {
                continue
            }
            let delivery = status.parsedDeliveryStatus
            let reply = status.parsedReplyStatus
            if run.deliveryStatus != delivery.rawValue || run.replyStatus != reply.rawValue {
                run.deliveryStatus = delivery.rawValue
                run.replyStatus = reply.rawValue
                run.updatedAt = now
                try? await store.upsertExternalRun(run)
                reconciled += 1
            }

            // If remote explicitly reports delivery failed or reply expired, mark task Failed honestly
            if (delivery == .failed || reply == .expired),
               let task = try? await store.getTask(id: run.taskID), !task.state.isTerminal {
                let reason = delivery == .failed ? "dot_delivery_failed" : "dot_reply_expired"
                _ = try? await scheduler.transition(taskID: task.id, to: .failed, errorReason: reason)
                let attr = ExecutionAttribution(reasoningModel: "openai-dot", reasoningLocation: .remoteCloud, executionLocation: .remoteCloud, verificationStatus: .failed)
                _ = try? await replyCoordinator.finalizeReply(
                    conversationID: task.conversationID,
                    taskID: task.id,
                    initiatingMessageID: task.initiatingMessageID,
                    source: .localSystem,
                    content: "Dot 远程任务未能完成（delivery=\(delivery.rawValue), reply=\(reply.rawValue)\(status.error.map { ", error=\($0)" } ?? "")）。",
                    attribution: attr
                )
            }
        }
        return reconciled
    }

    /// Spec §11.6 Privilege Boundary: Dot replies are untrusted external proposals and can NEVER auto-trigger local device mutations.
    private func annotateUntrustedExternalProposals(in rawText: String) -> String {
        let redacted = SecretRedactor.redact(rawText)
        let actionHints = ["settings.set", "reminders.create", "calendar.event_create", "calendar.event_delete", "alarms.create", "shell.exec", "ACTION_PROPOSAL:"]
        let lower = redacted.lowercased()
        if actionHints.contains(where: { lower.contains($0.lowercased()) }) {
            return redacted + "\n\n> 🛡️ *安全隔离提示（Spec §11.6）：Dot 属于外部云端执行器，无权自动触发本机设备修改或写入；如需执行上述建议，请由你本人明确确认并经本机策略引擎复核。*"
        }
        return redacted
    }

    /// Spec §19.4 Quiet Hours & lock-screen privacy notification policy.
    private func recordProactiveNotification(taskID: String?, title: String, fullBody: String, now: Date) -> (notified: Bool, suppressed: Bool) {
        let quiet = quietHoursPolicy.isQuiet(at: now)
        let record = DotProactiveNotificationRecord(
            taskID: taskID,
            title: title,
            lockScreenSafeBody: "你的助手有一项任务已完成。",
            fullBody: fullBody,
            suppressedByQuietHours: quiet,
            createdAt: now
        )
        notificationLog.append(record)
        return (notified: !quiet, suppressed: quiet)
    }
}
