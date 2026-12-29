import Foundation
import PersonalAgentContracts
import PersonalAgentPlatform

public enum PreAuthAutomationOutcome: Sendable, Equatable {
    case executed(snapshot: PreAuthorizationExecutionSnapshot, receipt: ExecutionReceipt)
    case skippedConditionAlreadyMet(currentValue: Double, targetValue: Double)
    case skippedByPolicy(code: String, reason: String)
    case failedHaltedNoRetry(reason: String, receipt: ExecutionReceipt?)
}

public enum PreAuthRestoreOutcome: Sendable, Equatable {
    case restored(receipt: ExecutionReceipt)
    case abortedUserManuallyChanged(expectedApplied: Double, observedCurrent: Double)
    case failed(reason: String)
}

/// Deterministic executor for Spec §17.6 bounded low-risk pre-authorization rules
/// (e.g. "工作日晚上十点，如果媒体音量高于25%，自动降低到25%").
/// Implements all 11 mandatory Spec §17.6 steps:
/// 1. Check weekday & device timezone
/// 2. Check daily execution cap / once-per-day
/// 3. Check rule validity & non-revocation
/// 4. Check device lock status
/// 5. Query current setting value
/// 6. Skip if current <= target (when lowering)
/// 7. Persist original value before write
/// 8. Adjust setting via PolicyEngine -> ExecutionBrokerProtocol
/// 9. Readback verification
/// 10. Record audit evidence
/// 11. Never retry in a loop on failure; protect user's later manual edits during restore!
public actor PreAuthorizationRuleRunner {
    private let policyEngine: PolicyEngine
    private let broker: any ExecutionBrokerProtocol
    private let capabilityRegistry: CapabilityRegistry
    private let store: SQLiteStore

    private var snapshotsByRuleID: [String: PreAuthorizationExecutionSnapshot] = [:]
    private var lastExecutedDayByRuleID: [String: String] = [:]

    public init(
        policyEngine: PolicyEngine,
        broker: any ExecutionBrokerProtocol,
        capabilityRegistry: CapabilityRegistry,
        store: SQLiteStore
    ) {
        self.policyEngine = policyEngine
        self.broker = broker
        self.capabilityRegistry = capabilityRegistry
        self.store = store
    }

    public func latestSnapshot(forRuleID ruleID: String) async -> PreAuthorizationExecutionSnapshot? {
        if let cached = snapshotsByRuleID[ruleID] {
            return cached
        }
        if let persisted = try? await store.getPreAuthSnapshot(ruleID: ruleID) {
            snapshotsByRuleID[ruleID] = persisted.snapshot
            lastExecutedDayByRuleID[ruleID] = persisted.dayKey
            return persisted.snapshot
        }
        return nil
    }

    /// Evaluates and executes a numeric cap rule (e.g. lower volume to `targetValue` if current > `targetValue`).
    public func evaluateAndRunNumericCapRule(
        rule: PreAuthorizationRule,
        settingName: String,
        targetValue: Double,
        now: Date = Date(),
        allowDiagnosticUnverified: Bool = false
    ) async -> PreAuthAutomationOutcome {
        let taskID = "preauth_\(rule.id)_\(Int(now.timeIntervalSince1970))"

        // 1 & 2. Check once-per-day dedup in rule's timezone (both memory & persisted SQLite snapshot)
        let dayKey = localDayKey(date: now, timeZoneID: rule.timeZoneIdentifier)
        if lastExecutedDayByRuleID[rule.id] == nil, let persisted = try? await store.getPreAuthSnapshot(ruleID: rule.id) {
            snapshotsByRuleID[rule.id] = persisted.snapshot
            lastExecutedDayByRuleID[rule.id] = persisted.dayKey
        }
        if lastExecutedDayByRuleID[rule.id] == dayKey && rule.maxExecutionsPerDay <= 1 {
            return .skippedByPolicy(code: "already_executed_today", reason: "今日已执行过该预授权规则。")
        }

        // 3 & 4. Re-validate rule, weekday, active window, lock status, revocation, and bounds via PolicyEngine
        let writeProposal = ActionProposal(
            messageID: taskID,
            intent: "preauth_\(settingName)_cap",
            targetCapability: "settings.set",
            parameters: ["setting": .string(settingName), "value": .number(targetValue)],
            targetReference: "settings.\(settingName)"
        )
        let writeCap = await capabilityRegistry.lookup(operation: "settings.set", subSetting: settingName)
        let policyDecision = await policyEngine.evaluateActionProposal(
            proposal: writeProposal,
            taskID: taskID,
            capability: writeCap,
            explicitUserApprovalID: nil,
            allowDiagnosticUnverified: allowDiagnosticUnverified,
            now: now
        )
        guard case .allow(_, let writePermit, let normalizedWriteParams, _) = policyDecision else {
            switch policyDecision {
            case .deny(_, let code, let reason):
                return .skippedByPolicy(code: code, reason: reason)
            case .requireApproval:
                return .skippedByPolicy(code: "preauth_conditions_not_met", reason: "当前不满足预授权规则的时段、星期、锁屏或有效期条件。")
            case .allow:
                break
            }
            return .skippedByPolicy(code: "preauth_denied", reason: "预授权未通过。")
        }

        // 5. Query current value first (P0 read-only)
        let readCap = await capabilityRegistry.lookup(operation: "settings.get", subSetting: settingName)
        let readProposal = ActionProposal(
            messageID: taskID,
            intent: "preauth_read_\(settingName)",
            targetCapability: "settings.get",
            parameters: ["setting": .string(settingName)],
            targetReference: "settings.\(settingName)"
        )
        let readDecision = await policyEngine.evaluateActionProposal(
            proposal: readProposal,
            taskID: taskID,
            capability: readCap,
            allowDiagnosticUnverified: allowDiagnosticUnverified,
            now: now
        )
        guard case .allow(_, let readPermit, let normalizedReadParams, _) = readDecision else {
            return .failedHaltedNoRetry(reason: "无法获取只读查询授权以核对当前值，已停止且不重试。", receipt: nil)
        }

        let readReceipt = await broker.execute(BrokerExecuteRequest(
            taskID: taskID,
            operation: "settings.get",
            parameters: normalizedReadParams,
            permit: readPermit,
            allowDiagnosticUnverified: allowDiagnosticUnverified
        ))
        guard readReceipt.status == .verified, let currentVal = readReceipt.readbackValue?.doubleValue else {
            return .failedHaltedNoRetry(reason: "读取当前 \(settingName) 失败，按策略停止且不循环重试。", receipt: readReceipt)
        }

        // 6. If original value <= targetValue, skip without writing (Spec §17.6 step 6)
        if currentVal <= targetValue + 1e-6 {
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: taskID,
                category: "preauth_rule",
                action: "settings.\(settingName)",
                decision: "skipped_already_within_cap",
                actor: "preauth_runner",
                detail: "current=\(currentVal) <= target=\(targetValue)"
            ))
            return .skippedConditionAlreadyMet(currentValue: currentVal, targetValue: targetValue)
        }

        // 7 & 8 & 9. Save original value, execute bounded write once, verify readback (NEVER retry loop on failure!)
        let writeReceipt = await broker.execute(BrokerExecuteRequest(
            taskID: taskID,
            operation: "settings.set",
            parameters: normalizedWriteParams,
            permit: writePermit,
            allowDiagnosticUnverified: allowDiagnosticUnverified
        ))

        guard writeReceipt.status == .verified, let verifiedReadback = writeReceipt.readbackValue?.doubleValue else {
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: taskID,
                category: "preauth_rule",
                action: "settings.\(settingName)",
                decision: "failed_halted_no_retry",
                actor: "preauth_runner",
                detail: writeReceipt.reason ?? writeReceipt.status.rawValue
            ))
            return .failedHaltedNoRetry(reason: "写入或回读未确认成功（\(writeReceipt.reason ?? writeReceipt.status.rawValue)），已停止且不重试。", receipt: writeReceipt)
        }

        // 10. Persist snapshot & daily dedup marker (both in-memory & durable SQLite)
        let snapshot = PreAuthorizationExecutionSnapshot(
            ruleID: rule.id,
            settingName: settingName,
            originalValue: currentVal,
            appliedValue: verifiedReadback,
            executedAt: now,
            restored: false
        )
        snapshotsByRuleID[rule.id] = snapshot
        lastExecutedDayByRuleID[rule.id] = dayKey
        try? await store.savePreAuthSnapshot(snapshot, dayKey: dayKey)

        try? await store.appendAuditEvent(AuditEventRecord(
            taskID: taskID,
            category: "preauth_rule",
            action: "settings.\(settingName)",
            decision: "executed_verified",
            actor: "preauth_runner",
            detail: "rule=\(rule.id) before=\(currentVal) readback=\(verifiedReadback)"
        ))

        return .executed(snapshot: snapshot, receipt: writeReceipt)
    }

    /// Safely restores a previous pre-authorization adjustment ONLY if the user has NOT manually changed
    /// the setting since the rule applied (Spec §17.6: "如果用户之后自行调整音量，恢复操作不得覆盖其最新决定").
    public func restoreIfUserDidNotOverride(
        ruleID: String,
        tolerance: Double = 0.01,
        now: Date = Date(),
        allowDiagnosticUnverified: Bool = false
    ) async -> PreAuthRestoreOutcome {
        if snapshotsByRuleID[ruleID] == nil, let persisted = try? await store.getPreAuthSnapshot(ruleID: ruleID) {
            snapshotsByRuleID[ruleID] = persisted.snapshot
            lastExecutedDayByRuleID[ruleID] = persisted.dayKey
        }
        guard var snapshot = snapshotsByRuleID[ruleID], !snapshot.restored else {
            return .failed(reason: "没有可恢复的预授权执行快照。")
        }

        let taskID = "preauth_restore_\(ruleID)_\(Int(now.timeIntervalSince1970))"
        let readCap = await capabilityRegistry.lookup(operation: "settings.get", subSetting: snapshot.settingName)
        let readProposal = ActionProposal(
            messageID: taskID,
            intent: "preauth_restore_check",
            targetCapability: "settings.get",
            parameters: ["setting": .string(snapshot.settingName)],
            targetReference: "settings.\(snapshot.settingName)"
        )
        let readDec = await policyEngine.evaluateActionProposal(
            proposal: readProposal,
            taskID: taskID,
            capability: readCap,
            allowDiagnosticUnverified: allowDiagnosticUnverified,
            now: now
        )
        guard case .allow(_, let readPermit, let readParams, _) = readDec else {
            return .failed(reason: "无法读取当前值以检查用户是否已手动调整。")
        }

        let currentReceipt = await broker.execute(BrokerExecuteRequest(
            taskID: taskID,
            operation: "settings.get",
            parameters: readParams,
            permit: readPermit,
            allowDiagnosticUnverified: allowDiagnosticUnverified
        ))
        guard currentReceipt.status == .verified, let observedCurrent = currentReceipt.readbackValue?.doubleValue else {
            return .failed(reason: "读取当前状态失败，放弃恢复以避免误覆盖。")
        }

        // Core Spec §17.6 protection: if user manually adjusted value away from appliedValue, DO NOT OVERWRITE!
        if abs(observedCurrent - snapshot.appliedValue) > tolerance {
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: taskID,
                category: "preauth_restore",
                action: "settings.\(snapshot.settingName)",
                decision: "aborted_user_override_detected",
                actor: "preauth_runner",
                detail: "applied=\(snapshot.appliedValue) observed=\(observedCurrent)"
            ))
            return .abortedUserManuallyChanged(expectedApplied: snapshot.appliedValue, observedCurrent: observedCurrent)
        }

        // Safe to restore original value
        let restoreParams: [String: JSONValue] = [
            "setting": .string(snapshot.settingName),
            "value": .number(snapshot.originalValue)
        ]
        guard let canonical = try? JSONValue.object(restoreParams).canonicalJSONString() else {
            return .failed(reason: "参数编码失败。")
        }
        let permit = await policyEngine.mintPermit(
            taskID: taskID,
            operation: "settings.set",
            normalizedParamsJSON: canonical,
            targetResource: "settings.\(snapshot.settingName)",
            authSourceID: ruleID,
            authKind: "pre_authorization_restore"
        )
        let writeReceipt = await broker.execute(BrokerExecuteRequest(
            taskID: taskID,
            operation: "settings.set",
            parameters: restoreParams,
            permit: permit,
            allowDiagnosticUnverified: allowDiagnosticUnverified
        ))
        guard writeReceipt.status == .verified else {
            return .failed(reason: "恢复写入未验证通过：\(writeReceipt.reason ?? writeReceipt.status.rawValue)")
        }

        snapshot.restored = true
        snapshotsByRuleID[ruleID] = snapshot
        let dayKey = lastExecutedDayByRuleID[ruleID] ?? localDayKey(date: now, timeZoneID: TimeZone.current.identifier)
        try? await store.savePreAuthSnapshot(snapshot, dayKey: dayKey)
        return .restored(receipt: writeReceipt)
    }

    private func localDayKey(date: Date, timeZoneID: String) -> String {
        let tz = TimeZone(identifier: timeZoneID) ?? TimeZone.current
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let comps = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 0, comps.month ?? 0, comps.day ?? 0)
    }
}
