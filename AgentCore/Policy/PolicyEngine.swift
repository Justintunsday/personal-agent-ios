import Foundation
import PersonalAgentContracts
import PersonalAgentPlatform

public enum PolicyDecision: Sendable, Equatable {
    case allow(risk: RiskLevel, permit: SingleUsePermit, normalizedParams: [String: JSONValue], targetResource: String)
    case requireApproval(risk: RiskLevel, normalizedParams: [String: JSONValue], targetResource: String, title: String, impact: String)
    case deny(risk: RiskLevel, code: String, reason: String)
}

public enum OutboundPolicyDecision: Sendable, Equatable {
    case allowed
    case denied(code: String, reason: String)
}

public enum PermitValidationResult: Sendable, Equatable {
    case valid
    case rejected(code: String, reason: String)
}

/// Authoritative local Permission, Parameter Validation, Permit Signing, and Outbound Privacy Engine (Spec §14, §17).
/// - Models NEVER mint permissions or determine authoritative risk levels.
/// - All writes require either a verified PreAuthorizationRule (for P1 only) or explicit per-action user Approval.
/// - All single-use permits are HMAC-signed and bound to TaskID, DeviceID, DaemonGeneration, Tool, CanonicalParams, Target, and Expiry.
public actor PolicyEngine {
    public static let allowedPhase1Operations: Set<String> = [
        // P0 Read-only operations
        "device.info",
        "settings.get",
        "weather.current",
        "weather.forecast",
        "alarms.list",
        "calendar.list",
        "calendar.events",
        "reminders.lists",
        "reminders.list",
        "files.list",
        "files.read",
        // P1 Low-risk reversible writes
        "settings.set",
        // P2 Sensitive writes (ALWAYS require per-action confirmation; never pre-authorized)
        "reminders.create",
        "reminders.update",
        "reminders.complete",
        "reminders.delete",
        "calendar.event_create",
        "calendar.event_delete",
        "alarms.create",
        "alarms.update",
        "alarms.set_enabled",
        "alarms.delete"
    ]

    public static let readOnlySettings: Set<String> = ["wifi", "bluetooth", "airplane"]
    public static let writableFractionSettings: Set<String> = ["brightness", "volume"]
    public static let writableBooleanSettings: Set<String> = ["low_power", "orientation_lock"]
    public static let allSupportedSettings: Set<String> = readOnlySettings
        .union(writableFractionSettings)
        .union(writableBooleanSettings)

    /// Forbidden P3 operation patterns (Spec §17.5).
    private static let forbiddenKeywords: [String] = [
        "shell", "exec", "bash", "sh", "zsh", "sudo", "root", "su",
        "keychain", "password", "passcode", "unlock", "lockscreen", "bypass",
        "payment", "applepay", "faceid", "touchid", "dlopen", "dylib", "eval"
    ]

    public let deviceID: String
    public let daemonGenerationID: String
    private let permitSigningKey: Data
    private let store: SQLiteStore
    private var consumedPermitIDs: Set<String> = []
    private var deviceLocked: Bool = false
    private var authorizedFileRoots: [String] = []

    public init(
        deviceID: String,
        daemonGenerationID: String,
        permitSigningKey: Data = CryptoUtilities.randomBytes(count: 32),
        store: SQLiteStore,
        authorizedFileRoots: [String] = []
    ) {
        self.deviceID = deviceID
        self.daemonGenerationID = daemonGenerationID
        self.permitSigningKey = permitSigningKey
        self.store = store
        self.authorizedFileRoots = authorizedFileRoots
    }

    public func setAuthorizedFileRoots(_ roots: [String]) {
        self.authorizedFileRoots = roots
    }

    public func getAuthorizedFileRoots() -> [String] {
        authorizedFileRoots
    }

    public func setDeviceLocked(_ locked: Bool) {
        self.deviceLocked = locked
    }

    public func isDeviceLocked() -> Bool {
        deviceLocked
    }

    // MARK: - Outbound Data Sharing Policy (Spec §14.1–§14.3)

    public func evaluateOutboundSharing(
        providerID: String,
        modelID: String,
        requestedCategories: Set<DataCategory>,
        rawUserMessage: String?,
        localOnlyRequested: Bool
    ) async -> OutboundPolicyDecision {
        if localOnlyRequested {
            return .denied(code: "local_only_mode", reason: "当前处于仅本机模式，禁止外发至云模型。")
        }

        // Spec §14.2: Hard-blocked secrets can NEVER leave the device
        for cat in requestedCategories where cat.isHardBlockedForExternalSharing {
            return .denied(code: "hard_blocked_category", reason: "禁止向外部模型外发凭据或认证资料：\(cat.rawValue)")
        }

        // Spec §14.3: Local pre-flight check before sending message to cloud model
        if let rawUserMessage, let secretReason = SecretRedactor.detectEmbeddedSecretReason(in: rawUserMessage) {
            return .denied(
                code: "embedded_secret_detected",
                reason: "本地隐私检查发现消息包含敏感凭据（\(secretReason)），已阻止直接外发至外部模型。请移除敏感凭据或切换为仅本机处理。"
            )
        }

        // Spec §14.1: Active explicit provider+model authorization is required; changing providers requires re-consent
        let grants = (try? await store.listProviderAuthorizations(activeOnly: true)) ?? []
        guard let matchingGrant = grants.first(where: { $0.providerID == providerID && $0.modelID == modelID && $0.isActive }) else {
            return .denied(
                code: "provider_not_authorized",
                reason: "尚未授权向模型提供商 \(providerID)/\(modelID) 外发数据。请先在权限页确认首次授权（更换提供商需重新授权）。"
            )
        }

        let missing = requestedCategories.subtracting(matchingGrant.allowedCategories)
        if !missing.isEmpty {
            let names = missing.map(\.rawValue).sorted().joined(separator: ", ")
            return .denied(
                code: "data_category_not_authorized",
                reason: "以下隐私数据类别未获外发授权：\(names)"
            )
        }
        return .allowed
    }

    // MARK: - Tool Allowlist, Parameter Validation & Risk Calculation (Spec §17.1–§17.7)

    public func evaluateActionProposal(
        proposal: ActionProposal,
        taskID: String,
        capability: CapabilityRecord?,
        explicitUserApprovalID: String? = nil,
        allowDiagnosticUnverified: Bool = false,
        now: Date = Date()
    ) async -> PolicyDecision {
        let operation = proposal.targetCapability.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. P3 Forbidden checks (arbitrary shell, credential extraction, bypasses)
        let lowerOp = operation.lowercased()
        if Self.forbiddenKeywords.contains(where: { lowerOp.contains($0) }) {
            await recordAudit(taskID: taskID, category: "policy", action: operation, decision: "denied_p3", detail: "Forbidden P3 operation pattern")
            return .deny(risk: .p3Forbidden, code: "forbidden_p3_operation", reason: "操作 \(operation) 属于禁止自主执行的 P3 类别。")
        }

        // 2. Tool allowlist check
        guard Self.allowedPhase1Operations.contains(operation) else {
            await recordAudit(taskID: taskID, category: "policy", action: operation, decision: "denied_not_allowlisted", detail: "Operation not in allowlist")
            return .deny(risk: .p3Forbidden, code: "tool_not_allowlisted", reason: "工具 \(operation) 不在允许白名单内。")
        }

        // 3. Structured parameter validation & normalization (strict additionalProperties=false)
        let validated: (params: [String: JSONValue], targetResource: String, risk: RiskLevel, title: String, impact: String)
        switch validateAndClassify(operation: operation, rawParams: proposal.parameters) {
        case .success(let v):
            validated = v
        case .failure(let err):
            await recordAudit(taskID: taskID, category: "policy", action: operation, decision: "denied_invalid_params", detail: err.reason)
            return .deny(risk: err.risk, code: err.code, reason: err.reason)
        }

        if validated.risk == .p3Forbidden {
            await recordAudit(taskID: taskID, category: "policy", action: operation, decision: "denied_p3", detail: validated.impact)
            return .deny(risk: .p3Forbidden, code: "forbidden_p3_write", reason: validated.impact)
        }

        // 4. Capability availability & verification gate (Spec §8.5)
        if let capability {
            if capability.flags.unsupported || !capability.flags.implemented {
                return .deny(risk: validated.risk, code: "capability_unsupported", reason: "当前环境不支持能力 \(validated.targetResource)（\(capability.reason ?? "unsupported")）。")
            }
            if !capability.flags.deviceVerified && !allowDiagnosticUnverified && operation != "device.info" {
                return .deny(
                    risk: validated.risk,
                    code: "capability_unverified_on_target",
                    reason: "能力 \(validated.targetResource) 尚未在当前系统 Build (\(capability.key.osBuild)) 上完成设备验收（状态：\(capability.verificationStatus.rawValue)）。仅可在诊断入口受控验证。"
                )
            }
        }

        let canonicalJSON: String
        do {
            canonicalJSON = try JSONValue.object(validated.params).canonicalJSONString()
        } catch {
            return .deny(risk: validated.risk, code: "param_canonicalization_failed", reason: "无法规范化操作参数。")
        }

        // 5. P0 Read-Only: allow if non-private or authorized
        if validated.risk == .p0ReadOnly {
            let requiresPrivacyGrant = ["calendar.list", "calendar.events", "reminders.lists", "reminders.list", "weather.current", "weather.forecast"].contains(operation)
            if requiresPrivacyGrant && explicitUserApprovalID == nil {
                if let cap = capability, !cap.flags.authorized {
                    return .requireApproval(
                        risk: .p0ReadOnly,
                        normalizedParams: validated.params,
                        targetResource: validated.targetResource,
                        title: validated.title,
                        impact: "读取私人/位置信息（\(validated.targetResource)）需要单独确认授权。"
                    )
                }
            }
            let permit = mintPermit(
                taskID: taskID,
                operation: operation,
                normalizedParamsJSON: canonicalJSON,
                targetResource: validated.targetResource,
                authSourceID: explicitUserApprovalID ?? "p0_readonly",
                authKind: "p0_readonly"
            )
            await recordAudit(taskID: taskID, category: "policy", action: operation, decision: "allowed_p0", detail: validated.targetResource)
            return .allow(risk: .p0ReadOnly, permit: permit, normalizedParams: validated.params, targetResource: validated.targetResource)
        }

        // 6. Lock screen guard for all writes (Spec §17.6: default deny writes while locked)
        if deviceLocked && explicitUserApprovalID == nil {
            let matchingRule = await findValidPreAuthorization(
                operation: operation,
                targetResource: validated.targetResource,
                params: validated.params,
                requireAllowWhileLocked: true,
                now: now
            )
            if matchingRule == nil {
                await recordAudit(taskID: taskID, category: "policy", action: operation, decision: "denied_locked", detail: "Device locked; write blocked")
                return .deny(risk: validated.risk, code: "device_locked", reason: "设备处于锁屏状态，默认禁止执行系统写入操作。")
            }
        }

        // 7. Explicit per-action user approval already granted (verified against stored record!)
        if let approvalID = explicitUserApprovalID {
            guard let approval = try? await store.getApproval(id: approvalID),
                  approval.status == .approved,
                  approval.taskID == taskID,
                  approval.operation == operation,
                  approval.targetResource == validated.targetResource,
                  approval.normalizedParamsJSON == canonicalJSON,
                  approval.expiresAt > now else {
                await recordAudit(taskID: taskID, category: "policy", action: operation, decision: "denied_approval_mismatch", detail: "Approval invalid, expired, or params mutated")
                return .deny(risk: validated.risk, code: "approval_mismatch_or_expired", reason: "用户确认记录无效、已过期，或操作参数已发生变化，原授权已自动失效。")
            }
            let permit = mintPermit(
                taskID: taskID,
                operation: operation,
                normalizedParamsJSON: canonicalJSON,
                targetResource: validated.targetResource,
                authSourceID: approval.id,
                authKind: "user_approval"
            )
            await recordAudit(taskID: taskID, category: "policy", action: operation, decision: "allowed_user_approval", detail: "\(validated.targetResource) approval=\(approval.id)")
            return .allow(risk: validated.risk, permit: permit, normalizedParams: validated.params, targetResource: validated.targetResource)
        }

        // 8. P1 Low-risk reversible write: check bounded PreAuthorizationRule (Spec §17.3, §17.6)
        // NOTE: P2 sensitive writes NEVER qualify for pre-authorization!
        if validated.risk == .p1Reversible {
            if let rule = await findValidPreAuthorization(
                operation: operation,
                targetResource: validated.targetResource,
                params: validated.params,
                requireAllowWhileLocked: deviceLocked,
                now: now
            ) {
                let permit = mintPermit(
                    taskID: taskID,
                    operation: operation,
                    normalizedParamsJSON: canonicalJSON,
                    targetResource: validated.targetResource,
                    authSourceID: rule.id,
                    authKind: "pre_authorization"
                )
                await recordAudit(taskID: taskID, category: "policy", action: operation, decision: "allowed_preauth", detail: "\(validated.targetResource) rule=\(rule.id)")
                return .allow(risk: .p1Reversible, permit: permit, normalizedParams: validated.params, targetResource: validated.targetResource)
            }
        }

        // 9. Un-preauthorized P1 or ANY P2 write requires explicit per-action confirmation (Spec §17.3, §17.4)
        await recordAudit(taskID: taskID, category: "policy", action: operation, decision: "require_approval", detail: validated.targetResource)
        return .requireApproval(
            risk: validated.risk,
            normalizedParams: validated.params,
            targetResource: validated.targetResource,
            title: validated.title,
            impact: validated.impact
        )
    }

    // MARK: - Single-Use Permit Minting & Verification (Spec §17.7)

    public func mintPermit(
        taskID: String,
        operation: String,
        normalizedParamsJSON: String,
        targetResource: String,
        authSourceID: String,
        authKind: String,
        ttlSeconds: TimeInterval = 60
    ) -> SingleUsePermit {
        let issued = Date()
        let expires = issued.addingTimeInterval(ttlSeconds)
        let unsigned = SingleUsePermit(
            taskID: taskID,
            deviceID: deviceID,
            daemonGenerationID: daemonGenerationID,
            operation: operation,
            normalizedParamsJSON: normalizedParamsJSON,
            targetResource: targetResource,
            issuedAt: issued,
            expiresAt: expires,
            maxUses: 1,
            authorizationSourceID: authSourceID,
            authorizationKind: authKind,
            signatureHex: ""
        )
        let sig = CryptoUtilities.hmacSHA256Hex(key: permitSigningKey, message: unsigned.signingPayload)
        return SingleUsePermit(
            id: unsigned.id,
            taskID: unsigned.taskID,
            deviceID: unsigned.deviceID,
            daemonGenerationID: unsigned.daemonGenerationID,
            operation: unsigned.operation,
            normalizedParamsJSON: unsigned.normalizedParamsJSON,
            targetResource: unsigned.targetResource,
            issuedAt: unsigned.issuedAt,
            expiresAt: unsigned.expiresAt,
            maxUses: unsigned.maxUses,
            authorizationSourceID: unsigned.authorizationSourceID,
            authorizationKind: unsigned.authorizationKind,
            signatureHex: sig
        )
    }

    /// Verifies signature, daemon generation, device ID, expiry, exact canonical parameters, and single-use replay guard.
    public func validateAndConsumePermit(
        _ permit: SingleUsePermit,
        expectedTaskID: String,
        expectedOperation: String,
        expectedNormalizedParamsJSON: String,
        now: Date = Date()
    ) -> PermitValidationResult {
        guard permit.deviceID == deviceID else {
            return .rejected(code: "permit_device_mismatch", reason: "执行授权与当前设备 ID 不匹配。")
        }
        guard permit.daemonGenerationID == daemonGenerationID else {
            return .rejected(code: "permit_generation_stale", reason: "后台服务已重启，旧执行授权已失效。")
        }
        guard permit.taskID == expectedTaskID else {
            return .rejected(code: "permit_task_mismatch", reason: "执行授权与任务 ID 不匹配。")
        }
        guard permit.operation == expectedOperation else {
            return .rejected(code: "permit_operation_mismatch", reason: "执行授权与目标操作不匹配。")
        }
        guard permit.normalizedParamsJSON == expectedNormalizedParamsJSON else {
            return .rejected(code: "permit_params_mutated", reason: "参数已变更，原执行授权立即失效。")
        }
        guard permit.expiresAt > now else {
            return .rejected(code: "permit_expired", reason: "单次执行授权已过期。")
        }
        guard !consumedPermitIDs.contains(permit.id) else {
            return .rejected(code: "permit_replayed", reason: "单次执行授权已被使用，拒绝重放。")
        }
        let expectedSig = CryptoUtilities.hmacSHA256Hex(key: permitSigningKey, message: permit.signingPayload)
        guard CryptoUtilities.constantTimeEqual(expectedSig, permit.signatureHex) else {
            return .rejected(code: "permit_signature_invalid", reason: "执行授权签名校验失败。")
        }

        consumedPermitIDs.insert(permit.id)
        return .valid
    }

    // MARK: - Private Validation Helpers

    private struct ParamValidationFailure: Error {
        let risk: RiskLevel
        let code: String
        let reason: String
    }

    private func validateAndClassify(
        operation: String,
        rawParams: [String: JSONValue]
    ) -> Result<(params: [String: JSONValue], targetResource: String, risk: RiskLevel, title: String, impact: String), ParamValidationFailure> {
        switch operation {
        case "device.info":
            guard rawParams.isEmpty else {
                return .failure(.init(risk: .p0ReadOnly, code: "unknown_parameters", reason: "device.info 不接受额外参数。"))
            }
            return .success(([:], "device.info", .p0ReadOnly, "读取设备信息", "只读查询当前系统版本、Build 与运行环境"))

        case "settings.get":
            guard Set(rawParams.keys) == ["setting"], let setting = rawParams["setting"]?.stringValue else {
                return .failure(.init(risk: .p0ReadOnly, code: "invalid_parameters", reason: "settings.get 仅接受唯一字符串参数 setting。"))
            }
            guard Self.allSupportedSettings.contains(setting) else {
                return .failure(.init(risk: .p3Forbidden, code: "unsupported_setting", reason: "不支持的设置项：\(setting)"))
            }
            return .success((["setting": .string(setting)], "settings.\(setting)", .p0ReadOnly, "读取系统设置 \(setting)", "只读查询 \(setting)"))

        case "settings.set":
            guard Set(rawParams.keys) == ["setting", "value"], let setting = rawParams["setting"]?.stringValue else {
                return .failure(.init(risk: .p1Reversible, code: "invalid_parameters", reason: "settings.set 仅接受 setting 与 value 两个参数。"))
            }
            if Self.readOnlySettings.contains(setting) {
                return .failure(.init(risk: .p3Forbidden, code: "read_only_setting", reason: "\(setting) 为只读设置，禁止执行写入操作（Spec §8.4）。"))
            }
            if Self.writableFractionSettings.contains(setting) {
                guard let val = rawParams["value"]?.doubleValue, val.isFinite, val >= 0.0, val <= 1.0 else {
                    return .failure(.init(risk: .p1Reversible, code: "value_out_of_range", reason: "\(setting) 参数必须在 0.0 到 1.0 之间。"))
                }
                let rounded = (val * 1000.0).rounded() / 1000.0
                let pct = Int((rounded * 100.0).rounded())
                let label = setting == "brightness" ? "屏幕亮度" : "媒体音量"
                return .success((
                    ["setting": .string(setting), "value": .number(rounded)],
                    "settings.\(setting)",
                    .p1Reversible,
                    "调整\(label)至 \(pct)%",
                    "将本机\(label)调整为 \(pct)%（值 \(rounded)），并在写入后执行独立回读验证。"
                ))
            }
            if Self.writableBooleanSettings.contains(setting) {
                guard let boolVal = rawParams["value"]?.boolValue else {
                    return .failure(.init(risk: .p1Reversible, code: "invalid_boolean_value", reason: "\(setting) 需要布尔值 true 或 false。"))
                }
                let label = setting == "low_power" ? "低电量模式" : "方向锁定"
                return .success((
                    ["setting": .string(setting), "value": .bool(boolVal)],
                    "settings.\(setting)",
                    .p1Reversible,
                    "\(boolVal ? "开启" : "关闭")\(label)",
                    "将\(label)设为 \(boolVal ? "开启" : "关闭") 并执行回读验证。"
                ))
            }
            return .failure(.init(risk: .p3Forbidden, code: "unsupported_setting", reason: "不允许写入设置项：\(setting)"))

        case "weather.current", "weather.forecast":
            let allowed: Set<String> = operation == "weather.forecast"
                ? ["latitude", "longitude", "units", "timezone", "days"]
                : ["latitude", "longitude", "units", "timezone"]
            guard Set(rawParams.keys).isSubset(of: allowed),
                  let lat = rawParams["latitude"]?.doubleValue, lat.isFinite, (-90.0...90.0).contains(lat),
                  let lon = rawParams["longitude"]?.doubleValue, lon.isFinite, (-180.0...180.0).contains(lon) else {
                return .failure(.init(risk: .p0ReadOnly, code: "invalid_weather_params", reason: "天气查询需要合法的经纬度坐标。"))
            }
            if let days = rawParams["days"]?.intValue, !(1...7).contains(days) {
                return .failure(.init(risk: .p0ReadOnly, code: "invalid_days", reason: "天气预报天数必须在 1 到 7 之间。"))
            }
            return .success((rawParams, operation, .p0ReadOnly, "查询天气", "使用经纬度查询天气信息"))

        case "alarms.list", "calendar.list", "reminders.lists":
            guard rawParams.isEmpty else {
                return .failure(.init(risk: .p0ReadOnly, code: "unknown_parameters", reason: "\(operation) 不接受额外参数。"))
            }
            return .success(([:], operation, .p0ReadOnly, "读取 \(operation)", "只读查询 \(operation)"))

        case "alarms.create":
            let allowed: Set<String> = ["hour", "minute", "title"]
            guard Set(rawParams.keys).isSubset(of: allowed),
                  let hour = rawParams["hour"]?.intValue, (0...23).contains(hour),
                  let minute = rawParams["minute"]?.intValue, (0...59).contains(minute) else {
                return .failure(.init(risk: .p2Sensitive, code: "invalid_alarm_time", reason: "创建闹钟需要有效的 hour (0..23) 与 minute (0..59)。"))
            }
            let title = rawParams["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "闹钟"
            guard !title.isEmpty, title.count <= 64 else {
                return .failure(.init(risk: .p2Sensitive, code: "invalid_alarm_title", reason: "闹钟标题长度须为 1..64 字符。"))
            }
            let timeStr = String(format: "%02d:%02d", hour, minute)
            return .success((
                ["hour": .integer(Int64(hour)), "minute": .integer(Int64(minute)), "title": .string(title)],
                "alarms.create",
                .p2Sensitive,
                "创建 \(timeStr) 闹钟「\(title)」",
                "修改系统闹钟，新增 \(timeStr)「\(title)」并回读确认。"
            ))

        case "alarms.set_enabled":
            guard Set(rawParams.keys) == ["alarm_id", "enabled"],
                  let alarmID = rawParams["alarm_id"]?.stringValue, !alarmID.isEmpty,
                  let enabled = rawParams["enabled"]?.boolValue else {
                return .failure(.init(risk: .p2Sensitive, code: "invalid_alarm_params", reason: "alarms.set_enabled 需要明确的 alarm_id 和 enabled。"))
            }
            return .success((
                ["alarm_id": .string(alarmID), "enabled": .bool(enabled)],
                "alarm:\(alarmID)",
                .p2Sensitive,
                "\(enabled ? "开启" : "关闭")闹钟 \(alarmID)",
                "修改指定闹钟开关并回读验证。"
            ))

        case "alarms.update", "alarms.delete":
            guard let alarmID = rawParams["alarm_id"]?.stringValue, !alarmID.isEmpty else {
                return .failure(.init(risk: .p2Sensitive, code: "missing_alarm_id", reason: "\(operation) 必须指定明确的 alarm_id。"))
            }
            return .success((rawParams, "alarm:\(alarmID)", .p2Sensitive, "\(operation) (\(alarmID))", "修改或删除指定闹钟 \(alarmID)"))

        case "calendar.events":
            let allowed: Set<String> = ["calendar_id", "start", "end", "limit", "offset"]
            guard Set(rawParams.keys).isSubset(of: allowed),
                  let start = rawParams["start"]?.stringValue, !start.isEmpty,
                  let end = rawParams["end"]?.stringValue, !end.isEmpty else {
                return .failure(.init(risk: .p0ReadOnly, code: "invalid_calendar_params", reason: "calendar.events 需要明确的起止时间范围 start 与 end。"))
            }
            let target = rawParams["calendar_id"]?.stringValue.map { "calendar:\($0)" } ?? "calendar.events"
            return .success((rawParams, target, .p0ReadOnly, "查询日历事件", "读取指定时间范围内的日历日程"))

        case "calendar.event_create":
            let allowed: Set<String> = ["calendar_id", "title", "start", "end", "notes"]
            guard Set(rawParams.keys).isSubset(of: allowed),
                  let calID = rawParams["calendar_id"]?.stringValue, !calID.isEmpty,
                  let title = rawParams["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty, title.count <= 128,
                  let start = rawParams["start"]?.stringValue, !start.isEmpty,
                  let end = rawParams["end"]?.stringValue, !end.isEmpty else {
                return .failure(.init(risk: .p2Sensitive, code: "invalid_event_params", reason: "创建日程需要 calendar_id、title (1..128)、start 与 end。"))
            }
            if let notes = rawParams["notes"]?.stringValue, notes.count > 1024 {
                return .failure(.init(risk: .p2Sensitive, code: "notes_too_long", reason: "日程备注不得超过 1024 字符。"))
            }
            return .success((rawParams, "calendar:\(calID)", .p2Sensitive, "创建日程「\(title)」", "在日历 \(calID) 中创建日程（\(start) ~ \(end)）并回读验证。"))

        case "calendar.event_delete":
            guard Set(rawParams.keys) == ["event_id"],
                  let eventID = rawParams["event_id"]?.stringValue, !eventID.isEmpty else {
                return .failure(.init(risk: .p2Sensitive, code: "missing_event_id", reason: "删除日程必须指定唯一 event_id。"))
            }
            return .success((rawParams, "event:\(eventID)", .p2Sensitive, "删除日程 \(eventID)", "从日历中永久删除指定日程并回读确认。"))

        case "reminders.list":
            let allowed: Set<String> = ["list_id"]
            guard Set(rawParams.keys).isSubset(of: allowed) else {
                return .failure(.init(risk: .p0ReadOnly, code: "unknown_parameters", reason: "reminders.list 仅支持可选 list_id 参数。"))
            }
            let target = rawParams["list_id"]?.stringValue.map { "reminder_list:\($0)" } ?? "reminders.list"
            return .success((rawParams, target, .p0ReadOnly, "查询提醒事项", "只读查询提醒事项列表"))

        case "reminders.create":
            guard Set(rawParams.keys) == ["list_id", "title"],
                  let listID = rawParams["list_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !listID.isEmpty,
                  let title = rawParams["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty, title.count <= 128 else {
                return .failure(.init(risk: .p2Sensitive, code: "invalid_reminder_create", reason: "创建提醒事项必须明确指定 list_id 与 title (1..128 字符)。"))
            }
            return .success((
                ["list_id": .string(listID), "title": .string(title)],
                "reminder_list:\(listID)",
                .p2Sensitive,
                "向清单 \(listID) 添加提醒「\(title)」",
                "向指定提醒清单 \(listID) 写入新条目「\(title)」，并在写入后执行独立回读验证。"
            ))

        case "reminders.update":
            guard Set(rawParams.keys) == ["reminder_id", "title"],
                  let remID = rawParams["reminder_id"]?.stringValue, !remID.isEmpty,
                  let title = rawParams["title"]?.stringValue, !title.isEmpty, title.count <= 128 else {
                return .failure(.init(risk: .p2Sensitive, code: "invalid_reminder_update", reason: "更新提醒事项需要 reminder_id 与 title。"))
            }
            return .success((rawParams, "reminder:\(remID)", .p2Sensitive, "重命名提醒 \(remID)", "修改提醒标题并回读确认。"))

        case "reminders.complete", "reminders.delete":
            guard Set(rawParams.keys) == ["reminder_id"],
                  let remID = rawParams["reminder_id"]?.stringValue, !remID.isEmpty else {
                return .failure(.init(risk: .p2Sensitive, code: "missing_reminder_id", reason: "\(operation) 必须明确指定 reminder_id。"))
            }
            let verb = operation == "reminders.complete" ? "标记完成" : "删除"
            return .success((rawParams, "reminder:\(remID)", .p2Sensitive, "\(verb)提醒 \(remID)", "对指定提醒事项 \(remID) 执行\(verb)并回读确认。"))

        case "files.list", "files.read":
            let allowed: Set<String> = operation == "files.list" ? ["path", "limit", "include_hidden"] : ["path", "max_bytes"]
            guard Set(rawParams.keys).isSubset(of: allowed),
                  let path = rawParams["path"]?.stringValue, path.hasPrefix("/"), !path.contains(".."), !path.contains("\0") else {
                return .failure(.init(risk: .p3Forbidden, code: "invalid_file_path", reason: "文件路径非法或包含越界序列。"))
            }
            let resolvedTarget = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
            let inAuthorizedRoot = authorizedFileRoots.contains { root in
                let realRoot = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
                return resolvedTarget == realRoot || resolvedTarget.hasPrefix(realRoot + "/")
            }
            guard inAuthorizedRoot else {
                return .failure(.init(risk: .p3Forbidden, code: "unauthorized_file_path", reason: "路径 \(path) 不在用户已授权的文件目录白名单内（Spec §8.4, §27.3）。"))
            }
            return .success((rawParams, "file:\(resolvedTarget)", .p0ReadOnly, "读取授权目录文件", "在已授权目录范围内执行只读文件访问"))

        default:
            return .failure(.init(risk: .p3Forbidden, code: "unsupported_operation", reason: "不支持的操作：\(operation)"))
        }
    }

    public func findValidPreAuthorization(
        operation: String,
        targetResource: String,
        params: [String: JSONValue],
        requireAllowWhileLocked: Bool,
        now: Date = Date()
    ) async -> PreAuthorizationRule? {
        let rules = (try? await store.listPreAuthorizations(includeRevoked: false)) ?? []
        for rule in rules {
            guard !rule.revoked,
                  rule.deviceID == deviceID,
                  rule.operation == operation,
                  rule.targetResource == targetResource,
                  rule.expiresAt > now else {
                continue
            }
            if requireAllowWhileLocked && !rule.allowWhileLocked {
                continue
            }
            // Check weekday & active hour window in rule's configured timezone (Spec §17.6)
            let tz = TimeZone(identifier: rule.timeZoneIdentifier) ?? TimeZone.current
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = tz
            if let allowedWeekdays = rule.activeWeekdays, !allowedWeekdays.isEmpty {
                let weekday = calendar.component(.weekday, from: now)
                if !allowedWeekdays.contains(weekday) { continue }
            }
            let hour = calendar.component(.hour, from: now)
            if rule.activeStartHour <= rule.activeEndHour {
                if hour < rule.activeStartHour || hour >= rule.activeEndHour { continue }
            } else {
                if hour < rule.activeStartHour && hour >= rule.activeEndHour { continue }
            }

            // Parameter bounds check
            if let numVal = params["value"]?.doubleValue {
                if let minV = rule.minNumericValue, numVal < minV - 1e-9 { continue }
                if let maxV = rule.maxNumericValue, numVal > maxV + 1e-9 { continue }
            }
            if let boolVal = params["value"]?.boolValue, let allowedBools = rule.allowedBoolValues {
                if !allowedBools.contains(boolVal) { continue }
            }

            // Daily execution rate cap
            let todayCount = (try? await store.countAuditExecutionsToday(operation: operation, targetResource: targetResource)) ?? 0
            if todayCount >= rule.maxExecutionsPerDay {
                continue
            }

            return rule
        }
        return nil
    }

    private func recordAudit(taskID: String?, category: String, action: String, decision: String, detail: String) async {
        let event = AuditEventRecord(
            taskID: taskID,
            category: category,
            action: action,
            decision: decision,
            actor: "policy_engine",
            detail: SecretRedactor.redact(detail)
        )
        try? await store.appendAuditEvent(event)
    }
}
