#if canImport(SwiftUI)
import SwiftUI
import PersonalAgentContracts

/// Per-action confirmation sheet displaying exact target, parameters, risk level, and impact (Spec §10.2, §17.4).
@MainActor
struct ApprovalConfirmationSheet: View {
    let approval: ApprovalRequestRecord
    @EnvironmentObject private var store: AgentAppStore
    @Environment(\.dismiss) private var dismiss
    @State private var submitting = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(approval.title, systemImage: "hand.raised.fill")
                        .font(.headline)
                        .foregroundStyle(.orange)
                    LabeledContent("风险等级", value: approval.riskLevel.rawValue)
                    LabeledContent("目标资源", value: approval.targetResource)
                    LabeledContent("操作名称", value: approval.operation)
                }
                Section("实际影响说明") {
                    Text(approval.impactDescription).font(.body)
                }
                Section("规范化参数（单次授权绑定）") {
                    Text(approval.normalizedParamsJSON)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                }
                Section {
                    Button("本人确认，本次允许") { decide(approve: true) }
                        .fontWeight(.semibold)
                    Button("拒绝，不执行", role: .destructive) { decide(approve: false) }
                }
                .disabled(submitting)
            }
            .navigationTitle("操作确认")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        ToolbarActionLabel("关闭", symbol: "xmark")
                    }
                    .disabled(submitting)
                }
            }
            .interactiveDismissDisabled(submitting)
        }
    }

    private func decide(approve: Bool) {
        submitting = true
        Task {
            await store.resolveApproval(approval, approve: approve)
            submitting = false
            dismiss()
        }
    }
}

@MainActor
struct PermissionsView: View {
    @EnvironmentObject private var store: AgentAppStore
    @State private var activeApproval: ApprovalRequestRecord?

    var body: some View {
        List {
            Section("待确认操作") {
                if store.pendingApprovals.isEmpty {
                    Text("无待确认操作").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(store.pendingApprovals) { req in
                        Button { activeApproval = req } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(req.title).font(.body.weight(.medium))
                                Text("\(req.operation) · \(req.riskLevel.rawValue)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            Section("云模型外发授权（Spec §14.1）") {
                let grants = store.permissions?.providerAuthorizations ?? []
                if grants.isEmpty {
                    Text("尚未授权任何外部模型提供商").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(grants) { grant in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(grant.providerID) / \(grant.modelID)").font(.body.weight(.medium))
                            Text("范围：\(grant.allowedCategories.map(\.rawValue).sorted().joined(separator: ", "))")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("撤销该提供商授权", role: .destructive) {
                                Task { await store.revokePermission(id: grant.id, kind: "provider_authorization") }
                            }
                            .font(.caption)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }

            Section("低风险预授权规则（P1，Spec §17.6）") {
                let rules = store.permissions?.preAuthorizations ?? []
                if rules.isEmpty {
                    Text("暂无预授权规则（所有写入将逐次请求本人确认）").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(rules) { rule in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(rule.operation) → \(rule.targetResource)").font(.body.weight(.medium))
                            Text("时段 \(rule.activeStartHour):00–\(rule.activeEndHour):00 · 锁屏执行：\(rule.allowWhileLocked ? "允许" : "禁止") · 每日上限 \(rule.maxExecutionsPerDay)")
                                .font(.caption).foregroundStyle(.secondary)
                            Button("立即撤销", role: .destructive) {
                                Task { await store.revokePermission(id: rule.id, kind: "pre_authorization") }
                            }
                            .font(.caption)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }

            Section("近期安全审计记录") {
                let audits = store.permissions?.recentAuditEvents ?? []
                if audits.isEmpty {
                    Text("暂无审计日志").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(audits.prefix(25)) { ev in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("\(ev.category) · \(ev.action)").font(.caption.weight(.semibold))
                                Spacer()
                                Text(ev.decision).font(.caption2).foregroundStyle(.secondary)
                            }
                            Text(ev.detail).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("权限与审计")
        .refreshable { await store.loadPermissions() }
        .sheet(item: $activeApproval) { ApprovalConfirmationSheet(approval: $0) }
    }
}
#endif
