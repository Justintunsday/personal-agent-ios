#if canImport(SwiftUI) && canImport(UIKit)
import Foundation
import SwiftUI
import PersonalAgentContracts
import PersonalAgentAdapters
import PersonalAgentWidgetShared

#if canImport(ActivityKit) && os(iOS)
import ActivityKit
#endif
#if canImport(WidgetKit) && os(iOS)
import WidgetKit
#endif

/// Synchronizes lock-screen-safe task/approval state to WidgetKit snapshots and ActivityKit Live Activities (Spec §19.4, §22).
/// Strictly emits privacy-redacted summaries; never writes raw user prompts, tokens, or personal records.
@MainActor
public final class PersonalAgentLiveActivityController {
    public init() {}

    public func sync(
        tasks: [TaskRecord],
        pendingApprovals: [ApprovalRequestRecord],
        stateDirectory: URL? = nil
    ) async {
        let snapshot = PersonalAgentWidgetSnapshot.from(tasks: tasks, pendingApprovals: pendingApprovals)
        try? PersonalAgentWidgetSnapshotStore.save(snapshot, in: stateDirectory)

        #if canImport(WidgetKit) && os(iOS)
        WidgetCenter.shared.reloadAllTimelines()
        #endif

        #if canImport(ActivityKit) && os(iOS)
        guard #available(iOS 16.2, *) else { return }
        let authInfo = ActivityAuthorizationInfo()
        guard authInfo.areActivitiesEnabled else { return }

        let activeTasks = tasks.filter { !$0.state.isTerminal }
        let existingActivities = Activity<PersonalAgentTaskAttributes>.activities

        guard !activeTasks.isEmpty || !pendingApprovals.isEmpty else {
            for activity in existingActivities {
                let endedState = PersonalAgentTaskAttributes.ContentState(
                    stateLabel: "已完成",
                    lockScreenSafeSummary: "个人助手：空闲",
                    activeTasksCount: 0,
                    pendingApprovalsCount: 0
                )
                await activity.end(ActivityContent(state: endedState, staleDate: nil), dismissalPolicy: .default)
            }
            return
        }

        let primary = activeTasks.first
        let stateLabel: String
        if !pendingApprovals.isEmpty {
            stateLabel = "待确认"
        } else if let primary {
            switch primary.state {
            case .waitingExternal: stateLabel = "等待外部"
            case .verifying: stateLabel = "回读验证"
            case .running: stateLabel = "执行中"
            case .queued: stateLabel = "排队中"
            default: stateLabel = "进行中"
            }
        } else {
            stateLabel = "进行中"
        }

        let contentState = PersonalAgentTaskAttributes.ContentState(
            stateLabel: stateLabel,
            lockScreenSafeSummary: snapshot.lockScreenSafeText,
            activeTasksCount: snapshot.activeTaskCount,
            pendingApprovalsCount: snapshot.pendingApprovalCount
        )
        let content = ActivityContent(state: contentState, staleDate: Date().addingTimeInterval(300))

        if let current = existingActivities.first {
            await current.update(content)
        } else {
            let attributes = PersonalAgentTaskAttributes(
                taskID: primary?.id ?? "approval-queue",
                executorLabel: primary?.executor.rawValue ?? "agentd"
            )
            _ = try? Activity<PersonalAgentTaskAttributes>.request(
                attributes: attributes,
                content: content,
                pushType: nil
            )
        }
        #endif
    }
}

/// Observable App-context controller for iOS 26 AlarmKit authorization and diagnostic verification (Spec §8.2).
@MainActor
public final class PersonalAgentAlarmKitController: ObservableObject {
    @Published public var authState: AssistantAlarmAuthState = .unavailable
    @Published public var activeAlarmCount: Int = 0
    @Published public var statusDetail: String = "尚未检测 AlarmKit"

    private let backend: any AssistantAlarmBackend

    public init(backend: any AssistantAlarmBackend = AssistantAlarmBackendFactory.makeDefault()) {
        self.backend = backend
    }

    public func refresh() async {
        let state = await backend.authorizationState()
        self.authState = state
        switch state {
        case .authorized:
            if let list = try? await backend.listAlarms() {
                self.activeAlarmCount = list.count
                self.statusDetail = "已授权（当前助手闹钟 \(list.count) 个，独立于系统时钟）"
            } else {
                self.statusDetail = "已授权（暂未能读取列表）"
            }
        case .notDetermined:
            self.statusDetail = "未请求授权（可在下方点击请求 AlarmKit 授权）"
        case .denied:
            self.statusDetail = "已被系统拒绝（请前往系统设置开启闹钟权限）"
        case .unavailable:
            self.statusDetail = "当前运行环境不支持 iOS 26 AlarmKit"
        }
    }

    public func requestAuthorization() async {
        do {
            let updated = try await backend.requestAuthorization()
            self.authState = updated
            await refresh()
        } catch {
            self.statusDetail = "AlarmKit 授权请求失败：\(error.localizedDescription)"
        }
    }
}
#endif
