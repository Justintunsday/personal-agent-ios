#if canImport(SwiftUI)
import SwiftUI
import PersonalAgentContracts

@MainActor
struct TasksView: View {
    @EnvironmentObject private var store: AgentAppStore
    @State private var selectedApproval: ApprovalRequestRecord?

    private var activeTasks: [TaskRecord] { store.tasks.filter { !$0.state.isTerminal } }
    private var historyTasks: [TaskRecord] { store.tasks.filter { $0.state.isTerminal } }

    var body: some View {
        List {
            if !store.pendingApprovals.isEmpty {
                Section("等待确认") {
                    ForEach(store.pendingApprovals) { approval in
                        Button {
                            selectedApproval = approval
                        } label: {
                            HStack {
                                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(approval.title).font(.body.weight(.medium)).foregroundStyle(.primary)
                                    Text("\(approval.riskLevel.rawValue) · \(approval.targetResource)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("处理").font(.footnote.weight(.semibold))
                            }
                        }
                    }
                }
            }

            Section("正在运行") {
                if activeTasks.isEmpty {
                    Text("当前无进行中任务").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(activeTasks) { task in
                        taskRow(task, cancellable: true)
                    }
                }
            }

            Section("历史任务") {
                if historyTasks.isEmpty {
                    Text("暂无已完成任务").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(historyTasks) { task in
                        taskRow(task, cancellable: false)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("任务")
        .refreshable { await store.loadTasks() }
        .sheet(item: $selectedApproval) { ApprovalConfirmationSheet(approval: $0) }
    }

    private func taskRow(_ task: TaskRecord, cancellable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(task.title).font(.body.weight(.medium)).lineLimit(1)
                Spacer()
                Text(task.state.rawValue)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(task.state == .succeeded ? .green : (task.state == .unknown ? .orange : .secondary))
            }
            if let summary = task.summary {
                Text(summary).font(.footnote).foregroundStyle(.secondary)
            }
            HStack {
                Text("执行器：\(task.executor.rawValue)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                if cancellable {
                    Button("取消", role: .destructive) {
                        Task { await store.cancelTask(id: task.id) }
                    }
                    .font(.caption)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
#endif
