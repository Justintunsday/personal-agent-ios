import Foundation

/// Phase 5 contracts covering:
/// - Local Codex CLI App Server JSON-RPC & `codex exec --json` headless events (Spec §11.4, §11.5, §26 Phase 5)
/// - System Entry Bridges: Siri Native Bridge, App Intents/Shortcuts, Widget & Live Activity snapshots (Spec §22, §26 Phase 5)
/// - Optional On-Device Local Model boundary & honest offline capability advertisement (Spec §4.3, §31)

// MARK: - Codex CLI Isolation & App Server Contracts (Spec §11.4, §11.5)

/// Entitlement keys known to break UID-only isolation on jailbroken iOS (Spec §11.5).
public enum CodexDangerousEntitlement: String, Codable, Sendable, CaseIterable {
    case platformApplication = "platform-application"
    case noSandbox = "com.apple.private.security.no-sandbox"
    case appBundles = "com.apple.private.security.storage.AppBundles"
    case appDataContainers = "com.apple.private.security.storage.AppDataContainers"
}

public struct CodexIsolationAuditReport: Codable, Sendable, Equatable {
    public let binaryPath: String
    public let auditedAt: Date
    public let dangerousEntitlementsFound: [CodexDangerousEntitlement]
    public let enforceableOSIsolationProven: Bool
    public let automatedExecutionAllowed: Bool
    public let summary: String

    public init(
        binaryPath: String,
        auditedAt: Date = Date(),
        dangerousEntitlementsFound: [CodexDangerousEntitlement],
        enforceableOSIsolationProven: Bool,
        summary: String
    ) {
        self.binaryPath = binaryPath
        self.auditedAt = auditedAt
        self.dangerousEntitlementsFound = dangerousEntitlementsFound
        self.enforceableOSIsolationProven = enforceableOSIsolationProven
        // Spec §11.5: Automated execution is allowed ONLY when zero dangerous entitlements
        // are present AND enforceable OS-level isolation beyond UID 501 has been proven.
        self.automatedExecutionAllowed = dangerousEntitlementsFound.isEmpty && enforceableOSIsolationProven
        self.summary = summary
    }
}

/// Strictly scoped software engineering task handoff payload for Codex CLI (Spec §11.4).
/// Never includes unrelated personal memories, private files, credentials, or auto-push privileges.
public struct CodexDevelopmentTaskSpec: Codable, Sendable, Equatable {
    public let localTaskID: String
    public let repositoryPath: String
    public let branchName: String
    public let taskDescription: String
    public let relevantErrorContext: String?
    public let attachmentPaths: [String]
    public let writableWorkspaceRoot: String
    public let maxDurationSeconds: TimeInterval
    public let allowGitPush: Bool
    public let allowCreatePublicRepo: Bool
    public let allowMergePR: Bool
    public let allowReleasePublish: Bool

    public init(
        localTaskID: String,
        repositoryPath: String,
        branchName: String,
        taskDescription: String,
        relevantErrorContext: String? = nil,
        attachmentPaths: [String] = [],
        writableWorkspaceRoot: String,
        maxDurationSeconds: TimeInterval = 300,
        allowGitPush: Bool = false,
        allowCreatePublicRepo: Bool = false,
        allowMergePR: Bool = false,
        allowReleasePublish: Bool = false
    ) {
        self.localTaskID = localTaskID
        self.repositoryPath = repositoryPath
        self.branchName = branchName
        self.taskDescription = taskDescription
        self.relevantErrorContext = relevantErrorContext
        self.attachmentPaths = attachmentPaths
        self.writableWorkspaceRoot = writableWorkspaceRoot
        self.maxDurationSeconds = maxDurationSeconds
        self.allowGitPush = allowGitPush
        self.allowCreatePublicRepo = allowCreatePublicRepo
        self.allowMergePR = allowMergePR
        self.allowReleasePublish = allowReleasePublish
    }
}

/// Spec §11.5 fallback deliverable when OS isolation cannot be enforced:
/// a structured, human-reviewable task bundle (ZERO automated code execution).
public struct CodexReviewableTaskBundle: Codable, Sendable, Equatable {
    public let bundleID: String
    public let localTaskID: String
    public let generatedAt: Date
    public let isolationReason: String
    public let repositoryPath: String
    public let branchName: String
    public let taskSummary: String
    public let recommendedManualCommands: [String]
    public let blockedAutomaticActions: [String]

    public init(
        bundleID: String = UUID().uuidString,
        localTaskID: String,
        generatedAt: Date = Date(),
        isolationReason: String,
        repositoryPath: String,
        branchName: String,
        taskSummary: String,
        recommendedManualCommands: [String],
        blockedAutomaticActions: [String]
    ) {
        self.bundleID = bundleID
        self.localTaskID = localTaskID
        self.generatedAt = generatedAt
        self.isolationReason = isolationReason
        self.repositoryPath = repositoryPath
        self.branchName = branchName
        self.taskSummary = taskSummary
        self.recommendedManualCommands = recommendedManualCommands
        self.blockedAutomaticActions = blockedAutomaticActions
    }
}

public enum CodexAppServerMethod: String, Codable, Sendable, CaseIterable {
    case initialize
    case threadStart = "thread/start"
    case threadResume = "thread/resume"
    case threadRead = "thread/read"
    case turnStart = "turn/start"
    case turnInterrupt = "turn/interrupt"
}

public struct CodexSessionMapping: Codable, Sendable, Equatable {
    public let localTaskID: String
    public let threadID: String
    public let turnID: String
    public let workspaceRoot: String
    public let updatedAt: Date

    public init(
        localTaskID: String,
        threadID: String,
        turnID: String,
        workspaceRoot: String,
        updatedAt: Date = Date()
    ) {
        self.localTaskID = localTaskID
        self.threadID = threadID
        self.turnID = turnID
        self.workspaceRoot = workspaceRoot
        self.updatedAt = updatedAt
    }
}

public struct CodexExecEvent: Codable, Sendable, Equatable {
    public let type: String
    public let threadID: String?
    public let turnID: String?
    public let message: String?
    public let diffSummary: String?
    public let testsPassed: Bool?
    public let requiresApproval: Bool
    public let rawLine: String

    public init(
        type: String,
        threadID: String? = nil,
        turnID: String? = nil,
        message: String? = nil,
        diffSummary: String? = nil,
        testsPassed: Bool? = nil,
        requiresApproval: Bool = false,
        rawLine: String
    ) {
        self.type = type
        self.threadID = threadID
        self.turnID = turnID
        self.message = message
        self.diffSummary = diffSummary
        self.testsPassed = testsPassed
        self.requiresApproval = requiresApproval
        self.rawLine = rawLine
    }
}

// MARK: - System Entry Contracts: Siri Native Bridge, App Intents, Widget & Live Activity (Spec §22, §26 Phase 5)

public enum SystemEntrySource: String, Codable, Sendable, CaseIterable {
    case siriNativeBridge = "siri_native_bridge"
    case appIntent = "app_intent"
    case shortcuts = "shortcuts"
    case widget = "widget"
    case liveActivity = "live_activity"
}

public struct SystemEntryInvocation: Codable, Sendable, Equatable {
    public let requestID: String
    public let source: SystemEntrySource
    public let utterance: String
    public let conversationID: String?
    public let isDeviceLocked: Bool
    public let localOnly: Bool

    public init(
        requestID: String = UUID().uuidString,
        source: SystemEntrySource,
        utterance: String,
        conversationID: String? = nil,
        isDeviceLocked: Bool = false,
        localOnly: Bool = false
    ) {
        self.requestID = requestID
        self.source = source
        self.utterance = utterance
        self.conversationID = conversationID
        self.isDeviceLocked = isDeviceLocked
        self.localOnly = localOnly
    }
}

public struct SystemEntryResponse: Codable, Sendable, Equatable {
    public let requestID: String
    public let source: SystemEntrySource
    public let routedViaAgentd: Bool
    public let directRootBackendUsed: Bool
    public let spokenSummary: String
    public let lockScreenSafeSummary: String
    public let requiresAppOpenForApproval: Bool
    public let pendingApprovalID: String?
    public let taskID: String?
    public let taskState: TaskState?

    public init(
        requestID: String,
        source: SystemEntrySource,
        routedViaAgentd: Bool = true,
        directRootBackendUsed: Bool = false,
        spokenSummary: String,
        lockScreenSafeSummary: String,
        requiresAppOpenForApproval: Bool = false,
        pendingApprovalID: String? = nil,
        taskID: String? = nil,
        taskState: TaskState? = nil
    ) {
        self.requestID = requestID
        self.source = source
        self.routedViaAgentd = routedViaAgentd
        self.directRootBackendUsed = directRootBackendUsed
        self.spokenSummary = spokenSummary
        self.lockScreenSafeSummary = lockScreenSafeSummary
        self.requiresAppOpenForApproval = requiresAppOpenForApproval
        self.pendingApprovalID = pendingApprovalID
        self.taskID = taskID
        self.taskState = taskState
    }
}

/// Privacy-safe Widget & Live Activity projection (Spec §19.4, §22, §26 Phase 5).
public struct LiveActivityTaskStateSnapshot: Codable, Sendable, Equatable {
    public let activeTaskCount: Int
    public let pendingApprovalCount: Int
    public let waitingDotTaskCount: Int
    public let primaryTaskID: String?
    public let primaryTaskState: TaskState?
    public let unlockedBannerText: String
    public let lockScreenSafeText: String
    public let updatedAt: Date

    public init(
        activeTaskCount: Int,
        pendingApprovalCount: Int,
        waitingDotTaskCount: Int,
        primaryTaskID: String? = nil,
        primaryTaskState: TaskState? = nil,
        unlockedBannerText: String,
        lockScreenSafeText: String,
        updatedAt: Date = Date()
    ) {
        self.activeTaskCount = activeTaskCount
        self.pendingApprovalCount = pendingApprovalCount
        self.waitingDotTaskCount = waitingDotTaskCount
        self.primaryTaskID = primaryTaskID
        self.primaryTaskState = primaryTaskState
        self.unlockedBannerText = unlockedBannerText
        self.lockScreenSafeText = lockScreenSafeText
        self.updatedAt = updatedAt
    }
}

// MARK: - Optional On-Device Local Model Boundary (Spec §4.3, §31)

public struct LocalModelProfile: Codable, Sendable, Equatable {
    public let modelID: String
    public let engineName: String
    public let modelPath: String
    public let estimatedPeakMemoryMB: Int
    public let supportsStructuredJSON: Bool
    public let deviceVerified: Bool

    public init(
        modelID: String,
        engineName: String,
        modelPath: String,
        estimatedPeakMemoryMB: Int,
        supportsStructuredJSON: Bool,
        deviceVerified: Bool = false
    ) {
        self.modelID = modelID
        self.engineName = engineName
        self.modelPath = modelPath
        self.estimatedPeakMemoryMB = estimatedPeakMemoryMB
        self.supportsStructuredJSON = supportsStructuredJSON
        self.deviceVerified = deviceVerified
    }
}

public enum LocalModelAvailability: Sendable, Equatable {
    case unconfigured(honestExplanation: String)
    case unverifiedOnDevice(profile: LocalModelProfile, reason: String)
    case memoryBudgetExceeded(profile: LocalModelProfile, maxAllowedMB: Int)
    case ready(profile: LocalModelProfile)
}
