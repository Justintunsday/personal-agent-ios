import Foundation
import PersonalAgentContracts

/// Personal Memory Service wrapping SQLiteStore + FTS5 + Revisions with privacy boundaries (Spec §13).
public actor MemoryService {
    private let store: SQLiteStore

    public init(store: SQLiteStore) {
        self.store = store
    }

    public func listOrSearch(query: String? = nil, tier: MemoryTier? = nil, limit: Int = 50) async throws -> [MemoryItem] {
        try await store.searchMemories(query: query, tier: tier, limit: limit)
    }

    public func createOrUpdate(_ request: UpdateMemoryRequest, sourceMessageID: String? = nil) async throws -> MemoryItem {
        let now = Date()
        let expiresAt: Date? = (request.tier == .episodic)
            ? Calendar.current.date(byAdding: .day, value: 90, to: now)
            : nil

        if let id = request.id, var existing = try await store.getMemory(id: id) {
            existing.content = request.content
            existing.sensitivity = request.sensitivity
            existing.allowedModelScopes = request.allowedModelScopes
            existing.confirmationStatus = request.confirmationStatus
            if request.confirmationStatus == .confirmed {
                existing.lastConfirmedAt = now
            }
            try await store.upsertMemory(existing, revisionReason: request.reason)
            return try await store.getMemory(id: id) ?? existing
        }

        let item = MemoryItem(
            tier: request.tier,
            content: request.content,
            sourceMessageID: sourceMessageID,
            createdAt: now,
            lastConfirmedAt: request.confirmationStatus == .confirmed ? now : nil,
            expiresAt: expiresAt,
            sensitivity: request.sensitivity,
            allowedModelScopes: request.allowedModelScopes,
            confirmationStatus: request.confirmationStatus
        )
        try await store.upsertMemory(item, revisionReason: request.reason)
        return item
    }

    /// Synchronously deletes local memory, FTS5 index, and derived summaries, with honest third-party disclaimer (Spec §13.5).
    public func delete(id: String) async throws -> DeleteMemoryResponse {
        let deleted = try await store.deleteMemory(id: id)
        let note = deleted
            ? "已同步删除本机记忆、FTS5 检索索引及相关派生摘要。注意：无法承诺此前已授权发送至外部模型服务的内容会自动消失。"
            : "未找到对应记忆记录。"
        return DeleteMemoryResponse(deleted: deleted, localNote: note)
    }

    public func revisions(for memoryID: String) async throws -> [MemoryRevision] {
        try await store.listMemoryRevisions(memoryID: memoryID)
    }
}
