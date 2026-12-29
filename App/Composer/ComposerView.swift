#if canImport(SwiftUI)
import SwiftUI
import PersonalAgentContracts

/// iOS 26 Liquid Glass Composer adapted from BridgeChat v0.5.0 with optional routing preference toggles (Spec §22.1, §22.3).
/// Default chat requires ZERO manual agent selection; preferences only hint routing and NEVER override policy.
@MainActor
struct ComposerView: View {
    @EnvironmentObject private var store: AgentAppStore
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var composing: Bool
    let onSend: () -> Void

    private var canSend: Bool {
        store.connected && !store.sending && !store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var activePreferenceBadge: String? {
        if store.preferences.localOnly { return "仅本机" }
        if store.preferences.preferDot { return "偏好 Dot" }
        if store.preferences.preferCodex { return "偏好 Codex" }
        if store.preferences.requestComplexLocalOperation { return "复杂本机" }
        if store.preferences.doNotSaveMemory { return "不存记忆" }
        return nil
    }

    @ViewBuilder
    var body: some View {
#if PERSONAL_AGENT_IOS26
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 8) { controls }
        } else {
            controls
        }
#else
        controls
#endif
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let badge = activePreferenceBadge {
                HStack(spacing: 8) {
                    Label("偏好：\(badge)（不突破权限限制）", systemImage: "slider.horizontal.3")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("重置") {
                        store.preferences = MessageRoutingPreferences()
                    }
                    .font(.caption)
                }
            }

            inputRow
        }
        .padding(.horizontal, 18)
        .padding(.bottom, 12)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity)
    }

    private var preferenceMenu: some View {
        Menu {
            Toggle("仅本机处理", isOn: $store.preferences.localOnly)
            Toggle("不保存本次记忆", isOn: $store.preferences.doNotSaveMemory)
            Divider()
            Toggle("偏好交给 Dot（Phase 3）", isOn: $store.preferences.preferDot)
            Toggle("偏好交给 Codex（Phase 5）", isOn: $store.preferences.preferCodex)
            Toggle("请求复杂本地操作（Phase 4）", isOn: $store.preferences.requestComplexLocalOperation)
        } label: {
            Image(systemName: "plus")
                .font(.body.weight(.semibold))
                .frame(minWidth: 36, minHeight: 36)
        }
        .modifier(GlassActionChipAppearance())
        .accessibilityLabel("附加路由与隐私选项")
    }

    private var draftField: some View {
        TextField("输入消息……", text: $store.draft, axis: .vertical)
            .font(.body)
            .lineLimit(1...5)
            .focused($composing)
            .accessibilityIdentifier("personal_agent.composer.draft")
            .task(id: store.draft) {
                do { try await Task.sleep(nanoseconds: 400_000_000) }
                catch { return }
                if !Task.isCancelled { store.saveDraft() }
            }
    }

    @ViewBuilder
    private var inputRow: some View {
#if PERSONAL_AGENT_IOS26
        if #available(iOS 26.0, *) {
            HStack(alignment: .bottom, spacing: 10) {
                preferenceMenu
                draftField
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 28))
                Button(action: triggerSend) {
                    if store.sending {
                        ProgressView().frame(minWidth: 22, minHeight: 22)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.body.weight(.semibold))
                            .frame(minWidth: 22, minHeight: 22)
                    }
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
                .controlSize(.large)
                .disabled(!canSend)
                .accessibilityLabel("发送消息")
                .accessibilityIdentifier("personal_agent.composer.send")
            }
        } else {
            legacyInputRow
        }
#else
        legacyInputRow
#endif
    }

    private var legacyInputRow: some View {
        HStack(alignment: .bottom, spacing: 8) {
            preferenceMenu
            HStack(alignment: .bottom, spacing: 4) {
                draftField.padding(.leading, 14).padding(.vertical, 12)
                Button(action: triggerSend) {
                    Group {
                        if store.sending {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.title)
                                .foregroundStyle(canSend ? Color.accentColor : Color(.tertiaryLabel))
                        }
                    }
                    .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.borderless)
                .disabled(!canSend)
                .accessibilityLabel("发送消息")
                .accessibilityIdentifier("personal_agent.composer.send")
            }
            .padding(.trailing, 2)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 24))
        }
    }

    private func triggerSend() {
        onSend()
        Task { await store.sendCurrentDraft() }
    }
}
#endif
