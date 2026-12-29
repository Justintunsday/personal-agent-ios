#if canImport(SwiftUI)
import SwiftUI
import PersonalAgentContracts

@MainActor
struct AutomationsView: View {
    @EnvironmentObject private var store: AgentAppStore

    var body: some View {
        List {
            Section("已启用的低风险预授权规则（P1，随时可撤销）") {
                let rules = store.permissions?.preAuthorizations ?? []
                if rules.isEmpty {
                    Text("尚未配置任何预授权规则。所有写入操作默认需逐次确认。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(rules) { rule in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("\(rule.operation) · \(rule.targetResource)")
                                    .font(.body.weight(.medium))
                                Spacer()
                                Button("撤销", role: .destructive) {
                                    Task { await store.revokePermission(id: rule.id, kind: "pre_authorization") }
                                }
                                .font(.caption)
                            }
                            Text("时段：\(rule.activeStartHour):00–\(rule.activeEndHour):00 (\(rule.timeZoneIdentifier)) · 每日上限 \(rule.maxExecutionsPerDay) 次 · 锁屏允许：\(rule.allowWhileLocked ? "是" : "否")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
                Button {
                    let rule = PreAuthorizationRule(
                        userIdentity: "owner",
                        deviceID: "",
                        operation: "settings.set",
                        targetResource: "settings.volume",
                        maxNumericValue: 0.25,
                        activeWeekdays: [2, 3, 4, 5, 6],
                        activeStartHour: 22,
                        activeEndHour: 23,
                        timeZoneIdentifier: TimeZone.current.identifier,
                        maxExecutionsPerDay: 1,
                        expiresAt: Date().addingTimeInterval(30 * 86400),
                        allowWhileLocked: false
                    )
                    Task { await store.createPreAuthorization(rule) }
                } label: {
                    Label("添加示例规则：工作日 22:00 音量上限 25%（锁屏禁用）", systemImage: "plus.circle")
                }
            }

            Section("计划中的主动服务（Phase 3+）") {
                Label("早晨日程摘要（按需触发）", systemImage: "calendar.badge.clock")
                Label("出门前天气提醒（需位置授权）", systemImage: "cloud.sun")
                Label("Dot 长期任务异步推送（Phase 3）", systemImage: "bell.badge")
            }

            Section("安全基线（Spec §19.3）") {
                Text("系统默认禁用全天候屏幕监控、自动读取全部私人通知、后台浏览其他应用、持续录音和未授权主动写入；P2 敏感写入永不支持预授权。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("主动服务")
        .refreshable { await store.loadPermissions() }
    }
}
#endif
