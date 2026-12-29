import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import PersonalAgentContracts

public enum DotsBridgeClientError: Error, Sendable, Equatable {
    case invalidConfiguration(String)
    case httpError(statusCode: Int, code: String, message: String, requestID: String?)
    case networkError(String)
    case decodingError(String)

    public var isRetryable: Bool {
        switch self {
        case .networkError:
            return true
        case .httpError(let status, let code, _, _):
            if code == "invalid_response" { return false }
            return status == 408 || status == 425 || status == 429 || status >= 500
        default:
            return false
        }
    }
}

public protocol DotsBridgeClientProtocol: Sendable {
    var config: DotBridgeConfig { get }
    func checkHealth() async throws -> DotHealthResponse
    func listSubscriptions(apiKey: String) async throws -> [DotSubscriptionInfo]
    func submitMessage(
        text: String,
        channel: String,
        subscriptionID: String?,
        metadata: [String: String],
        idempotencyKey: String,
        apiKey: String
    ) async throws -> DotMessageStatus
    func getMessage(requestID: String, apiKey: String) async throws -> DotMessageStatus
    func listResponseMessages(requestID: String, after: Int, limit: Int, apiKey: String) async throws -> [DotReceivedMessage]
    func listReceived(after: Int, limit: Int, channel: String?, apiKey: String) async throws -> [DotReceivedMessage]
    func getConsumerCursor(consumerID: String, channel: String?, apiKey: String) async throws -> Int
    func acknowledgeReceived(consumerID: String, sequence: Int, channel: String?, apiKey: String) async throws -> Int
}

private final class DotNoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Mirror dots-bridge's follow_redirects=False posture so Bearer tokens never leak across redirects.
        completionHandler(nil)
    }
}

/// Native HTTP client preserving all 8 Spec §20.1 `dots-bridge` endpoints and `NoRedirect` security posture.
/// Cross-platform across iOS/macOS (`URLSession`) and Ubuntu Linux (`FoundationNetworking`).
public final class DotsBridgeHTTPClient: DotsBridgeClientProtocol, @unchecked Sendable {
    public let config: DotBridgeConfig
    private let session: URLSession
    private let delegate = DotNoRedirectDelegate()

    public init(config: DotBridgeConfig) {
        self.config = config
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = config.requestTimeoutSeconds
        cfg.timeoutIntervalForResource = max(config.requestTimeoutSeconds, 60)
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func checkHealth() async throws -> DotHealthResponse {
        let url = try buildURL(path: "/health")
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        let (data, _) = try await perform(req)
        return try decode(DotHealthResponse.self, from: data)
    }

    public func listSubscriptions(apiKey: String) async throws -> [DotSubscriptionInfo] {
        struct Wrapper: Codable { let subscriptions: [DotSubscriptionInfo] }
        let url = try buildURL(path: "/api/subscriptions")
        let req = try authorizedRequest(url: url, method: "GET", apiKey: apiKey)
        let (data, _) = try await perform(req)
        return try decode(Wrapper.self, from: data).subscriptions
    }

    public func submitMessage(
        text: String,
        channel: String,
        subscriptionID: String?,
        metadata: [String: String],
        idempotencyKey: String,
        apiKey: String
    ) async throws -> DotMessageStatus {
        let url = try buildURL(path: "/api/messages")
        var body: [String: Any] = [
            "text": text,
            "channel": channel,
            "metadata": metadata,
            "idempotency_key": idempotencyKey
        ]
        if let sub = subscriptionID?.trimmingCharacters(in: .whitespacesAndNewlines), !sub.isEmpty {
            body["subscription_id"] = sub
        }
        let payload = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let req = try authorizedRequest(url: url, method: "POST", apiKey: apiKey, body: payload)
        let (data, _) = try await perform(req)
        return try decode(DotMessageStatus.self, from: data)
    }

    public func getMessage(requestID: String, apiKey: String) async throws -> DotMessageStatus {
        let encoded = try encodePathSegment(requestID, name: "request_id")
        let url = try buildURL(path: "/api/messages/\(encoded)")
        let req = try authorizedRequest(url: url, method: "GET", apiKey: apiKey)
        let (data, _) = try await perform(req)
        return try decode(DotMessageStatus.self, from: data)
    }

    public func listResponseMessages(requestID: String, after: Int = 0, limit: Int = 100, apiKey: String) async throws -> [DotReceivedMessage] {
        struct Wrapper: Codable { let messages: [DotReceivedMessage] }
        let encoded = try encodePathSegment(requestID, name: "request_id")
        let url = try buildURL(
            path: "/api/messages/\(encoded)/responses",
            queryItems: [
                URLQueryItem(name: "after", value: String(after)),
                URLQueryItem(name: "limit", value: String(limit))
            ]
        )
        let req = try authorizedRequest(url: url, method: "GET", apiKey: apiKey)
        let (data, _) = try await perform(req)
        return try decode(Wrapper.self, from: data).messages.sorted { $0.sequence < $1.sequence }
    }

    public func listReceived(after: Int = 0, limit: Int = 100, channel: String? = nil, apiKey: String) async throws -> [DotReceivedMessage] {
        struct Wrapper: Codable { let messages: [DotReceivedMessage] }
        var query = [
            URLQueryItem(name: "after", value: String(after)),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        if let channel, !channel.isEmpty {
            query.append(URLQueryItem(name: "channel", value: channel))
        }
        let url = try buildURL(path: "/api/received", queryItems: query)
        let req = try authorizedRequest(url: url, method: "GET", apiKey: apiKey)
        let (data, _) = try await perform(req)
        return try decode(Wrapper.self, from: data).messages.sorted { $0.sequence < $1.sequence }
    }

    public func getConsumerCursor(consumerID: String, channel: String? = nil, apiKey: String) async throws -> Int {
        struct Wrapper: Codable { let cursor: Int }
        let encoded = try encodePathSegment(consumerID, name: "consumer_id")
        var query: [URLQueryItem] = []
        if let channel, !channel.isEmpty {
            query.append(URLQueryItem(name: "channel", value: channel))
        }
        let url = try buildURL(path: "/api/consumers/\(encoded)", queryItems: query)
        let req = try authorizedRequest(url: url, method: "GET", apiKey: apiKey)
        let (data, _) = try await perform(req)
        return try decode(Wrapper.self, from: data).cursor
    }

    public func acknowledgeReceived(consumerID: String, sequence: Int, channel: String? = nil, apiKey: String) async throws -> Int {
        struct Wrapper: Codable { let cursor: Int }
        let encoded = try encodePathSegment(consumerID, name: "consumer_id")
        let url = try buildURL(path: "/api/consumers/\(encoded)/ack")
        var body: [String: Any] = ["sequence": sequence]
        if let channel, !channel.isEmpty {
            body["channel"] = channel
        } else {
            body["channel"] = NSNull()
        }
        let payload = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let req = try authorizedRequest(url: url, method: "POST", apiKey: apiKey, body: payload)
        let (data, _) = try await perform(req)
        return try decode(Wrapper.self, from: data).cursor
    }

    // MARK: - Helpers

    private func buildURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        let trimmed = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed + path) else {
            throw DotsBridgeClientError.invalidConfiguration("无效的 dots-bridge 地址：\(config.baseURL)")
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw DotsBridgeClientError.invalidConfiguration("dots-bridge 地址必须以 http:// 或 https:// 开头")
        }
        return url
    }

    private func encodePathSegment(_ value: String, name: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != ".." else {
            throw DotsBridgeClientError.invalidConfiguration("\(name) 不能为空或包含路径穿越")
        }
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) else {
            throw DotsBridgeClientError.invalidConfiguration("无法编码 \(name)")
        }
        return encoded
    }

    private func authorizedRequest(url: URL, method: String, apiKey: String, body: Data? = nil) throws -> URLRequest {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            throw DotsBridgeClientError.invalidConfiguration("缺少 dots-bridge API Key")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: DotsBridgeClientError.networkError(error.localizedDescription))
                    return
                }
                guard let http = response as? HTTPURLResponse, let data else {
                    continuation.resume(throwing: DotsBridgeClientError.networkError("收到非 HTTP 响应"))
                    return
                }
                guard (200...299).contains(http.statusCode) else {
                    continuation.resume(throwing: Self.parseHTTPError(statusCode: http.statusCode, data: data, headers: http.allHeaderFields))
                    return
                }
                continuation.resume(returning: (data, http))
            }
            task.resume()
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw DotsBridgeClientError.decodingError(error.localizedDescription)
        }
    }

    private static func parseHTTPError(statusCode: Int, data: Data, headers: [AnyHashable: Any]) -> DotsBridgeClientError {
        struct ErrPayload: Codable {
            let code: String?
            let message: String?
            let request_id: String?
        }
        let headerReqID = headers.first { String(describing: $0.key).lowercased() == "x-dots-request-id" }?.value as? String
        if let parsed = try? JSONDecoder().decode(ErrPayload.self, from: data) {
            return .httpError(
                statusCode: statusCode,
                code: parsed.code ?? "http_\(statusCode)",
                message: parsed.message ?? "HTTP \(statusCode)",
                requestID: parsed.request_id ?? headerReqID
            )
        }
        return .httpError(statusCode: statusCode, code: "http_\(statusCode)", message: "HTTP \(statusCode)", requestID: headerReqID)
    }
}
