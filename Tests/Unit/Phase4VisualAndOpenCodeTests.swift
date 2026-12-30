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

/// Phase 4 Unit & Isolation Tests covering:
/// 1. `IRB1WireCodec` 24-byte big-endian wire codec, `IRB_BINARY_JPEG`, network `IRB_HID` rejection, and `irb_unrotate`
/// 2. `VisualObservationGuard` Spec §18.2–§18.4 single lease, screenshot consent, `stale_observation`, disconnect non-replay,
///    takeover pause, lock-screen halt, sensitive handoff, 10-step/120s budgets, `insert_text` constraints, and post-action re-observation
/// 3. `OpenCodeSupervisor` zero-idle residency, concurrency=1, `0700` isolated workspace, sanitized env, fault-tolerant JSONL parsing
/// 4. `RestrictedMCPProxy` hard-blocking shell/credential tools and enforcing `PolicyEngine` approval on writes
final class Phase4VisualAndOpenCodeTests: XCTestCase {

    // MARK: - 1. IRB1 Wire Codec & Digitizer Unrotate

    func testIRB1WireCodecRoundTripBinaryJPEGValidationAndUnrotate() throws {
        // Classic JSON RESPONSE
        let payload = Data("{\"ok\":true}".utf8)
        let respHeader = IRB1Header(type: .response, flags: 0, length: UInt32(payload.count), sequence: 42, ptsUs: 1_234_567_890)
        let frame = try IRB1WireCodec.encodeFrame(header: respHeader, payload: payload)
        XCTAssertEqual(frame.count, IRB1Header.size + payload.count)
        XCTAssertEqual(Array(frame.prefix(4)), [0x49, 0x52, 0x42, 0x31]) // "IRB1"
        XCTAssertEqual(frame[4], 1)
        XCTAssertEqual(frame[5], IRB1FrameType.response.rawValue)

        let decoded = try IRB1WireCodec.decodeFrame(frame)
        XCTAssertEqual(decoded.header, respHeader)
        XCTAssertEqual(decoded.payload, payload)

        // codex/device-observation binary JPEG RESPONSE (flag = 2)
        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0xFF, 0xD9])
        let jpegHeader = IRB1Header(type: .response, flags: IRB1Header.flagBinaryJPEG, length: UInt32(fakeJPEG.count), sequence: 7, ptsUs: 99)
        let jpegFrame = try IRB1WireCodec.encodeFrame(header: jpegHeader, payload: fakeJPEG)
        let decodedJPEG = try IRB1WireCodec.decodeFrame(jpegFrame)
        XCTAssertEqual(decodedJPEG.header.flags, IRB1Header.flagBinaryJPEG)
        XCTAssertEqual(decodedJPEG.payload, fakeJPEG)

        // IRB_HID (131) MUST be rejected from network, allowed ONLY when allowLocalIPCOnlyTypes == true
        let hidHeader = IRB1Header(type: .hidLocalOnly, flags: 0, length: 4, sequence: 1, ptsUs: 0)
        XCTAssertThrowsError(try IRB1WireCodec.pack(hidHeader, allowLocalIPCOnlyTypes: false)) { err in
            XCTAssertEqual(err as? IRB1WireCodecError, .networkForbiddenFrameType(.hidLocalOnly))
        }
        let localHIDBytes = try IRB1WireCodec.pack(hidHeader, allowLocalIPCOnlyTypes: true)
        XCTAssertThrowsError(try IRB1WireCodec.unpack(localHIDBytes, allowLocalIPCOnlyTypes: false)) { err in
            XCTAssertEqual(err as? IRB1WireCodecError, .networkForbiddenFrameType(.hidLocalOnly))
        }
        XCTAssertEqual(try IRB1WireCodec.unpack(localHIDBytes, allowLocalIPCOnlyTypes: true), hidHeader)

        // Bad magic, invalid flags, and oversized control payload rejected
        var badMagic = frame
        badMagic[0] = 0x58
        XCTAssertThrowsError(try IRB1WireCodec.unpack(badMagic)) { err in
            XCTAssertEqual(err as? IRB1WireCodecError, .invalidMagic)
        }
        XCTAssertThrowsError(try IRB1WireCodec.pack(IRB1Header(type: .control, flags: 1, length: 0, sequence: 1))) { err in
            XCTAssertEqual(err as? IRB1WireCodecError, .invalidFlags(type: .control, flags: 1))
        }
        XCTAssertThrowsError(try IRB1WireCodec.pack(IRB1Header(type: .control, flags: 0, length: IRB1Header.maxControlBytes + 1, sequence: 1))) { err in
            XCTAssertEqual(err as? IRB1WireCodecError, .payloadTooLarge(type: .control, length: IRB1Header.maxControlBytes + 1, limit: IRB1Header.maxControlBytes))
        }

        // irb_unrotate parity across 0/90/180/270 + invalid rejection
        let p0 = try XCTUnwrap(IRB1WireCodec.unrotate(x: 0.25, y: 0.75, rotationDegrees: 0))
        XCTAssertEqual(p0.x, 0.25, accuracy: 1e-9); XCTAssertEqual(p0.y, 0.75, accuracy: 1e-9)
        let p90 = try XCTUnwrap(IRB1WireCodec.unrotate(x: 0.25, y: 0.75, rotationDegrees: 90))
        XCTAssertEqual(p90.x, 0.75, accuracy: 1e-9); XCTAssertEqual(p90.y, 0.75, accuracy: 1e-9)
        let p180 = try XCTUnwrap(IRB1WireCodec.unrotate(x: 0.25, y: 0.75, rotationDegrees: 180))
        XCTAssertEqual(p180.x, 0.75, accuracy: 1e-9); XCTAssertEqual(p180.y, 0.25, accuracy: 1e-9)
        let p270 = try XCTUnwrap(IRB1WireCodec.unrotate(x: 0.25, y: 0.75, rotationDegrees: 270))
        XCTAssertEqual(p270.x, 0.25, accuracy: 1e-9); XCTAssertEqual(p270.y, 0.25, accuracy: 1e-9)

        XCTAssertNil(IRB1WireCodec.unrotate(x: -0.01, y: 0.5, rotationDegrees: 0))
        XCTAssertNil(IRB1WireCodec.unrotate(x: .nan, y: 0.5, rotationDegrees: 0))
        XCTAssertNil(IRB1WireCodec.unrotate(x: 0.5, y: 0.5, rotationDegrees: 45))

        // Capability negotiation rejects continuous H.264 default
        let goodCaps = IRBDeviceObservationCapabilities(
            observationSupported: true,
            snapshotRevalidation: true,
            binarySnapshot: true,
            observationWaitSupported: true,
            literalTextReady: true,
            continuousH264StreamingDefault: false
        )
        XCTAssertTrue(goodCaps.meetsAgentMinimumRequirements)
        let badH264Caps = IRBDeviceObservationCapabilities(
            observationSupported: true,
            snapshotRevalidation: true,
            binarySnapshot: true,
            observationWaitSupported: true,
            literalTextReady: true,
            continuousH264StreamingDefault: true
        )
        XCTAssertFalse(badH264Caps.meetsAgentMinimumRequirements)
    }

    // MARK: - 2. VisualObservationGuard (Spec §18.2–§18.4)

    func testVisualObservationGuardEnforcesAllSpec18SafetyInvariants() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let policy = PolicyEngine(deviceID: "dev_vis", daemonGenerationID: "gen_vis", store: store)
        let guardActor = VisualObservationGuard(policyEngine: policy, store: store)

        // 1. Scope confirmation required
        do {
            _ = try await guardActor.acquireLease(taskID: "t0", expectedBundleID: "com.apple.mobilenotes", scopeConfirmed: false, inputAuthorized: true)
            XCTFail("Expected screenScopeNotConfirmed")
        } catch let err as VisualLeaseError {
            XCTAssertEqual(err, .screenScopeNotConfirmed)
        }

        // 2. Screenshot outbound consent gate (Spec §14.1, §18.2)
        if case .denied(let code, _) = await guardActor.verifyScreenshotOutboundConsent(providerID: "vision-cloud", modelID: "v1") {
            XCTAssertEqual(code, "provider_not_authorized")
        } else {
            XCTFail("Screenshot upload must be blocked without explicit consent")
        }
        try await store.saveProviderAuthorization(ProviderDataAuthorization(
            providerID: "vision-cloud",
            modelID: "v1",
            allowedCategories: [.ordinaryMessage] // missing .screenshots!
        ))
        if case .denied(let code, _) = await guardActor.verifyScreenshotOutboundConsent(providerID: "vision-cloud", modelID: "v1") {
            XCTAssertEqual(code, "data_category_not_authorized")
        } else {
            XCTFail("Screenshot upload must require DataCategory.screenshots consent")
        }
        try await store.saveProviderAuthorization(ProviderDataAuthorization(
            providerID: "vision-cloud",
            modelID: "v1",
            allowedCategories: [.ordinaryMessage, .screenshots]
        ))
        let allowedConsent = await guardActor.verifyScreenshotOutboundConsent(providerID: "vision-cloud", modelID: "v1")
        XCTAssertEqual(allowedConsent, .allowed)
        if case .denied(let code, _) = await guardActor.verifyScreenshotOutboundConsent(providerID: "vision-cloud", modelID: "v1", localOnlyRequested: true) {
            XCTAssertEqual(code, "local_only_mode")
        } else {
            XCTFail("localOnly must still block screenshot upload")
        }

        // 3. Single exclusive input lease
        let start = Date()
        let lease = try await guardActor.acquireLease(
            taskID: "t-vis-1",
            expectedBundleID: "com.apple.mobilenotes",
            scopeConfirmed: true,
            inputAuthorized: true,
            budget: VisualTaskBudget(maxInputActions: 2, maxDurationSeconds: 120),
            now: start
        )
        do {
            _ = try await guardActor.acquireLease(taskID: "t-vis-2", expectedBundleID: "com.apple.Safari", scopeConfirmed: true, inputAuthorized: true)
            XCTFail("Second concurrent lease must fail")
        } catch let err as VisualLeaseError {
            XCTAssertEqual(err, .leaseAlreadyActive(activeLeaseID: lease.leaseID, activeTaskID: "t-vis-1"))
        }

        // 4. Wrong foreground app rejected
        _ = try await guardActor.recordObservation(VisualObservationSnapshot(
            observationID: "obs-1",
            frontmostBundleID: "com.apple.Safari"
        ), leaseID: lease.leaseID)
        let wrongBundleDec = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-1",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .tap,
            normalizedX: 0.5,
            normalizedY: 0.5
        ), now: start.addingTimeInterval(1))
        if case .rejected(let code, _) = wrongBundleDec {
            XCTAssertEqual(code, "foreground_app_mismatch")
        } else {
            XCTFail("Expected foreground_app_mismatch, got \(wrongBundleDec)")
        }

        // 5. Stale observation rejected (`stale_observation`)
        _ = try await guardActor.recordObservation(VisualObservationSnapshot(
            observationID: "obs-2",
            frontmostBundleID: "com.apple.mobilenotes",
            inputDiagnostics: VisualInputDiagnostics(literalTextReady: true, editableFocusConfirmed: true)
        ), leaseID: lease.leaseID)
        let staleDec = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-1", // stale!
            expectedBundleID: "com.apple.mobilenotes",
            kind: .tap,
            normalizedX: 0.5,
            normalizedY: 0.5
        ), now: start.addingTimeInterval(2))
        if case .rejected(let code, _) = staleDec {
            XCTAssertEqual(code, "stale_observation")
        } else {
            XCTFail("Expected stale_observation, got \(staleDec)")
        }

        // 6. Spec §18.3 `insert_text` constraints: Return blocked, >1024 UTF-16 blocked, secure field handoff, valid allowed
        let returnDec = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-2",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .insertText,
            text: "hello\n"
        ), now: start.addingTimeInterval(3))
        if case .rejected(let code, _) = returnDec {
            XCTAssertEqual(code, "auto_return_submit_forbidden")
        } else {
            XCTFail("Expected auto_return_submit_forbidden")
        }

        let tooLongText = String(repeating: "a", count: 1025)
        let lenDec = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-2",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .insertText,
            text: tooLongText
        ), now: start.addingTimeInterval(3))
        if case .rejected(let code, _) = lenDec {
            XCTAssertEqual(code, "text_length_limit_exceeded")
        } else {
            XCTFail("Expected text_length_limit_exceeded")
        }

        // Secure password field hands off to user
        _ = try await guardActor.recordObservation(VisualObservationSnapshot(
            observationID: "obs-sec",
            frontmostBundleID: "com.apple.mobilenotes",
            inputDiagnostics: VisualInputDiagnostics(literalTextReady: true, editableFocusConfirmed: true, isSecureTextField: true)
        ), leaseID: lease.leaseID)
        let secureDec = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-sec",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .insertText,
            text: "123456"
        ), now: start.addingTimeInterval(4))
        if case .handoffToUser(let code, _) = secureDec {
            XCTAssertEqual(code, "secure_field_forbidden")
        } else {
            XCTFail("Expected secure_field_forbidden handoff")
        }

        // Valid insert_text succeeds (step 1 of 2), then immediate 2nd action without re-observation is rejected!
        _ = try await guardActor.recordObservation(VisualObservationSnapshot(
            observationID: "obs-3",
            frontmostBundleID: "com.apple.mobilenotes",
            inputDiagnostics: VisualInputDiagnostics(literalTextReady: true, editableFocusConfirmed: true, isSecureTextField: false)
        ), leaseID: lease.leaseID)
        let okInsert = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-3",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .insertText,
            text: "明天上午十点开会"
        ), now: start.addingTimeInterval(5))
        XCTAssertEqual(okInsert, .allowed(actionIndex: 1, boundObservationID: "obs-3"))

        let blindSecond = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-3",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .tap,
            normalizedX: 0.2,
            normalizedY: 0.2
        ), now: start.addingTimeInterval(6))
        if case .rejected(let code, _) = blindSecond {
            XCTAssertEqual(code, "reobservation_required")
        } else {
            XCTFail("Expected reobservation_required before second action")
        }

        // 7. User takeover pauses until resumed with fresh observation
        try await guardActor.signalUserTakeover(leaseID: lease.leaseID)
        let takeoverDec = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-4",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .tap,
            normalizedX: 0.2,
            normalizedY: 0.2
        ), now: start.addingTimeInterval(7))
        if case .paused(let code, _) = takeoverDec {
            XCTAssertEqual(code, "user_takeover_paused")
        } else {
            XCTFail("Expected user_takeover_paused")
        }

        let obs4 = VisualObservationSnapshot(observationID: "obs-4", frontmostBundleID: "com.apple.mobilenotes")
        _ = try await guardActor.resumeAfterUserTakeover(leaseID: lease.leaseID, freshObservation: obs4)

        // Step 2 of 2 succeeds, then step 3 pauses on action budget
        let step2 = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-4",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .tap,
            normalizedX: 0.3,
            normalizedY: 0.4
        ), now: start.addingTimeInterval(8))
        XCTAssertEqual(step2, .allowed(actionIndex: 2, boundObservationID: "obs-4"))

        _ = try await guardActor.recordObservation(VisualObservationSnapshot(observationID: "obs-5", frontmostBundleID: "com.apple.mobilenotes"), leaseID: lease.leaseID)
        let overBudget = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-5",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .tap,
            normalizedX: 0.3,
            normalizedY: 0.4
        ), now: start.addingTimeInterval(9))
        if case .paused(let code, _) = overBudget {
            XCTAssertEqual(code, "visual_action_budget_exceeded")
        } else {
            XCTFail("Expected visual_action_budget_exceeded")
        }

        // 8. Disconnect forbids input replay permanently for that lease
        await guardActor.signalDisconnect(leaseID: lease.leaseID)
        let replayDec = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-5",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .tap,
            normalizedX: 0.3,
            normalizedY: 0.4
        ), now: start.addingTimeInterval(10))
        if case .rejected(let code, _) = replayDec {
            XCTAssertEqual(code, "disconnected_no_replay")
        } else {
            XCTFail("Expected disconnected_no_replay")
        }

        // 9. Lock screen immediately halts a new lease
        let lease2 = try await guardActor.acquireLease(taskID: "t-vis-lock", expectedBundleID: "com.apple.mobilenotes", scopeConfirmed: true, inputAuthorized: true)
        let kept = try await guardActor.recordObservation(VisualObservationSnapshot(
            observationID: "obs-lock",
            frontmostBundleID: "com.apple.springboard",
            isScreenLocked: true
        ), leaseID: lease2.leaseID)
        XCTAssertFalse(kept)
        let curLease = await guardActor.currentLease()
        XCTAssertNil(curLease, "Lock screen must immediately release visual lease")

        // 10. Spec §18.4: submitted/completed/accepted NEVER equals verified without post-action screenshot!
        for rawStatus in ["submitted", "completed", "accepted"] {
            let unverifiedNoSnap = VisualObservationGuard.evaluatePostActionVerification(
                transportStatus: rawStatus,
                preObservationID: "obs-3",
                postObservation: nil,
                targetUIConfirmed: true,
                targetFieldConfirmed: true
            )
            if case .submittedUnverified = unverifiedNoSnap {} else {
                XCTFail("\(rawStatus) without post-action screenshot must remain unverified")
            }

            let unverifiedSameSnap = VisualObservationGuard.evaluatePostActionVerification(
                transportStatus: rawStatus,
                preObservationID: "obs-3",
                postObservation: VisualObservationSnapshot(observationID: "obs-3", frontmostBundleID: "com.apple.mobilenotes"),
                targetUIConfirmed: true,
                targetFieldConfirmed: true
            )
            if case .submittedUnverified = unverifiedSameSnap {} else {
                XCTFail("\(rawStatus) with unchanged observationID must remain unverified")
            }
        }
        let verified = VisualObservationGuard.evaluatePostActionVerification(
            transportStatus: "submitted",
            preObservationID: "obs-3",
            postObservation: VisualObservationSnapshot(observationID: "obs-4", frontmostBundleID: "com.apple.mobilenotes"),
            targetUIConfirmed: true,
            targetFieldConfirmed: true,
            independentReadbackConfirmed: true
        )
        XCTAssertEqual(verified, .verified(postObservationID: "obs-4", independentReadbackConfirmed: true))
    }

    // MARK: - 3. OpenCodeSupervisor & RestrictedMCPProxy (Spec §6.3, §11.3, §23.2)

    func testOpenCodeSupervisorZeroIdleIsolationAndRestrictedMCPProxy() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-p4-opencode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Build lightweight mock headless `opencode` executable
        let mockBin = tmp.appendingPathComponent("mock-opencode")
        let script = """
#!/usr/bin/env python3
import json, os, stat, sys, time

argv = sys.argv[1:]
home = os.environ.get("HOME", "")
mode = stat.S_IMODE(os.stat(home).st_mode) if home and os.path.exists(home) else 0
leaked = [k for k in ["FLASH_API_KEY", "DOTS_BRIDGE_API_KEY", "IRB_PAIRING_SECRET", "OPENCODE_SERVER_PASSWORD", "SSH_AUTH_SOCK"] if k in os.environ]
cfg = os.environ.get("OPENCODE_CONFIG")
assert cfg == os.path.join(home, "opencode.json")
assert os.environ.get("OPENCODE_CONFIG_PROJECT_DISABLE") == "1"
with open(cfg) as stream:
    policy = json.load(stream)["permission"]
assert all(policy[key] == "deny" for key in ("bash", "edit", "webfetch"))
cfg_exists = os.path.exists(cfg)
if "SLEEP_SLOW" in " ".join(argv):
    time.sleep(0.35)
print(json.dumps({"type": "meta", "argv": argv, "home_mode_octal": oct(mode), "leaked_secrets": leaked, "isolated_cfg": cfg_exists}))
print("not-valid-json-noise-line")
print(json.dumps({"type": "text", "text": f"isolated_ok leaked={len(leaked)} mode={oct(mode)} cfg={cfg_exists} argv0={argv[0] if argv else ''}"}))
"""
        try script.write(to: mockBin, atomically: true, encoding: .utf8)
        _ = chmod(mockBin.path, mode_t(0o755))

        let supervisor = OpenCodeSupervisor(config: OpenCodeSupervisorConfig(
            executablePath: mockBin.path,
            baseWorkDirectory: tmp.path,
            runtimePATH: "/usr/bin:/bin",
            cleanupWorkspaceAfterRun: true
        ))

        // Zero resident processes at idle
        let idleBefore = await supervisor.activeProcessCount
        XCTAssertEqual(idleBefore, 0)

        let result = try await supervisor.runHeadlessTask(OpenCodeTaskRequest(
            taskID: "oc-task-1",
            prompt: "分析项目结构并生成摘要",
            allowedTools: ["device.info", "calendar.events"],
            maxDurationSeconds: 10
        ))
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.events.count, 3)
        XCTAssertEqual(result.events[1].type, "non_json")
        XCTAssertEqual(result.finalText, "isolated_ok leaked=0 mode=0o700 cfg=True argv0=run")

        // Cleaned up isolated workspace + back to ZERO resident processes!
        let idleAfter = await supervisor.activeProcessCount
        XCTAssertEqual(idleAfter, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: result.workspacePath))

        // Concurrency = 1 enforcement
        async let slowRun = supervisor.runHeadlessTask(OpenCodeTaskRequest(taskID: "oc-slow", prompt: "SLEEP_SLOW", maxDurationSeconds: 5))
        try await Task.sleep(nanoseconds: 60_000_000)
        do {
            _ = try await supervisor.runHeadlessTask(OpenCodeTaskRequest(taskID: "oc-second", prompt: "concurrent blocked", maxDurationSeconds: 5))
            XCTFail("Expected concurrencyLimitReached")
        } catch let err as OpenCodeSupervisorError {
            XCTAssertEqual(err, .concurrencyLimitReached)
        }
        _ = try await slowRun
        let idleFinal = await supervisor.activeProcessCount
        XCTAssertEqual(idleFinal, 0)

        // RestrictedMCPProxy tests (Spec §6.3, §11.3)
        let store = try SQLiteStore(databasePath: ":memory:")
        try await store.upsertConversation(ConversationRecord(id: "conv-oc", title: "OpenCode Session"))
        try await store.upsertMessage(MessageRecord(
            id: "msg-oc-1",
            conversationID: "conv-oc",
            clientMessageID: "cmsg-oc-1",
            source: .user,
            content: "分析项目结构并生成摘要"
        ))
        try await store.upsertTask(TaskRecord(
            id: "oc-task-1",
            conversationID: "conv-oc",
            initiatingMessageID: "msg-oc-1",
            idempotencyKey: "oc-idem-1",
            title: "OpenCode task",
            goal: "分析项目结构并生成摘要",
            state: .running,
            executor: .opencode
        ))
        let health = RuntimeHealthChecker()
        let snap = health.captureSnapshot(daemonGenerationID: "gen_mcp", ipcTransport: "local", ipcHealthy: true)
        let registry = CapabilityRegistry(environment: snap)
        let policy = PolicyEngine(deviceID: "dev_mcp", daemonGenerationID: "gen_mcp", store: store)
        let broker = ExecutionBrokerEngine(
            policyEngine: policy,
            capabilityRegistry: registry,
            appleAdapter: AppleFrameworksAdapter(),
            controlAdapter: ControlAPIAdapter(iosctlPath: nil),
            store: store
        )
        let mcpProxy = RestrictedMCPProxy(
            policyEngine: policy,
            capabilityRegistry: registry,
            broker: broker,
            store: store
        )

        // A. Hard-blocked shell/credential/raw-IRB tools ALWAYS rejected
        for forbidden in ["bash", "shell", "exec", "irb.credentials", "irb.raw_hid", "keychain.read", "files.write", "opencode.server"] {
            let res = await mcpProxy.handleCall(
                RestrictedMCPCallRequest(taskID: "oc-task-1", toolName: forbidden),
                conversationID: "conv-oc"
            )
            XCTAssertFalse(res.allowed, "\(forbidden) must be forbidden in RestrictedMCPProxy")
            XCTAssertFalse(res.requiresApproval)
            XCTAssertEqual(res.errorCode, "mcp_tool_forbidden")
        }

        // B. Safe read-only `device.info` executes via PolicyEngine -> Broker returning verified receipt
        let infoRes = await mcpProxy.handleCall(
            RestrictedMCPCallRequest(taskID: "oc-task-1", toolName: "device.info"),
            conversationID: "conv-oc"
        )
        XCTAssertTrue(infoRes.allowed)
        XCTAssertFalse(infoRes.requiresApproval)
        XCTAssertEqual(infoRes.receipt?.operation, "device.info")
        XCTAssertEqual(infoRes.receipt?.status, .verified)

        // C. State-changing write (`reminders.create`) MUST pause with persisted ApprovalRequestRecord, NEVER auto-execute!
        if var remCap = await registry.lookup(operation: "reminders.create") {
            remCap.flags.available = true
            remCap.flags.unsupported = false
            remCap.flags.authorized = true
            await registry.upsert(remCap)
        }
        let writeRes = await mcpProxy.handleCall(
            RestrictedMCPCallRequest(
                taskID: "oc-task-1",
                toolName: "reminders.create",
                arguments: ["list_id": .string("inbox"), "title": .string("OpenCode 提议的提醒")],
                allowDiagnosticUnverified: true
            ),
            conversationID: "conv-oc"
        )
        XCTAssertFalse(writeRes.allowed)
        XCTAssertTrue(writeRes.requiresApproval)
        XCTAssertEqual(writeRes.errorCode, "approval_required")
        let approvalID = try XCTUnwrap(writeRes.approvalID)
        let persistedApproval = try await store.getApproval(id: approvalID)
        XCTAssertEqual(persistedApproval?.status, .pending)
        XCTAssertEqual(persistedApproval?.operation, "reminders.create")
        XCTAssertEqual(persistedApproval?.riskLevel, .p2Sensitive)
    }
}
