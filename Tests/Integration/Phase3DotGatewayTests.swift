import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import PersonalAgentContracts
@testable import PersonalAgentPlatform
@testable import PersonalAgentAdapters
@testable import PersonalAgentCore
@testable import PersonalAgentIPC

/// Thread-safe mock Flash client verifying concurrent ordinary Flash chat stays unblocked while Dot waits.
private final class Phase3MockFlashClient: FlashModelClientProtocol, @unchecked Sendable {
    let config = FlashProviderConfig(providerID: "deepseek", baseURL: "https://api.deepseek.com", modelID: "deepseek-chat")
    private let lock = NSLock()
    private var _callCount = 0

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _callCount
    }

    private func incrementCount() {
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
        incrementCount()

        let text = "普通 Flash 对话立即响应（未被 Dot 长任务阻塞）。"
        if let onAnswerDelta {
            await onAnswerDelta(text)
        }
        return FlashCompletionResult(
            rawContent: text,
            decision: StructuredDecision(kind: .answer, answerText: text),
            modelID: config.modelID,
            providerID: config.providerID,
            firstTokenLatencyMs: 2.0,
            totalLatencyMs: 5.0,
            streamed: true
        )
    }
}

/// Real local HTTP Mock `dots-bridge` process speaking all 8 Spec §20.1 routes on `127.0.0.1:0`.
private final class LocalMockDotsBridgeServer {
    let process: Process
    let baseURL: String
    let apiKey: String
    private let scriptURL: URL

    init(tempDir: URL, apiKey: String = "mock-dots-bridge-secret-key") throws {
        self.apiKey = apiKey
        self.scriptURL = tempDir.appendingPathComponent("mock_dots_bridge.py")

        let pythonCode = """
import json
import sys
import uuid
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

API_KEY = sys.argv[1]
STATE = {
    "fail_ack": False,
    "submit_count": 0,
    "idempotency": {},
    "messages": {},
    "received": [],
    "consumers": {},
    "seq": 0,
}

def now_iso():
    import datetime
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _send(self, status, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def _check_auth(self):
        auth = self.headers.get("Authorization", "")
        if auth != f"Bearer {API_KEY}":
            self._send(401, {"error": "unauthorized"})
            return False
        return True

    def _read_json(self):
        n = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(n) if n > 0 else b"{}"
        return json.loads(raw.decode("utf-8"))

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)

        if path == "/health":
            self._send(200, {"status": "ok", "service": "mock-dots-bridge", "database": "memory"})
            return

        if path == "/test/stats":
            self._send(200, {
                "submit_count": STATE["submit_count"],
                "received_count": len(STATE["received"]),
                "consumers": STATE["consumers"],
            })
            return

        if not self._check_auth():
            return

        if path == "/api/subscriptions":
            self._send(200, {"subscriptions": [{"id": "sub-primary", "channel": "mobile-main", "expires_at": "2027-12-31T00:00:00Z"}]})
            return

        if path == "/api/received":
            after = int(qs.get("after", ["0"])[0])
            limit = int(qs.get("limit", ["100"])[0])
            channel = qs.get("channel", [None])[0]
            items = [m for m in STATE["received"] if m["sequence"] > after and (channel is None or m["channel"] == channel)]
            self._send(200, {"messages": items[:limit]})
            return

        if path.startswith("/api/consumers/"):
            cid = path[len("/api/consumers/"):]
            channel = qs.get("channel", ["mobile-main"])[0]
            seq = STATE["consumers"].get(f"{cid}:{channel}", 0)
            self._send(200, {"consumer_id": cid, "channel": channel, "cursor": seq})
            return

        if path.startswith("/api/messages/") and path.endswith("/responses"):
            req_id = path[len("/api/messages/"):-len("/responses")]
            after = int(qs.get("after", ["0"])[0])
            limit = int(qs.get("limit", ["100"])[0])
            items = [m for m in STATE["received"] if m.get("request_id") == req_id and m["sequence"] > after]
            self._send(200, {"responses": items[:limit]})
            return

        if path.startswith("/api/messages/"):
            req_id = path[len("/api/messages/"):]
            msg = STATE["messages"].get(req_id)
            if not msg:
                self._send(404, {"error": "not_found"})
                return
            self._send(200, msg)
            return

        self._send(404, {"error": "unknown_route"})

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path

        if path == "/test/config":
            body = self._read_json()
            if "fail_ack" in body:
                STATE["fail_ack"] = bool(body["fail_ack"])
            self._send(200, {"ok": True, "fail_ack": STATE["fail_ack"]})
            return

        if path == "/test/inject":
            body = self._read_json()
            STATE["seq"] += 1
            seq = STATE["seq"]
            kind = body["kind"]
            req_id = body.get("request_id")
            channel = body.get("channel", "mobile-main")
            text = body.get("text", "")
            msg_id = body.get("id", f"dot-msg-{seq}")
            item = {
                "sequence": seq,
                "id": msg_id,
                "kind": kind,
                "request_id": req_id,
                "channel": channel,
                "text": text,
                "received_at": now_iso(),
                "superseded_by": body.get("superseded_by"),
            }
            STATE["received"].append(item)
            if req_id and req_id in STATE["messages"]:
                if kind == "progress":
                    STATE["messages"][req_id]["delivery_status"] = "accepted"
                    STATE["messages"][req_id]["reply_status"] = "pending"
                elif kind == "reply":
                    STATE["messages"][req_id]["delivery_status"] = "accepted"
                    STATE["messages"][req_id]["reply_status"] = "replied"
                elif kind == "cancel":
                    STATE["messages"][req_id]["delivery_status"] = "cancelled"
                    STATE["messages"][req_id]["reply_status"] = "cancelled"
                    STATE["messages"][req_id]["superseded_by"] = body.get("superseded_by")
            self._send(200, item)
            return

        if not self._check_auth():
            return

        if path == "/api/messages":
            body = self._read_json()
            STATE["submit_count"] += 1
            idem = body.get("idempotency_key")
            if idem and idem in STATE["idempotency"]:
                req_id = STATE["idempotency"][idem]
                self._send(202, STATE["messages"][req_id])
                return
            req_id = f"req_{uuid.uuid4().hex[:12]}"
            rec = {
                "request_id": req_id,
                "delivery_status": "queued",
                "reply_status": "pending",
                "superseded_by": None,
                "error": None,
            }
            STATE["messages"][req_id] = rec
            if idem:
                STATE["idempotency"][idem] = req_id
            self._send(202, rec)
            return

        if path.startswith("/api/consumers/") and path.endswith("/ack"):
            cid = path[len("/api/consumers/"):-len("/ack")]
            body = self._read_json()
            if STATE["fail_ack"]:
                self._send(503, {"error": "simulated_ack_outage"})
                return
            channel = body.get("channel", "mobile-main")
            seq = int(body.get("sequence", 0))
            key = f"{cid}:{channel}"
            STATE["consumers"][key] = max(STATE["consumers"].get(key, 0), seq)
            self._send(200, {"consumer_id": cid, "channel": channel, "cursor": STATE["consumers"][key]})
            return

        self._send(404, {"error": "unknown_route"})

class FastHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

server = FastHTTPServer(("127.0.0.1", 0), Handler)
port = server.server_address[1]
print(f"READY {port}", flush=True)
server.serve_forever()
"""
        try pythonCode.write(to: scriptURL, atomically: true, encoding: .utf8)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-u", scriptURL.path, apiKey]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        self.process = proc

        // Read "READY <port>\n" synchronously
        var portLine = ""
        let fh = outPipe.fileHandleForReading
        while !portLine.contains("\n") {
            let chunk = fh.availableData
            if chunk.isEmpty { break }
            portLine.append(String(decoding: chunk, as: UTF8.self))
        }
        try? fh.close()
        let parts = portLine.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
        guard parts.count == 2, parts[0] == "READY", let port = Int(parts[1]) else {
            proc.terminate()
            throw NSError(domain: "MockDotsBridge", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to start mock dots-bridge: \(portLine)"])
        }
        self.baseURL = "http://127.0.0.1:\(port)"
    }

    deinit {
        stop()
    }

    func stop() {
        if process.isRunning {
            let pid = process.processIdentifier
            if pid > 0 {
                _ = kill(pid, SIGKILL)
                var status: Int32 = 0
                _ = waitpid(pid, &status, 0)
            }
        }
    }

    func setFailAck(_ fail: Bool) async throws {
        var req = URLRequest(url: URL(string: "\(baseURL)/test/config")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["fail_ack": fail])
        let (_, resp) = try await URLSession.shared.data(for: req)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
    }

    func inject(kind: String, requestID: String?, text: String, channel: String = "mobile-main", supersededBy: String? = nil) async throws {
        var req = URLRequest(url: URL(string: "\(baseURL)/test/inject")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = ["kind": kind, "channel": channel, "text": text]
        if let requestID { payload["request_id"] = requestID }
        if let supersededBy { payload["superseded_by"] = supersededBy }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (_, resp) = try await URLSession.shared.data(for: req)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
    }

    func fetchSubmitCount() async throws -> Int {
        let (data, _) = try await URLSession.shared.data(from: URL(string: "\(baseURL)/test/stats")!)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (obj?["submit_count"] as? Int) ?? -1
    }
}

/// Phase 3 End-to-End Integration Tests against a real local HTTP Mock `dots-bridge` gateway
/// proving all 5 Spec §26 Phase 3 acceptance criteria (HOST_TESTED / FIXTURE_TESTED).
final class Phase3DotGatewayTests: XCTestCase {

    private func makeStack(
        dbPath: String,
        bridgeURL: String,
        apiKey: String,
        grantDotAuth: Bool = true,
        flashClient: (any FlashModelClientProtocol)? = Phase3MockFlashClient()
    ) async throws -> (AgentOrchestrator, SQLiteStore, DotsBridgeHTTPClient) {
        let store = try SQLiteStore(databasePath: dbPath)
        let bus = AgentEventBus()
        let health = RuntimeHealthChecker()
        let snap = health.captureSnapshot(daemonGenerationID: "gen_p3", ipcTransport: "local", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snap)
        let policy = PolicyEngine(deviceID: "dev_p3", daemonGenerationID: "gen_p3", store: store)
        let broker = ExecutionBrokerEngine(
            policyEngine: policy,
            capabilityRegistry: registry,
            appleAdapter: AppleFrameworksAdapter(),
            controlAdapter: ControlAPIAdapter(iosctlPath: nil),
            store: store
        )

        if let fc = flashClient {
            try await store.saveProviderAuthorization(ProviderDataAuthorization(
                providerID: fc.config.providerID,
                modelID: fc.config.modelID,
                allowedCategories: [.ordinaryMessage, .minimalContext]
            ))
        }

        let dotConfig = DotBridgeConfig(
            baseURL: bridgeURL,
            channel: "mobile-main",
            consumerID: "ios-agentd-primary",
            providerID: "openai-dot",
            modelID: "dot-bridge"
        )
        let dotClient = DotsBridgeHTTPClient(config: dotConfig)
        if grantDotAuth {
            try await store.saveProviderAuthorization(ProviderDataAuthorization(
                providerID: dotConfig.providerID,
                modelID: dotConfig.modelID,
                allowedCategories: [.ordinaryMessage, .minimalContext]
            ))
        }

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
            daemonGenerationID: "gen_p3",
            flashClient: flashClient,
            flashAPIKeyProvider: { "mock-flash-key" }
        )
        await orchestrator.configureDot(client: dotClient, apiKeyProvider: { apiKey })
        return (orchestrator, store, dotClient)
    }

    // MARK: - 1. Dot WaitingExternal Does Not Block Concurrent Ordinary Flash Chat + Delivery != Reply

    func testDotAsyncTaskDoesNotBlockConcurrentFlashChatAndPreservesDeliveryVsReplySemantics() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-p3-concurrent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let server = try LocalMockDotsBridgeServer(tempDir: tmp)
        defer { server.stop() }

        let flash = Phase3MockFlashClient()
        let (orchestrator, store, dotClient) = try await makeStack(
            dbPath: tmp.appendingPathComponent("agent.sqlite").path,
            bridgeURL: server.baseURL,
            apiKey: server.apiKey,
            flashClient: flash
        )

        // Verify /health and /api/subscriptions wire routes directly
        let health = try await dotClient.checkHealth()
        XCTAssertEqual(health.status, "ok")
        let subs = try await dotClient.listSubscriptions(apiKey: server.apiKey)
        XCTAssertEqual(subs.first?.id, "sub-primary")

        // 1. Submit long-running task to Dot -> HTTP 202 queued/pending -> WaitingExternal (assistantMessage == nil!)
        let dotResp = try await orchestrator.submitMessage(SubmitMessageRequest(
            conversationID: "conv-shared",
            clientMessageID: "cmsg-dot-1",
            text: "请帮我调研下周东京行程的交通与天气趋势",
            preferences: MessageRoutingPreferences(preferDot: true)
        ))
        XCTAssertEqual(dotResp.task?.state, .waitingExternal)
        XCTAssertNil(dotResp.assistantMessage, "HTTP 202 queued MUST NOT fabricate a completed reply")
        let taskID = try XCTUnwrap(dotResp.task?.id)
        let extRun = try await store.getExternalRun(byTaskID: taskID)
        let remoteReqID = try XCTUnwrap(extRun?.externalRequestID)
        XCTAssertEqual(extRun?.deliveryStatus, DotDeliveryStatus.queued.rawValue)
        XCTAssertEqual(extRun?.replyStatus, DotReplyStatus.pending.rawValue)

        // 2. Immediately send ordinary Flash chat in the SAME conversation while Dot is still WaitingExternal!
        let chatResp = try await orchestrator.submitMessage(SubmitMessageRequest(
            conversationID: "conv-shared",
            clientMessageID: "cmsg-flash-2",
            text: "顺便解释一下什么是 Swift actor"
        ))
        XCTAssertEqual(chatResp.task?.state, .succeeded)
        XCTAssertEqual(chatResp.assistantMessage?.content, "普通 Flash 对话立即响应（未被 Dot 长任务阻塞）。")
        XCTAssertEqual(flash.callCount, 1)

        // 3. Dot sends progress update -> delivery becomes accepted, reply STILL pending, task STILL waitingExternal
        try await server.inject(kind: "progress", requestID: remoteReqID, text: "正在整理多源信息...")
        let progressSummary = try await orchestrator.syncDotInbox()
        XCTAssertEqual(progressSummary.newlyProcessedCount, 1)
        let midTask = try await store.getTask(id: taskID)
        XCTAssertEqual(midTask?.state, .waitingExternal)
        let midRun = try await store.getExternalRun(byTaskID: taskID)
        XCTAssertEqual(midRun?.deliveryStatus, DotDeliveryStatus.accepted.rawValue)
        XCTAssertEqual(midRun?.replyStatus, DotReplyStatus.pending.rawValue)

        // 4. Dot sends final reply -> task succeeds, unique final reply committed, remote cursor ACKed
        try await server.inject(kind: "reply", requestID: remoteReqID, text: "已整理完下周东京行程建议：建议提前购买 Suica 电子卡。")
        let replySummary = try await orchestrator.syncDotInbox()
        XCTAssertEqual(replySummary.newlyProcessedCount, 1)
        XCTAssertEqual(replySummary.ackedCursor, 2)
        XCTAssertFalse(replySummary.ackFailed)

        let doneTask = try await store.getTask(id: taskID)
        XCTAssertEqual(doneTask?.state, .succeeded)
        let finalRec = try await store.getFinalResponse(initiatingMessageID: dotResp.userMessage.id)
        let finalMsg = try await store.getMessage(id: try XCTUnwrap(finalRec?.assistantMessageID))
        XCTAssertEqual(finalMsg?.source, .dot)
        XCTAssertTrue(finalMsg?.content.contains("东京行程建议") == true)

        let latency = await orchestrator.dotCoordinator.latencyBreakdown(forTaskID: taskID)
        XCTAssertNotNil(latency?.submitAcceptedMs)
        XCTAssertNotNil(latency?.firstProgressMs)
        XCTAssertNotNil(latency?.finalReplyMs)
    }

    // MARK: - 2. Daemon Restart Recovery + ACK Failure Redelivery = Zero Duplicate Replies & Pushes

    func testDaemonRestartRecoveryAndACKFailureRedeliveryZeroDuplicates() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-p3-restart-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let server = try LocalMockDotsBridgeServer(tempDir: tmp)
        defer { server.stop() }
        let dbPath = tmp.appendingPathComponent("persistent.sqlite").path

        // Boot #1: Submit Dot task, then simulate daemon process exit
        let taskID: String
        let initiatingMsgID: String
        let remoteReqID: String
        do {
            let (orch1, store1, _) = try await makeStack(dbPath: dbPath, bridgeURL: server.baseURL, apiKey: server.apiKey)
            let resp = try await orch1.submitMessage(SubmitMessageRequest(
                conversationID: "conv-restart",
                clientMessageID: "cmsg-restart-dot",
                text: "长期分析任务：重启后必须恢复",
                preferences: MessageRoutingPreferences(preferDot: true)
            ))
            taskID = try XCTUnwrap(resp.task?.id)
            initiatingMsgID = resp.userMessage.id
            let extRun1 = try await store1.getExternalRun(byTaskID: taskID)
            remoteReqID = try XCTUnwrap(extRun1?.externalRequestID)
        }

        // Simulate bridge emitting both final reply AND proactive push while ACK fails (503)
        try await server.setFailAck(true)
        try await server.inject(kind: "reply", requestID: remoteReqID, text: "重启恢复成功：这是唯一最终回复。")
        try await server.inject(kind: "push", requestID: nil, text: "Dot 主动提醒：你的每周简报已生成。")

        // Boot #2 (Fresh SQLiteStore + AgentOrchestrator + DotSyncCoordinator after daemon restart!)
        let (orch2, store2, _) = try await makeStack(dbPath: dbPath, bridgeURL: server.baseURL, apiKey: server.apiKey)

        // Sync #1: Commits locally BEFORE ACK; ACK fails (HTTP 503)
        let sync1 = try await orch2.syncDotInbox()
        XCTAssertEqual(sync1.fetchedCount, 2)
        XCTAssertEqual(sync1.newlyProcessedCount, 2)
        XCTAssertEqual(sync1.duplicateIgnoredCount, 0)
        XCTAssertTrue(sync1.ackFailed)
        XCTAssertNil(sync1.ackedCursor)

        let taskAfterSync1 = try await store2.getTask(id: taskID)
        XCTAssertEqual(taskAfterSync1?.state, .succeeded)

        // Restore ACK availability on bridge; Sync #2 receives redelivered un-ACKed seq 1 & 2!
        try await server.setFailAck(false)
        let sync2 = try await orch2.syncDotInbox()
        XCTAssertEqual(sync2.fetchedCount, 2, "Bridge redelivered un-ACKed messages after previous ACK failure")
        XCTAssertEqual(sync2.newlyProcessedCount, 0, "Redelivered messages MUST NOT re-process")
        XCTAssertEqual(sync2.duplicateIgnoredCount, 2, "SQLite Inbox dedup MUST ignore both duplicates")
        XCTAssertFalse(sync2.ackFailed)
        XCTAssertEqual(sync2.ackedCursor, 2)

        // Assert ZERO duplicate final replies and ZERO duplicate proactive push messages
        let convMessages = try await store2.listMessages(conversationID: "conv-restart", limit: 20)
        let dotReplies = convMessages.filter { $0.source == .dot }
        XCTAssertEqual(dotReplies.count, 1, "Must contain exactly 1 unique Dot final reply")
        let persistedFinalResp = try await store2.getFinalResponse(initiatingMessageID: initiatingMsgID)
        XCTAssertNotNil(persistedFinalResp)

        let pushMessages = try await store2.listMessages(conversationID: "conv-dot-push-mobile-main", limit: 20)
        XCTAssertEqual(pushMessages.count, 1, "Must contain exactly 1 proactive push message after redelivery")
    }

    // MARK: - 3. Late Dot Reply After CancelTask Cannot Overwrite Cancelled Final Response

    func testLateDotReplyAfterCancelTaskCannotOverwriteFinalResponse() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-p3-cancel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let server = try LocalMockDotsBridgeServer(tempDir: tmp)
        defer { server.stop() }

        let (orch, store, _) = try await makeStack(
            dbPath: tmp.appendingPathComponent("cancel.sqlite").path,
            bridgeURL: server.baseURL,
            apiKey: server.apiKey
        )

        let submitResp = try await orch.submitMessage(SubmitMessageRequest(
            conversationID: "conv-cancel",
            clientMessageID: "cmsg-cancel-dot",
            text: "生成一个会被我取消的长任务",
            preferences: MessageRoutingPreferences(preferDot: true)
        ))
        let taskID = try XCTUnwrap(submitResp.task?.id)
        let cancelExtRun = try await store.getExternalRun(byTaskID: taskID)
        let remoteReqID = try XCTUnwrap(cancelExtRun?.externalRequestID)

        // User cancels while task is WaitingExternal
        let cancelResp = try await orch.cancelTask(CancelTaskRequest(taskID: taskID, reason: "user_changed_mind"))
        XCTAssertEqual(cancelResp.task.state, .cancelled)
        XCTAssertFalse(cancelResp.remoteStopConfirmed, "Spec §21.1: local cancel MUST NOT falsely claim remote Dot stop")

        // Late Dot reply arrives AFTER cancellation
        try await server.inject(kind: "reply", requestID: remoteReqID, text: "这是取消后才迟到的远端回复，绝不能覆盖已取消结果！")
        let sync = try await orch.syncDotInbox()
        XCTAssertEqual(sync.lateReplyIgnoredCount, 1)

        // Task stays cancelled and unique final response stays the cancellation notice
        let taskAfter = try await store.getTask(id: taskID)
        XCTAssertEqual(taskAfter?.state, .cancelled)
        let finalRec = try await store.getFinalResponse(initiatingMessageID: submitResp.userMessage.id)
        let finalMsg = try await store.getMessage(id: try XCTUnwrap(finalRec?.assistantMessageID))
        XCTAssertEqual(finalMsg?.source, .localSystem)
        XCTAssertTrue(finalMsg?.content.contains("已停止本机调度并取消任务") == true)
        XCTAssertFalse(finalMsg?.content.contains("迟到的远端回复") == true)
    }

    // MARK: - 4. Outbound Privacy Block, Untrusted Reply Isolation, Quiet Hours & Adaptive Intervals

    func testDotOutboundPrivacySecretBlockUntrustedReplyIsolationAndQuietHours() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-p3-privacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let server = try LocalMockDotsBridgeServer(tempDir: tmp)
        defer { server.stop() }

        // Start WITHOUT Dot outbound authorization!
        let (orch, store, _) = try await makeStack(
            dbPath: tmp.appendingPathComponent("privacy.sqlite").path,
            bridgeURL: server.baseURL,
            apiKey: server.apiKey,
            grantDotAuth: false
        )

        // A. Unconsented outbound request to Dot MUST be blocked BEFORE leaving device
        let unauthResp = try await orch.submitMessage(SubmitMessageRequest(
            conversationID: "conv-priv",
            clientMessageID: "cmsg-unauth",
            text: "发送给未授权 Dot",
            preferences: MessageRoutingPreferences(preferDot: true)
        ))
        XCTAssertEqual(unauthResp.task?.state, .failed)
        XCTAssertEqual(unauthResp.task?.errorReason, "provider_not_authorized")
        let countAfterUnauth = try await server.fetchSubmitCount()
        XCTAssertEqual(countAfterUnauth, 0, "Unconsented data MUST NOT reach dots-bridge")

        // Grant Dot authorization now
        try await store.saveProviderAuthorization(ProviderDataAuthorization(
            providerID: "openai-dot",
            modelID: "dot-bridge",
            allowedCategories: [.ordinaryMessage, .minimalContext]
        ))

        // B. Embedded API secret MUST be blocked locally BEFORE reaching bridge
        let secretResp = try await orch.submitMessage(SubmitMessageRequest(
            conversationID: "conv-priv",
            clientMessageID: "cmsg-secret",
            text: "请帮我保管密钥 sk-live-secret1234567890abcdef123456",
            preferences: MessageRoutingPreferences(preferDot: true)
        ))
        XCTAssertEqual(secretResp.task?.state, .failed)
        XCTAssertEqual(secretResp.task?.errorReason, "embedded_secret_detected")
        let countAfterSecret = try await server.fetchSubmitCount()
        XCTAssertEqual(countAfterSecret, 0, "Embedded secrets MUST NEVER leave device to Dot")

        // C. Local-only mode MUST block Dot outbound submit
        let localOnlyResp = try await orch.submitMessage(SubmitMessageRequest(
            conversationID: "conv-priv",
            clientMessageID: "cmsg-localonly",
            text: "仅本机测试",
            preferences: MessageRoutingPreferences(localOnly: true, preferDot: true)
        ))
        XCTAssertEqual(localOnlyResp.task?.state, .failed)
        XCTAssertEqual(localOnlyResp.task?.errorReason, "local_only_mode")
        let countAfterLocalOnly = try await server.fetchSubmitCount()
        XCTAssertEqual(countAfterLocalOnly, 0)

        // D. Authorized submission whose reply suggests local writes (`settings.set` / `reminders.create`) MUST NEVER auto-execute!
        let okResp = try await orch.submitMessage(SubmitMessageRequest(
            conversationID: "conv-priv",
            clientMessageID: "cmsg-ok-untrusted",
            text: "帮我检查夜间自动化建议",
            preferences: MessageRoutingPreferences(preferDot: true)
        ))
        let taskID = try XCTUnwrap(okResp.task?.id)
        let privExtRun = try await store.getExternalRun(byTaskID: taskID)
        let remoteReqID = try XCTUnwrap(privExtRun?.externalRequestID)

        // Configure Quiet Hours 23:00 -> 07:00 (Spec §19.4)
        await orch.dotCoordinator.setQuietHoursPolicy(QuietHoursPolicy(enabled: true, startHour: 23, endHour: 7))

        var compsQuiet = DateComponents()
        compsQuiet.year = 2026; compsQuiet.month = 12; compsQuiet.day = 29; compsQuiet.hour = 23; compsQuiet.minute = 30
        let quietTime = Calendar.current.date(from: compsQuiet)!

        try await server.inject(
            kind: "reply",
            requestID: remoteReqID,
            text: "建议你执行 settings.set brightness=0.1 和 reminders.create title=买药"
        )
        let quietSync = try await orch.syncDotInbox(now: quietTime)
        XCTAssertEqual(quietSync.newlyProcessedCount, 1)
        XCTAssertEqual(quietSync.notificationsDelivered, 0)
        XCTAssertEqual(quietSync.notificationsSuppressedByQuietHours, 1)

        // Verify ZERO local receipts executed by broker and Spec §11.6 isolation notice appended
        let receipts = try await store.listReceipts(taskID: taskID)
        XCTAssertTrue(receipts.isEmpty, "Dot reply MUST NEVER auto-execute local tools")
        let finalRec = try await store.getFinalResponse(initiatingMessageID: okResp.userMessage.id)
        let finalMsg = try await store.getMessage(id: try XCTUnwrap(finalRec?.assistantMessageID))
        XCTAssertTrue(finalMsg?.content.contains("安全隔离提示（Spec §11.6）") == true)

        // E. Daytime proactive push delivers lock-screen privacy-safe notification
        var compsDay = DateComponents()
        compsDay.year = 2026; compsDay.month = 12; compsDay.day = 29; compsDay.hour = 10; compsDay.minute = 15
        let dayTime = Calendar.current.date(from: compsDay)!
        try await server.inject(kind: "push", requestID: nil, text: "私人日程摘要：下午三点见医生")
        let daySync = try await orch.syncDotInbox(now: dayTime)
        XCTAssertEqual(daySync.notificationsDelivered, 1)
        XCTAssertEqual(daySync.notificationsSuppressedByQuietHours, 0)

        let notifs = await orch.dotCoordinator.deliveredNotifications()
        let lastNotif = try XCTUnwrap(notifs.last)
        XCTAssertFalse(lastNotif.suppressedByQuietHours)
        XCTAssertEqual(lastNotif.lockScreenSafeBody, "你的助手有一项任务已完成。")
        XCTAssertFalse(lastNotif.lockScreenSafeBody.contains("医生"), "Lock-screen notification body must not leak sensitive details")

        // F. Adaptive sync intervals match Spec §20.6
        XCTAssertEqual(DotSyncCoordinator.recommendedSyncIntervalSeconds(for: .foregroundActive), 1.0)
        XCTAssertEqual(DotSyncCoordinator.recommendedSyncIntervalSeconds(for: .backgroundActive), 10.0)
        XCTAssertEqual(DotSyncCoordinator.recommendedSyncIntervalSeconds(for: .idlePushEnabled), 60.0)
        XCTAssertEqual(DotSyncCoordinator.recommendedSyncIntervalSeconds(for: .failureBackoff(consecutiveFailures: 3)), 8.0)
        XCTAssertEqual(DotSyncCoordinator.recommendedSyncIntervalSeconds(for: .failureBackoff(consecutiveFailures: 12)), 300.0)
    }
}
