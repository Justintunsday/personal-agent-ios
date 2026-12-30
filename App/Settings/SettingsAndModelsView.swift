#if canImport(SwiftUI)
import SwiftUI
import PersonalAgentContracts
import PersonalAgentAdapters

@MainActor
struct SettingsAndModelsView: View {
    @EnvironmentObject private var store: AgentAppStore
    #if canImport(UIKit)
    @StateObject private var alarmKitController = PersonalAgentAlarmKitController()
    #endif
    @State private var flashBaseURL = "https://api.deepseek.com"
    @State private var flashModelID = "deepseek-chat"
    @State private var flashAPIKey = ""
    @State private var dotBaseURL = ""
    @State private var dotAPIKey = ""
    @State private var quietHoursEnabled = true
    @State private var savedBanner: String?

    var body: some View {
        List {
            Section("日常低延迟 Flash 模型（L1）") {
                TextField("API 地址", text: $flashBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("模型 ID", text: $flashModelID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("API Key（仅保存在本机 Keychain）", text: $flashAPIKey)
                Button("保存 Flash Key 到 Keychain") {
                    let ok = AgentKeychainStore.shared.saveSecret(flashAPIKey, account: "flash_api_key")
                    savedBanner = ok ? "已保存到本机 Keychain（AfterFirstUnlockThisDeviceOnly）" : "Keychain 保存失败（非 iOS 环境或权限不足）"
                    flashAPIKey = ""
                }
                if let savedBanner {
                    Text(savedBanner).font(.caption).foregroundStyle(.secondary)
                }
            }

            Section("OpenAI Dot（dots-bridge）与静默时段") {
                TextField("dots-bridge HTTPS 地址", text: $dotBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("dots-bridge Bearer Key（Keychain）", text: $dotAPIKey)
                Button("保存 Dot Key 到 Keychain") {
                    let ok = AgentKeychainStore.shared.saveSecret(dotAPIKey, account: "dots_bridge_api_key")
                    savedBanner = ok ? "Dot Key 已保存到本机 Keychain" : "Keychain 保存失败（非 iOS 环境或权限不足）"
                    dotAPIKey = ""
                }
                Toggle("夜间静默时段（23:00–07:00，锁屏脱敏通知）", isOn: $quietHoursEnabled)
            }

            #if canImport(UIKit)
            Section("iOS 26 原生系统能力（AlarmKit / AppIntents / Widget）") {
                LabeledContent("AlarmKit 授权", value: alarmKitController.authState.rawValue)
                Text(alarmKitController.statusDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if alarmKitController.authState == .notDetermined {
                    Button("请求 iOS 26 AlarmKit 授权") {
                        Task { await alarmKitController.requestAuthorization() }
                    }
                }
                LabeledContent("App Intents / 快捷指令", value: "Ask / Status / Open（经 agentd）")
                LabeledContent("Widget & 灵动岛扩展", value: "PersonalAgentWidgets.appex（锁屏已脱敏）")
            }
            .task {
                await alarmKitController.refresh()
            }
            #endif

            Section("专业执行器与系统入口隔离边界（Phase 3–5）") {
                LabeledContent("OpenAI Dot (dots-bridge)", value: "Outbox/Inbox 异步（无本机自动写权）")
                LabeledContent("iOSRemoteBridge 视觉", value: "单一租约 / 10步 / 需重观察")
                LabeledContent("OpenCode CLI (2.6.7)", value: "按需 Headless（空闲 0 进程）")
                LabeledContent("Codex CLI (Rust)", value: "§11.5 隔离门控（未实测前仅输出任务包）")
                LabeledContent("Siri / App Intents / Live Activity", value: "统一经 agentd（无 root 旁路）")
                LabeledContent("可选端侧模型", value: "未验收前仅支持确定性本机查询")
            }

            Section("本机系统能力矩阵（Spec §8.5）") {
                if store.capabilities.isEmpty {
                    Text("尚未加载能力注册表").font(.footnote).foregroundStyle(.secondary)
                } else {
                    ForEach(store.capabilities) { cap in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(cap.key.subSetting.map { "\(cap.key.operation) (\($0))" } ?? cap.key.operation)
                                    .font(.subheadline.weight(.medium))
                                Spacer()
                                Text(cap.verificationStatus.rawValue)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(cap.flags.isExecutableInNormalMode ? .green : .orange)
                            }
                            Text(cap.summary).font(.caption).foregroundStyle(.secondary)
                            Text("后端：\(cap.key.backend.rawValue) · Build：\(cap.key.osBuild) · 风险：\(cap.defaultRiskLevel.rawValue)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            if let reason = cap.reason {
                                Text("说明：\(reason)").font(.caption2).foregroundStyle(.orange)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("模型与能力")
        .refreshable { await store.loadCapabilities() }
    }
}
#endif
