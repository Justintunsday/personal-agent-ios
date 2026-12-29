#if canImport(SwiftUI)
import SwiftUI
import PersonalAgentContracts

@MainActor
struct DiagnosticsView: View {
    @EnvironmentObject private var store: AgentAppStore

    var body: some View {
        List {
            if let diag = store.diagnostics {
                Section("Platform Runtime（Spec §7.1）") {
                    LabeledContent("Bootstrap 类型", value: diag.environment.bootstrapType.rawValue)
                    LabeledContent("Bootstrap 根目录", value: diag.environment.bootstrapRoot ?? "未检测到")
                    LabeledContent("iOS 版本", value: diag.environment.iosVersion)
                    LabeledContent("iOS Build", value: diag.environment.iosBuild)
                    LabeledContent("Debian 架构", value: diag.environment.debianArchitecture)
                    LabeledContent("运行身份", value: "\(diag.environment.executionUser) (UID \(diag.environment.executionUID), root=\(diag.environment.isRoot))")
                    LabeledContent("设备类型", value: "\(diag.environment.deviceKind.rawValue) (\(diag.environment.hardwareModel))")
                    LabeledContent("IPC 传输", value: "\(diag.environment.ipcTransport) (\(diag.environment.ipcHealthy ? "健康" : "异常"))")
                    LabeledContent("Daemon 代次", value: String(diag.environment.daemonGenerationID.prefix(16)))
                }

                Section("资源与状态基线（Spec §23.2）") {
                    LabeledContent("SQLite 日志模式", value: diag.sqliteJournalMode)
                    if let bytes = diag.memoryResidentBytes {
                        let mb = String(format: "%.1f MB", Double(bytes) / (1024 * 1024))
                        LabeledContent("常驻物理内存", value: mb)
                    }
                    LabeledContent("可用 / 注册能力", value: "\(diag.capabilitiesExecutable) / \(diag.capabilitiesTotal)")
                    LabeledContent("空闲 OpenCode 进程", value: "\(diag.openCodeRunningProcesses)")
                    LabeledContent("空闲 Codex 进程", value: "\(diag.codexRunningProcesses)")
                    LabeledContent("活跃任务 / 待确认", value: "\(diag.activeTasksCount) / \(diag.pendingApprovalsCount)")
                }

                Section("组件发现清单") {
                    ForEach(diag.environment.components, id: \.name) { comp in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(comp.name).font(.subheadline.weight(.medium))
                                if let path = comp.path {
                                    Text(path).font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text(comp.available ? "已发现" : "缺失")
                                .font(.caption)
                                .foregroundStyle(comp.available ? .green : .secondary)
                        }
                    }
                }

                Section("近期全链路延迟埋点（T0–T10）") {
                    if diag.recentTraces.isEmpty {
                        Text("暂无请求轨迹").font(.footnote).foregroundStyle(.secondary)
                    } else {
                        ForEach(diag.recentTraces.prefix(10), id: \.traceID) { trace in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(trace.executorUsed).font(.caption.weight(.semibold))
                                    Spacer()
                                    Text(trace.outcomeStatus).font(.caption2).foregroundStyle(.secondary)
                                }
                                let t1 = trace.t1PersistedMs.map { String(format: "T1=%.1fms", $0) } ?? "-"
                                let t4 = trace.t4FirstTokenMs.map { String(format: "T4=%.1fms", $0) } ?? "-"
                                let t10 = trace.t10UIPresentedMs.map { String(format: "T10=%.1fms", $0) } ?? "-"
                                Text("\(t1) · \(t4) · \(t10)")
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else {
                Section {
                    Text("尚未连接到 agentd，无法获取实时诊断数据。").font(.footnote).foregroundStyle(.secondary)
                    Button("重新连接并刷新") {
                        Task { await store.connect() }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("系统诊断")
        .refreshable { await store.loadDiagnostics() }
    }
}
#endif
