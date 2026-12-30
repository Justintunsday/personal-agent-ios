#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI

/// Entry point for PersonalAgent.app (Spec §22.1–§22.3).
/// Connects strictly to non-root `agentd` via authenticated IPC and exposes all Spec §22.3 views cleanly.
@main
struct PersonalAgentApp: App {
    @StateObject private var store = AgentAppStore()
    @State private var selectedTab: RootTab = .chat
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootTabView(selectedTab: $selectedTab)
                .environmentObject(store)
                .task {
                    await store.connect()
                }
                .onOpenURL { url in
                    guard url.scheme?.lowercased() == "personalagent" else { return }
                    switch url.host?.lowercased() {
                    case "tasks", "approvals":
                        selectedTab = .tasks
                        Task {
                            await store.loadTasks()
                            await store.loadPermissions()
                        }
                    case "memory":
                        selectedTab = .memory
                    case "settings", "control":
                        selectedTab = .controlCenter
                    default:
                        selectedTab = .chat
                    }
                }
                .onChange(of: scenePhase) { phase in
                    if phase != .active {
                        store.saveDraft()
                    }
                }
                .alert("提示", isPresented: Binding(
                    get: { store.notice != nil },
                    set: { if !$0 { store.notice = nil } }
                )) {
                    Button("好") { store.notice = nil }
                } message: {
                    Text(store.notice ?? "")
                }
        }
    }
}

private enum RootTab: Hashable {
    case chat
    case history
    case tasks
    case memory
    case controlCenter
}

@MainActor
private struct RootTabView: View {
    @EnvironmentObject private var store: AgentAppStore
    @Binding var selectedTab: RootTab

    var body: some View {
        TabView(selection: $selectedTab) {
            NavigationStack {
                ChatView()
            }
            .tabItem { Label("对话", systemImage: "bubble.left.and.bubble.right") }
            .tag(RootTab.chat)

            NavigationStack {
                ConversationsView()
            }
            .tabItem { Label("历史", systemImage: "clock.arrow.circlepath") }
            .tag(RootTab.history)

            NavigationStack {
                TasksView()
            }
            .badge(store.pendingApprovals.count)
            .tabItem { Label("任务", systemImage: "checklist") }
            .tag(RootTab.tasks)

            NavigationStack {
                MemoryView()
            }
            .tabItem { Label("记忆", systemImage: "brain") }
            .tag(RootTab.memory)

            NavigationStack {
                MoreHubView()
            }
            .tabItem { Label("控制中心", systemImage: "shield.lefthalf.filled") }
            .tag(RootTab.controlCenter)
        }
    }
}

@MainActor
private struct MoreHubView: View {
    var body: some View {
        List {
            NavigationLink { PermissionsView() } label: {
                Label("权限与审计", systemImage: "hand.raised")
            }
            NavigationLink { SettingsAndModelsView() } label: {
                Label("模型与设备能力", systemImage: "cpu")
            }
            NavigationLink { AutomationsView() } label: {
                Label("主动服务规则", systemImage: "bolt.badge.clock")
            }
            NavigationLink { DiagnosticsView() } label: {
                Label("运行诊断与延迟", systemImage: "waveform.path.ecg")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("控制中心")
    }
}
#endif
