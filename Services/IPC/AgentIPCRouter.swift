import Foundation
import PersonalAgentContracts
import PersonalAgentCore

/// Routes authenticated IPC requests to `AgentOrchestrator` (all 16 Spec §6.5 methods)
/// and `ExecutionBrokerEngine` (`ExecuteTool`).
public enum AgentIPCRouter {
    private static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }

    public static func makeDaemonHandler(
        orchestrator: AgentOrchestrator,
        allowDiagnosticUnverified: Bool = false
    ) -> UnixDomainSocketIPCServer.RequestHandler {
        return { request, _ in
            let decoder = makeDecoder()
            let encoder = makeEncoder()

            func encodeOK<T: Encodable>(_ value: T) -> IPCResponseEnvelope {
                do {
                    let json = String(decoding: try encoder.encode(value), as: UTF8.self)
                    return IPCResponseEnvelope(requestID: request.requestID, ok: true, payloadJSON: json)
                } catch {
                    return IPCResponseEnvelope(
                        requestID: request.requestID,
                        ok: false,
                        error: IPCErrorPayload(code: "encoding_error", message: error.localizedDescription)
                    )
                }
            }

            func fail(_ error: Error) -> IPCResponseEnvelope {
                if let ipcErr = error as? IPCErrorPayload {
                    return IPCResponseEnvelope(requestID: request.requestID, ok: false, error: ipcErr)
                }
                return IPCResponseEnvelope(
                    requestID: request.requestID,
                    ok: false,
                    error: IPCErrorPayload(code: "internal_error", message: SecretRedactor.redact(error.localizedDescription))
                )
            }

            let payloadData = Data(request.payloadJSON.utf8)

            do {
                switch request.method {
                case .submitMessage:
                    let dto = try decoder.decode(SubmitMessageRequest.self, from: payloadData)
                    return encodeOK(try await orchestrator.submitMessage(dto, allowDiagnosticUnverified: allowDiagnosticUnverified))

                case .subscribeEvents:
                    let dto = try decoder.decode(SubscribeEventsRequest.self, from: payloadData)
                    return encodeOK(await orchestrator.subscribeEvents(dto))

                case .getConversation:
                    let dto = try decoder.decode(GetConversationRequest.self, from: payloadData)
                    return encodeOK(try await orchestrator.getConversation(dto))

                case .listConversations:
                    let dto = try decoder.decode(ListConversationsRequest.self, from: payloadData)
                    return encodeOK(try await orchestrator.listConversations(dto))

                case .getTask:
                    let dto = try decoder.decode(GetTaskRequest.self, from: payloadData)
                    return encodeOK(try await orchestrator.getTask(dto))

                case .listTasks:
                    let dto = try decoder.decode(ListTasksRequest.self, from: payloadData)
                    return encodeOK(try await orchestrator.listTasks(dto))

                case .cancelTask:
                    let dto = try decoder.decode(CancelTaskRequest.self, from: payloadData)
                    return encodeOK(try await orchestrator.cancelTask(dto))

                case .approveAction:
                    let dto = try decoder.decode(ApprovalDecisionRequest.self, from: payloadData)
                    return encodeOK(try await orchestrator.approveAction(dto))

                case .rejectAction:
                    let dto = try decoder.decode(ApprovalDecisionRequest.self, from: payloadData)
                    return encodeOK(try await orchestrator.rejectAction(dto))

                case .getCapabilities:
                    let dto = try decoder.decode(GetCapabilitiesRequest.self, from: payloadData)
                    return encodeOK(await orchestrator.getCapabilities(dto))

                case .getMemory:
                    let dto = try decoder.decode(GetMemoryRequest.self, from: payloadData)
                    return encodeOK(try await orchestrator.getMemory(dto))

                case .updateMemory:
                    let dto = try decoder.decode(UpdateMemoryRequest.self, from: payloadData)
                    return encodeOK(try await orchestrator.updateMemory(dto))

                case .deleteMemory:
                    let dto = try decoder.decode(DeleteMemoryRequest.self, from: payloadData)
                    return encodeOK(try await orchestrator.deleteMemory(dto))

                case .getPermissions:
                    return encodeOK(try await orchestrator.getPermissions())

                case .revokePermission:
                    let dto = try decoder.decode(RevokePermissionRequest.self, from: payloadData)
                    return encodeOK(try await orchestrator.revokePermission(dto))

                case .getDiagnostics:
                    return encodeOK(await orchestrator.getDiagnostics())

                case .reconcileTask:
                    let dto = try decoder.decode(ReconcileTaskRequest.self, from: payloadData)
                    return encodeOK(try await orchestrator.reconcileTask(dto))

                case .createPreAuthorization:
                    let dto = try decoder.decode(PreAuthorizationRule.self, from: payloadData)
                    return encodeOK(try await orchestrator.createPreAuthorization(dto))

                case .executeTool:
                    return IPCResponseEnvelope(
                        requestID: request.requestID,
                        ok: false,
                        error: IPCErrorPayload(code: "forbidden_on_agentd", message: "ExecuteTool must only be served by agent-execd, never exposed directly to UI clients")
                    )

                case .handshake, .authenticate:
                    return IPCResponseEnvelope(
                        requestID: request.requestID,
                        ok: false,
                        error: IPCErrorPayload(code: "unexpected_dispatch", message: "Handshake/Authenticate handled by transport")
                    )
                }
            } catch {
                return fail(error)
            }
        }
    }

    public static func makeBrokerHandler(broker: ExecutionBrokerEngine) -> UnixDomainSocketIPCServer.RequestHandler {
        return { request, _ in
            let decoder = makeDecoder()
            let encoder = makeEncoder()
            guard request.method == .executeTool else {
                return IPCResponseEnvelope(
                    requestID: request.requestID,
                    ok: false,
                    error: IPCErrorPayload(code: "method_not_allowed", message: "agent-execd only accepts ExecuteTool")
                )
            }
            do {
                let dto = try decoder.decode(BrokerExecuteRequest.self, from: Data(request.payloadJSON.utf8))
                let receipt = await broker.execute(dto)
                let json = String(decoding: try encoder.encode(BrokerExecuteResponse(receipt: receipt)), as: UTF8.self)
                return IPCResponseEnvelope(requestID: request.requestID, ok: true, payloadJSON: json)
            } catch {
                return IPCResponseEnvelope(
                    requestID: request.requestID,
                    ok: false,
                    error: IPCErrorPayload(code: "broker_decode_error", message: error.localizedDescription)
                )
            }
        }
    }
}
