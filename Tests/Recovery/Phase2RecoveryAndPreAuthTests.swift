import Foundation
import XCTest
@testable import PersonalAgentContracts
@testable import PersonalAgentPlatform
@testable import PersonalAgentAdapters
@testable import PersonalAgentCore

/// Controllable stateful broker stub for deterministic `UnknownReconciler` (Spec §15.2)
/// and `PreAuthorizationRuleRunner` (Spec §17.6) state-machine testing.
private actor StatefulSettingsBroker: ExecutionBrokerProtocol {
    var currentValues: [String: Double]
    var failReads: Bool = false
    var failWrites: Bool = false
    var readCalls: Int = 0
    var writeCalls: Int = 0

    init(initialValues: [String: Double] = ["brightness": 0.50, "volume": 0.65]) {
        self.currentValues = initialValues
    }

    func setValue(_ setting: String, to val: Double) { currentValues[setting] = val }
    func setFailReads(_ fail: Bool) { failReads = fail }
    func setFailWrites(_ fail: Bool) { failWrites = fail }

    func execute(_ request: BrokerExecuteRequest) async -> ExecutionReceipt {
        let setting = request.parameters["setting"]?.stringValue ?? "volume"
        if request.operation == "settings.get" {
            readCalls += 1
            if failReads {
                return ExecutionReceipt(
                    toolCallID: UUID().uuidString,
                    requestID: request.requestID,
                    operation: request.operation,
                    backend: .controlAPI,
                    status: .unavailable,
                    verificationStatus: .unavailable,
                    completeForScope: false,
                    source: "StatefulFixture",
                    reason: "probe_unavailable",
                    executionLocality: .fixtureIsolated
                )
            }
            let val = currentValues[setting] ?? 0.5
            return ExecutionReceipt(
                toolCallID: UUID().uuidString,
                requestID: request.requestID,
                operation: request.operation,
                backend: .controlAPI,
                status: .verified,
                verificationStatus: .fixtureTested,
                completeForScope: true,
                source: "StatefulFixture",
                readbackValue: .number(val),
                payload: ["setting": .string(setting), "value": .number(val)],
                executionLocality: .fixtureIsolated
            )
        } else if request.operation == "settings.set" {
            writeCalls += 1
            if failWrites {
                return ExecutionReceipt(
                    toolCallID: UUID().uuidString,
                    requestID: request.requestID,
                    operation: request.operation,
                    backend: .controlAPI,
                    status: .error,
                    verificationStatus: .failed,
                    completeForScope: false,
                    source: "StatefulFixture",
                    reason: "simulated_write_error",
                    executionLocality: .fixtureIsolated
                )
            }
            let before = currentValues[setting] ?? 0.5
            let target = request.parameters["value"]?.doubleValue ?? before
            currentValues[setting] = target
            return ExecutionReceipt(
                toolCallID: UUID().uuidString,
                requestID: request.requestID,
                operation: request.operation,
                backend: .controlAPI,
                status: .verified,
                verificationStatus: .fixtureTested,
                completeForScope: true,
                source: "StatefulFixture",
                beforeValue: .number(before),
                requestedValue: .number(target),
                readbackValue: .number(target),
                payload: ["setting": .string(setting), "before": .number(before), "requested": .number(target), "readback": .number(target)],
                executionLocality: .fixtureIsolated
            )
        }
        return ExecutionReceipt(
            toolCallID: UUID().uuidString,
            requestID: request.requestID,
            operation: request.operation,
            backend: .controlAPI,
            status: .unavailable,
            verificationStatus: .unavailable,
            completeForScope: false,
            source: "StatefulFixture",
            reason: "unsupported",
            executionLocality: .fixtureIsolated
        )
    }
}

/// Phase 2 Recovery & Bounded Pre-Authorization Tests covering:
/// 1. `UnknownReconciler` (Spec §15.2): all 3 outcomes (confirmed-succeeded, unchanged-to-approval with 0 blind retry, probe-unavailable stays Unknown)
/// 2. `PreAuthorizationRuleRunner` (Spec §17.6): all 11 mandatory steps for weekday 22:00 media volume <= 25% + durable restart dedup + failure halt + user-override restore protection
final class Phase2RecoveryAndPreAuthTests: XCTestCase {

    // MARK: - Spec §15.2 Unknown Read-Only Reconciliation

    func testUnknownReconcilerAllThreeOutcomesWithZeroBlindRetries() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let bus = AgentEventBus()
        let health = RuntimeHealthChecker()
        let snap = health.captureSnapshot(daemonGenerationID: "gen_rec2", ipcTransport: "local", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snap)
        for (op, sub, mutates, risk) in [
            ("settings.get", "brightness", false, RiskLevel.p0ReadOnly),
            ("settings.set", "brightness", true, RiskLevel.p1Reversible)
        ] {
            await registry.upsert(CapabilityRecord(
                key: CapabilityKey(operation: op, subSetting: sub, backend: .controlAPI, osBuild: snap.iosBuild, deviceKind: snap.deviceKind, executionIdentity: "uid:\(snap.executionUID)", componentVersion: "fixture-0.2", artifactVersion: "isolated-fixture"),
                summary: "Fixture \(op)(\(sub))",
                mutatesState: mutates,
                defaultRiskLevel: risk,
                flags: CapabilityFlags(implemented: true, buildCompatible: true, runtimeReady: true, authorized: !mutates, deviceVerified: false, available: true, degraded: true, unsupported: false),
                verificationStatus: .fixtureTested,
                diagnosticOnly: true
            ))
        }
        let policy = PolicyEngine(deviceID: "dev_rec2", daemonGenerationID: "gen_rec2", store: store)
        let broker = StatefulSettingsBroker(initialValues: ["brightness": 0.35])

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
            daemonGenerationID: "gen_rec2"
        )

        try await store.upsertConversation(ConversationRecord(id: "conv-unk", title: "Unknown核对"))

        func seedUnknownBrightnessTask(id: String, msgID: String) async throws {
            _ = try await store.insertUserMessageIdempotent(MessageRecord(id: msgID, conversationID: "conv-unk", clientMessageID: "c-\(msgID)", source: .user, content: "调亮度到35%"))
            _ = try await orchestrator.scheduler.createTask(TaskRecord(id: id, conversationID: "conv-unk", initiatingMessageID: msgID, title: "亮度35%", goal: "亮度35%", state: .received, executor: .executionBroker))
            _ = try await orchestrator.scheduler.transition(taskID: id, to: .planning)
            _ = try await orchestrator.scheduler.transition(taskID: id, to: .queued)
            _ = try await orchestrator.scheduler.transition(taskID: id, to: .running)
            let paramsJSON = try JSONValue.object(["setting": .string("brightness"), "value": .number(0.35)]).canonicalJSONString()
            let tc = ToolCallRecord(taskID: id, operation: "settings.set", normalizedParamsJSON: paramsJSON, backend: .controlAPI, status: .partial)
            let timeoutReceipt = ExecutionReceipt(toolCallID: tc.id, requestID: tc.requestID, operation: "settings.set", backend: .controlAPI, status: .partial, verificationStatus: .partial, completeForScope: false, source: "iosctl", reason: "timeout", payload: ["outcome_unknown": .bool(true)])
            try await store.saveToolCallAndReceipt(toolCall: tc, receipt: timeoutReceipt)
            _ = try await orchestrator.scheduler.transition(taskID: id, to: .unknown, errorReason: "timeout")
        }

        // Outcome A: Device actually applied brightness=0.35 -> read-only probe confirms & marks Succeeded with 0 writes!
        try await seedUnknownBrightnessTask(id: "task-unk-A", msgID: "m-unk-A")
        let resA = try await orchestrator.reconcileTask(ReconcileTaskRequest(taskID: "task-unk-A", allowDiagnosticUnverified: true))
        XCTAssertEqual(resA.task.state, .succeeded)
        XCTAssertNil(resA.pendingApproval)
        let writesAfterA = await broker.writeCalls
        XCTAssertEqual(writesAfterA, 0, "Reconciliation MUST NEVER invoke writes")

        // Outcome B: Device still at brightness=0.50 -> transitions Unknown -> AwaitingApproval (0 blind retry!), then succeeds only after user confirms!
        await broker.setValue("brightness", to: 0.50)
        try await seedUnknownBrightnessTask(id: "task-unk-B", msgID: "m-unk-B")
        let resB = try await orchestrator.reconcileTask(ReconcileTaskRequest(taskID: "task-unk-B", allowDiagnosticUnverified: true))
        XCTAssertEqual(resB.task.state, .awaitingApproval)
        let approvalB = try XCTUnwrap(resB.pendingApproval)
        let writesBeforeApprovalB = await broker.writeCalls
        XCTAssertEqual(writesBeforeApprovalB, 0, "Unchanged state MUST pause for user confirmation, NEVER auto-retry!")

        let approvedB = try await orchestrator.approveAction(ApprovalDecisionRequest(approvalID: approvalB.id))
        XCTAssertEqual(approvedB.task?.state, .succeeded)
        let writesAfterApprovalB = await broker.writeCalls
        XCTAssertEqual(writesAfterApprovalB, 1)

        // Outcome C: Read-only probe unavailable -> remains Unknown with 0 writes!
        await broker.setFailReads(true)
        try await seedUnknownBrightnessTask(id: "task-unk-C", msgID: "m-unk-C")
        let resC = try await orchestrator.reconcileTask(ReconcileTaskRequest(taskID: "task-unk-C", allowDiagnosticUnverified: true))
        XCTAssertEqual(resC.task.state, .unknown)
        XCTAssertNil(resC.pendingApproval)
        let writesAfterC = await broker.writeCalls
        XCTAssertEqual(writesAfterC, 1)
    }

    // MARK: - Spec §17.6 Bounded Pre-Authorization Automation Rule (Weekday 22:00 Volume <= 25%)

    func testSpec17_6Weekday10PMVolumeCapRuleAndUserOverrideRestoreProtection() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-preauth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dbPath = tmp.appendingPathComponent("preauth.sqlite").path

        let store = try SQLiteStore(databasePath: dbPath)
        let health = RuntimeHealthChecker()
        let snap = health.captureSnapshot(daemonGenerationID: "gen_pa", ipcTransport: "local", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snap)
        for (op, sub, mutates, risk) in [
            ("settings.get", "volume", false, RiskLevel.p0ReadOnly),
            ("settings.set", "volume", true, RiskLevel.p1Reversible)
        ] {
            await registry.upsert(CapabilityRecord(
                key: CapabilityKey(operation: op, subSetting: sub, backend: .controlAPI, osBuild: snap.iosBuild, deviceKind: snap.deviceKind, executionIdentity: "uid:\(snap.executionUID)", componentVersion: "fixture-0.2", artifactVersion: "isolated-fixture"),
                summary: "Fixture \(op)(\(sub))",
                mutatesState: mutates,
                defaultRiskLevel: risk,
                flags: CapabilityFlags(implemented: true, buildCompatible: true, runtimeReady: true, authorized: !mutates, deviceVerified: false, available: true, degraded: true, unsupported: false),
                verificationStatus: .fixtureTested,
                diagnosticOnly: true
            ))
        }
        let policy = PolicyEngine(deviceID: "dev_pa", daemonGenerationID: "gen_pa", store: store)
        let broker = StatefulSettingsBroker(initialValues: ["volume": 0.65])
        let runner = PreAuthorizationRuleRunner(policyEngine: policy, broker: broker, capabilityRegistry: registry, store: store)

        // Timezone Asia/Shanghai (UTC+8)
        let tz = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        func makeDate(year: Int, month: Int, day: Int, hour: Int, minute: Int) -> Date {
            var comps = DateComponents()
            comps.timeZone = tz
            comps.year = year; comps.month = month; comps.day = day
            comps.hour = hour; comps.minute = minute; comps.second = 0
            return Calendar(identifier: .gregorian).date(from: comps)!
        }

        // 2026-12-30 is Wednesday (weekday 4); 2026-12-26 is Saturday (weekday 7)
        let saturday2205 = makeDate(year: 2026, month: 12, day: 26, hour: 22, minute: 5)
        let wednesday2130 = makeDate(year: 2026, month: 12, day: 30, hour: 21, minute: 30)
        let wednesday2205 = makeDate(year: 2026, month: 12, day: 30, hour: 22, minute: 5)
        let wednesday2215 = makeDate(year: 2026, month: 12, day: 30, hour: 22, minute: 15)
        let thursday2205 = makeDate(year: 2026, month: 12, day: 31, hour: 22, minute: 5)

        let rule = PreAuthorizationRule(
            id: "rule-weekday-10pm-vol",
            userIdentity: "owner",
            deviceID: "dev_pa",
            operation: "settings.set",
            targetResource: "settings.volume",
            minNumericValue: 0.0,
            maxNumericValue: 0.25,
            activeWeekdays: [2, 3, 4, 5, 6], // Mon..Fri only
            activeStartHour: 22,
            activeEndHour: 23,
            timeZoneIdentifier: "Asia/Shanghai",
            maxExecutionsPerDay: 1,
            expiresAt: makeDate(year: 2027, month: 2, day: 1, hour: 0, minute: 0),
            allowWhileLocked: false
        )
        try await store.savePreAuthorization(rule)

        // 1. Wrong weekday (Saturday 22:05) -> skipped!
        let satOut = await runner.evaluateAndRunNumericCapRule(rule: rule, settingName: "volume", targetValue: 0.25, now: saturday2205, allowDiagnosticUnverified: true)
        guard case .skippedByPolicy = satOut else { XCTFail("Expected weekend skip, got \(satOut)"); return }

        // 2. Wrong hour (Wednesday 21:30) -> skipped!
        let earlyOut = await runner.evaluateAndRunNumericCapRule(rule: rule, settingName: "volume", targetValue: 0.25, now: wednesday2130, allowDiagnosticUnverified: true)
        guard case .skippedByPolicy = earlyOut else { XCTFail("Expected out-of-window skip, got \(earlyOut)"); return }

        // 3. Locked screen (Wednesday 22:05, allowWhileLocked=false) -> skipped!
        await policy.setDeviceLocked(true)
        let lockedOut = await runner.evaluateAndRunNumericCapRule(rule: rule, settingName: "volume", targetValue: 0.25, now: wednesday2205, allowDiagnosticUnverified: true)
        guard case .skippedByPolicy(let lockCode, _) = lockedOut else { XCTFail("Expected lock-screen skip, got \(lockedOut)"); return }
        XCTAssertEqual(lockCode, "device_locked")
        await policy.setDeviceLocked(false)

        // 4. Current volume already <= 0.25 -> skipped with 0 writes!
        await broker.setValue("volume", to: 0.20)
        let lowOut = await runner.evaluateAndRunNumericCapRule(rule: rule, settingName: "volume", targetValue: 0.25, now: wednesday2205, allowDiagnosticUnverified: true)
        XCTAssertEqual(lowOut, .skippedConditionAlreadyMet(currentValue: 0.20, targetValue: 0.25))
        let wAfterLow = await broker.writeCalls
        XCTAssertEqual(wAfterLow, 0)

        // 5. Current volume 0.65 > 0.25 -> executes once, verifies readback, persists snapshot!
        await broker.setValue("volume", to: 0.65)
        let execOut = await runner.evaluateAndRunNumericCapRule(rule: rule, settingName: "volume", targetValue: 0.25, now: wednesday2205, allowDiagnosticUnverified: true)
        guard case .executed(let snapSaved, let receipt) = execOut else { XCTFail("Expected execution, got \(execOut)"); return }
        XCTAssertEqual(snapSaved.originalValue, 0.65)
        XCTAssertEqual(snapSaved.appliedValue, 0.25)
        XCTAssertEqual(receipt.readbackValue?.doubleValue, 0.25)

        // 6. Same day 22:15 on a fresh PreAuthorizationRuleRunner (simulating daemon restart!) -> daily cap enforced via SQLite!
        let restartedRunner = PreAuthorizationRuleRunner(policyEngine: policy, broker: broker, capabilityRegistry: registry, store: store)
        let dupDayOut = await restartedRunner.evaluateAndRunNumericCapRule(rule: rule, settingName: "volume", targetValue: 0.25, now: wednesday2215, allowDiagnosticUnverified: true)
        guard case .skippedByPolicy(let dupCode, _) = dupDayOut else { XCTFail("Expected already_executed_today, got \(dupDayOut)"); return }
        XCTAssertEqual(dupCode, "already_executed_today")

        // 7. Spec §17.6 User-override protection during restore:
        // If user manually raises volume to 0.50, restore MUST abort and NOT overwrite 0.50!
        await broker.setValue("volume", to: 0.50)
        let abortRestore = await restartedRunner.restoreIfUserDidNotOverride(ruleID: rule.id, now: wednesday2215, allowDiagnosticUnverified: true)
        XCTAssertEqual(abortRestore, .abortedUserManuallyChanged(expectedApplied: 0.25, observedCurrent: 0.50))
        let volStillUserChoice = await broker.currentValues["volume"]
        XCTAssertEqual(volStillUserChoice, 0.50, "Restore MUST NOT overwrite user's subsequent manual adjustment!")

        // 8. If volume remained untouched at 0.25, restore brings back original 0.65 cleanly!
        await broker.setValue("volume", to: 0.25)
        let okRestore = await restartedRunner.restoreIfUserDidNotOverride(ruleID: rule.id, now: wednesday2215, allowDiagnosticUnverified: true)
        guard case .restored(let restReceipt) = okRestore else { XCTFail("Expected clean restore, got \(okRestore)"); return }
        XCTAssertEqual(restReceipt.readbackValue?.doubleValue, 0.65)

        // 9. Failure halts cleanly with ZERO retry loop (next day Thursday 22:05 with write failure)
        await broker.setValue("volume", to: 0.70)
        await broker.setFailWrites(true)
        let writesBeforeFail = await broker.writeCalls
        let failOut = await restartedRunner.evaluateAndRunNumericCapRule(rule: rule, settingName: "volume", targetValue: 0.25, now: thursday2205, allowDiagnosticUnverified: true)
        guard case .failedHaltedNoRetry = failOut else { XCTFail("Expected failedHaltedNoRetry, got \(failOut)"); return }
        let writesAfterFail = await broker.writeCalls
        XCTAssertEqual(writesAfterFail - writesBeforeFail, 1, "Failed pre-auth write MUST halt after 1 attempt with 0 retry loops")
    }
}
