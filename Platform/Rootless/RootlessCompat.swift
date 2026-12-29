import Foundation
import PersonalAgentContracts

/// Secondary Rootless compatibility helpers (iOS 16.1.1 / Build 20B101 / Dopamine, Spec §2).
/// Never treated as the primary Phase 0/1 deployment blocker.
public enum RootlessCompat {
    public static let legacyVerifiedVersion = "16.1.1"
    public static let legacyVerifiedBuild = "20B101"

    public static func isLegacyVerifiedEnvironment(_ snapshot: PlatformEnvironmentSnapshot) -> Bool {
        snapshot.bootstrapType == .rootless
            && snapshot.iosVersion == legacyVerifiedVersion
            && snapshot.iosBuild == legacyVerifiedBuild
            && (snapshot.deviceKind == .physicalIPhone || snapshot.deviceKind == .vphone)
    }
}

/// Detects RootHide randomized bootstrap changes across re-jailbreaks and drives Spec §7.2 recovery steps:
/// 1. Re-detect root
/// 2. Signal IPC re-establishment
/// 3. Re-check component versions
/// 4. Invalidate prior generation/permits
/// 5. Refresh capability registry
/// 6. Return flag requiring task reconciliation
public struct RootHideEnvironmentTracker: Sendable {
    private let stateFileURL: URL

    public init(stateDirectory: URL) {
        self.stateFileURL = stateDirectory.appendingPathComponent("last_bootstrap_root.txt")
    }

    public struct ChangeReport: Sendable, Equatable {
        public let previousRoot: String?
        public let currentRoot: String?
        public let environmentChanged: Bool
        public let requiresTaskReconciliation: Bool

        public init(previousRoot: String?, currentRoot: String?, environmentChanged: Bool, requiresTaskReconciliation: Bool) {
            self.previousRoot = previousRoot
            self.currentRoot = currentRoot
            self.environmentChanged = environmentChanged
            self.requiresTaskReconciliation = requiresTaskReconciliation
        }
    }

    public func recordAndDetectChange(currentRoot: String?) -> ChangeReport {
        let previous = try? String(contentsOf: stateFileURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPrevious = (previous?.isEmpty == true) ? nil : previous
        let changed = normalizedPrevious != nil && normalizedPrevious != currentRoot

        if let currentRoot {
            try? FileManager.default.createDirectory(
                at: stateFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? currentRoot.write(to: stateFileURL, atomically: true, encoding: .utf8)
        }

        return ChangeReport(
            previousRoot: normalizedPrevious,
            currentRoot: currentRoot,
            environmentChanged: changed,
            requiresTaskReconciliation: changed
        )
    }
}
