import Foundation
#if canImport(Security)
import Security
#endif

/// Generalized Keychain store adapted from dots-bridge-client `KeychainStore.swift` (Spec §14.4).
/// Stores API keys, IPC auth materials, and service credentials with `AfterFirstUnlockThisDeviceOnly`.
public final class AgentKeychainStore: Sendable {
    public static let shared = AgentKeychainStore()
    private let service: String

    public init(service: String = "com.personalagent.ios.secrets") {
        self.service = service
    }

    @discardableResult
    public func saveSecret(_ value: String, account: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return deleteSecret(account: account)
        }
        #if canImport(Security)
        guard let data = trimmed.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        #else
        return false
        #endif
    }

    public func loadSecret(account: String) -> String {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            return ""
        }
        return value
        #else
        return ""
        #endif
    }

    @discardableResult
    public func deleteSecret(account: String) -> Bool {
        #if canImport(Security)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
        #else
        return false
        #endif
    }
}

/// Atomic file-protected draft store adapted from BridgeChat `DraftStore` (Spec §22.1).
/// Caps each draft at 40,000 characters and retains up to 40 LRU conversations.
public final class DraftStore {
    private let fileURL: URL
    private let maxChars = 40_000
    private let maxKeys = 40
    private var entries: [String: DraftEntry] = [:]

    private struct DraftEntry: Codable {
        let text: String
        let updatedAt: TimeInterval
    }

    public init(directory: URL? = nil) {
        let base = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("PersonalAgent", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        self.fileURL = base.appendingPathComponent("drafts.json")
        load()
    }

    public func draft(for conversationID: String?) -> String {
        entries[conversationID ?? "new"]?.text ?? ""
    }

    public func save(_ text: String, for conversationID: String?) {
        let key = conversationID ?? "new"
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            entries.removeValue(forKey: key)
        } else {
            entries[key] = DraftEntry(text: String(text.prefix(maxChars)), updatedAt: Date().timeIntervalSince1970)
        }
        if entries.count > maxKeys {
            let sortedKeys = entries.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(maxKeys).map(\.key)
            let keep = Set(sortedKeys)
            entries = entries.filter { keep.contains($0.key) }
        }
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: DraftEntry].self, from: data) else {
            return
        }
        entries = decoded
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        #if os(iOS)
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtection])
        #else
        try? data.write(to: fileURL, options: [.atomic])
        #endif
    }
}
