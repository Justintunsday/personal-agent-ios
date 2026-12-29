import Foundation

/// Phase 4 contracts for `iOSRemoteBridge` (`codex/device-observation`, Spec §18)
/// and `OpenCode CLI 2.6.7` headless + restricted MCP gateway (Spec §11.3, §6.3).

// MARK: - iOSRemoteBridge `IRB1` Wire Frame & Device Observation (Spec §18.1–§18.4)

public enum IRB1FrameType: UInt8, Codable, Sendable, CaseIterable {
    case auth = 1
    case control = 2
    case response = 3
    case video = 4
    case ping = 5
    case pong = 6
    case start = 128
    case stop = 129
    case credit = 130
    case hidLocalOnly = 131 // Local IPC only; NEVER accepted from network (shared/irb_protocol.h)
}

public struct IRB1Header: Sendable, Equatable {
    public static let size = 24
    public static let maxPayloadBytes: UInt32 = 8 * 1024 * 1024
    public static let maxControlBytes: UInt32 = 65_536
    public static let maxResponseBytes: UInt32 = 2 * 1024 * 1024
    public static let flagBinaryJPEG: UInt8 = 2

    public let type: IRB1FrameType
    public let flags: UInt8
    public let length: UInt32
    public let sequence: UInt32
    public let ptsUs: UInt64

    public init(type: IRB1FrameType, flags: UInt8 = 0, length: UInt32, sequence: UInt32, ptsUs: UInt64 = 0) {
        self.type = type
        self.flags = flags
        self.length = length
        self.sequence = sequence
        self.ptsUs = ptsUs
    }
}

public struct VisualInputDiagnostics: Codable, Sendable, Equatable {
    public let literalTextReady: Bool
    public let editableFocusConfirmed: Bool
    public let isSecureTextField: Bool
    public let backend: String?

    public init(
        literalTextReady: Bool,
        editableFocusConfirmed: Bool,
        isSecureTextField: Bool = false,
        backend: String? = "IOHIDUnicode/UTF16LE"
    ) {
        self.literalTextReady = literalTextReady
        self.editableFocusConfirmed = editableFocusConfirmed
        self.isSecureTextField = isSecureTextField
        self.backend = backend
    }
}

/// Snapshot metadata returned by `iOSRemoteBridge` `codex/device-observation` (Spec §18.1, §18.2).
/// Raw JPEG bytes stay ephemeral in memory only and are NEVER written to persistent logs by default.
public struct VisualObservationSnapshot: Sendable, Equatable {
    public let observationID: String
    public let frontmostBundleID: String
    public let isScreenLocked: Bool
    public let isSensitiveScreen: Bool
    public let inputDiagnostics: VisualInputDiagnostics
    public let width: Int
    public let height: Int
    public let capturedAt: Date
    public let ephemeralJPEGByteCount: Int

    public init(
        observationID: String,
        frontmostBundleID: String,
        isScreenLocked: Bool = false,
        isSensitiveScreen: Bool = false,
        inputDiagnostics: VisualInputDiagnostics = VisualInputDiagnostics(literalTextReady: false, editableFocusConfirmed: false),
        width: Int = 1179,
        height: Int = 2556,
        capturedAt: Date = Date(),
        ephemeralJPEGByteCount: Int = 0
    ) {
        self.observationID = observationID
        self.frontmostBundleID = frontmostBundleID
        self.isScreenLocked = isScreenLocked
        self.isSensitiveScreen = isSensitiveScreen
        self.inputDiagnostics = inputDiagnostics
        self.width = width
        self.height = height
        self.capturedAt = capturedAt
        self.ephemeralJPEGByteCount = ephemeralJPEGByteCount
    }
}

public enum VisualActionKind: String, Codable, Sendable, Equatable {
    case tap
    case swipe
    case insertText = "insert_text"
    case launchApp = "launch_app"
}

public struct VisualActionRequest: Codable, Sendable, Equatable {
    public let leaseID: String
    public let boundObservationID: String
    public let expectedBundleID: String
    public let kind: VisualActionKind
    public let normalizedX: Double?
    public let normalizedY: Double?
    public let endNormalizedX: Double?
    public let endNormalizedY: Double?
    public let text: String?
    public let targetBundleID: String?

    public init(
        leaseID: String,
        boundObservationID: String,
        expectedBundleID: String,
        kind: VisualActionKind,
        normalizedX: Double? = nil,
        normalizedY: Double? = nil,
        endNormalizedX: Double? = nil,
        endNormalizedY: Double? = nil,
        text: String? = nil,
        targetBundleID: String? = nil
    ) {
        self.leaseID = leaseID
        self.boundObservationID = boundObservationID
        self.expectedBundleID = expectedBundleID
        self.kind = kind
        self.normalizedX = normalizedX
        self.normalizedY = normalizedY
        self.endNormalizedX = endNormalizedX
        self.endNormalizedY = endNormalizedY
        self.text = text
        self.targetBundleID = targetBundleID
    }
}

/// First-edition bounded visual task limits per Spec §18.2 (max 10 input actions, max 120 seconds).
public struct VisualTaskBudget: Codable, Sendable, Equatable {
    public let maxInputActions: Int
    public let maxDurationSeconds: TimeInterval

    public init(maxInputActions: Int = 10, maxDurationSeconds: TimeInterval = 120) {
        self.maxInputActions = maxInputActions
        self.maxDurationSeconds = maxDurationSeconds
    }
}

// MARK: - OpenCode Headless & Restricted MCP Contracts (Spec §11.3, §6.3)

public struct OpenCodeTaskRequest: Codable, Sendable, Equatable {
    public let taskID: String
    public let prompt: String
    public let allowedTools: [String]
    public let maxDurationSeconds: TimeInterval
    public let idleTimeoutSeconds: TimeInterval

    public init(
        taskID: String,
        prompt: String,
        allowedTools: [String] = ["device.info", "calendar.events", "reminders.list"],
        maxDurationSeconds: TimeInterval = 120,
        idleTimeoutSeconds: TimeInterval = 30
    ) {
        self.taskID = taskID
        self.prompt = prompt
        self.allowedTools = allowedTools
        self.maxDurationSeconds = maxDurationSeconds
        self.idleTimeoutSeconds = idleTimeoutSeconds
    }
}

public struct OpenCodeTaskEvent: Codable, Sendable, Equatable {
    public let type: String
    public let text: String?
    public let toolName: String?
    public let rawLine: String

    public init(type: String, text: String? = nil, toolName: String? = nil, rawLine: String) {
        self.type = type
        self.text = text
        self.toolName = toolName
        self.rawLine = rawLine
    }
}

public struct RestrictedMCPCallRequest: Codable, Sendable, Equatable {
    public let jsonrpc: String
    public let id: String
    public let method: String
    public let taskID: String
    public let toolName: String
    public let arguments: [String: JSONValue]
    public let allowDiagnosticUnverified: Bool

    public init(
        jsonrpc: String = "2.0",
        id: String = UUID().uuidString,
        method: String = "tools/call",
        taskID: String,
        toolName: String,
        arguments: [String: JSONValue] = [:],
        allowDiagnosticUnverified: Bool = false
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.taskID = taskID
        self.toolName = toolName
        self.arguments = arguments
        self.allowDiagnosticUnverified = allowDiagnosticUnverified
    }
}

public struct RestrictedMCPCallResponse: Codable, Sendable, Equatable {
    public let jsonrpc: String
    public let id: String
    public let allowed: Bool
    public let requiresApproval: Bool
    public let approvalID: String?
    public let errorCode: String?
    public let message: String
    public let receipt: ExecutionReceipt?

    public init(
        jsonrpc: String = "2.0",
        id: String,
        allowed: Bool,
        requiresApproval: Bool = false,
        approvalID: String? = nil,
        errorCode: String? = nil,
        message: String,
        receipt: ExecutionReceipt? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.allowed = allowed
        self.requiresApproval = requiresApproval
        self.approvalID = approvalID
        self.errorCode = errorCode
        self.message = message
        self.receipt = receipt
    }
}
