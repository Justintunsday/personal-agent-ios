import Foundation
import PersonalAgentContracts
import PersonalAgentPlatform
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

public enum IPCTransportError: Error, Sendable, Equatable {
    case socketPathTooLong(String)
    case syscallFailed(String, Int32)
    case frameTooLarge(Int)
    case unexpectedEOF
    case peerCredentialRejected(String)
    case protocolError(String)
}

public struct IPCPeerIdentity: Sendable, Equatable {
    public let uid: UInt32
    public let gid: UInt32
    public let pid: Int32?

    public init(uid: UInt32, gid: UInt32, pid: Int32?) {
        self.uid = uid
        self.gid = gid
        self.pid = pid
    }
}

/// Low-level length-prefixed framing helpers for Unix Domain Socket IPC (Spec §6.4).
public enum IPCFraming {
    public static func encodeFrame(_ data: Data) throws -> Data {
        guard data.count <= IPCProtocolConstants.maxFrameBytes else {
            throw IPCTransportError.frameTooLarge(data.count)
        }
        var lengthBE = UInt32(data.count).bigEndian
        var framed = Data(bytes: &lengthBE, count: 4)
        framed.append(data)
        return framed
    }

    public static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < data.count {
                #if os(Linux)
                let written = send(fd, base.advanced(by: totalSent), data.count - totalSent, Int32(MSG_NOSIGNAL))
                #else
                let written = send(fd, base.advanced(by: totalSent), data.count - totalSent, 0)
                #endif
                if written < 0 {
                    if errno == EINTR { continue }
                    throw IPCTransportError.syscallFailed("send", errno)
                }
                if written == 0 {
                    throw IPCTransportError.unexpectedEOF
                }
                totalSent += written
            }
        }
    }

    public static func readExact(fd: Int32, count: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: count)
        var totalRead = 0
        while totalRead < count {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return recv(fd, base.advanced(by: totalRead), count - totalRead, 0)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw IPCTransportError.syscallFailed("recv", errno)
            }
            if n == 0 {
                throw IPCTransportError.unexpectedEOF
            }
            totalRead += n
        }
        return Data(buffer)
    }

    public static func readFrame(fd: Int32) throws -> Data {
        let header = try readExact(fd: fd, count: 4)
        let length = header.withUnsafeBytes { ptr -> UInt32 in
            var value: UInt32 = 0
            memcpy(&value, ptr.baseAddress!, 4)
            return UInt32(bigEndian: value)
        }
        let intLen = Int(length)
        guard intLen > 0, intLen <= IPCProtocolConstants.maxFrameBytes else {
            throw IPCTransportError.frameTooLarge(intLen)
        }
        return try readExact(fd: fd, count: intLen)
    }

    public static func setSocketTimeout(fd: Int32, seconds: TimeInterval) {
        let secs = Int(seconds)
        let usecs = Int((seconds - Double(secs)) * 1_000_000)
        #if os(Linux)
        var tv = timeval(tv_sec: secs, tv_usec: usecs)
        #else
        var tv = timeval(tv_sec: secs, tv_usec: Int32(usecs))
        #endif
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    public static func readPeerIdentity(fd: Int32) throws -> IPCPeerIdentity {
        #if canImport(Darwin)
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else {
            throw IPCTransportError.peerCredentialRejected("getpeereid failed: \(errno)")
        }
        var pid: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        let hasPid = getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidLen) == 0
        return IPCPeerIdentity(uid: UInt32(uid), gid: UInt32(gid), pid: hasPid ? Int32(pid) : nil)
        #elseif os(Linux)
        struct LinuxUCred {
            var pid: pid_t = 0
            var uid: uid_t = 0
            var gid: gid_t = 0
        }
        var cred = LinuxUCred()
        var len = socklen_t(MemoryLayout<LinuxUCred>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &cred, &len) == 0 else {
            throw IPCTransportError.peerCredentialRejected("SO_PEERCRED failed: \(errno)")
        }
        return IPCPeerIdentity(uid: UInt32(cred.uid), gid: UInt32(cred.gid), pid: Int32(cred.pid))
        #else
        throw IPCTransportError.peerCredentialRejected("Unsupported platform for peer credentials")
        #endif
    }

    public static func makeUnixAddress(path: String) throws -> (sockaddr_un, socklen_t) {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            throw IPCTransportError.socketPathTooLong(path)
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { dest in
                for i in 0..<pathBytes.count {
                    dest[i] = pathBytes[i]
                }
                dest[pathBytes.count] = 0
            }
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        return (addr, length)
    }
}

/// Protected Unix Domain Socket server enforcing 0700 dir, 0600 socket, peer UID equality,
/// HMAC challenge-response auth, frame size limits, and request-ID correlation (Spec §6.3, §6.4).
public final class UnixDomainSocketIPCServer: @unchecked Sendable {
    public typealias RequestHandler = @Sendable (IPCRequestEnvelope, String) async -> IPCResponseEnvelope

    public let socketPath: String
    public let authenticator: IPCAuthenticator
    private let handler: RequestHandler
    private let expectedUID: UInt32
    private let timeoutSeconds: TimeInterval

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var acceptTask: Task<Void, Never>?
    private var running = false

    public init(
        socketPath: String,
        authenticator: IPCAuthenticator,
        expectedUID: UInt32 = UInt32(geteuid()),
        timeoutSeconds: TimeInterval = IPCProtocolConstants.defaultRequestTimeoutSeconds,
        handler: @escaping RequestHandler
    ) {
        self.socketPath = socketPath
        self.authenticator = authenticator
        self.expectedUID = expectedUID
        self.timeoutSeconds = timeoutSeconds
        self.handler = handler
    }

    public func start() throws {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return }

        let parentDir = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        chmod(parentDir.path, 0o700)
        unlink(socketPath)

        #if os(Linux)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else {
            throw IPCTransportError.syscallFailed("socket", errno)
        }

        var (addr, addrLen) = try IPCFraming.makeUnixAddress(path: socketPath)
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, addrLen)
            }
        }
        guard bindRes == 0 else {
            let err = errno
            close(fd)
            throw IPCTransportError.syscallFailed("bind", err)
        }
        chmod(socketPath, 0o600)

        guard listen(fd, 32) == 0 else {
            let err = errno
            close(fd)
            unlink(socketPath)
            throw IPCTransportError.syscallFailed("listen", err)
        }

        self.listenFD = fd
        self.running = true

        acceptTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            while self.isRunning {
                var clientAddr = sockaddr_un()
                var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        accept(fd, sockPtr, &clientLen)
                    }
                }
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    if !self.isRunning { break }
                    continue
                }
                Task.detached { [weak self] in
                    await self?.handleConnection(clientFD: clientFD)
                }
            }
        }
    }

    public func stop() {
        lock.lock()
        running = false
        let fd = listenFD
        listenFD = -1
        let task = acceptTask
        acceptTask = nil
        lock.unlock()

        if fd >= 0 {
            shutdown(fd, Int32(SHUT_RDWR))
            close(fd)
        }
        task?.cancel()
        unlink(socketPath)
    }

    private var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func handleConnection(clientFD: Int32) async {
        defer { close(clientFD) }
        #if canImport(Darwin)
        var one: Int32 = 1
        _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        IPCFraming.setSocketTimeout(fd: clientFD, seconds: timeoutSeconds)

        let peer: IPCPeerIdentity
        do {
            peer = try IPCFraming.readPeerIdentity(fd: clientFD)
        } catch {
            return
        }

        // Reject unauthorized peer UIDs immediately before reading any frame
        guard peer.uid == expectedUID else {
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        while isRunning {
            let frameData: Data
            do {
                frameData = try IPCFraming.readFrame(fd: clientFD)
            } catch IPCTransportError.frameTooLarge(let size) {
                let errResp = IPCResponseEnvelope(
                    requestID: "unknown",
                    ok: false,
                    error: IPCErrorPayload(code: "frame_too_large", message: "Frame size \(size) exceeds limit \(IPCProtocolConstants.maxFrameBytes)")
                )
                if let encoded = try? encoder.encode(errResp), let framed = try? IPCFraming.encodeFrame(encoded) {
                    try? IPCFraming.writeAll(fd: clientFD, data: framed)
                }
                return
            } catch {
                return
            }

            let request: IPCRequestEnvelope
            do {
                request = try decoder.decode(IPCRequestEnvelope.self, from: frameData)
            } catch {
                let errResp = IPCResponseEnvelope(
                    requestID: "unknown",
                    ok: false,
                    error: IPCErrorPayload(code: "invalid_json", message: "Failed to decode IPCRequestEnvelope")
                )
                if let encoded = try? encoder.encode(errResp), let framed = try? IPCFraming.encodeFrame(encoded) {
                    try? IPCFraming.writeAll(fd: clientFD, data: framed)
                }
                continue
            }

            let response = await dispatch(request: request, peer: peer, decoder: decoder, encoder: encoder)
            do {
                let responseBytes = try encoder.encode(response)
                let framed = try IPCFraming.encodeFrame(responseBytes)
                try IPCFraming.writeAll(fd: clientFD, data: framed)
            } catch {
                return
            }
        }
    }

    private func dispatch(
        request: IPCRequestEnvelope,
        peer: IPCPeerIdentity,
        decoder: JSONDecoder,
        encoder: JSONEncoder
    ) async -> IPCResponseEnvelope {
        guard request.protocolVersion >= IPCProtocolConstants.minSupportedVersion,
              request.protocolVersion <= IPCProtocolConstants.maxSupportedVersion else {
            return IPCResponseEnvelope(
                requestID: request.requestID,
                ok: false,
                error: IPCErrorPayload(code: "unsupported_protocol_version", message: "Unsupported IPC protocol version \(request.protocolVersion)")
            )
        }

        switch request.method {
        case .handshake:
            do {
                let req = try decoder.decode(IPCHandshakeRequest.self, from: Data(request.payloadJSON.utf8))
                let res = try await authenticator.handleHandshake(req)
                let json = String(decoding: try encoder.encode(res), as: UTF8.self)
                return IPCResponseEnvelope(requestID: request.requestID, ok: true, payloadJSON: json)
            } catch let err as IPCErrorPayload {
                return IPCResponseEnvelope(requestID: request.requestID, ok: false, error: err)
            } catch {
                return IPCResponseEnvelope(
                    requestID: request.requestID,
                    ok: false,
                    error: IPCErrorPayload(code: "handshake_error", message: error.localizedDescription)
                )
            }

        case .authenticate:
            do {
                let req = try decoder.decode(IPCAuthenticateRequest.self, from: Data(request.payloadJSON.utf8))
                let res = try await authenticator.handleAuthenticate(req, peerUID: peer.uid, peerPID: peer.pid)
                let json = String(decoding: try encoder.encode(res), as: UTF8.self)
                return IPCResponseEnvelope(requestID: request.requestID, ok: true, payloadJSON: json)
            } catch let err as IPCErrorPayload {
                return IPCResponseEnvelope(requestID: request.requestID, ok: false, error: err)
            } catch {
                return IPCResponseEnvelope(
                    requestID: request.requestID,
                    ok: false,
                    error: IPCErrorPayload(code: "auth_error", message: error.localizedDescription)
                )
            }

        default:
            do {
                let clientName = try await authenticator.validateSession(token: request.sessionToken, peerUID: peer.uid)
                return await handler(request, clientName)
            } catch let err as IPCErrorPayload {
                return IPCResponseEnvelope(requestID: request.requestID, ok: false, error: err)
            } catch {
                return IPCResponseEnvelope(
                    requestID: request.requestID,
                    ok: false,
                    error: IPCErrorPayload(code: "auth_validation_error", message: error.localizedDescription)
                )
            }
        }
    }
}

/// Authenticated Unix Domain Socket IPC client used by PersonalAgent.app and agentd -> agent-execd.
public actor UnixDomainSocketIPCClient {
    public let socketPath: String
    public let clientName: String
    private let sharedSecret: Data
    private let timeoutSeconds: TimeInterval

    private var sessionToken: String?
    private var sessionExpiresAt: Date?
    public private(set) var daemonGenerationID: String?

    public init(
        socketPath: String,
        clientName: String,
        sharedSecret: Data,
        timeoutSeconds: TimeInterval = IPCProtocolConstants.defaultRequestTimeoutSeconds
    ) {
        self.socketPath = socketPath
        self.clientName = clientName
        self.sharedSecret = sharedSecret
        self.timeoutSeconds = timeoutSeconds
    }

    public func authenticateIfNeeded() async throws {
        if let token = sessionToken, !token.isEmpty, let exp = sessionExpiresAt, exp > Date().addingTimeInterval(30) {
            return
        }
        try await authenticate()
    }

    public func authenticate() async throws {
        let clientNonce = CryptoUtilities.randomHex(byteCount: 24)
        let handshakeReq = IPCHandshakeRequest(
            clientName: clientName,
            minVersion: IPCProtocolConstants.minSupportedVersion,
            maxVersion: IPCProtocolConstants.maxSupportedVersion,
            clientNonce: clientNonce
        )
        let handshakeRes: IPCHandshakeResponse = try await sendRaw(method: .handshake, payload: handshakeReq, token: nil)

        let hmac = IPCAuthenticator.computeAuthHMAC(
            sharedSecret: sharedSecret,
            challengeID: handshakeRes.challengeID,
            clientNonce: clientNonce,
            serverNonce: handshakeRes.serverNonce,
            clientName: clientName,
            daemonGenerationID: handshakeRes.daemonGenerationID
        )
        let authReq = IPCAuthenticateRequest(
            challengeID: handshakeRes.challengeID,
            clientName: clientName,
            hmacHex: hmac
        )
        let authRes: IPCAuthenticateResponse = try await sendRaw(method: .authenticate, payload: authReq, token: nil)
        self.sessionToken = authRes.sessionToken
        self.sessionExpiresAt = authRes.expiresAt
        self.daemonGenerationID = authRes.daemonGenerationID
    }

    public func call<Req: Encodable, Res: Decodable>(_ method: IPCMethod, payload: Req) async throws -> Res {
        try await authenticateIfNeeded()
        do {
            return try await sendRaw(method: method, payload: payload, token: sessionToken)
        } catch let err as IPCErrorPayload where err.code == "unauthenticated" || err.code == "session_expired" {
            // Re-authenticate once cleanly if daemon restarted and rotated generation
            self.sessionToken = nil
            self.sessionExpiresAt = nil
            try await authenticate()
            return try await sendRaw(method: method, payload: payload, token: sessionToken)
        }
    }

    /// Sends a raw envelope directly (also useful for negative security testing).
    public func sendEnvelope(_ envelope: IPCRequestEnvelope) async throws -> IPCResponseEnvelope {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let fd = try openSocket()
        defer { close(fd) }

        let reqBytes = try encoder.encode(envelope)
        let framed = try IPCFraming.encodeFrame(reqBytes)
        try IPCFraming.writeAll(fd: fd, data: framed)

        let respBytes = try IPCFraming.readFrame(fd: fd)
        let response = try decoder.decode(IPCResponseEnvelope.self, from: respBytes)
        guard response.requestID == envelope.requestID || response.requestID == "unknown" else {
            throw IPCTransportError.protocolError("Mismatched IPC response requestID: expected \(envelope.requestID), got \(response.requestID)")
        }
        return response
    }

    private func sendRaw<Req: Encodable, Res: Decodable>(method: IPCMethod, payload: Req, token: String?) async throws -> Res {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let payloadJSON = String(decoding: try encoder.encode(payload), as: UTF8.self)
        let envelope = IPCRequestEnvelope(
            method: method,
            sessionToken: token,
            payloadJSON: payloadJSON
        )
        let response = try await sendEnvelope(envelope)
        if !response.ok {
            throw response.error ?? IPCErrorPayload(code: "ipc_error", message: "IPC call \(method.rawValue) failed")
        }
        guard let body = response.payloadJSON else {
            throw IPCErrorPayload(code: "empty_response", message: "IPC call \(method.rawValue) returned empty payload")
        }
        return try decoder.decode(Res.self, from: Data(body.utf8))
    }

    private func openSocket() throws -> Int32 {
        #if os(Linux)
        let fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else {
            throw IPCTransportError.syscallFailed("socket", errno)
        }
        #if canImport(Darwin)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        IPCFraming.setSocketTimeout(fd: fd, seconds: timeoutSeconds)

        var (addr, addrLen) = try IPCFraming.makeUnixAddress(path: socketPath)
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, addrLen)
            }
        }
        guard res == 0 else {
            let err = errno
            close(fd)
            throw IPCTransportError.syscallFailed("connect", err)
        }
        return fd
    }
}
