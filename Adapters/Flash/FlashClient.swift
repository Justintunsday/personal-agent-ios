import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PersonalAgentContracts

/// Security-hardened delegate blocking HTTP redirects (reused from dots-bridge-client NoRedirectSessionDelegate).
public final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public enum ThinkingMode: String, Codable, Sendable, Equatable {
    case disabled
    case minimal
    case providerDefault = "provider_default"
}

public struct FlashProviderConfig: Codable, Sendable, Equatable {
    public let providerID: String
    public let baseURL: String
    public let modelID: String
    public let thinkingMode: ThinkingMode
    public let requestTimeoutSeconds: TimeInterval
    public let maxTokens: Int
    public let temperature: Double

    public init(
        providerID: String = "deepseek",
        baseURL: String = "https://api.deepseek.com",
        modelID: String = "deepseek-chat",
        thinkingMode: ThinkingMode = .disabled,
        requestTimeoutSeconds: TimeInterval = 25,
        maxTokens: Int = 1024,
        temperature: Double = 0.2
    ) {
        self.providerID = providerID
        self.baseURL = baseURL
        self.modelID = modelID
        self.thinkingMode = thinkingMode
        self.requestTimeoutSeconds = requestTimeoutSeconds
        self.maxTokens = maxTokens
        self.temperature = temperature
    }
}

public struct FlashMessage: Codable, Sendable, Equatable {
    public let role: String
    public let content: String

    public init(role: String, content: String) {
        self.role = role
        self.content = content
    }
}

public struct FlashCompletionResult: Sendable, Equatable {
    public let rawContent: String
    public let decision: StructuredDecision
    public let modelID: String
    public let providerID: String
    public let firstTokenLatencyMs: Double?
    public let totalLatencyMs: Double
    public let streamed: Bool

    public init(
        rawContent: String,
        decision: StructuredDecision,
        modelID: String,
        providerID: String,
        firstTokenLatencyMs: Double?,
        totalLatencyMs: Double,
        streamed: Bool
    ) {
        self.rawContent = rawContent
        self.decision = decision
        self.modelID = modelID
        self.providerID = providerID
        self.firstTokenLatencyMs = firstTokenLatencyMs
        self.totalLatencyMs = totalLatencyMs
        self.streamed = streamed
    }
}

public enum FlashClientError: Error, Sendable, Equatable {
    case invalidConfiguration(String)
    case unauthorizedProvider(String)
    case httpError(statusCode: Int, message: String, retryAfterSeconds: TimeInterval?)
    case invalidStructuredOutput(String)
    case networkError(String)
    case timeout
}

public protocol FlashModelClientProtocol: Sendable {
    var config: FlashProviderConfig { get }
    func completeDecision(
        messages: [FlashMessage],
        userMessageID: String,
        apiKey: String,
        onAnswerDelta: (@Sendable (String) async -> Void)?
    ) async throws -> FlashCompletionResult
}

/// Direct HTTPS + JSON / SSE Flash API client (Spec §9.1, §9.4, §10.1).
/// - Uses a single model request for both ordinary chat and structured action proposals.
/// - Disables server-side thinking via explicit API parameters (never just hiding thinking in UI).
/// - Buffers output until decision mode is confirmed to be pure `answer` before emitting user-visible stream deltas (Spec §10.1).
public final class FlashDirectHTTPClient: FlashModelClientProtocol, @unchecked Sendable {
    public let config: FlashProviderConfig

    public init(config: FlashProviderConfig) {
        self.config = config
    }

    public func completeDecision(
        messages: [FlashMessage],
        userMessageID: String,
        apiKey: String,
        onAnswerDelta: (@Sendable (String) async -> Void)?
    ) async throws -> FlashCompletionResult {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw FlashClientError.invalidConfiguration("Flash API key is missing")
        }
        let endpoint = try buildCompletionsURL(baseURL: config.baseURL)
        let streamEnabled = onAnswerDelta != nil
        let body = try buildRequestBody(messages: messages, stream: streamEnabled)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if streamEnabled {
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        request.httpBody = body

        let startedNs = DispatchTime.now().uptimeNanoseconds

        if streamEnabled {
            let streamResult = try await executeStreamingRequest(
                request: request,
                startedNs: startedNs,
                onAnswerDelta: onAnswerDelta
            )
            let totalMs = Double(DispatchTime.now().uptimeNanoseconds - startedNs) / 1_000_000.0
            let parsed = try Self.parseModelResponse(
                streamResult.fullText,
                userMessageID: userMessageID,
                wasStreamedAnswer: streamResult.emittedChatAnswer
            )
            return FlashCompletionResult(
                rawContent: streamResult.fullText,
                decision: parsed,
                modelID: config.modelID,
                providerID: config.providerID,
                firstTokenLatencyMs: streamResult.firstTokenMs,
                totalLatencyMs: totalMs,
                streamed: true
            )
        } else {
            let (data, http) = try await executeNonStreamingRequest(request: request)
            let totalMs = Double(DispatchTime.now().uptimeNanoseconds - startedNs) / 1_000_000.0
            guard (200...299).contains(http.statusCode) else {
                throw Self.mapHTTPError(statusCode: http.statusCode, data: data, headers: http.allHeaderFields)
            }
            let content = try Self.extractChatCompletionContent(from: data)
            let decision = try Self.parseModelResponse(content, userMessageID: userMessageID, wasStreamedAnswer: false)
            return FlashCompletionResult(
                rawContent: content,
                decision: decision,
                modelID: config.modelID,
                providerID: config.providerID,
                firstTokenLatencyMs: totalMs,
                totalLatencyMs: totalMs,
                streamed: false
            )
        }
    }

    /// Builds OpenAI-compatible payload with server-side thinking control per Spec §9.1.
    public func buildRequestBody(messages: [FlashMessage], stream: Bool) throws -> Data {
        var payload: [String: Any] = [
            "model": config.modelID,
            "messages": messages.map { ["role": $0.role, "content": $0.content] },
            "stream": stream,
            "temperature": config.temperature,
            "max_tokens": config.maxTokens
        ]

        // Explicitly disable or minimize server-side thinking workload (Spec §9.1)
        switch config.thinkingMode {
        case .disabled:
            payload["thinking"] = ["type": "disabled"]
            payload["reasoning_effort"] = "none"
        case .minimal:
            payload["reasoning_effort"] = "low"
        case .providerDefault:
            break
        }

        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    public func buildCompletionsURL(baseURL: String) throws -> URL {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else {
            throw FlashClientError.invalidConfiguration("Flash base URL is empty")
        }
        let pathSuffix = trimmed.hasSuffix("/v1") ? "/chat/completions" : "/v1/chat/completions"
        guard let url = URL(string: trimmed + pathSuffix),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            throw FlashClientError.invalidConfiguration("Invalid Flash URL: \(baseURL)")
        }
        return url
    }

    /// Parses either:
    /// 1) Structured JSON decision (`{"kind":"propose_action", ...}`), OR
    /// 2) Streamed chat response prefixed with `ANSWER:\n<text>` or plain natural language text.
    /// Rejects malformed JSON decisions cleanly (Spec §21: drop malformed proposal instead of guessing).
    public static func parseModelResponse(
        _ raw: String,
        userMessageID: String,
        wasStreamedAnswer: Bool
    ) throws -> StructuredDecision {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw FlashClientError.invalidStructuredOutput("Empty Flash model response")
        }

        // Plain-chat streaming protocol prefix `ANSWER:` guarantees pure-chat mode before emitting tokens (Spec §10.1).
        if trimmed.hasPrefix("ANSWER:") {
            let body = String(trimmed.dropFirst("ANSWER:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            return StructuredDecision(kind: .answer, answerText: body)
        }

        // Unwrap fenced JSON block if model wrapped structured JSON in ```json ... ```
        let jsonCandidate = unwrapJSONCodeFence(trimmed)
        if jsonCandidate.hasPrefix("{") {
            guard let data = jsonCandidate.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw FlashClientError.invalidStructuredOutput("Malformed JSON decision from Flash model")
            }
            return try decodeStructuredDecisionObject(obj, userMessageID: userMessageID)
        }

        if wasStreamedAnswer {
            return StructuredDecision(kind: .answer, answerText: trimmed)
        }

        // Non-JSON text defaults safely to pure chat answer with ZERO system side effects.
        return StructuredDecision(kind: .answer, answerText: trimmed)
    }

    /// Parses one OpenAI SSE `data: {...}` line, returning content delta (ignoring hidden `reasoning_content`).
    public static func parseSSEContentDelta(fromLine line: String) -> (delta: String?, done: Bool) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.hasPrefix(":") { return (nil, false) }
        guard trimmed.hasPrefix("data:") else { return (nil, false) }
        let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return (nil, true) }
        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let delta = choices.first?["delta"] as? [String: Any],
              let content = delta["content"] as? String else {
            return (nil, false)
        }
        // Strictly ignore `reasoning_content` so hidden chain-of-thought is never leaked to user UI (Spec §10.1).
        return (content, false)
    }

    public static func extractChatCompletionContent(from data: Data) throws -> String {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            throw FlashClientError.invalidStructuredOutput("Missing choices[0].message.content in Flash response")
        }
        return content
    }

    private static func decodeStructuredDecisionObject(_ obj: [String: Any], userMessageID: String) throws -> StructuredDecision {
        guard let kindRaw = obj["kind"] as? String,
              let kind = DecisionKind(rawValue: kindRaw) else {
            throw FlashClientError.invalidStructuredOutput("Unknown or missing decision kind")
        }

        let answerText = obj["answer_text"] as? String ?? obj["answerText"] as? String
        let clarification = obj["clarification_question"] as? String ?? obj["clarificationQuestion"] as? String
        let targetTaskID = obj["target_task_id"] as? String ?? obj["targetTaskID"] as? String
        let delegateSummary = obj["delegate_summary"] as? String ?? obj["delegateSummary"] as? String
        let delegateTarget = (obj["delegate_target"] as? String ?? obj["delegateTarget"] as? String).flatMap(ExecutorKind.init(rawValue:))
        let memoryCandidate = obj["memory_candidate"] as? String ?? obj["memoryCandidate"] as? String
        let memoryTier = (obj["memory_tier"] as? String ?? obj["memoryTier"] as? String).flatMap(MemoryTier.init(rawValue:))
        let notes = obj["semantic_guard_notes"] as? [String] ?? []

        var actionProposal: ActionProposal?
        if let rawProposal = obj["action_proposal"] as? [String: Any] ?? obj["actionProposal"] as? [String: Any] {
            actionProposal = try decodeProposal(rawProposal, fallbackMessageID: userMessageID)
        }

        var workflowProposals: [ActionProposal] = []
        if let rawList = obj["workflow_proposals"] as? [[String: Any]] ?? obj["workflowProposals"] as? [[String: Any]] {
            workflowProposals = try rawList.map { try decodeProposal($0, fallbackMessageID: userMessageID) }
        }

        if kind == .proposeAction && actionProposal == nil {
            throw FlashClientError.invalidStructuredOutput("propose_action missing action_proposal")
        }

        return StructuredDecision(
            kind: kind,
            answerText: answerText,
            clarificationQuestion: clarification,
            actionProposal: actionProposal,
            workflowProposals: workflowProposals,
            delegateTarget: delegateTarget,
            delegateSummary: delegateSummary,
            targetTaskID: targetTaskID,
            memoryCandidate: memoryCandidate,
            memoryTier: memoryTier,
            semanticGuardNotes: notes
        )
    }

    private static func decodeProposal(_ raw: [String: Any], fallbackMessageID: String) throws -> ActionProposal {
        guard let capability = (raw["target_capability"] as? String ?? raw["targetCapability"] as? String),
              !capability.isEmpty else {
            throw FlashClientError.invalidStructuredOutput("action_proposal missing target_capability")
        }
        let intent = (raw["intent"] as? String) ?? capability
        let msgID = (raw["message_id"] as? String ?? raw["messageID"] as? String) ?? fallbackMessageID
        let targetRef = raw["target_reference"] as? String ?? raw["targetReference"] as? String
        let missing = raw["missing_parameters"] as? [String] ?? raw["missingParameters"] as? [String] ?? []
        let expected = raw["expected_outcome"] as? String ?? raw["expectedOutcome"] as? String ?? ""
        let exec = (raw["suggested_executor"] as? String ?? raw["suggestedExecutor"] as? String)
            .flatMap(ExecutorKind.init(rawValue:)) ?? .executionBroker
        let scopesRaw = raw["required_data_scopes"] as? [String] ?? raw["requiredDataScopes"] as? [String] ?? []
        let scopes = scopesRaw.compactMap(DataCategory.init(rawValue:))
        let modelRisk = (raw["risk_level"] as? String ?? raw["modelSuggestedRisk"] as? String).flatMap(RiskLevel.init(rawValue:))

        var params: [String: JSONValue] = [:]
        if let rawParams = raw["parameters"] as? [String: Any] {
            let encoded = try JSONSerialization.data(withJSONObject: rawParams)
            params = try JSONDecoder().decode([String: JSONValue].self, from: encoded)
        }

        return ActionProposal(
            messageID: msgID,
            intent: intent,
            targetCapability: capability,
            parameters: params,
            targetReference: targetRef,
            missingParameters: missing,
            expectedOutcome: expected,
            suggestedExecutor: exec,
            requiredDataScopes: scopes,
            modelSuggestedRisk: modelRisk
        )
    }

    private static func unwrapJSONCodeFence(_ text: String) -> String {
        guard text.hasPrefix("```") else { return text }
        let lines = text.components(separatedBy: .newlines)
        guard lines.count >= 3, lines.last?.trimmingCharacters(in: .whitespaces) == "```" else { return text }
        return lines.dropFirst().dropLast().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func mapHTTPError(statusCode: Int, data: Data, headers: [AnyHashable: Any]) -> FlashClientError {
        let retryAfter = headers.first { String(describing: $0.key).lowercased() == "retry-after" }
            .flatMap { Double(String(describing: $0.value).trimmingCharacters(in: .whitespaces)) }
        let snippet = String(data: data.prefix(512), encoding: .utf8) ?? "HTTP \(statusCode)"
        return .httpError(statusCode: statusCode, message: snippet, retryAfterSeconds: retryAfter)
    }

    // MARK: - Cross-Platform URLSession Execution (Linux + Darwin)

    private func executeNonStreamingRequest(request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let delegate = NoRedirectSessionDelegate()
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = config.requestTimeoutSeconds
        sessionConfig.timeoutIntervalForResource = max(config.requestTimeoutSeconds * 2, 45)
        let session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        return try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: request) { data, response, error in
                if let error {
                    let nsErr = error as NSError
                    if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorTimedOut {
                        continuation.resume(throwing: FlashClientError.timeout)
                    } else {
                        continuation.resume(throwing: FlashClientError.networkError(error.localizedDescription))
                    }
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    continuation.resume(throwing: FlashClientError.networkError("Non-HTTP response from Flash endpoint"))
                    return
                }
                continuation.resume(returning: (data ?? Data(), http))
            }
            task.resume()
        }
    }

    private struct StreamOutcome: Sendable {
        let fullText: String
        let firstTokenMs: Double?
        let emittedChatAnswer: Bool
    }

    private func executeStreamingRequest(
        request: URLRequest,
        startedNs: UInt64,
        onAnswerDelta: (@Sendable (String) async -> Void)?
    ) async throws -> StreamOutcome {
        final class StreamingDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
            let startedNs: UInt64
            let onAnswerDelta: (@Sendable (String) async -> Void)?
            var continuation: CheckedContinuation<StreamOutcome, Error>?

            let lock = NSLock()
            var httpResponse: HTTPURLResponse?
            var errorBody = Data()
            var lineBuffer = ""
            var accumulated = ""
            var decidedMode: Mode = .undecided
            var pendingPrefixBuffer = ""
            var firstTokenMs: Double?
            var completed = false
            var deltaQueue: [String] = []
            var draining = false

            enum Mode { case undecided, chatAnswer, structuredJSON }

            init(startedNs: UInt64, onAnswerDelta: (@Sendable (String) async -> Void)?) {
                self.startedNs = startedNs
                self.onAnswerDelta = onAnswerDelta
            }

            func urlSession(
                _ session: URLSession,
                task: URLSessionTask,
                willPerformHTTPRedirection response: HTTPURLResponse,
                newRequest request: URLRequest,
                completionHandler: @escaping (URLRequest?) -> Void
            ) {
                completionHandler(nil)
            }

            func urlSession(
                _ session: URLSession,
                dataTask: URLSessionDataTask,
                didReceive response: URLResponse,
                completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
            ) {
                lock.lock()
                httpResponse = response as? HTTPURLResponse
                lock.unlock()
                completionHandler(.allow)
            }

            func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
                lock.lock()
                let status = httpResponse?.statusCode ?? 200
                if !(200...299).contains(status) {
                    if errorBody.count < 65536 { errorBody.append(data) }
                    lock.unlock()
                    return
                }
                let chunkStr = String(decoding: data, as: UTF8.self)
                lineBuffer.append(chunkStr)
                var toEmit: [String] = []
                while let newlineIdx = lineBuffer.firstIndex(of: "\n") {
                    let line = String(lineBuffer[..<newlineIdx])
                    lineBuffer.removeSubrange(...newlineIdx)
                    let (delta, done) = FlashDirectHTTPClient.parseSSEContentDelta(fromLine: line)
                    if done { break }
                    if let delta, !delta.isEmpty {
                        if firstTokenMs == nil {
                            firstTokenMs = Double(DispatchTime.now().uptimeNanoseconds - startedNs) / 1_000_000.0
                        }
                        accumulated.append(delta)
                        processModeGating(delta: delta, toEmit: &toEmit)
                    }
                }
                lock.unlock()

                if !toEmit.isEmpty, let callback = onAnswerDelta {
                    for piece in toEmit {
                        enqueueEmission(piece, callback: callback)
                    }
                }
            }

            /// Spec §10.1: Only stream text deltas to UI once confirmed to be a pure chat answer (not JSON tool proposal).
            private func processModeGating(delta: String, toEmit: inout [String]) {
                switch decidedMode {
                case .structuredJSON:
                    return
                case .chatAnswer:
                    toEmit.append(delta)
                case .undecided:
                    pendingPrefixBuffer.append(delta)
                    let trimmed = pendingPrefixBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty { return }
                    if trimmed.hasPrefix("{") || trimmed.hasPrefix("```") {
                        decidedMode = .structuredJSON
                        pendingPrefixBuffer = ""
                        return
                    }
                    if trimmed.hasPrefix("ANSWER:") {
                        decidedMode = .chatAnswer
                        let afterPrefix = String(trimmed.dropFirst("ANSWER:".count)).trimmingCharacters(in: .whitespaces)
                        pendingPrefixBuffer = ""
                        if !afterPrefix.isEmpty { toEmit.append(afterPrefix) }
                        return
                    }
                    // If prefix cannot be "ANSWER:" and cannot be JSON/code-fence, treat safely as pure chat answer.
                    if trimmed.count >= 7 && !"ANSWER:".hasPrefix(trimmed) {
                        decidedMode = .chatAnswer
                        toEmit.append(pendingPrefixBuffer)
                        pendingPrefixBuffer = ""
                    }
                }
            }

            private func dequeueNextDelta() -> String? {
                lock.lock()
                defer { lock.unlock() }
                if deltaQueue.isEmpty {
                    draining = false
                    return nil
                }
                return deltaQueue.removeFirst()
            }

            private func enqueueEmission(_ text: String, callback: @escaping @Sendable (String) async -> Void) {
                lock.lock()
                deltaQueue.append(text)
                if draining {
                    lock.unlock()
                    return
                }
                draining = true
                lock.unlock()

                Task {
                    while let next = self.dequeueNextDelta() {
                        await callback(next)
                    }
                }
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                lock.lock()
                guard !completed else { lock.unlock(); return }
                completed = true
                let cont = continuation
                continuation = nil
                let resp = httpResponse
                let errData = errorBody
                let full = accumulated
                let ttft = firstTokenMs
                let mode = decidedMode
                let leftover = pendingPrefixBuffer
                lock.unlock()

                if let error {
                    let nsErr = error as NSError
                    if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorTimedOut {
                        cont?.resume(throwing: FlashClientError.timeout)
                    } else {
                        cont?.resume(throwing: FlashClientError.networkError(error.localizedDescription))
                    }
                    return
                }
                guard let resp else {
                    cont?.resume(throwing: FlashClientError.networkError("Missing HTTP response"))
                    return
                }
                guard (200...299).contains(resp.statusCode) else {
                    cont?.resume(throwing: FlashDirectHTTPClient.mapHTTPError(statusCode: resp.statusCode, data: errData, headers: resp.allHeaderFields))
                    return
                }

                // Flush short plain-chat response if stream ended before 7 characters
                if mode == .undecided && !leftover.isEmpty,
                   !leftover.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{"),
                   let callback = onAnswerDelta {
                    Task {
                        await callback(leftover)
                        cont?.resume(returning: StreamOutcome(fullText: full, firstTokenMs: ttft, emittedChatAnswer: true))
                    }
                    return
                }

                cont?.resume(returning: StreamOutcome(fullText: full, firstTokenMs: ttft, emittedChatAnswer: mode == .chatAnswer))
            }
        }

        let delegate = StreamingDelegate(startedNs: startedNs, onAnswerDelta: onAnswerDelta)
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.timeoutIntervalForRequest = config.requestTimeoutSeconds
        sessionConfig.timeoutIntervalForResource = max(config.requestTimeoutSeconds * 2, 60)
        let session = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: nil)

        return try await withCheckedThrowingContinuation { continuation in
            delegate.continuation = continuation
            let task = session.dataTask(with: request)
            task.resume()
        }
    }
}
