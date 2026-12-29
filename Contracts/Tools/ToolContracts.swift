import Foundation

/// Strongly-typed Sendable JSON value for structured tool parameters and Control API payloads.
public enum JSONValue: Codable, Sendable, Equatable, Hashable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let int = try? container.decode(Int64.self) {
            self = .integer(int)
        } else if let double = try? container.decode(Double.self) {
            self = .number(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([JSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: JSONValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSONValue")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let v): try container.encode(v)
        case .integer(let v): try container.encode(v)
        case .number(let v): try container.encode(v)
        case .string(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var doubleValue: Double? {
        switch self {
        case .number(let d): return d
        case .integer(let i): return Double(i)
        default: return nil
        }
    }

    public var intValue: Int? {
        switch self {
        case .integer(let i): return Int(i)
        case .number(let d) where d.isFinite && d.rounded() == d: return Int(d)
        default: return nil
        }
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    /// Deterministic canonical JSON string (sorted keys) for permit parameter binding (Spec §17.7).
    public func canonicalJSONString() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        return String(decoding: data, as: UTF8.self)
    }
}

/// Control API result status and strict exit-code mapping (Spec §8.3, ios-control-bridge.result.v1).
public enum ControlAPIStatus: String, Codable, Sendable, Equatable {
    case verified
    case partial
    case unavailable
    case error

    public var expectedExitCode: Int32 {
        switch self {
        case .verified: return 0
        case .partial: return 2
        case .unavailable: return 3
        case .error: return 4
        }
    }
}

/// Preserves exact `ios-control-bridge.result.v1` JSON contract (Spec §8.3).
public struct ControlAPIResult: Codable, Sendable, Equatable {
    public static let expectedSchema = "ios-control-bridge.result.v1"

    public let schema: String
    public let operation: String
    public let requestID: String
    public let status: ControlAPIStatus
    public let observedAt: String
    public let completeForScope: Bool
    public let source: String?
    public let reason: String?
    public let data: [String: JSONValue]?

    enum CodingKeys: String, CodingKey {
        case schema
        case operation
        case requestID = "request_id"
        case status
        case observedAt = "observed_at"
        case completeForScope = "complete_for_scope"
        case source
        case reason
        case data
    }

    public init(
        schema: String = ControlAPIResult.expectedSchema,
        operation: String,
        requestID: String,
        status: ControlAPIStatus,
        observedAt: String,
        completeForScope: Bool,
        source: String? = nil,
        reason: String? = nil,
        data: [String: JSONValue]? = nil
    ) {
        self.schema = schema
        self.operation = operation
        self.requestID = requestID
        self.status = status
        self.observedAt = observedAt
        self.completeForScope = completeForScope
        self.source = source
        self.reason = reason
        self.data = data
    }
}

/// Eight allowed structured decision types from the L1 Flash layer (Spec §9.2).
public enum DecisionKind: String, Codable, Sendable, CaseIterable {
    case answer
    case clarify
    case proposeAction = "propose_action"
    case proposeWorkflow = "propose_workflow"
    case delegate
    case continueTask = "continue_task"
    case cancelTask = "cancel_task"
    case remember
}

/// Structured action/tool proposal returned by L1 model (Spec §9.2).
/// Model proposals NEVER carry authority; local policy always recalculates risk and authorization.
public struct ActionProposal: Codable, Sendable, Equatable {
    public let messageID: String
    public let intent: String
    public let targetCapability: String
    public let parameters: [String: JSONValue]
    public let targetReference: String?
    public let missingParameters: [String]
    public let expectedOutcome: String
    public let suggestedExecutor: ExecutorKind
    public let requiredDataScopes: [DataCategory]
    public let modelSuggestedRisk: RiskLevel?

    public init(
        messageID: String,
        intent: String,
        targetCapability: String,
        parameters: [String: JSONValue] = [:],
        targetReference: String? = nil,
        missingParameters: [String] = [],
        expectedOutcome: String = "",
        suggestedExecutor: ExecutorKind = .executionBroker,
        requiredDataScopes: [DataCategory] = [],
        modelSuggestedRisk: RiskLevel? = nil
    ) {
        self.messageID = messageID
        self.intent = intent
        self.targetCapability = targetCapability
        self.parameters = parameters
        self.targetReference = targetReference
        self.missingParameters = missingParameters
        self.expectedOutcome = expectedOutcome
        self.suggestedExecutor = suggestedExecutor
        self.requiredDataScopes = requiredDataScopes
        self.modelSuggestedRisk = modelSuggestedRisk
    }
}

/// Complete structured decision returned by L1 semantic decision layer (Spec §9.2).
public struct StructuredDecision: Codable, Sendable, Equatable {
    public let kind: DecisionKind
    public let answerText: String?
    public let clarificationQuestion: String?
    public let actionProposal: ActionProposal?
    public let workflowProposals: [ActionProposal]
    public let delegateTarget: ExecutorKind?
    public let delegateSummary: String?
    public let targetTaskID: String?
    public let memoryCandidate: String?
    public let memoryTier: MemoryTier?
    public let semanticGuardNotes: [String]

    public init(
        kind: DecisionKind,
        answerText: String? = nil,
        clarificationQuestion: String? = nil,
        actionProposal: ActionProposal? = nil,
        workflowProposals: [ActionProposal] = [],
        delegateTarget: ExecutorKind? = nil,
        delegateSummary: String? = nil,
        targetTaskID: String? = nil,
        memoryCandidate: String? = nil,
        memoryTier: MemoryTier? = nil,
        semanticGuardNotes: [String] = []
    ) {
        self.kind = kind
        self.answerText = answerText
        self.clarificationQuestion = clarificationQuestion
        self.actionProposal = actionProposal
        self.workflowProposals = workflowProposals
        self.delegateTarget = delegateTarget
        self.delegateSummary = delegateSummary
        self.targetTaskID = targetTaskID
        self.memoryCandidate = memoryCandidate
        self.memoryTier = memoryTier
        self.semanticGuardNotes = semanticGuardNotes
    }
}

public struct ToolCallRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let taskID: String
    public let requestID: String
    public let operation: String
    public let normalizedParamsJSON: String
    public let permitID: String?
    public let backend: CapabilityBackend
    public var status: ControlAPIStatus
    public let createdAt: Date
    public var completedAt: Date?

    public init(
        id: String = UUID().uuidString,
        taskID: String,
        requestID: String = UUID().uuidString,
        operation: String,
        normalizedParamsJSON: String,
        permitID: String? = nil,
        backend: CapabilityBackend,
        status: ControlAPIStatus = .partial,
        createdAt: Date = Date(),
        completedAt: Date? = nil
    ) {
        self.id = id
        self.taskID = taskID
        self.requestID = requestID
        self.operation = operation
        self.normalizedParamsJSON = normalizedParamsJSON
        self.permitID = permitID
        self.backend = backend
        self.status = status
        self.createdAt = createdAt
        self.completedAt = completedAt
    }
}

/// Verified readback receipt proving what actually occurred on the system (Spec §8.3, §12.2, §17.1).
public struct ExecutionReceipt: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let toolCallID: String
    public let requestID: String
    public let operation: String
    public let backend: CapabilityBackend
    public let status: ControlAPIStatus
    public let verificationStatus: VerificationStatus
    public let completeForScope: Bool
    public let source: String
    public let reason: String?
    public let beforeValue: JSONValue?
    public let requestedValue: JSONValue?
    public let readbackValue: JSONValue?
    public let payload: [String: JSONValue]
    public let observedAt: Date
    public let executionLocality: ExecutionLocality

    public init(
        id: String = UUID().uuidString,
        toolCallID: String,
        requestID: String,
        operation: String,
        backend: CapabilityBackend,
        status: ControlAPIStatus,
        verificationStatus: VerificationStatus,
        completeForScope: Bool,
        source: String,
        reason: String? = nil,
        beforeValue: JSONValue? = nil,
        requestedValue: JSONValue? = nil,
        readbackValue: JSONValue? = nil,
        payload: [String: JSONValue] = [:],
        observedAt: Date = Date(),
        executionLocality: ExecutionLocality = .localDevice
    ) {
        self.id = id
        self.toolCallID = toolCallID
        self.requestID = requestID
        self.operation = operation
        self.backend = backend
        self.status = status
        self.verificationStatus = verificationStatus
        self.completeForScope = completeForScope
        self.source = source
        self.reason = reason
        self.beforeValue = beforeValue
        self.requestedValue = requestedValue
        self.readbackValue = readbackValue
        self.payload = payload
        self.observedAt = observedAt
        self.executionLocality = executionLocality
    }
}
