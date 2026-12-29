#if canImport(SwiftUI)
import SwiftUI
import PersonalAgentContracts

@MainActor
struct SettingsAndModelsView: View {
    @EnvironmentObject private var store: AgentAppStore
    @State private var flashBaseURL = "https://api.deepseek.com"
    @State private var flashModelID = "deepseek-chat"
    @State private var flashAPIKey = ""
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

            Section("专业执行器状态（Phase 1 隔离边界）") {
                LabeledContent("OpenCode CLI (2.6.7)", value: "Phase 4 按需（空闲 0 进程）")
                LabeledContent("Codex CLI (Rust)", value: "Phase 5（待 §11.5 隔离实测）")
                LabeledContent("OpenAI Dot (dots-bridge)", value: "Phase 3 长期异步任务")
                LabeledContent("iOSRemoteBridge 视觉", value: "Phase 4（codex/device-observation）")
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
