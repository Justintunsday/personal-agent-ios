import Foundation
import PersonalAgentContracts

/// Deterministic local Conversation Summarizer (Spec §13.1, §13.5).
/// Compresses older messages outside the recent 6-turn (12-message) context window into a bounded,
/// secret-redacted summary stored on `ConversationRecord.summary` without making extra cloud calls.
/// Synchronously cleared by `SQLiteStore.deleteMemory(id:)` whenever any memory is deleted.
public struct ConversationSummarizer: Sendable {
    public let recentMessageWindow: Int
    public let maxSummaryChars: Int

    public init(recentMessageWindow: Int = 12, maxSummaryChars: Int = 800) {
        self.recentMessageWindow = recentMessageWindow
        self.maxSummaryChars = maxSummaryChars
    }

    /// Generates a deterministic summary of messages strictly older than the recent window,
    /// returning `nil` if all messages already fit in the active window.
    public func summarizeOlderMessages(_ allMessages: [MessageRecord]) -> String? {
        guard allMessages.count > recentMessageWindow else { return nil }
        let olderCount = allMessages.count - recentMessageWindow
        let olderSlice = allMessages.prefix(olderCount)

        var lines: [String] = []
        var totalChars = 0
        // Keep the most relevant older user/assistant milestones (newest-first within older slice, then reversed)
        for msg in olderSlice.reversed() {
            let prefix = msg.source == .user ? "用户" : "助手"
            let redacted = SecretRedactor.redact(msg.content)
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !redacted.isEmpty else { continue }
            let clipped = redacted.count > 80 ? String(redacted.prefix(80)) + "…" : redacted
            let line = "- \(prefix)：\(clipped)"
            if totalChars + line.count + 1 > maxSummaryChars {
                break
            }
            lines.append(line)
            totalChars += line.count + 1
        }
        guard !lines.isEmpty else { return nil }
        return lines.reversed().joined(separator: "\n")
    }

    /// Refreshes and persists `ConversationRecord.summary` in `SQLiteStore` when history overflows the recent window.
    @discardableResult
    public func refreshConversationSummary(conversationID: String, store: SQLiteStore) async throws -> String? {
        guard var conv = try await store.getConversation(id: conversationID) else { return nil }
        let allMessages = try await store.listMessages(conversationID: conversationID, limit: 120)
        guard let summary = summarizeOlderMessages(allMessages) else { return conv.summary }
        if conv.summary != summary {
            conv.summary = summary
            conv.updatedAt = Date()
            try await store.upsertConversation(conv)
        }
        return summary
    }
}
