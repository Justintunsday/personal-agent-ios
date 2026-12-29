#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI

/// Entry point for PersonalAgent.app (Spec §22.1–§22.3).
/// Connects strictly to non-root `agentd` via authenticated IPC and exposes all Spec §22.3 views cleanly.
@main
struct PersonalAgentApp: App {
    @StateObject private var store = AgentAppStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(store)
                .task {
                    await store.connect()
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

@MainActor
private struct RootTabView: View {
    @EnvironmentObject private var store: AgentAppStore

    var body: some View {
        TabView {
            NavigationStack {
                ChatView()
            }
            .tabItem { Label("对话", systemImage: "bubble.left.and.bubble.right") }

            NavigationStack {
                ConversationsView()
            }
            .tabItem { Label("历史", systemImage: "clock.arrow.circlepath") }

            NavigationStack {
                TasksView()
            }
            .badge(store.pendingApprovals.count)
            .tabItem { Label("任务", systemImage: "checklist") }

            NavigationStack {
                MemoryView()
            }
            .tabItem { Label("记忆", systemImage: "brain") }

            NavigationStack {
                MoreHubView()
            }
            .tabItem { Label("控制中心", systemImage: "shield.lefthalf.filled") }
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
