import Foundation

/// Message origin taxonomy required by Spec §12.4.
public enum MessageSource: String, Codable, Sendable, CaseIterable {
    case user
    case assistant
    case localSystem = "local_system"
    case flash
    case localModel = "local_model"
    case opencode
    case codex
    case dot
    case tool
    case proactive
    case approval
}

/// Reasoning vs execution locality attribution (Spec §12.4).
public enum ExecutionLocality: String, Codable, Sendable, Equatable {
    case localDevice = "local_device"
    case remoteCloud = "remote_cloud"
    case hybridRemoteReasoningLocalExecution = "hybrid_remote_reasoning_local_execution"
    case fixtureIsolated = "fixture_isolated"
    case unknown
}

/// Audit attribution attached to assistant replies and tool outcomes (Spec §12.4).
public struct ExecutionAttribution: Codable, Sendable, Equatable {
    public let reasoningModel: String?
    public let reasoningLocation: ExecutionLocality
    public let executionLocation: ExecutionLocality
    public let actualTools: [String]
    public let verificationStatus: VerificationStatus
    public let observedAt: Date

    public init(
        reasoningModel: String? = nil,
        reasoningLocation: ExecutionLocality = .localDevice,
        executionLocation: ExecutionLocality = .localDevice,
        actualTools: [String] = [],
        verificationStatus: VerificationStatus = .implemented,
        observedAt: Date = Date()
    ) {
        self.reasoningModel = reasoningModel
        self.reasoningLocation = reasoningLocation
        self.executionLocation = executionLocation
        self.actualTools = actualTools
        self.verificationStatus = verificationStatus
        self.observedAt = observedAt
    }

    public var summaryBadge: String {
        var parts: [String] = []
        if let model = reasoningModel, !model.isEmpty {
            parts.append("\(model) 理解")
        }
        switch executionLocation {
        case .localDevice: parts.append("iPhone 本机执行")
        case .remoteCloud: parts.append("云端执行")
        case .hybridRemoteReasoningLocalExecution: parts.append("云端理解 · 本机执行")
        case .fixtureIsolated: parts.append("隔离夹具验证")
        case .unknown: parts.append("执行位置未知")
        }
        switch verificationStatus {
        case .deviceVerified, .vphoneVerified: parts.append("已回读验证")
        case .fixtureTested: parts.append("夹具回读(非真机)")
        case .partial: parts.append("部分完成")
        case .unavailable: parts.append("能力不可用")
        case .failed: parts.append("执行失败")
        default: parts.append(verificationStatus.rawValue)
        }
        return parts.joined(separator: " · ")
    }
}

/// User routing preference hints from the UI (Spec §22.3).
/// Preferences may influence routing but NEVER override permission policy.
public struct MessageRoutingPreferences: Codable, Sendable, Equatable {
    public var localOnly: Bool
    public var preferDot: Bool
    public var preferCodex: Bool
    public var requestComplexLocalOperation: Bool
    public var doNotSaveMemory: Bool

    public init(
        localOnly: Bool = false,
        preferDot: Bool = false,
        preferCodex: Bool = false,
        requestComplexLocalOperation: Bool = false,
        doNotSaveMemory: Bool = false
    ) {
        self.localOnly = localOnly
        self.preferDot = preferDot
        self.preferCodex = preferCodex
        self.requestComplexLocalOperation = requestComplexLocalOperation
        self.doNotSaveMemory = doNotSaveMemory
    }
}

public struct ConversationRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var title: String
    public var summary: String?
    public var localOnlyDefault: Bool
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        title: String = "新对话",
        summary: String? = nil,
        localOnlyDefault: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.localOnlyDefault = localOnlyDefault
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct MessageRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let conversationID: String
    public let clientMessageID: String?
    public let source: MessageSource
    public var content: String
    public var taskID: String?
    public var attribution: ExecutionAttribution?
    public var isStreaming: Bool
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        conversationID: String,
        clientMessageID: String? = nil,
        source: MessageSource,
        content: String,
        taskID: String? = nil,
        attribution: ExecutionAttribution? = nil,
        isStreaming: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.conversationID = conversationID
        self.clientMessageID = clientMessageID
        self.source = source
        self.content = content
        self.taskID = taskID
        self.attribution = attribution
        self.isStreaming = isStreaming
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Four-tier personal memory taxonomy (Spec §13.1).
public enum MemoryTier: String, Codable, Sendable, CaseIterable {
    case working
    case episodic
    case longTerm = "long_term"
    case procedural
}

public enum MemorySensitivity: String, Codable, Sendable, CaseIterable {
    case normal
    case personal
    case privateSensitive = "private_sensitive"
}

public enum MemoryConfirmationStatus: String, Codable, Sendable {
    case proposed
    case confirmed
    case rejected
    case expired
}

public struct MemoryItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let tier: MemoryTier
    public var content: String
    public let sourceMessageID: String?
    public let createdAt: Date
    public var lastConfirmedAt: Date?
    public var expiresAt: Date?
    public var sensitivity: MemorySensitivity
    public var allowedModelScopes: [String]
    public var confirmationStatus: MemoryConfirmationStatus
    public var version: Int

    public init(
        id: String = UUID().uuidString,
        tier: MemoryTier,
        content: String,
        sourceMessageID: String? = nil,
        createdAt: Date = Date(),
        lastConfirmedAt: Date? = nil,
        expiresAt: Date? = nil,
        sensitivity: MemorySensitivity = .normal,
        allowedModelScopes: [String] = ["local"],
        confirmationStatus: MemoryConfirmationStatus = .proposed,
        version: Int = 1
    ) {
        self.id = id
        self.tier = tier
        self.content = content
        self.sourceMessageID = sourceMessageID
        self.createdAt = createdAt
        self.lastConfirmedAt = lastConfirmedAt
        self.expiresAt = expiresAt
        self.sensitivity = sensitivity
        self.allowedModelScopes = allowedModelScopes
        self.confirmationStatus = confirmationStatus
        self.version = version
    }
}

public struct MemoryRevision: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let memoryID: String
    public let previousContent: String
    public let newContent: String
    public let reason: String
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        memoryID: String,
        previousContent: String,
        newContent: String,
        reason: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.memoryID = memoryID
        self.previousContent = previousContent
        self.newContent = newContent
        self.reason = reason
        self.createdAt = createdAt
    }
}

/// End-to-end latency checkpoints T0–T10 using monotonic clock milliseconds (Spec §23.3).
public struct TelemetryTrace: Codable, Sendable, Equatable {
    public let traceID: String
    public let requestID: String
    public var t0UserSentMs: Double?
    public var t1PersistedMs: Double?
    public var t2ContextBuiltMs: Double?
    public var t3ModelRequestMs: Double?
    public var t4FirstTokenMs: Double?
    public var t5DecisionCompleteMs: Double?
    public var t6PolicyPassedMs: Double?
    public var t7ToolStartedMs: Double?
    public var t8SystemCallDoneMs: Double?
    public var t9ReadbackVerifiedMs: Double?
    public var t10UIPresentedMs: Double?
    public var executorUsed: String
    public var outcomeStatus: String

    public init(
        traceID: String = UUID().uuidString,
        requestID: String,
        executorUsed: String = "agentd",
        outcomeStatus: String = "in_progress"
    ) {
        self.traceID = traceID
        self.requestID = requestID
        self.executorUsed = executorUsed
        self.outcomeStatus = outcomeStatus
    }
}

public struct ComponentVersionInfo: Codable, Sendable, Equatable {
    public let name: String
    public let version: String
    public let path: String?
    public let available: Bool
    public let note: String?

    public init(name: String, version: String, path: String? = nil, available: Bool, note: String? = nil) {
        self.name = name
        self.version = version
        self.path = path
        self.available = available
        self.note = note
    }
}

/// Snapshot of runtime environment and diagnostic metrics (Spec §7.1, §22.3, §23).
public struct PlatformEnvironmentSnapshot: Codable, Sendable, Equatable {
    public let bootstrapType: BootstrapType
    public let bootstrapRoot: String?
    public let iosVersion: String
    public let iosBuild: String
    public let debianArchitecture: String
    public let executionUID: UInt32
    public let executionUser: String
    public let isRoot: Bool
    public let deviceKind: DeviceKind
    public let hardwareModel: String
    public let daemonGenerationID: String
    public let ipcTransport: String
    public let ipcHealthy: Bool
    public let components: [ComponentVersionInfo]
    public let observedAt: Date

    public init(
        bootstrapType: BootstrapType,
        bootstrapRoot: String?,
        iosVersion: String,
        iosBuild: String,
        debianArchitecture: String,
        executionUID: UInt32,
        executionUser: String,
        isRoot: Bool,
        deviceKind: DeviceKind,
        hardwareModel: String,
        daemonGenerationID: String,
        ipcTransport: String,
        ipcHealthy: Bool,
        components: [ComponentVersionInfo],
        observedAt: Date = Date()
    ) {
        self.bootstrapType = bootstrapType
        self.bootstrapRoot = bootstrapRoot
        self.iosVersion = iosVersion
        self.iosBuild = iosBuild
        self.debianArchitecture = debianArchitecture
        self.executionUID = executionUID
        self.executionUser = executionUser
        self.isRoot = isRoot
        self.deviceKind = deviceKind
        self.hardwareModel = hardwareModel
        self.daemonGenerationID = daemonGenerationID
        self.ipcTransport = ipcTransport
        self.ipcHealthy = ipcHealthy
        self.components = components
        self.observedAt = observedAt
    }
}

public struct DiagnosticsSnapshot: Codable, Sendable, Equatable {
    public let environment: PlatformEnvironmentSnapshot
    public let activeTasksCount: Int
    public let pendingApprovalsCount: Int
    public let capabilitiesTotal: Int
    public let capabilitiesExecutable: Int
    public let flashConfigured: Bool
    public let flashProviderID: String?
    public let openCodeRunningProcesses: Int
    public let codexRunningProcesses: Int
    public let recentTraces: [TelemetryTrace]
    public let sqliteJournalMode: String
    public let memoryResidentBytes: UInt64?

    public init(
        environment: PlatformEnvironmentSnapshot,
        activeTasksCount: Int,
        pendingApprovalsCount: Int,
        capabilitiesTotal: Int,
        capabilitiesExecutable: Int,
        flashConfigured: Bool,
        flashProviderID: String?,
        openCodeRunningProcesses: Int,
        codexRunningProcesses: Int,
        recentTraces: [TelemetryTrace],
        sqliteJournalMode: String,
        memoryResidentBytes: UInt64?
    ) {
        self.environment = environment
        self.activeTasksCount = activeTasksCount
        self.pendingApprovalsCount = pendingApprovalsCount
        self.capabilitiesTotal = capabilitiesTotal
        self.capabilitiesExecutable = capabilitiesExecutable
        self.flashConfigured = flashConfigured
        self.flashProviderID = flashProviderID
        self.openCodeRunningProcesses = openCodeRunningProcesses
        self.codexRunningProcesses = codexRunningProcesses
        self.recentTraces = recentTraces
        self.sqliteJournalMode = sqliteJournalMode
        self.memoryResidentBytes = memoryResidentBytes
    }
}

/// Verified working-memory object reference extracted from tool receipts (Spec §13.1, Phase 2).
/// Enables safe coreference resolution ("刚才那个提醒" -> concrete reminder_id) while writes still require approval.
public struct ConversationObjectReference: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let conversationID: String
    public let kind: String // e.g. "calendar", "event", "reminder_list", "reminder", "alarm", "setting", "file"
    public let objectID: String
    public let label: String
    public let sourceOperation: String
    public let updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        conversationID: String,
        kind: String,
        objectID: String,
        label: String,
        sourceOperation: String,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.conversationID = conversationID
        self.kind = kind
        self.objectID = objectID
        self.label = label
        self.sourceOperation = sourceOperation
        self.updatedAt = updatedAt
    }
}

