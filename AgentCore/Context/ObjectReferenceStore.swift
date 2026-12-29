import Foundation
import PersonalAgentContracts

/// Working-memory object reference store backed by SQLite (Spec §13.1, Phase 2).
/// Extracts concrete verified entity IDs (`calendar_id`, `event_id`, `list_id`, `reminder_id`, `alarm_id`, `setting`, `file`)
/// from verified `ExecutionReceipt` payloads so follow-up coreferences ("刚才那个提醒") resolve to explicit IDs,
/// while writes STILL go through `PolicyEngine` and per-action user confirmation.
public actor ObjectReferenceStore {
    private let store: SQLiteStore

    public init(store: SQLiteStore) {
        self.store = store
    }

    @discardableResult
    public func recordReferences(from receipt: ExecutionReceipt, conversationID: String) async -> [ConversationObjectReference] {
        guard receipt.status == .verified || receipt.status == .partial else { return [] }
        let extracted = Self.extractReferences(from: receipt, conversationID: conversationID)
        for ref in extracted {
            try? await store.upsertObjectReference(ref)
        }
        return extracted
    }

    public func recentReferences(conversationID: String, limit: Int = 10) async -> [ConversationObjectReference] {
        (try? await store.listObjectReferences(conversationID: conversationID, limit: limit)) ?? []
    }

    public func clear(conversationID: String) async {
        try? await store.clearObjectReferences(conversationID: conversationID)
    }

    public static func formatForContext(_ refs: [ConversationObjectReference]) -> String {
        guard !refs.isEmpty else { return "" }
        return refs.prefix(8).map { ref in
            "- [\(ref.kind)] id=`\(ref.objectID)` 名称=\(SecretRedactor.redact(ref.label)) (来源: \(ref.sourceOperation))"
        }.joined(separator: "\n")
    }

    public static func extractReferences(from receipt: ExecutionReceipt, conversationID: String) -> [ConversationObjectReference] {
        var refs: [ConversationObjectReference] = []
        let op = receipt.operation
        let payload = receipt.payload
        let now = receipt.observedAt

        switch op {
        case "calendar.list":
            if let cals = payload["calendars"]?.arrayValue {
                for item in cals.prefix(10) {
                    if let id = item.objectValue?["calendar_id"]?.stringValue, !id.isEmpty {
                        let title = item.objectValue?["title"]?.stringValue ?? id
                        refs.append(ConversationObjectReference(conversationID: conversationID, kind: "calendar", objectID: id, label: title, sourceOperation: op, updatedAt: now))
                    }
                }
            }

        case "calendar.events":
            if let events = payload["events"]?.arrayValue {
                for item in events.prefix(10) {
                    if let id = item.objectValue?["event_id"]?.stringValue, !id.isEmpty {
                        let title = item.objectValue?["title"]?.stringValue ?? id
                        refs.append(ConversationObjectReference(conversationID: conversationID, kind: "event", objectID: id, label: title, sourceOperation: op, updatedAt: now))
                    }
                }
            }

        case "calendar.event_create":
            if let id = payload["event_id"]?.stringValue, !id.isEmpty {
                let title = payload["title"]?.stringValue ?? id
                refs.append(ConversationObjectReference(conversationID: conversationID, kind: "event", objectID: id, label: title, sourceOperation: op, updatedAt: now))
            }

        case "reminders.lists", "reminders.list":
            if let lists = payload["lists"]?.arrayValue {
                for item in lists.prefix(10) {
                    if let id = item.objectValue?["list_id"]?.stringValue, !id.isEmpty {
                        let title = item.objectValue?["title"]?.stringValue ?? id
                        refs.append(ConversationObjectReference(conversationID: conversationID, kind: "reminder_list", objectID: id, label: title, sourceOperation: op, updatedAt: now))
                    }
                }
            }
            let reminderArray = payload["reminders"]?.arrayValue ?? payload["items"]?.arrayValue ?? []
            for item in reminderArray.prefix(10) {
                if let id = item.objectValue?["reminder_id"]?.stringValue, !id.isEmpty {
                    let title = item.objectValue?["title"]?.stringValue ?? id
                    refs.append(ConversationObjectReference(conversationID: conversationID, kind: "reminder", objectID: id, label: title, sourceOperation: op, updatedAt: now))
                }
            }

        case "reminders.create", "reminders.update", "reminders.complete":
            if let id = payload["reminder_id"]?.stringValue, !id.isEmpty {
                let title = payload["title"]?.stringValue ?? id
                refs.append(ConversationObjectReference(conversationID: conversationID, kind: "reminder", objectID: id, label: title, sourceOperation: op, updatedAt: now))
            }
            if let listID = payload["list_id"]?.stringValue, !listID.isEmpty {
                refs.append(ConversationObjectReference(conversationID: conversationID, kind: "reminder_list", objectID: listID, label: listID, sourceOperation: op, updatedAt: now))
            }

        case "alarms.list":
            if let alarms = payload["alarms"]?.arrayValue {
                for item in alarms.prefix(10) {
                    if let id = item.objectValue?["alarm_id"]?.stringValue, !id.isEmpty {
                        let title = item.objectValue?["title"]?.stringValue ?? item.objectValue?["time"]?.stringValue ?? id
                        refs.append(ConversationObjectReference(conversationID: conversationID, kind: "alarm", objectID: id, label: title, sourceOperation: op, updatedAt: now))
                    }
                }
            }

        case "alarms.create", "alarms.update", "alarms.set_enabled":
            if let id = payload["alarm_id"]?.stringValue, !id.isEmpty {
                let title = payload["title"]?.stringValue ?? id
                refs.append(ConversationObjectReference(conversationID: conversationID, kind: "alarm", objectID: id, label: title, sourceOperation: op, updatedAt: now))
            }

        case "settings.get", "settings.set":
            if let setting = payload["setting"]?.stringValue, !setting.isEmpty {
                refs.append(ConversationObjectReference(conversationID: conversationID, kind: "setting", objectID: setting, label: setting, sourceOperation: op, updatedAt: now))
            }

        case "files.list", "files.read":
            if let path = payload["path"]?.stringValue, !path.isEmpty {
                let name = URL(fileURLWithPath: path).lastPathComponent
                refs.append(ConversationObjectReference(conversationID: conversationID, kind: "file", objectID: path, label: name, sourceOperation: op, updatedAt: now))
            }

        default:
            break
        }

        return refs
    }
}
