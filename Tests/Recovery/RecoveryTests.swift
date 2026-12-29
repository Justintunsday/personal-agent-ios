import Foundation
import XCTest
@testable import PersonalAgentContracts
@testable import PersonalAgentPlatform
@testable import PersonalAgentAdapters
@testable import PersonalAgentCore

private final class CountingFlashClient: FlashModelClientProtocol, @unchecked Sendable {
    let config = FlashProviderConfig(providerID: "deepseek", baseURL: "https://api.deepseek.com", modelID: "deepseek-chat")
    private let lock = NSLock()
    private var _calls = 0

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    private func incrementCalls() {
        lock.lock()
        _calls += 1
        lock.unlock()
    }

    func completeDecision(
        messages: [FlashMessage],
        userMessageID: String,
        apiKey: String,
        onAnswerDelta: (@Sendable (String) async -> Void)?
    ) async throws -> FlashCompletionResult {
        incrementCalls()
        return FlashCompletionResult(
            rawContent: "ANSWER: 已收到你的消息。",
            decision: StructuredDecision(kind: .answer, answerText: "已收到你的消息。"),
            modelID: config.modelID,
            providerID: config.providerID,
            firstTokenLatencyMs: 1.0,
            totalLatencyMs: 2.0,
            streamed: false
        )
    }
}

/// Reliability, Idempotency & Crash Recovery tests fulfilling Spec §27.2:
/// - 1,000 duplicate messages -> 0 duplicate writes, 0 duplicate final replies
/// - 1,000 duplicate external inbox events -> 0 duplicate records
/// - Daemon restart mid-write -> Running task transitions safely to Unknown (never re-executed)
/// - Late reply after CancelTask cannot overwrite cancelled final response
/// - RootHide randomized bootstrap change detection
final class RecoveryTests: XCTestCase {

    func test1000DuplicateMessagesProduceZeroDuplicateWritesOrReplies() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let eventBus = AgentEventBus()
        let health = RuntimeHealthChecker()
        let snap = health.captureSnapshot(daemonGenerationID: "gen_dedup", ipcTransport: "local", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snap)
        let policy = PolicyEngine(deviceID: "dev_r", daemonGenerationID: "gen_dedup", store: store)
        let flash = CountingFlashClient()

        try await store.saveProviderAuthorization(ProviderDataAuthorization(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            allowedCategories: [.ordinaryMessage, .minimalContext]
        ))

        let orchestrator = AgentOrchestrator(
            store: store,
            eventBus: eventBus,
            policyEngine: policy,
            capabilityRegistry: registry,
            scheduler: TaskScheduler(store: store, eventBus: eventBus),
            replyCoordinator: ReplyCoordinator(store: store, eventBus: eventBus),
            memoryService: MemoryService(store: store),
            brokerEngine: ExecutionBrokerEngine(
                policyEngine: policy,
                capabilityRegistry: registry,
                appleAdapter: AppleFrameworksAdapter(),
                controlAdapter: ControlAPIAdapter(iosctlPath: nil),
                store: store
            ),
            healthChecker: health,
            daemonGenerationID: "gen_dedup",
            flashClient: flash,
            flashAPIKeyProvider: { "test-key-123456" }
        )

        let convID = "conv-dedup-1000"
        let first = try await orchestrator.submitMessage(
            SubmitMessageRequest(conversationID: convID, clientMessageID: "dup-client-id-1", text: "测试去重消息")
        )
        XCTAssertFalse(first.deduplicated)
        XCTAssertNotNil(first.assistantMessage)

        for _ in 1..<1000 {
            let dup = try await orchestrator.submitMessage(
                SubmitMessageRequest(conversationID: convID, clientMessageID: "dup-client-id-1", text: "测试去重消息")
            )
            XCTAssertTrue(dup.deduplicated)
            XCTAssertEqual(dup.userMessage.id, first.userMessage.id)
            XCTAssertEqual(dup.assistantMessage?.id, first.assistantMessage?.id)
        }

        XCTAssertEqual(flash.callCount, 1, "Model must be called exactly once across 1000 duplicate submissions")
        let conv = try await orchestrator.getConversation(GetConversationRequest(conversationID: convID, limit: 200))
        XCTAssertEqual(conv.messages.count, 2, "Must have strictly 1 user message and 1 assistant reply")
    }

    func test1000DuplicateInboxEventsAndLateReplyAfterCancel() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let eventBus = AgentEventBus()
        let scheduler = TaskScheduler(store: store, eventBus: eventBus)
        let reply = ReplyCoordinator(store: store, eventBus: eventBus)

        // 1,000 duplicate external inbox records (Spec §16.3, §20.5)
        var insertedCount = 0
        for seq in 0..<1000 {
            let rec = InboxRecord(
                service: "dot",
                account: "default",
                channel: "main",
                externalMessageID: "ext-msg-42",
                sequence: seq,
                payloadJSON: "{\"text\":\"done\"}"
            )
            if try await store.recordInboxIfUnseen(rec) {
                insertedCount += 1
            }
        }
        XCTAssertEqual(insertedCount, 1, "Inbox deduplication must accept an external message exactly once")

        // Late reply after cancellation MUST NOT overwrite final response
        let conv = ConversationRecord(id: "conv-cancel", title: "Cancel Test")
        try await store.upsertConversation(conv)
        let uMsg = MessageRecord(id: "umsg-c", conversationID: conv.id, clientMessageID: "cm-c", source: .user, content: "长任务")
        _ = try await store.insertUserMessageIdempotent(uMsg)
        let task = try await scheduler.createTask(TaskRecord(
            id: "task-c",
            conversationID: conv.id,
            initiatingMessageID: uMsg.id,
            title: "长任务",
            goal: "长任务",
            state: .received,
            executor: .dot
        ))
        _ = try await scheduler.transition(taskID: task.id, to: .cancelled)
        let cancelFinal = try await reply.finalizeReply(
            conversationID: conv.id,
            taskID: task.id,
            initiatingMessageID: uMsg.id,
            source: .localSystem,
            content: "任务已取消。",
            attribution: ExecutionAttribution(verificationStatus: .implemented)
        )
        XCTAssertTrue(cancelFinal.wasNewlyCommitted)

        // Now a late Dot reply arrives -> MUST be ignored!
        let lateReply = try await reply.finalizeReply(
            conversationID: conv.id,
            taskID: task.id,
            initiatingMessageID: uMsg.id,
            source: .dot,
            content: "迟到的 Dot 覆盖结果",
            attribution: ExecutionAttribution(verificationStatus: .implemented)
        )
        XCTAssertFalse(lateReply.wasNewlyCommitted)
        XCTAssertEqual(lateReply.message.content, "任务已取消。")
    }

    func testDaemonRestartRecoveryMarksInterruptedWritesUnknownAndPreservesHistory() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-rec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dbPath = tmp.appendingPathComponent("state.sqlite").path

        // Session 1: Create conversation, message, and an in-flight Running write task, then simulate daemon crash/restart
        do {
            let store1 = try SQLiteStore(databasePath: dbPath)
            let bus1 = AgentEventBus()
            let sched1 = TaskScheduler(store: store1, eventBus: bus1)
            try await store1.upsertConversation(ConversationRecord(id: "conv-1", title: "重启恢复测试"))
            let uMsg = MessageRecord(id: "u1", conversationID: "conv-1", clientMessageID: "c1", source: .user, content: "把亮度调到35%")
            _ = try await store1.insertUserMessageIdempotent(uMsg)
            let t = try await sched1.createTask(TaskRecord(
                id: "task-inflight",
                conversationID: "conv-1",
                initiatingMessageID: "u1",
                title: "调整亮度",
                goal: "调整亮度",
                state: .received,
                executor: .executionBroker
            ))
            _ = try await sched1.transition(taskID: t.id, to: .planning)
            _ = try await sched1.transition(taskID: t.id, to: .queued)
            _ = try await sched1.transition(taskID: t.id, to: .running)
            await store1.close()
        }

        // Session 2: Daemon restarts -> SQLite WAL reopens, history intact, in-flight Running task becomes Unknown!
        let store2 = try SQLiteStore(databasePath: dbPath)
        let bus2 = AgentEventBus()
        let sched2 = TaskScheduler(store: store2, eventBus: bus2)
        let recovered = try await sched2.recoverInterruptedTasksOnStartup()

        XCTAssertEqual(recovered.count, 1)
        XCTAssertEqual(recovered[0].id, "task-inflight")
        XCTAssertEqual(recovered[0].state, .unknown)
        XCTAssertEqual(recovered[0].errorReason, "interrupted_during_daemon_restart")

        let restoredMsgs = try await store2.listMessages(conversationID: "conv-1")
        XCTAssertEqual(restoredMsgs.count, 1)
        XCTAssertEqual(restoredMsgs[0].content, "把亮度调到35%")

        // RootHide randomized bootstrap change tracker (Spec §7.2)
        let tracker = RootHideEnvironmentTracker(stateDirectory: tmp)
        let firstRun = tracker.recordAndDetectChange(currentRoot: "/var/containers/Bundle/Application/.jbroot-aaaa1111")
        XCTAssertFalse(firstRun.environmentChanged)
        let afterRejailbreak = tracker.recordAndDetectChange(currentRoot: "/var/containers/Bundle/Application/.jbroot-bbbb2222")
        XCTAssertTrue(afterRejailbreak.environmentChanged)
        XCTAssertTrue(afterRejailbreak.requiresTaskReconciliation)
    }
}
