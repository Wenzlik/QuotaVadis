import Foundation
#if os(macOS)
import Security
#endif

/// A claude.ai `sessionKey`, found in this order: manual value saved in Settings, Claude desktop app cookies,
/// Chrome profiles. Lets people without Claude Code see their limits.
public struct ClaudeWebSession: Sendable {
    public enum Source: String, Sendable { case manual, claudeDesktop, chrome }
    public let sessionKey: String
    public let source: Source
    /// Organization the desktop app / browser last used, when the cookie store says so.
    public let lastActiveOrg: String?

    static let manualService = "cz.zmrhal.QuotaVadis.claude-web-session"

    public static func isAvailable() -> Bool {
        hasManualKey() || ChromiumCookieStore.claudeDesktop.exists || !ChromiumCookieStore.chromeProfiles().isEmpty
    }

    public static func load() throws -> ClaudeWebSession? {
        if let manual = manualKey() { return ClaudeWebSession(sessionKey: manual, source: .manual, lastActiveOrg: nil) }
        var lastError: Error?
        let stores: [(ChromiumCookieStore, Source)] = [(.claudeDesktop, .claudeDesktop)] + ChromiumCookieStore.chromeProfiles().map { ($0, .chrome) }
        for (store, source) in stores where store.exists {
            do {
                if let key = try store.value(name: "sessionKey", domain: "claude.ai"), key.hasPrefix(keyPrefix) {
                    let org = try? store.value(name: "lastActiveOrg", domain: "claude.ai")
                    return ClaudeWebSession(sessionKey: key, source: source, lastActiveOrg: org)
                }
            } catch { lastError = error }
        }
        if let lastError { throw lastError }
        return nil
    }

    // MARK: - Manual session key (our own Keychain item)
    // "Our own" does not exempt it from the ACL prompt: the item trusts the signature of the build that created
    // it, and a Developer ID release and a local Apple Development install are different signatures.

    /// Presence only (attributes, no secret), so it is safe from any context.
    static func hasManualKey() -> Bool {
        #if os(macOS)
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: manualService,
                                    kSecReturnAttributes as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        return ProviderInteractionContext.copyMatching(query).status == errSecSuccess
        #else
        return false
        #endif
    }

    /// The user only ever changes this by saving another one in Settings (`saveManualKey` clears the cache then), so
    /// a successful read is cached for the process's lifetime — at most one background Keychain touch, ever.
    private static let manualKeyCacheLock = NSLock()
    private nonisolated(unsafe) static var manualKeyCache: String??

    public static func manualKey() -> String? {
        #if os(macOS)
        if let cached = manualKeyCacheLock.withLock({ manualKeyCache }) { return cached }
        guard !ProviderInteractionContext.backgroundReadWouldPrompt(service: manualService) else { return nil }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: manualService,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        let (status, item) = ProviderInteractionContext.copyMatching(query)
        let key = (item as? Data).flatMap { String(data: $0, encoding: .utf8) }
        if status == errSecSuccess { manualKeyCacheLock.withLock { manualKeyCache = key } }
        return key
        #else
        return nil
        #endif
    }

    /// Why a pasted key was not saved. Shown under the field in Settings.
    public enum ManualKeyError: Error, LocalizedError, Equatable, Sendable {
        case notASessionKey
        case keychainWriteFailed

        public var errorDescription: String? {
            switch self {
            case .notASessionKey: "That is not a claude.ai session key. Paste the whole sessionKey cookie value, starting with sk-ant-."
            case .keychainWriteFailed: "The session key could not be saved to the Keychain. Unlock the Mac's Keychain and try again."
            }
        }
    }

    static let keyPrefix = "sk-ant-"

    /// The key to store for what the user pasted; nil = remove the saved one. The value goes into a `Cookie` header, so
    /// anything that could end it or start another cookie is refused.
    static func normalized(_ draft: String) throws(ManualKeyError) -> String? {
        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty { return nil }
        let separators: Set<Character> = [";", ","]
        let clean = key.allSatisfy { $0.isASCII && !$0.isWhitespace && !separators.contains($0) }
        guard clean, key.hasPrefix(keyPrefix), key.count > keyPrefix.count else { throw .notASessionKey }
        return key
    }

    /// Validates and stores a pasted key, or removes the saved one for an empty draft; returns what is saved now. A
    /// failed write keeps the previous key. Only ever called when the user saves in Settings, so a prompt here is
    /// expected and answerable.
    @discardableResult
    public static func saveManualKey(_ draft: String) throws -> String? {
        let key = try normalized(draft)
        #if os(macOS)
        ProviderInteractionContext.installProcessGuard()
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: manualService]
        let status: OSStatus
        if let key {
            let value: [String: Any] = [kSecValueData as String: Data(key.utf8)]
            status = ProviderInteractionContext.allowingInteraction { () -> OSStatus in
                let updated = SecItemUpdate(query as CFDictionary, value as CFDictionary)
                guard updated == errSecItemNotFound else { return updated }
                let added = query.merging(value) { _, new in new }
                return SecItemAdd(added as CFDictionary, nil)
            }
        } else {
            let deleted = ProviderInteractionContext.allowingInteraction { SecItemDelete(query as CFDictionary) }
            status = deleted == errSecItemNotFound ? errSecSuccess : deleted
        }
        manualKeyCacheLock.withLock { manualKeyCache = nil }
        guard status == errSecSuccess else { throw ManualKeyError.keychainWriteFailed }
        #endif
        return key
    }
}
