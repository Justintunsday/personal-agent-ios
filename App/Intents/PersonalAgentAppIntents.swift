#if canImport(AppIntents) && os(iOS)
import Foundation
import AppIntents
import PersonalAgentContracts
import PersonalAgentPlatform
import PersonalAgentIPC
import PersonalAgentWidgetShared

/// Shared non-root IPC connector for iOS App Intents / Shortcuts (Spec §11.6, §19.4).
/// Strictly routes every Siri/Shortcuts invocation through non-root `agentd` — NEVER directly to a root backend.
private enum PersonalAgentIntentBridge {
    static func connectToAgentd() async throws -> UnixDomainSocketIPCClient {
        let dir = PersonalAgentWidgetSnapshotStore.defaultStateDirectory()
        let negotiator = IPCTransportNegotiator(preferredSocketDirectory: dir.appendingPathComponent("run"))
        let secret = try IPCAuthenticator.loadOrCreateSharedSecret(in: dir, filename: "agentd-ipc.secret")
        let client = UnixDomainSocketIPCClient(
            socketPath: negotiator.agentdSocketPath,
            clientName: "PersonalAgentAppIntents",
            sharedSecret: secret
        )
        try await client.authenticate()
        return client
    }
}

/// Real App Intent submitting an utterance through `agentd` (Spec §11.6, §26 Phase 5).
/// High-risk or P1/P2 writes pause cleanly and require opening `PersonalAgent.app` for explicit confirmation.
@available(iOS 16.1, *)
public struct AskPersonalAgentIntent: AppIntent {
    public static let title: LocalizedStringResource = "向个人助手提问"
    public static let description = IntentDescription(
        "通过本机非 root 后台服务 agentd 向个人助手发送指令；涉及系统写入时需打开个人助手明确确认。"
    )
    public static let openAppWhenRun: Bool = false

    @Parameter(title: "指令内容")
    public var prompt: String

    public init() {}

    public init(prompt: String) {
        self.prompt = prompt
    }

    public func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .result(dialog: "请告诉我你想让个人助手处理的指令。")
        }

        do {
            let client = try await PersonalAgentIntentBridge.connectToAgentd()
            let req = SubmitMessageRequest(
                conversationID: "conv-system-entry-app_intent",
                clientMessageID: "intent:\(UUID().uuidString)",
                text: trimmed,
                preferences: MessageRoutingPreferences()
            )
            let res: SubmitMessageResponse = try await client.call(.submitMessage, payload: req)
            if let approval = res.pendingApproval {
                let safeTitle = PersonalAgentWidgetSnapshot.sanitizeLockScreenText(approval.title)
                let msg = "该操作（\(safeTitle)）需要你打开个人助手并明确确认后才会执行。"
                return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: msg)))
            }
            if let reply = res.assistantMessage?.content, !reply.isEmpty {
                let clipped = reply.count > 240 ? String(reply.prefix(237)) + "..." : reply
                return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: clipped)))
            }
            if let task = res.task, task.state == .waitingExternal {
                return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: "已提交异步任务，完成后将通知你。")))
            }
            return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: "个人助手已收到你的请求。")))
        } catch {
            return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: "本机个人助手后台服务（agentd）未运行，请打开个人助手检查状态。")))
        }
    }
}

/// Read-only status query App Intent (safe on lock screen; exposes aggregate counts only, zero PII).
@available(iOS 16.1, *)
public struct CheckPersonalAgentStatusIntent: AppIntent {
    public static let title: LocalizedStringResource = "查看个人助手状态"
    public static let description = IntentDescription("只读查询个人助手守护进程运行状态与待确认数量。")
    public static let openAppWhenRun: Bool = false

    public init() {}

    public func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            let client = try await PersonalAgentIntentBridge.connectToAgentd()
            let diag: DiagnosticsSnapshot = try await client.call(.getDiagnostics, payload: [String: String]())
            let summary = "个人助手运行中：当前 \(diag.activeTasksCount) 项活跃任务，\(diag.pendingApprovalsCount) 项待确认操作。"
            return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: summary)))
        } catch {
            return .result(dialog: IntentDialog(LocalizedStringResource(stringLiteral: "个人助手后台服务（agentd）当前未连接，请打开 App 检查状态。")))
        }
    }
}

/// Foreground launch intent used by Shortcuts / Widgets / Siri handoff for approval confirmation.
@available(iOS 16.1, *)
public struct OpenPersonalAgentIntent: AppIntent {
    public static let title: LocalizedStringResource = "打开个人助手"
    public static let description = IntentDescription("打开个人助手客户端查看对话或确认待审批操作。")
    public static let openAppWhenRun: Bool = true

    public init() {}

    public func perform() async throws -> some IntentResult {
        .result()
    }
}

/// System-discoverable Siri & Shortcuts catalog (iOS 17+ / iOS 26).
@available(iOS 17.0, *)
public struct PersonalAgentAppShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: AskPersonalAgentIntent(),
            phrases: [
                "用 \(.applicationName) 提问",
                "让 \(.applicationName) 帮我处理",
                "Ask \(.applicationName)"
            ],
            shortTitle: "向个人助手提问",
            systemImageName: "bubble.left.and.bubble.right.fill"
        )
        AppShortcut(
            intent: CheckPersonalAgentStatusIntent(),
            phrases: [
                "查看 \(.applicationName) 状态",
                "Check \(.applicationName) status"
            ],
            shortTitle: "个人助手状态",
            systemImageName: "waveform.path.ecg"
        )
        AppShortcut(
            intent: OpenPersonalAgentIntent(),
            phrases: [
                "打开 \(.applicationName)",
                "Open \(.applicationName)"
            ],
            shortTitle: "打开个人助手",
            systemImageName: "shield.lefthalf.filled"
        )
    }
}
#endif
