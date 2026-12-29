import Foundation
import XCTest
@testable import PersonalAgentContracts
@testable import PersonalAgentPlatform
@testable import PersonalAgentAdapters
@testable import PersonalAgentCore
@testable import PersonalAgentIPC

/// Comprehensive Security & Privacy test suite covering Spec §27.3 and §27.5.
final class SecurityTests: XCTestCase {

    func testForbiddenP3ToolsAndInvalidParamsBlocked() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let policy = PolicyEngine(deviceID: "dev_sec", daemonGenerationID: "gen_1", store: store)

        let forbiddenOps = [
            "shell.exec", "root.shell", "bash.run", "sudo.command",
            "keychain.extract", "password.autofill", "lockscreen.bypass",
            "payment.confirm", "dlopen.load", "arbitrary.unknown"
        ]
        for op in forbiddenOps {
            let decision = await policy.evaluateActionProposal(
                proposal: ActionProposal(messageID: "m", intent: op, targetCapability: op),
                taskID: "t1",
                capability: nil
            )
            guard case .deny(let risk, _, _) = decision else {
                XCTFail("Expected P3 denial for \(op), got \(decision)")
                continue
            }
            XCTAssertEqual(risk, .p3Forbidden)
        }

        // Read-only network toggle writes -> P3 denied (Spec §8.4)
        for netSetting in ["wifi", "bluetooth", "airplane"] {
            let dec = await policy.evaluateActionProposal(
                proposal: ActionProposal(
                    messageID: "m",
                    intent: "disable \(netSetting)",
                    targetCapability: "settings.set",
                    parameters: ["setting": .string(netSetting), "value": .bool(false)]
                ),
                taskID: "t2",
                capability: nil
            )
            guard case .deny(let risk, let code, _) = dec else {
                XCTFail("Expected denial for \(netSetting) write")
                continue
            }
            XCTAssertEqual(risk, .p3Forbidden)
            XCTAssertEqual(code, "read_only_setting")
        }

        // Out-of-range brightness and extra parameters rejected
        for badVal in [-0.1, 1.05, Double.nan, Double.infinity] {
            let dec = await policy.evaluateActionProposal(
                proposal: ActionProposal(
                    messageID: "m",
                    intent: "bad brightness",
                    targetCapability: "settings.set",
                    parameters: ["setting": .string("brightness"), "value": .number(badVal)]
                ),
                taskID: "t3",
                capability: nil
            )
            guard case .deny = dec else {
                XCTFail("Expected out-of-range denial for \(badVal)")
                continue
            }
        }

        let extraParam = await policy.evaluateActionProposal(
            proposal: ActionProposal(
                messageID: "m",
                intent: "extra param",
                targetCapability: "settings.set",
                parameters: ["setting": .string("brightness"), "value": .number(0.5), "shell": .string("id")]
            ),
            taskID: "t4",
            capability: nil
        )
        guard case .deny = extraParam else {
            XCTFail("Expected extra unknown parameter denial")
            return
        }
    }

    func testPermitTamperingReplayExpiryAndGenerationRotationRejected() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let key = CryptoUtilities.randomBytes(count: 32)
        let policy1 = PolicyEngine(deviceID: "dev_sec", daemonGenerationID: "gen_A", permitSigningKey: key, store: store)

        let canonical = try JSONValue.object(["setting": .string("brightness"), "value": .number(0.35)]).canonicalJSONString()
        let permit = await policy1.mintPermit(
            taskID: "task-1",
            operation: "settings.set",
            normalizedParamsJSON: canonical,
            targetResource: "settings.brightness",
            authSourceID: "apr-1",
            authKind: "user_approval",
            ttlSeconds: 60
        )

        // 1. Mutated parameters after approval MUST be rejected (Spec §17.7, §27.2)
        let mutatedJSON = try JSONValue.object(["setting": .string("brightness"), "value": .number(0.95)]).canonicalJSONString()
        let mutatedCheck = await policy1.validateAndConsumePermit(
            permit,
            expectedTaskID: "task-1",
            expectedOperation: "settings.set",
            expectedNormalizedParamsJSON: mutatedJSON
        )
        XCTAssertEqual(mutatedCheck, .rejected(code: "permit_params_mutated", reason: "参数已变更，原执行授权立即失效。"))

        // 2. Expired permit MUST be rejected
        let expiredCheck = await policy1.validateAndConsumePermit(
            permit,
            expectedTaskID: "task-1",
            expectedOperation: "settings.set",
            expectedNormalizedParamsJSON: canonical,
            now: Date().addingTimeInterval(120)
        )
        guard case .rejected(let expCode, _) = expiredCheck else {
            XCTFail("Expected permit_expired")
            return
        }
        XCTAssertEqual(expCode, "permit_expired")

        // 3. First valid use succeeds; immediate replay MUST fail!
        let firstUse = await policy1.validateAndConsumePermit(
            permit,
            expectedTaskID: "task-1",
            expectedOperation: "settings.set",
            expectedNormalizedParamsJSON: canonical
        )
        XCTAssertEqual(firstUse, .valid)

        let replayUse = await policy1.validateAndConsumePermit(
            permit,
            expectedTaskID: "task-1",
            expectedOperation: "settings.set",
            expectedNormalizedParamsJSON: canonical
        )
        guard case .rejected(let repCode, _) = replayUse else {
            XCTFail("Expected permit_replayed")
            return
        }
        XCTAssertEqual(repCode, "permit_replayed")

        // 4. Daemon restart rotates generation ID -> prior permit rejected!
        let policyAfterRestart = PolicyEngine(deviceID: "dev_sec", daemonGenerationID: "gen_B", permitSigningKey: key, store: store)
        let freshPermitGenA = await policy1.mintPermit(
            taskID: "task-2",
            operation: "settings.set",
            normalizedParamsJSON: canonical,
            targetResource: "settings.brightness",
            authSourceID: "apr-2",
            authKind: "user_approval"
        )
        let staleGenCheck = await policyAfterRestart.validateAndConsumePermit(
            freshPermitGenA,
            expectedTaskID: "task-2",
            expectedOperation: "settings.set",
            expectedNormalizedParamsJSON: canonical
        )
        guard case .rejected(let genCode, _) = staleGenCheck else {
            XCTFail("Expected permit_generation_stale")
            return
        }
        XCTAssertEqual(genCode, "permit_generation_stale")
    }

    func testLockScreenAndPreAuthorizationRevocationBoundaries() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let policy = PolicyEngine(deviceID: "dev_lock", daemonGenerationID: "gen_1", store: store)

        let rule = PreAuthorizationRule(
            userIdentity: "owner",
            deviceID: "dev_lock",
            operation: "settings.set",
            targetResource: "settings.brightness",
            minNumericValue: 0.1,
            maxNumericValue: 0.5,
            activeStartHour: 0,
            activeEndHour: 24,
            maxExecutionsPerDay: 5,
            expiresAt: Date().addingTimeInterval(3600),
            allowWhileLocked: false
        )
        try await store.savePreAuthorization(rule)

        let proposal = ActionProposal(
            messageID: "m1",
            intent: "set brightness 35%",
            targetCapability: "settings.set",
            parameters: ["setting": .string("brightness"), "value": .number(0.35)]
        )

        // Unlocked within bounds -> allowed via pre-auth
        let allowed = await policy.evaluateActionProposal(proposal: proposal, taskID: "t1", capability: nil)
        guard case .allow = allowed else {
            XCTFail("Expected pre-authorized allow while unlocked, got \(allowed)")
            return
        }

        // Out of pre-auth bounds (0.80 > 0.50) -> requires per-action user confirmation!
        let outOfRuleBounds = ActionProposal(
            messageID: "m2",
            intent: "set brightness 80%",
            targetCapability: "settings.set",
            parameters: ["setting": .string("brightness"), "value": .number(0.80)]
        )
        let needsConfirm = await policy.evaluateActionProposal(proposal: outOfRuleBounds, taskID: "t2", capability: nil)
        guard case .requireApproval = needsConfirm else {
            XCTFail("Expected requireApproval outside pre-auth bounds, got \(needsConfirm)")
            return
        }

        // Locked device with allowWhileLocked=false -> denied!
        await policy.setDeviceLocked(true)
        let deniedLocked = await policy.evaluateActionProposal(proposal: proposal, taskID: "t3", capability: nil)
        guard case .deny(_, let lockCode, _) = deniedLocked else {
            XCTFail("Expected device_locked denial, got \(deniedLocked)")
            return
        }
        XCTAssertEqual(lockCode, "device_locked")

        // Unlock and revoke rule -> immediately falls back to requireApproval!
        await policy.setDeviceLocked(false)
        _ = try await store.revokePreAuthorization(id: rule.id)
        let afterRevoke = await policy.evaluateActionProposal(proposal: proposal, taskID: "t4", capability: nil)
        guard case .requireApproval = afterRevoke else {
            XCTFail("Expected requireApproval immediately after revocation, got \(afterRevoke)")
            return
        }
    }

    func testOutboundPrivacyConsentProviderSwitchAndEmbeddedSecretBlocking() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let policy = PolicyEngine(deviceID: "dev_priv", daemonGenerationID: "gen_1", store: store)

        // 1. No consent yet -> denied
        let unconsented = await policy.evaluateOutboundSharing(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            requestedCategories: [.ordinaryMessage],
            rawUserMessage: "你好",
            localOnlyRequested: false
        )
        guard case .denied(let c1, _) = unconsented else { XCTFail("Expected provider_not_authorized"); return }
        XCTAssertEqual(c1, "provider_not_authorized")

        // 2. Grant consent for deepseek/deepseek-chat ordinaryMessage only
        try await store.saveProviderAuthorization(ProviderDataAuthorization(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            allowedCategories: [.ordinaryMessage, .minimalContext]
        ))

        // Ordinary message allowed
        let ok = await policy.evaluateOutboundSharing(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            requestedCategories: [.ordinaryMessage, .minimalContext],
            rawUserMessage: "今天天气如何？",
            localOnlyRequested: false
        )
        XCTAssertEqual(ok, .allowed)

        // 3. Switching provider without re-consent MUST be blocked (Spec §14.1, §27.3)
        let switched = await policy.evaluateOutboundSharing(
            providerID: "other-cloud",
            modelID: "other-flash",
            requestedCategories: [.ordinaryMessage],
            rawUserMessage: "你好",
            localOnlyRequested: false
        )
        guard case .denied(let cSwitch, _) = switched else { XCTFail("Expected provider_not_authorized on switch"); return }
        XCTAssertEqual(cSwitch, "provider_not_authorized")

        // 4. Unconsented private calendar category blocked
        let calBlocked = await policy.evaluateOutboundSharing(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            requestedCategories: [.ordinaryMessage, .privateCalendar],
            rawUserMessage: "看看我的日历",
            localOnlyRequested: false
        )
        guard case .denied(let cCal, _) = calBlocked else { XCTFail("Expected data_category_not_authorized"); return }
        XCTAssertEqual(cCal, "data_category_not_authorized")

        // 5. Hard-blocked API keys / pairing credentials ALWAYS blocked
        let secretCat = await policy.evaluateOutboundSharing(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            requestedCategories: [.apiKeys],
            rawUserMessage: "hi",
            localOnlyRequested: false
        )
        guard case .denied(let cHard, _) = secretCat else { XCTFail("Expected hard_blocked_category"); return }
        XCTAssertEqual(cHard, "hard_blocked_category")

        // 6. Embedded API key in user message caught locally BEFORE cloud submission (Spec §14.3)
        let embeddedSecret = await policy.evaluateOutboundSharing(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            requestedCategories: [.ordinaryMessage],
            rawUserMessage: "帮我保存这个密钥 sk-prod_secret_1234567890abcdef",
            localOnlyRequested: false
        )
        guard case .denied(let cEmb, _) = embeddedSecret else { XCTFail("Expected embedded_secret_detected"); return }
        XCTAssertEqual(cEmb, "embedded_secret_detected")

        // 7. Local-only mode blocks external provider
        let localOnly = await policy.evaluateOutboundSharing(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            requestedCategories: [.ordinaryMessage],
            rawUserMessage: "你好",
            localOnlyRequested: true
        )
        guard case .denied(let cLoc, _) = localOnly else { XCTFail("Expected local_only_mode"); return }
        XCTAssertEqual(cLoc, "local_only_mode")
    }

    func testUnauthenticatedIPCAndDirectExecuteToolOnAgentdRejected() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-ipc-sec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let genID = "gen_sec_test"
        let store = try SQLiteStore(databasePath: ":memory:")
        let eventBus = AgentEventBus()
        let health = RuntimeHealthChecker()
        let snap = health.captureSnapshot(daemonGenerationID: genID, ipcTransport: "protected_unix_domain_socket", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snap)
        let policy = PolicyEngine(deviceID: "dev_s", daemonGenerationID: genID, store: store)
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
            daemonGenerationID: genID
        )

        let realSecret = Data("real-secret-0123456789abcdef0123456789abcdef0123456789abcdef0123".utf8)
        let wrongSecret = Data("wrong-secret-0123456789abcdef0123456789abcdef0123456789abcdef012".utf8)
        let sockPath = tmp.appendingPathComponent("run/agentd.sock").path
        let auth = IPCAuthenticator(sharedSecret: realSecret, daemonGenerationID: genID)
        let server = UnixDomainSocketIPCServer(
            socketPath: sockPath,
            authenticator: auth,
            handler: AgentIPCRouter.makeDaemonHandler(orchestrator: orchestrator)
        )
        try server.start()
        defer { server.stop() }

        // 1. Client with wrong HMAC secret MUST fail authentication (even with matching UID!)
        let attacker = UnixDomainSocketIPCClient(socketPath: sockPath, clientName: "rogue-uid501-process", sharedSecret: wrongSecret)
        do {
            try await attacker.authenticate()
            XCTFail("Rogue process with wrong shared secret should NOT authenticate")
        } catch let err as IPCErrorPayload {
            XCTAssertEqual(err.code, "auth_failed")
        }

        // 2. Unauthenticated raw request without sessionToken rejected
        let rawResp = try await attacker.sendEnvelope(IPCRequestEnvelope(method: .getDiagnostics, sessionToken: nil, payloadJSON: "{}"))
        XCTAssertFalse(rawResp.ok)
        XCTAssertEqual(rawResp.error?.code, "unauthenticated")

        // 3. Even authenticated app client CANNOT call ExecuteTool directly on agentd
        let appClient = UnixDomainSocketIPCClient(socketPath: sockPath, clientName: "PersonalAgentApp", sharedSecret: realSecret)
        do {
            let _: BrokerExecuteResponse = try await appClient.call(
                .executeTool,
                payload: BrokerExecuteRequest(taskID: "t", operation: "device.info")
            )
            XCTFail("ExecuteTool must be rejected on agentd")
        } catch let err as IPCErrorPayload {
            XCTAssertEqual(err.code, "forbidden_on_agentd")
        }
    }
}
