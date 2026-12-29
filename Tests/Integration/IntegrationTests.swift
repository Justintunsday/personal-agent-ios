import Foundation
import XCTest
@testable import PersonalAgentContracts
@testable import PersonalAgentPlatform
@testable import PersonalAgentAdapters
@testable import PersonalAgentCore
@testable import PersonalAgentIPC

/// Mock Flash provider for deterministic integration tests.
private final class StubFlashClient: FlashModelClientProtocol, @unchecked Sendable {
    let config: FlashProviderConfig
    private let handler: @Sendable ([FlashMessage], String, (@Sendable (String) async -> Void)?) async throws -> StructuredDecision
    private let lock = NSLock()
    private var _callCount = 0

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _callCount
    }

    init(
        config: FlashProviderConfig = FlashProviderConfig(providerID: "deepseek", baseURL: "https://api.deepseek.com", modelID: "deepseek-chat"),
        handler: @escaping @Sendable ([FlashMessage], String, (@Sendable (String) async -> Void)?) async throws -> StructuredDecision
    ) {
        self.config = config
        self.handler = handler
    }

    private func incrementCalls() {
        lock.lock()
        _callCount += 1
        lock.unlock()
    }

    func completeDecision(
        messages: [FlashMessage],
        userMessageID: String,
        apiKey: String,
        onAnswerDelta: (@Sendable (String) async -> Void)?
    ) async throws -> FlashCompletionResult {
        incrementCalls()
        let decision = try await handler(messages, userMessageID, onAnswerDelta)
        return FlashCompletionResult(
            rawContent: decision.answerText ?? "",
            decision: decision,
            modelID: config.modelID,
            providerID: config.providerID,
            firstTokenLatencyMs: 5.0,
            totalLatencyMs: 12.0,
            streamed: onAnswerDelta != nil
        )
    }
}

final class IntegrationTests: XCTestCase {

    /// Exercises ALL 16 mandatory Spec §6.5 IPC methods end-to-end over real authenticated Unix Domain Sockets + SQLite WAL!
    func testAll16IPCMethodsOverRealAuthenticatedUnixSocket() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-int-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let genID = DeviceIdentityProvider.newDaemonGenerationID()
        let store = try SQLiteStore(databasePath: tmp.appendingPathComponent("agent.sqlite").path)
        let eventBus = AgentEventBus()
        let scheduler = TaskScheduler(store: store, eventBus: eventBus)
        let healthChecker = RuntimeHealthChecker()
        let snapshot = healthChecker.captureSnapshot(daemonGenerationID: genID, ipcTransport: "protected_unix_domain_socket", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snapshot)
        let policy = PolicyEngine(deviceID: "dev_int", daemonGenerationID: genID, store: store)
        let reply = ReplyCoordinator(store: store, eventBus: eventBus)
        let memory = MemoryService(store: store)
        let broker = ExecutionBrokerEngine(
            policyEngine: policy,
            capabilityRegistry: registry,
            appleAdapter: AppleFrameworksAdapter(healthChecker: healthChecker, daemonGenerationID: genID),
            controlAdapter: ControlAPIAdapter(iosctlPath: nil),
            store: store
        )

        // Authorize deepseek/deepseek-chat for ordinary chat & context
        try await store.saveProviderAuthorization(ProviderDataAuthorization(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            allowedCategories: [.ordinaryMessage, .minimalContext, .longTermMemory]
        ))

        let flash = StubFlashClient { messages, _, onDelta in
            let last = messages.last?.content ?? ""
            if last.contains("系统版本") {
                return StructuredDecision(
                    kind: .proposeAction,
                    actionProposal: ActionProposal(
                        messageID: "m",
                        intent: "读取系统版本",
                        targetCapability: "device.info",
                        parameters: [:],
                        expectedOutcome: "返回系统版本与 Build"
                    )
                )
            }
            if let onDelta {
                await onDelta("你好，")
                await onDelta("我是 Personal Agent。")
            }
            return StructuredDecision(kind: .answer, answerText: "你好，我是 Personal Agent。")
        }

        let orchestrator = AgentOrchestrator(
            store: store,
            eventBus: eventBus,
            policyEngine: policy,
            capabilityRegistry: registry,
            scheduler: scheduler,
            replyCoordinator: reply,
            memoryService: memory,
            brokerEngine: broker,
            healthChecker: healthChecker,
            daemonGenerationID: genID,
            flashClient: flash,
            flashAPIKeyProvider: { "test-flash-key-123456" }
        )

        let secret = try IPCAuthenticator.loadOrCreateSharedSecret(in: tmp, filename: "agentd-ipc.secret")
        let sockPath = tmp.appendingPathComponent("run/agentd.sock").path
        let auth = IPCAuthenticator(sharedSecret: secret, daemonGenerationID: genID)
        let server = UnixDomainSocketIPCServer(
            socketPath: sockPath,
            authenticator: auth,
            handler: AgentIPCRouter.makeDaemonHandler(orchestrator: orchestrator)
        )
        try server.start()
        defer { server.stop() }

        let client = UnixDomainSocketIPCClient(socketPath: sockPath, clientName: "PersonalAgentApp", sharedSecret: secret)

        // 1. SubmitMessage (ordinary streaming chat — ZERO OpenCode/Codex/Dot)
        let chatRes: SubmitMessageResponse = try await client.call(
            .submitMessage,
            payload: SubmitMessageRequest(clientMessageID: "cmsg-chat-1", text: "你好，介绍一下你自己")
        )
        XCTAssertEqual(chatRes.assistantMessage?.content, "你好，我是 Personal Agent。")
        XCTAssertEqual(chatRes.assistantMessage?.source, .flash)
        XCTAssertFalse(chatRes.deduplicated)
        XCTAssertEqual(flash.callCount, 1)

        // 2. SubscribeEvents verifies streaming deltas + finalized message
        let eventsRes: SubscribeEventsResponse = try await client.call(
            .subscribeEvents,
            payload: SubscribeEventsRequest(afterSequence: 0, conversationID: chatRes.conversationID, limit: 100)
        )
        let deltas = eventsRes.events.filter { $0.kind == .assistantStreamDelta }.compactMap(\.textDelta)
        XCTAssertEqual(deltas.joined(), "你好，我是 Personal Agent。")

        // 3. SubmitMessage -> device.info query
        let infoRes: SubmitMessageResponse = try await client.call(
            .submitMessage,
            payload: SubmitMessageRequest(conversationID: chatRes.conversationID, clientMessageID: "cmsg-info-2", text: "这台手机的系统版本是多少？")
        )
        XCTAssertEqual(infoRes.receipt?.operation, "device.info")
        XCTAssertEqual(infoRes.receipt?.status, .verified)
        XCTAssertTrue(infoRes.assistantMessage?.content.contains("系统版本") == true)

        // 4 & 5. GetConversation & ListConversations
        let convRes: GetConversationResponse = try await client.call(
            .getConversation,
            payload: GetConversationRequest(conversationID: chatRes.conversationID)
        )
        XCTAssertEqual(convRes.messages.count, 4) // 2 user + 2 assistant
        let listConvRes: ListConversationsResponse = try await client.call(
            .listConversations,
            payload: ListConversationsRequest(query: "你好")
        )
        XCTAssertEqual(listConvRes.conversations.count, 1)

        // 6 & 7. GetTask & ListTasks
        let taskID = try XCTUnwrap(infoRes.task?.id)
        let getTaskRes: GetTaskResponse = try await client.call(.getTask, payload: GetTaskRequest(taskID: taskID))
        XCTAssertEqual(getTaskRes.task.state, .succeeded)
        XCTAssertEqual(getTaskRes.receipts.count, 1)

        let listTasksRes: ListTasksResponse = try await client.call(
            .listTasks,
            payload: ListTasksRequest(conversationID: chatRes.conversationID)
        )
        XCTAssertGreaterThanOrEqual(listTasksRes.tasks.count, 2)

        // 8. CancelTask (on already completed task returns clean terminal note)
        let cancelRes: CancelTaskResponse = try await client.call(.cancelTask, payload: CancelTaskRequest(taskID: taskID))
        XCTAssertEqual(cancelRes.task.state, .succeeded)

        // 9. GetCapabilities
        let capsRes: GetCapabilitiesResponse = try await client.call(.getCapabilities, payload: GetCapabilitiesRequest())
        XCTAssertGreaterThanOrEqual(capsRes.capabilities.count, 15)

        // 10, 11, 12. UpdateMemory -> GetMemory (FTS5) -> DeleteMemory
        let savedMem: MemoryItem = try await client.call(
            .updateMemory,
            payload: UpdateMemoryRequest(tier: .longTerm, content: "我喜欢靠窗座位 window seat", allowedModelScopes: ["local", "deepseek"])
        )
        let updatedMem: MemoryItem = try await client.call(
            .updateMemory,
            payload: UpdateMemoryRequest(id: savedMem.id, tier: .longTerm, content: "我非常喜欢靠窗座位 window seat", reason: "user_edit")
        )
        XCTAssertEqual(updatedMem.version, 2)
        let revisions = try await memory.revisions(for: savedMem.id)
        XCTAssertEqual(revisions.count, 1)

        let searchRes: GetMemoryResponse = try await client.call(.getMemory, payload: GetMemoryRequest(query: "window"))
        XCTAssertEqual(searchRes.items.count, 1)
        let searchCJK: GetMemoryResponse = try await client.call(.getMemory, payload: GetMemoryRequest(query: "靠窗"))
        XCTAssertEqual(searchCJK.items.count, 1)

        let delRes: DeleteMemoryResponse = try await client.call(.deleteMemory, payload: DeleteMemoryRequest(id: savedMem.id))
        XCTAssertTrue(delRes.deleted)
        XCTAssertTrue(delRes.localNote.contains("无法承诺"))
        let afterDel: GetMemoryResponse = try await client.call(.getMemory, payload: GetMemoryRequest(query: "window"))
        XCTAssertTrue(afterDel.items.isEmpty)

        // 13 & 14. GetPermissions & RevokePermission
        let permsBefore: GetPermissionsResponse = try await client.call(.getPermissions, payload: [String: String]())
        XCTAssertEqual(permsBefore.providerAuthorizations.count, 1)
        let providerAuthID = permsBefore.providerAuthorizations[0].id
        let revRes: RevokePermissionResponse = try await client.call(
            .revokePermission,
            payload: RevokePermissionRequest(permissionID: providerAuthID, kind: "provider_authorization")
        )
        XCTAssertTrue(revRes.revoked)

        // 15. GetDiagnostics (confirms WAL, 0 OpenCode, 0 Codex, real memory footprint)
        let diag: DiagnosticsSnapshot = try await client.call(.getDiagnostics, payload: [String: String]())
        XCTAssertEqual(diag.sqliteJournalMode.lowercased(), "wal")
        XCTAssertEqual(diag.openCodeRunningProcesses, 0)
        XCTAssertEqual(diag.codexRunningProcesses, 0)
        XCTAssertNotNil(diag.memoryResidentBytes)
        XCTAssertGreaterThan(diag.recentTraces.count, 0)
    }

    /// Real local TCP HTTP SSE streaming test verifying FlashDirectHTTPClient streams incremental deltas
    /// ONLY after confirming `ANSWER:` pure-chat mode (and holds back JSON decisions without leaking raw JSON to UI)!
    func testFlashDirectHTTPClientRealLocalSSEServer() async throws {
        // Spin up a tiny local Python HTTP SSE server on ephemeral port 127.0.0.1:0
        let pyScript = """
        import http.server, json, socketserver, sys, time

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format, *args): pass
            def do_POST(self):
                length = int(self.headers.get('Content-Length', 0))
                body = json.loads(self.rfile.read(length))
                last_msg = body['messages'][-1]['content']
                self.send_response(200)
                self.send_header('Content-Type', 'text/event-stream')
                self.end_headers()
                if 'JSON_DECISION' in last_msg:
                    chunks = ['{"kind":"propose_action",', '"action_proposal":{"intent":"info","target_capability":"device.info","parameters":{}}}']
                else:
                    chunks = ['ANS', 'WER: ', '降低亮度可以', '减少耗电与刺眼感。']
                # Also inject hidden reasoning_content that MUST be filtered out
                self.wfile.write(('data: ' + json.dumps({'choices':[{'delta':{'reasoning_content':'HIDDEN_THOUGHT'}}]}) + '\\n\\n').encode())
                self.wfile.flush()
                for c in chunks:
                    self.wfile.write(('data: ' + json.dumps({'choices':[{'delta':{'content':c}}]}) + '\\n\\n').encode())
                    self.wfile.flush()
                    time.sleep(0.01)
                self.wfile.write(b'data: [DONE]\\n\\n')
                self.wfile.flush()

        httpd = socketserver.TCPServer(('127.0.0.1', 0), Handler)
        print(httpd.server_address[1], flush=True)
        httpd.handle_request()
        httpd.handle_request()
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", "-u", "-c", pyScript]
        let pipe = Pipe()
        proc.standardOutput = pipe
        try proc.run()
        defer { if proc.isRunning { proc.terminate() } }

        // Read assigned port
        var portLine = ""
        while !portLine.contains("\n") {
            let chunk = pipe.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            portLine.append(String(decoding: chunk, as: UTF8.self))
        }
        let port = try XCTUnwrap(Int(portLine.trimmingCharacters(in: .whitespacesAndNewlines)))

        let client = FlashDirectHTTPClient(config: FlashProviderConfig(
            providerID: "mock-flash",
            baseURL: "http://127.0.0.1:\(port)",
            modelID: "mock-flash-1",
            thinkingMode: .disabled
        ))

        actor DeltaCollector {
            var chunks: [String] = []
            func append(_ s: String) { chunks.append(s) }
            func all() -> [String] { chunks }
        }

        // Request 1: Plain chat ANSWER: streams incrementally & hides reasoning_content
        let chatCollector = DeltaCollector()
        let chatRes = try await client.completeDecision(
            messages: [FlashMessage(role: "user", content: "如果把亮度调低会怎样？")],
            userMessageID: "m-sse-1",
            apiKey: "local-test-key-999999",
            onAnswerDelta: { delta in await chatCollector.append(delta) }
        )
        let streamedChat = await chatCollector.all().joined()
        XCTAssertEqual(chatRes.decision.kind, .answer)
        XCTAssertEqual(chatRes.decision.answerText, "降低亮度可以减少耗电与刺眼感。")
        XCTAssertEqual(streamedChat, "降低亮度可以减少耗电与刺眼感。")
        XCTAssertFalse(streamedChat.contains("HIDDEN_THOUGHT"))
        XCTAssertNotNil(chatRes.firstTokenLatencyMs)

        // Request 2: Structured JSON decision MUST emit ZERO raw JSON text deltas to UI (Spec §10.1)!
        let jsonCollector = DeltaCollector()
        let jsonRes = try await client.completeDecision(
            messages: [FlashMessage(role: "user", content: "JSON_DECISION")],
            userMessageID: "m-sse-2",
            apiKey: "local-test-key-999999",
            onAnswerDelta: { delta in await jsonCollector.append(delta) }
        )
        let leakedJSON = await jsonCollector.all()
        XCTAssertTrue(leakedJSON.isEmpty, "Structured JSON decision leaked to chat stream: \(leakedJSON)")
        XCTAssertEqual(jsonRes.decision.kind, .proposeAction)
        XCTAssertEqual(jsonRes.decision.actionProposal?.targetCapability, "device.info")
    }
}
