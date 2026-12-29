import Foundation
import XCTest
@testable import PersonalAgentContracts
@testable import PersonalAgentPlatform
@testable import PersonalAgentAdapters
@testable import PersonalAgentCore

/// Phase 2 Security Tests covering:
/// 1. P2 sensitive writes (`reminders.*`, `calendar.event_*`, `alarms.*`) ALWAYS require explicit per-action approval and NEVER qualify for pre-authorization
/// 2. Strict parameter validation (`additionalProperties = false`, required IDs, length/range bounds)
/// 3. Authorized-root read-only file access (`files.list`, `files.read`) blocking traversal, out-of-root paths, and symlink escapes at BOTH PolicyEngine and ExecutionBrokerEngine layers
final class Phase2SecurityTests: XCTestCase {

    func testP2SensitiveWritesAlwaysRequireApprovalAndRejectPreAuthorization() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let bus = AgentEventBus()
        let health = RuntimeHealthChecker()
        let snap = health.captureSnapshot(daemonGenerationID: "gen_p2", ipcTransport: "local", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snap)
        let policy = PolicyEngine(deviceID: "dev_p2", daemonGenerationID: "gen_p2", store: store)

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
                appleAdapter: AppleFrameworksAdapter(),
                controlAdapter: ControlAPIAdapter(iosctlPath: nil),
                store: store
            ),
            healthChecker: health,
            daemonGenerationID: "gen_p2"
        )

        // 1. Attempting to create a PreAuthorizationRule for ANY P2 or P3 op MUST fail (Spec §17.4)
        for forbiddenPreAuthOp in [
            ("reminders.create", "reminder_list:work"),
            ("calendar.event_create", "calendar:main"),
            ("alarms.create", "alarms.create"),
            ("settings.set", "settings.wifi")
        ] {
            let badRule = PreAuthorizationRule(
                userIdentity: "owner",
                deviceID: "dev_p2",
                operation: forbiddenPreAuthOp.0,
                targetResource: forbiddenPreAuthOp.1,
                expiresAt: Date().addingTimeInterval(3600)
            )
            do {
                _ = try await orchestrator.createPreAuthorization(badRule)
                XCTFail("Expected createPreAuthorization to reject \(forbiddenPreAuthOp.0)/\(forbiddenPreAuthOp.1)")
            } catch let err as IPCErrorPayload {
                XCTAssertTrue(err.code.hasPrefix("preauth_"))
            }
        }

        // 2. Even if someone manually injected a P2 rule directly into SQLite, PolicyEngine MUST still require per-action approval!
        try await store.savePreAuthorization(PreAuthorizationRule(
            userIdentity: "owner",
            deviceID: "dev_p2",
            operation: "reminders.create",
            targetResource: "reminder_list:list-1",
            activeStartHour: 0,
            activeEndHour: 24,
            maxExecutionsPerDay: 10,
            expiresAt: Date().addingTimeInterval(3600)
        ))

        let p2Proposals: [ActionProposal] = [
            ActionProposal(messageID: "m1", intent: "add reminder", targetCapability: "reminders.create", parameters: ["list_id": .string("list-1"), "title": .string("带雨伞")]),
            ActionProposal(messageID: "m2", intent: "complete reminder", targetCapability: "reminders.complete", parameters: ["reminder_id": .string("rem-1")]),
            ActionProposal(messageID: "m3", intent: "delete reminder", targetCapability: "reminders.delete", parameters: ["reminder_id": .string("rem-1")]),
            ActionProposal(messageID: "m4", intent: "create event", targetCapability: "calendar.event_create", parameters: ["calendar_id": .string("cal-1"), "title": .string("评审"), "start": .string("2026-12-30T09:00:00Z"), "end": .string("2026-12-30T10:00:00Z")]),
            ActionProposal(messageID: "m5", intent: "delete event", targetCapability: "calendar.event_delete", parameters: ["event_id": .string("ev-1")]),
            ActionProposal(messageID: "m6", intent: "create alarm", targetCapability: "alarms.create", parameters: ["hour": .integer(7), "minute": .integer(30), "title": .string("起床")]),
            ActionProposal(messageID: "m7", intent: "toggle alarm", targetCapability: "alarms.set_enabled", parameters: ["alarm_id": .string("alm-1"), "enabled": .bool(false)])
        ]

        for prop in p2Proposals {
            let dec = await policy.evaluateActionProposal(proposal: prop, taskID: "t-\(prop.messageID)", capability: nil)
            guard case .requireApproval(let risk, _, _, _, _) = dec else {
                XCTFail("Expected P2 requireApproval for \(prop.targetCapability), got \(dec)")
                continue
            }
            XCTAssertEqual(risk, .p2Sensitive)
        }

        // 3. Invalid P2 parameters MUST be rejected outright
        let badReminders = ActionProposal(messageID: "b1", intent: "missing list_id", targetCapability: "reminders.create", parameters: ["title": .string("无清单")])
        if case .deny = await policy.evaluateActionProposal(proposal: badReminders, taskID: "tb1", capability: nil) {} else {
            XCTFail("reminders.create without list_id must be denied")
        }

        let badAlarm = ActionProposal(messageID: "b2", intent: "bad hour", targetCapability: "alarms.create", parameters: ["hour": .integer(25), "minute": .integer(0)])
        if case .deny = await policy.evaluateActionProposal(proposal: badAlarm, taskID: "tb2", capability: nil) {} else {
            XCTFail("alarms.create with hour=25 must be denied")
        }
    }

    func testAuthorizedFileReadBlocksTraversalOutsidePathsAndSymlinkEscapesAtBothLayers() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-filesec-\(UUID().uuidString)")
        let authorizedDir = tmp.appendingPathComponent("authorized_docs")
        let secretDir = tmp.appendingPathComponent("private_secrets")
        try FileManager.default.createDirectory(at: authorizedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secretDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let safeFile = authorizedDir.appendingPathComponent("notes.txt")
        try "会议准备清单\n注意不要泄露 Bearer secret_token_abc123456789".write(to: safeFile, atomically: true, encoding: .utf8)

        let outsideFile = secretDir.appendingPathComponent("keychain_dump.txt")
        try "TOP_SECRET_OUTSIDE".write(to: outsideFile, atomically: true, encoding: .utf8)

        let escapeLink = authorizedDir.appendingPathComponent("escape_link.txt")
        try FileManager.default.createSymbolicLink(atPath: escapeLink.path, withDestinationPath: outsideFile.path)

        let store = try SQLiteStore(databasePath: ":memory:")
        let health = RuntimeHealthChecker()
        let snap = health.captureSnapshot(daemonGenerationID: "gen_fs", ipcTransport: "local", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snap)
        let policy = PolicyEngine(deviceID: "dev_fs", daemonGenerationID: "gen_fs", store: store, authorizedFileRoots: [authorizedDir.path])
        let broker = ExecutionBrokerEngine(
            policyEngine: policy,
            capabilityRegistry: registry,
            appleAdapter: AppleFrameworksAdapter(),
            controlAdapter: ControlAPIAdapter(iosctlPath: nil),
            store: store
        )

        // 1. Out-of-root absolute path -> denied by PolicyEngine
        let outsideDec = await policy.evaluateActionProposal(
            proposal: ActionProposal(messageID: "f1", intent: "read outside", targetCapability: "files.read", parameters: ["path": .string(outsideFile.path)]),
            taskID: "tf1",
            capability: nil
        )
        guard case .deny(let r1, let c1, _) = outsideDec else { XCTFail("Expected deny for outside file"); return }
        XCTAssertEqual(r1, .p3Forbidden)
        XCTAssertEqual(c1, "unauthorized_file_path")

        // 2. Traversal `..` -> denied by PolicyEngine
        let travDec = await policy.evaluateActionProposal(
            proposal: ActionProposal(messageID: "f2", intent: "traversal", targetCapability: "files.read", parameters: ["path": .string(authorizedDir.path + "/../private_secrets/keychain_dump.txt")]),
            taskID: "tf2",
            capability: nil
        )
        guard case .deny(let r2, let c2, _) = travDec else { XCTFail("Expected deny for traversal"); return }
        XCTAssertEqual(r2, .p3Forbidden)
        XCTAssertEqual(c2, "invalid_file_path")

        // 3. Symlink inside authorizedDir pointing outside -> denied by PolicyEngine!
        let symDec = await policy.evaluateActionProposal(
            proposal: ActionProposal(messageID: "f3", intent: "symlink escape", targetCapability: "files.read", parameters: ["path": .string(escapeLink.path)]),
            taskID: "tf3",
            capability: nil
        )
        guard case .deny(let r3, let c3, _) = symDec else { XCTFail("Expected deny for symlink escape"); return }
        XCTAssertEqual(r3, .p3Forbidden)
        XCTAssertEqual(c3, "unauthorized_file_path")

        // 4. Defense-in-depth inside ExecutionBrokerEngine even with a forged/minted permit pointing to symlink escape!
        let forgedParams: [String: JSONValue] = ["path": .string(escapeLink.path)]
        let forgedJSON = try JSONValue.object(forgedParams).canonicalJSONString()
        let forgedPermit = await policy.mintPermit(
            taskID: "tf4",
            operation: "files.read",
            normalizedParamsJSON: forgedJSON,
            targetResource: "file:\(escapeLink.path)",
            authSourceID: "test",
            authKind: "p0_readonly"
        )
        let brokerEscapeReceipt = await broker.execute(BrokerExecuteRequest(
            taskID: "tf4",
            operation: "files.read",
            parameters: forgedParams,
            permit: forgedPermit
        ))
        XCTAssertEqual(brokerEscapeReceipt.status, .error)
        XCTAssertEqual(brokerEscapeReceipt.reason, "broker_unauthorized_file_root_escape")

        // 5. Authorized files.list excludes escaping symlink and returns notes.txt
        let listProposal = ActionProposal(messageID: "f5", intent: "list docs", targetCapability: "files.list", parameters: ["path": .string(authorizedDir.path)])
        guard case .allow(_, let listPermit, let listNorm, _) = await policy.evaluateActionProposal(proposal: listProposal, taskID: "tf5", capability: nil) else {
            XCTFail("Expected files.list inside authorizedDir to be allowed")
            return
        }
        let listReceipt = await broker.execute(BrokerExecuteRequest(taskID: "tf5", operation: "files.list", parameters: listNorm, permit: listPermit))
        XCTAssertEqual(listReceipt.status, .verified)
        let entries = listReceipt.payload["entries"]?.arrayValue ?? []
        XCTAssertEqual(entries.count, 1, "Escaping symlink MUST be excluded from directory listing")
        XCTAssertEqual(entries.first?.objectValue?["name"]?.stringValue, "notes.txt")

        // 6. Authorized files.read succeeds AND redacts embedded Bearer token!
        let readProposal = ActionProposal(messageID: "f6", intent: "read notes", targetCapability: "files.read", parameters: ["path": .string(safeFile.path)])
        guard case .allow(_, let readPermit, let readNorm, _) = await policy.evaluateActionProposal(proposal: readProposal, taskID: "tf6", capability: nil) else {
            XCTFail("Expected files.read inside authorizedDir to be allowed")
            return
        }
        let readReceipt = await broker.execute(BrokerExecuteRequest(taskID: "tf6", operation: "files.read", parameters: readNorm, permit: readPermit))
        XCTAssertEqual(readReceipt.status, .verified)
        XCTAssertEqual(readReceipt.payload["secrets_redacted"]?.boolValue, true)
        let safeText = readReceipt.payload["content"]?.stringValue ?? ""
        XCTAssertTrue(safeText.contains("会议准备清单"))
        XCTAssertFalse(safeText.contains("secret_token_abc123456789"))
    }
}
