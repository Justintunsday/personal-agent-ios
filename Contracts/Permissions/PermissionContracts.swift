import Foundation

/// Four-tier local risk classification computed strictly by local PolicyEngine (Spec §17.1).
public enum RiskLevel: String, Codable, Sendable, CaseIterable, Comparable {
    case p0ReadOnly = "P0"
    case p1Reversible = "P1"
    case p2Sensitive = "P2"
    case p3Forbidden = "P3"

    private var rank: Int {
        switch self {
        case .p0ReadOnly: return 0
        case .p1Reversible: return 1
        case .p2Sensitive: return 2
        case .p3Forbidden: return 3
        }
    }

    public static func < (lhs: RiskLevel, rhs: RiskLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

/// Privacy data categories governed by Spec §14.1 and §14.2.
public enum DataCategory: String, Codable, Sendable, CaseIterable, Hashable {
    case ordinaryMessage = "ordinary_message"
    case minimalContext = "minimal_context"
    case fullChatHistory = "full_chat_history"
    case longTermMemory = "long_term_memory"
    case privateCalendar = "private_calendar"
    case reminders = "reminders"
    case contacts = "contacts"
    case fileContent = "file_content"
    case screenshots = "screenshots"
    case preciseLocation = "precise_location"
    case appSpecificContent = "app_specific_content"
    case developmentMaterials = "development_materials"
    case pairingCredentials = "pairing_credentials"
    case apiKeys = "api_keys"
    case systemAuthMaterials = "system_auth_materials"

    /// Categories that can NEVER be shared with external models or agents (Spec §14.2).
    public var isHardBlockedForExternalSharing: Bool {
        switch self {
        case .pairingCredentials, .apiKeys, .systemAuthMaterials:
            return true
        default:
            return false
        }
    }
}

/// Outbound provider consent record (Spec §14.1). Changing providers invalidates prior consent.
public struct ProviderDataAuthorization: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let providerID: String
    public let modelID: String
    public let allowedCategories: Set<DataCategory>
    public let grantedAt: Date
    public var revokedAt: Date?

    public init(
        id: String = UUID().uuidString,
        providerID: String,
        modelID: String,
        allowedCategories: Set<DataCategory>,
        grantedAt: Date = Date(),
        revokedAt: Date? = nil
    ) {
        self.id = id
        self.providerID = providerID
        self.modelID = modelID
        self.allowedCategories = allowedCategories
        self.grantedAt = grantedAt
        self.revokedAt = revokedAt
    }

    public var isActive: Bool { revokedAt == nil }
}

/// Bounded pre-authorization rule for P1 low-risk reversible writes and proactive rules (Spec §17.6).
public struct PreAuthorizationRule: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let userIdentity: String
    public let deviceID: String
    public let operation: String
    public let targetResource: String
    public let minNumericValue: Double?
    public let maxNumericValue: Double?
    public let allowedBoolValues: [Bool]?
    public let triggerCondition: String
    public let activeWeekdays: [Int]? // Gregorian weekdays: 1=Sun .. 7=Sat (e.g. [2,3,4,5,6] for Mon-Fri)
    public let activeStartHour: Int
    public let activeEndHour: Int
    public let timeZoneIdentifier: String
    public let maxExecutionsPerDay: Int
    public let expiresAt: Date
    public let allowWhileLocked: Bool
    public let failurePolicy: String
    public var revoked: Bool
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        userIdentity: String,
        deviceID: String,
        operation: String,
        targetResource: String,
        minNumericValue: Double? = nil,
        maxNumericValue: Double? = nil,
        allowedBoolValues: [Bool]? = nil,
        triggerCondition: String = "explicit_user_request",
        activeWeekdays: [Int]? = nil,
        activeStartHour: Int = 0,
        activeEndHour: Int = 24,
        timeZoneIdentifier: String = TimeZone.current.identifier,
        maxExecutionsPerDay: Int = 20,
        expiresAt: Date,
        allowWhileLocked: Bool = false,
        failurePolicy: String = "halt_and_report",
        revoked: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.userIdentity = userIdentity
        self.deviceID = deviceID
        self.operation = operation
        self.targetResource = targetResource
        self.minNumericValue = minNumericValue
        self.maxNumericValue = maxNumericValue
        self.allowedBoolValues = allowedBoolValues
        self.triggerCondition = triggerCondition
        self.activeWeekdays = activeWeekdays
        self.activeStartHour = activeStartHour
        self.activeEndHour = activeEndHour
        self.timeZoneIdentifier = timeZoneIdentifier
        self.maxExecutionsPerDay = maxExecutionsPerDay
        self.expiresAt = expiresAt
        self.allowWhileLocked = allowWhileLocked
        self.failurePolicy = failurePolicy
        self.revoked = revoked
        self.createdAt = createdAt
    }
}

/// Snapshot recorded when a bounded P1 pre-authorization rule executes so optional restoration
/// can verify the user has not manually overridden the setting since execution (Spec §17.6).
public struct PreAuthorizationExecutionSnapshot: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let ruleID: String
    public let settingName: String
    public let originalValue: Double
    public let appliedValue: Double
    public let executedAt: Date
    public var restored: Bool

    public init(
        id: String = UUID().uuidString,
        ruleID: String,
        settingName: String,
        originalValue: Double,
        appliedValue: Double,
        executedAt: Date = Date(),
        restored: Bool = false
    ) {
        self.id = id
        self.ruleID = ruleID
        self.settingName = settingName
        self.originalValue = originalValue
        self.appliedValue = appliedValue
        self.executedAt = executedAt
        self.restored = restored
    }
}

/// Cryptographically signed single-use execution permit (Spec §17.7).
/// Bound to TaskID, DeviceID, DaemonGeneration, Tool, CanonicalParams, Target, Expiry, and Uses.
/// Any parameter mutation or daemon restart immediately invalidates the permit.
public struct SingleUsePermit: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let taskID: String
    public let deviceID: String
    public let daemonGenerationID: String
    public let operation: String
    public let normalizedParamsJSON: String
    public let targetResource: String
    public let issuedAt: Date
    public let expiresAt: Date
    public let maxUses: Int
    public let authorizationSourceID: String
    public let authorizationKind: String
    public let signatureHex: String

    public init(
        id: String = UUID().uuidString,
        taskID: String,
        deviceID: String,
        daemonGenerationID: String,
        operation: String,
        normalizedParamsJSON: String,
        targetResource: String,
        issuedAt: Date = Date(),
        expiresAt: Date,
        maxUses: Int = 1,
        authorizationSourceID: String,
        authorizationKind: String,
        signatureHex: String
    ) {
        self.id = id
        self.taskID = taskID
        self.deviceID = deviceID
        self.daemonGenerationID = daemonGenerationID
        self.operation = operation
        self.normalizedParamsJSON = normalizedParamsJSON
        self.targetResource = targetResource
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.maxUses = maxUses
        self.authorizationSourceID = authorizationSourceID
        self.authorizationKind = authorizationKind
        self.signatureHex = signatureHex
    }

    /// Canonical string covered by HMAC signature to prevent parameter tampering or replay.
    /// Uses whole-second epoch timestamps so standard ISO-8601 JSON serialization across processes is lossless.
    public var signingPayload: String {
        let issuedSec = Int64(issuedAt.timeIntervalSince1970.rounded(.towardZero))
        let expiresSec = Int64(expiresAt.timeIntervalSince1970.rounded(.towardZero))
        return [
            id,
            taskID,
            deviceID,
            daemonGenerationID,
            operation,
            normalizedParamsJSON,
            targetResource,
            String(issuedSec),
            String(expiresSec),
            String(maxUses),
            authorizationSourceID,
            authorizationKind
        ].joined(separator: "|")
    }
}

public enum ApprovalStatus: String, Codable, Sendable, Equatable {
    case pending
    case approved
    case rejected
    case expired
}

/// Interactive confirmation request shown to the user before executing un-preauthorized P1 or any P2 write (Spec §10.2, §17.4).
public struct ApprovalRequestRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let taskID: String
    public let conversationID: String
    public let operation: String
    public let targetResource: String
    public let normalizedParamsJSON: String
    public let riskLevel: RiskLevel
    public let title: String
    public let impactDescription: String
    public let expiresAt: Date
    public var status: ApprovalStatus
    public let createdAt: Date
    public var resolvedAt: Date?

    public init(
        id: String = UUID().uuidString,
        taskID: String,
        conversationID: String,
        operation: String,
        targetResource: String,
        normalizedParamsJSON: String,
        riskLevel: RiskLevel,
        title: String,
        impactDescription: String,
        expiresAt: Date,
        status: ApprovalStatus = .pending,
        createdAt: Date = Date(),
        resolvedAt: Date? = nil
    ) {
        self.id = id
        self.taskID = taskID
        self.conversationID = conversationID
        self.operation = operation
        self.targetResource = targetResource
        self.normalizedParamsJSON = normalizedParamsJSON
        self.riskLevel = riskLevel
        self.title = title
        self.impactDescription = impactDescription
        self.expiresAt = expiresAt
        self.status = status
        self.createdAt = createdAt
        self.resolvedAt = resolvedAt
    }
}

public struct AuditEventRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let taskID: String?
    public let category: String
    public let action: String
    public let decision: String
    public let actor: String
    public let detail: String
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        taskID: String? = nil,
        category: String,
        action: String,
        decision: String,
        actor: String,
        detail: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.taskID = taskID
        self.category = category
        self.action = action
        self.decision = decision
        self.actor = actor
        self.detail = detail
        self.createdAt = createdAt
    }
}
