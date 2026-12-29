import Foundation
import XCTest
@testable import PersonalAgentContracts
@testable import PersonalAgentPlatform
@testable import PersonalAgentAdapters
@testable import PersonalAgentCore

/// Phase 6 Accelerated Reliability, Endurance & Recovery Test Suite (Spec §27.2 & Phase 6 offline prep).
/// Covers:
/// 1. Post-approval parameter mutation tampering -> HMAC SingleUsePermit parameter-hash mismatch rejection
/// 2. Expired ApprovalRequestRecord rejection (0 broker side effects)
/// 3. Immediate enforcement after ProviderDataAuthorization & PreAuthorizationRule revocation
/// 4. Out-of-order external Inbox events + simulated Respring/bootstrap-change detection
/// 5. Accelerated 200-cycle endurance run (conversations, messages, FTS5 memory CRUD, SQLite WAL reopen,
///    zero duplicate replies, zero idle heavy processes, bounded resident memory delta)
final class Phase6ReliabilityAndStabilityTests: XCTestCase {

    // MARK: - 1. Post-Approval Parameter Mutation & Approval Expiry (Spec §27.2)

    func testPostApprovalParameterMutationAndApprovalExpiryProduceZeroSideEffects() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let bus = AgentEventBus()
        let health = RuntimeHealthChecker()
        let snap = health.captureSnapshot(daemonGenerationID: "gen_p6_rel", ipcTransport: "local", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snap)
        if var cap = await registry.lookup(operation: "settings.set", subSetting: "brightness") {
            cap.flags.available = true
            cap.flags.unsupported = false
            cap.flags.authorized = true
            cap.flags.deviceVerified = true
            await registry.upsert(cap)
        }

        let policy = PolicyEngine(deviceID: "dev_p6", daemonGenerationID: "gen_p6_rel", store: store)
        let broker = ExecutionBrokerEngine(
            policyEngine: policy,
            capabilityRegistry: registry,
            appleAdapter: AppleFrameworksAdapter(),
            controlAdapter: ControlAPIAdapter(iosctlPath: nil),
            store: store
        )

        // A. Persist a real approved ApprovalRequestRecord for brightness=0.40, then test BOTH tampering layers:
        //    Layer 1: Mutating parameters at PolicyEngine re-evaluation with the same approvalID -> approval_mismatch_or_expired
        //    Layer 2: Minting a valid SingleUsePermit for brightness=0.40, then tampering parameters to 0.95 before broker execution -> permit_params_mutated
        let approvedParams: [String: JSONValue] = ["setting": .string("brightness"), "value": .number(0.4)]
        let approvedCanonicalJSON = try JSONValue.object(approvedParams).canonicalJSONString()

        try await store.upsertConversation(ConversationRecord(id: "conv-tamper", title: "Tamper Test"))
        try await store.upsertMessage(MessageRecord(id: "m-p6-1", conversationID: "conv-tamper", clientMessageID: "c-tamper-1", source: .user, content: "调亮度到 40%"))
        try await store.upsertTask(TaskRecord(
            id: "t-p6-tamper",
            conversationID: "conv-tamper",
            initiatingMessageID: "m-p6-1",
            idempotencyKey: "idem-tamper-1",
            title: "调亮度到 40%",
            goal: "调亮度到 40%",
            state: .awaitingApproval,
            executor: .executionBroker
        ))
        let validApproval = ApprovalRequestRecord(
            id: "appr-valid-1",
            taskID: "t-p6-tamper",
            conversationID: "conv-tamper",
            operation: "settings.set",
            targetResource: "settings.brightness",
            normalizedParamsJSON: approvedCanonicalJSON,
            riskLevel: .p1Reversible,
            title: "调整屏幕亮度至 40%",
            impactDescription: "将本机屏幕亮度调整为 40%",
            expiresAt: Date().addingTimeInterval(300),
            status: .approved
        )
        try await store.upsertApproval(validApproval)

        let approvedCap = await registry.lookup(operation: "settings.set", subSetting: "brightness")

        // Layer 1 check: PolicyEngine rejects mutated parameters against the approved record
        let mutatedProposal = ActionProposal(
            messageID: "m-p6-1",
            intent: "dim screen",
            targetCapability: "settings.set",
            parameters: ["setting": .string("brightness"), "value": .number(0.95)]
        )
        let policyTamperDecision = await policy.evaluateActionProposal(
            proposal: mutatedProposal,
            taskID: "t-p6-tamper",
            capability: approvedCap,
            explicitUserApprovalID: validApproval.id
        )
        if case .deny(_, let code, _) = policyTamperDecision {
            XCTAssertEqual(code, "approval_mismatch_or_expired")
        } else {
            XCTFail("PolicyEngine MUST deny mutated parameters against existing approval, got \(policyTamperDecision)")
        }

        // Layer 2 check: Valid approved parameters mint a SingleUsePermit, then mutating parameters before broker execution MUST fail
        let approvedProposal = ActionProposal(
            messageID: "m-p6-1",
            intent: "dim screen",
            targetCapability: "settings.set",
            parameters: approvedParams
        )
        let decision = await policy.evaluateActionProposal(
            proposal: approvedProposal,
            taskID: "t-p6-tamper",
            capability: approvedCap,
            explicitUserApprovalID: validApproval.id
        )
        guard case .allow(_, let permit, _, _) = decision else {
            XCTFail("Expected allow with valid persisted approval, got \(decision)")
            return
        }

        let tamperedBrokerReq = BrokerExecuteRequest(
            requestID: "req-tamper-1",
            taskID: "t-p6-tamper",
            operation: "settings.set",
            parameters: ["setting": .string("brightness"), "value": .number(0.95)], // MUTATED after permit mint!
            permit: permit
        )
        let tamperedReceipt = await broker.execute(tamperedBrokerReq)
        XCTAssertEqual(tamperedReceipt.status, .error)
        XCTAssertTrue(tamperedReceipt.reason?.contains("permit_params_mutated") == true,
                      "Expected permit_params_mutated rejection, got \(String(describing: tamperedReceipt.reason))")

        // B. Expired ApprovalRequestRecord MUST be rejected cleanly by orchestrator.approveAction
        let orchestrator = AgentOrchestrator(
            store: store,
            eventBus: bus,
            policyEngine: policy,
            capabilityRegistry: registry,
            scheduler: TaskScheduler(store: store, eventBus: bus),
            replyCoordinator: ReplyCoordinator(store: store, eventBus: bus),
            memoryService: MemoryService(store: store),
            brokerEngine: broker,
            healthChecker: health,
            daemonGenerationID: "gen_p6_rel"
        )

        try await store.upsertConversation(ConversationRecord(id: "conv-exp", title: "Expiry Test"))
        try await store.upsertMessage(MessageRecord(id: "msg-exp", conversationID: "conv-exp", clientMessageID: "c-exp", source: .user, content: "调亮度"))
        try await store.upsertTask(TaskRecord(
            id: "task-exp",
            conversationID: "conv-exp",
            initiatingMessageID: "msg-exp",
            idempotencyKey: "idem-exp",
            title: "调亮度",
            goal: "调亮度",
            state: .awaitingApproval,
            executor: .executionBroker
        ))
        let expiredApproval = ApprovalRequestRecord(
            id: "appr-expired-1",
            taskID: "task-exp",
            conversationID: "conv-exp",
            operation: "settings.set",
            targetResource: "settings.brightness",
            normalizedParamsJSON: "{\"setting\":\"brightness\",\"value\":0.3}",
            riskLevel: .p1Reversible,
            title: "调整亮度到 30%",
            impactDescription: "临时调整亮度",
            expiresAt: Date().addingTimeInterval(-60) // already expired!
        )
        try await store.upsertApproval(expiredApproval)

        do {
            _ = try await orchestrator.approveAction(ApprovalDecisionRequest(approvalID: expiredApproval.id))
            XCTFail("Expired approval MUST throw approval_expired")
        } catch let err as IPCErrorPayload {
            XCTAssertEqual(err.code, "approval_expired")
        }
        let updatedApproval = try await store.getApproval(id: expiredApproval.id)
        XCTAssertEqual(updatedApproval?.status, .expired)
        let expReceipts = try await store.listReceipts(taskID: "task-exp")
        XCTAssertTrue(expReceipts.isEmpty)
    }

    // MARK: - 2. Mid-Task Authorization Revocation & Out-of-Order External Inbox Events (Spec §27.2, §27.3)

    func testAuthorizationRevocationImmediateEffectAndOutOfOrderInboxDedup() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let bus = AgentEventBus()
        let policy = PolicyEngine(deviceID: "dev_rev", daemonGenerationID: "gen_rev", store: store)

        // A. Provider grant active -> allowed; immediately revoked -> denied!
        let grant = ProviderDataAuthorization(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            allowedCategories: [.ordinaryMessage, .minimalContext, .screenshots]
        )
        try await store.saveProviderAuthorization(grant)
        let beforeRevoke = await policy.evaluateOutboundSharing(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            requestedCategories: [.ordinaryMessage, .screenshots],
            rawUserMessage: "普通查询",
            localOnlyRequested: false
        )
        XCTAssertEqual(beforeRevoke, .allowed)

        let revoked = try await store.revokeProviderAuthorization(id: grant.id)
        XCTAssertTrue(revoked)
        let afterRevoke = await policy.evaluateOutboundSharing(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            requestedCategories: [.ordinaryMessage],
            rawUserMessage: "普通查询",
            localOnlyRequested: false
        )
        if case .denied(let code, _) = afterRevoke {
            XCTAssertEqual(code, "provider_not_authorized")
        } else {
            XCTFail("Revoked provider authorization MUST block outbound sharing immediately")
        }

        // B. Out-of-order external inbox arrival (seq 5 arrives before seq 3, then both replay)
        try await store.upsertConversation(ConversationRecord(id: "conv-ooo", title: "Out of order"))
        try await store.upsertMessage(MessageRecord(id: "msg-ooo", conversationID: "conv-ooo", clientMessageID: "c-ooo", source: .user, content: "长任务"))
        try await store.upsertTask(TaskRecord(
            id: "task-ooo",
            conversationID: "conv-ooo",
            initiatingMessageID: "msg-ooo",
            idempotencyKey: "idem-ooo",
            title: "长任务",
            goal: "长任务",
            state: .waitingExternal,
            executor: .dot
        ))

        let inboxSeq5 = InboxRecord(service: "dot", account: "default", channel: "main", externalMessageID: "ext-msg-5", sequence: 5, payloadJSON: "{\"kind\":\"reply\"}")
        let inboxSeq3 = InboxRecord(service: "dot", account: "default", channel: "main", externalMessageID: "ext-msg-3", sequence: 3, payloadJSON: "{\"kind\":\"progress\"}")

        let inserted5First = try await store.commitExternalInboxAtomically(inbox: inboxSeq5, taskEvent: TaskEventRecord(taskID: "task-ooo", eventType: "dot_reply", state: .succeeded, message: "seq5"))
        let inserted3Late = try await store.commitExternalInboxAtomically(inbox: inboxSeq3, taskEvent: TaskEventRecord(taskID: "task-ooo", eventType: "dot_progress", state: .waitingExternal, message: "seq3"))
        let replay5 = try await store.commitExternalInboxAtomically(inbox: inboxSeq5)
        let replay3 = try await store.commitExternalInboxAtomically(inbox: inboxSeq3)

        XCTAssertTrue(inserted5First)
        XCTAssertTrue(inserted3Late)
        XCTAssertFalse(replay5, "Replayed seq5 MUST be deduplicated")
        XCTAssertFalse(replay3, "Replayed seq3 MUST be deduplicated")

        // Cursor persistence uses monotonic MAX so saving an older sequence never regresses cursor
        try await store.saveDotConsumerCursor(consumerID: "ios-agentd", channel: "main", sequence: 5)
        try await store.saveDotConsumerCursor(consumerID: "ios-agentd", channel: "main", sequence: 3)
        let cursor = try await store.getDotConsumerCursor(consumerID: "ios-agentd", channel: "main")
        XCTAssertEqual(cursor, 5, "Consumer cursor must remain monotonic even under out-of-order updates")

        // C. Simulated Respring / vPhone snapshot rollback / RootHide bootstrap prefix change detection
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-p6-respring-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let tracker = RootHideEnvironmentTracker(stateDirectory: tmp)
        let r1 = tracker.recordAndDetectChange(currentRoot: "/var/containers/Bundle/Application/.jbroot-AAA111")
        let r2 = tracker.recordAndDetectChange(currentRoot: "/var/containers/Bundle/Application/.jbroot-AAA111")
        let r3 = tracker.recordAndDetectChange(currentRoot: "/var/containers/Bundle/Application/.jbroot-BBB222")
        XCTAssertFalse(r1.environmentChanged)
        XCTAssertFalse(r2.environmentChanged)
        XCTAssertTrue(r3.environmentChanged, "Bootstrap path rotation after respring/rejailbreak MUST be detected")
        XCTAssertTrue(r3.requiresTaskReconciliation)
        _ = bus
    }

    // MARK: - 3. Accelerated 200-Cycle Endurance & Restart Stress Regression (Phase 6 Offline Prep)

    func testAccelerated200CycleEnduranceWithPeriodicDaemonRestartsAndBoundedMemory() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-p6-endurance-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let dbPath = tmp.appendingPathComponent("endurance.sqlite").path
        let rssStart = RuntimeHealthChecker.currentResidentMemoryBytes() ?? 0
        var totalTasksVerified = 0

        // Simulate 4 daemon restarts x 50 cycles = 200 continuous end-to-end cycles
        for boot in 0..<4 {
            let store = try SQLiteStore(databasePath: dbPath)
            let bus = AgentEventBus()
            let health = RuntimeHealthChecker()
            let genID = "gen_endurance_\(boot)"
            let snap = health.captureSnapshot(daemonGenerationID: genID, ipcTransport: "local", ipcHealthy: true)
            let registry = CapabilityRegistry(environment: snap)
            let policy = PolicyEngine(deviceID: "dev_endurance", daemonGenerationID: genID, store: store)
            let broker = ExecutionBrokerEngine(
                policyEngine: policy,
                capabilityRegistry: registry,
                appleAdapter: AppleFrameworksAdapter(),
                controlAdapter: ControlAPIAdapter(iosctlPath: nil),
                store: store
            )
            let orchestrator = AgentOrchestrator(
                store: store,
                eventBus: bus,
                policyEngine: policy,
                capabilityRegistry: registry,
                scheduler: TaskScheduler(store: store, eventBus: bus),
                replyCoordinator: ReplyCoordinator(store: store, eventBus: bus),
                memoryService: MemoryService(store: store),
                brokerEngine: broker,
                healthChecker: health,
                daemonGenerationID: genID,
                flashClient: nil
            )

            let convID = "conv-endurance-\(boot)"
            for i in 0..<50 {
                // Offline deterministic device.info check via SystemEntryGateway + duplicate submission check
                let clientKey = "endurance-\(boot)-\(i)"
                let resp1 = try await orchestrator.submitMessage(SubmitMessageRequest(
                    conversationID: convID,
                    clientMessageID: clientKey,
                    text: "查看设备信息",
                    preferences: MessageRoutingPreferences(localOnly: true)
                ))
                let resp2 = try await orchestrator.submitMessage(SubmitMessageRequest(
                    conversationID: convID,
                    clientMessageID: clientKey, // duplicate!
                    text: "查看设备信息",
                    preferences: MessageRoutingPreferences(localOnly: true)
                ))
                XCTAssertEqual(resp1.task?.state, .succeeded)
                XCTAssertTrue(resp2.deduplicated)
                XCTAssertEqual(resp1.assistantMessage?.id, resp2.assistantMessage?.id, "Zero duplicate final replies allowed under endurance load")
                totalTasksVerified += 1

                // Periodic FTS5 memory write + search + delete churn
                if i % 10 == 0 {
                    let mem = try await orchestrator.updateMemory(UpdateMemoryRequest(
                        tier: .longTerm,
                        content: "耐力测试记忆条目 endurance_item_\(boot)_\(i)",
                        allowedModelScopes: ["local"]
                    ))
                    let found = try await orchestrator.getMemory(GetMemoryRequest(query: "endurance_item_\(boot)_\(i)"))
                    XCTAssertEqual(found.items.count, 1)
                    let del = try await orchestrator.deleteMemory(DeleteMemoryRequest(id: mem.id))
                    XCTAssertTrue(del.deleted)
                }
            }

            let diag = await orchestrator.getDiagnostics()
            XCTAssertEqual(diag.sqliteJournalMode.lowercased(), "wal")
            XCTAssertEqual(diag.openCodeRunningProcesses, 0)
            XCTAssertEqual(diag.codexRunningProcesses, 0)
            let msgs = try await store.listMessages(conversationID: convID, limit: 200)
            XCTAssertEqual(msgs.count, 100, "50 user + 50 unique assistant messages per boot (0 duplicates)")
        }

        XCTAssertEqual(totalTasksVerified, 200)
        let rssEnd = RuntimeHealthChecker.currentResidentMemoryBytes() ?? rssStart
        let deltaMB = Double(Int64(rssEnd) - Int64(rssStart)) / (1024.0 * 1024.0)
        print(String(format: "HOST_ENDURANCE (200 cycles, 4 daemon restarts, non-iOS): rss_start=%.2fMB rss_end=%.2fMB delta=%.2fMB",
                     Double(rssStart) / (1024 * 1024),
                     Double(rssEnd) / (1024 * 1024),
                     deltaMB))
        // Sanity cap against runaway memory leak on host (< 128 MB growth across 200 cycles)
        XCTAssertLessThan(deltaMB, 128.0)
    }
}
