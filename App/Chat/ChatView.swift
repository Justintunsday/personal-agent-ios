#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import PersonalAgentContracts

/// Primary unified Personal Agent Chat interface (Spec §22.1, §22.2).
@MainActor
struct ChatView: View {
    @EnvironmentObject private var store: AgentAppStore
    @State private var following = true
    @State private var activeApproval: ApprovalRequestRecord?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    if !store.connected {
                        DisconnectedBannerView(error: store.connectionError) {
                            Task { await store.connect() }
                        }
                    }

                    if store.messages.isEmpty && store.streamingDraftText.isEmpty {
                        EmptyChatSuggestionsView { suggestion in
                            store.draft = suggestion
                            store.saveDraft()
                        }
                    }

                    ForEach(store.messages) { message in
                        MessageRowView(message: message)
                            .equatable()
                            .id(message.id)
                    }

                    if !store.streamingDraftText.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Personal Agent · Flash", systemImage: "sparkles")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            MarkdownMessage(text: store.streamingDraftText)
                        }
                        .id("streaming")
                    }

                    ForEach(store.tasks.filter { $0.conversationID == store.selectedConversationID && !$0.state.isTerminal }) { task in
                        InlineTaskCardView(task: task) {
                            Task { await store.cancelTask(id: task.id) }
                        }
                    }

                    Color.clear.frame(height: 1).id("latest")
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 20)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(DragGesture(minimumDistance: 16).onChanged { _ in following = false })
            .onChange(of: store.messages.count) { _ in
                if following { proxy.scrollTo("latest", anchor: .bottom) }
            }
            .onChange(of: store.streamingDraftText) { _ in
                if following { proxy.scrollTo("latest", anchor: .bottom) }
            }
            .overlay(alignment: .bottomTrailing) {
                if !following && !store.messages.isEmpty {
                    Button {
                        following = true
                        withAnimation { proxy.scrollTo("latest", anchor: .bottom) }
                    } label: {
                        Label("最新回复", systemImage: "arrow.down")
                            .frame(minHeight: 32)
                    }
                    .font(.footnote)
                    .modifier(FloatingReplyAppearance())
                    .padding()
                }
            }
        }
        .background(Color(.systemBackground))
        .navigationTitle(store.currentConversation?.title ?? "Personal Agent")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    store.openConversation(nil)
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .accessibilityLabel("新对话")
            }
        }
        .modifier(ChatComposerBar(controls:
            VStack(spacing: 0) {
                if let first = store.pendingApprovals.first {
                    Button { activeApproval = first } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                            Text("需要本人确认：\(first.title)")
                                .font(.footnote.weight(.medium))
                                .lineLimit(1)
                            Spacer()
                            Text("查看").font(.footnote.weight(.semibold))
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .padding(.horizontal, 20)
                    }
                    .buttonStyle(.plain)
                }
                ComposerView(onSend: { following = true })
            }
        ))
        .sheet(item: $activeApproval) { approval in
            ApprovalConfirmationSheet(approval: approval)
        }
    }
}

private struct DisconnectedBannerView: View {
    let error: String?
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("agentd 后台服务未连接（降级模式）", systemImage: "exclamationmark.triangle")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.orange)
            Text(error ?? "请确认 RootHide 环境已激活且非 root LaunchDaemon `com.personalagent.agentd` 正在运行。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("重新连接", action: onRetry)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

private struct EmptyChatSuggestionsView: View {
    let onPick: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.largeTitle)
                    .foregroundStyle(Color.accentColor)
                Text("Personal Agent")
                    .font(.title.weight(.semibold))
                Text("统一自然语言入口 · 低延迟理解 · 受控本机执行与独立回读")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 0) {
                suggestionRow(title: "查看系统版本", subtitle: "验证本机设备信息读取与来源标注", prompt: "这台手机的系统版本是多少？", symbol: "iphone")
                Divider().padding(.leading, 48)
                suggestionRow(title: "询问设置影响", subtitle: "仅解释影响，不执行设备写入", prompt: "如果把亮度调低会怎样？", symbol: "questionmark.circle")
                Divider().padding(.leading, 48)
                suggestionRow(title: "受控调整亮度", subtitle: "经本人确认或预授权后执行并回读验证", prompt: "帮我把亮度调到35%。", symbol: "sun.max")
            }
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .padding(.vertical, 12)
    }

    private func suggestionRow(title: String, subtitle: String, prompt: String, symbol: String) -> some View {
        Button { onPick(prompt) } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.body.weight(.medium)).foregroundStyle(.primary)
                    Text(subtitle).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
#endif
