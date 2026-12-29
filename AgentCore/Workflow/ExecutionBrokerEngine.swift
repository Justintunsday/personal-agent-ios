import Foundation
import PersonalAgentContracts
import PersonalAgentPlatform
import PersonalAgentAdapters

/// Restricted Execution Broker Engine powering `agent-execd` (Spec §5.1, §6.1, §8.1, §17.7).
/// - Validates every execution request independently: tool allowlist, parameter normalization,
///   cryptographic single-use permit (signature, generation, expiry, replay guard, parameter binding),
///   and capability registry compatibility.
/// - NEVER accepts arbitrary shell commands or raw executable paths.
/// - NEVER automatically switches backends on permission denial, system refusal, or unknown write outcome (Spec §8.1).
public actor ExecutionBrokerEngine {
    private let policyEngine: PolicyEngine
    private let capabilityRegistry: CapabilityRegistry
    private let appleAdapter: AppleFrameworksAdapter
    private let controlAdapter: ControlAPIAdapter
    private let store: SQLiteStore

    public init(
        policyEngine: PolicyEngine,
        capabilityRegistry: CapabilityRegistry,
        appleAdapter: AppleFrameworksAdapter,
        controlAdapter: ControlAPIAdapter,
        store: SQLiteStore
    ) {
        self.policyEngine = policyEngine
        self.capabilityRegistry = capabilityRegistry
        self.appleAdapter = appleAdapter
        self.controlAdapter = controlAdapter
        self.store = store
    }

    public func execute(_ request: BrokerExecuteRequest) async -> ExecutionReceipt {
        let toolCallID = UUID().uuidString

        // 1. Strict allowlist re-verification inside broker (defense in depth!)
        guard PolicyEngine.allowedPhase1Operations.contains(request.operation) else {
            return rejectedReceipt(
                toolCallID: toolCallID,
                request: request,
                reason: "broker_tool_not_allowlisted"
            )
        }

        // 2. Canonicalize parameters and verify mandatory cryptographic single-use permit (Spec §17.7)
        let canonicalJSON: String
        do {
            canonicalJSON = try JSONValue.object(request.parameters).canonicalJSONString()
        } catch {
            return rejectedReceipt(toolCallID: toolCallID, request: request, reason: "broker_param_encoding_failed")
        }

        guard let permit = request.permit else {
            return rejectedReceipt(toolCallID: toolCallID, request: request, reason: "broker_missing_single_use_permit")
        }

        let permitStatus = await policyEngine.validateAndConsumePermit(
            permit,
            expectedTaskID: request.taskID,
            expectedOperation: request.operation,
            expectedNormalizedParamsJSON: canonicalJSON
        )
        if case .rejected(let code, let reason) = permitStatus {
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: request.taskID,
                category: "broker_security",
                action: request.operation,
                decision: "rejected_\(code)",
                actor: "agent-execd",
                detail: reason
            ))
            return rejectedReceipt(toolCallID: toolCallID, request: request, reason: "\(code): \(reason)")
        }

        // 3. Re-check capability registry before executing
        let subSetting = request.parameters["setting"]?.stringValue
        let capability = await capabilityRegistry.lookup(operation: request.operation, subSetting: subSetting)
        if let capability {
            if capability.flags.unsupported || !capability.flags.implemented {
                return unavailableReceipt(toolCallID: toolCallID, request: request, backend: capability.key.backend, reason: capability.reason ?? "capability_unsupported")
            }
            if !capability.flags.deviceVerified && !request.allowDiagnosticUnverified && request.operation != "device.info" {
                return unavailableReceipt(toolCallID: toolCallID, request: request, backend: capability.key.backend, reason: "capability_unverified_on_target_build")
            }
        }

        // 4. Execute via single authorized backend (Spec §8.1 priority; NO silent fallback on error/unknown/denial)
        let selectedBackend = capability?.key.backend ?? (request.operation == "device.info" ? .localCore : .controlAPI)
        var toolCall = ToolCallRecord(
            id: toolCallID,
            taskID: request.taskID,
            requestID: request.requestID,
            operation: request.operation,
            normalizedParamsJSON: canonicalJSON,
            permitID: permit.id,
            backend: selectedBackend,
            status: .partial
        )

        let receipt: ExecutionReceipt
        switch request.operation {
        case "device.info":
            receipt = appleAdapter.readDeviceInfo(requestID: request.requestID, toolCallID: toolCallID)

        case "calendar.events":
            let fmt = ISO8601DateFormatter()
            let start = request.parameters["start"]?.stringValue.flatMap { fmt.date(from: $0) } ?? Date()
            let end = request.parameters["end"]?.stringValue.flatMap { fmt.date(from: $0) } ?? Date().addingTimeInterval(86400)
            receipt = appleAdapter.queryCalendarEvents(start: start, end: end, requestID: request.requestID, toolCallID: toolCallID)

        case "reminders.list":
            receipt = appleAdapter.queryReminders(requestID: request.requestID, toolCallID: toolCallID)

        case "alarms.list":
            if selectedBackend == .applePublicFramework {
                receipt = appleAdapter.queryAssistantAlarms(requestID: request.requestID, toolCallID: toolCallID)
            } else {
                receipt = await controlAdapter.invoke(
                    operation: request.operation,
                    parameters: request.parameters,
                    requestID: request.requestID,
                    toolCallID: toolCallID
                )
            }

        case "settings.get", "settings.set", "weather.current", "weather.forecast":
            receipt = await controlAdapter.invoke(
                operation: request.operation,
                parameters: request.parameters,
                requestID: request.requestID,
                toolCallID: toolCallID
            )

        default:
            receipt = unavailableReceipt(toolCallID: toolCallID, request: request, backend: selectedBackend, reason: "no_adapter_registered")
        }

        toolCall.status = receipt.status
        toolCall.completedAt = Date()
        try? await store.saveToolCallAndReceipt(toolCall: toolCall, receipt: receipt)
        try? await store.appendAuditEvent(AuditEventRecord(
            taskID: request.taskID,
            category: "tool_execution",
            action: request.operation,
            decision: receipt.status == .verified ? "executed" : "outcome_\(receipt.status.rawValue)",
            actor: "agent-execd",
            detail: "target=\(permit.targetResource) source=\(receipt.source) status=\(receipt.status.rawValue) verification=\(receipt.verificationStatus.rawValue)"
        ))
        return receipt
    }

    private func rejectedReceipt(toolCallID: String, request: BrokerExecuteRequest, reason: String) -> ExecutionReceipt {
        ExecutionReceipt(
            toolCallID: toolCallID,
            requestID: request.requestID,
            operation: request.operation,
            backend: .localCore,
            status: .error,
            verificationStatus: .failed,
            completeForScope: false,
            source: "agent-execd",
            reason: reason,
            executionLocality: .localDevice
        )
    }

    private func unavailableReceipt(toolCallID: String, request: BrokerExecuteRequest, backend: CapabilityBackend, reason: String) -> ExecutionReceipt {
        ExecutionReceipt(
            toolCallID: toolCallID,
            requestID: request.requestID,
            operation: request.operation,
            backend: backend,
            status: .unavailable,
            verificationStatus: .unavailable,
            completeForScope: false,
            source: "agent-execd",
            reason: reason,
            executionLocality: .localDevice
        )
    }
}
