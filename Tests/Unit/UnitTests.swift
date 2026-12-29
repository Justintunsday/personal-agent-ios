import Foundation
import XCTest
@testable import PersonalAgentContracts
@testable import PersonalAgentPlatform
@testable import PersonalAgentAdapters
@testable import PersonalAgentCore

final class UnitTests: XCTestCase {

    // MARK: - CryptoUtilities NIST & RFC 4231 Vectors

    func testSHA256AndHMACTestVectors() {
        // NIST FIPS 180-4 "abc"
        XCTAssertEqual(
            CryptoUtilities.sha256Hex("abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        // NIST empty string
        XCTAssertEqual(
            CryptoUtilities.sha256Hex(""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        // RFC 4231 Test Case 2: Key="Jefe", Data="what do ya want for nothing?"
        let mac = CryptoUtilities.hmacSHA256Hex(
            key: Data("Jefe".utf8),
            message: "what do ya want for nothing?"
        )
        XCTAssertEqual(mac, "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
        XCTAssertTrue(CryptoUtilities.constantTimeEqual(mac, mac))
        XCTAssertFalse(CryptoUtilities.constantTimeEqual(mac, String(mac.dropLast()) + "0"))
    }

    // MARK: - RootHide / Rootless Bootstrap Discovery & Path Safety (Spec §7.2)

    func testBootstrapResolverDetectsRootHideAncestorAndSymlink() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-unit-\(UUID().uuidString)")
        let fakeJBRoot = tmp.appendingPathComponent("var/containers/Bundle/Application/.jbroot-a1b2c3d4e5f60708")
        let exeDir = fakeJBRoot.appendingPathComponent("usr/libexec/personal-agent")
        try FileManager.default.createDirectory(at: exeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1. Ancestor `.jbroot-<hex>` detection
        let exePath = exeDir.appendingPathComponent("agentd").path
        let resolver = BootstrapResolver(environment: [:], executablePath: exePath)
        let resolved = resolver.resolve()
        XCTAssertEqual(resolved.type, .rootHide)
        XCTAssertEqual(resolved.debianArchitecture, "iphoneos-arm64e")
        XCTAssertTrue(resolved.rootPath?.hasSuffix(".jbroot-a1b2c3d4e5f60708") == true)

        // 2. Sibling `.jbroot` symlink detection (owngoal-codex contract)
        let altDir = tmp.appendingPathComponent("alt-bin")
        try FileManager.default.createDirectory(at: altDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: altDir.appendingPathComponent(".jbroot").path, withDestinationPath: fakeJBRoot.path)
        let symResolver = BootstrapResolver(environment: [:], executablePath: altDir.appendingPathComponent("agentd").path)
        let symResolved = symResolver.resolve()
        XCTAssertEqual(symResolved.type, .rootHide)
        XCTAssertEqual(symResolved.resolutionSource, "symlink:.jbroot")
    }

    func testTrustedPathRejectsTraversalAndSymlinkEscape() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-path-\(UUID().uuidString)")
        let root = tmp.appendingPathComponent("jbroot")
        let outside = tmp.appendingPathComponent("outside-secret")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("usr/bin"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let secretFile = outside.appendingPathComponent("secret.txt")
        try "topsecret".write(to: secretFile, atomically: true, encoding: .utf8)
        let escapeLink = root.appendingPathComponent("usr/bin/escape")
        try FileManager.default.createSymbolicLink(atPath: escapeLink.path, withDestinationPath: secretFile.path)
        defer { try? FileManager.default.removeItem(at: tmp) }

        XCTAssertThrowsError(try BootstrapResolver.resolveTrustedPath(root: root.path, relativePath: "../outside-secret/secret.txt"))
        XCTAssertThrowsError(try BootstrapResolver.resolveTrustedPath(root: root.path, relativePath: "/etc/passwd"))
        XCTAssertThrowsError(try BootstrapResolver.resolveTrustedPath(root: root.path, relativePath: "usr/bin/escape"))

        let okPath = try BootstrapResolver.resolveTrustedPath(root: root.path, relativePath: "usr/bin/iosctl")
        XCTAssertTrue(okPath.hasPrefix(root.resolvingSymlinksInPath().path))
    }

    // MARK: - CapabilityRegistry Granularity & Honesty (Spec §8.5)

    func testCapabilityRegistryIsolatesSubSettingsAndEnforcesEvidenceMatch() async {
        let env = PlatformEnvironmentSnapshot(
            bootstrapType: .rootHide,
            bootstrapRoot: "/var/containers/Bundle/Application/.jbroot-1234",
            iosVersion: "26.6.2",
            iosBuild: "23G90",
            debianArchitecture: "iphoneos-arm64e",
            executionUID: 501,
            executionUser: "mobile",
            isRoot: false,
            deviceKind: .vphone,
            hardwareModel: "vPhone",
            daemonGenerationID: "gen_test",
            ipcTransport: "protected_unix_domain_socket",
            ipcHealthy: true,
            components: [ComponentVersionInfo(name: "iosctl", version: "0.13.0", path: "/fake/iosctl", available: true)]
        )
        let registry = CapabilityRegistry(environment: env)

        // Initially on 23G90, brightness/volume/low_power MUST NOT be deviceVerified (only 20B101 was verified!)
        let brightnessSet = await registry.lookup(operation: "settings.set", subSetting: "brightness")
        XCTAssertNotNil(brightnessSet)
        XCTAssertFalse(brightnessSet!.flags.deviceVerified)
        XCTAssertEqual(brightnessSet!.historicalVerifiedBuilds, ["20B101"])

        // Network toggle writes MUST remain P3 forbidden & unsupported
        let wifiSet = await registry.lookup(operation: "settings.set", subSetting: "wifi")
        XCTAssertEqual(wifiSet?.defaultRiskLevel, .p3Forbidden)
        XCTAssertTrue(wifiSet?.flags.unsupported == true)

        // Applying iOS 16.1.1 evidence to a 23G90 runtime MUST be rejected
        let staleEvidence = DeviceVerificationRecord(
            testDate: "2026-11-06",
            deviceModel: "iPhone12,8",
            deviceKind: .physicalIPhone,
            iosVersion: "16.1.1",
            iosBuild: "20B101",
            jailbreakEnvironment: "Dopamine",
            bootstrapType: .rootless,
            packageVersion: "0.13.0",
            sourceCommit: "5183015",
            artifactSHA256: "abc123",
            executionUID: 501,
            requiredPermissions: [],
            operationTested: "settings.set(brightness)",
            expectedResult: "0.35",
            actualResult: "0.35",
            readbackResult: "0.35",
            originalStateRestored: true,
            systemCrashOccurred: false,
            safeModeTriggered: false,
            unverifiedBoundaries: [],
            status: .deviceVerified
        )
        let wrongBuildApplied = await registry.applyVerificationEvidence(staleEvidence, operation: "settings.set", subSetting: "brightness", backend: .controlAPI)
        XCTAssertFalse(wrongBuildApplied)

        // Applying matching 23G90 vPhone evidence promotes ONLY brightness, NOT volume or low_power!
        let vphoneEvidence = DeviceVerificationRecord(
            testDate: "2026-12-29",
            deviceModel: "vPhone",
            deviceKind: .vphone,
            iosVersion: "26.6.2",
            iosBuild: "23G90",
            jailbreakEnvironment: "RootHide",
            bootstrapType: .rootHide,
            packageVersion: "0.1.0",
            sourceCommit: "deadbeef",
            artifactSHA256: "feedface1234",
            executionUID: 501,
            requiredPermissions: [],
            operationTested: "settings.set(brightness)",
            expectedResult: "0.35",
            actualResult: "0.35",
            readbackResult: "0.35",
            originalStateRestored: true,
            systemCrashOccurred: false,
            safeModeTriggered: false,
            unverifiedBoundaries: ["physical backlight luminance"],
            status: .vphoneVerified
        )
        let applied = await registry.applyVerificationEvidence(vphoneEvidence, operation: "settings.set", subSetting: "brightness", backend: .controlAPI)
        XCTAssertTrue(applied)

        let updatedBrightness = await registry.lookup(operation: "settings.set", subSetting: "brightness")
        let unchangedVolume = await registry.lookup(operation: "settings.set", subSetting: "volume")
        let unchangedLowPower = await registry.lookup(operation: "settings.set", subSetting: "low_power")
        XCTAssertTrue(updatedBrightness!.flags.deviceVerified)
        XCTAssertFalse(unchangedVolume!.flags.deviceVerified)
        XCTAssertFalse(unchangedLowPower!.flags.deviceVerified)
    }

    // MARK: - Flash Request Builder & SSE Parser (Spec §9.1, §10.1)

    func testFlashRequestDisablesServerThinkingAndFiltersReasoningSSE() throws {
        let client = FlashDirectHTTPClient(config: FlashProviderConfig(thinkingMode: .disabled))
        let bodyData = try client.buildRequestBody(messages: [FlashMessage(role: "user", content: "你好")], stream: true)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        let thinking = try XCTUnwrap(obj["thinking"] as? [String: Any])
        XCTAssertEqual(thinking["type"] as? String, "disabled")
        XCTAssertEqual(obj["reasoning_effort"] as? String, "none")

        // Hidden reasoning_content must NEVER emit user-visible delta
        let reasoningLine = #"data: {"choices":[{"delta":{"reasoning_content":"secret chain of thought"}}]}"#
        let parsedReasoning = FlashDirectHTTPClient.parseSSEContentDelta(fromLine: reasoningLine)
        XCTAssertNil(parsedReasoning.delta)
        XCTAssertFalse(parsedReasoning.done)

        let contentLine = #"data: {"choices":[{"delta":{"content":"你好！"}}]}"#
        let parsedContent = FlashDirectHTTPClient.parseSSEContentDelta(fromLine: contentLine)
        XCTAssertEqual(parsedContent.delta, "你好！")

        let doneLine = "data: [DONE]"
        XCTAssertTrue(FlashDirectHTTPClient.parseSSEContentDelta(fromLine: doneLine).done)

        // Malformed JSON decision must throw instead of silently guessing
        XCTAssertThrowsError(try FlashDirectHTTPClient.parseModelResponse("{invalid json", userMessageID: "m1", wasStreamedAnswer: false))
    }

    // MARK: - Control API Result Contract Validator (Spec §8.3)

    func testControlAPIValidatorChecksExitCodeRequestIDAndReadbackTolerance() {
        let adapter = ControlAPIAdapter(iosctlPath: nil, executionLocality: .fixtureIsolated)
        let reqID = "11111111-1111-1111-1111-111111111111"

        // Valid verified brightness write within 0.005 tolerance
        let validJSON = """
        {"schema":"ios-control-bridge.result.v1","operation":"settings.set","request_id":"\(reqID)","status":"verified","observed_at":"2026-12-29T07:00:00Z","complete_for_scope":true,"source":"BrightnessSystemClient","data":{"setting":"brightness","before":0.5,"requested":0.35,"readback":0.352}}
        """
        let okReceipt = adapter.validateAndBuildReceipt(
            stdout: Data(validJSON.utf8),
            exitCode: 0,
            expectedOperation: "settings.set",
            expectedRequestID: reqID,
            requestedParameters: ["setting": .string("brightness"), "value": .number(0.35)],
            toolCallID: "tc1"
        )
        XCTAssertEqual(okReceipt.status, .verified)
        XCTAssertEqual(okReceipt.verificationStatus, .fixtureTested)

        // Mismatched exit code (exit 4 when JSON claims verified) -> rejected as error
        let badExit = adapter.validateAndBuildReceipt(
            stdout: Data(validJSON.utf8),
            exitCode: 4,
            expectedOperation: "settings.set",
            expectedRequestID: reqID,
            requestedParameters: ["setting": .string("brightness"), "value": .number(0.35)],
            toolCallID: "tc2"
        )
        XCTAssertEqual(badExit.status, .error)
        XCTAssertTrue(badExit.reason?.contains("exit_code_status_mismatch") == true)

        // Readback drift > 0.005 -> downgraded to partial (NEVER verified!)
        let driftJSON = """
        {"schema":"ios-control-bridge.result.v1","operation":"settings.set","request_id":"\(reqID)","status":"verified","observed_at":"2026-12-29T07:00:00Z","complete_for_scope":true,"source":"BrightnessSystemClient","data":{"setting":"brightness","before":0.5,"requested":0.35,"readback":0.60}}
        """
        let driftReceipt = adapter.validateAndBuildReceipt(
            stdout: Data(driftJSON.utf8),
            exitCode: 0,
            expectedOperation: "settings.set",
            expectedRequestID: reqID,
            requestedParameters: ["setting": .string("brightness"), "value": .number(0.35)],
            toolCallID: "tc3"
        )
        XCTAssertEqual(driftReceipt.status, .partial)
        XCTAssertEqual(driftReceipt.reason, "readback_tolerance_mismatch")
    }

    // MARK: - Task State Machine & Secret Redactor

    func testTaskStateMachineAndSecretRedaction() {
        XCTAssertTrue(TaskState.received.canTransition(to: .planning))
        XCTAssertTrue(TaskState.running.canTransition(to: .unknown))
        XCTAssertTrue(TaskState.unknown.canTransition(to: .verifying))
        XCTAssertFalse(TaskState.succeeded.canTransition(to: .running))
        XCTAssertFalse(TaskState.cancelled.canTransition(to: .succeeded))

        let raw = "Authorization: Bearer super_secret_token_987654321 and sk-livekey1234567890abcdef"
        let redacted = SecretRedactor.redact(raw, knownSecrets: ["my_custom_secret_xyz"])
        XCTAssertFalse(redacted.contains("super_secret_token_987654321"))
        XCTAssertFalse(redacted.contains("sk-livekey1234567890abcdef"))
    }
}
