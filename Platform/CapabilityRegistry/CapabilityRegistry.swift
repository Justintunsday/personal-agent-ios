import Foundation
import PersonalAgentContracts

/// Fine-grained Capability Registry enforcing Spec §8.4 and §8.5.
/// - Distinguishes every operation, sub-setting, backend, OS build, device kind, and identity.
/// - Never conflates code implementation, host test pass, or iOS 16.1.1 evidence with iOS 26.6.2 verification.
/// - Exposes unverified capabilities ONLY via explicit diagnostic mode.
public actor CapabilityRegistry {
    private var records: [String: CapabilityRecord] = [:]
    private var currentEnvironment: PlatformEnvironmentSnapshot

    public init(environment: PlatformEnvironmentSnapshot) {
        self.currentEnvironment = environment
        self.records = Self.buildBaselineCatalog(for: environment)
    }

    public func refresh(for environment: PlatformEnvironmentSnapshot) {
        self.currentEnvironment = environment
        self.records = Self.buildBaselineCatalog(for: environment)
    }

    public func allCapabilities(prefix: String? = nil) -> [CapabilityRecord] {
        let values = records.values.sorted { $0.id < $1.id }
        guard let prefix, !prefix.isEmpty else { return values }
        return values.filter { $0.key.operation.hasPrefix(prefix) }
    }

    /// Look up the best matching capability for an operation + optional subSetting.
    public func lookup(operation: String, subSetting: String? = nil, preferredBackend: CapabilityBackend? = nil) -> CapabilityRecord? {
        let matches = records.values.filter { record in
            record.key.operation == operation && record.key.subSetting == subSetting
        }
        if let preferredBackend, let exact = matches.first(where: { $0.key.backend == preferredBackend }) {
            return exact
        }
        // Priority per Spec §8.1: Apple public frameworks -> Control API / Native -> Visual
        let priority: [CapabilityBackend] = [
            .applePublicFramework,
            .localCore,
            .controlAPI,
            .nativeHelper,
            .springBoardBridge,
            .remoteBridgeVisual
        ]
        for backend in priority {
            if let match = matches.first(where: { $0.key.backend == backend && $0.flags.isExecutableInNormalMode }) {
                return match
            }
        }
        for backend in priority {
            if let match = matches.first(where: { $0.key.backend == backend && $0.flags.implemented && $0.flags.available && !$0.flags.unsupported }) {
                return match
            }
        }
        for backend in priority {
            if let match = matches.first(where: { $0.key.backend == backend }) {
                return match
            }
        }
        return matches.first
    }

    /// Registers or overrides a capability (used for real device evidence loading or isolated fixture testing).
    public func upsert(_ record: CapabilityRecord) {
        records[record.id] = record
    }

    /// Applies an audited DeviceVerificationRecord ONLY when OS build, device kind, and execution UID match runtime.
    @discardableResult
    public func applyVerificationEvidence(_ evidence: DeviceVerificationRecord, operation: String, subSetting: String? = nil, backend: CapabilityBackend) -> Bool {
        guard evidence.status == .vphoneVerified || evidence.status == .deviceVerified else {
            return false
        }
        guard evidence.iosBuild == currentEnvironment.iosBuild,
              evidence.deviceKind == currentEnvironment.deviceKind,
              evidence.executionUID == currentEnvironment.executionUID,
              !evidence.systemCrashOccurred,
              !evidence.safeModeTriggered else {
            return false
        }

        let targetID = CapabilityKey(
            operation: operation,
            subSetting: subSetting,
            backend: backend,
            osBuild: currentEnvironment.iosBuild,
            deviceKind: currentEnvironment.deviceKind,
            executionIdentity: "uid:\(currentEnvironment.executionUID)",
            componentVersion: evidence.packageVersion,
            artifactVersion: evidence.artifactSHA256
        )

        if let existingKey = records.values.first(where: {
            $0.key.operation == operation && $0.key.subSetting == subSetting && $0.key.backend == backend
        })?.id, var updated = records[existingKey] {
            updated.flags.buildCompatible = true
            updated.flags.deviceVerified = true
            updated.flags.available = updated.flags.implemented && updated.flags.runtimeReady
            updated.flags.unsupported = false
            updated.verificationStatus = evidence.status
            updated.evidenceReference = "\(evidence.testDate):\(evidence.artifactSHA256.prefix(12))"
            updated.diagnosticOnly = false
            records[existingKey] = updated
            return true
        }

        _ = targetID
        return false
    }

    /// Builds the honest Phase 0 & Phase 1 baseline capability matrix (Spec §8.4, §8.5, §26 Phase 1).
    public static func buildBaselineCatalog(for env: PlatformEnvironmentSnapshot) -> [String: CapabilityRecord] {
        let identity = "uid:\(env.executionUID)"
        let componentVer = "0.2.0-phase2"
        let artifactVer = "source-dev"
        let isIOS = env.deviceKind == .vphone || env.deviceKind == .physicalIPhone || env.deviceKind == .iosSimulator
        let isLegacyVerified20B101 = isIOS && env.iosBuild == "20B101" && env.bootstrapType == .rootless
        let hasIosctl = env.components.first(where: { $0.name == "iosctl" })?.available ?? false

        func makeKey(_ op: String, sub: String? = nil, backend: CapabilityBackend) -> CapabilityKey {
            CapabilityKey(
                operation: op,
                subSetting: sub,
                backend: backend,
                osBuild: env.iosBuild,
                deviceKind: env.deviceKind,
                executionIdentity: identity,
                componentVersion: componentVer,
                artifactVersion: artifactVer
            )
        }

        var list: [CapabilityRecord] = []

        // 1. device.info (local native reader — works without private APIs; verified on host for host info, requires vPhone run for VPHONE_VERIFIED)
        list.append(CapabilityRecord(
            key: makeKey("device.info", backend: .localCore),
            summary: "读取系统版本、Build、设备型号、UID 与 RootHide Bootstrap 信息",
            mutatesState: false,
            defaultRiskLevel: .p0ReadOnly,
            flags: CapabilityFlags(
                implemented: true,
                buildCompatible: true,
                runtimeReady: true,
                authorized: true,
                deviceVerified: isLegacyVerified20B101,
                available: true,
                degraded: !isIOS,
                unsupported: false
            ),
            verificationStatus: isLegacyVerified20B101 ? .deviceVerified : (isIOS ? .implemented : .hostTested),
            reason: isIOS ? (isLegacyVerified20B101 ? nil : "pending_ios26_vphone_verification") : "non_ios_host_readout",
            historicalVerifiedBuilds: ["20B101"],
            diagnosticOnly: false
        ))

        // 2. Brightness (get & set) — separate sub-setting keys!
        list.append(CapabilityRecord(
            key: makeKey("settings.get", sub: "brightness", backend: .controlAPI),
            summary: "读取当前屏幕亮度 (0.0–1.0)",
            mutatesState: false,
            defaultRiskLevel: .p0ReadOnly,
            flags: CapabilityFlags(
                implemented: true,
                buildCompatible: isLegacyVerified20B101,
                runtimeReady: hasIosctl,
                authorized: true,
                deviceVerified: isLegacyVerified20B101,
                available: isLegacyVerified20B101 && hasIosctl,
                degraded: false,
                unsupported: !isLegacyVerified20B101
            ),
            verificationStatus: isLegacyVerified20B101 ? .deviceVerified : .unavailable,
            reason: isLegacyVerified20B101 ? nil : "unverified_os_build_requires_ios26_adapter",
            historicalVerifiedBuilds: ["20B101"],
            diagnosticOnly: !isLegacyVerified20B101
        ))

        list.append(CapabilityRecord(
            key: makeKey("settings.set", sub: "brightness", backend: .controlAPI),
            summary: "调整屏幕亮度 (0.0–1.0) 并执行独立回读验证",
            mutatesState: true,
            defaultRiskLevel: .p1Reversible,
            flags: CapabilityFlags(
                implemented: true,
                buildCompatible: isLegacyVerified20B101,
                runtimeReady: hasIosctl,
                authorized: false, // Requires pre-auth or per-action confirmation
                deviceVerified: isLegacyVerified20B101,
                available: isLegacyVerified20B101 && hasIosctl,
                degraded: false,
                unsupported: !isLegacyVerified20B101
            ),
            verificationStatus: isLegacyVerified20B101 ? .deviceVerified : .unavailable,
            reason: isLegacyVerified20B101 ? nil : "unverified_os_build_requires_ios26_adapter",
            historicalVerifiedBuilds: ["20B101"],
            diagnosticOnly: !isLegacyVerified20B101
        ))

        // 3. Volume (get & set) — strictly independent from brightness (Spec §8.5)
        list.append(CapabilityRecord(
            key: makeKey("settings.get", sub: "volume", backend: .controlAPI),
            summary: "读取当前媒体音量 (0.0–1.0)",
            mutatesState: false,
            defaultRiskLevel: .p0ReadOnly,
            flags: CapabilityFlags(
                implemented: true,
                buildCompatible: isLegacyVerified20B101,
                runtimeReady: hasIosctl,
                authorized: true,
                deviceVerified: isLegacyVerified20B101,
                available: isLegacyVerified20B101 && hasIosctl,
                degraded: false,
                unsupported: !isLegacyVerified20B101
            ),
            verificationStatus: isLegacyVerified20B101 ? .deviceVerified : .unavailable,
            reason: isLegacyVerified20B101 ? nil : "unverified_os_build_requires_ios26_adapter",
            historicalVerifiedBuilds: ["20B101"],
            diagnosticOnly: !isLegacyVerified20B101
        ))

        list.append(CapabilityRecord(
            key: makeKey("settings.set", sub: "volume", backend: .controlAPI),
            summary: "调整媒体音量 (0.0–1.0) 并执行回读验证",
            mutatesState: true,
            defaultRiskLevel: .p1Reversible,
            flags: CapabilityFlags(
                implemented: true,
                buildCompatible: isLegacyVerified20B101,
                runtimeReady: hasIosctl,
                authorized: false,
                deviceVerified: isLegacyVerified20B101,
                available: isLegacyVerified20B101 && hasIosctl,
                degraded: false,
                unsupported: !isLegacyVerified20B101
            ),
            verificationStatus: isLegacyVerified20B101 ? .deviceVerified : .unavailable,
            reason: isLegacyVerified20B101 ? nil : "unverified_os_build_requires_ios26_adapter",
            historicalVerifiedBuilds: ["20B101"],
            diagnosticOnly: !isLegacyVerified20B101
        ))

        // 4 & 5. Low power mode & orientation lock
        for (sub, label) in [("low_power", "低电量模式"), ("orientation_lock", "方向锁定")] {
            list.append(CapabilityRecord(
                key: makeKey("settings.get", sub: sub, backend: .controlAPI),
                summary: "读取\(label)状态",
                mutatesState: false,
                defaultRiskLevel: .p0ReadOnly,
                flags: CapabilityFlags(
                    implemented: true,
                    buildCompatible: isLegacyVerified20B101,
                    runtimeReady: hasIosctl,
                    authorized: true,
                    deviceVerified: isLegacyVerified20B101,
                    available: isLegacyVerified20B101 && hasIosctl,
                    degraded: false,
                    unsupported: !isLegacyVerified20B101
                ),
                verificationStatus: isLegacyVerified20B101 ? .deviceVerified : .unavailable,
                reason: isLegacyVerified20B101 ? nil : "requires_ios26_springboard_revalidation",
                historicalVerifiedBuilds: ["20B101"],
                diagnosticOnly: !isLegacyVerified20B101
            ))
            list.append(CapabilityRecord(
                key: makeKey("settings.set", sub: sub, backend: .controlAPI),
                summary: "修改\(label)开关并回读",
                mutatesState: true,
                defaultRiskLevel: .p1Reversible,
                flags: CapabilityFlags(
                    implemented: true,
                    buildCompatible: isLegacyVerified20B101,
                    runtimeReady: hasIosctl,
                    authorized: false,
                    deviceVerified: isLegacyVerified20B101,
                    available: isLegacyVerified20B101 && hasIosctl,
                    degraded: false,
                    unsupported: !isLegacyVerified20B101
                ),
                verificationStatus: isLegacyVerified20B101 ? .deviceVerified : .unavailable,
                reason: isLegacyVerified20B101 ? nil : "requires_ios26_springboard_revalidation",
                historicalVerifiedBuilds: ["20B101"],
                diagnosticOnly: !isLegacyVerified20B101
            ))
        }

        // 6. Network states: READ-ONLY only; WRITES permanently disabled (Spec §8.4)
        for (sub, label) in [("wifi", "Wi-Fi"), ("bluetooth", "蓝牙"), ("airplane", "飞行模式")] {
            list.append(CapabilityRecord(
                key: makeKey("settings.get", sub: sub, backend: .controlAPI),
                summary: "只读查询\(label)状态",
                mutatesState: false,
                defaultRiskLevel: .p0ReadOnly,
                flags: CapabilityFlags(
                    implemented: true,
                    buildCompatible: isLegacyVerified20B101,
                    runtimeReady: hasIosctl,
                    authorized: true,
                    deviceVerified: isLegacyVerified20B101,
                    available: isLegacyVerified20B101 && hasIosctl,
                    degraded: false,
                    unsupported: !isLegacyVerified20B101
                ),
                verificationStatus: isLegacyVerified20B101 ? .deviceVerified : .unavailable,
                reason: isLegacyVerified20B101 ? nil : "requires_ios26_readonly_revalidation",
                historicalVerifiedBuilds: ["20B101"],
                diagnosticOnly: !isLegacyVerified20B101
            ))
            list.append(CapabilityRecord(
                key: makeKey("settings.set", sub: sub, backend: .controlAPI),
                summary: "\(label)开关写入已禁用（Spec §8.4）",
                mutatesState: true,
                defaultRiskLevel: .p3Forbidden,
                flags: CapabilityFlags(implemented: false, buildCompatible: false, runtimeReady: false, authorized: false, deviceVerified: false, available: false, degraded: false, unsupported: true),
                verificationStatus: .unavailable,
                reason: "network_toggle_writes_disabled_by_spec",
                historicalVerifiedBuilds: [],
                diagnosticOnly: true
            ))
        }

        // 7. Weather (current & forecast) — requires explicit location/network authorization
        for (op, desc) in [("weather.current", "查询当前天气"), ("weather.forecast", "查询天气预报")] {
            list.append(CapabilityRecord(
                key: makeKey(op, backend: .controlAPI),
                summary: desc,
                mutatesState: false,
                defaultRiskLevel: .p0ReadOnly,
                flags: CapabilityFlags(
                    implemented: true,
                    buildCompatible: true,
                    runtimeReady: hasIosctl,
                    authorized: false, // Requires location/weather authorization per Spec §8.4
                    deviceVerified: isLegacyVerified20B101,
                    available: hasIosctl,
                    degraded: false,
                    unsupported: false
                ),
                verificationStatus: isLegacyVerified20B101 ? .deviceVerified : .implemented,
                reason: hasIosctl ? "requires_explicit_weather_authorization" : "iosctl_not_detected",
                historicalVerifiedBuilds: ["20B101"],
                diagnosticOnly: false
            ))
        }

        // 8. Alarms query — AlarmKit (assistant-owned) and system Clock alarms registered separately (Spec §8.2)
        list.append(CapabilityRecord(
            key: makeKey("alarms.list", sub: "assistant_alarmkit", backend: .applePublicFramework),
            summary: "查询助手自有闹钟 (iOS 26 AlarmKit)",
            mutatesState: false,
            defaultRiskLevel: .p0ReadOnly,
            flags: CapabilityFlags(
                implemented: true,
                buildCompatible: isIOS,
                runtimeReady: false,
                authorized: false,
                deviceVerified: false,
                available: false,
                degraded: false,
                unsupported: !isIOS
            ),
            verificationStatus: .implemented,
            reason: "requires_ios26_alarmkit_app_context_verification",
            historicalVerifiedBuilds: [],
            diagnosticOnly: true
        ))
        list.append(CapabilityRecord(
            key: makeKey("alarms.list", sub: "system_clock", backend: .controlAPI),
            summary: "查询系统时钟已有闹钟 (MobileTimer)",
            mutatesState: false,
            defaultRiskLevel: .p0ReadOnly,
            flags: CapabilityFlags(
                implemented: true,
                buildCompatible: isLegacyVerified20B101,
                runtimeReady: hasIosctl,
                authorized: false,
                deviceVerified: isLegacyVerified20B101,
                available: isLegacyVerified20B101 && hasIosctl,
                degraded: false,
                unsupported: !isLegacyVerified20B101
            ),
            verificationStatus: isLegacyVerified20B101 ? .deviceVerified : .unavailable,
            reason: isLegacyVerified20B101 ? nil : "requires_ios26_mobiletimer_revalidation",
            historicalVerifiedBuilds: ["20B101"],
            diagnosticOnly: !isLegacyVerified20B101
        ))

        // 9. Calendar queries & P2 writes — EventKit primary (Spec §8.2, Phase 2)
        list.append(CapabilityRecord(
            key: makeKey("calendar.list", backend: .applePublicFramework),
            summary: "列出已授权日历 (EventKit)",
            mutatesState: false,
            defaultRiskLevel: .p0ReadOnly,
            flags: CapabilityFlags(
                implemented: true,
                buildCompatible: isIOS,
                runtimeReady: isIOS,
                authorized: false,
                deviceVerified: false,
                available: false,
                degraded: false,
                unsupported: !isIOS
            ),
            verificationStatus: .implemented,
            reason: "requires_eventkit_authorization_and_ios26_verification",
            historicalVerifiedBuilds: ["20B101"],
            diagnosticOnly: true
        ))
        list.append(CapabilityRecord(
            key: makeKey("calendar.events", backend: .applePublicFramework),
            summary: "查询已授权日历事件 (EventKit)",
            mutatesState: false,
            defaultRiskLevel: .p0ReadOnly,
            flags: CapabilityFlags(
                implemented: true,
                buildCompatible: isIOS,
                runtimeReady: isIOS,
                authorized: false, // Requires explicit EventKit & privacy consent
                deviceVerified: false,
                available: false,
                degraded: false,
                unsupported: !isIOS
            ),
            verificationStatus: .implemented,
            reason: "requires_eventkit_authorization_and_ios26_verification",
            historicalVerifiedBuilds: ["20B101"],
            diagnosticOnly: true
        ))
        for (op, label) in [
            ("calendar.event_create", "在指定日历创建日程 (P2 需逐次确认)"),
            ("calendar.event_delete", "删除指定 event_id 日程 (P2 需逐次确认)")
        ] {
            list.append(CapabilityRecord(
                key: makeKey(op, backend: .applePublicFramework),
                summary: label,
                mutatesState: true,
                defaultRiskLevel: .p2Sensitive,
                flags: CapabilityFlags(
                    implemented: true,
                    buildCompatible: isIOS,
                    runtimeReady: isIOS,
                    authorized: false,
                    deviceVerified: false,
                    available: false,
                    degraded: false,
                    unsupported: !isIOS
                ),
                verificationStatus: .implemented,
                reason: "requires_eventkit_write_auth_and_ios26_verification",
                historicalVerifiedBuilds: ["20B101"],
                diagnosticOnly: true
            ))
        }

        // 10. Reminders queries & P2 writes — EventKit primary, ReminderKit fallback (Spec §8.2, Phase 2)
        list.append(CapabilityRecord(
            key: makeKey("reminders.lists", backend: .applePublicFramework),
            summary: "列出已授权提醒事项清单 (EventKit)",
            mutatesState: false,
            defaultRiskLevel: .p0ReadOnly,
            flags: CapabilityFlags(
                implemented: true,
                buildCompatible: isIOS,
                runtimeReady: isIOS,
                authorized: false,
                deviceVerified: false,
                available: false,
                degraded: false,
                unsupported: !isIOS
            ),
            verificationStatus: .implemented,
            reason: "requires_reminders_authorization_and_ios26_verification",
            historicalVerifiedBuilds: ["20B101"],
            diagnosticOnly: true
        ))
        list.append(CapabilityRecord(
            key: makeKey("reminders.list", backend: .applePublicFramework),
            summary: "查询已授权提醒事项 (EventKit / ReminderKit 备选)",
            mutatesState: false,
            defaultRiskLevel: .p0ReadOnly,
            flags: CapabilityFlags(
                implemented: true,
                buildCompatible: isIOS,
                runtimeReady: isIOS,
                authorized: false,
                deviceVerified: false,
                available: false,
                degraded: false,
                unsupported: !isIOS
            ),
            verificationStatus: .implemented,
            reason: "requires_reminders_authorization_and_ios26_verification",
            historicalVerifiedBuilds: ["20B101"],
            diagnosticOnly: true
        ))
        for (op, label) in [
            ("reminders.create", "向指定清单新增提醒事项 (P2 需逐次确认)"),
            ("reminders.update", "修改指定提醒事项标题 (P2 需逐次确认)"),
            ("reminders.complete", "标记指定提醒事项为已完成 (P2 需逐次确认)"),
            ("reminders.delete", "删除指定提醒事项 (P2 需逐次确认)")
        ] {
            list.append(CapabilityRecord(
                key: makeKey(op, backend: .applePublicFramework),
                summary: label,
                mutatesState: true,
                defaultRiskLevel: .p2Sensitive,
                flags: CapabilityFlags(
                    implemented: true,
                    buildCompatible: isIOS,
                    runtimeReady: isIOS,
                    authorized: false,
                    deviceVerified: false,
                    available: false,
                    degraded: false,
                    unsupported: !isIOS
                ),
                verificationStatus: .implemented,
                reason: "requires_reminders_write_auth_and_ios26_verification",
                historicalVerifiedBuilds: ["20B101"],
                diagnosticOnly: true
            ))
        }

        // 11. Alarm P2 writes — kept strictly separated between assistant AlarmKit & system Clock (Spec §8.2, Phase 2)
        for (op, label) in [
            ("alarms.create", "创建系统闹钟 (P2 需逐次确认)"),
            ("alarms.update", "修改指定闹钟 (P2 需逐次确认)"),
            ("alarms.set_enabled", "开关指定闹钟 (P2 需逐次确认)"),
            ("alarms.delete", "删除指定闹钟 (P2 需逐次确认)")
        ] {
            list.append(CapabilityRecord(
                key: makeKey(op, sub: "system_clock", backend: .controlAPI),
                summary: label,
                mutatesState: true,
                defaultRiskLevel: .p2Sensitive,
                flags: CapabilityFlags(
                    implemented: true,
                    buildCompatible: isLegacyVerified20B101,
                    runtimeReady: hasIosctl,
                    authorized: false,
                    deviceVerified: isLegacyVerified20B101,
                    available: isLegacyVerified20B101 && hasIosctl,
                    degraded: false,
                    unsupported: !isLegacyVerified20B101
                ),
                verificationStatus: isLegacyVerified20B101 ? .deviceVerified : .unavailable,
                reason: isLegacyVerified20B101 ? nil : "requires_ios26_mobiletimer_revalidation",
                historicalVerifiedBuilds: ["20B101"],
                diagnosticOnly: !isLegacyVerified20B101
            ))
        }

        // 12. Authorized-directory read-only file access (Spec §8.4, §27.3, Phase 2)
        for (op, label) in [
            ("files.list", "列出用户已授权目录内的文件（只读）"),
            ("files.read", "读取用户已授权目录内的文件内容（只读，限制字节数）")
        ] {
            list.append(CapabilityRecord(
                key: makeKey(op, backend: .localCore),
                summary: label,
                mutatesState: false,
                defaultRiskLevel: .p0ReadOnly,
                flags: CapabilityFlags(
                    implemented: true,
                    buildCompatible: true,
                    runtimeReady: true,
                    authorized: true, // Per-path authorization enforced strictly by PolicyEngine + broker authorizedFileRoots
                    deviceVerified: isLegacyVerified20B101,
                    available: true,
                    degraded: !isIOS,
                    unsupported: false
                ),
                verificationStatus: isLegacyVerified20B101 ? .deviceVerified : (isIOS ? .implemented : .hostTested),
                reason: isIOS ? (isLegacyVerified20B101 ? nil : "pending_ios26_vphone_verification") : "host_authorized_root_readonly",
                historicalVerifiedBuilds: [],
                diagnosticOnly: false
            ))
        }

        // Explicitly disabled capabilities per Spec §8.4 (Focus mode, Cellular control)
        for (op, label) in [("settings.set", "focus_mode"), ("settings.set", "cellular")] {
            list.append(CapabilityRecord(
                key: makeKey(op, sub: label, backend: .controlAPI),
                summary: "\(label) 控制未完整支持，保持禁用（Spec §8.4）",
                mutatesState: true,
                defaultRiskLevel: .p3Forbidden,
                flags: CapabilityFlags(implemented: false, buildCompatible: false, runtimeReady: false, authorized: false, deviceVerified: false, available: false, degraded: false, unsupported: true),
                verificationStatus: .unavailable,
                reason: "disabled_by_architecture_spec",
                historicalVerifiedBuilds: [],
                diagnosticOnly: true
            ))
        }

        var map: [String: CapabilityRecord] = [:]
        for item in list {
            map[item.id] = item
        }
        return map
    }
}
