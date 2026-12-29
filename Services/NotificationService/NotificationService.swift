import Foundation
import PersonalAgentContracts

public struct InAppInboxNotification: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let taskID: String?
    public let title: String
    public let lockScreenSafeBody: String
    public let fullBody: String
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        taskID: String? = nil,
        title: String,
        lockScreenSafeBody: String = "你的助手有一项任务已完成。",
        fullBody: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.taskID = taskID
        self.title = title
        self.lockScreenSafeBody = lockScreenSafeBody
        self.fullBody = fullBody
        self.createdAt = createdAt
    }
}

/// Notification coordinator obeying Spec §19.4:
/// - Hides private details on lock screen by default ("你的助手有一项任务已完成。").
/// - Preserves in-app inbox fallback when system notification delivery is unavailable from daemon context.
public actor NotificationCoordinator {
    private var inbox: [InAppInboxNotification] = []
    private let maxEntries: Int

    public init(maxEntries: Int = 200) {
        self.maxEntries = maxEntries
    }

    public func postCompletion(taskID: String, title: String, detail: String) -> InAppInboxNotification {
        let item = InAppInboxNotification(
            taskID: taskID,
            title: title,
            lockScreenSafeBody: "你的助手有一项任务已完成。",
            fullBody: detail
        )
        inbox.append(item)
        if inbox.count > maxEntries {
            inbox.removeFirst(inbox.count - maxEntries)
        }
        return item
    }

    public func listInbox() -> [InAppInboxNotification] {
        inbox.reversed()
    }
}
