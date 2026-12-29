#if canImport(SwiftUI)
import SwiftUI
import PersonalAgentContracts

@MainActor
struct ConversationsView: View {
    @EnvironmentObject private var store: AgentAppStore

    var body: some View {
        List {
            if store.conversations.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.largeTitle)
                        .foregroundStyle(.secondary)
                    Text("暂无历史会话")
                        .font(.headline)
                    Text("在“对话”页发起消息后，会自动通过 SQLite WAL 持久化保存。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                ForEach(store.conversations) { conversation in
                    Button {
                        store.openConversation(conversation)
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(conversation.title)
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(2)
                                Spacer()
                                Text(conversation.updatedAt, style: .relative)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let summary = conversation.summary, !summary.isEmpty {
                                Text(summary)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("会话历史")
        .searchable(text: $store.searchQuery, prompt: "搜索历史对话")
        .task(id: store.searchQuery) {
            do { try await Task.sleep(nanoseconds: 250_000_000) }
            catch { return }
            await store.loadConversations()
        }
        .refreshable { await store.loadConversations() }
    }
}
#endif
