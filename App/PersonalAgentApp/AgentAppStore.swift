#if canImport(SwiftUI)
import Foundation
import SwiftUI
import PersonalAgentContracts
import PersonalAgentPlatform
import PersonalAgentIPC

/// Unified SwiftUI app state communicating exclusively with `agentd` over authenticated IPC (Spec §6.2, §22.1).
/// Never holds direct privileged execution capabilities or calls OpenCode directly.
@MainActor
public final class AgentAppStore: ObservableObject {
    @Published public var connected: Bool = false
    @Published public var connecting: Bool = false
    @Published public var connectionError: String?
    @Published public var daemonGenerationID: String?

    @Published public var conversations: [ConversationRecord] = []
    @Published public var selectedConversationID: String?
    @Published public var messages: [MessageRecord] = []
    @Published public var streamingDraftText: String = ""
    @Published public var streamingMessageID: String?

    @Published public var tasks: [TaskRecord] = []
    @Published public var taskStepsByTaskID: [String: [TaskStepRecord]] = [:]
    @Published public var pendingApprovals: [ApprovalRequestRecord] = []
    @Published public var memories: [MemoryItem] = []
    @Published public var capabilities: [CapabilityRecord] = []
    @Published public var permissions: GetPermissionsResponse?
    @Published public var diagnostics: DiagnosticsSnapshot?

    @Published public var draft: String = ""
    @Published public var searchQuery: String = ""
    @Published public var sending: Bool = false
    @Published public var preferences = MessageRoutingPreferences()
    @Published public var notice: String?

    private var ipcClient: UnixDomainSocketIPCClient?
    private let draftStore: DraftStore
    #if canImport(UIKit)
    private let liveActivityController = PersonalAgentLiveActivityController()
    #endif
    private var lastEventSequence: Int64 = 0
    private var eventPollingTask: Task<Void, Never>?

    public init(draftStore: DraftStore = DraftStore()) {
        self.draftStore = draftStore
        self.draft = draftStore.draft(for: nil)
    }

    public var currentConversation: ConversationRecord? {
        guard let id = selectedConversationID else { return nil }
        return conversations.first { $0.id == id }
    }

    public func connect(stateDirectory: URL? = nil) async {
        connecting = true
        connectionError = nil
        defer { connecting = false }

        let dir = stateDirectory ?? defaultStateDirectory()
        let negotiator = IPCTransportNegotiator(preferredSocketDirectory: dir.appendingPathComponent("run"))

        do {
            let secret = try IPCAuthenticator.loadOrCreateSharedSecret(in: dir, filename: "agentd-ipc.secret")
            let client = UnixDomainSocketIPCClient(
                socketPath: negotiator.agentdSocketPath,
                clientName: "PersonalAgentApp",
                sharedSecret: secret
            )
            try await client.authenticate()
            self.ipcClient = client
            self.daemonGenerationID = await client.daemonGenerationID
            self.connected = true
            await refreshAll()
            startEventSubscription()
        } catch {
            self.connected = false
            self.connectionError = "无法连接本地 agentd 后台服务（RootHide 未激活或服务未启动）：\(error.localizedDescription)"
        }
    }

    public func disconnect() {
        eventPollingTask?.cancel()
        eventPollingTask = nil
        connected = false
    }

    public func refreshAll() async {
        await loadConversations()
        await loadTasks()
        await loadCapabilities()
        await loadMemory()
        await loadPermissions()
        await loadDiagnostics()
        if let id = selectedConversationID {
            await loadConversation(id: id)
        }
    }

    public func openConversation(_ conversation: ConversationRecord?) {
        saveDraft()
        selectedConversationID = conversation?.id
        draft = draftStore.draft(for: conversation?.id)
        if let id = conversation?.id {
            Task { await loadConversation(id: id) }
        } else {
            messages = []
            streamingDraftText = ""
            streamingMessageID = nil
        }
    }

    public func saveDraft() {
        draftStore.save(draft, for: selectedConversationID)
    }

    public func sendCurrentDraft() async {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let client = ipcClient else { return }
        sending = true
        let outgoingText = trimmed
        let clientMessageID = "msg_\(UUID().uuidString)"
        draft = ""
        draftStore.save("", for: selectedConversationID)
        defer { sending = false }

        do {
            let req = SubmitMessageRequest(
                conversationID: selectedConversationID,
                clientMessageID: clientMessageID,
                text: outgoingText,
                preferences: preferences
            )
            let res: SubmitMessageResponse = try await client.call(.submitMessage, payload: req)
            selectedConversationID = res.conversationID
            streamingDraftText = ""
            streamingMessageID = nil
            await loadConversation(id: res.conversationID)
            await loadConversations()
            await loadTasks()
            await loadPermissions()
            await loadDiagnostics()
        } catch {
            draft = outgoingText
            draftStore.save(outgoingText, for: selectedConversationID)
            notice = "发送失败，草稿已保留：\(error.localizedDescription)"
        }
    }

    public func loadConversations() async {
        guard let client = ipcClient else { return }
        do {
            let res: ListConversationsResponse = try await client.call(
                .listConversations,
                payload: ListConversationsRequest(query: searchQuery.isEmpty ? nil : searchQuery, limit: 50)
            )
            conversations = res.conversations
        } catch {
            notice = error.localizedDescription
        }
    }

    public func loadConversation(id: String) async {
        guard let client = ipcClient else { return }
        do {
            let res: GetConversationResponse = try await client.call(
                .getConversation,
                payload: GetConversationRequest(conversationID: id, limit: 100)
            )
            messages = res.messages
            pendingApprovals = res.pendingApprovals
        } catch {
            notice = error.localizedDescription
        }
    }

    public func loadTasks() async {
        guard let client = ipcClient else { return }
        if let res: ListTasksResponse = try? await client.call(.listTasks, payload: ListTasksRequest(limit: 50)) {
            tasks = res.tasks
        }
    }

    public func loadTaskDetail(id: String) async {
        guard let client = ipcClient else { return }
        if let res: GetTaskResponse = try? await client.call(.getTask, payload: GetTaskRequest(taskID: id)) {
            taskStepsByTaskID[id] = res.steps
        }
    }

    public func reconcileTask(id: String) async {
        guard let client = ipcClient else { return }
        do {
            let res: ReconcileTaskResponse = try await client.call(
                .reconcileTask,
                payload: ReconcileTaskRequest(taskID: id)
            )
            notice = res.summary
            await loadTasks()
            await loadTaskDetail(id: id)
            await loadPermissions()
            if let convID = selectedConversationID { await loadConversation(id: convID) }
        } catch {
            notice = "只读核对失败：\(error.localizedDescription)"
        }
    }

    public func createPreAuthorization(_ rule: PreAuthorizationRule) async {
        guard let client = ipcClient else { return }
        do {
            let _: PreAuthorizationRule = try await client.call(.createPreAuthorization, payload: rule)
            notice = "已创建预授权规则（随时可一键撤销）。"
            await loadPermissions()
        } catch {
            notice = "创建预授权规则失败：\(error.localizedDescription)"
        }
    }

    public func cancelTask(id: String) async {
        guard let client = ipcClient else { return }
        do {
            let res: CancelTaskResponse = try await client.call(.cancelTask, payload: CancelTaskRequest(taskID: id))
            notice = res.note
            await loadTasks()
            if let convID = selectedConversationID { await loadConversation(id: convID) }
        } catch {
            notice = error.localizedDescription
        }
    }

    public func resolveApproval(_ approval: ApprovalRequestRecord, approve: Bool) async {
        guard let client = ipcClient else { return }
        do {
            let method: IPCMethod = approve ? .approveAction : .rejectAction
            let _: ApprovalDecisionResponse = try await client.call(
                method,
                payload: ApprovalDecisionRequest(approvalID: approval.id)
            )
            await loadConversation(id: approval.conversationID)
            await loadTasks()
            await loadPermissions()
            await loadDiagnostics()
        } catch {
            notice = "操作确认处理失败：\(error.localizedDescription)"
        }
    }

    public func loadCapabilities() async {
        guard let client = ipcClient else { return }
        if let res: GetCapabilitiesResponse = try? await client.call(.getCapabilities, payload: GetCapabilitiesRequest()) {
            capabilities = res.capabilities
        }
    }

    public func loadMemory(query: String? = nil) async {
        guard let client = ipcClient else { return }
        if let res: GetMemoryResponse = try? await client.call(.getMemory, payload: GetMemoryRequest(query: query, limit: 100)) {
            memories = res.items
        }
    }

    public func saveMemory(id: String? = nil, content: String, tier: MemoryTier = .longTerm, sensitivity: MemorySensitivity = .normal) async {
        guard let client = ipcClient else { return }
        do {
            let _: MemoryItem = try await client.call(
                .updateMemory,
                payload: UpdateMemoryRequest(id: id, tier: tier, content: content, sensitivity: sensitivity)
            )
            await loadMemory()
        } catch {
            notice = error.localizedDescription
        }
    }

    public func deleteMemory(id: String) async {
        guard let client = ipcClient else { return }
        do {
            let res: DeleteMemoryResponse = try await client.call(.deleteMemory, payload: DeleteMemoryRequest(id: id))
            notice = res.localNote
            await loadMemory()
        } catch {
            notice = error.localizedDescription
        }
    }

    public func loadPermissions() async {
        guard let client = ipcClient else { return }
        if let res: GetPermissionsResponse = try? await client.call(.getPermissions, payload: [String: String]()) {
            permissions = res
            pendingApprovals = res.pendingApprovals
            await syncWidgetAndLiveActivity()
        }
    }

    public func revokePermission(id: String, kind: String) async {
        guard let client = ipcClient else { return }
        do {
            let _: RevokePermissionResponse = try await client.call(
                .revokePermission,
                payload: RevokePermissionRequest(permissionID: id, kind: kind)
            )
            await loadPermissions()
        } catch {
            notice = error.localizedDescription
        }
    }

    public func loadDiagnostics() async {
        guard let client = ipcClient else { return }
        if let res: DiagnosticsSnapshot = try? await client.call(.getDiagnostics, payload: [String: String]()) {
            diagnostics = res
        }
    }

    private func startEventSubscription() {
        eventPollingTask?.cancel()
        eventPollingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let client = self.ipcClient, self.connected else { break }
                if let res: SubscribeEventsResponse = try? await client.call(
                    .subscribeEvents,
                    payload: SubscribeEventsRequest(afterSequence: self.lastEventSequence, conversationID: nil, limit: 100)
                ) {
                    self.lastEventSequence = res.latestSequence
                    for ev in res.events {
                        self.applyEvent(ev)
                    }
                }
                try? await Task.sleep(nanoseconds: 350_000_000)
            }
        }
    }

    private func applyEvent(_ event: AgentEventEnvelope) {
        switch event.kind {
        case .assistantStreamDelta:
            if event.conversationID == selectedConversationID, let delta = event.textDelta {
                streamingMessageID = event.messageID
                streamingDraftText.append(delta)
            }
        case .assistantFinalized:
            if event.conversationID == selectedConversationID, let msg = event.message {
                streamingDraftText = ""
                streamingMessageID = nil
                if !messages.contains(where: { $0.id == msg.id }) {
                    messages.append(msg)
                }
            }
        case .approvalRequired:
            if let approval = event.approval, !pendingApprovals.contains(where: { $0.id == approval.id }) {
                pendingApprovals.append(approval)
                Task { await self.syncWidgetAndLiveActivity() }
            }
        case .approvalResolved:
            if let approval = event.approval {
                pendingApprovals.removeAll { $0.id == approval.id }
                Task { await self.syncWidgetAndLiveActivity() }
            }
        case .taskStateChanged:
            if let task = event.task {
                if let idx = tasks.firstIndex(where: { $0.id == task.id }) {
                    tasks[idx] = task
                } else {
                    tasks.insert(task, at: 0)
                }
                Task { await self.syncWidgetAndLiveActivity() }
            }
        default:
            break
        }
    }

    private func syncWidgetAndLiveActivity() async {
        #if canImport(UIKit)
        await liveActivityController.sync(
            tasks: tasks,
            pendingApprovals: pendingApprovals,
            stateDirectory: defaultStateDirectory()
        )
        #endif
    }

    private func defaultStateDirectory() -> URL {
        let homePath = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        return URL(fileURLWithPath: homePath, isDirectory: true)
            .appendingPathComponent("Library/Application Support/PersonalAgent", isDirectory: true)
    }
}
#endif
