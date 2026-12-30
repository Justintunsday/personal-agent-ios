import Foundation
import PersonalAgentContracts

#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif

/// Lock-screen-safe, privacy-redacted snapshot shared between `PersonalAgent.app` and `PersonalAgentWidgets.appex` (Spec §19.4, §22).
/// NEVER stores raw user prompts, API keys, calendar contents, or external Dot reply bodies.
public struct PersonalAgentWidgetSnapshot: Codable, Sendable, Equatable {
    public let activeTaskCount: Int
    public let pendingApprovalCount: Int
    public let waitingDotTaskCount: Int
    public let primaryTaskState: String?
    public let lockScreenSafeText: String
    public let updatedAt: Date

    public init(
        activeTaskCount: Int,
        pendingApprovalCount: Int,
        waitingDotTaskCount: Int = 0,
        primaryTaskState: String? = nil,
        lockScreenSafeText: String,
        updatedAt: Date = Date()
    ) {
        self.activeTaskCount = max(0, activeTaskCount)
        self.pendingApprovalCount = max(0, pendingApprovalCount)
        self.waitingDotTaskCount = max(0, waitingDotTaskCount)
        self.primaryTaskState = primaryTaskState
        self.lockScreenSafeText = Self.sanitizeLockScreenText(lockScreenSafeText)
        self.updatedAt = updatedAt
    }

    public static func from(
        tasks: [TaskRecord],
        pendingApprovals: [ApprovalRequestRecord],
        now: Date = Date()
    ) -> PersonalAgentWidgetSnapshot {
        let activeTasks = tasks.filter { !$0.state.isTerminal }
        let waitingDot = activeTasks.filter { $0.executor == .dot && $0.state == .waitingExternal }.count
        let lockText: String
        if !pendingApprovals.isEmpty {
            lockText = "个人助手：\(pendingApprovals.count) 项操作待解锁确认"
        } else if !activeTasks.isEmpty {
            lockText = "个人助手：\(activeTasks.count) 项任务进行中"
        } else {
            lockText = "个人助手：空闲"
        }
        return PersonalAgentWidgetSnapshot(
            activeTaskCount: activeTasks.count,
            pendingApprovalCount: pendingApprovals.count,
            waitingDotTaskCount: waitingDot,
            primaryTaskState: activeTasks.first?.state.rawValue,
            lockScreenSafeText: lockText,
            updatedAt: now
        )
    }

    public static func from(_ liveSnapshot: LiveActivityTaskStateSnapshot) -> PersonalAgentWidgetSnapshot {
        PersonalAgentWidgetSnapshot(
            activeTaskCount: liveSnapshot.activeTaskCount,
            pendingApprovalCount: liveSnapshot.pendingApprovalCount,
            waitingDotTaskCount: liveSnapshot.waitingDotTaskCount,
            primaryTaskState: liveSnapshot.primaryTaskState?.rawValue,
            lockScreenSafeText: liveSnapshot.lockScreenSafeText,
            updatedAt: liveSnapshot.updatedAt
        )
    }

    /// Defense-in-depth redaction ensuring lock-screen and widget surfaces never render tokens, keys, or oversized text.
    public static func sanitizeLockScreenText(_ raw: String) -> String {
        let trimmed = raw
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "个人助手：空闲" }

        let forbiddenMarkers = ["BEGIN PRIVATE KEY", "Bearer ", "sk-", "ghp_", "gho_", "AKIA", "AIza", "eyJ"]
        for marker in forbiddenMarkers where trimmed.contains(marker) {
            return "个人助手：有状态更新，请解锁查看"
        }
        if trimmed.count > 80 {
            return String(trimmed.prefix(77)) + "..."
        }
        return trimmed
    }

    public static var placeholder: PersonalAgentWidgetSnapshot {
        PersonalAgentWidgetSnapshot(
            activeTaskCount: 0,
            pendingApprovalCount: 0,
            waitingDotTaskCount: 0,
            primaryTaskState: nil,
            lockScreenSafeText: "个人助手：空闲"
        )
    }
}

/// Atomic file store for `PersonalAgentWidgetSnapshot` (strictly lock-screen-safe aggregate metadata).
public enum PersonalAgentWidgetSnapshotStore {
    public static let filename = "widget-snapshot.json"

    public static func defaultStateDirectory() -> URL {
        let homePath = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        return URL(fileURLWithPath: homePath, isDirectory: true)
            .appendingPathComponent("Library/Application Support/PersonalAgent", isDirectory: true)
    }

    public static func snapshotURL(in stateDirectory: URL? = nil) -> URL {
        (stateDirectory ?? defaultStateDirectory()).appendingPathComponent(filename, isDirectory: false)
    }

    public static func save(_ snapshot: PersonalAgentWidgetSnapshot, in stateDirectory: URL? = nil) throws {
        let dir = stateDirectory ?? defaultStateDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)
        try data.write(to: snapshotURL(in: dir), options: .atomic)
    }

    public static func load(in stateDirectory: URL? = nil) -> PersonalAgentWidgetSnapshot {
        let url = snapshotURL(in: stateDirectory)
        guard let data = try? Data(contentsOf: url) else {
            return .placeholder
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(PersonalAgentWidgetSnapshot.self, from: data)) ?? .placeholder
    }
}

#if canImport(ActivityKit) && os(iOS)
/// Shared ActivityKit attributes rendered identically by `PersonalAgent.app` and `PersonalAgentWidgets.appex`.
@available(iOS 16.1, *)
public struct PersonalAgentTaskAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        public var stateLabel: String
        public var lockScreenSafeSummary: String
        public var activeTasksCount: Int
        public var pendingApprovalsCount: Int
        public var updatedAt: Date

        public init(
            stateLabel: String,
            lockScreenSafeSummary: String,
            activeTasksCount: Int,
            pendingApprovalsCount: Int,
            updatedAt: Date = Date()
        ) {
            self.stateLabel = stateLabel
            self.lockScreenSafeSummary = PersonalAgentWidgetSnapshot.sanitizeLockScreenText(lockScreenSafeSummary)
            self.activeTasksCount = max(0, activeTasksCount)
            self.pendingApprovalsCount = max(0, pendingApprovalsCount)
            self.updatedAt = updatedAt
        }
    }

    public var taskID: String
    public var executorLabel: String

    public init(taskID: String, executorLabel: String) {
        self.taskID = taskID
        self.executorLabel = executorLabel
    }
}
#endif
