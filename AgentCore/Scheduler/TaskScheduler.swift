import Foundation
import PersonalAgentContracts

public enum SchedulerError: Error, Sendable, Equatable {
    case invalidStateTransition(from: TaskState, to: TaskState)
    case resourceBusy(String)
    case conversationGenerationBusy(String)
    case heavyExecutorBusy
    case taskNotFound(String)
}

/// Persistent Task Scheduler with strict state-machine enforcement, resource mutexes,
/// concurrency budgets, and crash/restart `Unknown` recovery (Spec §15.1–§15.3, §19.2).
public actor TaskScheduler {
    private let store: SQLiteStore
    private let eventBus: AgentEventBus

    // Concurrency & resource mutex tracking (Spec §15.3)
    private var activeConversationGenerations: Set<String> = []
    private var activeReadOnlyCount: Int = 0
    private let maxConcurrentReadOnly: Int = 3
    private var lockedResources: Set<String> = []
    private var heavyExecutorActive: Bool = false

    public init(store: SQLiteStore, eventBus: AgentEventBus) {
        self.store = store
        self.eventBus = eventBus
    }

    public func createTask(_ task: TaskRecord) async throws -> TaskRecord {
        try await store.upsertTask(task)
        try await store.appendTaskEvent(TaskEventRecord(
            taskID: task.id,
            eventType: "task_created",
            state: task.state,
            message: "Task created: \(task.title)"
        ))
        await eventBus.publish(
            kind: .taskStateChanged,
            conversationID: task.conversationID,
            taskID: task.id,
            task: task
        )
        return task
    }

    @discardableResult
    public func transition(
        taskID: String,
        to nextState: TaskState,
        summary: String? = nil,
        errorReason: String? = nil,
        eventMessage: String? = nil
    ) async throws -> TaskRecord {
        guard var task = try await store.getTask(id: taskID) else {
            throw SchedulerError.taskNotFound(taskID)
        }
        guard task.state == nextState || task.state.canTransition(to: nextState) else {
            throw SchedulerError.invalidStateTransition(from: task.state, to: nextState)
        }
        task.state = nextState
        if let summary { task.summary = summary }
        if let errorReason { task.errorReason = errorReason }
        task.updatedAt = Date()

        try await store.upsertTask(task)
        try await store.appendTaskEvent(TaskEventRecord(
            taskID: task.id,
            eventType: "state_transition",
            state: nextState,
            message: eventMessage ?? "Transitioned to \(nextState.rawValue)"
        ))
        await eventBus.publish(
            kind: .taskStateChanged,
            conversationID: task.conversationID,
            taskID: task.id,
            task: task
        )
        return task
    }

    // MARK: - Concurrency & Resource-Level Mutual Exclusion (Spec §15.3)

    public func acquireConversationSlot(_ conversationID: String) throws {
        guard !activeConversationGenerations.contains(conversationID) else {
            throw SchedulerError.conversationGenerationBusy(conversationID)
        }
        activeConversationGenerations.insert(conversationID)
    }

    public func releaseConversationSlot(_ conversationID: String) {
        activeConversationGenerations.remove(conversationID)
    }

    public func acquireResourceLock(_ resource: String) throws {
        guard !lockedResources.contains(resource) else {
            throw SchedulerError.resourceBusy(resource)
        }
        lockedResources.insert(resource)
    }

    public func releaseResourceLock(_ resource: String) {
        lockedResources.remove(resource)
    }

    public func acquireReadOnlySlot() throws {
        guard activeReadOnlyCount < maxConcurrentReadOnly else {
            throw SchedulerError.resourceBusy("read_only_queue_full")
        }
        activeReadOnlyCount += 1
    }

    public func releaseReadOnlySlot() {
        activeReadOnlyCount = max(0, activeReadOnlyCount - 1)
    }

    public func acquireHeavyExecutorSlot() throws {
        guard !heavyExecutorActive else {
            throw SchedulerError.heavyExecutorBusy
        }
        heavyExecutorActive = true
    }

    public func releaseHeavyExecutorSlot() {
        heavyExecutorActive = false
    }

    /// Startup / Re-jailbreak / Snapshot-Rollback recovery (Spec §15.2, §19.1, §19.2).
    /// Transitions any interrupted in-flight `Running` or `Verifying` task to `Unknown` so mutating operations
    /// are NEVER blindly re-executed without read-only reconciliation or user decision.
    @discardableResult
    public func recoverInterruptedTasksOnStartup() async throws -> [TaskRecord] {
        let active = try await store.listTasks(activeOnly: true, limit: 200)
        var recovered: [TaskRecord] = []
        for task in active {
            switch task.state {
            case .running, .verifying, .cancelling:
                let updated = try await transition(
                    taskID: task.id,
                    to: .unknown,
                    errorReason: "interrupted_during_daemon_restart",
                    eventMessage: "Daemon restarted mid-execution; marked Unknown for read-only verification (no blind retry)"
                )
                recovered.append(updated)
            case .queued:
                // Queued tasks that hadn't started executing yet are also reconciled conservatively to Unknown/AwaitingApproval if write
                let updated = try await transition(
                    taskID: task.id,
                    to: .failed,
                    errorReason: "daemon_restarted_before_execution",
                    eventMessage: "Daemon restarted before execution; prior single-use permits invalidated"
                )
                recovered.append(updated)
            default:
                break
            }
        }
        return recovered
    }
}
