import Foundation
import PersonalAgentContracts
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

public enum StorageError: Error, Sendable, Equatable {
    case openFailed(String)
    case executionFailed(String)
    case migrationFailed(String)
    case duplicateFinalResponse(String)
    case notFound(String)
    case encodingError(String)
}

private final class SQLiteHandleBox: @unchecked Sendable {
    var raw: OpaquePointer?
    init(_ raw: OpaquePointer?) { self.raw = raw }
    deinit {
        if let raw {
            sqlite3_close(raw)
        }
    }
}

/// Authoritative SQLite WAL + FTS5 persistent store owned exclusively by `agentd` (Spec §12.1, §13.4, §16.3).
public actor SQLiteStore {
    private let handleBox: SQLiteHandleBox
    private var db: OpaquePointer? {
        get { handleBox.raw }
        set { handleBox.raw = newValue }
    }
    public let databasePath: String
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(databasePath: String) throws {
        self.databasePath = databasePath
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec

        let parent = URL(fileURLWithPath: databasePath).deletingLastPathComponent()
        if databasePath != ":memory:" {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databasePath, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 rc=\(rc)"
            if let handle { sqlite3_close(handle) }
            throw StorageError.openFailed(msg)
        }
        self.handleBox = SQLiteHandleBox(handle)

        try Self.configurePragmas(db: handle)
        try Self.runMigrations(db: handle)
    }

    public func currentJournalMode() throws -> String {
        guard let db else { throw StorageError.openFailed("Database closed") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA journal_mode;", -1, &stmt, nil) == SQLITE_OK else {
            throw StorageError.executionFailed(Self.lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        if sqlite3_step(stmt) == SQLITE_ROW, let ptr = sqlite3_column_text(stmt, 0) {
            return String(cString: ptr)
        }
        return "unknown"
    }

    public func close() {
        if let handle = db {
            sqlite3_close(handle)
            db = nil
        }
    }

    // MARK: - Schema & Migrations (Spec §12.1, §21)

    private static func configurePragmas(db: OpaquePointer) throws {
        try execRaw(db: db, sql: """
            PRAGMA foreign_keys = ON;
            PRAGMA busy_timeout = 5000;
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = FULL;
        """)
    }

    private static func runMigrations(db: OpaquePointer) throws {
        try execRaw(db: db, sql: """
            CREATE TABLE IF NOT EXISTS schema_migrations (
                version INTEGER PRIMARY KEY,
                applied_at TEXT NOT NULL
            );
        """)

        let currentVersion = try querySingleInt(db: db, sql: "SELECT COALESCE(MAX(version), 0) FROM schema_migrations;")
        if currentVersion < 1 {
            try runMigrationV1(db: db)
        }
        if currentVersion < 2 {
            try runMigrationV2(db: db)
        }
        if currentVersion < 3 {
            try runMigrationV3(db: db)
        }
    }

    private static func runMigrationV1(db: OpaquePointer) throws {
        do {
            try execRaw(db: db, sql: "BEGIN IMMEDIATE;")
            try execRaw(db: db, sql: """
                CREATE TABLE IF NOT EXISTS conversations (
                    id TEXT PRIMARY KEY,
                    title TEXT NOT NULL,
                    summary TEXT,
                    local_only_default INTEGER NOT NULL DEFAULT 0,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS messages (
                    id TEXT PRIMARY KEY,
                    conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                    client_message_id TEXT,
                    source TEXT NOT NULL,
                    content TEXT NOT NULL,
                    task_id TEXT,
                    attribution_json TEXT,
                    is_streaming INTEGER NOT NULL DEFAULT 0,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    UNIQUE(conversation_id, client_message_id)
                );
                CREATE INDEX IF NOT EXISTS idx_messages_conv_created ON messages(conversation_id, created_at);

                CREATE TABLE IF NOT EXISTS tasks (
                    id TEXT PRIMARY KEY,
                    conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                    initiating_message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
                    idempotency_key TEXT NOT NULL UNIQUE,
                    title TEXT NOT NULL,
                    goal TEXT NOT NULL,
                    state TEXT NOT NULL,
                    executor TEXT NOT NULL,
                    target_resource TEXT,
                    summary TEXT,
                    error_reason TEXT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_tasks_conv_state ON tasks(conversation_id, state);

                CREATE TABLE IF NOT EXISTS task_steps (
                    id TEXT PRIMARY KEY,
                    task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
                    step_index INTEGER NOT NULL,
                    operation TEXT NOT NULL,
                    status TEXT NOT NULL,
                    depends_on_json TEXT NOT NULL,
                    detail TEXT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS task_events (
                    id TEXT PRIMARY KEY,
                    task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
                    event_type TEXT NOT NULL,
                    state TEXT NOT NULL,
                    message TEXT NOT NULL,
                    created_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS external_runs (
                    id TEXT PRIMARY KEY,
                    task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
                    executor TEXT NOT NULL,
                    external_session_id TEXT,
                    external_thread_id TEXT,
                    external_turn_id TEXT,
                    external_request_id TEXT,
                    delivery_status TEXT,
                    reply_status TEXT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS tool_calls (
                    id TEXT PRIMARY KEY,
                    task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
                    request_id TEXT NOT NULL UNIQUE,
                    operation TEXT NOT NULL,
                    normalized_params_json TEXT NOT NULL,
                    permit_id TEXT,
                    backend TEXT NOT NULL,
                    status TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    completed_at TEXT
                );

                CREATE TABLE IF NOT EXISTS receipts (
                    id TEXT PRIMARY KEY,
                    tool_call_id TEXT NOT NULL REFERENCES tool_calls(id) ON DELETE CASCADE,
                    task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
                    request_id TEXT NOT NULL,
                    payload_json TEXT NOT NULL,
                    observed_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS approvals (
                    id TEXT PRIMARY KEY,
                    task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
                    conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                    operation TEXT NOT NULL,
                    target_resource TEXT NOT NULL,
                    normalized_params_json TEXT NOT NULL,
                    risk_level TEXT NOT NULL,
                    title TEXT NOT NULL,
                    impact_description TEXT NOT NULL,
                    expires_at TEXT NOT NULL,
                    status TEXT NOT NULL,
                    created_at TEXT NOT NULL,
                    resolved_at TEXT
                );

                CREATE TABLE IF NOT EXISTS permission_grants (
                    id TEXT PRIMARY KEY,
                    payload_json TEXT NOT NULL,
                    operation TEXT NOT NULL,
                    revoked INTEGER NOT NULL DEFAULT 0,
                    created_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS provider_authorizations (
                    id TEXT PRIMARY KEY,
                    provider_id TEXT NOT NULL,
                    model_id TEXT NOT NULL,
                    payload_json TEXT NOT NULL,
                    revoked_at TEXT,
                    granted_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS memories (
                    id TEXT PRIMARY KEY,
                    tier TEXT NOT NULL,
                    content TEXT NOT NULL,
                    source_message_id TEXT,
                    created_at TEXT NOT NULL,
                    last_confirmed_at TEXT,
                    expires_at TEXT,
                    sensitivity TEXT NOT NULL,
                    allowed_model_scopes_json TEXT NOT NULL,
                    confirmation_status TEXT NOT NULL,
                    version INTEGER NOT NULL DEFAULT 1
                );

                CREATE VIRTUAL TABLE IF NOT EXISTS memories_fts USING fts5(
                    memory_id UNINDEXED,
                    content
                );

                CREATE TABLE IF NOT EXISTS memory_revisions (
                    id TEXT PRIMARY KEY,
                    memory_id TEXT NOT NULL REFERENCES memories(id) ON DELETE CASCADE,
                    previous_content TEXT NOT NULL,
                    new_content TEXT NOT NULL,
                    reason TEXT NOT NULL,
                    created_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS audit_events (
                    id TEXT PRIMARY KEY,
                    task_id TEXT,
                    category TEXT NOT NULL,
                    action TEXT NOT NULL,
                    decision TEXT NOT NULL,
                    actor TEXT NOT NULL,
                    detail TEXT NOT NULL,
                    created_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS final_responses (
                    id TEXT PRIMARY KEY,
                    task_id TEXT NOT NULL UNIQUE REFERENCES tasks(id) ON DELETE CASCADE,
                    initiating_message_id TEXT NOT NULL UNIQUE REFERENCES messages(id) ON DELETE CASCADE,
                    assistant_message_id TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
                    source TEXT NOT NULL,
                    attribution_json TEXT NOT NULL,
                    finalized_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS inbox (
                    id TEXT PRIMARY KEY,
                    service TEXT NOT NULL,
                    account TEXT NOT NULL,
                    channel TEXT NOT NULL,
                    external_message_id TEXT NOT NULL,
                    sequence INTEGER NOT NULL,
                    payload_json TEXT NOT NULL,
                    received_at TEXT NOT NULL,
                    UNIQUE(service, account, channel, external_message_id)
                );

                CREATE TABLE IF NOT EXISTS outbox (
                    id TEXT PRIMARY KEY,
                    task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
                    target_service TEXT NOT NULL,
                    idempotency_key TEXT NOT NULL,
                    payload_json TEXT NOT NULL,
                    status TEXT NOT NULL,
                    remote_request_id TEXT,
                    attempt_count INTEGER NOT NULL DEFAULT 0,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    UNIQUE(target_service, idempotency_key)
                );

                CREATE TABLE IF NOT EXISTS telemetry_traces (
                    trace_id TEXT PRIMARY KEY,
                    request_id TEXT NOT NULL,
                    payload_json TEXT NOT NULL,
                    created_at TEXT NOT NULL
                );

                INSERT INTO schema_migrations(version, applied_at) VALUES (1, '\(Self.isoString(Date()))');
            """)
            try execRaw(db: db, sql: "COMMIT;")
        } catch {
            try? execRaw(db: db, sql: "ROLLBACK;")
            throw StorageError.migrationFailed(String(describing: error))
        }
    }

    private static func runMigrationV2(db: OpaquePointer) throws {
        do {
            try execRaw(db: db, sql: "BEGIN IMMEDIATE;")
            try execRaw(db: db, sql: """
                CREATE TABLE IF NOT EXISTS preauth_snapshots (
                    rule_id TEXT PRIMARY KEY,
                    payload_json TEXT NOT NULL,
                    day_key TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS conversation_object_refs (
                    id TEXT PRIMARY KEY,
                    conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                    kind TEXT NOT NULL,
                    object_id TEXT NOT NULL,
                    label TEXT NOT NULL,
                    source_operation TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    UNIQUE(conversation_id, kind, object_id)
                );
                CREATE INDEX IF NOT EXISTS idx_objrefs_conv_updated ON conversation_object_refs(conversation_id, updated_at DESC);

                INSERT INTO schema_migrations(version, applied_at) VALUES (2, '\(Self.isoString(Date()))');
            """)
            try execRaw(db: db, sql: "COMMIT;")
        } catch {
            try? execRaw(db: db, sql: "ROLLBACK;")
            throw StorageError.migrationFailed(String(describing: error))
        }
    }

    private static func runMigrationV3(db: OpaquePointer) throws {
        do {
            try execRaw(db: db, sql: "BEGIN IMMEDIATE;")
            try execRaw(db: db, sql: """
                CREATE TABLE IF NOT EXISTS dot_consumer_cursors (
                    consumer_id TEXT NOT NULL,
                    channel TEXT NOT NULL,
                    last_acked_sequence INTEGER NOT NULL DEFAULT 0,
                    updated_at TEXT NOT NULL,
                    PRIMARY KEY (consumer_id, channel)
                );

                INSERT INTO schema_migrations(version, applied_at) VALUES (3, '\(Self.isoString(Date()))');
            """)
            try execRaw(db: db, sql: "COMMIT;")
        } catch {
            try? execRaw(db: db, sql: "ROLLBACK;")
            throw StorageError.migrationFailed(String(describing: error))
        }
    }

    // MARK: - Conversations & Messages (Atomic + ClientMessageID Dedup)

    public func upsertConversation(_ conv: ConversationRecord) throws {
        try runStatement("""
            INSERT INTO conversations (id, title, summary, local_only_default, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title,
                summary = excluded.summary,
                local_only_default = excluded.local_only_default,
                updated_at = excluded.updated_at;
        """) { stmt in
            bindText(stmt, 1, conv.id)
            bindText(stmt, 2, conv.title)
            bindOptionalText(stmt, 3, conv.summary)
            sqlite3_bind_int(stmt, 4, conv.localOnlyDefault ? 1 : 0)
            bindText(stmt, 5, Self.isoString(conv.createdAt))
            bindText(stmt, 6, Self.isoString(conv.updatedAt))
        }
    }

    public func getConversation(id: String) throws -> ConversationRecord? {
        try queryRows("SELECT id, title, summary, local_only_default, created_at, updated_at FROM conversations WHERE id = ?;", bind: { stmt in
            bindText(stmt, 1, id)
        }) { stmt in
            ConversationRecord(
                id: colText(stmt, 0),
                title: colText(stmt, 1),
                summary: colOptionalText(stmt, 2),
                localOnlyDefault: sqlite3_column_int(stmt, 3) != 0,
                createdAt: Self.parseISO(colText(stmt, 4)),
                updatedAt: Self.parseISO(colText(stmt, 5))
            )
        }.first
    }

    public func listConversations(query: String? = nil, limit: Int = 50) throws -> [ConversationRecord] {
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return try queryRows(
                "SELECT id, title, summary, local_only_default, created_at, updated_at FROM conversations ORDER BY updated_at DESC LIMIT ?;",
                bind: { sqlite3_bind_int($0, 1, Int32(limit)) }
            ) { stmt in
                ConversationRecord(
                    id: colText(stmt, 0),
                    title: colText(stmt, 1),
                    summary: colOptionalText(stmt, 2),
                    localOnlyDefault: sqlite3_column_int(stmt, 3) != 0,
                    createdAt: Self.parseISO(colText(stmt, 4)),
                    updatedAt: Self.parseISO(colText(stmt, 5))
                )
            }
        }
        let like = "%\(trimmed)%"
        return try queryRows("""
            SELECT DISTINCT c.id, c.title, c.summary, c.local_only_default, c.created_at, c.updated_at
            FROM conversations c
            LEFT JOIN messages m ON m.conversation_id = c.id
            WHERE c.title LIKE ? OR m.content LIKE ?
            ORDER BY c.updated_at DESC
            LIMIT ?;
        """, bind: { stmt in
            bindText(stmt, 1, like)
            bindText(stmt, 2, like)
            sqlite3_bind_int(stmt, 3, Int32(limit))
        }) { stmt in
            ConversationRecord(
                id: colText(stmt, 0),
                title: colText(stmt, 1),
                summary: colOptionalText(stmt, 2),
                localOnlyDefault: sqlite3_column_int(stmt, 3) != 0,
                createdAt: Self.parseISO(colText(stmt, 4)),
                updatedAt: Self.parseISO(colText(stmt, 5))
            )
        }
    }

    /// Atomically saves a user message with `clientMessageID` deduplication (Spec §10.1, §16.3).
    /// Returns `(message, insertedNew)`. If `clientMessageID` already exists in the conversation, returns the existing row!
    public func insertUserMessageIdempotent(_ message: MessageRecord) throws -> (message: MessageRecord, inserted: Bool) {
        guard let db else { throw StorageError.openFailed("Database closed") }
        try Self.execRaw(db: db, sql: "BEGIN IMMEDIATE;")
        do {
            if let clientID = message.clientMessageID {
                let existing = try findMessage(conversationID: message.conversationID, clientMessageID: clientID)
                if let existing {
                    try Self.execRaw(db: db, sql: "COMMIT;")
                    return (existing, false)
                }
            }
            try insertMessageNoTx(message)
            try runStatement("UPDATE conversations SET updated_at = ? WHERE id = ?;") { stmt in
                bindText(stmt, 1, Self.isoString(message.updatedAt))
                bindText(stmt, 2, message.conversationID)
            }
            try Self.execRaw(db: db, sql: "COMMIT;")
            return (message, true)
        } catch {
            try? Self.execRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func upsertMessage(_ message: MessageRecord) throws {
        let attrJSON: String? = try message.attribution.map { try encodeJSON($0) }
        try runStatement("""
            INSERT INTO messages (id, conversation_id, client_message_id, source, content, task_id, attribution_json, is_streaming, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                content = excluded.content,
                task_id = excluded.task_id,
                attribution_json = excluded.attribution_json,
                is_streaming = excluded.is_streaming,
                updated_at = excluded.updated_at;
        """) { stmt in
            bindText(stmt, 1, message.id)
            bindText(stmt, 2, message.conversationID)
            bindOptionalText(stmt, 3, message.clientMessageID)
            bindText(stmt, 4, message.source.rawValue)
            bindText(stmt, 5, message.content)
            bindOptionalText(stmt, 6, message.taskID)
            bindOptionalText(stmt, 7, attrJSON)
            sqlite3_bind_int(stmt, 8, message.isStreaming ? 1 : 0)
            bindText(stmt, 9, Self.isoString(message.createdAt))
            bindText(stmt, 10, Self.isoString(message.updatedAt))
        }
    }

    private func insertMessageNoTx(_ message: MessageRecord) throws {
        let attrJSON: String? = try message.attribution.map { try encodeJSON($0) }
        try runStatement("""
            INSERT INTO messages (id, conversation_id, client_message_id, source, content, task_id, attribution_json, is_streaming, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """) { stmt in
            bindText(stmt, 1, message.id)
            bindText(stmt, 2, message.conversationID)
            bindOptionalText(stmt, 3, message.clientMessageID)
            bindText(stmt, 4, message.source.rawValue)
            bindText(stmt, 5, message.content)
            bindOptionalText(stmt, 6, message.taskID)
            bindOptionalText(stmt, 7, attrJSON)
            sqlite3_bind_int(stmt, 8, message.isStreaming ? 1 : 0)
            bindText(stmt, 9, Self.isoString(message.createdAt))
            bindText(stmt, 10, Self.isoString(message.updatedAt))
        }
    }

    public func findMessage(conversationID: String, clientMessageID: String) throws -> MessageRecord? {
        try queryRows("""
            SELECT id, conversation_id, client_message_id, source, content, task_id, attribution_json, is_streaming, created_at, updated_at
            FROM messages WHERE conversation_id = ? AND client_message_id = ?;
        """, bind: { stmt in
            bindText(stmt, 1, conversationID)
            bindText(stmt, 2, clientMessageID)
        }, map: decodeMessageRow).first
    }

    public func getMessage(id: String) throws -> MessageRecord? {
        try queryRows("""
            SELECT id, conversation_id, client_message_id, source, content, task_id, attribution_json, is_streaming, created_at, updated_at
            FROM messages WHERE id = ?;
        """, bind: { bindText($0, 1, id) }, map: decodeMessageRow).first
    }

    public func listMessages(conversationID: String, limit: Int = 100) throws -> [MessageRecord] {
        let rows = try queryRows("""
            SELECT id, conversation_id, client_message_id, source, content, task_id, attribution_json, is_streaming, created_at, updated_at
            FROM messages
            WHERE conversation_id = ?
            ORDER BY created_at DESC, rowid DESC
            LIMIT ?;
        """, bind: { stmt in
            bindText(stmt, 1, conversationID)
            sqlite3_bind_int(stmt, 2, Int32(limit))
        }, map: decodeMessageRow)
        return rows.reversed()
    }

    // MARK: - Tasks, Steps, Events, Receipts, FinalResponse

    public func upsertTask(_ task: TaskRecord) throws {
        try runStatement("""
            INSERT INTO tasks (id, conversation_id, initiating_message_id, idempotency_key, title, goal, state, executor, target_resource, summary, error_reason, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title,
                state = excluded.state,
                executor = excluded.executor,
                target_resource = excluded.target_resource,
                summary = excluded.summary,
                error_reason = excluded.error_reason,
                updated_at = excluded.updated_at;
        """) { stmt in
            bindText(stmt, 1, task.id)
            bindText(stmt, 2, task.conversationID)
            bindText(stmt, 3, task.initiatingMessageID)
            bindText(stmt, 4, task.idempotencyKey)
            bindText(stmt, 5, task.title)
            bindText(stmt, 6, task.goal)
            bindText(stmt, 7, task.state.rawValue)
            bindText(stmt, 8, task.executor.rawValue)
            bindOptionalText(stmt, 9, task.targetResource)
            bindOptionalText(stmt, 10, task.summary)
            bindOptionalText(stmt, 11, task.errorReason)
            bindText(stmt, 12, Self.isoString(task.createdAt))
            bindText(stmt, 13, Self.isoString(task.updatedAt))
        }
    }

    public func getTask(id: String) throws -> TaskRecord? {
        try queryRows("""
            SELECT id, conversation_id, initiating_message_id, idempotency_key, title, goal, state, executor, target_resource, summary, error_reason, created_at, updated_at
            FROM tasks WHERE id = ?;
        """, bind: { bindText($0, 1, id) }, map: decodeTaskRow).first
    }

    public func getTaskByInitiatingMessage(messageID: String) throws -> TaskRecord? {
        try queryRows("""
            SELECT id, conversation_id, initiating_message_id, idempotency_key, title, goal, state, executor, target_resource, summary, error_reason, created_at, updated_at
            FROM tasks WHERE initiating_message_id = ? LIMIT 1;
        """, bind: { bindText($0, 1, messageID) }, map: decodeTaskRow).first
    }

    public func listTasks(conversationID: String? = nil, activeOnly: Bool = false, limit: Int = 50) throws -> [TaskRecord] {
        var clauses: [String] = []
        if conversationID != nil { clauses.append("conversation_id = ?") }
        if activeOnly {
            clauses.append("state NOT IN ('Succeeded', 'Partial', 'Failed', 'Cancelled')")
        }
        let whereClause = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
        let sql = """
            SELECT id, conversation_id, initiating_message_id, idempotency_key, title, goal, state, executor, target_resource, summary, error_reason, created_at, updated_at
            FROM tasks \(whereClause)
            ORDER BY updated_at DESC
            LIMIT ?;
        """
        return try queryRows(sql, bind: { stmt in
            var idx: Int32 = 1
            if let conversationID {
                bindText(stmt, idx, conversationID)
                idx += 1
            }
            sqlite3_bind_int(stmt, idx, Int32(limit))
        }, map: decodeTaskRow)
    }

    public func appendTaskEvent(_ event: TaskEventRecord) throws {
        try runStatement("""
            INSERT INTO task_events (id, task_id, event_type, state, message, created_at)
            VALUES (?, ?, ?, ?, ?, ?);
        """) { stmt in
            bindText(stmt, 1, event.id)
            bindText(stmt, 2, event.taskID)
            bindText(stmt, 3, event.eventType)
            bindText(stmt, 4, event.state.rawValue)
            bindText(stmt, 5, event.message)
            bindText(stmt, 6, Self.isoString(event.createdAt))
        }
    }

    public func listTaskEvents(taskID: String) throws -> [TaskEventRecord] {
        try queryRows("""
            SELECT id, task_id, event_type, state, message, created_at
            FROM task_events WHERE task_id = ? ORDER BY created_at ASC;
        """, bind: { bindText($0, 1, taskID) }) { stmt in
            TaskEventRecord(
                id: colText(stmt, 0),
                taskID: colText(stmt, 1),
                eventType: colText(stmt, 2),
                state: TaskState(rawValue: colText(stmt, 3)) ?? .unknown,
                message: colText(stmt, 4),
                createdAt: Self.parseISO(colText(stmt, 5))
            )
        }
    }

    public func upsertTaskStep(_ step: TaskStepRecord) throws {
        let depsJSON = try encodeJSON(step.dependsOnStepIDs)
        try runStatement("""
            INSERT INTO task_steps (id, task_id, step_index, operation, status, depends_on_json, detail, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                status = excluded.status,
                detail = excluded.detail,
                updated_at = excluded.updated_at;
        """) { stmt in
            bindText(stmt, 1, step.id)
            bindText(stmt, 2, step.taskID)
            sqlite3_bind_int(stmt, 3, Int32(step.stepIndex))
            bindText(stmt, 4, step.operation)
            bindText(stmt, 5, step.status.rawValue)
            bindText(stmt, 6, depsJSON)
            bindOptionalText(stmt, 7, step.detail)
            bindText(stmt, 8, Self.isoString(step.createdAt))
            bindText(stmt, 9, Self.isoString(step.updatedAt))
        }
    }

    public func listTaskSteps(taskID: String) throws -> [TaskStepRecord] {
        try queryRows("""
            SELECT id, task_id, step_index, operation, status, depends_on_json, detail, created_at, updated_at
            FROM task_steps WHERE task_id = ? ORDER BY step_index ASC;
        """, bind: { bindText($0, 1, taskID) }) { stmt in
            let deps = (try? decodeJSON([String].self, from: colText(stmt, 5))) ?? []
            return TaskStepRecord(
                id: colText(stmt, 0),
                taskID: colText(stmt, 1),
                stepIndex: Int(sqlite3_column_int(stmt, 2)),
                operation: colText(stmt, 3),
                status: TaskState(rawValue: colText(stmt, 4)) ?? .unknown,
                dependsOnStepIDs: deps,
                detail: colOptionalText(stmt, 6),
                createdAt: Self.parseISO(colText(stmt, 7)),
                updatedAt: Self.parseISO(colText(stmt, 8))
            )
        }
    }

    public func listToolCalls(taskID: String) throws -> [ToolCallRecord] {
        try queryRows("""
            SELECT id, task_id, request_id, operation, normalized_params_json, permit_id, backend, status, created_at, completed_at
            FROM tool_calls WHERE task_id = ? ORDER BY created_at ASC;
        """, bind: { bindText($0, 1, taskID) }) { stmt in
            ToolCallRecord(
                id: colText(stmt, 0),
                taskID: colText(stmt, 1),
                requestID: colText(stmt, 2),
                operation: colText(stmt, 3),
                normalizedParamsJSON: colText(stmt, 4),
                permitID: colOptionalText(stmt, 5),
                backend: CapabilityBackend(rawValue: colText(stmt, 6)) ?? .controlAPI,
                status: ControlAPIStatus(rawValue: colText(stmt, 7)) ?? .partial,
                createdAt: Self.parseISO(colText(stmt, 8)),
                completedAt: colOptionalText(stmt, 9).map(Self.parseISO)
            )
        }
    }

    public func savePreAuthSnapshot(_ snapshot: PreAuthorizationExecutionSnapshot, dayKey: String) throws {
        let json = try encodeJSON(snapshot)
        try runStatement("""
            INSERT INTO preauth_snapshots (rule_id, payload_json, day_key, updated_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(rule_id) DO UPDATE SET
                payload_json = excluded.payload_json,
                day_key = excluded.day_key,
                updated_at = excluded.updated_at;
        """) { stmt in
            bindText(stmt, 1, snapshot.ruleID)
            bindText(stmt, 2, json)
            bindText(stmt, 3, dayKey)
            bindText(stmt, 4, Self.isoString(Date()))
        }
    }

    public func getPreAuthSnapshot(ruleID: String) throws -> (snapshot: PreAuthorizationExecutionSnapshot, dayKey: String)? {
        let rows: [(snapshot: PreAuthorizationExecutionSnapshot, dayKey: String)] = try queryRows(
            "SELECT payload_json, day_key FROM preauth_snapshots WHERE rule_id = ?;",
            bind: { bindText($0, 1, ruleID) },
            map: { stmt in
                let snap = try decodeJSON(PreAuthorizationExecutionSnapshot.self, from: colText(stmt, 0))
                return (snapshot: snap, dayKey: colText(stmt, 1))
            }
        )
        return rows.first
    }

    public func upsertObjectReference(_ ref: ConversationObjectReference) throws {
        try runStatement("""
            INSERT INTO conversation_object_refs (id, conversation_id, kind, object_id, label, source_operation, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(conversation_id, kind, object_id) DO UPDATE SET
                label = excluded.label,
                source_operation = excluded.source_operation,
                updated_at = excluded.updated_at;
        """) { stmt in
            bindText(stmt, 1, ref.id)
            bindText(stmt, 2, ref.conversationID)
            bindText(stmt, 3, ref.kind)
            bindText(stmt, 4, ref.objectID)
            bindText(stmt, 5, ref.label)
            bindText(stmt, 6, ref.sourceOperation)
            bindText(stmt, 7, Self.isoString(ref.updatedAt))
        }
    }

    public func listObjectReferences(conversationID: String, limit: Int = 20) throws -> [ConversationObjectReference] {
        try queryRows("""
            SELECT id, conversation_id, kind, object_id, label, source_operation, updated_at
            FROM conversation_object_refs
            WHERE conversation_id = ?
            ORDER BY updated_at DESC
            LIMIT ?;
        """, bind: { stmt in
            bindText(stmt, 1, conversationID)
            sqlite3_bind_int(stmt, 2, Int32(limit))
        }) { stmt in
            ConversationObjectReference(
                id: colText(stmt, 0),
                conversationID: colText(stmt, 1),
                kind: colText(stmt, 2),
                objectID: colText(stmt, 3),
                label: colText(stmt, 4),
                sourceOperation: colText(stmt, 5),
                updatedAt: Self.parseISO(colText(stmt, 6))
            )
        }
    }

    public func clearObjectReferences(conversationID: String) throws {
        try runStatement("DELETE FROM conversation_object_refs WHERE conversation_id = ?;") {
            bindText($0, 1, conversationID)
        }
    }

    public func saveToolCallAndReceipt(toolCall: ToolCallRecord, receipt: ExecutionReceipt) throws {
        guard let db else { throw StorageError.openFailed("Database closed") }
        let receiptJSON = try encodeJSON(receipt)
        try Self.execRaw(db: db, sql: "BEGIN IMMEDIATE;")
        do {
            try runStatement("""
                INSERT INTO tool_calls (id, task_id, request_id, operation, normalized_params_json, permit_id, backend, status, created_at, completed_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET status = excluded.status, completed_at = excluded.completed_at;
            """) { stmt in
                bindText(stmt, 1, toolCall.id)
                bindText(stmt, 2, toolCall.taskID)
                bindText(stmt, 3, toolCall.requestID)
                bindText(stmt, 4, toolCall.operation)
                bindText(stmt, 5, toolCall.normalizedParamsJSON)
                bindOptionalText(stmt, 6, toolCall.permitID)
                bindText(stmt, 7, toolCall.backend.rawValue)
                bindText(stmt, 8, toolCall.status.rawValue)
                bindText(stmt, 9, Self.isoString(toolCall.createdAt))
                bindOptionalText(stmt, 10, toolCall.completedAt.map(Self.isoString))
            }
            try runStatement("""
                INSERT INTO receipts (id, tool_call_id, task_id, request_id, payload_json, observed_at)
                VALUES (?, ?, ?, ?, ?, ?);
            """) { stmt in
                bindText(stmt, 1, receipt.id)
                bindText(stmt, 2, toolCall.id)
                bindText(stmt, 3, toolCall.taskID)
                bindText(stmt, 4, receipt.requestID)
                bindText(stmt, 5, receiptJSON)
                bindText(stmt, 6, Self.isoString(receipt.observedAt))
            }
            try Self.execRaw(db: db, sql: "COMMIT;")
        } catch {
            try? Self.execRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func listReceipts(taskID: String) throws -> [ExecutionReceipt] {
        try queryRows("SELECT payload_json FROM receipts WHERE task_id = ? ORDER BY observed_at ASC;", bind: {
            bindText($0, 1, taskID)
        }) { stmt in
            try decodeJSON(ExecutionReceipt.self, from: colText(stmt, 0))
        }
    }

    /// Transactionally commits the UNIQUE final response for a user message & task (Spec §16.3).
    /// Enforced by SQLite UNIQUE constraints on both `task_id` and `initiating_message_id`.
    /// Returns `(finalRecord, committedNew)`. If already finalized (e.g. duplicate delivery or late reply after cancel),
    /// does NOT insert a second assistant message or overwrite the winner!
    public func commitUniqueFinalResponse(
        taskID: String,
        initiatingMessageID: String,
        assistantMessage: MessageRecord,
        attribution: ExecutionAttribution
    ) throws -> (record: FinalResponseRecord, committedNew: Bool, message: MessageRecord) {
        guard let db else { throw StorageError.openFailed("Database closed") }
        let attrJSON = try encodeJSON(attribution)
        try Self.execRaw(db: db, sql: "BEGIN IMMEDIATE;")
        do {
            if let existing = try getFinalResponseNoTx(initiatingMessageID: initiatingMessageID, taskID: taskID) {
                let existingMsg = try getMessage(id: existing.assistantMessageID) ?? assistantMessage
                try Self.execRaw(db: db, sql: "COMMIT;")
                return (existing, false, existingMsg)
            }

            var finalizedMsg = assistantMessage
            finalizedMsg.attribution = attribution
            finalizedMsg.isStreaming = false
            try upsertMessage(finalizedMsg)

            let record = FinalResponseRecord(
                taskID: taskID,
                initiatingMessageID: initiatingMessageID,
                assistantMessageID: finalizedMsg.id,
                source: finalizedMsg.source,
                attribution: attribution
            )
            try runStatement("""
                INSERT INTO final_responses (id, task_id, initiating_message_id, assistant_message_id, source, attribution_json, finalized_at)
                VALUES (?, ?, ?, ?, ?, ?, ?);
            """) { stmt in
                bindText(stmt, 1, record.id)
                bindText(stmt, 2, record.taskID)
                bindText(stmt, 3, record.initiatingMessageID)
                bindText(stmt, 4, record.assistantMessageID)
                bindText(stmt, 5, record.source.rawValue)
                bindText(stmt, 6, attrJSON)
                bindText(stmt, 7, Self.isoString(record.finalizedAt))
            }
            try runStatement("UPDATE conversations SET updated_at = ? WHERE id = ?;") { stmt in
                bindText(stmt, 1, Self.isoString(finalizedMsg.updatedAt))
                bindText(stmt, 2, finalizedMsg.conversationID)
            }
            try Self.execRaw(db: db, sql: "COMMIT;")
            return (record, true, finalizedMsg)
        } catch {
            try? Self.execRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func getFinalResponse(initiatingMessageID: String) throws -> FinalResponseRecord? {
        try getFinalResponseNoTx(initiatingMessageID: initiatingMessageID, taskID: nil)
    }

    private func getFinalResponseNoTx(initiatingMessageID: String, taskID: String?) throws -> FinalResponseRecord? {
        let sql: String
        if taskID != nil {
            sql = "SELECT id, task_id, initiating_message_id, assistant_message_id, source, attribution_json, finalized_at FROM final_responses WHERE initiating_message_id = ? OR task_id = ? LIMIT 1;"
        } else {
            sql = "SELECT id, task_id, initiating_message_id, assistant_message_id, source, attribution_json, finalized_at FROM final_responses WHERE initiating_message_id = ? LIMIT 1;"
        }
        return try queryRows(sql, bind: { stmt in
            bindText(stmt, 1, initiatingMessageID)
            if let taskID { bindText(stmt, 2, taskID) }
        }) { stmt in
            FinalResponseRecord(
                id: colText(stmt, 0),
                taskID: colText(stmt, 1),
                initiatingMessageID: colText(stmt, 2),
                assistantMessageID: colText(stmt, 3),
                source: MessageSource(rawValue: colText(stmt, 4)) ?? .assistant,
                attribution: try decodeJSON(ExecutionAttribution.self, from: colText(stmt, 5)),
                finalizedAt: Self.parseISO(colText(stmt, 6))
            )
        }.first
    }

    // MARK: - Approvals, Pre-Authorizations, Provider Consents, Audit

    public func upsertApproval(_ approval: ApprovalRequestRecord) throws {
        try runStatement("""
            INSERT INTO approvals (id, task_id, conversation_id, operation, target_resource, normalized_params_json, risk_level, title, impact_description, expires_at, status, created_at, resolved_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                status = excluded.status,
                resolved_at = excluded.resolved_at;
        """) { stmt in
            bindText(stmt, 1, approval.id)
            bindText(stmt, 2, approval.taskID)
            bindText(stmt, 3, approval.conversationID)
            bindText(stmt, 4, approval.operation)
            bindText(stmt, 5, approval.targetResource)
            bindText(stmt, 6, approval.normalizedParamsJSON)
            bindText(stmt, 7, approval.riskLevel.rawValue)
            bindText(stmt, 8, approval.title)
            bindText(stmt, 9, approval.impactDescription)
            bindText(stmt, 10, Self.isoString(approval.expiresAt))
            bindText(stmt, 11, approval.status.rawValue)
            bindText(stmt, 12, Self.isoString(approval.createdAt))
            bindOptionalText(stmt, 13, approval.resolvedAt.map(Self.isoString))
        }
    }

    public func getApproval(id: String) throws -> ApprovalRequestRecord? {
        try queryRows("""
            SELECT id, task_id, conversation_id, operation, target_resource, normalized_params_json, risk_level, title, impact_description, expires_at, status, created_at, resolved_at
            FROM approvals WHERE id = ?;
        """, bind: { bindText($0, 1, id) }, map: decodeApprovalRow).first
    }

    public func listPendingApprovals(conversationID: String? = nil) throws -> [ApprovalRequestRecord] {
        let sql = conversationID != nil
            ? "SELECT id, task_id, conversation_id, operation, target_resource, normalized_params_json, risk_level, title, impact_description, expires_at, status, created_at, resolved_at FROM approvals WHERE status = 'pending' AND conversation_id = ? ORDER BY created_at ASC;"
            : "SELECT id, task_id, conversation_id, operation, target_resource, normalized_params_json, risk_level, title, impact_description, expires_at, status, created_at, resolved_at FROM approvals WHERE status = 'pending' ORDER BY created_at ASC;"
        return try queryRows(sql, bind: { stmt in
            if let conversationID { bindText(stmt, 1, conversationID) }
        }, map: decodeApprovalRow)
    }

    public func savePreAuthorization(_ rule: PreAuthorizationRule) throws {
        let json = try encodeJSON(rule)
        try runStatement("""
            INSERT INTO permission_grants (id, payload_json, operation, revoked, created_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET payload_json = excluded.payload_json, revoked = excluded.revoked;
        """) { stmt in
            bindText(stmt, 1, rule.id)
            bindText(stmt, 2, json)
            bindText(stmt, 3, rule.operation)
            sqlite3_bind_int(stmt, 4, rule.revoked ? 1 : 0)
            bindText(stmt, 5, Self.isoString(rule.createdAt))
        }
    }

    public func listPreAuthorizations(includeRevoked: Bool = false) throws -> [PreAuthorizationRule] {
        let sql = includeRevoked
            ? "SELECT payload_json FROM permission_grants ORDER BY created_at DESC;"
            : "SELECT payload_json FROM permission_grants WHERE revoked = 0 ORDER BY created_at DESC;"
        return try queryRows(sql, bind: { _ in }) { stmt in
            try decodeJSON(PreAuthorizationRule.self, from: colText(stmt, 0))
        }
    }

    public func revokePreAuthorization(id: String) throws -> Bool {
        guard let existing = try listPreAuthorizations(includeRevoked: true).first(where: { $0.id == id }) else {
            return false
        }
        var updated = existing
        updated.revoked = true
        try savePreAuthorization(updated)
        return true
    }

    public func saveProviderAuthorization(_ auth: ProviderDataAuthorization) throws {
        guard let db else { throw StorageError.openFailed("Database closed") }
        let json = try encodeJSON(auth)
        try Self.execRaw(db: db, sql: "BEGIN IMMEDIATE;")
        do {
            if auth.revokedAt == nil {
                // Supersede any older active grant for the exact same (provider_id, model_id)
                // so updated category scopes take effect deterministically even within the same second.
                try runStatement("""
                    UPDATE provider_authorizations
                    SET revoked_at = ?
                    WHERE provider_id = ? AND model_id = ? AND id != ? AND revoked_at IS NULL;
                """) { stmt in
                    bindText(stmt, 1, Self.isoString(Date()))
                    bindText(stmt, 2, auth.providerID)
                    bindText(stmt, 3, auth.modelID)
                    bindText(stmt, 4, auth.id)
                }
            }
            try runStatement("""
                INSERT INTO provider_authorizations (id, provider_id, model_id, payload_json, revoked_at, granted_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET payload_json = excluded.payload_json, revoked_at = excluded.revoked_at;
            """) { stmt in
                bindText(stmt, 1, auth.id)
                bindText(stmt, 2, auth.providerID)
                bindText(stmt, 3, auth.modelID)
                bindText(stmt, 4, json)
                bindOptionalText(stmt, 5, auth.revokedAt.map(Self.isoString))
                bindText(stmt, 6, Self.isoString(auth.grantedAt))
            }
            try Self.execRaw(db: db, sql: "COMMIT;")
        } catch {
            try? Self.execRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func listProviderAuthorizations(activeOnly: Bool = true) throws -> [ProviderDataAuthorization] {
        let sql = activeOnly
            ? "SELECT payload_json FROM provider_authorizations WHERE revoked_at IS NULL ORDER BY granted_at DESC, rowid DESC;"
            : "SELECT payload_json FROM provider_authorizations ORDER BY granted_at DESC, rowid DESC;"
        return try queryRows(sql, bind: { _ in }) { stmt in
            try decodeJSON(ProviderDataAuthorization.self, from: colText(stmt, 0))
        }
    }

    public func revokeProviderAuthorization(id: String) throws -> Bool {
        guard var existing = try listProviderAuthorizations(activeOnly: false).first(where: { $0.id == id }) else {
            return false
        }
        existing.revokedAt = Date()
        try saveProviderAuthorization(existing)
        return true
    }

    public func appendAuditEvent(_ event: AuditEventRecord) throws {
        try runStatement("""
            INSERT INTO audit_events (id, task_id, category, action, decision, actor, detail, created_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """) { stmt in
            bindText(stmt, 1, event.id)
            bindOptionalText(stmt, 2, event.taskID)
            bindText(stmt, 3, event.category)
            bindText(stmt, 4, event.action)
            bindText(stmt, 5, event.decision)
            bindText(stmt, 6, event.actor)
            bindText(stmt, 7, event.detail)
            bindText(stmt, 8, Self.isoString(event.createdAt))
        }
    }

    public func listAuditEvents(limit: Int = 100) throws -> [AuditEventRecord] {
        try queryRows("""
            SELECT id, task_id, category, action, decision, actor, detail, created_at
            FROM audit_events ORDER BY created_at DESC LIMIT ?;
        """, bind: { sqlite3_bind_int($0, 1, Int32(limit)) }) { stmt in
            AuditEventRecord(
                id: colText(stmt, 0),
                taskID: colOptionalText(stmt, 1),
                category: colText(stmt, 2),
                action: colText(stmt, 3),
                decision: colText(stmt, 4),
                actor: colText(stmt, 5),
                detail: colText(stmt, 6),
                createdAt: Self.parseISO(colText(stmt, 7))
            )
        }
    }

    public func countAuditExecutionsToday(operation: String, targetResource: String) throws -> Int {
        let dayPrefix = String(Self.isoString(Date()).prefix(10)) + "%"
        let rows = try queryRows("""
            SELECT COUNT(*) FROM audit_events
            WHERE category = 'tool_execution' AND action = ? AND decision = 'executed' AND detail LIKE ? AND created_at LIKE ?;
        """, bind: { stmt in
            bindText(stmt, 1, operation)
            bindText(stmt, 2, "%\(targetResource)%")
            bindText(stmt, 3, dayPrefix)
        }) { stmt in
            Int(sqlite3_column_int(stmt, 0))
        }
        return rows.first ?? 0
    }

    // MARK: - Personal Memory + FTS5 + Revisions (Spec §13)

    public func upsertMemory(_ item: MemoryItem, revisionReason: String? = nil) throws {
        guard let db else { throw StorageError.openFailed("Database closed") }
        let scopesJSON = try encodeJSON(item.allowedModelScopes)
        try Self.execRaw(db: db, sql: "BEGIN IMMEDIATE;")
        do {
            let existing = try getMemory(id: item.id)
            if let existing, existing.content != item.content {
                let rev = MemoryRevision(
                    memoryID: item.id,
                    previousContent: existing.content,
                    newContent: item.content,
                    reason: revisionReason ?? "update"
                )
                try runStatement("""
                    INSERT INTO memory_revisions (id, memory_id, previous_content, new_content, reason, created_at)
                    VALUES (?, ?, ?, ?, ?, ?);
                """) { stmt in
                    bindText(stmt, 1, rev.id)
                    bindText(stmt, 2, rev.memoryID)
                    bindText(stmt, 3, rev.previousContent)
                    bindText(stmt, 4, rev.newContent)
                    bindText(stmt, 5, rev.reason)
                    bindText(stmt, 6, Self.isoString(rev.createdAt))
                }
            }

            try runStatement("""
                INSERT INTO memories (id, tier, content, source_message_id, created_at, last_confirmed_at, expires_at, sensitivity, allowed_model_scopes_json, confirmation_status, version)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    tier = excluded.tier,
                    content = excluded.content,
                    last_confirmed_at = excluded.last_confirmed_at,
                    expires_at = excluded.expires_at,
                    sensitivity = excluded.sensitivity,
                    allowed_model_scopes_json = excluded.allowed_model_scopes_json,
                    confirmation_status = excluded.confirmation_status,
                    version = memories.version + 1;
            """) { stmt in
                bindText(stmt, 1, item.id)
                bindText(stmt, 2, item.tier.rawValue)
                bindText(stmt, 3, item.content)
                bindOptionalText(stmt, 4, item.sourceMessageID)
                bindText(stmt, 5, Self.isoString(item.createdAt))
                bindOptionalText(stmt, 6, item.lastConfirmedAt.map(Self.isoString))
                bindOptionalText(stmt, 7, item.expiresAt.map(Self.isoString))
                bindText(stmt, 8, item.sensitivity.rawValue)
                bindText(stmt, 9, scopesJSON)
                bindText(stmt, 10, item.confirmationStatus.rawValue)
                sqlite3_bind_int(stmt, 11, Int32(item.version))
            }

            try runStatement("DELETE FROM memories_fts WHERE memory_id = ?;") { bindText($0, 1, item.id) }
            try runStatement("INSERT INTO memories_fts (memory_id, content) VALUES (?, ?);") { stmt in
                bindText(stmt, 1, item.id)
                bindText(stmt, 2, item.content)
            }
            try Self.execRaw(db: db, sql: "COMMIT;")
        } catch {
            try? Self.execRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func getMemory(id: String) throws -> MemoryItem? {
        try queryRows("""
            SELECT id, tier, content, source_message_id, created_at, last_confirmed_at, expires_at, sensitivity, allowed_model_scopes_json, confirmation_status, version
            FROM memories WHERE id = ?;
        """, bind: { bindText($0, 1, id) }, map: decodeMemoryRow).first
    }

    /// Searches memories using SQLite FTS5 when query is provided (Spec §13.4), with safe fallback to LIKE for CJK bigrams.
    public func searchMemories(query: String? = nil, tier: MemoryTier? = nil, limit: Int = 20) throws -> [MemoryItem] {
        let trimmed = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            let sql = tier != nil
                ? "SELECT id, tier, content, source_message_id, created_at, last_confirmed_at, expires_at, sensitivity, allowed_model_scopes_json, confirmation_status, version FROM memories WHERE tier = ? ORDER BY created_at DESC LIMIT ?;"
                : "SELECT id, tier, content, source_message_id, created_at, last_confirmed_at, expires_at, sensitivity, allowed_model_scopes_json, confirmation_status, version FROM memories ORDER BY created_at DESC LIMIT ?;"
            return try queryRows(sql, bind: { stmt in
                if let tier {
                    bindText(stmt, 1, tier.rawValue)
                    sqlite3_bind_int(stmt, 2, Int32(limit))
                } else {
                    sqlite3_bind_int(stmt, 1, Int32(limit))
                }
            }, map: decodeMemoryRow)
        }

        // First try FTS5 match (escaped phrase)
        let ftsPhrase = "\"" + trimmed.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        let ftsRows = (try? queryRows("""
            SELECT m.id, m.tier, m.content, m.source_message_id, m.created_at, m.last_confirmed_at, m.expires_at, m.sensitivity, m.allowed_model_scopes_json, m.confirmation_status, m.version
            FROM memories_fts f
            JOIN memories m ON m.id = f.memory_id
            WHERE memories_fts MATCH ?
            \(tier != nil ? "AND m.tier = ?" : "")
            ORDER BY bm25(memories_fts)
            LIMIT ?;
        """, bind: { stmt in
            bindText(stmt, 1, ftsPhrase)
            if let tier {
                bindText(stmt, 2, tier.rawValue)
                sqlite3_bind_int(stmt, 3, Int32(limit))
            } else {
                sqlite3_bind_int(stmt, 2, Int32(limit))
            }
        }, map: decodeMemoryRow)) ?? []

        if !ftsRows.isEmpty {
            return ftsRows
        }

        // Fallback LIKE search for Chinese substrings without whitespace tokenization
        let like = "%\(trimmed)%"
        return try queryRows("""
            SELECT id, tier, content, source_message_id, created_at, last_confirmed_at, expires_at, sensitivity, allowed_model_scopes_json, confirmation_status, version
            FROM memories
            WHERE content LIKE ?
            \(tier != nil ? "AND tier = ?" : "")
            ORDER BY created_at DESC
            LIMIT ?;
        """, bind: { stmt in
            bindText(stmt, 1, like)
            if let tier {
                bindText(stmt, 2, tier.rawValue)
                sqlite3_bind_int(stmt, 3, Int32(limit))
            } else {
                sqlite3_bind_int(stmt, 2, Int32(limit))
            }
        }, map: decodeMemoryRow)
    }

    /// Synchronously removes memory, FTS5 index, and clears derived conversation summaries referencing it (Spec §13.5).
    public func deleteMemory(id: String) throws -> Bool {
        guard let db else { throw StorageError.openFailed("Database closed") }
        guard try getMemory(id: id) != nil else { return false }
        try Self.execRaw(db: db, sql: "BEGIN IMMEDIATE;")
        do {
            try runStatement("DELETE FROM memories_fts WHERE memory_id = ?;") { bindText($0, 1, id) }
            try runStatement("DELETE FROM memories WHERE id = ?;") { bindText($0, 1, id) }
            // Clear cached summaries so deleted memory doesn't linger in derived conversation summaries
            try runStatement("UPDATE conversations SET summary = NULL WHERE summary IS NOT NULL;") { _ in }
            try Self.execRaw(db: db, sql: "COMMIT;")
            return true
        } catch {
            try? Self.execRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func listMemoryRevisions(memoryID: String) throws -> [MemoryRevision] {
        try queryRows("""
            SELECT id, memory_id, previous_content, new_content, reason, created_at
            FROM memory_revisions WHERE memory_id = ? ORDER BY created_at ASC;
        """, bind: { bindText($0, 1, memoryID) }) { stmt in
            MemoryRevision(
                id: colText(stmt, 0),
                memoryID: colText(stmt, 1),
                previousContent: colText(stmt, 2),
                newContent: colText(stmt, 3),
                reason: colText(stmt, 4),
                createdAt: Self.parseISO(colText(stmt, 5))
            )
        }
    }

    // MARK: - Inbox / Outbox / ExternalRuns / Dot Cursors & Telemetry (Spec §12.2, §20.4, §20.5)

    /// Transactional external inbox deduplication (Spec §16.3, §20.5). Returns true only on first unseen message.
    public func recordInboxIfUnseen(_ record: InboxRecord) throws -> Bool {
        guard let db else { throw StorageError.openFailed("Database closed") }
        try runStatement("""
            INSERT OR IGNORE INTO inbox (id, service, account, channel, external_message_id, sequence, payload_json, received_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """) { stmt in
            bindText(stmt, 1, record.id)
            bindText(stmt, 2, record.service)
            bindText(stmt, 3, record.account)
            bindText(stmt, 4, record.channel)
            bindText(stmt, 5, record.externalMessageID)
            sqlite3_bind_int(stmt, 6, Int32(record.sequence))
            bindText(stmt, 7, record.payloadJSON)
            bindText(stmt, 8, Self.isoString(record.receivedAt))
        }
        return sqlite3_changes(db) > 0
    }

    /// Spec §20.5 Step 5: Atomically commits Inbox dedup record + optional TaskEvent + optional Message in ONE SQLite transaction
    /// so caller NEVER ACKs the remote bridge before local durability is guaranteed!
    public func commitExternalInboxAtomically(
        inbox: InboxRecord,
        taskEvent: TaskEventRecord? = nil,
        pushMessage: MessageRecord? = nil
    ) throws -> Bool {
        guard let db else { throw StorageError.openFailed("Database closed") }
        try Self.execRaw(db: db, sql: "BEGIN IMMEDIATE;")
        do {
            let inserted = try recordInboxIfUnseen(inbox)
            guard inserted else {
                try Self.execRaw(db: db, sql: "COMMIT;")
                return false
            }
            if let taskEvent {
                try appendTaskEvent(taskEvent)
            }
            if let pushMessage {
                try upsertMessage(pushMessage)
                try runStatement("UPDATE conversations SET updated_at = ? WHERE id = ?;") { stmt in
                    bindText(stmt, 1, Self.isoString(pushMessage.updatedAt))
                    bindText(stmt, 2, pushMessage.conversationID)
                }
            }
            try Self.execRaw(db: db, sql: "COMMIT;")
            return true
        } catch {
            try? Self.execRaw(db: db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func upsertOutbox(_ record: OutboxRecord) throws {
        try runStatement("""
            INSERT INTO outbox (id, task_id, target_service, idempotency_key, payload_json, status, remote_request_id, attempt_count, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(target_service, idempotency_key) DO UPDATE SET
                status = excluded.status,
                remote_request_id = COALESCE(excluded.remote_request_id, outbox.remote_request_id),
                attempt_count = excluded.attempt_count,
                updated_at = excluded.updated_at;
        """) { stmt in
            bindText(stmt, 1, record.id)
            bindText(stmt, 2, record.taskID)
            bindText(stmt, 3, record.targetService)
            bindText(stmt, 4, record.idempotencyKey)
            bindText(stmt, 5, record.payloadJSON)
            bindText(stmt, 6, record.status)
            bindOptionalText(stmt, 7, record.remoteRequestID)
            sqlite3_bind_int(stmt, 8, Int32(record.attemptCount))
            bindText(stmt, 9, Self.isoString(record.createdAt))
            bindText(stmt, 10, Self.isoString(record.updatedAt))
        }
    }

    public func getOutbox(targetService: String, idempotencyKey: String) throws -> OutboxRecord? {
        try queryRows("""
            SELECT id, task_id, target_service, idempotency_key, payload_json, status, remote_request_id, attempt_count, created_at, updated_at
            FROM outbox WHERE target_service = ? AND idempotency_key = ? LIMIT 1;
        """, bind: { stmt in
            bindText(stmt, 1, targetService)
            bindText(stmt, 2, idempotencyKey)
        }, map: decodeOutboxRow).first
    }

    public func listPendingOutbox(targetService: String = "dot") throws -> [OutboxRecord] {
        try queryRows("""
            SELECT id, task_id, target_service, idempotency_key, payload_json, status, remote_request_id, attempt_count, created_at, updated_at
            FROM outbox WHERE target_service = ? AND status IN ('pending', 'retry_pending', 'unknown_network')
            ORDER BY created_at ASC;
        """, bind: { bindText($0, 1, targetService) }, map: decodeOutboxRow)
    }

    public func upsertExternalRun(_ run: ExternalRunRecord) throws {
        try runStatement("""
            INSERT INTO external_runs (id, task_id, executor, external_session_id, external_thread_id, external_turn_id, external_request_id, delivery_status, reply_status, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                external_session_id = COALESCE(excluded.external_session_id, external_runs.external_session_id),
                external_thread_id = COALESCE(excluded.external_thread_id, external_runs.external_thread_id),
                external_turn_id = COALESCE(excluded.external_turn_id, external_runs.external_turn_id),
                external_request_id = COALESCE(excluded.external_request_id, external_runs.external_request_id),
                delivery_status = COALESCE(excluded.delivery_status, external_runs.delivery_status),
                reply_status = COALESCE(excluded.reply_status, external_runs.reply_status),
                updated_at = excluded.updated_at;
        """) { stmt in
            bindText(stmt, 1, run.id)
            bindText(stmt, 2, run.taskID)
            bindText(stmt, 3, run.executor.rawValue)
            bindOptionalText(stmt, 4, run.externalSessionID)
            bindOptionalText(stmt, 5, run.externalThreadID)
            bindOptionalText(stmt, 6, run.externalTurnID)
            bindOptionalText(stmt, 7, run.externalRequestID)
            bindOptionalText(stmt, 8, run.deliveryStatus)
            bindOptionalText(stmt, 9, run.replyStatus)
            bindText(stmt, 10, Self.isoString(run.createdAt))
            bindText(stmt, 11, Self.isoString(run.updatedAt))
        }
    }

    public func getExternalRun(byTaskID taskID: String) throws -> ExternalRunRecord? {
        try queryRows("""
            SELECT id, task_id, executor, external_session_id, external_thread_id, external_turn_id, external_request_id, delivery_status, reply_status, created_at, updated_at
            FROM external_runs WHERE task_id = ? ORDER BY updated_at DESC LIMIT 1;
        """, bind: { bindText($0, 1, taskID) }, map: decodeExternalRunRow).first
    }

    public func getExternalRun(byRemoteRequestID requestID: String) throws -> ExternalRunRecord? {
        try queryRows("""
            SELECT id, task_id, executor, external_session_id, external_thread_id, external_turn_id, external_request_id, delivery_status, reply_status, created_at, updated_at
            FROM external_runs WHERE external_request_id = ? LIMIT 1;
        """, bind: { bindText($0, 1, requestID) }, map: decodeExternalRunRow).first
    }

    public func listWaitingExternalRuns(executor: ExecutorKind = .dot) throws -> [ExternalRunRecord] {
        try queryRows("""
            SELECT r.id, r.task_id, r.executor, r.external_session_id, r.external_thread_id, r.external_turn_id, r.external_request_id, r.delivery_status, r.reply_status, r.created_at, r.updated_at
            FROM external_runs r
            JOIN tasks t ON t.id = r.task_id
            WHERE r.executor = ? AND t.state IN ('WaitingExternal', 'Running', 'Unknown')
            ORDER BY r.updated_at ASC;
        """, bind: { bindText($0, 1, executor.rawValue) }, map: decodeExternalRunRow)
    }

    public func getDotConsumerCursor(consumerID: String, channel: String) throws -> Int {
        let rows: [Int] = try queryRows("""
            SELECT last_acked_sequence FROM dot_consumer_cursors WHERE consumer_id = ? AND channel = ?;
        """, bind: { stmt in
            bindText(stmt, 1, consumerID)
            bindText(stmt, 2, channel)
        }, map: { Int(sqlite3_column_int($0, 0)) })
        return rows.first ?? 0
    }

    public func saveDotConsumerCursor(consumerID: String, channel: String, sequence: Int) throws {
        try runStatement("""
            INSERT INTO dot_consumer_cursors (consumer_id, channel, last_acked_sequence, updated_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(consumer_id, channel) DO UPDATE SET
                last_acked_sequence = MAX(dot_consumer_cursors.last_acked_sequence, excluded.last_acked_sequence),
                updated_at = excluded.updated_at;
        """) { stmt in
            bindText(stmt, 1, consumerID)
            bindText(stmt, 2, channel)
            sqlite3_bind_int(stmt, 3, Int32(sequence))
            bindText(stmt, 4, Self.isoString(Date()))
        }
    }

    private func decodeOutboxRow(_ stmt: OpaquePointer) -> OutboxRecord {
        OutboxRecord(
            id: colText(stmt, 0),
            taskID: colText(stmt, 1),
            targetService: colText(stmt, 2),
            idempotencyKey: colText(stmt, 3),
            payloadJSON: colText(stmt, 4),
            status: colText(stmt, 5),
            remoteRequestID: colOptionalText(stmt, 6),
            attemptCount: Int(sqlite3_column_int(stmt, 7)),
            createdAt: Self.parseISO(colText(stmt, 8)),
            updatedAt: Self.parseISO(colText(stmt, 9))
        )
    }

    private func decodeExternalRunRow(_ stmt: OpaquePointer) -> ExternalRunRecord {
        ExternalRunRecord(
            id: colText(stmt, 0),
            taskID: colText(stmt, 1),
            executor: ExecutorKind(rawValue: colText(stmt, 2)) ?? .dot,
            externalSessionID: colOptionalText(stmt, 3),
            externalThreadID: colOptionalText(stmt, 4),
            externalTurnID: colOptionalText(stmt, 5),
            externalRequestID: colOptionalText(stmt, 6),
            deliveryStatus: colOptionalText(stmt, 7),
            replyStatus: colOptionalText(stmt, 8),
            createdAt: Self.parseISO(colText(stmt, 9)),
            updatedAt: Self.parseISO(colText(stmt, 10))
        )
    }

    public func saveTelemetryTrace(_ trace: TelemetryTrace) throws {
        let json = try encodeJSON(trace)
        try runStatement("""
            INSERT INTO telemetry_traces (trace_id, request_id, payload_json, created_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(trace_id) DO UPDATE SET payload_json = excluded.payload_json;
        """) { stmt in
            bindText(stmt, 1, trace.traceID)
            bindText(stmt, 2, trace.requestID)
            bindText(stmt, 3, json)
            bindText(stmt, 4, Self.isoString(Date()))
        }
    }

    public func recentTelemetryTraces(limit: Int = 20) throws -> [TelemetryTrace] {
        try queryRows("SELECT payload_json FROM telemetry_traces ORDER BY created_at DESC LIMIT ?;", bind: {
            sqlite3_bind_int($0, 1, Int32(limit))
        }) { stmt in
            try decodeJSON(TelemetryTrace.self, from: colText(stmt, 0))
        }
    }

    // MARK: - SQLite Helpers

    private func runStatement(_ sql: String, bind: (OpaquePointer) throws -> Void) throws {
        guard let db else { throw StorageError.openFailed("Database closed") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StorageError.executionFailed(Self.lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        try bind(stmt)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw StorageError.executionFailed(Self.lastError(db))
        }
    }

    private func queryRows<T>(_ sql: String, bind: (OpaquePointer) throws -> Void, map: (OpaquePointer) throws -> T) throws -> [T] {
        guard let db else { throw StorageError.openFailed("Database closed") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StorageError.executionFailed(Self.lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        try bind(stmt)
        var results: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                results.append(try map(stmt))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw StorageError.executionFailed(Self.lastError(db))
            }
        }
        return results
    }

    private static func execRaw(db: OpaquePointer, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? lastError(db)
            sqlite3_free(errMsg)
            throw StorageError.executionFailed(msg)
        }
    }

    private static func querySingleInt(db: OpaquePointer, sql: String) throws -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StorageError.executionFailed(lastError(db))
        }
        defer { sqlite3_finalize(stmt) }
        if sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int(stmt, 0))
        }
        return 0
    }

    private static func lastError(_ db: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(db))
    }

    private func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, idx, value, -1, transient)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String?) {
        if let value {
            bindText(stmt, idx, value)
        } else {
            sqlite3_bind_null(stmt, idx)
        }
    }

    private func colText(_ stmt: OpaquePointer, _ idx: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, idx) else { return "" }
        return String(cString: ptr)
    }

    private func colOptionalText(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL, let ptr = sqlite3_column_text(stmt, idx) else {
            return nil
        }
        return String(cString: ptr)
    }

    private func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        do {
            let data = try encoder.encode(value)
            return String(decoding: data, as: UTF8.self)
        } catch {
            throw StorageError.encodingError(error.localizedDescription)
        }
    }

    private func decodeJSON<T: Decodable>(_ type: T.Type, from raw: String) throws -> T {
        try decoder.decode(type, from: Data(raw.utf8))
    }

    private func decodeMessageRow(_ stmt: OpaquePointer) throws -> MessageRecord {
        let attr: ExecutionAttribution? = try colOptionalText(stmt, 6).map {
            try decodeJSON(ExecutionAttribution.self, from: $0)
        }
        return MessageRecord(
            id: colText(stmt, 0),
            conversationID: colText(stmt, 1),
            clientMessageID: colOptionalText(stmt, 2),
            source: MessageSource(rawValue: colText(stmt, 3)) ?? .assistant,
            content: colText(stmt, 4),
            taskID: colOptionalText(stmt, 5),
            attribution: attr,
            isStreaming: sqlite3_column_int(stmt, 7) != 0,
            createdAt: Self.parseISO(colText(stmt, 8)),
            updatedAt: Self.parseISO(colText(stmt, 9))
        )
    }

    private func decodeTaskRow(_ stmt: OpaquePointer) -> TaskRecord {
        TaskRecord(
            id: colText(stmt, 0),
            conversationID: colText(stmt, 1),
            initiatingMessageID: colText(stmt, 2),
            idempotencyKey: colText(stmt, 3),
            title: colText(stmt, 4),
            goal: colText(stmt, 5),
            state: TaskState(rawValue: colText(stmt, 6)) ?? .unknown,
            executor: ExecutorKind(rawValue: colText(stmt, 7)) ?? .flash,
            targetResource: colOptionalText(stmt, 8),
            summary: colOptionalText(stmt, 9),
            errorReason: colOptionalText(stmt, 10),
            createdAt: Self.parseISO(colText(stmt, 11)),
            updatedAt: Self.parseISO(colText(stmt, 12))
        )
    }

    private func decodeApprovalRow(_ stmt: OpaquePointer) -> ApprovalRequestRecord {
        ApprovalRequestRecord(
            id: colText(stmt, 0),
            taskID: colText(stmt, 1),
            conversationID: colText(stmt, 2),
            operation: colText(stmt, 3),
            targetResource: colText(stmt, 4),
            normalizedParamsJSON: colText(stmt, 5),
            riskLevel: RiskLevel(rawValue: colText(stmt, 6)) ?? .p2Sensitive,
            title: colText(stmt, 7),
            impactDescription: colText(stmt, 8),
            expiresAt: Self.parseISO(colText(stmt, 9)),
            status: ApprovalStatus(rawValue: colText(stmt, 10)) ?? .pending,
            createdAt: Self.parseISO(colText(stmt, 11)),
            resolvedAt: colOptionalText(stmt, 12).map(Self.parseISO)
        )
    }

    private func decodeMemoryRow(_ stmt: OpaquePointer) throws -> MemoryItem {
        let scopes = try decodeJSON([String].self, from: colText(stmt, 8))
        return MemoryItem(
            id: colText(stmt, 0),
            tier: MemoryTier(rawValue: colText(stmt, 1)) ?? .longTerm,
            content: colText(stmt, 2),
            sourceMessageID: colOptionalText(stmt, 3),
            createdAt: Self.parseISO(colText(stmt, 4)),
            lastConfirmedAt: colOptionalText(stmt, 5).map(Self.parseISO),
            expiresAt: colOptionalText(stmt, 6).map(Self.parseISO),
            sensitivity: MemorySensitivity(rawValue: colText(stmt, 7)) ?? .normal,
            allowedModelScopes: scopes,
            confirmationStatus: MemoryConfirmationStatus(rawValue: colText(stmt, 9)) ?? .proposed,
            version: Int(sqlite3_column_int(stmt, 10))
        )
    }

    private static func isoString(_ date: Date) -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt.string(from: date)
    }

    private static func parseISO(_ string: String) -> Date {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fmt.date(from: string) { return d }
        fmt.formatOptions = [.withInternetDateTime]
        return fmt.date(from: string) ?? Date(timeIntervalSince1970: 0)
    }
}
