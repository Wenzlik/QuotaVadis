import Foundation
#if os(macOS)
import Security
#endif

/// Claude tokens in a Keychain item QuotaVadis itself created, keyed by the Claude Code service the token
/// came from (`Claude Code-credentials`, or a `-<hash>` variant).
///
/// Claude Code's own item is the one we can never stop being asked about: it rotates, and a rotation replaces
/// the item, which throws away the ACL entry an "Always Allow" had added — that is why the prompt keeps coming
/// back after a day of quiet. Our item carries our own ACL, so reading it never prompts. Every successful read
/// of Claude Code's item leaves a copy here, and the copy answers every later read until the token in it
/// actually expires, so the prompt-capable read happens once per token lifetime instead of once per launch.
enum ClaudeTokenStore {
    /// Historic name: the item started out holding only tokens minted for extra profiles.
    static let service = "cz.zmrhal.QuotaVadis.claude-oauth"

    static func load(account: String) -> ClaudeCredentials? {
        guard case .value(let creds) = read(account: account) else { return nil }
        return creds
    }

    /// `load` with the reason: a read that would prompt is `missing` only when the item really is not there.
    static func read(account: String) -> StoredLogin {
        #if os(macOS)
        if ProviderInteractionContext.backgroundReadWouldPrompt(service: service, account: account) {
            if case .notFound = KeychainAccessPreflight.checkGenericPassword(service: service, account: account) { return .missing }
            return .unreadable
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        let (status, item) = ProviderInteractionContext.copyMatching(query)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess, let data = item as? Data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = obj["accessToken"] as? String else { return .unreadable }
        return .value(ClaudeCredentials(accessToken: token, refreshToken: obj["refreshToken"] as? String,
                                        expiresAt: (obj["expiresAt"] as? Double).map(Date.init(timeIntervalSince1970:)),
                                        subscriptionType: obj["subscriptionType"] as? String))
        #else
        return .missing
        #endif
    }

    #if os(macOS)
    private static func itemQuery(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    private static func encoded(_ creds: ClaudeCredentials) -> Data? {
        var payload: [String: Any] = ["accessToken": creds.accessToken]
        payload["refreshToken"] = creds.refreshToken
        payload["expiresAt"] = creds.expiresAt?.timeIntervalSince1970
        payload["subscriptionType"] = creds.subscriptionType
        return try? JSONSerialization.data(withJSONObject: payload)
    }
    #endif

    /// Replaces the contents of an item that exists and never adds one. For a rotated own login (`ClaudeTokenManager`).
    static func update(_ creds: ClaudeCredentials, account: String) -> VaultUpdate {
        #if os(macOS)
        guard let data = encoded(creds) else { return .failed }
        ProviderInteractionContext.installProcessGuard()
        let attributes: [String: Any] = [kSecValueData as String: data]
        switch SecItemUpdate(itemQuery(account) as CFDictionary, attributes as CFDictionary) {
        case errSecSuccess: return .saved
        case errSecItemNotFound: return .missing
        default: return .failed
        }
        #else
        return .missing
        #endif
    }

    /// Runs from background refreshes: with the process-wide no-UI switch a locked Keychain or an untrusted
    /// signature makes the write fail quietly (the token is still returned to the caller) instead of prompting.
    /// `replacing` skips the newer-wins guard, for a fresh sign-in that is authoritative by definition.
    /// Returns whether the item now holds `creds`; background callers ignore it, an explicit sign-in must not.
    @discardableResult
    static func save(_ creds: ClaudeCredentials, account: String, replacing: Bool = false) -> Bool {
        #if os(macOS)
        guard let data = encoded(creds) else { return false }
        // Never trade a newer copy of Claude Code's token for an older one: two reads can finish in either order.
        if !replacing, let stored = load(account: account),
           (stored.expiresAt ?? .distantPast) >= (creds.expiresAt ?? .distantPast) { return false }
        ProviderInteractionContext.installProcessGuard()
        let query = itemQuery(account)
        let attributes: [String: Any] = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            // Our copy is only useful while this Mac is unlocked and it is always re-derivable from Claude
            // Code's item, so it never needs to leave the device or survive in a locked state.
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        return status == errSecSuccess
        #else
        return false
        #endif
    }

    /// Drops our copy after the API has rejected the token in it, so the next read goes back to the source; also the
    /// sign-out of an own login. Returns whether the item is gone, including when there was none.
    @discardableResult
    static func delete(account: String) -> Bool {
        #if os(macOS)
        ProviderInteractionContext.installProcessGuard()
        let status = SecItemDelete(itemQuery(account) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
        #else
        return true
        #endif
    }
}
