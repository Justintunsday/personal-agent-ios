#if canImport(SwiftUI)
import SwiftUI
import PersonalAgentContracts

@MainActor
struct AutomationsView: View {
    var body: some View {
        List {
            Section("主动服务与定时规则（Phase 2 / Phase 3）") {
                Label("早晨日程摘要", systemImage: "calendar.badge.clock")
                Label("出门前天气提醒", systemImage: "cloud.sun")
                Label("预授权低风险设置调整（锁屏默认禁用）", systemImage: "slider.horizontal.3")
                Label("Dot 长期任务异步推送", systemImage: "bell.badge")
            }
            Section("安全基线（Spec §19.3）") {
                Text("系统默认禁用全天候屏幕监控、自动读取全部私人通知、后台浏览其他应用、持续录音和未授权主动写入。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("主动服务")
    }
}
#endif
