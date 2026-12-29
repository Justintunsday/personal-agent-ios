import Foundation
import PersonalAgentContracts

public struct VisualLeaseRecord: Sendable, Equatable {
    public let leaseID: String
    public let taskID: String
    public let expectedBundleID: String
    public let scopeConfirmed: Bool
    public let inputAuthorized: Bool
    public let budget: VisualTaskBudget
    public let startedAt: Date
    public var actionsExecuted: Int
    public var pausedByUserTakeover: Bool
    public var disconnected: Bool
    public var awaitingPostActionReobservation: Bool
    public var lastActionObservationID: String?

    public init(
        leaseID: String = UUID().uuidString,
        taskID: String,
        expectedBundleID: String,
        scopeConfirmed: Bool,
        inputAuthorized: Bool,
        budget: VisualTaskBudget = VisualTaskBudget(),
        startedAt: Date = Date(),
        actionsExecuted: Int = 0,
        pausedByUserTakeover: Bool = false,
        disconnected: Bool = false,
        awaitingPostActionReobservation: Bool = false,
        lastActionObservationID: String? = nil
    ) {
        self.leaseID = leaseID
        self.taskID = taskID
        self.expectedBundleID = expectedBundleID
        self.scopeConfirmed = scopeConfirmed
        self.inputAuthorized = inputAuthorized
        self.budget = budget
        self.startedAt = startedAt
        self.actionsExecuted = actionsExecuted
        self.pausedByUserTakeover = pausedByUserTakeover
        self.disconnected = disconnected
        self.awaitingPostActionReobservation = awaitingPostActionReobservation
        self.lastActionObservationID = lastActionObservationID
    }
}

public enum VisualLeaseError: Error, Sendable, Equatable {
    case leaseAlreadyActive(activeLeaseID: String, activeTaskID: String)
    case screenScopeNotConfirmed
    case invalidTargetBundleID
    case leaseNotFound(String)
}

public enum VisualActionGateDecision: Sendable, Equatable {
    case allowed(actionIndex: Int, boundObservationID: String)
    case rejected(code: String, reason: String)
    case paused(code: String, reason: String)
    case handoffToUser(code: String, reason: String)
    case halted(code: String, reason: String)
}

public enum VisualVerificationOutcome: Sendable, Equatable {
    case verified(postObservationID: String, independentReadbackConfirmed: Bool)
    case submittedUnverified(transportStatus: String, reason: String)
}

/// Visual Execution & Observation Safety Guard implementing Spec §18.2, §18.3, §18.4.
/// - Single exclusive input control lease at any time.
/// - Requires explicit screen observation scope confirmation before starting.
/// - Enforces `PolicyEngine` outbound consent for `DataCategory.screenshots` before vision upload.
/// - Keeps screenshot observation metadata ephemeral in memory only (cleared on disconnect/new snapshot).
/// - Binds every action to the latest `observationID` (`stale_observation` rejection) and requires re-observation after every action.
/// - Enforces foreground app verification, 10-action / 120-second default budgets, lock-screen halt,
///   user-takeover pause, disconnect non-replay, sensitive/secure field handoff, and `insert_text` <= 1024 UTF-16 code units without Return/auto-submit.
/// - Never treats `submitted`/`completed`/`accepted` as verified completion without post-action re-observation.
public actor VisualObservationGuard {
    public static let maxInsertTextUTF16Units = 1024

    private let policyEngine: PolicyEngine
    private let store: SQLiteStore
    private var activeLease: VisualLeaseRecord?
    private var currentObservation: VisualObservationSnapshot?
    private var disconnectedLeaseIDs: Set<String> = []

    public init(policyEngine: PolicyEngine, store: SQLiteStore) {
        self.policyEngine = policyEngine
        self.store = store
    }

    public func currentLease() -> VisualLeaseRecord? {
        activeLease
    }

    public func latestObservation() -> VisualObservationSnapshot? {
        currentObservation
    }

    // MARK: - Single Exclusive Input Control Lease (Spec §18.2)

    public func acquireLease(
        taskID: String,
        expectedBundleID: String,
        scopeConfirmed: Bool,
        inputAuthorized: Bool,
        budget: VisualTaskBudget = VisualTaskBudget(),
        now: Date = Date()
    ) async throws -> VisualLeaseRecord {
        guard scopeConfirmed else {
            throw VisualLeaseError.screenScopeNotConfirmed
        }
        let cleanedBundle = expectedBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedBundle.isEmpty else {
            throw VisualLeaseError.invalidTargetBundleID
        }
        if let existing = activeLease, !existing.disconnected {
            throw VisualLeaseError.leaseAlreadyActive(activeLeaseID: existing.leaseID, activeTaskID: existing.taskID)
        }

        let lease = VisualLeaseRecord(
            taskID: taskID,
            expectedBundleID: cleanedBundle,
            scopeConfirmed: scopeConfirmed,
            inputAuthorized: inputAuthorized,
            budget: budget,
            startedAt: now
        )
        activeLease = lease
        currentObservation = nil

        try? await store.appendAuditEvent(AuditEventRecord(
            taskID: taskID,
            category: "visual_guard",
            action: "acquire_lease",
            decision: "granted",
            actor: "visual_observation_guard",
            detail: "lease=\(lease.leaseID) bundle=\(cleanedBundle) max_actions=\(budget.maxInputActions) max_sec=\(Int(budget.maxDurationSeconds))"
        ))
        return lease
    }

    /// Active disconnect & ephemeral screenshot cleanup on session end (Spec §18.2).
    public func releaseLease(leaseID: String, reason: String = "session_ended") async {
        guard let lease = activeLease, lease.leaseID == leaseID else { return }
        disconnectedLeaseIDs.insert(leaseID)
        activeLease = nil
        currentObservation = nil

        try? await store.appendAuditEvent(AuditEventRecord(
            taskID: lease.taskID,
            category: "visual_guard",
            action: "release_lease",
            decision: "disconnected",
            actor: "visual_observation_guard",
            detail: "lease=\(leaseID) reason=\(reason) actions=\(lease.actionsExecuted)"
        ))
    }

    // MARK: - Outbound Screenshot Consent Gate (Spec §14.1, §18.2)

    public func verifyScreenshotOutboundConsent(
        providerID: String,
        modelID: String,
        localOnlyRequested: Bool = false
    ) async -> OutboundPolicyDecision {
        let decision = await policyEngine.evaluateOutboundSharing(
            providerID: providerID,
            modelID: modelID,
            requestedCategories: [.screenshots],
            rawUserMessage: nil,
            localOnlyRequested: localOnlyRequested
        )
        let decisionLabel: String
        let detail: String
        switch decision {
        case .allowed:
            decisionLabel = "allowed"
            detail = "provider=\(providerID) model=\(modelID) category=screenshots"
        case .denied(let code, let reason):
            decisionLabel = "denied_\(code)"
            detail = reason
        }
        try? await store.appendAuditEvent(AuditEventRecord(
            taskID: activeLease?.taskID,
            category: "privacy_outbound",
            action: "screenshot_upload",
            decision: decisionLabel,
            actor: "visual_observation_guard",
            detail: detail
        ))
        return decision
    }

    // MARK: - Observation Updates, Takeover, Lock Screen, Disconnect

    /// Registers an ephemeral in-memory observation snapshot (JPEG payload never persisted).
    /// Returns false if screen is locked and lease was automatically halted.
    @discardableResult
    public func recordObservation(_ snapshot: VisualObservationSnapshot, leaseID: String) async throws -> Bool {
        guard var lease = activeLease, lease.leaseID == leaseID else {
            throw VisualLeaseError.leaseNotFound(leaseID)
        }
        guard !lease.disconnected else {
            return false
        }

        // Spec §18.2: Immediately stop visual operations when screen locks
        if snapshot.isScreenLocked {
            currentObservation = nil
            lease.disconnected = true
            activeLease = nil
            disconnectedLeaseIDs.insert(leaseID)
            try? await store.appendAuditEvent(AuditEventRecord(
                taskID: lease.taskID,
                category: "visual_guard",
                action: "observe",
                decision: "halted_screen_locked",
                actor: "visual_observation_guard",
                detail: "obs=\(snapshot.observationID)"
            ))
            return false
        }

        currentObservation = snapshot
        if lease.awaitingPostActionReobservation, snapshot.observationID != lease.lastActionObservationID {
            lease.awaitingPostActionReobservation = false
        }
        activeLease = lease
        return true
    }

    /// Spec §18.2: Pause visual automation when user takes over screen touch/control.
    public func signalUserTakeover(leaseID: String) async throws {
        guard var lease = activeLease, lease.leaseID == leaseID else {
            throw VisualLeaseError.leaseNotFound(leaseID)
        }
        lease.pausedByUserTakeover = true
        currentObservation = nil
        activeLease = lease

        try? await store.appendAuditEvent(AuditEventRecord(
            taskID: lease.taskID,
            category: "visual_guard",
            action: "user_takeover",
            decision: "paused",
            actor: "user",
            detail: "lease=\(leaseID)"
        ))
    }

    /// Resumes a user-paused lease ONLY with a freshly captured post-takeover observation.
    public func resumeAfterUserTakeover(leaseID: String, freshObservation: VisualObservationSnapshot) async throws -> Bool {
        guard var lease = activeLease, lease.leaseID == leaseID else {
            throw VisualLeaseError.leaseNotFound(leaseID)
        }
        guard !lease.disconnected else { return false }
        lease.pausedByUserTakeover = false
        lease.awaitingPostActionReobservation = false
        activeLease = lease
        return try await recordObservation(freshObservation, leaseID: leaseID)
    }

    /// Spec §18.2: On transport disconnect, discard observation and forbid replaying queued inputs.
    public func signalDisconnect(leaseID: String, reason: String = "transport_disconnected") async {
        guard var lease = activeLease, lease.leaseID == leaseID else {
            disconnectedLeaseIDs.insert(leaseID)
            return
        }
        lease.disconnected = true
        activeLease = lease
        currentObservation = nil
        disconnectedLeaseIDs.insert(leaseID)

        try? await store.appendAuditEvent(AuditEventRecord(
            taskID: lease.taskID,
            category: "visual_guard",
            action: "disconnect",
            decision: "disconnected_no_replay",
            actor: "visual_observation_guard",
            detail: "lease=\(leaseID) reason=\(reason)"
        ))
    }

    // MARK: - Action Gate (Spec §18.2 & §18.3)

    public func validateAndConsumeAction(
        _ request: VisualActionRequest,
        now: Date = Date()
    ) async -> VisualActionGateDecision {
        if disconnectedLeaseIDs.contains(request.leaseID) {
            return .rejected(
                code: "disconnected_no_replay",
                reason: "连接已中断，禁止在断连后重放任何输入动作（Spec §18.2）。"
            )
        }
        guard var lease = activeLease, lease.leaseID == request.leaseID else {
            return .rejected(
                code: "lease_not_active",
                reason: "未持有有效的视觉输入控制租约。"
            )
        }
        if lease.disconnected {
            return .rejected(
                code: "disconnected_no_replay",
                reason: "当前租约已断开连接，禁止重放输入。"
            )
        }
        if lease.pausedByUserTakeover {
            return .paused(
                code: "user_takeover_paused",
                reason: "检测到用户已接管屏幕，视觉任务已暂停，需重新观察并确认后再继续。"
            )
        }
        guard lease.inputAuthorized else {
            return .rejected(
                code: "input_not_authorized",
                reason: "当前视觉会话未获得输入授权，仅允许观察。"
            )
        }
        if now.timeIntervalSince(lease.startedAt) > lease.budget.maxDurationSeconds {
            return .paused(
                code: "visual_duration_budget_exceeded",
                reason: "已超过单次视觉任务最长时长预算（\(Int(lease.budget.maxDurationSeconds)) 秒），任务暂停等待用户确认。"
            )
        }
        if lease.actionsExecuted >= lease.budget.maxInputActions {
            return .paused(
                code: "visual_action_budget_exceeded",
                reason: "已达到单次视觉任务最大输入步骤预算（\(lease.budget.maxInputActions) 步），任务暂停等待用户确认。"
            )
        }
        if lease.awaitingPostActionReobservation {
            return .rejected(
                code: "reobservation_required",
                reason: "上一步动作后尚未重新观察新画面，禁止连续盲操作（Spec §18.2）。"
            )
        }
        guard let obs = currentObservation else {
            return .rejected(
                code: "missing_observation",
                reason: "缺少有效屏幕观察快照，禁止执行视觉输入。"
            )
        }
        if obs.isScreenLocked {
            await releaseLease(leaseID: lease.leaseID, reason: "screen_locked")
            return .halted(
                code: "screen_locked",
                reason: "检测到设备已锁屏，已立即停止视觉操作并释放租约。"
            )
        }
        if obs.isSensitiveScreen {
            return .handoffToUser(
                code: "sensitive_screen_handoff",
                reason: "当前位于敏感页面（支付/密码/认证等），禁止自动操作，请由用户接手完成。"
            )
        }
        if obs.frontmostBundleID != lease.expectedBundleID || request.expectedBundleID != lease.expectedBundleID {
            return .rejected(
                code: "foreground_app_mismatch",
                reason: "当前前台应用（\(obs.frontmostBundleID)）与任务目标应用（\(lease.expectedBundleID)）不一致，已阻止误操作。"
            )
        }
        if request.boundObservationID != obs.observationID {
            return .rejected(
                code: "stale_observation",
                reason: "操作绑定的画面版本（\(request.boundObservationID)）已过期（最新为 \(obs.observationID)），已丢弃旧坐标。"
            )
        }

        // Validate kind-specific constraints (Spec §18.2 & §18.3)
        switch request.kind {
        case .tap:
            guard let x = request.normalizedX, let y = request.normalizedY,
                  x.isFinite, y.isFinite, x >= 0, x <= 1, y >= 0, y <= 1 else {
                return .rejected(code: "invalid_coordinates", reason: "点击坐标超出 [0, 1] 归一化范围。")
            }

        case .swipe:
            guard let x1 = request.normalizedX, let y1 = request.normalizedY,
                  let x2 = request.endNormalizedX, let y2 = request.endNormalizedY,
                  x1.isFinite, y1.isFinite, x2.isFinite, y2.isFinite,
                  x1 >= 0, x1 <= 1, y1 >= 0, y1 <= 1, x2 >= 0, x2 <= 1, y2 >= 0, y2 <= 1 else {
                return .rejected(code: "invalid_coordinates", reason: "滑动起止坐标超出 [0, 1] 归一化范围。")
            }

        case .insertText:
            guard obs.inputDiagnostics.literalTextReady else {
                return .rejected(
                    code: "literal_text_not_ready",
                    reason: "底层输入后端未就绪（literal_text_ready=false），拒绝文本输入。"
                )
            }
            if obs.inputDiagnostics.isSecureTextField {
                return .handoffToUser(
                    code: "secure_field_forbidden",
                    reason: "检测到安全输入框/密码框，禁止自主输入，请由用户手动输入（Spec §18.3）。"
                )
            }
            guard obs.inputDiagnostics.editableFocusConfirmed else {
                return .rejected(
                    code: "editable_focus_unconfirmed",
                    reason: "无法确认当前焦点处于可编辑输入框，禁止自主输入（Spec §18.3）。"
                )
            }
            guard let text = request.text, !text.isEmpty else {
                return .rejected(code: "empty_text", reason: "输入文本不能为空。")
            }
            guard text.utf16.count <= Self.maxInsertTextUTF16Units else {
                return .rejected(
                    code: "text_length_limit_exceeded",
                    reason: "输入文本长度（\(text.utf16.count) UTF-16 code units）超过上限 \(Self.maxInsertTextUTF16Units)（Spec §18.3）。"
                )
            }
            if text.contains("\n") || text.contains("\r") {
                return .rejected(
                    code: "auto_return_submit_forbidden",
                    reason: "insert_text 禁止包含回车/换行或自动提交表单与发送消息（Spec §18.3）。"
                )
            }

        case .launchApp:
            guard let target = request.targetBundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !target.isEmpty else {
                return .rejected(code: "missing_target_bundle", reason: "启动应用动作缺少目标 Bundle ID。")
            }
        }

        // Consume step budget and require fresh re-observation before any subsequent action
        lease.actionsExecuted += 1
        lease.awaitingPostActionReobservation = true
        lease.lastActionObservationID = obs.observationID
        activeLease = lease

        try? await store.appendAuditEvent(AuditEventRecord(
            taskID: lease.taskID,
            category: "visual_guard",
            action: request.kind.rawValue,
            decision: "allowed_step_\(lease.actionsExecuted)",
            actor: "visual_observation_guard",
            detail: "obs=\(obs.observationID) bundle=\(obs.frontmostBundleID)"
        ))

        return .allowed(actionIndex: lease.actionsExecuted, boundObservationID: obs.observationID)
    }

    // MARK: - Post-Action Truthful Completion Check (Spec §18.4)

    /// Spec §18.4: `submitted`, `completed`, and `accepted` ONLY represent input submission, NEVER verified completion.
    /// True completion requires a newer post-action screenshot confirming both target UI and target field.
    public static func evaluatePostActionVerification(
        transportStatus: String,
        preObservationID: String,
        postObservation: VisualObservationSnapshot?,
        targetUIConfirmed: Bool,
        targetFieldConfirmed: Bool,
        independentReadbackConfirmed: Bool = false
    ) -> VisualVerificationOutcome {
        let normalizedStatus = transportStatus.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let post = postObservation else {
            return .submittedUnverified(
                transportStatus: normalizedStatus,
                reason: "仅收到输入提交状态（\(normalizedStatus)），尚无动作后新截图，不能宣称已完成（Spec §18.4）。"
            )
        }
        guard post.observationID != preObservationID else {
            return .submittedUnverified(
                transportStatus: normalizedStatus,
                reason: "动作后画面版本未更新（仍为 \(preObservationID)），无法确认界面真实变化（Spec §18.4）。"
            )
        }
        guard targetUIConfirmed && targetFieldConfirmed else {
            return .submittedUnverified(
                transportStatus: normalizedStatus,
                reason: "已获取新截图（\(post.observationID)），但尚未同时确认目标界面与目标字段状态，不能标记为已验证完成。"
            )
        }
        return .verified(
            postObservationID: post.observationID,
            independentReadbackConfirmed: independentReadbackConfirmed
        )
    }
}
