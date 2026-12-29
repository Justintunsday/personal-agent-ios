import Foundation

/// Phase 3 OpenAI Dot / `dots-bridge` contracts aligned with Spec §20 and `Justintunsday/dots-bridge-client` (`97c483c`).

public enum DotMessageKind: String, Codable, Sendable, Equatable {
    case progress
    case reply
    case push
    case cancel
}

/// Strictly separated from `DotReplyStatus` (Spec §20.3):
/// HTTP 202 = queued; `accepted` = webhook accepted delivery — NEVER implies Dot has finished replying!
public enum DotDeliveryStatus: String, Codable, Sendable, Equatable {
    case queued
    case delivering
    case accepted
    case failed
    case cancelled
    case unknown

    public init(rawOrUnknown: String?) {
        guard let raw = rawOrUnknown, let parsed = DotDeliveryStatus(rawValue: raw) else {
            self = .unknown
            return
        }
        self = parsed
    }
}

public enum DotReplyStatus: String, Codable, Sendable, Equatable {
    case pending
    case replied
    case expired
    case cancelled
    case unknown

    public init(rawOrUnknown: String?) {
        guard let raw = rawOrUnknown, let parsed = DotReplyStatus(rawValue: raw) else {
            self = .unknown
            return
        }
        self = parsed
    }
}

public struct DotBridgeConfig: Codable, Sendable, Equatable {
    public let baseURL: String
    public let channel: String
    public let consumerID: String
    public let subscriptionID: String?
    public let providerID: String
    public let modelID: String
    public let requestTimeoutSeconds: TimeInterval

    public init(
        baseURL: String,
        channel: String = "default",
        consumerID: String = "personal-agent-ios",
        subscriptionID: String? = nil,
        providerID: String = "openai-dot",
        modelID: String = "dot-bridge-v1",
        requestTimeoutSeconds: TimeInterval = 15
    ) {
        self.baseURL = baseURL
        self.channel = channel
        self.consumerID = consumerID
        self.subscriptionID = subscriptionID
        self.providerID = providerID
        self.modelID = modelID
        self.requestTimeoutSeconds = requestTimeoutSeconds
    }
}

public struct DotHealthResponse: Codable, Sendable, Equatable {
    public let status: String
    public let service: String?
    public let database: String?

    public init(status: String, service: String? = nil, database: String? = nil) {
        self.status = status
        self.service = service
        self.database = database
    }
}

public struct DotSubscriptionInfo: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let channel: String
    public let expiresAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case channel
        case expiresAt = "expires_at"
    }

    public init(id: String, channel: String, expiresAt: String) {
        self.id = id
        self.channel = channel
        self.expiresAt = expiresAt
    }
}

public struct DotMessageStatus: Codable, Sendable, Equatable {
    public let requestID: String
    public let eventID: String?
    public let subscriptionID: String?
    public let channel: String?
    public let text: String?
    public let createdAt: String?
    public let expiresAt: String?
    public let deliveryStatus: String
    public let attempts: Int?
    public let statusCode: Int?
    public let error: String?
    public let replyStatus: String
    public let reply: String?
    public let repliedAt: String?
    public let supersededBy: String?
    public let cancelledAt: String?

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case eventID = "event_id"
        case subscriptionID = "subscription_id"
        case channel
        case text
        case createdAt = "created_at"
        case expiresAt = "expires_at"
        case deliveryStatus = "delivery_status"
        case attempts
        case statusCode = "status_code"
        case error
        case replyStatus = "reply_status"
        case reply
        case repliedAt = "replied_at"
        case supersededBy = "superseded_by"
        case cancelledAt = "cancelled_at"
    }

    public var parsedDeliveryStatus: DotDeliveryStatus { DotDeliveryStatus(rawOrUnknown: deliveryStatus) }
    public var parsedReplyStatus: DotReplyStatus { DotReplyStatus(rawOrUnknown: replyStatus) }

    public init(
        requestID: String,
        eventID: String? = nil,
        subscriptionID: String? = nil,
        channel: String? = nil,
        text: String? = nil,
        createdAt: String? = nil,
        expiresAt: String? = nil,
        deliveryStatus: String,
        attempts: Int? = nil,
        statusCode: Int? = nil,
        error: String? = nil,
        replyStatus: String,
        reply: String? = nil,
        repliedAt: String? = nil,
        supersededBy: String? = nil,
        cancelledAt: String? = nil
    ) {
        self.requestID = requestID
        self.eventID = eventID
        self.subscriptionID = subscriptionID
        self.channel = channel
        self.text = text
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.deliveryStatus = deliveryStatus
        self.attempts = attempts
        self.statusCode = statusCode
        self.error = error
        self.replyStatus = replyStatus
        self.reply = reply
        self.repliedAt = repliedAt
        self.supersededBy = supersededBy
        self.cancelledAt = cancelledAt
    }
}

public struct DotReceivedMessage: Codable, Sendable, Equatable, Identifiable {
    public let sequence: Int
    public let id: String
    public let kind: DotMessageKind
    public let requestID: String?
    public let channel: String
    public let text: String
    public let receivedAt: String
    public let supersededBy: String?

    enum CodingKeys: String, CodingKey {
        case sequence
        case id
        case kind
        case requestID = "request_id"
        case channel
        case text
        case receivedAt = "received_at"
        case supersededBy = "superseded_by"
    }

    public init(
        sequence: Int,
        id: String,
        kind: DotMessageKind,
        requestID: String? = nil,
        channel: String,
        text: String,
        receivedAt: String,
        supersededBy: String? = nil
    ) {
        self.sequence = sequence
        self.id = id
        self.kind = kind
        self.requestID = requestID
        self.channel = channel
        self.text = text
        self.receivedAt = receivedAt
        self.supersededBy = supersededBy
    }
}

/// Segmented latency measurements for Dot long-running tasks (Spec §23.4, §26 Phase 3).
public struct DotLatencyBreakdown: Codable, Sendable, Equatable {
    public let taskID: String
    public let remoteRequestID: String
    public var submitAcceptedMs: Double?
    public var firstProgressMs: Double?
    public var finalReplyMs: Double?

    public init(
        taskID: String,
        remoteRequestID: String,
        submitAcceptedMs: Double? = nil,
        firstProgressMs: Double? = nil,
        finalReplyMs: Double? = nil
    ) {
        self.taskID = taskID
        self.remoteRequestID = remoteRequestID
        self.submitAcceptedMs = submitAcceptedMs
        self.firstProgressMs = firstProgressMs
        self.finalReplyMs = finalReplyMs
    }
}

/// Do-Not-Disturb / Quiet Hours policy for proactive notifications (Spec §19.4, §26 Phase 3).
public struct QuietHoursPolicy: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var startHour: Int // e.g. 23
    public var endHour: Int   // e.g. 7
    public var timeZoneIdentifier: String

    public init(
        enabled: Bool = true,
        startHour: Int = 23,
        endHour: Int = 7,
        timeZoneIdentifier: String = TimeZone.current.identifier
    ) {
        self.enabled = enabled
        self.startHour = startHour
        self.endHour = endHour
        self.timeZoneIdentifier = timeZoneIdentifier
    }

    public func isQuiet(at date: Date = Date()) -> Bool {
        guard enabled else { return false }
        let tz = TimeZone(identifier: timeZoneIdentifier) ?? TimeZone.current
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let hour = cal.component(.hour, from: date)
        if startHour <= endHour {
            return hour >= startHour && hour < endHour
        } else {
            return hour >= startHour || hour < endHour
        }
    }
}
