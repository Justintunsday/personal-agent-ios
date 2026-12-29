import Foundation
import PersonalAgentContracts

/// Phase 2–5 external/specialized executor boundaries (Spec §11, §23.2, §31).
/// Phase 1 guarantees zero idle Node/OpenCode/Codex/Dot processes and enforces isolation gates before activation.

public enum SpecializedExecutorStatus: Sendable, Equatable {
    case disabledByPhase(phase: String, reason: String)
    case disabledPendingIsolation(reason: String)
}

public protocol SpecializedExecutorBoundary: Sendable {
    var executorKind: ExecutorKind { get }
    var activeProcessCount: Int { get }
    var readinessStatus: SpecializedExecutorStatus { get }
}

/// Phase 3 OpenAI Dot / dots-bridge boundary (Spec §20, §25.1).
/// Strictly separates delivery_status from reply_status and denies Dot automatic local device privilege.
public struct DotAdapterBoundary: SpecializedExecutorBoundary {
    public let executorKind: ExecutorKind = .dot
    public let activeProcessCount: Int = 0
    public let readinessStatus: SpecializedExecutorStatus = .disabledByPhase(
        phase: "Phase 3",
        reason: "Ordinary chat and simple device tasks must not route through dots-bridge (Spec §3.1, §26)"
    )

    public init() {}
}

/// Phase 4 OpenCode CLI 2.6.7-2 boundary (Spec §11.3, §25.4).
public struct OpenCodeAdapterBoundary: SpecializedExecutorBoundary {
    public let executorKind: ExecutorKind = .opencode
    public let activeProcessCount: Int = 0
    public let readinessStatus: SpecializedExecutorStatus = .disabledByPhase(
        phase: "Phase 4",
        reason: "Ordinary chat and bounded local actions must not spawn Node.js/OpenCode (Spec §3.2, §23.2)"
    )

    public init() {}
}

/// Phase 5 Codex CLI native Rust boundary (Spec §11.4, §11.5, §25.6).
/// Automated execution stays HARD-DISABLED until OS isolation beyond UID 501 is empirically proven.
public struct CodexAdapterBoundary: SpecializedExecutorBoundary {
    public let executorKind: ExecutorKind = .codex
    public let activeProcessCount: Int = 0
    public let readinessStatus: SpecializedExecutorStatus = .disabledPendingIsolation(
        reason: "Community RootHide codex entitlements include no-sandbox + AppBundles + AppDataContainers; automated execution disabled per Spec §11.5"
    )

    public init() {}
}

/// Phase 4 iOSRemoteBridge visual automation boundary (Spec §18, §25.3).
public struct RemoteBridgeAdapterBoundary: SpecializedExecutorBoundary {
    public let executorKind: ExecutorKind = .vision
    public let activeProcessCount: Int = 0
    public let readinessStatus: SpecializedExecutorStatus = .disabledByPhase(
        phase: "Phase 4",
        reason: "Visual observation via iOSRemoteBridge codex/device-observation scheduled for Phase 4"
    )

    public init() {}
}

/// Optional offline local model boundary (Spec §4.3, §31).
/// Never claims arbitrary offline NLU when no verified local model is installed.
public struct LocalModelAdapterBoundary: SpecializedExecutorBoundary {
    public let executorKind: ExecutorKind = .localModel
    public let activeProcessCount: Int = 0
    public let readinessStatus: SpecializedExecutorStatus = .disabledByPhase(
        phase: "Phase 5+",
        reason: "No verified on-device model configured; offline mode limited to deterministic authorized operations (Spec §31)"
    )

    public init() {}
}
