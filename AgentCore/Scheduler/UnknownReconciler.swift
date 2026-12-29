import Foundation
import PersonalAgentContracts
import PersonalAgentPlatform
import PersonalAgentAdapters

/// Result of Spec §15.2 read-only reconciliation for an `Unknown` task.
public struct ReconciliationOutcome: Sendable, Equatable {
    public let task: TaskRecord
    public let readOnlyReceipt: ExecutionReceipt?
    public let pendingApproval: ApprovalRequestRecord?
    public let pendingProposalForResubmit: ActionProposal?
    public let summary: String

    public init(
        task: TaskRecord,
        readOnlyReceipt: ExecutionReceipt? = nil,
        pendingApproval: ApprovalRequestRecord? = nil,
        pendingProposalForResubmit: ActionProposal? = nil,
        summary: String
    ) {
        self.task = task
        self.readOnlyReceipt = readOnlyReceipt
        self.pendingApproval = pendingApproval
        self.pendingProposalForResubmit = pendingProposalForResubmit
        self.summary = summary
    }
}

/// Read-only Reconciliation Engine for `Unknown` tasks implementing Spec §15.2:
/// 1. Inspect the interrupted mutating tool call from persistent `tool_calls`.
/// 2. Run ONLY a read-only probe against the target state (NEVER auto-retry mutating writes!).
/// 3. If confirmed achieved -> `Unknown -> Verifying -> Succeeded`.
/// 4. If confirmed unchanged -> `Unknown -> AwaitingApproval` with a fresh approval request so the user decides whether to re-submit or cancel.
/// 5. If probe unavailable/ambiguous -> remain in `Unknown` and report honestly.
public actor UnknownReconciler {
    private let store: SQLiteStore
    private let scheduler: TaskScheduler
    private let policyEngine: PolicyEngine
    private let capabilityRegistry: CapabilityRegistry
    private let broker: any ExecutionBrokerProtocol
    private let eventBus: AgentEventBus

    public init(
        store: SQLiteStore,
        scheduler: TaskScheduler,
        policyEngine: PolicyEngine,
        capabilityRegistry: CapabilityRegistry,
        broker: any ExecutionBrokerProtocol,
        eventBus: AgentEventBus
    ) {
        self.store = store
        self.scheduler = scheduler
        self.policyEngine = policyEngine
        self.capabilityRegistry = capabilityRegistry
        self.broker = broker
        self.eventBus = eventBus
    }

    public func reconcile(
        taskID: String,
        allowDiagnosticUnverified: Bool = false
    ) async throws -> ReconciliationOutcome {
        guard let task = try await store.getTask(id: taskID) else {
            throw IPCErrorPayload(code: "task_not_found", message: "未找到任务 \(taskID)")
        }
        guard task.state == .unknown else {
            return ReconciliationOutcome(
                task: task,
                summary: "任务当前处于 \(task.state.rawValue) 状态，无需执行 Unknown 只读核对。"
            )
        }

        // Inspect persisted tool calls (survives daemon restarts!)
        let calls = try await store.listToolCalls(taskID: taskID)
        guard let targetCall = calls.last else {
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: taskID,
                category: "reconcile_unknown",
                action: "none",
                decision: "kept_unknown_no_tool_call",
                actor: "unknown_reconciler",
                detail: "No persisted tool_call record found for Unknown task"
            ))
            return ReconciliationOutcome(
                task: task,
                summary: "未找到可核对的底层工具调用记录，任务保持 Unknown 状态，不会自动重试。"
            )
        }

        let params = decodeParams(from: targetCall.normalizedParamsJSON)
        guard let probe = buildReadOnlyProbe(for: targetCall.operation, params: params) else {
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: taskID,
                category: "reconcile_unknown",
                action: targetCall.operation,
                decision: "kept_unknown_no_probe",
                actor: "unknown_reconciler",
                detail: "Operation has no deterministic read-only verification probe"
            ))
            return ReconciliationOutcome(
                task: task,
                summary: "操作 \(targetCall.operation) 暂无可用的只读状态核对接口，任务保持 Unknown，请人工确认实际结果后再决定。"
            )
        }

        // Execute strictly READ-ONLY probe via PolicyEngine -> Broker (ZERO mutating calls!)
        let subSetting = probe.parameters["setting"]?.stringValue
        let capability = await capabilityRegistry.lookup(operation: probe.operation, subSetting: subSetting)
        let probeProposal = ActionProposal(
            messageID: task.initiatingMessageID,
            intent: "reconcile_unknown_readonly_probe",
            targetCapability: probe.operation,
            parameters: probe.parameters,
            targetReference: probe.targetReference
        )
        let policyDecision = await policyEngine.evaluateActionProposal(
            proposal: probeProposal,
            taskID: taskID,
            capability: capability,
            explicitUserApprovalID: nil,
            allowDiagnosticUnverified: allowDiagnosticUnverified
        )

        guard case .allow(_, let permit, let normalizedProbeParams, _) = policyDecision else {
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: taskID,
                category: "reconcile_unknown",
                action: probe.operation,
                decision: "kept_unknown_probe_not_allowed",
                actor: "unknown_reconciler",
                detail: "Read-only probe blocked by policy or unverified capability"
            ))
            return ReconciliationOutcome(
                task: task,
                summary: "无法执行只读核对（\(probe.operation) 未获许可或未验收），任务保持 Unknown，绝不盲目重试写入。"
            )
        }

        let probeReceipt = await broker.execute(BrokerExecuteRequest(
            taskID: taskID,
            operation: probe.operation,
            parameters: normalizedProbeParams,
            permit: permit,
            allowDiagnosticUnverified: allowDiagnosticUnverified
        ))

        guard probeReceipt.status == .verified else {
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: taskID,
                category: "reconcile_unknown",
                action: probe.operation,
                decision: "kept_unknown_probe_unavailable",
                actor: "unknown_reconciler",
                detail: probeReceipt.reason ?? probeReceipt.status.rawValue
            ))
            return ReconciliationOutcome(
                task: task,
                readOnlyReceipt: probeReceipt,
                summary: "只读核对探针 \(probe.operation) 返回 \(probeReceipt.status.rawValue)（\(probeReceipt.reason ?? "unavailable")），无法确认写入结果，任务保持 Unknown。"
            )
        }

        let evaluation = evaluateProbeMatch(
            mutatingOperation: targetCall.operation,
            mutatingParams: params,
            probeReceipt: probeReceipt
        )

        switch evaluation {
        case .confirmedAchieved(let detail):
            _ = try await scheduler.transition(taskID: taskID, to: .verifying, summary: "只读核对正在确认结果")
            let succeededTask = try await scheduler.transition(
                taskID: taskID,
                to: .succeeded,
                summary: "经只读核对确认目标状态已达成：\(detail)",
                eventMessage: "Reconciled Unknown -> Succeeded via read-only probe \(probe.operation)"
            )
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: taskID,
                category: "reconcile_unknown",
                action: targetCall.operation,
                decision: "reconciled_succeeded",
                actor: "unknown_reconciler",
                detail: detail
            ))
            return ReconciliationOutcome(
                task: succeededTask,
                readOnlyReceipt: probeReceipt,
                summary: "只读核对确认目标状态已生效（\(detail)），任务状态已更新为 Succeeded。"
            )

        case .confirmedUnchanged(let detail):
            // Spec §15.2: NEVER auto-retry mutating write! Move Unknown -> AwaitingApproval so user explicitly decides.
            let targetResource = probe.targetReference ?? targetCall.operation
            let risk: RiskLevel = targetCall.operation == "settings.set" ? .p1Reversible : .p2Sensitive
            let approval = ApprovalRequestRecord(
                taskID: taskID,
                conversationID: task.conversationID,
                operation: targetCall.operation,
                targetResource: targetResource,
                normalizedParamsJSON: targetCall.normalizedParamsJSON,
                riskLevel: risk,
                title: "重新确认执行：\(targetCall.operation)",
                impactDescription: "只读核对显示原操作尚未生效（\(detail)）。按安全规范绝不自动重试，请你确认是否重新提交，或拒绝以取消。",
                expiresAt: Date().addingTimeInterval(300)
            )
            try await store.upsertApproval(approval)

            let awaitingTask = try await scheduler.transition(
                taskID: taskID,
                to: .awaitingApproval,
                summary: "只读核对未见变更，等待你决定是否重新提交",
                eventMessage: "Reconciled Unknown -> AwaitingApproval (unchanged; zero auto-retry)"
            )
            await eventBus.publish(
                kind: .approvalRequired,
                conversationID: task.conversationID,
                taskID: taskID,
                task: awaitingTask,
                approval: approval
            )
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: taskID,
                category: "reconcile_unknown",
                action: targetCall.operation,
                decision: "reconciled_unchanged_needs_approval",
                actor: "unknown_reconciler",
                detail: detail
            ))
            let proposal = ActionProposal(
                messageID: task.initiatingMessageID,
                intent: "user_reconfirmed_after_unknown_reconcile",
                targetCapability: targetCall.operation,
                parameters: params,
                targetReference: targetResource
            )
            return ReconciliationOutcome(
                task: awaitingTask,
                readOnlyReceipt: probeReceipt,
                pendingApproval: approval,
                pendingProposalForResubmit: proposal,
                summary: "只读核对确认目标状态尚未变更（\(detail)）。系统未自动重试，已生成新的确认卡片由你决定是否重新执行。"
            )

        case .inconclusive(let detail):
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: taskID,
                category: "reconcile_unknown",
                action: targetCall.operation,
                decision: "kept_unknown_inconclusive",
                actor: "unknown_reconciler",
                detail: detail
            ))
            return ReconciliationOutcome(
                task: task,
                readOnlyReceipt: probeReceipt,
                summary: "只读核对返回结果不足以明确判断（\(detail)），任务保持 Unknown。"
            )
        }
    }

    // MARK: - Private Read-Only Probe Mapping & State Matching

    private struct ReadOnlyProbe {
        let operation: String
        let parameters: [String: JSONValue]
        let targetReference: String?
    }

    private enum ProbeMatch {
        case confirmedAchieved(String)
        case confirmedUnchanged(String)
        case inconclusive(String)
    }

    private func buildReadOnlyProbe(for mutatingOp: String, params: [String: JSONValue]) -> ReadOnlyProbe? {
        switch mutatingOp {
        case "settings.set":
            guard let setting = params["setting"]?.stringValue else { return nil }
            return ReadOnlyProbe(operation: "settings.get", parameters: ["setting": .string(setting)], targetReference: "settings.\(setting)")

        case "reminders.create":
            let listID = params["list_id"]?.stringValue
            let p: [String: JSONValue] = listID.map { ["list_id": .string($0)] } ?? [:]
            return ReadOnlyProbe(operation: "reminders.list", parameters: p, targetReference: listID.map { "reminder_list:\($0)" })

        case "reminders.update", "reminders.complete", "reminders.delete":
            return ReadOnlyProbe(operation: "reminders.list", parameters: [:], targetReference: params["reminder_id"]?.stringValue.map { "reminder:\($0)" })

        case "calendar.event_create":
            guard let start = params["start"]?.stringValue, let end = params["end"]?.stringValue else { return nil }
            var p: [String: JSONValue] = ["start": .string(start), "end": .string(end)]
            if let calID = params["calendar_id"]?.stringValue { p["calendar_id"] = .string(calID) }
            return ReadOnlyProbe(operation: "calendar.events", parameters: p, targetReference: params["calendar_id"]?.stringValue.map { "calendar:\($0)" })

        case "alarms.create", "alarms.update", "alarms.set_enabled", "alarms.delete":
            return ReadOnlyProbe(operation: "alarms.list", parameters: [:], targetReference: params["alarm_id"]?.stringValue.map { "alarm:\($0)" })

        default:
            return nil
        }
    }

    private func evaluateProbeMatch(
        mutatingOperation: String,
        mutatingParams: [String: JSONValue],
        probeReceipt: ExecutionReceipt
    ) -> ProbeMatch {
        switch mutatingOperation {
        case "settings.set":
            let setting = mutatingParams["setting"]?.stringValue ?? ""
            guard let observed = probeReceipt.readbackValue else {
                return .inconclusive("missing_readback_value")
            }
            if setting == "brightness" || setting == "volume" {
                let tol = setting == "brightness" ? ControlAPIAdapter.brightnessTolerance : ControlAPIAdapter.volumeTolerance
                if let expected = mutatingParams["value"]?.doubleValue, let actual = observed.doubleValue {
                    if abs(actual - expected) <= tol + 1e-9 {
                        return .confirmedAchieved("\(setting)=\(actual)")
                    }
                    return .confirmedUnchanged("当前 \(setting)=\(actual)，预期 \(expected)")
                }
            } else if setting == "low_power" || setting == "orientation_lock" {
                if let expected = mutatingParams["value"]?.boolValue, let actual = observed.boolValue {
                    if actual == expected {
                        return .confirmedAchieved("\(setting)=\(actual)")
                    }
                    return .confirmedUnchanged("当前 \(setting)=\(actual)，预期 \(expected)")
                }
            }
            return .inconclusive("uncomparable_setting_value")

        case "reminders.create":
            guard let title = mutatingParams["title"]?.stringValue else { return .inconclusive("missing_title") }
            let items = probeReceipt.payload["reminders"]?.arrayValue ?? probeReceipt.payload["items"]?.arrayValue ?? []
            let found = items.contains { $0.objectValue?["title"]?.stringValue == title }
            return found
                ? .confirmedAchieved("清单中已存在提醒「\(title)」")
                : .confirmedUnchanged("清单中未找到提醒「\(title)」")

        case "reminders.complete":
            guard let remID = mutatingParams["reminder_id"]?.stringValue else { return .inconclusive("missing_reminder_id") }
            let items = probeReceipt.payload["reminders"]?.arrayValue ?? probeReceipt.payload["items"]?.arrayValue ?? []
            guard let match = items.first(where: { $0.objectValue?["reminder_id"]?.stringValue == remID }) else {
                return .inconclusive("reminder_not_in_list")
            }
            let completed = match.objectValue?["completed"]?.boolValue ?? false
            return completed ? .confirmedAchieved("提醒 \(remID) 已完成") : .confirmedUnchanged("提醒 \(remID) 仍为未完成")

        case "reminders.delete":
            guard let remID = mutatingParams["reminder_id"]?.stringValue else { return .inconclusive("missing_reminder_id") }
            let items = probeReceipt.payload["reminders"]?.arrayValue ?? probeReceipt.payload["items"]?.arrayValue ?? []
            let stillPresent = items.contains { $0.objectValue?["reminder_id"]?.stringValue == remID }
            return stillPresent ? .confirmedUnchanged("提醒 \(remID) 仍然存在") : .confirmedAchieved("提醒 \(remID) 已不存在")

        case "calendar.event_create":
            guard let title = mutatingParams["title"]?.stringValue else { return .inconclusive("missing_title") }
            let events = probeReceipt.payload["events"]?.arrayValue ?? []
            let found = events.contains { $0.objectValue?["title"]?.stringValue == title }
            return found ? .confirmedAchieved("日历中已存在日程「\(title)」") : .confirmedUnchanged("日历中未找到日程「\(title)」")

        case "alarms.create":
            guard let hour = mutatingParams["hour"]?.intValue, let minute = mutatingParams["minute"]?.intValue else {
                return .inconclusive("missing_alarm_time")
            }
            let alarms = probeReceipt.payload["alarms"]?.arrayValue ?? []
            let found = alarms.contains {
                $0.objectValue?["hour"]?.intValue == hour && $0.objectValue?["minute"]?.intValue == minute
            }
            let timeStr = String(format: "%02d:%02d", hour, minute)
            return found ? .confirmedAchieved("闹钟 \(timeStr) 已存在") : .confirmedUnchanged("未找到 \(timeStr) 闹钟")

        case "alarms.set_enabled":
            guard let alarmID = mutatingParams["alarm_id"]?.stringValue, let expected = mutatingParams["enabled"]?.boolValue else {
                return .inconclusive("missing_alarm_params")
            }
            let alarms = probeReceipt.payload["alarms"]?.arrayValue ?? []
            guard let match = alarms.first(where: { $0.objectValue?["alarm_id"]?.stringValue == alarmID }),
                  let actual = match.objectValue?["enabled"]?.boolValue else {
                return .inconclusive("alarm_not_found")
            }
            return actual == expected ? .confirmedAchieved("闹钟 \(alarmID) enabled=\(actual)") : .confirmedUnchanged("闹钟 \(alarmID) 当前 enabled=\(actual)")

        case "alarms.delete":
            guard let alarmID = mutatingParams["alarm_id"]?.stringValue else { return .inconclusive("missing_alarm_id") }
            let alarms = probeReceipt.payload["alarms"]?.arrayValue ?? []
            let stillPresent = alarms.contains { $0.objectValue?["alarm_id"]?.stringValue == alarmID }
            return stillPresent ? .confirmedUnchanged("闹钟 \(alarmID) 仍然存在") : .confirmedAchieved("闹钟 \(alarmID) 已删除")

        default:
            return .inconclusive("unsupported_operation")
        }
    }

    private func decodeParams(from json: String) -> [String: JSONValue] {
        guard let data = json.data(using: .utf8),
              let val = try? JSONDecoder().decode(JSONValue.self, from: data),
              let obj = val.objectValue else {
            return [:]
        }
        return obj
    }
}
