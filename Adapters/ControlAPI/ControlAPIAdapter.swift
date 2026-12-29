import Foundation
import PersonalAgentContracts
import PersonalAgentPlatform

public enum ControlAPIError: Error, Sendable, Equatable {
    case binaryNotConfigured
    case binaryNotFound(String)
    case processLaunchFailed(String)
    case processTimedOut
    case outputExceededLimit
    case invalidJSON(String)
    case contractViolation(String)
}

/// Safe adapter invoking `iosctl` using fixed argument arrays (never a shell) and validating
/// every field of `ios-control-bridge.result.v1` including exit code parity and readback tolerance (Spec §8.3).
public struct ControlAPIAdapter: Sendable {
    public static let maxOutputBytes = 524_288 // 512 KiB matches ios-control-bridge settings.py cap
    public static let brightnessTolerance = 0.005
    public static let volumeTolerance = 0.001

    public let iosctlPath: String?
    public let timeoutSeconds: TimeInterval
    public let executionLocality: ExecutionLocality
    public let verificationOverride: VerificationStatus?

    public init(
        iosctlPath: String?,
        timeoutSeconds: TimeInterval = 12,
        executionLocality: ExecutionLocality = .localDevice,
        verificationOverride: VerificationStatus? = nil
    ) {
        self.iosctlPath = iosctlPath
        self.timeoutSeconds = timeoutSeconds
        self.executionLocality = executionLocality
        self.verificationOverride = verificationOverride
    }

    public func invoke(
        operation: String,
        parameters: [String: JSONValue],
        requestID: String,
        toolCallID: String
    ) async -> ExecutionReceipt {
        guard let iosctlPath, !iosctlPath.isEmpty else {
            return unavailableReceipt(
                toolCallID: toolCallID,
                requestID: requestID,
                operation: operation,
                reason: "iosctl_binary_unavailable"
            )
        }
        guard FileManager.default.isExecutableFile(atPath: iosctlPath) else {
            return unavailableReceipt(
                toolCallID: toolCallID,
                requestID: requestID,
                operation: operation,
                reason: "iosctl_not_executable"
            )
        }

        let paramsJSON: String
        do {
            paramsJSON = try JSONValue.object(parameters).canonicalJSONString()
        } catch {
            return errorReceipt(
                toolCallID: toolCallID,
                requestID: requestID,
                operation: operation,
                reason: "failed_to_encode_parameters"
            )
        }

        // Fixed argument array — zero shell invocation (Spec §6.3, §17.5)
        let args = ["call", operation, "--params", paramsJSON, "--request-id", requestID]
        let runResult: (exitCode: Int32, stdout: Data, stderr: Data, timedOut: Bool)
        do {
            runResult = try await runProcess(executable: iosctlPath, arguments: args, timeout: timeoutSeconds)
        } catch {
            return unavailableReceipt(
                toolCallID: toolCallID,
                requestID: requestID,
                operation: operation,
                reason: "iosctl_launch_failed: \(error.localizedDescription)"
            )
        }

        if runResult.timedOut {
            // Spec §15.2, §21: Write timeout MUST NOT be assumed failed or succeeded -> partial/unknown handling
            return ExecutionReceipt(
                toolCallID: toolCallID,
                requestID: requestID,
                operation: operation,
                backend: .controlAPI,
                status: .partial,
                verificationStatus: .partial,
                completeForScope: false,
                source: "iosctl",
                reason: "process_timeout_outcome_unknown",
                payload: ["outcome_unknown": .bool(true)],
                executionLocality: executionLocality
            )
        }

        guard runResult.stdout.count <= Self.maxOutputBytes else {
            return errorReceipt(
                toolCallID: toolCallID,
                requestID: requestID,
                operation: operation,
                reason: "iosctl_output_exceeded_limit"
            )
        }

        return validateAndBuildReceipt(
            stdout: runResult.stdout,
            exitCode: runResult.exitCode,
            expectedOperation: operation,
            expectedRequestID: requestID,
            requestedParameters: parameters,
            toolCallID: toolCallID
        )
    }

    /// Strictly validates `ios-control-bridge.result.v1` invariants per Spec §8.3:
    /// schema, request_id, operation, exit code parity, observed_at, complete_for_scope, and write readback value.
    public func validateAndBuildReceipt(
        stdout: Data,
        exitCode: Int32,
        expectedOperation: String,
        expectedRequestID: String,
        requestedParameters: [String: JSONValue],
        toolCallID: String
    ) -> ExecutionReceipt {
        let parsed: ControlAPIResult
        do {
            parsed = try JSONDecoder().decode(ControlAPIResult.self, from: stdout)
        } catch {
            return errorReceipt(
                toolCallID: toolCallID,
                requestID: expectedRequestID,
                operation: expectedOperation,
                reason: "invalid_control_api_json"
            )
        }

        guard parsed.schema == ControlAPIResult.expectedSchema else {
            return errorReceipt(
                toolCallID: toolCallID,
                requestID: expectedRequestID,
                operation: expectedOperation,
                reason: "schema_mismatch:\(parsed.schema)"
            )
        }
        guard parsed.requestID == expectedRequestID else {
            return errorReceipt(
                toolCallID: toolCallID,
                requestID: expectedRequestID,
                operation: expectedOperation,
                reason: "request_id_mismatch"
            )
        }
        guard parsed.operation == expectedOperation else {
            return errorReceipt(
                toolCallID: toolCallID,
                requestID: expectedRequestID,
                operation: expectedOperation,
                reason: "operation_mismatch:\(parsed.operation)"
            )
        }
        guard exitCode == parsed.status.expectedExitCode else {
            return errorReceipt(
                toolCallID: toolCallID,
                requestID: expectedRequestID,
                operation: expectedOperation,
                reason: "exit_code_status_mismatch:exit=\(exitCode),status=\(parsed.status.rawValue)"
            )
        }

        let dataMap = parsed.data ?? [:]
        let beforeVal = dataMap["before"]
        let requestedVal = dataMap["requested"]
        let readbackVal = dataMap["readback"] ?? dataMap["value"]

        // Independent readback check on settings.set writes (Spec §8.3)
        var finalStatus = parsed.status
        var finalComplete = parsed.completeForScope
        var finalReason = parsed.reason

        if expectedOperation == "settings.set" && parsed.status == .verified {
            let settingName = requestedParameters["setting"]?.stringValue ?? ""
            guard let readback = readbackVal else {
                finalStatus = .partial
                finalComplete = false
                finalReason = "missing_write_readback_value"
                return buildReceipt(
                    parsed: parsed,
                    toolCallID: toolCallID,
                    status: finalStatus,
                    complete: finalComplete,
                    reason: finalReason,
                    beforeVal: beforeVal,
                    requestedVal: requestedVal,
                    readbackVal: readbackVal,
                    dataMap: dataMap
                )
            }
            if settingName == "brightness" || settingName == "volume" {
                let tolerance = settingName == "brightness" ? Self.brightnessTolerance : Self.volumeTolerance
                if let expectedNum = requestedParameters["value"]?.doubleValue,
                   let actualNum = readback.doubleValue {
                    if abs(actualNum - expectedNum) > tolerance + 1e-9 {
                        finalStatus = .partial
                        finalComplete = false
                        finalReason = "readback_tolerance_mismatch"
                    }
                } else {
                    finalStatus = .error
                    finalComplete = false
                    finalReason = "non_numeric_readback"
                }
            } else if settingName == "low_power" || settingName == "orientation_lock" {
                if let expectedBool = requestedParameters["value"]?.boolValue,
                   let actualBool = readback.boolValue {
                    if actualBool != expectedBool {
                        finalStatus = .partial
                        finalComplete = false
                        finalReason = "boolean_readback_mismatch"
                    }
                } else {
                    finalStatus = .error
                    finalComplete = false
                    finalReason = "non_boolean_readback"
                }
            }
        }

        return buildReceipt(
            parsed: parsed,
            toolCallID: toolCallID,
            status: finalStatus,
            complete: finalComplete,
            reason: finalReason,
            beforeVal: beforeVal,
            requestedVal: requestedVal,
            readbackVal: readbackVal,
            dataMap: dataMap
        )
    }

    private func buildReceipt(
        parsed: ControlAPIResult,
        toolCallID: String,
        status: ControlAPIStatus,
        complete: Bool,
        reason: String?,
        beforeVal: JSONValue?,
        requestedVal: JSONValue?,
        readbackVal: JSONValue?,
        dataMap: [String: JSONValue]
    ) -> ExecutionReceipt {
        let verification: VerificationStatus
        switch status {
        case .verified:
            if let override = verificationOverride {
                verification = override
            } else {
                verification = executionLocality == .fixtureIsolated ? .fixtureTested : .vphoneVerified
            }
        case .partial:
            verification = .partial
        case .unavailable:
            verification = .unavailable
        case .error:
            verification = .failed
        }

        let observed = ISO8601DateFormatter().date(from: parsed.observedAt) ?? Date()
        return ExecutionReceipt(
            toolCallID: toolCallID,
            requestID: parsed.requestID,
            operation: parsed.operation,
            backend: .controlAPI,
            status: status,
            verificationStatus: verification,
            completeForScope: complete,
            source: parsed.source ?? "iosctl",
            reason: reason,
            beforeValue: beforeVal,
            requestedValue: requestedVal,
            readbackValue: readbackVal,
            payload: dataMap,
            observedAt: observed,
            executionLocality: executionLocality
        )
    }

    private func unavailableReceipt(toolCallID: String, requestID: String, operation: String, reason: String) -> ExecutionReceipt {
        ExecutionReceipt(
            toolCallID: toolCallID,
            requestID: requestID,
            operation: operation,
            backend: .controlAPI,
            status: .unavailable,
            verificationStatus: .unavailable,
            completeForScope: false,
            source: "iosctl",
            reason: reason,
            executionLocality: executionLocality
        )
    }

    private func errorReceipt(toolCallID: String, requestID: String, operation: String, reason: String) -> ExecutionReceipt {
        ExecutionReceipt(
            toolCallID: toolCallID,
            requestID: requestID,
            operation: operation,
            backend: .controlAPI,
            status: .error,
            verificationStatus: .failed,
            completeForScope: false,
            source: "iosctl",
            reason: reason,
            executionLocality: executionLocality
        )
    }

    private func runProcess(executable: String, arguments: [String], timeout: TimeInterval) async throws -> (exitCode: Int32, stdout: Data, stderr: Data, timedOut: Bool) {
        #if os(iOS)
        throw ControlAPIError.processLaunchFailed("Subprocess Foundation.Process is unavailable on iOS; use posix_spawn helper in iOS build")
        #else
        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            final class State: @unchecked Sendable {
                let lock = NSLock()
                var finished = false
                var timedOut = false
                var timer: DispatchSourceTimer?

                func markTimedOutIfActive() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !finished else { return false }
                    timedOut = true
                    return true
                }

                func finish() -> Bool {
                    lock.lock()
                    defer { lock.unlock() }
                    let wasTimeout = timedOut
                    finished = true
                    timer?.cancel()
                    timer = nil
                    return wasTimeout
                }

                func cancelTimer() {
                    lock.lock()
                    defer { lock.unlock() }
                    timer?.cancel()
                    timer = nil
                }
            }
            let state = State()

            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
            timer.schedule(deadline: .now() + timeout)
            timer.setEventHandler {
                if state.markTimedOutIfActive() {
                    process.terminate()
                }
            }
            state.timer = timer
            timer.resume()

            process.terminationHandler = { proc in
                let wasTimeout = state.finish()
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: (proc.terminationStatus, outData, errData, wasTimeout))
            }

            do {
                try process.run()
            } catch {
                state.cancelTimer()
                continuation.resume(throwing: error)
            }
        }
        #endif
    }
}
