import Foundation
import XCTest
@testable import PersonalAgentContracts
@testable import PersonalAgentPlatform
@testable import PersonalAgentAdapters
@testable import PersonalAgentCore

private final class ScenarioFlashClient: FlashModelClientProtocol, @unchecked Sendable {
    let config = FlashProviderConfig(providerID: "deepseek", baseURL: "https://api.deepseek.com", modelID: "deepseek-chat")

    func completeDecision(
        messages: [FlashMessage],
        userMessageID: String,
        apiKey: String,
        onAnswerDelta: (@Sendable (String) async -> Void)?
    ) async throws -> FlashCompletionResult {
        let userText = messages.last?.content ?? ""
        let decision: StructuredDecision
        if userText.contains("系统版本") {
            decision = StructuredDecision(
                kind: .proposeAction,
                actionProposal: ActionProposal(
                    messageID: userMessageID,
                    intent: "查询系统版本",
                    targetCapability: "device.info",
                    parameters: [:],
                    expectedOutcome: "读取系统版本与 Build"
                )
            )
        } else if userText.contains("如果把亮度调低会怎样") {
            let explanation = "把屏幕亮度调低会降低屏幕功耗、延长续航，并在暗光环境下减轻眼睛疲劳；在强光下屏幕可能偏暗。"
            if let onAnswerDelta { await onAnswerDelta(explanation) }
            decision = StructuredDecision(kind: .answer, answerText: explanation)
        } else if userText.contains("把亮度调到35%") {
            decision = StructuredDecision(
                kind: .proposeAction,
                actionProposal: ActionProposal(
                    messageID: userMessageID,
                    intent: "将屏幕亮度调整为 35%",
                    targetCapability: "settings.set",
                    parameters: ["setting": .string("brightness"), "value": .number(0.35)],
                    targetReference: "settings.brightness",
                    expectedOutcome: "亮度修改为 0.35 并回读确认"
                )
            )
        } else {
            decision = StructuredDecision(kind: .answer, answerText: "已收到。")
        }

        return FlashCompletionResult(
            rawContent: decision.answerText ?? "",
            decision: decision,
            modelID: config.modelID,
            providerID: config.providerID,
            firstTokenLatencyMs: 2.0,
            totalLatencyMs: 4.0,
            streamed: onAnswerDelta != nil
        )
    }
}

/// Phase 1 Core Demo Scenarios & Isolated Fixture Tests (Spec §26 Phase 1).
/// Strictly distinguishes FIXTURE_TESTED / HOST_TESTED from VPHONE_VERIFIED / DEVICE_VERIFIED!
final class DeviceFixtureTests: XCTestCase {

    /// Writes an executable isolated fixture `iosctl` script speaking `ios-control-bridge.result.v1`.
    private func createFixtureIosctl(in dir: URL, mode: String) throws -> String {
        let scriptPath = dir.appendingPathComponent("fixture-iosctl-\(mode).py")
        let body: String
        switch mode {
        case "verified":
            body = """
            #!/usr/bin/env python3
            import json, sys, datetime
            op = sys.argv[2]
            params = json.loads(sys.argv[4])
            req_id = sys.argv[6]
            out = {
                "schema": "ios-control-bridge.result.v1",
                "operation": op,
                "request_id": req_id,
                "status": "verified",
                "observed_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                "complete_for_scope": True,
                "source": "FixtureBrightnessAdapter",
                "data": {"setting": params["setting"], "before": 0.50, "requested": params["value"], "readback": params["value"]}
            }
            print(json.dumps(out))
            sys.exit(0)
            """
        case "mismatch":
            body = """
            #!/usr/bin/env python3
            import json, sys, datetime
            op = sys.argv[2]
            params = json.loads(sys.argv[4])
            req_id = sys.argv[6]
            out = {
                "schema": "ios-control-bridge.result.v1",
                "operation": op,
                "request_id": req_id,
                "status": "verified",
                "observed_at": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                "complete_for_scope": True,
                "source": "FixtureBrightnessAdapter",
                "data": {"setting": params["setting"], "before": 0.50, "requested": params["value"], "readback": 0.85}
            }
            print(json.dumps(out))
            sys.exit(0)
            """
        case "timeout":
            body = """
            #!/usr/bin/env python3
            import time
            time.sleep(5)
            """
        default:
            body = "#!/usr/bin/env python3\nimport sys; sys.exit(3)\n"
        }
        try body.write(to: scriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath.path)
        return scriptPath.path
    }

    /// Runs ALL 3 Phase 1 Core Demo Scenarios from Spec §26!
    func testPhase1ThreeCoreDemoScenariosWithIsolatedFixture() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-demo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fixtureIosctl = try createFixtureIosctl(in: tmp, mode: "verified")
        let genID = "gen_fixture_demo"
        let store = try SQLiteStore(databasePath: tmp.appendingPathComponent("demo.sqlite").path)
        let bus = AgentEventBus()
        let health = RuntimeHealthChecker()
        let snap = health.captureSnapshot(daemonGenerationID: genID, ipcTransport: "local", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snap)
        let policy = PolicyEngine(deviceID: "dev_fixture", daemonGenerationID: genID, store: store)

        try await store.saveProviderAuthorization(ProviderDataAuthorization(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            allowedCategories: [.ordinaryMessage, .minimalContext]
        ))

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
                controlAdapter: ControlAPIAdapter(iosctlPath: fixtureIosctl, executionLocality: .fixtureIsolated, verificationOverride: .fixtureTested),
                store: store
            ),
            healthChecker: health,
            daemonGenerationID: genID,
            flashClient: ScenarioFlashClient(),
            flashAPIKeyProvider: { "fixture-api-key-123456" }
        )

        // --- Scenario 1: "这台手机的系统版本是多少？" ---
        let s1 = try await orchestrator.submitMessage(
            SubmitMessageRequest(clientMessageID: "demo-1", text: "这台手机的系统版本是多少？")
        )
        XCTAssertEqual(s1.task?.state, .succeeded)
        XCTAssertEqual(s1.receipt?.operation, "device.info")
        XCTAssertEqual(s1.receipt?.status, .verified)
        XCTAssertEqual(s1.receipt?.verificationStatus, .hostTested, "Host run MUST NOT claim DEVICE_VERIFIED")
        XCTAssertTrue(s1.assistantMessage?.content.contains("系统版本") == true)

        // --- Scenario 2: "如果把亮度调低会怎样？" ---
        let s2 = try await orchestrator.submitMessage(
            SubmitMessageRequest(conversationID: s1.conversationID, clientMessageID: "demo-2", text: "如果把亮度调低会怎样？")
        )
        XCTAssertEqual(s2.task?.state, .succeeded)
        XCTAssertNil(s2.receipt, "Hypothetical question MUST NOT invoke any device tool")
        XCTAssertNil(s2.pendingApproval)
        XCTAssertTrue(s2.assistantMessage?.content.contains("功耗") == true)

        // --- Scenario 3a: "帮我把亮度调到35%。" on unverified target without fixture override -> honestly blocked! ---
        let s3Blocked = try await orchestrator.submitMessage(
            SubmitMessageRequest(conversationID: s1.conversationID, clientMessageID: "demo-3a", text: "帮我把亮度调到35%。"),
            allowDiagnosticUnverified: false
        )
        XCTAssertEqual(s3Blocked.task?.state, .failed)
        XCTAssertNil(s3Blocked.receipt)
        XCTAssertTrue(s3Blocked.assistantMessage?.content.contains("尚未在当前系统") == true || s3Blocked.assistantMessage?.content.contains("不支持") == true)

        // --- Scenario 3b: Register isolated fixture capability for state-machine verification (Spec §26 Scenario 3) ---
        await registry.upsert(CapabilityRecord(
            key: CapabilityKey(
                operation: "settings.set",
                subSetting: "brightness",
                backend: .controlAPI,
                osBuild: snap.iosBuild,
                deviceKind: snap.deviceKind,
                executionIdentity: "uid:\(snap.executionUID)",
                componentVersion: "fixture-0.1",
                artifactVersion: "isolated-fixture"
            ),
            summary: "隔离夹具亮度写入测试",
            mutatesState: true,
            defaultRiskLevel: .p1Reversible,
            flags: CapabilityFlags(
                implemented: true,
                buildCompatible: true,
                runtimeReady: true,
                authorized: false,
                deviceVerified: false,
                available: true,
                degraded: true,
                unsupported: false
            ),
            verificationStatus: .fixtureTested,
            reason: "isolated_fixture_only_not_device_verified",
            diagnosticOnly: true
        ))

        let s3Pending = try await orchestrator.submitMessage(
            SubmitMessageRequest(conversationID: s1.conversationID, clientMessageID: "demo-3b", text: "帮我把亮度调到35%。"),
            allowDiagnosticUnverified: true
        )
        XCTAssertEqual(s3Pending.task?.state, .awaitingApproval)
        let approval = try XCTUnwrap(s3Pending.pendingApproval)
        XCTAssertEqual(approval.operation, "settings.set")
        XCTAssertEqual(approval.targetResource, "settings.brightness")

        // User explicitly confirms via ApproveAction -> executes fixture iosctl + independent readback!
        let approvedRes = try await orchestrator.approveAction(ApprovalDecisionRequest(approvalID: approval.id))
        XCTAssertEqual(approvedRes.task?.state, .succeeded)
        XCTAssertEqual(approvedRes.receipt?.status, .verified)
        XCTAssertEqual(approvedRes.receipt?.verificationStatus, .fixtureTested, "Fixture test MUST remain tagged FIXTURE_TESTED")
        XCTAssertEqual(approvedRes.receipt?.executionLocality, .fixtureIsolated)
        XCTAssertEqual(approvedRes.receipt?.readbackValue?.doubleValue, 0.35)
        XCTAssertTrue(approvedRes.assistantMessage?.content.contains("35%") == true)
        XCTAssertTrue(approvedRes.assistantMessage?.content.contains("隔离夹具回读") == true)

        // --- Scenario 3c: Readback mismatch fixture -> NEVER claims success ---
        let mismatchScript = try createFixtureIosctl(in: tmp, mode: "mismatch")
        let mismatchAdapter = ControlAPIAdapter(iosctlPath: mismatchScript, executionLocality: .fixtureIsolated, verificationOverride: .fixtureTested)
        let mismatchReceipt = await mismatchAdapter.invoke(
            operation: "settings.set",
            parameters: ["setting": .string("brightness"), "value": .number(0.35)],
            requestID: UUID().uuidString,
            toolCallID: "tc-mismatch"
        )
        XCTAssertEqual(mismatchReceipt.status, .partial)
        XCTAssertEqual(mismatchReceipt.reason, "readback_tolerance_mismatch")

        // --- Scenario 3d: Timeout fixture -> outcome_unknown (NEVER auto-retried) ---
        let timeoutScript = try createFixtureIosctl(in: tmp, mode: "timeout")
        let timeoutAdapter = ControlAPIAdapter(iosctlPath: timeoutScript, timeoutSeconds: 0.3, executionLocality: .fixtureIsolated)
        let timeoutReceipt = await timeoutAdapter.invoke(
            operation: "settings.set",
            parameters: ["setting": .string("brightness"), "value": .number(0.35)],
            requestID: UUID().uuidString,
            toolCallID: "tc-timeout"
        )
        XCTAssertEqual(timeoutReceipt.status, .partial)
        XCTAssertEqual(timeoutReceipt.payload["outcome_unknown"]?.boolValue, true)
    }

    /// Host latency measurement across 50 warm local device.info queries (explicitly reported as host benchmark, not vPhone).
    func testHostLocalLatencyBaseline() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let bus = AgentEventBus()
        let health = RuntimeHealthChecker()
        let snap = health.captureSnapshot(daemonGenerationID: "gen_bench", ipcTransport: "local", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snap)
        let policy = PolicyEngine(deviceID: "dev_bench", daemonGenerationID: "gen_bench", store: store)

        try await store.saveProviderAuthorization(ProviderDataAuthorization(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            allowedCategories: [.ordinaryMessage, .minimalContext]
        ))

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
                appleAdapter: AppleFrameworksAdapter(healthChecker: health, daemonGenerationID: "gen_bench"),
                controlAdapter: ControlAPIAdapter(iosctlPath: nil),
                store: store
            ),
            healthChecker: health,
            daemonGenerationID: "gen_bench",
            flashClient: ScenarioFlashClient(),
            flashAPIKeyProvider: { "bench-key-123456" }
        )

        var persistSamples: [Double] = []
        var totalSamples: [Double] = []
        for i in 0..<50 {
            let res = try await orchestrator.submitMessage(
                SubmitMessageRequest(conversationID: "bench-conv", clientMessageID: "bench-\(i)", text: "这台手机的系统版本是多少？")
            )
            if let t1 = res.trace.t1PersistedMs { persistSamples.append(t1) }
            if let t10 = res.trace.t10UIPresentedMs { totalSamples.append(t10) }
        }
        persistSamples.sort()
        totalSamples.sort()
        let p50Persist = persistSamples[persistSamples.count / 2]
        let p95Total = totalSamples[Int(Double(totalSamples.count - 1) * 0.95)]
        print(String(format: "HOST_BENCHMARK (n=%d, non-iOS): T1_persist_P50=%.2fms T10_total_P95=%.2fms", totalSamples.count, p50Persist, p95Total))
        XCTAssertLessThan(p50Persist, 50.0)
        XCTAssertEqual(totalSamples.count, 50)
    }
}
