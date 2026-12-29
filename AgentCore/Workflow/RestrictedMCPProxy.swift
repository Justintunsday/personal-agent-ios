import Foundation
import PersonalAgentContracts
import PersonalAgentPlatform

/// Restricted Local MCP Proxy for specialized executors (`OpenCode CLI`, Spec §6.3 & §11.3).
/// - Exposes ONLY explicitly allowlisted local capabilities.
/// - Hard-blocks shell/bash/exec, raw IRB credentials, keychain, arbitrary file writes, and server-mode escalation.
/// - Routes every permitted tool call through authoritative `PolicyEngine` -> `ExecutionBrokerProtocol`.
/// - NEVER auto-executes state-changing writes: P1/P2 write proposals pause with a persisted `ApprovalRequestRecord`
///   requiring explicit user confirmation in the local iOS UI.
public actor RestrictedMCPProxy {
    public static let hardBlockedTools: Set<String> = [
        "bash",
        "shell",
        "sh",
        "zsh",
        "exec",
        "eval",
        "sudo",
        "root",
        "opencode.server",
        "irb.credentials",
        "irb.raw_hid",
        "keychain.read",
        "keychain.write",
        "files.write",
        "files.delete",
        "network.raw",
        "system.reboot",
        "system.respring"
    ]

    private static let forbiddenToolSubstrings: [String] = [
        "bash", "shell", "exec", "sudo", "keychain", "password", "passcode",
        "credential", "secret", "raw_hid", "dlopen", "dylib", "eval", "reboot", "respring"
    ]

    private let policyEngine: PolicyEngine
    private let capabilityRegistry: CapabilityRegistry
    private let broker: any ExecutionBrokerProtocol
    private let store: SQLiteStore
    private let allowedToolSubset: Set<String>

    public init(
        policyEngine: PolicyEngine,
        capabilityRegistry: CapabilityRegistry,
        broker: any ExecutionBrokerProtocol,
        store: SQLiteStore,
        allowedToolSubset: Set<String> = PolicyEngine.allowedPhase1Operations
    ) {
        self.policyEngine = policyEngine
        self.capabilityRegistry = capabilityRegistry
        self.broker = broker
        self.store = store
        self.allowedToolSubset = allowedToolSubset.intersection(PolicyEngine.allowedPhase1Operations)
    }

    public func listAllowedTools() -> [String] {
        allowedToolSubset
            .filter { !Self.isHardBlockedTool($0) }
            .sorted()
    }

    public static func isHardBlockedTool(_ toolName: String) -> Bool {
        let lower = toolName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty { return true }
        if hardBlockedTools.contains(lower) { return true }
        return forbiddenToolSubstrings.contains(where: { lower.contains($0) })
    }

    public func handleCall(
        _ request: RestrictedMCPCallRequest,
        conversationID: String
    ) async -> RestrictedMCPCallResponse {
        guard request.jsonrpc == "2.0" else {
            return RestrictedMCPCallResponse(
                id: request.id,
                allowed: false,
                errorCode: "invalid_jsonrpc_version",
                message: "仅接受 JSON-RPC 2.0 请求。"
            )
        }
        guard request.method == "tools/call" else {
            return RestrictedMCPCallResponse(
                id: request.id,
                allowed: false,
                errorCode: "unsupported_mcp_method",
                message: "受限 MCP 网关不支持方法：\(request.method)"
            )
        }

        let toolName = request.toolName.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Hard-block forbidden tools & anything outside restricted allowlist (Spec §6.3, §11.3)
        guard !Self.isHardBlockedTool(toolName), allowedToolSubset.contains(toolName) else {
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: request.taskID,
                category: "mcp_security",
                action: toolName,
                decision: "blocked_mcp_tool_forbidden",
                actor: "restricted_mcp_proxy",
                detail: "Blocked forbidden/non-allowlisted MCP tool call from specialized executor"
            ))
            return RestrictedMCPCallResponse(
                id: request.id,
                allowed: false,
                errorCode: "mcp_tool_forbidden",
                message: "受限 MCP 网关已拒绝禁止或未授权工具调用：\(toolName)"
            )
        }

        // 2. Route through authoritative PolicyEngine (NEVER allow OpenCode to bypass user confirmation!)
        let proposal = ActionProposal(
            messageID: request.id,
            intent: "OpenCode restricted MCP tool request",
            targetCapability: toolName,
            parameters: request.arguments
        )
        let subSetting = request.arguments["setting"]?.stringValue
        let capability = await capabilityRegistry.lookup(operation: toolName, subSetting: subSetting)
        let decision = await policyEngine.evaluateActionProposal(
            proposal: proposal,
            taskID: request.taskID,
            capability: capability,
            explicitUserApprovalID: nil,
            allowDiagnosticUnverified: request.allowDiagnosticUnverified
        )

        switch decision {
        case .deny(_, let code, let reason):
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: request.taskID,
                category: "mcp_security",
                action: toolName,
                decision: "denied_\(code)",
                actor: "restricted_mcp_proxy",
                detail: reason
            ))
            return RestrictedMCPCallResponse(
                id: request.id,
                allowed: false,
                errorCode: code,
                message: reason
            )

        case .requireApproval(let risk, let normalizedParams, let targetResource, let title, let impact):
            let paramsJSON = (try? JSONValue.object(normalizedParams).canonicalJSONString()) ?? "{}"
            let approval = ApprovalRequestRecord(
                taskID: request.taskID,
                conversationID: conversationID,
                operation: toolName,
                targetResource: targetResource,
                normalizedParamsJSON: paramsJSON,
                riskLevel: risk,
                title: "[OpenCode 提案] \(title)",
                impactDescription: "\(impact)（来自受限 MCP 执行器，必须经用户显式确认后方可由 agent-execd 执行）",
                expiresAt: Date().addingTimeInterval(300)
            )
            try? await store.upsertApproval(approval)
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: request.taskID,
                category: "mcp_approval",
                action: toolName,
                decision: "approval_required",
                actor: "restricted_mcp_proxy",
                detail: "approval_id=\(approval.id) risk=\(risk.rawValue) target=\(targetResource)"
            ))
            return RestrictedMCPCallResponse(
                id: request.id,
                allowed: false,
                requiresApproval: true,
                approvalID: approval.id,
                errorCode: "approval_required",
                message: "写入操作 \(toolName) 已暂停并创建待确认请求（\(approval.id)），需用户在 iOS 端明确确认后方可执行。"
            )

        case .allow(_, let permit, let normalizedParams, _):
            let brokerReq = BrokerExecuteRequest(
                requestID: request.id,
                taskID: request.taskID,
                operation: toolName,
                parameters: normalizedParams,
                permit: permit,
                allowDiagnosticUnverified: request.allowDiagnosticUnverified
            )
            let receipt = await broker.execute(brokerReq)
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: request.taskID,
                category: "mcp_execution",
                action: toolName,
                decision: "executed_\(receipt.status.rawValue)",
                actor: "restricted_mcp_proxy",
                detail: "tool_call_id=\(receipt.toolCallID) backend=\(receipt.backend.rawValue)"
            ))
            let message = receipt.reason ?? "受限 MCP 工具 \(toolName) 已执行（状态：\(receipt.status.rawValue)）。"
            return RestrictedMCPCallResponse(
                id: request.id,
                allowed: true,
                requiresApproval: false,
                message: message,
                receipt: receipt
            )
        }
    }
}
