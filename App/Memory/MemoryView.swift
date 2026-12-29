#if canImport(SwiftUI)
import SwiftUI
import PersonalAgentContracts

@MainActor
struct MemoryView: View {
    @EnvironmentObject private var store: AgentAppStore
    @State private var query = ""
    @State private var showingAddSheet = false
    @State private var newContent = ""
    @State private var newTier: MemoryTier = .longTerm

    var body: some View {
        List {
            Section {
                Text("个人记忆保存在设备本地 SQLite FTS5 数据库中。默认仅限本机访问，向云模型共享需按条明确授权。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if store.memories.isEmpty {
                Text("暂无已保存记忆").font(.footnote).foregroundStyle(.secondary)
            } else {
                ForEach(store.memories) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(item.tier.rawValue)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Color(.tertiarySystemFill), in: Capsule())
                            Text(item.sensitivity.rawValue)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("v\(item.version)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(item.content).font(.body)
                        Text("允许范围：\(item.allowedModelScopes.joined(separator: ", "))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            Task { await store.deleteMemory(id: item.id) }
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("个人记忆")
        .searchable(text: $query, prompt: "通过 FTS5 检索记忆")
        .task(id: query) {
            await store.loadMemory(query: query.isEmpty ? nil : query)
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { showingAddSheet = true } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("新增记忆")
            }
        }
        .sheet(isPresented: $showingAddSheet) {
            NavigationStack {
                Form {
                    Picker("记忆层级", selection: $newTier) {
                        Text("长期偏好 (long_term)").tag(MemoryTier.longTerm)
                        Text("程序性规则 (procedural)").tag(MemoryTier.procedural)
                        Text("情景记忆 (episodic)").tag(MemoryTier.episodic)
                    }
                    TextField("例如：我喜欢靠窗座位", text: $newContent, axis: .vertical)
                        .lineLimit(2...5)
                }
                .navigationTitle("新增本机记忆")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showingAddSheet = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            let content = newContent.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !content.isEmpty else { return }
                            Task {
                                await store.saveMemory(content: content, tier: newTier)
                                newContent = ""
                                showingAddSheet = false
                            }
                        }
                        .disabled(newContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }
}
#endif
