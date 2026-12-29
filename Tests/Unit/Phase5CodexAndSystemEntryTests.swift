import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import PersonalAgentContracts
@testable import PersonalAgentPlatform
@testable import PersonalAgentAdapters
@testable import PersonalAgentCore

/// Phase 5 Unit Tests covering:
/// 1. `CodexEntitlementAuditor` & `CodexWireProtocol` (Spec §11.4, §11.5)
/// 2. `CodexExecutionGateway` isolation gate, reviewable task bundle fallback, autonomous publish blocking,
///    workspace containment, and isolated mock `codex exec --json` execution + `threadID/turnID` mapping
/// 3. `SystemEntryGateway` (Siri/App Intents/Widget/Live Activity) + `LocalModelRuntimeGateway` honesty
final class Phase5CodexAndSystemEntryTests: XCTestCase {

    func testCodexEntitlementAuditorAndJSONRPCWireProtocol() throws {
        let communityPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
            <key>platform-application</key><true/>
            <key>com.apple.private.security.no-sandbox</key><true/>
            <key>com.apple.private.security.storage.AppBundles</key><true/>
            <key>com.apple.private.security.storage.AppDataContainers</key><true/>
        </dict></plist>
        """
        // Even if someone mistakenly passes enforceableOSIsolationProven=true, dangerous entitlements MUST block auto-exec!
        let badReport = CodexEntitlementAuditor.auditEntitlementsXML(
            communityPlist,
            binaryPath: "/usr/local/bin/codex",
            enforceableOSIsolationProven: true
        )
        XCTAssertEqual(badReport.dangerousEntitlementsFound.count, 4)
        XCTAssertFalse(badReport.automatedExecutionAllowed)

        // Clean plist WITHOUT OS isolation proof MUST STILL block auto-exec (Spec §11.5: UID 501 alone is insufficient!)
        let cleanPlist = "<plist version=\"1.0\"><dict><key>com.apple.security.network.client</key><true/></dict></plist>"
        let unprovenReport = CodexEntitlementAuditor.auditEntitlementsXML(
            cleanPlist,
            binaryPath: "/usr/local/bin/codex",
            enforceableOSIsolationProven: false
        )
        XCTAssertTrue(unprovenReport.dangerousEntitlementsFound.isEmpty)
        XCTAssertFalse(unprovenReport.automatedExecutionAllowed)

        // Clean plist WITH proven OS isolation allows scoped execution
        let provenReport = CodexEntitlementAuditor.auditEntitlementsXML(
            cleanPlist,
            binaryPath: "/usr/local/bin/codex",
            enforceableOSIsolationProven: true
        )
        XCTAssertTrue(provenReport.automatedExecutionAllowed)

        // Verify JSON-RPC 2.0 NDJSON framing for all 6 Spec §11.4 Codex App Server methods
        for method in CodexAppServerMethod.allCases {
            let line = try CodexWireProtocol.makeJSONRPCRequest(
                id: "rpc-\(method.rawValue)",
                method: method,
                params: ["workspace": .string("/tmp/repo")]
            )
            XCTAssertEqual(line.last, 0x0A, "App Server stdio frames must be newline-delimited")
            let obj = try JSONSerialization.jsonObject(with: line) as? [String: Any]
            XCTAssertEqual(obj?["jsonrpc"] as? String, "2.0")
            XCTAssertEqual(obj?["method"] as? String, method.rawValue)
        }
    }

    func testCodexGatewayIsolationGateBundleFallbackWorkspaceContainmentAndIsolatedExec() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-p5-codex-\(UUID().uuidString)")
        let workspaceRoot = tmp.appendingPathComponent("allowed-workspaces", isDirectory: true)
        let repoDir = workspaceRoot.appendingPathComponent("demo-repo", isDirectory: true)
        let outsideDir = tmp.appendingPathComponent("outside-secret-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let markerFile = tmp.appendingPathComponent("codex-was-spawned.marker")
        let mockCodex = tmp.appendingPathComponent("mock-codex")
        let script = """
#!/usr/bin/env python3
import json, os, stat, sys
with open(\(String(reflecting: markerFile.path)), "w") as f:
    f.write("spawned")
home = os.environ.get("HOME", "")
mode = stat.S_IMODE(os.stat(home).st_mode) if home and os.path.exists(home) else 0
leaked = [k for k in ["FLASH_API_KEY", "DOTS_BRIDGE_API_KEY", "IRB_PAIRING_SECRET", "SSH_AUTH_SOCK"] if k in os.environ]
print(json.dumps({"type": "thread.started", "thread_id": "thr_demo_01", "turn_id": "turn_01"}))
print("non-json-banner-line")
print(json.dumps({"type": "turn.completed", "thread_id": "thr_demo_01", "turn_id": "turn_01", "diff_summary": "+12 -3 (2 files)", "tests_passed": True, "message": f"ok leaked={len(leaked)} mode={oct(mode)} argv0={sys.argv[1] if len(sys.argv)>1 else ''}"}))
"""
        try script.write(to: mockCodex, atomically: true, encoding: .utf8)
        _ = chmod(mockCodex.path, mode_t(0o755))

        let gateway = CodexExecutionGateway(baseWorkDirectory: tmp.path, runtimePATH: "/usr/bin:/bin")

        // 1. Autonomous git push / PR merge / release MUST be denied immediately (Spec §11.4)
        let provenAudit = CodexIsolationAuditReport(
            binaryPath: mockCodex.path,
            dangerousEntitlementsFound: [],
            enforceableOSIsolationProven: true,
            summary: "Proven isolated test harness"
        )
        let pushSpec = CodexDevelopmentTaskSpec(
            localTaskID: "task-push",
            repositoryPath: repoDir.path,
            branchName: "feat/test",
            taskDescription: "Fix bug and push",
            writableWorkspaceRoot: workspaceRoot.path,
            allowGitPush: true
        )
        if case .deniedPolicy(let code, _) = await gateway.submitDevelopmentTask(pushSpec, auditReport: provenAudit, executablePath: mockCodex.path) {
            XCTAssertEqual(code, "codex_autonomous_publish_forbidden")
        } else {
            XCTFail("allowGitPush=true must be denied")
        }

        // 2. Repository outside writableWorkspaceRoot MUST be blocked
        let escapeSpec = CodexDevelopmentTaskSpec(
            localTaskID: "task-escape",
            repositoryPath: outsideDir.path,
            branchName: "feat/escape",
            taskDescription: "Read outside repo",
            writableWorkspaceRoot: workspaceRoot.path
        )
        if case .deniedPolicy(let code, _) = await gateway.submitDevelopmentTask(escapeSpec, auditReport: provenAudit, executablePath: mockCodex.path) {
            XCTAssertEqual(code, "codex_workspace_escape_blocked")
        } else {
            XCTFail("Workspace escape must be blocked")
        }

        // 3. Unproven / no-sandbox audit MUST fall back to ReviewableTaskBundle WITHOUT spawning binary (Spec §11.5)
        let unsafeAudit = CodexEntitlementAuditor.auditEntitlementsXML(
            "<key>com.apple.private.security.no-sandbox</key><true/>",
            binaryPath: mockCodex.path,
            enforceableOSIsolationProven: false
        )
        let normalSpec = CodexDevelopmentTaskSpec(
            localTaskID: "task-codex-1",
            repositoryPath: repoDir.path,
            branchName: "fix/parser",
            taskDescription: "Repair URL parser edge case and add unit tests",
            writableWorkspaceRoot: workspaceRoot.path
        )
        let bundleOutcome = await gateway.submitDevelopmentTask(normalSpec, auditReport: unsafeAudit, executablePath: mockCodex.path)
        guard case .reviewableBundleOnly(let bundle) = bundleOutcome else {
            XCTFail("Expected reviewableBundleOnly when isolation is unproven, got \(bundleOutcome)")
            return
        }
        XCTAssertEqual(bundle.localTaskID, "task-codex-1")
        XCTAssertTrue(bundle.blockedAutomaticActions.contains("codex_automated_execution"))
        XCTAssertTrue(bundle.blockedAutomaticActions.contains("git_push"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: markerFile.path), "Codex binary MUST NOT spawn when isolation fails")
        let activeAfterBlocked = await gateway.activeProcessCount
        XCTAssertEqual(activeAfterBlocked, 0)

        // 4. ONLY when isolation proof passes does isolated `codex exec --json` run & persist TaskID <-> ThreadID/TurnID mapping
        let execOutcome = await gateway.submitDevelopmentTask(normalSpec, auditReport: provenAudit, executablePath: mockCodex.path)
        guard case .executed(let summary) = execOutcome else {
            XCTFail("Expected executed summary with proven isolation, got \(execOutcome)")
            return
        }
        XCTAssertEqual(summary.exitCode, 0)
        XCTAssertEqual(summary.threadID, "thr_demo_01")
        XCTAssertEqual(summary.turnID, "turn_01")
        XCTAssertEqual(summary.diffSummary, "+12 -3 (2 files)")
        XCTAssertEqual(summary.testsPassed, true)
        XCTAssertEqual(summary.events.count, 3)
        XCTAssertEqual(summary.events[1].type, "non_json")
        XCTAssertTrue(summary.events[2].message?.contains("leaked=0 mode=0o700 argv0=exec") == true)

        let mapping = await gateway.mapping(forLocalTaskID: "task-codex-1")
        XCTAssertEqual(mapping?.threadID, "thr_demo_01")
        XCTAssertEqual(mapping?.turnID, "turn_01")
        let activeAfterExec = await gateway.activeProcessCount
        XCTAssertEqual(activeAfterExec, 0)
    }

    func testSystemEntryGatewayLiveActivityAndLocalModelHonesty() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let bus = AgentEventBus()
        let health = RuntimeHealthChecker()
        let snap = health.captureSnapshot(daemonGenerationID: "gen_p5", ipcTransport: "local", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snap)
        let policy = PolicyEngine(deviceID: "dev_p5", daemonGenerationID: "gen_p5", store: store)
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
            daemonGenerationID: "gen_p5",
            flashClient: nil // offline / no cloud model!
        )

        // 1. LocalModelRuntimeGateway reports honest availability states (Spec §4.3, §31)
        let initialAvail = await orchestrator.evaluateLocalModelAvailability()
        if case .unconfigured(let explanation) = initialAvail {
            XCTAssertTrue(explanation.contains("不宣称任意自然语言理解"))
        } else {
            XCTFail("Expected unconfigured initially")
        }

        await orchestrator.localModelGateway.configure(profile: LocalModelProfile(
            modelID: "qwen-local-1.5b",
            engineName: "mlx-ios",
            modelPath: "/var/mobile/models/qwen.gguf",
            estimatedPeakMemoryMB: 850,
            supportsStructuredJSON: true,
            deviceVerified: false
        ))
        if case .unverifiedOnDevice = await orchestrator.evaluateLocalModelAvailability() {} else {
            XCTFail("Unverified local model must report unverifiedOnDevice")
        }

        await orchestrator.localModelGateway.configure(profile: LocalModelProfile(
            modelID: "qwen-local-7b",
            engineName: "mlx-ios",
            modelPath: "/var/mobile/models/qwen7b.gguf",
            estimatedPeakMemoryMB: 2400,
            supportsStructuredJSON: true,
            deviceVerified: true
        ))
        if case .memoryBudgetExceeded(_, let maxAllowed) = await orchestrator.evaluateLocalModelAvailability() {
            XCTAssertEqual(maxAllowed, 1024)
        } else {
            XCTFail("Oversized local model must report memoryBudgetExceeded")
        }

        // 2. Siri Native Bridge deterministic P0 read runs through agentd (NEVER root OpenCode!) even offline
        let siriRead = try await orchestrator.handleSystemEntry(SystemEntryInvocation(
            source: .siriNativeBridge,
            utterance: "查看设备信息",
            isDeviceLocked: false,
            localOnly: true
        ))
        XCTAssertTrue(siriRead.routedViaAgentd)
        XCTAssertFalse(siriRead.directRootBackendUsed)
        XCTAssertFalse(siriRead.requiresAppOpenForApproval)
        XCTAssertEqual(siriRead.taskState, .succeeded)

        // 3. App Intent open-ended offline request honestly refuses instead of fabricating NLU
        let intentOffline = try await orchestrator.handleSystemEntry(SystemEntryInvocation(
            source: .appIntent,
            utterance: "帮我构思一份下季度的市场策略报告",
            isDeviceLocked: true,
            localOnly: true
        ))
        XCTAssertTrue(intentOffline.routedViaAgentd)
        XCTAssertFalse(intentOffline.directRootBackendUsed)
        XCTAssertEqual(intentOffline.spokenSummary, intentOffline.lockScreenSafeSummary, "Locked screen MUST use privacy-safe summary")
        XCTAssertEqual(intentOffline.taskState, .failed)

        // 4. Live Activity / Widget snapshot keeps lock-screen text strictly free of private task details
        try await store.upsertConversation(ConversationRecord(id: "conv-la", title: "Private Medical Chat"))
        try await store.upsertMessage(MessageRecord(id: "msg-la", conversationID: "conv-la", clientMessageID: "cmsg-la", source: .user, content: "预约肿瘤科复查"))
        try await store.upsertTask(TaskRecord(
            id: "task-la-1",
            conversationID: "conv-la",
            initiatingMessageID: "msg-la",
            idempotencyKey: "idem-la-1",
            title: "预约肿瘤科复查",
            goal: "预约肿瘤科复查",
            state: .waitingExternal,
            executor: .dot
        ))
        let laSnap = try await orchestrator.buildLiveActivitySnapshot()
        XCTAssertEqual(laSnap.activeTaskCount, 1)
        XCTAssertEqual(laSnap.waitingDotTaskCount, 1)
        XCTAssertTrue(laSnap.unlockedBannerText.contains("预约肿瘤科复查"))
        XCTAssertFalse(laSnap.lockScreenSafeText.contains("肿瘤科"), "Live Activity lock-screen text MUST NOT leak private medical details")
    }
}
