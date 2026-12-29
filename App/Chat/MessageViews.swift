#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import PersonalAgentContracts

/// Renders user and assistant chat messages with Markdown, provenance badge, and copy support (Spec §12.4, §22.1).
struct MessageRowView: View, Equatable {
    let message: MessageRecord

    var body: some View {
        VStack(alignment: message.source == .user ? .trailing : .leading, spacing: 8) {
            if message.source == .user {
                HStack {
                    Spacer(minLength: 40)
                    MarkdownMessage(text: message.content, fillsWidth: false)
                        .equatable()
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .foregroundStyle(.primary)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .contextMenu {
                            Button { UIPasteboard.general.string = message.content } label: {
                                Label("复制原文", systemImage: "doc.on.doc")
                            }
                        }
                }
            } else {
                HStack(spacing: 8) {
                    Label(sourceTitle, systemImage: sourceSymbol)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button { UIPasteboard.general.string = message.content } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.footnote)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("复制回复")
                }

                MarkdownMessage(text: message.content)
                    .equatable()
                    .contextMenu {
                        Button { UIPasteboard.general.string = message.content } label: {
                            Label("复制回复", systemImage: "doc.on.doc")
                        }
                    }

                if let attribution = message.attribution {
                    Text(attribution.summaryBadge)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                        .accessibilityLabel("执行来源：\(attribution.summaryBadge)")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: message.source == .user ? .trailing : .leading)
    }

    private var sourceTitle: String {
        switch message.source {
        case .flash: return "Personal Agent · Flash"
        case .tool: return "Personal Agent · 本机执行"
        case .dot: return "Personal Agent · Dot"
        case .opencode: return "Personal Agent · OpenCode"
        case .codex: return "Personal Agent · Codex"
        case .approval: return "权限确认"
        case .proactive: return "主动服务"
        default: return "Personal Agent"
        }
    }

    private var sourceSymbol: String {
        switch message.source {
        case .tool: return "checkmark.shield"
        case .approval: return "hand.raised"
        case .proactive: return "bell.badge"
        default: return "sparkles"
        }
    }
}

/// Inline task progress card matching Spec §22.2 layout.
struct InlineTaskCardView: View {
    let task: TaskRecord
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(task.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                Text(task.state.rawValue)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(statusColor)
            }
            if let summary = task.summary, !summary.isEmpty {
                Text(summary)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if !task.state.isTerminal {
                HStack {
                    Text("执行器：\(task.executor.rawValue)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("取消", role: .destructive, action: onCancel)
                        .font(.caption.weight(.medium))
                }
            }
        }
        .padding(14)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var statusColor: Color {
        switch task.state {
        case .succeeded: return .green
        case .failed, .cancelled: return .red
        case .awaitingApproval, .unknown, .partial: return .orange
        default: return .accentColor
        }
    }
}
#endif
