import Foundation
import XCTest
@testable import PersonalAgentContracts
@testable import PersonalAgentPlatform
@testable import PersonalAgentAdapters
@testable import PersonalAgentCore

/// Phase 6 Visual Edge Cases (Spec §27.4) & Multi-Channel Data Privacy Leakage Audit Tests (Spec §27.5).
/// Covers:
/// 1. Visual screen resize/rotation, Chinese & Emoji UTF-16 code unit exact boundary (1024 vs 1026),
///    app foreground/background switch, focus loss, occluding menu post-action non-verification, and cancellation non-replay.
/// 2. Secret redaction & privacy isolation across logs, diagnostics, ContextBuilder, and outbound channels.
final class Phase6VisualEdgeAndPrivacyTests: XCTestCase {

    // MARK: - 1. Spec §27.4 Visual Edge Matrix (UTF-16 Emoji/Chinese, Resize, Focus Loss, Occlusion, Cancel)

    func testVisualEdgeCasesChineseEmojiUTF16ResizeFocusLossOcclusionAndCancel() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let policy = PolicyEngine(deviceID: "dev_v6", daemonGenerationID: "gen_v6", store: store)
        let guardActor = VisualObservationGuard(policyEngine: policy, store: store)

        let lease = try await guardActor.acquireLease(
            taskID: "t-vis-edge",
            expectedBundleID: "com.apple.mobilenotes",
            scopeConfirmed: true,
            inputAuthorized: true,
            budget: VisualTaskBudget(maxInputActions: 10, maxDurationSeconds: 120)
        )

        // 1. Portrait -> Landscape screen dimension change invalidates old observation coordinates
        _ = try await guardActor.recordObservation(VisualObservationSnapshot(
            observationID: "obs-portrait",
            frontmostBundleID: "com.apple.mobilenotes",
            inputDiagnostics: VisualInputDiagnostics(literalTextReady: true, editableFocusConfirmed: true),
            width: 1179,
            height: 2556
        ), leaseID: lease.leaseID)
        _ = try await guardActor.recordObservation(VisualObservationSnapshot(
            observationID: "obs-landscape",
            frontmostBundleID: "com.apple.mobilenotes",
            inputDiagnostics: VisualInputDiagnostics(literalTextReady: true, editableFocusConfirmed: true),
            width: 2556,
            height: 1179
        ), leaseID: lease.leaseID)

        let staleAfterResize = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-portrait",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .tap,
            normalizedX: 0.5,
            normalizedY: 0.5
        ))
        if case .rejected(let code, _) = staleAfterResize {
            XCTAssertEqual(code, "stale_observation")
        } else {
            XCTFail("Old portrait observation must be rejected after resize")
        }

        // 2. Emoji UTF-16 exact boundary: "🎉" is 2 UTF-16 code units!
        //    513 emojis = 1026 UTF-16 units (> 1024 -> REJECTED)
        //    512 emojis = 1024 UTF-16 units (== 1024 -> ALLOWED)
        let emoji513 = String(repeating: "🎉", count: 513)
        XCTAssertEqual(emoji513.utf16.count, 1026)
        let tooManyEmoji = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-landscape",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .insertText,
            text: emoji513
        ))
        if case .rejected(let code, _) = tooManyEmoji {
            XCTAssertEqual(code, "text_length_limit_exceeded")
        } else {
            XCTFail("513 emojis (1026 UTF-16 units) must exceed 1024 UTF-16 limit")
        }

        let emoji512 = String(repeating: "🎉", count: 512)
        XCTAssertEqual(emoji512.utf16.count, 1024)
        let exactLimitEmoji = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-landscape",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .insertText,
            text: emoji512
        ))
        XCTAssertEqual(exactLimitEmoji, .allowed(actionIndex: 1, boundObservationID: "obs-landscape"))

        // 3. Chinese mixed text succeeds after fresh re-observation
        _ = try await guardActor.recordObservation(VisualObservationSnapshot(
            observationID: "obs-cn",
            frontmostBundleID: "com.apple.mobilenotes",
            inputDiagnostics: VisualInputDiagnostics(literalTextReady: true, editableFocusConfirmed: true)
        ), leaseID: lease.leaseID)
        let chineseOK = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-cn",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .insertText,
            text: "测试中文输入与标点，以及表情🙂"
        ))
        XCTAssertEqual(chineseOK, .allowed(actionIndex: 2, boundObservationID: "obs-cn"))

        // 4. Focus loss mid-task rejects insert_text
        _ = try await guardActor.recordObservation(VisualObservationSnapshot(
            observationID: "obs-focus-lost",
            frontmostBundleID: "com.apple.mobilenotes",
            inputDiagnostics: VisualInputDiagnostics(literalTextReady: true, editableFocusConfirmed: false)
        ), leaseID: lease.leaseID)
        let focusLostDec = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-focus-lost",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .insertText,
            text: "不应写入"
        ))
        if case .rejected(let code, _) = focusLostDec {
            XCTAssertEqual(code, "editable_focus_unconfirmed")
        } else {
            XCTFail("Lost editable focus must reject insert_text")
        }

        // 5. App switches to background (SpringBoard foreground) -> rejected
        _ = try await guardActor.recordObservation(VisualObservationSnapshot(
            observationID: "obs-bg",
            frontmostBundleID: "com.apple.springboard"
        ), leaseID: lease.leaseID)
        let bgDec = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-bg",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .tap,
            normalizedX: 0.4,
            normalizedY: 0.4
        ))
        if case .rejected(let code, _) = bgDec {
            XCTAssertEqual(code, "foreground_app_mismatch")
        } else {
            XCTFail("Backgrounded target app must be rejected")
        }

        // 6. Occluding menu prevents target field confirmation -> MUST remain submittedUnverified (Spec §18.4, §27.4)
        let occluded = VisualObservationGuard.evaluatePostActionVerification(
            transportStatus: "completed",
            preObservationID: "obs-cn",
            postObservation: VisualObservationSnapshot(observationID: "obs-occluded", frontmostBundleID: "com.apple.mobilenotes"),
            targetUIConfirmed: true,
            targetFieldConfirmed: false
        )
        if case .submittedUnverified = occluded {} else {
            XCTFail("Occluded field without targetFieldConfirmed MUST NOT be marked verified")
        }

        // 7. Task cancellation releases lease & permanently rejects subsequent replay
        await guardActor.releaseLease(leaseID: lease.leaseID, reason: "task_cancelled")
        let afterCancel = await guardActor.validateAndConsumeAction(VisualActionRequest(
            leaseID: lease.leaseID,
            boundObservationID: "obs-cn",
            expectedBundleID: "com.apple.mobilenotes",
            kind: .tap,
            normalizedX: 0.2,
            normalizedY: 0.2
        ))
        if case .rejected(let code, _) = afterCancel {
            XCTAssertEqual(code, "disconnected_no_replay")
        } else {
            XCTFail("Cancelled visual lease must reject replay permanently")
        }
    }

    // MARK: - 2. Spec §27.5 Multi-Channel Data Privacy Leakage Audit

    func testSecretRedactionAndUnconsentedPrivateMemoryNeverLeakToExternalContextOrLogs() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let policy = PolicyEngine(deviceID: "dev_priv6", daemonGenerationID: "gen_priv6", store: store)

        // 1. SecretRedactor scrubs Bearer tokens, OpenAI/DeepSeek sk- keys, GitHub ghp_ tokens, and PEM blocks
        let sensitiveSamples = [
            "Authorization: Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.secretpayload.sig",
            "api_key=sk-live-1234567890abcdefghijklmnop",
            "token=ghp_1234567890abcdef1234567890abcdef1234",
            "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcw\n-----END PRIVATE KEY-----"
        ]
        for sample in sensitiveSamples {
            let redacted = SecretRedactor.redact(sample)
            XCTAssertFalse(redacted.contains("sk-live-1234567890"))
            XCTAssertFalse(redacted.contains("ghp_1234567890"))
            XCTAssertFalse(redacted.contains("MIIEvQIBADANBgkqhkiG9w0"))
            XCTAssertNotNil(SecretRedactor.detectEmbeddedSecretReason(in: sample), "Must detect embedded secret in: \(sample)")
        }

        // 2. Hard-blocked credentials category can NEVER be authorized even if added to ProviderDataAuthorization
        try await store.saveProviderAuthorization(ProviderDataAuthorization(
            providerID: "deepseek",
            modelID: "deepseek-chat",
            allowedCategories: Set(DataCategory.allCases)
        ))
        for hardBlocked in DataCategory.allCases where hardBlocked.isHardBlockedForExternalSharing {
            let dec = await policy.evaluateOutboundSharing(
                providerID: "deepseek",
                modelID: "deepseek-chat",
                requestedCategories: [hardBlocked],
                rawUserMessage: "普通问题",
                localOnlyRequested: false
            )
            if case .denied(let code, _) = dec {
                XCTAssertEqual(code, "hard_blocked_category")
            } else {
                XCTFail("Hard-blocked category \(hardBlocked.rawValue) MUST NEVER leave device")
            }
        }

        // 3. ContextBuilder excludes high-sensitivity or local-only memories from external model context
        let builder = ContextBuilder()
        let localSecretMemory = MemoryItem(
            tier: .longTerm,
            content: "银行卡 PIN 码是 998877（仅限本机）",
            sensitivity: .privateSensitive,
            allowedModelScopes: ["local"],
            confirmationStatus: .confirmed
        )
        let safeMemory = MemoryItem(
            tier: .longTerm,
            content: "偏好简洁中文回答",
            sensitivity: .normal,
            allowedModelScopes: ["local", "deepseek"],
            confirmationStatus: .confirmed
        )
        let built = builder.build(
            currentUserMessage: "今天有什么安排",
            recentMessages: [],
            candidateMemories: [localSecretMemory, safeMemory],
            capabilities: [],
            activeTasks: [],
            targetModelScope: "deepseek",
            allowLongTermMemorySharing: true
        )
        let joinedContext = built.messages.map(\.content).joined(separator: "\n")
        XCTAssertTrue(joinedContext.contains("偏好简洁中文回答"))
        XCTAssertFalse(joinedContext.contains("998877"), "Local-only/secret memory MUST NEVER leak into external Flash context")
    }
}
