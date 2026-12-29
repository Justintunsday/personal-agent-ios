import Foundation
import PersonalAgentContracts

/// Transport selection policy matching Spec §6.3:
/// Prefer XPC on iOS when MachServices registration is verified on target RootHide;
/// fall back cleanly to protected Unix Domain Socket in incompatible environments.
public enum IPCTransportSelection: String, Codable, Sendable, Equatable {
    case xpcMachService = "xpc_mach_service"
    case protectedUnixDomainSocket = "protected_unix_domain_socket"
}

/// Phase 0 XPC capability probe and fallback coordinator.
public struct IPCTransportNegotiator: Sendable {
    public static let agentdMachServiceName = "com.personalagent.agentd"
    public static let execdMachServiceName = "com.personalagent.agent-execd"

    public let preferredSocketDirectory: URL

    public init(preferredSocketDirectory: URL) {
        self.preferredSocketDirectory = preferredSocketDirectory
    }

    public var agentdSocketPath: String {
        preferredSocketDirectory.appendingPathComponent("agentd.sock").path
    }

    public var execdSocketPath: String {
        preferredSocketDirectory.appendingPathComponent("agent-execd.sock").path
    }

    /// Determines active transport. On Linux/macOS host or before XPC Mach service verification on RootHide,
    /// returns `.protectedUnixDomainSocket` (which enforces peer UID + HMAC auth + 0700/0600 permissions).
    public func selectTransport(xpcMachVerifiedOnTarget: Bool = false) -> IPCTransportSelection {
        #if os(iOS)
        if xpcMachVerifiedOnTarget {
            return .xpcMachService
        }
        return .protectedUnixDomainSocket
        #else
        return .protectedUnixDomainSocket
        #endif
    }
}
