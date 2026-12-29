import Foundation

/// Verification status taxonomy defined in Architecture Spec §28.
/// Never promote BUILD_PASSED, HOST_TESTED, or FIXTURE_TESTED to VPHONE_VERIFIED or DEVICE_VERIFIED.
public enum VerificationStatus: String, Codable, Sendable, CaseIterable {
    case planned = "PLANNED"
    case implemented = "IMPLEMENTED"
    case buildPassed = "BUILD_PASSED"
    case hostTested = "HOST_TESTED"
    case fixtureTested = "FIXTURE_TESTED"
    case vphoneVerified = "VPHONE_VERIFIED"
    case deviceVerified = "DEVICE_VERIFIED"
    case partial = "PARTIAL"
    case unavailable = "UNAVAILABLE"
    case failed = "FAILED"
}

/// Jailbreak bootstrap scheme classification (Spec §7.1).
public enum BootstrapType: String, Codable, Sendable, Equatable {
    case rootHide = "roothide"
    case rootless = "rootless"
    case rootful = "rootful"
    case unjailbroken = "unjailbroken"
    case hostSimulation = "host_simulation"
    case unknown = "unknown"
}

/// Device form-factor / execution environment distinction (Spec §7.1, §23.2, §28).
public enum DeviceKind: String, Codable, Sendable, Equatable {
    case vphone = "vphone"
    case physicalIPhone = "physical_iphone"
    case iosSimulator = "ios_simulator"
    case linuxHost = "linux_host"
    case macOSHost = "macos_host"
    case unknown = "unknown"
}

/// Backend implementation identifier for a capability (Spec §8.1, §8.5).
public enum CapabilityBackend: String, Codable, Sendable, Equatable, Hashable {
    case applePublicFramework = "apple_public_framework"
    case controlAPI = "control_api"
    case nativeHelper = "native_helper"
    case springBoardBridge = "springboard_bridge"
    case remoteBridgeVisual = "remote_bridge_visual"
    case localCore = "local_core"
    case openCode = "opencode"
    case codex = "codex"
    case dot = "dot"
}

/// Fine-grained capability key distinguishing operation, sub-setting, backend, OS build,
/// device kind, execution identity, component version, and artifact version (Spec §8.5).
public struct CapabilityKey: Codable, Sendable, Equatable, Hashable {
    public let operation: String
    public let subSetting: String?
    public let backend: CapabilityBackend
    public let osBuild: String
    public let deviceKind: DeviceKind
    public let executionIdentity: String
    public let componentVersion: String
    public let artifactVersion: String

    public init(
        operation: String,
        subSetting: String? = nil,
        backend: CapabilityBackend,
        osBuild: String,
        deviceKind: DeviceKind,
        executionIdentity: String,
        componentVersion: String,
        artifactVersion: String
    ) {
        self.operation = operation
        self.subSetting = subSetting
        self.backend = backend
        self.osBuild = osBuild
        self.deviceKind = deviceKind
        self.executionIdentity = executionIdentity
        self.componentVersion = componentVersion
        self.artifactVersion = artifactVersion
    }

    public var canonicalID: String {
        let sub = subSetting.map { ":\($0)" } ?? ""
        return "\(operation)\(sub)@\(backend.rawValue)#\(osBuild):\(deviceKind.rawValue):\(executionIdentity)"
    }
}

/// Eight independent runtime capability flags required by Spec §8.5.
public struct CapabilityFlags: Codable, Sendable, Equatable {
    public var implemented: Bool
    public var buildCompatible: Bool
    public var runtimeReady: Bool
    public var authorized: Bool
    public var deviceVerified: Bool
    public var available: Bool
    public var degraded: Bool
    public var unsupported: Bool

    public init(
        implemented: Bool = false,
        buildCompatible: Bool = false,
        runtimeReady: Bool = false,
        authorized: Bool = false,
        deviceVerified: Bool = false,
        available: Bool = false,
        degraded: Bool = false,
        unsupported: Bool = true
    ) {
        self.implemented = implemented
        self.buildCompatible = buildCompatible
        self.runtimeReady = runtimeReady
        self.authorized = authorized
        self.deviceVerified = deviceVerified
        self.available = available
        self.degraded = degraded
        self.unsupported = unsupported
    }

    /// True only when the capability is safe to expose for normal chat execution.
    public var isExecutableInNormalMode: Bool {
        implemented && buildCompatible && runtimeReady && authorized && deviceVerified && available && !unsupported
    }
}

/// Capability registry entry binding key, flags, verification status, risk level, and evidence notes.
public struct CapabilityRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String { key.canonicalID }
    public let key: CapabilityKey
    public let summary: String
    public let mutatesState: Bool
    public let defaultRiskLevel: RiskLevel
    public var flags: CapabilityFlags
    public var verificationStatus: VerificationStatus
    public var reason: String?
    public var evidenceReference: String?
    public var historicalVerifiedBuilds: [String]
    public var diagnosticOnly: Bool

    public init(
        key: CapabilityKey,
        summary: String,
        mutatesState: Bool,
        defaultRiskLevel: RiskLevel,
        flags: CapabilityFlags,
        verificationStatus: VerificationStatus,
        reason: String? = nil,
        evidenceReference: String? = nil,
        historicalVerifiedBuilds: [String] = [],
        diagnosticOnly: Bool = false
    ) {
        self.key = key
        self.summary = summary
        self.mutatesState = mutatesState
        self.defaultRiskLevel = defaultRiskLevel
        self.flags = flags
        self.verificationStatus = verificationStatus
        self.reason = reason
        self.evidenceReference = evidenceReference
        self.historicalVerifiedBuilds = historicalVerifiedBuilds
        self.diagnosticOnly = diagnosticOnly
    }
}

/// Complete device verification record matching Spec §28.
public struct DeviceVerificationRecord: Codable, Sendable, Equatable {
    public let testDate: String
    public let deviceModel: String
    public let deviceKind: DeviceKind
    public let iosVersion: String
    public let iosBuild: String
    public let jailbreakEnvironment: String
    public let bootstrapType: BootstrapType
    public let packageVersion: String
    public let sourceCommit: String
    public let artifactSHA256: String
    public let executionUID: UInt32
    public let requiredPermissions: [String]
    public let operationTested: String
    public let expectedResult: String
    public let actualResult: String
    public let readbackResult: String
    public let originalStateRestored: Bool
    public let systemCrashOccurred: Bool
    public let safeModeTriggered: Bool
    public let unverifiedBoundaries: [String]
    public let status: VerificationStatus

    public init(
        testDate: String,
        deviceModel: String,
        deviceKind: DeviceKind,
        iosVersion: String,
        iosBuild: String,
        jailbreakEnvironment: String,
        bootstrapType: BootstrapType,
        packageVersion: String,
        sourceCommit: String,
        artifactSHA256: String,
        executionUID: UInt32,
        requiredPermissions: [String],
        operationTested: String,
        expectedResult: String,
        actualResult: String,
        readbackResult: String,
        originalStateRestored: Bool,
        systemCrashOccurred: Bool,
        safeModeTriggered: Bool,
        unverifiedBoundaries: [String],
        status: VerificationStatus
    ) {
        self.testDate = testDate
        self.deviceModel = deviceModel
        self.deviceKind = deviceKind
        self.iosVersion = iosVersion
        self.iosBuild = iosBuild
        self.jailbreakEnvironment = jailbreakEnvironment
        self.bootstrapType = bootstrapType
        self.packageVersion = packageVersion
        self.sourceCommit = sourceCommit
        self.artifactSHA256 = artifactSHA256
        self.executionUID = executionUID
        self.requiredPermissions = requiredPermissions
        self.operationTested = operationTested
        self.expectedResult = expectedResult
        self.actualResult = actualResult
        self.readbackResult = readbackResult
        self.originalStateRestored = originalStateRestored
        self.systemCrashOccurred = systemCrashOccurred
        self.safeModeTriggered = safeModeTriggered
        self.unverifiedBoundaries = unverifiedBoundaries
        self.status = status
    }
}
