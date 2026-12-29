import Foundation

/// Authoritative Task State Machine defined in Spec §15.1.
/// Unknown is a mandatory state when write submission occurs and readback is interrupted.
public enum TaskState: String, Codable, Sendable, CaseIterable {
    case received = "Received"
    case planning = "Planning"
    case needClarification = "NeedClarification"
    case awaitingApproval = "AwaitingApproval"
    case queued = "Queued"
    case running = "Running"
    case waitingExternal = "WaitingExternal"
    case waitingDevice = "WaitingDevice"
    case verifying = "Verifying"
    case succeeded = "Succeeded"
    case partial = "Partial"
    case unknown = "Unknown"
    case failed = "Failed"
    case cancelling = "Cancelling"
    case cancelled = "Cancelled"

    public var isTerminal: Bool {
        switch self {
        case .succeeded, .partial, .failed, .cancelled:
            return true
        default:
            return false
        }
    }

    /// Valid transitions strictly enforcing Spec §15.1 state diagram.
    public func canTransition(to next: TaskState) -> Bool {
        switch (self, next) {
        case (.received, .planning), (.received, .failed), (.received, .cancelled):
            return true
        case (.planning, .needClarification),
             (.planning, .awaitingApproval),
             (.planning, .queued),
             (.planning, .succeeded),
             (.planning, .failed),
             (.planning, .cancelled):
            return true
        case (.needClarification, .planning), (.needClarification, .cancelled):
            return true
        case (.awaitingApproval, .queued), (.awaitingApproval, .partial), (.awaitingApproval, .cancelled):
            return true
        case (.queued, .running), (.queued, .cancelling), (.queued, .cancelled), (.queued, .failed):
            return true
        case (.running, .awaitingApproval),
             (.running, .waitingExternal),
             (.running, .waitingDevice),
             (.running, .verifying),
             (.running, .unknown),
             (.running, .failed),
             (.running, .cancelling):
            return true
        case (.waitingExternal, .verifying), (.waitingExternal, .cancelling), (.waitingExternal, .unknown), (.waitingExternal, .failed):
            return true
        case (.waitingDevice, .planning), (.waitingDevice, .cancelling), (.waitingDevice, .cancelled):
            return true
        case (.verifying, .succeeded), (.verifying, .partial), (.verifying, .unknown), (.verifying, .failed):
            return true
        case (.unknown, .verifying), (.unknown, .awaitingApproval), (.unknown, .succeeded), (.unknown, .failed), (.unknown, .cancelled):
            return true
        case (.cancelling, .cancelled), (.cancelling, .unknown):
            return true
        default:
            return false
        }
    }
}

public enum ExecutorKind: String, Codable, Sendable, CaseIterable {
    case localDeterministic = "local_deterministic"
    case flash = "flash"
    case localWorkflow = "local_workflow"
    case executionBroker = "agent_execd"
    case opencode = "opencode"
    case codex = "codex"
    case dot = "dot"
    case vision = "vision"
    case localModel = "local_model"
}

public struct TaskRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let conversationID: String
    public let initiatingMessageID: String
    public let idempotencyKey: String
    public var title: String
    public var goal: String
    public var state: TaskState
    public var executor: ExecutorKind
    public var targetResource: String?
    public var summary: String?
    public var errorReason: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        conversationID: String,
        initiatingMessageID: String,
        idempotencyKey: String = UUID().uuidString,
        title: String,
        goal: String,
        state: TaskState = .received,
        executor: ExecutorKind = .flash,
        targetResource: String? = nil,
        summary: String? = nil,
        errorReason: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.conversationID = conversationID
        self.initiatingMessageID = initiatingMessageID
        self.idempotencyKey = idempotencyKey
        self.title = title
        self.goal = goal
        self.state = state
        self.executor = executor
        self.targetResource = targetResource
        self.summary = summary
        self.errorReason = errorReason
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct TaskStepRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let taskID: String
    public let stepIndex: Int
    public let operation: String
    public var status: TaskState
    public let dependsOnStepIDs: [String]
    public var detail: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        taskID: String,
        stepIndex: Int,
        operation: String,
        status: TaskState = .queued,
        dependsOnStepIDs: [String] = [],
        detail: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.taskID = taskID
        self.stepIndex = stepIndex
        self.operation = operation
        self.status = status
        self.dependsOnStepIDs = dependsOnStepIDs
        self.detail = detail
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct TaskEventRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let taskID: String
    public let eventType: String
    public let state: TaskState
    public let message: String
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        taskID: String,
        eventType: String,
        state: TaskState,
        message: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.taskID = taskID
        self.eventType = eventType
        self.state = state
        self.message = message
        self.createdAt = createdAt
    }
}

/// External executor session/thread/request mapping (Spec §12.3).
public struct ExternalRunRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let taskID: String
    public let executor: ExecutorKind
    public let externalSessionID: String?
    public let externalThreadID: String?
    public let externalTurnID: String?
    public let externalRequestID: String?
    public var deliveryStatus: String?
    public var replyStatus: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        taskID: String,
        executor: ExecutorKind,
        externalSessionID: String? = nil,
        externalThreadID: String? = nil,
        externalTurnID: String? = nil,
        externalRequestID: String? = nil,
        deliveryStatus: String? = nil,
        replyStatus: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.taskID = taskID
        self.executor = executor
        self.externalSessionID = externalSessionID
        self.externalThreadID = externalThreadID
        self.externalTurnID = externalTurnID
        self.externalRequestID = externalRequestID
        self.deliveryStatus = deliveryStatus
        self.replyStatus = replyStatus
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// Unique final response ownership record enforced by database UNIQUE constraint on initiatingMessageID / taskID (Spec §16.3).
public struct FinalResponseRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let taskID: String
    public let initiatingMessageID: String
    public let assistantMessageID: String
    public let source: MessageSource
    public let attribution: ExecutionAttribution
    public let finalizedAt: Date

    public init(
        id: String = UUID().uuidString,
        taskID: String,
        initiatingMessageID: String,
        assistantMessageID: String,
        source: MessageSource,
        attribution: ExecutionAttribution,
        finalizedAt: Date = Date()
    ) {
        self.id = id
        self.taskID = taskID
        self.initiatingMessageID = initiatingMessageID
        self.assistantMessageID = assistantMessageID
        self.source = source
        self.attribution = attribution
        self.finalizedAt = finalizedAt
    }
}

/// Transactional Inbox record for external message deduplication (Spec §12.2, §16.3, §20.5).
public struct InboxRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let service: String
    public let account: String
    public let channel: String
    public let externalMessageID: String
    public let sequence: Int
    public let payloadJSON: String
    public let receivedAt: Date

    public init(
        id: String = UUID().uuidString,
        service: String,
        account: String,
        channel: String,
        externalMessageID: String,
        sequence: Int,
        payloadJSON: String,
        receivedAt: Date = Date()
    ) {
        self.id = id
        self.service = service
        self.account = account
        self.channel = channel
        self.externalMessageID = externalMessageID
        self.sequence = sequence
        self.payloadJSON = payloadJSON
        self.receivedAt = receivedAt
    }
}

/// Transactional Outbox record for idempotent external submission (Spec §12.2, §20.4).
public struct OutboxRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let taskID: String
    public let targetService: String
    public let idempotencyKey: String
    public let payloadJSON: String
    public var status: String
    public var remoteRequestID: String?
    public var attemptCount: Int
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        taskID: String,
        targetService: String,
        idempotencyKey: String,
        payloadJSON: String,
        status: String = "pending",
        remoteRequestID: String? = nil,
        attemptCount: Int = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.taskID = taskID
        self.targetService = targetService
        self.idempotencyKey = idempotencyKey
        self.payloadJSON = payloadJSON
        self.status = status
        self.remoteRequestID = remoteRequestID
        self.attemptCount = attemptCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}
