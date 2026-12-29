import Foundation
import PersonalAgentContracts
import PersonalAgentCore

/// Authenticated IPC client implementing `ExecutionBrokerProtocol` so `agentd` can dispatch
/// tool executions across a real process boundary to `agent-execd` (Spec §6.1, §6.3).
public struct RemoteIPCExecutionBroker: ExecutionBrokerProtocol {
    private let client: UnixDomainSocketIPCClient

    public init(socketPath: String, sharedSecret: Data, clientName: String = "agentd") {
        self.client = UnixDomainSocketIPCClient(
            socketPath: socketPath,
            clientName: clientName,
            sharedSecret: sharedSecret
        )
    }

    public func execute(_ request: BrokerExecuteRequest) async -> ExecutionReceipt {
        do {
            let response: BrokerExecuteResponse = try await client.call(.executeTool, payload: request)
            return response.receipt
        } catch {
            // Spec §15.2: IPC drop during execution may leave write outcome unknown -> NEVER auto-retry!
            return ExecutionReceipt(
                toolCallID: UUID().uuidString,
                requestID: request.requestID,
                operation: request.operation,
                backend: .localCore,
                status: .partial,
                verificationStatus: .partial,
                completeForScope: false,
                source: "agentd-ipc-to-execd",
                reason: "broker_ipc_error_outcome_unknown: \(error.localizedDescription)",
                payload: ["outcome_unknown": .bool(true)],
                executionLocality: .localDevice
            )
        }
    }
}
