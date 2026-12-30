import Foundation
import XCTest
@testable import PersonalAgentContracts
@testable import PersonalAgentAdapters
@testable import PersonalAgentCore

/// Phase 2 Unit Tests covering:
/// 1. `POSIXSubprocessRunner` (fixed argv, zero shell interpolation, env sanitization, truncation, SIGTERM/SIGKILL timeout)
/// 2. `ObjectReferenceStore` extraction & persistence across SQLite reopens
/// 3. `ConversationSummarizer` compression, secret redaction & synchronous clear on `deleteMemory`
final class Phase2UnitTests: XCTestCase {

    func testPOSIXSubprocessRunnerNoShellInterpolationAndSanitizesEnv() async throws {
        // 1. Passing shell metacharacters MUST be passed literally as argv, NEVER executed by a shell!
        let echoRes = try await POSIXSubprocessRunner.run(
            executable: "/bin/echo",
            arguments: ["hello; echo PWNED $(id)"],
            timeoutSeconds: 5
        )
        XCTAssertEqual(echoRes.exitCode, 0)
        XCTAssertFalse(echoRes.timedOut)
        let stdoutStr = String(decoding: echoRes.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(stdoutStr, "hello; echo PWNED $(id)")

        // 2. Environment sanitization strips disallowed keys (`EVIL_SECRET`) while passing allowlisted keys
        let envRes = try await POSIXSubprocessRunner.run(
            executable: "/usr/bin/env",
            arguments: [],
            environment: [
                "PATH": "/usr/bin:/bin",
                "PERSONAL_AGENT_BOOTSTRAP_ROOT": "/var/jb",
                "HOME": "/tmp/isolated",
                "OPENCODE_CONFIG": "/tmp/outside.json",
                "OPENCODE_CONFIG_PROJECT_DISABLE": "1",
                "EVIL_SECRET": "top-secret-should-not-leak",
                "LD_PRELOAD": "/tmp/evil.so",
                "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib"
            ],
            timeoutSeconds: 5
        )
        let envOut = String(decoding: envRes.stdout, as: UTF8.self)
        XCTAssertTrue(envOut.contains("PERSONAL_AGENT_BOOTSTRAP_ROOT=/var/jb"))
        XCTAssertFalse(envOut.contains("OPENCODE_CONFIG"))
        XCTAssertFalse(envOut.contains("EVIL_SECRET"))
        XCTAssertFalse(envOut.contains("LD_PRELOAD"))
        XCTAssertFalse(envOut.contains("DYLD_INSERT_LIBRARIES"))

        // 3. Output cap truncates cleanly without OOM
        let truncRes = try await POSIXSubprocessRunner.run(
            executable: "/usr/bin/python3",
            arguments: ["-c", "print('A' * 4096)"],
            timeoutSeconds: 5,
            maxOutputBytes: 128
        )
        XCTAssertEqual(truncRes.exitCode, 0)
        XCTAssertTrue(truncRes.outputTruncated)
        XCTAssertLessThanOrEqual(truncRes.stdout.count, 129)

        // 4. Hung child is terminated cleanly within timeout
        let start = Date()
        let timeoutRes = try await POSIXSubprocessRunner.run(
            executable: "/bin/sleep",
            arguments: ["10"],
            timeoutSeconds: 0.25
        )
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertTrue(timeoutRes.timedOut)
        XCTAssertLessThan(elapsed, 2.5)
    }

    func testObjectReferenceStoreExtractsAndPersistsVerifiedEntities() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pa-objref-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dbPath = tmp.appendingPathComponent("refs.sqlite").path

        let convID = "conv-refs"
        do {
            let store = try SQLiteStore(databasePath: dbPath)
            try await store.upsertConversation(ConversationRecord(id: convID, title: "对象引用测试"))
            let refStore = ObjectReferenceStore(store: store)

            let calReceipt = ExecutionReceipt(
                toolCallID: "tc1",
                requestID: "r1",
                operation: "calendar.events",
                backend: .controlAPI,
                status: .verified,
                verificationStatus: .fixtureTested,
                completeForScope: true,
                source: "FixtureEventKit",
                payload: [
                    "events": .array([
                        .object(["event_id": .string("ev-101"), "title": .string("架构评审会")]),
                        .object(["event_id": .string("ev-102"), "title": .string("客户同步")])
                    ])
                ]
            )
            let remReceipt = ExecutionReceipt(
                toolCallID: "tc2",
                requestID: "r2",
                operation: "reminders.create",
                backend: .controlAPI,
                status: .verified,
                verificationStatus: .fixtureTested,
                completeForScope: true,
                source: "FixtureEventKit",
                payload: [
                    "reminder_id": .string("rem-202"),
                    "list_id": .string("list-work"),
                    "title": .string("携带会议PPT和充电器")
                ]
            )

            let r1 = await refStore.recordReferences(from: calReceipt, conversationID: convID)
            let r2 = await refStore.recordReferences(from: remReceipt, conversationID: convID)
            XCTAssertEqual(r1.count, 2)
            XCTAssertEqual(r2.count, 2)
            await store.close()
        }

        // Reopen SQLite and verify object references survived restart + appear in ContextBuilder
        let store2 = try SQLiteStore(databasePath: dbPath)
        let refStore2 = ObjectReferenceStore(store: store2)
        let loaded = await refStore2.recentReferences(conversationID: convID, limit: 10)
        XCTAssertTrue(loaded.contains(where: { $0.kind == "event" && $0.objectID == "ev-101" }))
        XCTAssertTrue(loaded.contains(where: { $0.kind == "reminder" && $0.objectID == "rem-202" }))
        XCTAssertTrue(loaded.contains(where: { $0.kind == "reminder_list" && $0.objectID == "list-work" }))

        let ctx = ContextBuilder().build(
            currentUserMessage: "把刚才那个提醒标为完成",
            recentMessages: [],
            candidateMemories: [],
            capabilities: [],
            activeTasks: [],
            targetModelScope: "deepseek",
            allowLongTermMemorySharing: false,
            conversationSummary: "较早讨论了明天会议安排",
            objectReferences: loaded
        )
        let sysPrompt = ctx.messages.first?.content ?? ""
        XCTAssertTrue(sysPrompt.contains("rem-202"))
        XCTAssertTrue(sysPrompt.contains("较早讨论了明天会议安排"))
    }

    func testConversationSummarizerCompressesOlderTurnsRedactsSecretsAndClearsOnMemoryDelete() async throws {
        let store = try SQLiteStore(databasePath: ":memory:")
        let convID = "conv-summary"
        try await store.upsertConversation(ConversationRecord(id: convID, title: "长对话摘要"))

        // Insert 16 messages (> 12-message active window), including one with an embedded secret
        for i in 0..<16 {
            let content = i == 1
                ? "我以前的临时token是 sk-secretleak1234567890abcd 不要外发"
                : "第 \(i + 1) 条对话消息内容"
            _ = try await store.insertUserMessageIdempotent(MessageRecord(
                conversationID: convID,
                clientMessageID: "cm-\(i)",
                source: i % 2 == 0 ? .user : .flash,
                content: content,
                createdAt: Date().addingTimeInterval(Double(i)),
                updatedAt: Date().addingTimeInterval(Double(i))
            ))
        }

        let summarizer = ConversationSummarizer(recentMessageWindow: 12, maxSummaryChars: 600)
        let summary = try await summarizer.refreshConversationSummary(conversationID: convID, store: store)
        let unwrapped = try XCTUnwrap(summary)
        XCTAssertTrue(unwrapped.contains("第 1 条对话消息内容"))
        XCTAssertFalse(unwrapped.contains("sk-secretleak1234567890abcd"), "Summary MUST redact embedded secrets")
        XCTAssertFalse(unwrapped.contains("第 16 条对话消息内容"), "Recent window turns should not be duplicated in older summary")

        let persistedConv = try await store.getConversation(id: convID)
        XCTAssertEqual(persistedConv?.summary, unwrapped)

        // Spec §13.5: Deleting a memory MUST synchronously wipe cached conversation summaries!
        let mem = MemoryItem(tier: .longTerm, content: "待删除记忆", confirmationStatus: .confirmed)
        try await store.upsertMemory(mem)
        let deleted = try await store.deleteMemory(id: mem.id)
        XCTAssertTrue(deleted)

        let afterMemDelete = try await store.getConversation(id: convID)
        XCTAssertNil(afterMemDelete?.summary, "deleteMemory MUST synchronously invalidate derived conversation summaries")
    }
}
