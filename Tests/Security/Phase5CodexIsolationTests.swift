import Foundation
import XCTest
@testable import PersonalAgentContracts
@testable import PersonalAgentPlatform
@testable import PersonalAgentAdapters
@testable import PersonalAgentCore

/// Mock Flash client proposing a P1 brightness write to test Siri Native Bridge authorization & lock-screen gates.
private final class Phase5SiriWriteFlashClient: FlashModelClientProtocol, @unchecked Sendable {
    let config = FlashProviderConfig(providerID: "deepseek", baseURL: "https://api.deepseek.com", modelID: "deepseek-chat")

    func completeDecision(
        messages: [FlashMessage],
        userMessageID: String,
        apiKey: String,
        onAnswerDelta: (@Sendable (String) async -> Void)?
    ) async throws -> FlashCompletionResult {
        let proposal = ActionProposal(
            messageID: userMessageID,
            intent: "set brightness via siri",
            targetCapability: "settings.set",
            parameters: ["setting": .string("brightness"), "value": .number(0.2)]
        )
        return FlashCompletionResult(
            rawContent: "",
            decision: StructuredDecision(kind: .proposeAction, actionProposal: proposal),
            modelID: config.modelID,
            providerID: config.providerID,
            firstTokenLatencyMs: 2.0,
            totalLatencyMs: 6.0,
            streamed: false
        )
    }
}

/// Phase 5 Security Tests covering:
/// 1. Binary-level embedded entitlement scanning (`CodexEntitlementAuditor.auditBinary`, Spec §11.5)
/// 2. Siri Native Bridge write governance through `agentd` (unlocked pauses for approval; locked screen denies outright; zero direct root backend bypass)
final class Phase5CodexIsolationTests: XCTestCase {

    func testAuditBinaryDetectsEmbeddedNoSandboxEntitlementInMachOBytes() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-p5-bin-audit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fakeBin = tmp.appendingPathComponent("codex-community-roothide")
        var blob = Data([0xCF, 0xFA, 0xED, 0xFE, 0x00, 0x00, 0x00, 0x00])
        blob.append(Data("<plist><dict><key>com.apple.private.security.no-sandbox</key><true/><key>platform-application</key><true/></dict></plist>".utf8))
        try blob.write(to: fakeBin)

        let report = CodexEntitlementAuditor.auditBinary(atPath: fakeBin.path, enforceableOSIsolationProven: true)
        XCTAssertFalse(report.automatedExecutionAllowed)
        XCTAssertTrue(report.dangerousEntitlementsFound.contains(.noSandbox))
        XCTAssertTrue(report.dangerousEntitlementsFound.contains(.platformApplication))
    }

    func testSiriNativeBridgeWriteRequiresApprovalUnlockedAndBlocksWhenLocked() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let bus = AgentEventBus()
        let health = RuntimeHealthChecker()
        let snap = health.captureSnapshot(daemonGenerationID: "gen_siri", ipcTransport: "local", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snap)
        // Enable brightness fixture capability so PolicyEngine evaluates P1 write authorization & lock gate
        if var cap = await registry.lookup(operation: "settings.set", subSetting: "brightness") {
            cap.flags.available = true
            cap.flags.unsupported = false
            cap.flags.authorized = true
            cap.flags.deviceVerified = true
            await registry.upsert(cap)
        }

        let policy = PolicyEngine(deviceID: "dev_siri", daemonGenerationID: "gen_siri", store: store)
        let broker = ExecutionBrokerEngine(
            policyEngine: policy,
            capabilityRegistry: registry,
            appleAdapter: AppleFrameworksAdapter(),
            controlAdapter: ControlAPIAdapter(iosctlPath: nil),
            store: store
        )
        let flash = Phase5SiriWriteFlashClient()
        try await store.saveProviderAuthorization(ProviderDataAuthorization(
            providerID: flash.config.providerID,
            modelID: flash.config.modelID,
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
            brokerEngine: broker,
            healthChecker: health,
            daemonGenerationID: "gen_siri",
            flashClient: flash,
            flashAPIKeyProvider: { "mock-flash-key" }
        )

        // 1. Unlocked Siri P1 write MUST pause for explicit app confirmation (NEVER auto-executes via root OpenCode!)
        let unlockedResp = try await orchestrator.handleSystemEntry(SystemEntryInvocation(
            source: .siriNativeBridge,
            utterance: "把屏幕亮度调到 20%",
            isDeviceLocked: false
        ))
        XCTAssertTrue(unlockedResp.routedViaAgentd)
        XCTAssertFalse(unlockedResp.directRootBackendUsed)
        XCTAssertTrue(unlockedResp.requiresAppOpenForApproval)
        XCTAssertNotNil(unlockedResp.pendingApprovalID)
        XCTAssertEqual(unlockedResp.taskState, .awaitingApproval)
        let unlockedReceipts = try await store.listReceipts(taskID: try XCTUnwrap(unlockedResp.taskID))
        XCTAssertTrue(unlockedReceipts.isEmpty, "Siri write must not execute before user approval")

        // 2. Locked-screen Siri P1 write MUST be denied outright by PolicyEngine lock-screen gate
        let lockedResp = try await orchestrator.handleSystemEntry(SystemEntryInvocation(
            source: .siriNativeBridge,
            utterance: "锁屏状态下把亮度调到 20%",
            isDeviceLocked: true
        ))
        XCTAssertTrue(lockedResp.routedViaAgentd)
        XCTAssertFalse(lockedResp.directRootBackendUsed)
        XCTAssertFalse(lockedResp.requiresAppOpenForApproval)
        XCTAssertEqual(lockedResp.taskState, .failed)
        let lockedReceipts = try await store.listReceipts(taskID: try XCTUnwrap(lockedResp.taskID))
        XCTAssertTrue(lockedReceipts.isEmpty, "Locked Siri invocation must produce zero side-effect receipts")

        // Policy lock state cleanly restored after locked invocation
        let stillLocked = await policy.isDeviceLocked()
        XCTAssertFalse(stillLocked)

        // Verify diagnostics still report 0 idle OpenCode & 0 idle Codex processes
        let diag = await orchestrator.getDiagnostics()
        XCTAssertEqual(diag.openCodeRunningProcesses, 0)
        XCTAssertEqual(diag.codexRunningProcesses, 0)
    }
}
