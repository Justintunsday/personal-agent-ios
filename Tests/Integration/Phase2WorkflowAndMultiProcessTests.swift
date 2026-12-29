import Foundation
import XCTest
@testable import PersonalAgentContracts
@testable import PersonalAgentPlatform
@testable import PersonalAgentAdapters
@testable import PersonalAgentCore
@testable import PersonalAgentIPC

/// Thread-safe mock Flash client for Phase 2 workflow & outbound-privacy verification.
private final class Phase2WorkflowFlashClient: FlashModelClientProtocol, @unchecked Sendable {
    let config = FlashProviderConfig(providerID: "deepseek", baseURL: "https://api.deepseek.com", modelID: "deepseek-chat")
    private let lock = NSLock()
    private var _callCount = 0
    private var _capturedMessages: [[FlashMessage]] = []
    private let responder: @Sendable ([FlashMessage], String) -> StructuredDecision

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _callCount
    }

    var capturedMessages: [[FlashMessage]] {
        lock.lock()
        defer { lock.unlock() }
        return _capturedMessages
    }

    init(responder: @escaping @Sendable ([FlashMessage], String) -> StructuredDecision) {
        self.responder = responder
    }

    private func recordCall(_ messages: [FlashMessage]) {
        lock.lock()
        _callCount += 1
        _capturedMessages.append(messages)
        lock.unlock()
    }

    func completeDecision(
        messages: [FlashMessage],
        userMessageID: String,
        apiKey: String,
        onAnswerDelta: (@Sendable (String) async -> Void)?
    ) async throws -> FlashCompletionResult {
        recordCall(messages)
        let decision = responder(messages, userMessageID)
        return FlashCompletionResult(
            rawContent: decision.answerText ?? "",
            decision: decision,
            modelID: config.modelID,
            providerID: config.providerID,
            firstTokenLatencyMs: 3.0,
            totalLatencyMs: 8.0,
            streamed: false
        )
    }
}

/// Phase 2 Multi-Process IPC + L2 Deterministic Workflow Integration Tests (Spec §6.1, §10.3, §26 Phase 2).
final class Phase2WorkflowAndMultiProcessTests: XCTestCase {

    // MARK: - 1. Real Multi-Process `agentd -> agent-execd` Authenticated Unix Socket IPC

    func testRealMultiProcessAgentExecdOverAuthenticatedUnixSocket() async throws {
        // Locate compiled `agent-execd` executable alongside test bundle
        let bundleDir = URL(fileURLWithPath: Bundle.main.bundlePath)
        let candidatePaths = [
            bundleDir.appendingPathComponent("agent-execd").path,
            bundleDir.deletingLastPathComponent().appendingPathComponent("agent-execd").path,
            FileManager.default.currentDirectoryPath + "/.build/debug/agent-execd"
        ]
        guard let execdBinary = candidatePaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            XCTFail("Compiled agent-execd binary not found in \(candidatePaths)")
            return
        }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-multiproc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let genID = "gen_multiproc_shared"
        let socketPath = tmp.appendingPathComponent("run/agent-execd.sock").path
        let ipcSecret = try IPCAuthenticator.loadOrCreateSharedSecret(in: tmp, filename: "execd-ipc.secret")
        let permitSecret = try IPCAuthenticator.loadOrCreateSharedSecret(in: tmp, filename: "permit.secret")

        // Create fixture iosctl for the child agent-execd process
        let fixtureScript = try createPhase2FixtureIosctl(in: tmp, weatherFails: false)

        // Launch REAL separate OS process `agent-execd`!
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: execdBinary)
        proc.arguments = [
            "--state-dir", tmp.path,
            "--socket", socketPath,
            "--generation-id", genID,
            "--iosctl-path", fixtureScript,
            "--fixture-mode"
        ]
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        defer {
            if proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
        }

        // Wait until child process creates & listens on the Unix socket (max 3s)
        let deadline = Date().addingTimeInterval(3.0)
        while !FileManager.default.fileExists(atPath: socketPath) && Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath), "agent-execd child process did not bind Unix socket")

        // Connect from parent (`agentd` side) using RemoteIPCExecutionBroker
        let remoteBroker = RemoteIPCExecutionBroker(socketPath: socketPath, sharedSecret: ipcSecret, clientName: "agentd")
        let localStore = try SQLiteStore(databasePath: tmp.appendingPathComponent("agentd.sqlite").path)
        let deviceID = DeviceIdentityProvider().stableDeviceID(stateDirectory: tmp)
        let policy = PolicyEngine(deviceID: deviceID, daemonGenerationID: genID, permitSigningKey: permitSecret, store: localStore)

        // 1. Execute `device.info` across real OS process boundary!
        let infoParams = try JSONValue.object([:]).canonicalJSONString()
        let infoPermit = await policy.mintPermit(
            taskID: "mp-task-1",
            operation: "device.info",
            normalizedParamsJSON: infoParams,
            targetResource: "device.info",
            authSourceID: "p0",
            authKind: "p0_readonly"
        )
        let infoReceipt = await remoteBroker.execute(BrokerExecuteRequest(
            taskID: "mp-task-1",
            operation: "device.info",
            parameters: [:],
            permit: infoPermit
        ))
        XCTAssertEqual(infoReceipt.status, .verified, "Cross-process device.info failed: \(infoReceipt.reason ?? "nil")")
        XCTAssertEqual(infoReceipt.operation, "device.info")

        // 2. Replaying the EXACT same single-use permit to the live `agent-execd` child process MUST be rejected!
        let replayReceipt = await remoteBroker.execute(BrokerExecuteRequest(
            taskID: "mp-task-1",
            operation: "device.info",
            parameters: [:],
            permit: infoPermit
        ))
        XCTAssertEqual(replayReceipt.status, .error)
        XCTAssertTrue(replayReceipt.reason?.contains("permit_replayed") == true)

        // 3. Execute fixture `settings.set` across the real OS process boundary with diagnostic unverified flag!
        let brightParams: [String: JSONValue] = ["setting": .string("brightness"), "value": .number(0.35)]
        let brightJSON = try JSONValue.object(brightParams).canonicalJSONString()
        let brightPermit = await policy.mintPermit(
            taskID: "mp-task-2",
            operation: "settings.set",
            normalizedParamsJSON: brightJSON,
            targetResource: "settings.brightness",
            authSourceID: "apr-mp",
            authKind: "user_approval"
        )
        let setReceipt = await remoteBroker.execute(BrokerExecuteRequest(
            taskID: "mp-task-2",
            operation: "settings.set",
            parameters: brightParams,
            permit: brightPermit,
            allowDiagnosticUnverified: true
        ))
        XCTAssertEqual(setReceipt.status, .verified, "Cross-process fixture settings.set failed: \(setReceipt.reason ?? "nil")")
        XCTAssertEqual(setReceipt.readbackValue?.doubleValue, 0.35)
        XCTAssertEqual(setReceipt.verificationStatus, .fixtureTested)
    }

    // MARK: - 2. Canonical Phase 2 Workflow Acceptance Scenarios (Spec §10.3 & §26 Phase 2)

    func testCanonicalPhase2WorkflowParallelReadPrivacyFallbackApprovalAndReadback() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-wf-happy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fixtureIosctl = try createPhase2FixtureIosctl(in: tmp, weatherFails: false)
        let (orchestrator, store, flash) = try await buildWorkflowHarness(
            tmp: tmp,
            iosctlPath: fixtureIosctl,
            allowPrivateCalendarOutbound: false // Spec §10.3: calendar NOT authorized for cloud sharing!
        )

        let prompt = "查一下明天的会议，根据天气给我出门建议，并把准备事项加入指定提醒清单。"
        let submitRes = try await orchestrator.submitMessage(
            SubmitMessageRequest(clientMessageID: "wf-happy-1", text: prompt),
            allowDiagnosticUnverified: true
        )

        // Steps 1 & 2 (calendar.events + weather.forecast) ran in parallel; Step 3 (reminders.create) paused at AwaitingApproval!
        XCTAssertEqual(submitRes.task?.state, .awaitingApproval)
        let approval = try XCTUnwrap(submitRes.pendingApproval)
        XCTAssertEqual(approval.operation, "reminders.create")
        XCTAssertEqual(approval.riskLevel, .p2Sensitive)
        XCTAssertEqual(approval.targetResource, "reminder_list:list-prep")

        // Spec §10.3 Privacy check: Flash was called ONLY ONCE (initial decision); private calendar was NEVER sent to Flash!
        XCTAssertEqual(flash.callCount, 1, "Private calendar data must NEVER trigger a second cloud call when unauthorized")
        let allCloudPayloads = flash.capturedMessages.flatMap { $0.map(\.content) }.joined(separator: "\n")
        XCTAssertFalse(allCloudPayloads.contains("季度核心战略秘密评审"), "Private calendar event title leaked to cloud model!")

        // Check persisted task steps before approval
        let taskID = try XCTUnwrap(submitRes.task?.id)
        let midDetail = try await orchestrator.getTask(GetTaskRequest(taskID: taskID))
        XCTAssertEqual(midDetail.steps.count, 3)
        XCTAssertEqual(midDetail.steps[0].status, .succeeded) // calendar.events
        XCTAssertEqual(midDetail.steps[1].status, .succeeded) // weather.forecast
        XCTAssertEqual(midDetail.steps[2].status, .awaitingApproval) // reminders.create

        // User approves P2 reminder creation -> executes + readback + commits ONE unique final reply!
        let approved = try await orchestrator.approveAction(ApprovalDecisionRequest(approvalID: approval.id))
        XCTAssertEqual(approved.task?.state, .succeeded)
        XCTAssertEqual(approved.receipt?.operation, "reminders.create")
        XCTAssertEqual(approved.receipt?.status, .verified)
        let replyText = approved.assistantMessage?.content ?? ""
        XCTAssertTrue(replyText.contains("季度核心战略秘密评审"))
        XCTAssertTrue(replyText.contains("雨伞"))
        XCTAssertTrue(replyText.contains("本机确定性生成"))
        XCTAssertTrue(replyText.contains("reminders.create"))

        // Verify GetTask now shows all 3 steps succeeded + object references recorded!
        let finalDetail = try await orchestrator.getTask(GetTaskRequest(taskID: taskID))
        XCTAssertEqual(finalDetail.steps.filter { $0.status == .succeeded }.count, 3)
        let refs = await orchestrator.objectRefStore.recentReferences(conversationID: submitRes.conversationID)
        XCTAssertTrue(refs.contains(where: { $0.kind == "event" && $0.objectID == "ev-tomorrow-1" }))
        XCTAssertTrue(refs.contains(where: { $0.kind == "reminder" && $0.objectID == "rem-created-99" }))
        _ = store
    }

    func testPhase2WorkflowWeatherFailurePreservesCalendarAndReportsPartialHonestly() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-wf-partial-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fixtureIosctl = try createPhase2FixtureIosctl(in: tmp, weatherFails: true)
        let (orchestrator, _, _) = try await buildWorkflowHarness(
            tmp: tmp,
            iosctlPath: fixtureIosctl,
            allowPrivateCalendarOutbound: false
        )

        let submitRes = try await orchestrator.submitMessage(
            SubmitMessageRequest(clientMessageID: "wf-partial-1", text: "查一下明天的会议，根据天气给我出门建议，并把准备事项加入指定提醒清单。"),
            allowDiagnosticUnverified: true
        )
        XCTAssertEqual(submitRes.task?.state, .awaitingApproval)
        let approval = try XCTUnwrap(submitRes.pendingApproval)
        let approved = try await orchestrator.approveAction(ApprovalDecisionRequest(approvalID: approval.id))

        // Calendar + reminder succeeded, weather failed -> MUST honestly end in `Partial`, NEVER `Succeeded`!
        XCTAssertEqual(approved.task?.state, .partial)
        let replyText = approved.assistantMessage?.content ?? ""
        XCTAssertTrue(replyText.contains("季度核心战略秘密评审"), "Calendar result must be preserved even when weather fails")
        XCTAssertTrue(replyText.contains("天气查询失败") || replyText.contains("weather_upstream_unavailable"))
        XCTAssertTrue(replyText.contains("未完成/异常步骤"))

        let taskID = try XCTUnwrap(approved.task?.id)
        let detail = try await orchestrator.getTask(GetTaskRequest(taskID: taskID))
        XCTAssertEqual(detail.steps[0].status, .succeeded) // calendar.events
        XCTAssertEqual(detail.steps[1].status, .failed)    // weather.forecast
        XCTAssertEqual(detail.steps[2].status, .succeeded) // reminders.create
    }

    func testPhase2WorkflowRejectionPreservesVerifiedReadsWithoutExecutingWrite() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-wf-reject-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fixtureIosctl = try createPhase2FixtureIosctl(in: tmp, weatherFails: false)
        let (orchestrator, _, _) = try await buildWorkflowHarness(
            tmp: tmp,
            iosctlPath: fixtureIosctl,
            allowPrivateCalendarOutbound: false
        )

        let submitRes = try await orchestrator.submitMessage(
            SubmitMessageRequest(clientMessageID: "wf-reject-1", text: "查一下明天的会议，根据天气给我出门建议，并把准备事项加入指定提醒清单。"),
            allowDiagnosticUnverified: true
        )
        let approval = try XCTUnwrap(submitRes.pendingApproval)
        let rejected = try await orchestrator.rejectAction(ApprovalDecisionRequest(approvalID: approval.id))

        XCTAssertEqual(rejected.task?.state, .partial, "Earlier verified read steps preserved -> Partial")
        let replyText = rejected.assistantMessage?.content ?? ""
        XCTAssertTrue(replyText.contains("季度核心战略秘密评审"))
        XCTAssertTrue(replyText.contains("已按你的决定拒绝"))

        let detail = try await orchestrator.getTask(GetTaskRequest(taskID: approval.taskID))
        XCTAssertEqual(detail.steps[2].status, .cancelled)
    }

    // MARK: - Helpers

    private func buildWorkflowHarness(
        tmp: URL,
        iosctlPath: String,
        allowPrivateCalendarOutbound: Bool
    ) async throws -> (AgentOrchestrator, SQLiteStore, Phase2WorkflowFlashClient) {
        let genID = "gen_wf_test"
        let store = try SQLiteStore(databasePath: tmp.appendingPathComponent("wf.sqlite").path)
        let bus = AgentEventBus()
        let health = RuntimeHealthChecker()
        let snap = health.captureSnapshot(daemonGenerationID: genID, ipcTransport: "local", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snap)
        let policy = PolicyEngine(deviceID: "dev_wf", daemonGenerationID: genID, store: store)

        // Register isolated fixture capabilities (controlAPI backend) for calendar, weather, reminders
        for (op, mutates, risk) in [
            ("calendar.events", false, RiskLevel.p0ReadOnly),
            ("weather.forecast", false, RiskLevel.p0ReadOnly),
            ("reminders.create", true, RiskLevel.p2Sensitive)
        ] {
            await registry.upsert(CapabilityRecord(
                key: CapabilityKey(
                    operation: op,
                    backend: .controlAPI,
                    osBuild: snap.iosBuild,
                    deviceKind: snap.deviceKind,
                    executionIdentity: "uid:\(snap.executionUID)",
                    componentVersion: "fixture-0.2",
                    artifactVersion: "isolated-fixture"
                ),
                summary: "Fixture \(op)",
                mutatesState: mutates,
                defaultRiskLevel: risk,
                flags: CapabilityFlags(
                    implemented: true,
                    buildCompatible: true,
                    runtimeReady: true,
                    authorized: !mutates,
                    deviceVerified: true,
                    available: true,
                    degraded: true,
                    unsupported: false
                ),
                verificationStatus: .fixtureTested,
                diagnosticOnly: false
            ))
        }

        var allowedCats: Set<DataCategory> = [.ordinaryMessage, .minimalContext]
        if allowPrivateCalendarOutbound {
            allowedCats.insert(.privateCalendar)
            allowedCats.insert(.preciseLocation)
        }
        try await store.saveProviderAuthorization(ProviderDataAuthorization(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            allowedCategories: allowedCats
        ))

        let flash = Phase2WorkflowFlashClient { _, msgID in
            StructuredDecision(
                kind: .proposeWorkflow,
                workflowProposals: [
                    ActionProposal(
                        messageID: msgID,
                        intent: "查询明日会议日程",
                        targetCapability: "calendar.events",
                        parameters: [
                            "start": .string("2026-12-30T00:00:00Z"),
                            "end": .string("2026-12-30T23:59:59Z")
                        ],
                        expectedOutcome: "返回明日会议列表"
                    ),
                    ActionProposal(
                        messageID: msgID,
                        intent: "查询明日天气预报",
                        targetCapability: "weather.forecast",
                        parameters: [
                            "latitude": .number(22.3193),
                            "longitude": .number(114.1694),
                            "days": .integer(2)
                        ],
                        expectedOutcome: "返回气温与降水概率"
                    ),
                    ActionProposal(
                        messageID: msgID,
                        intent: "将出门准备事项加入提醒清单",
                        targetCapability: "reminders.create",
                        parameters: [
                            "list_id": .string("list-prep"),
                            "title": .string("明天会议出门准备：带雨伞与会议资料")
                        ],
                        targetReference: "reminder_list:list-prep",
                        expectedOutcome: "向指定清单写入提醒并回读确认"
                    )
                ]
            )
        }

        let orchestrator = AgentOrchestrator(
            store: store,
            eventBus: bus,
            policyEngine: policy,
            capabilityRegistry: registry,
            scheduler: TaskScheduler(store: store, eventBus: bus),
            replyCoordinator: ReplyCoordinator(store: store, eventBus: bus),
            memoryService: MemoryService(store: store),
            brokerEngine: ExecutionBrokerEngine(
                policyEngine: policy,
                capabilityRegistry: registry,
                appleAdapter: AppleFrameworksAdapter(healthChecker: health, daemonGenerationID: genID),
                controlAdapter: ControlAPIAdapter(iosctlPath: iosctlPath, executionLocality: .fixtureIsolated, verificationOverride: .fixtureTested),
                store: store
            ),
            healthChecker: health,
            daemonGenerationID: genID,
            flashClient: flash,
            flashAPIKeyProvider: { "wf-test-key-123456" }
        )

        return (orchestrator, store, flash)
    }

    private func createPhase2FixtureIosctl(in dir: URL, weatherFails: Bool) throws -> String {
        let scriptPath = dir.appendingPathComponent("fixture-iosctl-phase2-\(weatherFails ? "wf" : "ok").py")
        let weatherBranch = weatherFails ? """
            out = {
                "schema": "ios-control-bridge.result.v1",
                "operation": op,
                "request_id": req_id,
                "status": "unavailable",
                "observed_at": now,
                "complete_for_scope": False,
                "source": "FixtureWeather",
                "reason": "weather_upstream_unavailable"
            }
            print(json.dumps(out))
            sys.exit(3)
        """ : """
            out = {
                "schema": "ios-control-bridge.result.v1",
                "operation": op,
                "request_id": req_id,
                "status": "verified",
                "observed_at": now,
                "complete_for_scope": True,
                "source": "FixtureWeather",
                "data": {"condition": "中雨", "temperature_c": 14, "rain_probability": 80}
            }
            print(json.dumps(out))
            sys.exit(0)
        """

        let body = """
        #!/usr/bin/env python3
        import json, sys, datetime
        op = sys.argv[2]
        params = json.loads(sys.argv[4])
        req_id = sys.argv[6]
        now = datetime.datetime.now(datetime.timezone.utc).isoformat()
        if op == "calendar.events":
            out = {
                "schema": "ios-control-bridge.result.v1",
                "operation": op,
                "request_id": req_id,
                "status": "verified",
                "observed_at": now,
                "complete_for_scope": True,
                "source": "FixtureCalendar",
                "data": {
                    "count": 1,
                    "events": [
                        {"event_id": "ev-tomorrow-1", "title": "季度核心战略秘密评审", "start": "2026-12-30T09:30:00+08:00", "location": "A栋3楼会议室"}
                    ]
                }
            }
            print(json.dumps(out))
            sys.exit(0)
        elif op == "weather.forecast":
        \(weatherBranch)
        elif op == "reminders.create":
            out = {
                "schema": "ios-control-bridge.result.v1",
                "operation": op,
                "request_id": req_id,
                "status": "verified",
                "observed_at": now,
                "complete_for_scope": True,
                "source": "FixtureReminders",
                "data": {
                    "reminder_id": "rem-created-99",
                    "list_id": params["list_id"],
                    "title": params["title"],
                    "readback": "rem-created-99"
                }
            }
            print(json.dumps(out))
            sys.exit(0)
        elif op == "settings.set":
            out = {
                "schema": "ios-control-bridge.result.v1",
                "operation": op,
                "request_id": req_id,
                "status": "verified",
                "observed_at": now,
                "complete_for_scope": True,
                "source": "FixtureSettings",
                "data": {"setting": params["setting"], "before": 0.5, "requested": params["value"], "readback": params["value"]}
            }
            print(json.dumps(out))
            sys.exit(0)
        else:
            sys.exit(3)
        """
        try body.write(to: scriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath.path)
        return scriptPath.path
    }
}
