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
        let steps = store.taskStepsByTaskID[task.id] ?? []
        return VStack(alignment: .leading, spacing: 6) {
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
            if !steps.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(steps) { step in
                        HStack(spacing: 6) {
                            Image(systemName: stepIcon(step.status))
                                .font(.caption2)
                                .foregroundStyle(stepColor(step.status))
                            Text("\(step.stepIndex + 1). \(step.operation)")
                                .font(.caption.monospaced())
                            Spacer()
                            Text(step.status.rawValue)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.top, 2)
            }
            if task.state == .unknown {
                Text("写入状态未确认：按规范绝不自动重试，请点击“只读核对”查询当前真实状态。")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            HStack(spacing: 12) {
                Text("执行器：\(task.executor.rawValue)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Button(steps.isEmpty ? "步骤详情" : "刷新步骤") {
                    Task { await store.loadTaskDetail(id: task.id) }
                }
                .font(.caption)
                if task.state == .unknown {
                    Button("只读核对") {
                        Task { await store.reconcileTask(id: task.id) }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                }
                if cancellable {
                    Button("取消", role: .destructive) {
                        Task { await store.cancelTask(id: task.id) }
                    }
                    .font(.caption)
                }
            }
        }
        .padding(.vertical, 4)
        .task {
            if store.taskStepsByTaskID[task.id] == nil {
                await store.loadTaskDetail(id: task.id)
            }
        }
    }

    private func stepIcon(_ state: TaskState) -> String {
        switch state {
        case .succeeded: return "checkmark.circle.fill"
        case .awaitingApproval: return "hand.raised.circle.fill"
        case .unknown: return "questionmark.circle.fill"
        case .failed, .cancelled: return "xmark.circle.fill"
        default: return "clock.circle"
        }
    }

    private func stepColor(_ state: TaskState) -> Color {
        switch state {
        case .succeeded: return .green
        case .awaitingApproval, .unknown: return .orange
        case .failed, .cancelled: return .red
        default: return .secondary
        }
    }
}
#endif
