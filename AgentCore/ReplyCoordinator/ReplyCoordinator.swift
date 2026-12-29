import Foundation
import PersonalAgentContracts

/// Unique Reply Coordinator enforcing Spec §16:
/// - Every user message/task has AT MOST ONE final assistant reply (backed by DB UNIQUE constraints).
/// - Late replies for cancelled or already-finalized tasks are silently dropped and logged.
/// - Deterministic local formatting for verified tool receipts avoids wasting extra model calls (Spec §9.4).
public actor ReplyCoordinator {
    private let store: SQLiteStore
    private let eventBus: AgentEventBus

    public init(store: SQLiteStore, eventBus: AgentEventBus) {
        self.store = store
        self.eventBus = eventBus
    }

    public struct FinalizationOutcome: Sendable, Equatable {
        public let message: MessageRecord
        public let record: FinalResponseRecord
        public let wasNewlyCommitted: Bool

        public init(message: MessageRecord, record: FinalResponseRecord, wasNewlyCommitted: Bool) {
            self.message = message
            self.record = record
            self.wasNewlyCommitted = wasNewlyCommitted
        }
    }

    /// Commits the single authoritative final assistant response for a request.
    /// If the task was already cancelled or another response already claimed ownership, returns the existing owner without creating duplicates!
    public func finalizeReply(
        conversationID: String,
        taskID: String,
        initiatingMessageID: String,
        existingDraftMessageID: String? = nil,
        source: MessageSource,
        content: String,
        attribution: ExecutionAttribution
    ) async throws -> FinalizationOutcome {
        // Guard: late reply for a cancelled task must NOT overwrite or produce a new final answer (Spec §16.3)
        if let task = try await store.getTask(id: taskID), task.state == .cancelled {
            if let existing = try await store.getFinalResponse(initiatingMessageID: initiatingMessageID),
               let existingMsg = try await store.getMessage(id: existing.assistantMessageID) {
                return FinalizationOutcome(message: existingMsg, record: existing, wasNewlyCommitted: false)
            }
        }

        let assistantMsg = MessageRecord(
            id: existingDraftMessageID ?? UUID().uuidString,
            conversationID: conversationID,
            source: source,
            content: content,
            taskID: taskID,
            attribution: attribution,
            isStreaming: false
        )

        let result = try await store.commitUniqueFinalResponse(
            taskID: taskID,
            initiatingMessageID: initiatingMessageID,
            assistantMessage: assistantMsg,
            attribution: attribution
        )

        if result.committedNew {
            await eventBus.publish(
                kind: .assistantFinalized,
                conversationID: conversationID,
                taskID: taskID,
                messageID: result.message.id,
                message: result.message
            )
        }

        return FinalizationOutcome(
            message: result.message,
            record: result.record,
            wasNewlyCommitted: result.committedNew
        )
    }

    /// Deterministic local Chinese formatter for verified system receipts (Spec §9.4, §12.4).
    public static func formatReceiptReply(receipt: ExecutionReceipt, reasoningModel: String?) -> String {
        switch receipt.operation {
        case "device.info":
            if receipt.status == .verified {
                let ver = receipt.payload["ios_version"]?.stringValue ?? "未知版本"
                let build = receipt.payload["ios_build"]?.stringValue ?? "未知 Build"
                let model = receipt.payload["hardware_model"]?.stringValue ?? "未知型号"
                let bootstrap = receipt.payload["bootstrap_type"]?.stringValue ?? "unknown"
                let uid = receipt.payload["execution_uid"]?.intValue.map(String.init) ?? "?"
                let hostNote = receipt.verificationStatus == .hostTested
                    ? "\n（注：当前运行在非 iOS 主机测试环境，非真机/vPhone 验证数据。）"
                    : ""
                return "当前设备系统信息：\n- 系统版本：\(ver)（Build: \(build)）\n- 设备型号：\(model)\n- 越狱环境：\(bootstrap) · UID \(uid)\(hostNote)"
            }
            return "暂时无法读取设备信息（原因：\(receipt.reason ?? receipt.status.rawValue)）。"

        case "settings.get":
            let setting = receipt.payload["setting"]?.stringValue ?? "设置"
            if receipt.status == .verified, let val = receipt.readbackValue {
                return "当前 \(setting) 状态为：\(formatValue(val, setting: setting))。"
            }
            return "暂时无法读取 \(setting)（状态：\(receipt.status.rawValue)，原因：\(receipt.reason ?? "unavailable")）。"

        case "settings.set":
            let setting = receipt.payload["setting"]?.stringValue ?? "设置"
            let label = localizedSettingName(setting)
            if receipt.status == .verified, let readback = receipt.readbackValue {
                let beforeStr = receipt.beforeValue.map { "（原值 \(formatValue($0, setting: setting))）" } ?? ""
                let fixtureTag = receipt.executionLocality == .fixtureIsolated ? "（隔离夹具回读，真机能力待验收）" : ""
                return "已将\(label)调整为 \(formatValue(readback, setting: setting))\(beforeStr) 并完成独立回读验证。\(fixtureTag)"
            } else if receipt.status == .partial {
                let actual = receipt.readbackValue.map { formatValue($0, setting: setting) } ?? "未知"
                return "\(label)修改请求已提交，但回读状态无法确认完全达成（当前回读：\(actual)，原因：\(receipt.reason ?? "partial")）。请核对设备实际状态。"
            } else {
                return "未能修改\(label)（状态：\(receipt.status.rawValue)，原因：\(receipt.reason ?? "unavailable")）。"
            }

        default:
            if receipt.status == .verified {
                return "操作 \(receipt.operation) 已完成并验证（来源：\(receipt.source)）。"
            }
            return "操作 \(receipt.operation) 当前状态：\(receipt.status.rawValue)（原因：\(receipt.reason ?? "未提供")）。"
        }
    }

    private static func localizedSettingName(_ setting: String) -> String {
        switch setting {
        case "brightness": return "屏幕亮度"
        case "volume": return "媒体音量"
        case "low_power": return "低电量模式"
        case "orientation_lock": return "方向锁定"
        case "wifi": return "Wi-Fi"
        case "bluetooth": return "蓝牙"
        case "airplane": return "飞行模式"
        default: return setting
        }
    }

    private static func formatValue(_ value: JSONValue, setting: String) -> String {
        if let d = value.doubleValue, (setting == "brightness" || setting == "volume") {
            let pct = Int((d * 100.0).rounded())
            return "\(pct)%"
        }
        if let b = value.boolValue {
            return b ? "开启" : "关闭"
        }
        if let s = value.stringValue {
            return s
        }
        return "\(value)"
    }
}
