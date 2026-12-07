import Foundation
#if os(macOS)
import Security
import SQLite3
#endif

/// Where a Cursor login came from.
enum CursorCredentialSource: String, Sendable {
    case cursorApp
    case agentCLI

    var label: String {
        switch self {
        case .cursorApp: "Cursor.app session (state.vscdb)"
        case .agentCLI: "Cursor Agent CLI login (Keychain item \(CursorCredentials.agentService))"
        }
    }
}

/// Cursor's login, read-only, from (in order) Cursor.app's VS Code-style global state database or the Cursor
/// Agent CLI's (`agent`) Keychain item. Newer Cursor.app builds keep an opaque, DPoP-bound token in the database
/// that the web API rejects; the CLI still holds a plain JWT that works with the dashboard cookie.
/// We never write to either source.
struct CursorCredentials: Sendable {
    let accessToken: String
    let userID: String
    let email: String?
    let expiresAt: Date?
    var source: CursorCredentialSource = .cursorApp

    static let agentService = "cursor-access-token"
    static let agentAccount = "cursor-user"
    static let signInMessage = "Cursor login isn't usable. Run `agent login` in Terminal or sign in to Cursor again"

    static var stateDBPath: String {
        FileManager.default.userHome
            .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb").path
    }

    /// Everything `load` touches, injectable for tests.
    struct Sources: Sendable {
        var appDBExists: @Sendable () -> Bool
        /// One value from Cursor.app's state database.
        var appValue: @Sendable (String) throws -> String?
        /// Attributes-only presence check: never prompts.
        var agentItemExists: @Sendable () -> Bool
        /// The CLI's token; nil when the item is gone.
        var agentToken: @Sendable () throws -> String?
        var now: @Sendable () -> Date

        static let live = Sources(
            appDBExists: { FileManager.default.fileExists(atPath: CursorCredentials.stateDBPath) },
            appValue: { key in
                #if os(macOS)
                try CursorCredentials.readValue(key: key)
                #else
                nil
                #endif
            },
            agentItemExists: { CursorCredentials.agentItemExists() },
            agentToken: { try CursorCredentials.readAgentToken() },
            now: { .now })
    }

    static func isAvailable(sources: Sources = .live) -> Bool { sources.appDBExists() || sources.agentItemExists() }

    /// Cursor's web session cookie is `<userID>::<jwt>`.
    var cookieHeader: String { "WorkosCursorSessionToken=\(userID)%3A%3A\(accessToken)" }

    static func load(sources: Sources = .live) throws -> CursorCredentials {
        let appExists = sources.appDBExists()
        let agentExists = sources.agentItemExists()
        guard appExists || agentExists else { throw ProviderError.notInstalled }
        let now = sources.now()
        var creds: CursorCredentials?
        if appExists, let token = try? sources.appValue("cursorAuth/accessToken") {
            creds = usable(token, source: .cursorApp, now: now)
        }
        // Only reached when Cursor.app's token is missing, opaque, subject-less or expired, so a working app
        // login never touches the Keychain. A denied read surfaces as keychainDenied, same as Claude.
        if creds == nil, agentExists, let token = try sources.agentToken() {
            creds = usable(token, source: .agentCLI, now: now)
        }
        guard let creds else { throw ProviderError.signInRequired(signInMessage) }
        guard creds.email == nil, appExists else { return creds }
        // The token does not always carry an email claim; Cursor.app caches it next to its own token.
        let cached = (try? sources.appValue("cursorAuth/cachedEmail")).flatMap { $0 }
        return CursorCredentials(accessToken: creds.accessToken, userID: creds.userID, email: cached, expiresAt: creds.expiresAt, source: creds.source)
    }

    /// A JWT with a user id that is not about to expire (same minute of headroom as the fetcher). A token
    /// without `exp` is accepted, as the fetcher does.
    static func usable(_ token: String, source: CursorCredentialSource, now: Date) -> CursorCredentials? {
        guard !token.isEmpty, let creds = try? parse(token: token, source: source) else { return nil }
        if let exp = creds.expiresAt, exp <= now.addingTimeInterval(60) { return nil }
        return creds
    }

    static func parse(token: String, source: CursorCredentialSource = .cursorApp) throws -> CursorCredentials {
        let claims = JWT.payload(token) ?? [:]
        guard let sub = claims["sub"] as? String,
              let userID = sub.split(separator: "|").last.map(String.init), !userID.isEmpty else {
            throw ProviderError.decoding("Cursor token has no user id")
        }
        return CursorCredentials(accessToken: token, userID: userID, email: claims["email"] as? String,
                                 expiresAt: JWT.expiry(token), source: source)
    }

    /// The CLI token is kept in memory until it nears expiry so background ticks hit the Keychain rarely
    /// (same reasoning as ClaudeCredentials' cache). Dropped on a 401.
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cachedAgentToken: String?

    static func invalidate() { cacheLock.withLock { cachedAgentToken = nil } }

    #if os(macOS)
    /// Presence check without reading the secret: no kSecReturnData, so no ACL prompt.
    static func agentItemExists() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: agentService,
            kSecAttrAccount as String: agentAccount,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        return ProviderInteractionContext.copyMatching(query).status == errSecSuccess
    }

    static func readAgentToken() throws -> String? {
        if let token = cacheLock.withLock({ cachedAgentToken }),
           usable(token, source: .agentCLI, now: .now) != nil { return token }
        // Background: only attempt the real read once the lock check and ACL preflight are clear (see ClaudeCredentials).
        if ProviderInteractionContext.backgroundReadWouldPrompt(service: agentService, account: agentAccount) {
            throw ProviderError.keychainDenied
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: agentService,
            kSecAttrAccount as String: agentAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        let (status, item) = ProviderInteractionContext.copyMatching(query)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data, let token = String(data: data, encoding: .utf8) else { return nil }
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            cacheLock.withLock { cachedAgentToken = trimmed }
            return trimmed
        case errSecItemNotFound:
            return nil
        default:
            throw ProviderError.keychainDenied
        }
    }

    static func readValue(key: String) throws -> String? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(stateDBPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            throw ProviderError.decoding("cannot open Cursor state database")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 250)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM ItemTable WHERE key = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else {
            throw ProviderError.decoding("cannot query Cursor state database")
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, key, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        if let text = sqlite3_column_text(stmt, 0) { return String(cString: text) }
        return nil
    }
    #else
    static func agentItemExists() -> Bool { false }
    static func readAgentToken() throws -> String? { nil }
    #endif
}
