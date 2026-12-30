import Foundation
import PersonalAgentContracts
import PersonalAgentPlatform
import PersonalAgentAdapters

/// Broker execution abstraction allowing `agentd` to dispatch either to an isolated out-of-process
/// `agent-execd` via authenticated IPC (production) or in-process `ExecutionBrokerEngine` (unit tests).
public protocol ExecutionBrokerProtocol: Sendable {
    func execute(_ request: BrokerExecuteRequest) async -> ExecutionReceipt
}

/// Restricted Execution Broker Engine powering `agent-execd` (Spec §5.1, §6.1, §8.1, §17.7).
/// - Validates every execution request independently: tool allowlist, parameter normalization,
///   cryptographic single-use permit (signature, generation, expiry, replay guard, parameter binding),
///   and capability registry compatibility.
/// - NEVER accepts arbitrary shell commands or raw executable paths.
/// - NEVER automatically switches backends on permission denial, system refusal, or unknown write outcome (Spec §8.1).
public actor ExecutionBrokerEngine: ExecutionBrokerProtocol {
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
        let localCoreExemptOps: Set<String> = ["device.info", "files.list", "files.read"]
        if let capability {
            if capability.flags.unsupported || !capability.flags.implemented {
                return unavailableReceipt(toolCallID: toolCallID, request: request, backend: capability.key.backend, reason: capability.reason ?? "capability_unsupported")
            }
            if !capability.flags.deviceVerified && !request.allowDiagnosticUnverified && !localCoreExemptOps.contains(request.operation) {
                return unavailableReceipt(toolCallID: toolCallID, request: request, backend: capability.key.backend, reason: "capability_unverified_on_target_build")
            }
        }

        // 4. Execute via single authorized backend (Spec §8.1 priority; NO silent fallback on error/unknown/denial)
        let selectedBackend = capability?.key.backend ?? (localCoreExemptOps.contains(request.operation) ? .localCore : .controlAPI)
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

        case "files.list", "files.read":
            let roots = await policyEngine.getAuthorizedFileRoots()
            receipt = executeBoundedLocalFileOperation(
                operation: request.operation,
                parameters: request.parameters,
                authorizedRoots: roots,
                requestID: request.requestID,
                toolCallID: toolCallID
            )

        case "calendar.list":
            if selectedBackend == .applePublicFramework {
                receipt = appleAdapter.listCalendars(requestID: request.requestID, toolCallID: toolCallID)
            } else {
                receipt = await controlAdapter.invoke(operation: request.operation, parameters: request.parameters, requestID: request.requestID, toolCallID: toolCallID)
            }

        case "calendar.events":
            if selectedBackend == .applePublicFramework {
                let fmt = ISO8601DateFormatter()
                let start = request.parameters["start"]?.stringValue.flatMap { fmt.date(from: $0) } ?? Date()
                let end = request.parameters["end"]?.stringValue.flatMap { fmt.date(from: $0) } ?? Date().addingTimeInterval(86400)
                receipt = appleAdapter.queryCalendarEvents(start: start, end: end, requestID: request.requestID, toolCallID: toolCallID)
            } else {
                receipt = await controlAdapter.invoke(operation: request.operation, parameters: request.parameters, requestID: request.requestID, toolCallID: toolCallID)
            }

        case "calendar.event_create", "calendar.event_delete":
            if selectedBackend == .applePublicFramework {
                receipt = appleAdapter.mutateCalendar(operation: request.operation, parameters: request.parameters, requestID: request.requestID, toolCallID: toolCallID)
            } else {
                receipt = await controlAdapter.invoke(operation: request.operation, parameters: request.parameters, requestID: request.requestID, toolCallID: toolCallID)
            }

        case "reminders.lists", "reminders.list":
            if selectedBackend == .applePublicFramework {
                receipt = appleAdapter.queryReminders(requestID: request.requestID, toolCallID: toolCallID)
            } else {
                receipt = await controlAdapter.invoke(operation: request.operation, parameters: request.parameters, requestID: request.requestID, toolCallID: toolCallID)
            }

        case "reminders.create", "reminders.update", "reminders.complete", "reminders.delete":
            if selectedBackend == .applePublicFramework {
                receipt = appleAdapter.mutateReminder(operation: request.operation, parameters: request.parameters, requestID: request.requestID, toolCallID: toolCallID)
            } else {
                receipt = await controlAdapter.invoke(operation: request.operation, parameters: request.parameters, requestID: request.requestID, toolCallID: toolCallID)
            }

        case "alarms.list":
            if selectedBackend == .applePublicFramework {
                receipt = await appleAdapter.queryAssistantAlarms(requestID: request.requestID, toolCallID: toolCallID)
            } else {
                receipt = await controlAdapter.invoke(operation: request.operation, parameters: request.parameters, requestID: request.requestID, toolCallID: toolCallID)
            }

        case "alarms.create", "alarms.update", "alarms.set_enabled", "alarms.delete":
            if selectedBackend == .applePublicFramework {
                receipt = await appleAdapter.mutateAssistantAlarm(
                    operation: request.operation,
                    parameters: request.parameters,
                    requestID: request.requestID,
                    toolCallID: toolCallID
                )
            } else {
                receipt = await controlAdapter.invoke(operation: request.operation, parameters: request.parameters, requestID: request.requestID, toolCallID: toolCallID)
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

    /// Defense-in-depth bounded read-only file executor (Spec §8.4, §27.3).
    /// Re-verifies canonical resolved paths against `authorizedRoots` to block symlink escapes and traversal.
    private func executeBoundedLocalFileOperation(
        operation: String,
        parameters: [String: JSONValue],
        authorizedRoots: [String],
        requestID: String,
        toolCallID: String
    ) -> ExecutionReceipt {
        guard let rawPath = parameters["path"]?.stringValue, rawPath.hasPrefix("/"), !rawPath.contains(".."), !rawPath.contains("\0") else {
            return ExecutionReceipt(
                toolCallID: toolCallID, requestID: requestID, operation: operation, backend: .localCore,
                status: .error, verificationStatus: .failed, completeForScope: false,
                source: "agent-execd-fs", reason: "broker_invalid_file_path", executionLocality: .localDevice
            )
        }
        let targetURL = URL(fileURLWithPath: rawPath).standardizedFileURL.resolvingSymlinksInPath()
        let realTarget = targetURL.path
        let allowed = authorizedRoots.contains { root in
            let realRoot = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
            return realTarget == realRoot || realTarget.hasPrefix(realRoot + "/")
        }
        guard allowed else {
            return ExecutionReceipt(
                toolCallID: toolCallID, requestID: requestID, operation: operation, backend: .localCore,
                status: .error, verificationStatus: .failed, completeForScope: false,
                source: "agent-execd-fs", reason: "broker_unauthorized_file_root_escape", executionLocality: .localDevice
            )
        }

        let fm = FileManager.default
        if operation == "files.list" {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: realTarget, isDirectory: &isDir), isDir.boolValue else {
                return ExecutionReceipt(
                    toolCallID: toolCallID, requestID: requestID, operation: operation, backend: .localCore,
                    status: .unavailable, verificationStatus: .unavailable, completeForScope: false,
                    source: "agent-execd-fs", reason: "directory_not_found", executionLocality: .localDevice
                )
            }
            let maxEntries = min(200, max(1, parameters["limit"]?.intValue ?? 50))
            let includeHidden = parameters["include_hidden"]?.boolValue ?? false
            do {
                let rawNames = try fm.contentsOfDirectory(atPath: realTarget).sorted()
                let filtered = includeHidden ? rawNames : rawNames.filter { !$0.hasPrefix(".") }
                var entries: [JSONValue] = []
                for name in filtered.prefix(maxEntries) {
                    let childPath = targetURL.appendingPathComponent(name).resolvingSymlinksInPath().path
                    // Exclude symlinks pointing outside authorized roots
                    let childAllowed = authorizedRoots.contains { root in
                        let realRoot = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
                        return childPath == realRoot || childPath.hasPrefix(realRoot + "/")
                    }
                    guard childAllowed else { continue }
                    let attrs = try? fm.attributesOfItem(atPath: childPath)
                    let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                    let isSubDir = (attrs?[.type] as? FileAttributeType) == .typeDirectory
                    entries.append(.object([
                        "name": .string(name),
                        "path": .string(childPath),
                        "is_directory": .bool(isSubDir),
                        "size_bytes": .integer(size)
                    ]))
                }
                return ExecutionReceipt(
                    toolCallID: toolCallID, requestID: requestID, operation: operation, backend: .localCore,
                    status: .verified, verificationStatus: .hostTested, completeForScope: filtered.count <= maxEntries,
                    source: "agent-execd-fs",
                    payload: [
                        "path": .string(realTarget),
                        "count": .integer(Int64(entries.count)),
                        "entries": .array(entries)
                    ],
                    executionLocality: .localDevice
                )
            } catch {
                return ExecutionReceipt(
                    toolCallID: toolCallID, requestID: requestID, operation: operation, backend: .localCore,
                    status: .error, verificationStatus: .failed, completeForScope: false,
                    source: "agent-execd-fs", reason: "list_failed: \(error.localizedDescription)", executionLocality: .localDevice
                )
            }
        } else {
            // files.read (capped at 64 KiB, UTF-8 safe preview, secret redaction warning if embedded secrets exist)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: realTarget, isDirectory: &isDir), !isDir.boolValue else {
                return ExecutionReceipt(
                    toolCallID: toolCallID, requestID: requestID, operation: operation, backend: .localCore,
                    status: .unavailable, verificationStatus: .unavailable, completeForScope: false,
                    source: "agent-execd-fs", reason: "file_not_found_or_is_directory", executionLocality: .localDevice
                )
            }
            let maxBytes = min(65_536, max(256, parameters["max_bytes"]?.intValue ?? 16_384))
            do {
                let handle = try FileHandle(forReadingFrom: targetURL)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: maxBytes + 1) ?? Data()
                let truncated = data.count > maxBytes
                let slice = truncated ? data.prefix(maxBytes) : data
                let rawContent = String(decoding: slice, as: UTF8.self)
                let containsSecret = SecretRedactor.detectEmbeddedSecretReason(in: rawContent) != nil
                let safeContent = SecretRedactor.redact(rawContent)
                return ExecutionReceipt(
                    toolCallID: toolCallID, requestID: requestID, operation: operation, backend: .localCore,
                    status: .verified, verificationStatus: .hostTested, completeForScope: !truncated,
                    source: "agent-execd-fs",
                    payload: [
                        "path": .string(realTarget),
                        "bytes_read": .integer(Int64(slice.count)),
                        "truncated": .bool(truncated),
                        "secrets_redacted": .bool(containsSecret),
                        "content": .string(safeContent)
                    ],
                    executionLocality: .localDevice
                )
            } catch {
                return ExecutionReceipt(
                    toolCallID: toolCallID, requestID: requestID, operation: operation, backend: .localCore,
                    status: .error, verificationStatus: .failed, completeForScope: false,
                    source: "agent-execd-fs", reason: "read_failed: \(error.localizedDescription)", executionLocality: .localDevice
                )
            }
        }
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
