import Foundation

/// Versioned local IPC protocol constants enforcing Spec §6.4 and §6.5.
public enum IPCProtocolConstants {
    public static let currentVersion = 1
    public static let minSupportedVersion = 1
    public static let maxSupportedVersion = 1
    public static let maxFrameBytes = 2 * 1024 * 1024 // 2 MiB hard frame cap (Spec §6.4)
    public static let defaultRequestTimeoutSeconds: TimeInterval = 30
}

/// Complete set of 16 required local IPC methods from Spec §6.5 plus session handshake and execd broker call.
public enum IPCMethod: String, Codable, Sendable, CaseIterable {
    // Protocol negotiation & mutual auth (Spec §6.4)
    case handshake = "Handshake"
    case authenticate = "Authenticate"

    // 16 mandatory client-to-agentd interfaces (Spec §6.5)
    case submitMessage = "SubmitMessage"
    case subscribeEvents = "SubscribeEvents"
    case getConversation = "GetConversation"
    case listConversations = "ListConversations"
    case getTask = "GetTask"
    case listTasks = "ListTasks"
    case cancelTask = "CancelTask"
    case approveAction = "ApproveAction"
    case rejectAction = "RejectAction"
    case getCapabilities = "GetCapabilities"
    case getMemory = "GetMemory"
    case updateMemory = "UpdateMemory"
    case deleteMemory = "DeleteMemory"
    case getPermissions = "GetPermissions"
    case revokePermission = "RevokePermission"
    case getDiagnostics = "GetDiagnostics"

    // Phase 2 extensions (Unknown reconciliation & bounded pre-authorization rule management)
    case reconcileTask = "ReconcileTask"
    case createPreAuthorization = "CreatePreAuthorization"

    // Dedicated agentd -> agent-execd restricted execution RPC (Spec §6.3)
    case executeTool = "ExecuteTool"
}

public struct IPCRequestEnvelope: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let requestID: String
    public let method: IPCMethod
    public let sessionToken: String?
    public let payloadJSON: String
    public let sentAt: Date

    public init(
        protocolVersion: Int = IPCProtocolConstants.currentVersion,
        requestID: String = UUID().uuidString,
        method: IPCMethod,
        sessionToken: String? = nil,
        payloadJSON: String = "{}",
        sentAt: Date = Date()
    ) {
        self.protocolVersion = protocolVersion
        self.requestID = requestID
        self.method = method
        self.sessionToken = sessionToken
        self.payloadJSON = payloadJSON
        self.sentAt = sentAt
    }
}

public struct IPCErrorPayload: Codable, Sendable, Equatable, Error {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

public struct IPCResponseEnvelope: Codable, Sendable, Equatable {
    public let protocolVersion: Int
    public let requestID: String
    public let ok: Bool
    public let payloadJSON: String?
    public let error: IPCErrorPayload?
    public let respondedAt: Date

    public init(
        protocolVersion: Int = IPCProtocolConstants.currentVersion,
        requestID: String,
        ok: Bool,
        payloadJSON: String? = nil,
        error: IPCErrorPayload? = nil,
        respondedAt: Date = Date()
    ) {
        self.protocolVersion = protocolVersion
        self.requestID = requestID
        self.ok = ok
        self.payloadJSON = payloadJSON
        self.error = error
        self.respondedAt = respondedAt
    }
}

// MARK: - Handshake & Authentication Payloads

public struct IPCHandshakeRequest: Codable, Sendable, Equatable {
    public let clientName: String
    public let minVersion: Int
    public let maxVersion: Int
    public let clientNonce: String

    public init(clientName: String, minVersion: Int = 1, maxVersion: Int = 1, clientNonce: String) {
        self.clientName = clientName
        self.minVersion = minVersion
        self.maxVersion = maxVersion
        self.clientNonce = clientNonce
    }
}

public struct IPCHandshakeResponse: Codable, Sendable, Equatable {
    public let negotiatedVersion: Int
    public let daemonGenerationID: String
    public let serverNonce: String
    public let challengeID: String

    public init(negotiatedVersion: Int, daemonGenerationID: String, serverNonce: String, challengeID: String) {
        self.negotiatedVersion = negotiatedVersion
        self.daemonGenerationID = daemonGenerationID
        self.serverNonce = serverNonce
        self.challengeID = challengeID
    }
}

public struct IPCAuthenticateRequest: Codable, Sendable, Equatable {
    public let challengeID: String
    public let clientName: String
    public let hmacHex: String

    public init(challengeID: String, clientName: String, hmacHex: String) {
        self.challengeID = challengeID
        self.clientName = clientName
        self.hmacHex = hmacHex
    }
}

public struct IPCAuthenticateResponse: Codable, Sendable, Equatable {
    public let sessionToken: String
    public let expiresAt: Date
    public let daemonGenerationID: String

    public init(sessionToken: String, expiresAt: Date, daemonGenerationID: String) {
        self.sessionToken = sessionToken
        self.expiresAt = expiresAt
        self.daemonGenerationID = daemonGenerationID
    }
}

// MARK: - Method Request/Response DTOs (Spec §6.5)

public struct SubmitMessageRequest: Codable, Sendable, Equatable {
    public let conversationID: String?
    public let clientMessageID: String
    public let text: String
    public let preferences: MessageRoutingPreferences

    public init(
        conversationID: String? = nil,
        clientMessageID: String = UUID().uuidString,
        text: String,
        preferences: MessageRoutingPreferences = MessageRoutingPreferences()
    ) {
        self.conversationID = conversationID
        self.clientMessageID = clientMessageID
        self.text = text
        self.preferences = preferences
    }
}

public struct SubmitMessageResponse: Codable, Sendable, Equatable {
    public let conversationID: String
    public let userMessage: MessageRecord
    public let assistantMessage: MessageRecord?
    public let task: TaskRecord?
    public let pendingApproval: ApprovalRequestRecord?
    public let receipt: ExecutionReceipt?
    public let deduplicated: Bool
    public let trace: TelemetryTrace

    public init(
        conversationID: String,
        userMessage: MessageRecord,
        assistantMessage: MessageRecord? = nil,
        task: TaskRecord? = nil,
        pendingApproval: ApprovalRequestRecord? = nil,
        receipt: ExecutionReceipt? = nil,
        deduplicated: Bool = false,
        trace: TelemetryTrace
    ) {
        self.conversationID = conversationID
        self.userMessage = userMessage
        self.assistantMessage = assistantMessage
        self.task = task
        self.pendingApproval = pendingApproval
        self.receipt = receipt
        self.deduplicated = deduplicated
        self.trace = trace
    }
}

public struct SubscribeEventsRequest: Codable, Sendable, Equatable {
    public let afterSequence: Int64
    public let conversationID: String?
    public let limit: Int

    public init(afterSequence: Int64 = 0, conversationID: String? = nil, limit: Int = 100) {
        self.afterSequence = afterSequence
        self.conversationID = conversationID
        self.limit = limit
    }
}

public struct SubscribeEventsResponse: Codable, Sendable, Equatable {
    public let events: [AgentEventEnvelope]
    public let latestSequence: Int64

    public init(events: [AgentEventEnvelope], latestSequence: Int64) {
        self.events = events
        self.latestSequence = latestSequence
    }
}

public struct GetConversationRequest: Codable, Sendable, Equatable {
    public let conversationID: String
    public let limit: Int

    public init(conversationID: String, limit: Int = 100) {
        self.conversationID = conversationID
        self.limit = limit
    }
}

public struct GetConversationResponse: Codable, Sendable, Equatable {
    public let conversation: ConversationRecord
    public let messages: [MessageRecord]
    public let pendingApprovals: [ApprovalRequestRecord]

    public init(
        conversation: ConversationRecord,
        messages: [MessageRecord],
        pendingApprovals: [ApprovalRequestRecord]
    ) {
        self.conversation = conversation
        self.messages = messages
        self.pendingApprovals = pendingApprovals
    }
}

public struct ListConversationsRequest: Codable, Sendable, Equatable {
    public let query: String?
    public let limit: Int

    public init(query: String? = nil, limit: Int = 50) {
        self.query = query
        self.limit = limit
    }
}

public struct ListConversationsResponse: Codable, Sendable, Equatable {
    public let conversations: [ConversationRecord]

    public init(conversations: [ConversationRecord]) {
        self.conversations = conversations
    }
}

public struct GetTaskRequest: Codable, Sendable, Equatable {
    public let taskID: String
    public init(taskID: String) { self.taskID = taskID }
}

public struct GetTaskResponse: Codable, Sendable, Equatable {
    public let task: TaskRecord
    public let steps: [TaskStepRecord]
    public let events: [TaskEventRecord]
    public let receipts: [ExecutionReceipt]

    public init(task: TaskRecord, steps: [TaskStepRecord], events: [TaskEventRecord], receipts: [ExecutionReceipt]) {
        self.task = task
        self.steps = steps
        self.events = events
        self.receipts = receipts
    }
}

public struct ListTasksRequest: Codable, Sendable, Equatable {
    public let conversationID: String?
    public let activeOnly: Bool
    public let limit: Int

    public init(conversationID: String? = nil, activeOnly: Bool = false, limit: Int = 50) {
        self.conversationID = conversationID
        self.activeOnly = activeOnly
        self.limit = limit
    }
}

public struct ListTasksResponse: Codable, Sendable, Equatable {
    public let tasks: [TaskRecord]
    public init(tasks: [TaskRecord]) { self.tasks = tasks }
}

public struct CancelTaskRequest: Codable, Sendable, Equatable {
    public let taskID: String
    public let reason: String?

    public init(taskID: String, reason: String? = nil) {
        self.taskID = taskID
        self.reason = reason
    }
}

public struct CancelTaskResponse: Codable, Sendable, Equatable {
    public let task: TaskRecord
    public let remoteStopConfirmed: Bool
    public let note: String

    public init(task: TaskRecord, remoteStopConfirmed: Bool, note: String) {
        self.task = task
        self.remoteStopConfirmed = remoteStopConfirmed
        self.note = note
    }
}

public struct ApprovalDecisionRequest: Codable, Sendable, Equatable {
    public let approvalID: String
    public let reason: String?

    public init(approvalID: String, reason: String? = nil) {
        self.approvalID = approvalID
        self.reason = reason
    }
}

public struct ApprovalDecisionResponse: Codable, Sendable, Equatable {
    public let approval: ApprovalRequestRecord
    public let task: TaskRecord?
    public let assistantMessage: MessageRecord?
    public let receipt: ExecutionReceipt?

    public init(
        approval: ApprovalRequestRecord,
        task: TaskRecord? = nil,
        assistantMessage: MessageRecord? = nil,
        receipt: ExecutionReceipt? = nil
    ) {
        self.approval = approval
        self.task = task
        self.assistantMessage = assistantMessage
        self.receipt = receipt
    }
}

public struct GetCapabilitiesRequest: Codable, Sendable, Equatable {
    public let operationPrefix: String?
    public init(operationPrefix: String? = nil) { self.operationPrefix = operationPrefix }
}

public struct GetCapabilitiesResponse: Codable, Sendable, Equatable {
    public let capabilities: [CapabilityRecord]
    public init(capabilities: [CapabilityRecord]) { self.capabilities = capabilities }
}

public struct GetMemoryRequest: Codable, Sendable, Equatable {
    public let query: String?
    public let tier: MemoryTier?
    public let limit: Int

    public init(query: String? = nil, tier: MemoryTier? = nil, limit: Int = 50) {
        self.query = query
        self.tier = tier
        self.limit = limit
    }
}

public struct GetMemoryResponse: Codable, Sendable, Equatable {
    public let items: [MemoryItem]
    public init(items: [MemoryItem]) { self.items = items }
}

public struct UpdateMemoryRequest: Codable, Sendable, Equatable {
    public let id: String?
    public let tier: MemoryTier
    public let content: String
    public let sensitivity: MemorySensitivity
    public let allowedModelScopes: [String]
    public let confirmationStatus: MemoryConfirmationStatus
    public let reason: String

    public init(
        id: String? = nil,
        tier: MemoryTier = .longTerm,
        content: String,
        sensitivity: MemorySensitivity = .normal,
        allowedModelScopes: [String] = ["local"],
        confirmationStatus: MemoryConfirmationStatus = .confirmed,
        reason: String = "user_update"
    ) {
        self.id = id
        self.tier = tier
        self.content = content
        self.sensitivity = sensitivity
        self.allowedModelScopes = allowedModelScopes
        self.confirmationStatus = confirmationStatus
        self.reason = reason
    }
}

public struct DeleteMemoryRequest: Codable, Sendable, Equatable {
    public let id: String
    public init(id: String) { self.id = id }
}

public struct DeleteMemoryResponse: Codable, Sendable, Equatable {
    public let deleted: Bool
    public let localNote: String

    public init(deleted: Bool, localNote: String) {
        self.deleted = deleted
        self.localNote = localNote
    }
}

public struct GetPermissionsResponse: Codable, Sendable, Equatable {
    public let preAuthorizations: [PreAuthorizationRule]
    public let providerAuthorizations: [ProviderDataAuthorization]
    public let pendingApprovals: [ApprovalRequestRecord]
    public let recentAuditEvents: [AuditEventRecord]

    public init(
        preAuthorizations: [PreAuthorizationRule],
        providerAuthorizations: [ProviderDataAuthorization],
        pendingApprovals: [ApprovalRequestRecord],
        recentAuditEvents: [AuditEventRecord]
    ) {
        self.preAuthorizations = preAuthorizations
        self.providerAuthorizations = providerAuthorizations
        self.pendingApprovals = pendingApprovals
        self.recentAuditEvents = recentAuditEvents
    }
}

public struct RevokePermissionRequest: Codable, Sendable, Equatable {
    public let permissionID: String
    public let kind: String // "pre_authorization" or "provider_authorization"

    public init(permissionID: String, kind: String) {
        self.permissionID = permissionID
        self.kind = kind
    }
}

public struct RevokePermissionResponse: Codable, Sendable, Equatable {
    public let revoked: Bool
    public init(revoked: Bool) { self.revoked = revoked }
}

/// Request from agentd -> agent-execd (Spec §6.3, §17.7).
public struct BrokerExecuteRequest: Codable, Sendable, Equatable {
    public let requestID: String
    public let taskID: String
    public let operation: String
    public let parameters: [String: JSONValue]
    public let permit: SingleUsePermit?
    public let allowDiagnosticUnverified: Bool

    public init(
        requestID: String = UUID().uuidString,
        taskID: String,
        operation: String,
        parameters: [String: JSONValue] = [:],
        permit: SingleUsePermit? = nil,
        allowDiagnosticUnverified: Bool = false
    ) {
        self.requestID = requestID
        self.taskID = taskID
        self.operation = operation
        self.parameters = parameters
        self.permit = permit
        self.allowDiagnosticUnverified = allowDiagnosticUnverified
    }
}

public struct BrokerExecuteResponse: Codable, Sendable, Equatable {
    public let receipt: ExecutionReceipt
    public init(receipt: ExecutionReceipt) { self.receipt = receipt }
}

/// Phase 2 read-only reconciliation for `Unknown` tasks (Spec §15.2).
public struct ReconcileTaskRequest: Codable, Sendable, Equatable {
    public let taskID: String
    public let allowDiagnosticUnverified: Bool

    public init(taskID: String, allowDiagnosticUnverified: Bool = false) {
        self.taskID = taskID
        self.allowDiagnosticUnverified = allowDiagnosticUnverified
    }
}

public struct ReconcileTaskResponse: Codable, Sendable, Equatable {
    public let task: TaskRecord
    public let readOnlyReceipt: ExecutionReceipt?
    public let pendingApproval: ApprovalRequestRecord?
    public let summary: String

    public init(
        task: TaskRecord,
        readOnlyReceipt: ExecutionReceipt? = nil,
        pendingApproval: ApprovalRequestRecord? = nil,
        summary: String
    ) {
        self.task = task
        self.readOnlyReceipt = readOnlyReceipt
        self.pendingApproval = pendingApproval
        self.summary = summary
    }
}

