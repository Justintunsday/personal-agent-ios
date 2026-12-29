import Foundation
import PersonalAgentContracts
import PersonalAgentAdapters

public struct BuiltContext: Sendable, Equatable {
    public let messages: [FlashMessage]
    public let includedMemoryIDs: [String]
    public let includedCategories: Set<DataCategory>
    public let estimatedTokens: Int

    public init(
        messages: [FlashMessage],
        includedMemoryIDs: [String],
        includedCategories: Set<DataCategory>,
        estimatedTokens: Int
    ) {
        self.messages = messages
        self.includedMemoryIDs = includedMemoryIDs
        self.includedCategories = includedCategories
        self.estimatedTokens = estimatedTokens
    }
}

/// Minimal, permission-filtered Context Builder obeying Spec §13.5:
/// - At most 6 recent turns (12 messages)
/// - At most 5 relevant authorized memories (filtered BEFORE submission)
/// - Concise capability & task summary
/// - Target input budget ~2000–4000 tokens for ordinary requests
public struct ContextBuilder: Sendable {
    public let maxRecentTurns: Int
    public let maxMemories: Int
    public let maxEstimatedTokens: Int

    public init(maxRecentTurns: Int = 6, maxMemories: Int = 5, maxEstimatedTokens: Int = 3600) {
        self.maxRecentTurns = maxRecentTurns
        self.maxMemories = maxMemories
        self.maxEstimatedTokens = maxEstimatedTokens
    }

    public func build(
        currentUserMessage: String,
        recentMessages: [MessageRecord],
        candidateMemories: [MemoryItem],
        capabilities: [CapabilityRecord],
        activeTasks: [TaskRecord],
        targetModelScope: String,
        allowLongTermMemorySharing: Bool,
        conversationSummary: String? = nil,
        objectReferences: [ConversationObjectReference] = []
    ) -> BuiltContext {
        let now = Date()
        var categories: Set<DataCategory> = [.ordinaryMessage, .minimalContext]

        // 1. Permission-filter memories BEFORE including in model payload (Spec §13.5)
        let permittedMemories: [MemoryItem]
        if allowLongTermMemorySharing {
            permittedMemories = candidateMemories.filter { item in
                guard item.confirmationStatus == .confirmed else { return false }
                if let exp = item.expiresAt, exp <= now { return false }
                if item.sensitivity == .privateSensitive {
                    return item.allowedModelScopes.contains(targetModelScope)
                }
                return item.allowedModelScopes.contains(targetModelScope) || item.allowedModelScopes.contains("flash")
            }.prefix(maxMemories).map { $0 }
            if !permittedMemories.isEmpty {
                categories.insert(.longTermMemory)
            }
        } else {
            permittedMemories = []
        }

        // 2. Concise capability summary (never raw verbose dumps)
        let capLines: [String] = capabilities.prefix(16).map { cap in
            let sub = cap.key.subSetting.map { "(\($0))" } ?? ""
            let state = cap.flags.isExecutableInNormalMode ? "可用" : "未验收/不可用[\(cap.verificationStatus.rawValue)]"
            return "- \(cap.key.operation)\(sub) [\(cap.defaultRiskLevel.rawValue), \(state)]: \(cap.summary)"
        }
        var capSummary = capLines.joined(separator: "\n")
        if !activeTasks.isEmpty {
            let taskSummary = activeTasks.prefix(3).map { "- 任务 \($0.id.prefix(8)): \($0.title) [\($0.state.rawValue)]" }.joined(separator: "\n")
            capSummary += "\n\n## 当前活跃任务\n\(taskSummary)"
        }
        if !objectReferences.isEmpty {
            let refText = ObjectReferenceStore.formatForContext(objectReferences)
            capSummary += "\n\n## 最近核验对象引用（可供精确指代，写入仍需本机确认）\n\(refText)"
        }
        if let summary = conversationSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            capSummary += "\n\n## 较早对话压缩摘要\n\(SecretRedactor.redact(summary))"
        }

        let memSummary = permittedMemories.map { "- [\($0.tier.rawValue)] \($0.content)" }.joined(separator: "\n")
        let systemPrompt = FlashPromptBuilder.buildSystemPrompt(
            capabilitiesSummary: capSummary,
            memoriesSummary: memSummary
        )

        var flashMessages: [FlashMessage] = [FlashMessage(role: "system", content: systemPrompt)]
        var usedTokens = estimateTokens(systemPrompt) + estimateTokens(currentUserMessage)

        // 3. Up to 6 recent turns (excluding duplicate copy of current message)
        let maxHistoryMessages = maxRecentTurns * 2
        let historySlice = recentMessages.suffix(maxHistoryMessages)
        var includedHistory: [FlashMessage] = []
        for msg in historySlice.reversed() {
            let role = (msg.source == .user) ? "user" : "assistant"
            let sanitized = SecretRedactor.redact(msg.content)
            let tokens = estimateTokens(sanitized)
            if usedTokens + tokens > maxEstimatedTokens {
                break
            }
            usedTokens += tokens
            includedHistory.append(FlashMessage(role: role, content: sanitized))
        }
        flashMessages.append(contentsOf: includedHistory.reversed())
        flashMessages.append(FlashMessage(role: "user", content: currentUserMessage))

        return BuiltContext(
            messages: flashMessages,
            includedMemoryIDs: permittedMemories.map(\.id),
            includedCategories: categories,
            estimatedTokens: usedTokens
        )
    }

    public func estimateTokens(_ text: String) -> Int {
        // Conservative heuristic handling both CJK (~1.5 chars/token) and ASCII (~4 chars/token)
        var asciiCount = 0
        var nonAsciiCount = 0
        for scalar in text.unicodeScalars {
            if scalar.value < 128 { asciiCount += 1 } else { nonAsciiCount += 1 }
        }
        return max(1, (asciiCount / 4) + ((nonAsciiCount * 2) / 3) + 4)
    }
}
