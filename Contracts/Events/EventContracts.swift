import Foundation

/// Structured events streamed from agentd to subscribed UI clients via SubscribeEvents (Spec §6.5, §10.1).
public enum AgentEventKind: String, Codable, Sendable {
    case messageAccepted = "message_accepted"
    case assistantStreamDelta = "assistant_stream_delta"
    case assistantFinalized = "assistant_finalized"
    case taskStateChanged = "task_state_changed"
    case approvalRequired = "approval_required"
    case approvalResolved = "approval_resolved"
    case toolReceipt = "tool_receipt"
    case proactiveNotification = "proactive_notification"
    case capabilityMatrixUpdated = "capability_matrix_updated"
    case daemonError = "daemon_error"
}

public struct AgentEventEnvelope: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let sequence: Int64
    public let kind: AgentEventKind
    public let conversationID: String?
    public let taskID: String?
    public let messageID: String?
    public let textDelta: String?
    public let message: MessageRecord?
    public let task: TaskRecord?
    public let approval: ApprovalRequestRecord?
    public let receipt: ExecutionReceipt?
    public let errorMessage: String?
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        sequence: Int64,
        kind: AgentEventKind,
        conversationID: String? = nil,
        taskID: String? = nil,
        messageID: String? = nil,
        textDelta: String? = nil,
        message: MessageRecord? = nil,
        task: TaskRecord? = nil,
        approval: ApprovalRequestRecord? = nil,
        receipt: ExecutionReceipt? = nil,
        errorMessage: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.sequence = sequence
        self.kind = kind
        self.conversationID = conversationID
        self.taskID = taskID
        self.messageID = messageID
        self.textDelta = textDelta
        self.message = message
        self.task = task
        self.approval = approval
        self.receipt = receipt
        self.errorMessage = errorMessage
        self.createdAt = createdAt
    }
}
