import Foundation
import PersonalAgentContracts
import PersonalAgentPlatform
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Manages IPC protocol negotiation, HMAC challenge-response authentication, and short-lived session tokens (Spec §6.4).
/// Explicitly refuses to rely on UID 501 alone as an authentication boundary.
public actor IPCAuthenticator {
    private struct PendingChallenge {
        let challengeID: String
        let clientName: String
        let clientNonce: String
        let serverNonce: String
        let expiresAt: Date
    }

    private struct SessionRecord {
        let token: String
        let clientName: String
        let peerUID: UInt32
        let peerPID: Int32?
        let expiresAt: Date
    }

    public let daemonGenerationID: String
    private let sharedSecret: Data
    private let sessionTTL: TimeInterval
    private let challengeTTL: TimeInterval
    private var challenges: [String: PendingChallenge] = [:]
    private var sessions: [String: SessionRecord] = [:]

    public init(
        sharedSecret: Data,
        daemonGenerationID: String = DeviceIdentityProvider.newDaemonGenerationID(),
        sessionTTL: TimeInterval = 1800,
        challengeTTL: TimeInterval = 30
    ) {
        self.sharedSecret = sharedSecret
        self.daemonGenerationID = daemonGenerationID
        self.sessionTTL = sessionTTL
        self.challengeTTL = challengeTTL
    }

    public func handleHandshake(_ request: IPCHandshakeRequest) throws -> IPCHandshakeResponse {
        pruneExpired()
        guard !request.clientName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !request.clientNonce.isEmpty else {
            throw IPCErrorPayload(code: "invalid_handshake", message: "Handshake missing clientName or clientNonce")
        }
        let low = max(request.minVersion, IPCProtocolConstants.minSupportedVersion)
        let high = min(request.maxVersion, IPCProtocolConstants.maxSupportedVersion)
        guard low <= high else {
            throw IPCErrorPayload(
                code: "unsupported_protocol_version",
                message: "No overlapping protocol version between client [\(request.minVersion), \(request.maxVersion)] and server [\(IPCProtocolConstants.minSupportedVersion), \(IPCProtocolConstants.maxSupportedVersion)]"
            )
        }

        let challengeID = "chl_" + CryptoUtilities.randomHex(byteCount: 16)
        let serverNonce = CryptoUtilities.randomHex(byteCount: 24)
        challenges[challengeID] = PendingChallenge(
            challengeID: challengeID,
            clientName: request.clientName,
            clientNonce: request.clientNonce,
            serverNonce: serverNonce,
            expiresAt: Date().addingTimeInterval(challengeTTL)
        )
        return IPCHandshakeResponse(
            negotiatedVersion: high,
            daemonGenerationID: daemonGenerationID,
            serverNonce: serverNonce,
            challengeID: challengeID
        )
    }

    public func handleAuthenticate(
        _ request: IPCAuthenticateRequest,
        peerUID: UInt32,
        peerPID: Int32?
    ) throws -> IPCAuthenticateResponse {
        pruneExpired()
        guard let challenge = challenges.removeValue(forKey: request.challengeID) else {
            throw IPCErrorPayload(code: "invalid_challenge", message: "Unknown or expired IPC authentication challenge")
        }
        guard challenge.expiresAt > Date() else {
            throw IPCErrorPayload(code: "challenge_expired", message: "IPC authentication challenge expired")
        }
        guard challenge.clientName == request.clientName else {
            throw IPCErrorPayload(code: "client_mismatch", message: "Client identity changed between handshake and authentication")
        }

        let expected = Self.computeAuthHMAC(
            sharedSecret: sharedSecret,
            challengeID: challenge.challengeID,
            clientNonce: challenge.clientNonce,
            serverNonce: challenge.serverNonce,
            clientName: challenge.clientName,
            daemonGenerationID: daemonGenerationID
        )
        guard CryptoUtilities.constantTimeEqual(expected, request.hmacHex) else {
            throw IPCErrorPayload(code: "auth_failed", message: "IPC cryptographic authentication failed")
        }

        let token = "tok_" + CryptoUtilities.randomHex(byteCount: 32)
        let expiry = Date().addingTimeInterval(sessionTTL)
        sessions[token] = SessionRecord(
            token: token,
            clientName: challenge.clientName,
            peerUID: peerUID,
            peerPID: peerPID,
            expiresAt: expiry
        )
        return IPCAuthenticateResponse(
            sessionToken: token,
            expiresAt: expiry,
            daemonGenerationID: daemonGenerationID
        )
    }

    public func validateSession(token: String?, peerUID: UInt32) throws -> String {
        pruneExpired()
        guard let token, let session = sessions[token] else {
            throw IPCErrorPayload(code: "unauthenticated", message: "Valid IPC session token is required")
        }
        guard session.expiresAt > Date() else {
            sessions.removeValue(forKey: token)
            throw IPCErrorPayload(code: "session_expired", message: "IPC session token expired")
        }
        guard session.peerUID == peerUID else {
            throw IPCErrorPayload(code: "peer_uid_mismatch", message: "Peer UID does not match authenticated session owner")
        }
        return session.clientName
    }

    public func revokeAllSessions() {
        challenges.removeAll()
        sessions.removeAll()
    }

    public static func computeAuthHMAC(
        sharedSecret: Data,
        challengeID: String,
        clientNonce: String,
        serverNonce: String,
        clientName: String,
        daemonGenerationID: String
    ) -> String {
        let message = [challengeID, clientNonce, serverNonce, clientName, daemonGenerationID].joined(separator: "|")
        return CryptoUtilities.hmacSHA256Hex(key: sharedSecret, message: message)
    }

    /// Loads or creates a `0600` owner-only IPC secret in a `0700` private state directory.
    public static func loadOrCreateSharedSecret(in directory: URL, filename: String = "ipc.secret") throws -> Data {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        chmod(directory.path, 0o700)

        let secretURL = directory.appendingPathComponent(filename)
        if fm.fileExists(atPath: secretURL.path) {
            let hex = try String(contentsOf: secretURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
            if hex.count >= 64 {
                chmod(secretURL.path, 0o600)
                return Data(hex.utf8)
            }
        }

        let generatedHex = CryptoUtilities.randomHex(byteCount: 32)
        let data = Data(generatedHex.utf8)
        try data.write(to: secretURL, options: [.atomic])
        chmod(secretURL.path, 0o600)
        return data
    }

    private func pruneExpired() {
        let now = Date()
        challenges = challenges.filter { $0.value.expiresAt > now }
        sessions = sessions.filter { $0.value.expiresAt > now }
    }
}
