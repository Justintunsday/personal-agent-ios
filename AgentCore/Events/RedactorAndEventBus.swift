import Foundation
import PersonalAgentContracts

/// Secret and sensitive-material redactor obeying Spec §14.4 (adapted from dots-bridge-client DebugLogger).
public enum SecretRedactor {
    private static let patterns: [(regex: String, replacement: String)] = [
        ("Bearer\\s+[A-Za-z0-9._~+/=-]{8,}", "Bearer ***REDACTED***"),
        ("(?i)(api[_-]?key|token|secret|password|authorization)\\s*[:=]\\s*[\"']?[A-Za-z0-9._~+/=-]{8,}[\"']?", "$1=***REDACTED***"),
        ("\\bsk-[A-Za-z0-9_-]{12,}\\b", "***REDACTED_KEY***"),
        ("\\bgh[pousr]_[A-Za-z0-9]{20,}\\b", "***REDACTED_GH_TOKEN***"),
        ("\\bAKIA[0-9A-Z]{16}\\b", "***REDACTED_AWS_KEY***"),
        ("\\bAIza[0-9A-Za-z_-]{35}\\b", "***REDACTED_GCP_KEY***"),
        ("\\beyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{8,}\\b", "***REDACTED_JWT***"),
        ("-----BEGIN [A-Z ]*PRIVATE KEY-----[\\s\\S]*?-----END [A-Z ]*PRIVATE KEY-----", "***REDACTED_PRIVATE_KEY***")
    ]

    public static func redact(_ raw: String, knownSecrets: [String] = []) -> String {
        var out = raw
        for secret in knownSecrets where secret.count >= 6 {
            out = out.replacingOccurrences(of: secret, with: "***REDACTED***")
        }
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                let range = NSRange(out.startIndex..<out.endIndex, in: out)
                out = regex.stringByReplacingMatches(in: out, options: [], range: range, withTemplate: replacement)
            }
        }
        return out
    }

    /// Local pre-flight privacy check detecting raw secrets/credentials in user messages before cloud transmission (Spec §14.3, §27.5).
    public static func detectEmbeddedSecretReason(in text: String) -> String? {
        let checks: [(pattern: String, label: String)] = [
            ("-----BEGIN [A-Z ]*PRIVATE KEY-----", "private_key_block"),
            ("\\bsk-[A-Za-z0-9_-]{16,}\\b", "api_key_token"),
            ("\\bgh[pousr]_[A-Za-z0-9]{20,}\\b", "github_pat_token"),
            ("\\bAKIA[0-9A-Z]{16}\\b", "aws_access_key"),
            ("\\bAIza[0-9A-Za-z_-]{35}\\b", "google_api_key"),
            ("\\beyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{8,}\\b", "jwt_token"),
            ("Bearer\\s+[A-Za-z0-9._~+/=-]{16,}", "bearer_token"),
            ("(?i)(p12_password|pairing_token|oauth_secret|client_secret)\\s*[:=]\\s*\\S{8,}", "service_credential")
        ]
        for (pattern, label) in checks {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []),
               regex.firstMatch(in: text, options: [], range: NSRange(text.startIndex..<text.endIndex, in: text)) != nil {
                return label
            }
        }
        return nil
    }
}

/// Sequenced event bus backing `SubscribeEvents` (Spec §6.5, §10.1).
public actor AgentEventBus {
    private var nextSequence: Int64 = 1
    private var buffer: [AgentEventEnvelope] = []
    private let maxBufferedEvents: Int
    private var listeners: [UUID: @Sendable (AgentEventEnvelope) async -> Void] = [:]

    public init(maxBufferedEvents: Int = 2000) {
        self.maxBufferedEvents = maxBufferedEvents
    }

    @discardableResult
    public func publish(
        kind: AgentEventKind,
        conversationID: String? = nil,
        taskID: String? = nil,
        messageID: String? = nil,
        textDelta: String? = nil,
        message: MessageRecord? = nil,
        task: TaskRecord? = nil,
        approval: ApprovalRequestRecord? = nil,
        receipt: ExecutionReceipt? = nil,
        errorMessage: String? = nil
    ) async -> AgentEventEnvelope {
        let seq = nextSequence
        nextSequence += 1
        let envelope = AgentEventEnvelope(
            sequence: seq,
            kind: kind,
            conversationID: conversationID,
            taskID: taskID,
            messageID: messageID,
            textDelta: textDelta,
            message: message,
            task: task,
            approval: approval,
            receipt: receipt,
            errorMessage: errorMessage
        )
        buffer.append(envelope)
        if buffer.count > maxBufferedEvents {
            buffer.removeFirst(buffer.count - maxBufferedEvents)
        }
        let callbacks = Array(listeners.values)
        for callback in callbacks {
            await callback(envelope)
        }
        return envelope
    }

    public func events(afterSequence: Int64, conversationID: String? = nil, limit: Int = 100) -> (events: [AgentEventEnvelope], latestSequence: Int64) {
        let filtered = buffer.filter { ev in
            guard ev.sequence > afterSequence else { return false }
            if let conversationID, let evConv = ev.conversationID, evConv != conversationID {
                return false
            }
            return true
        }
        return (Array(filtered.prefix(limit)), nextSequence - 1)
    }

    public func addListener(_ callback: @escaping @Sendable (AgentEventEnvelope) async -> Void) -> UUID {
        let id = UUID()
        listeners[id] = callback
        return id
    }

    public func removeListener(_ id: UUID) {
        listeners.removeValue(forKey: id)
    }
}
