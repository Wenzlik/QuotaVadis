import Foundation
import Synchronization

/// What a Keychain read of a login found. `unreadable` is a login that exists but cannot be read right now (locked
/// Keychain, no grant): never a reason to borrow another one.
enum StoredLogin: Sendable {
    case missing, unreadable
    case value(ClaudeCredentials)
}

enum VaultUpdate: Sendable { case saved, missing, failed }

/// The Keychain item of QuotaVadis's own Claude login. Closures, so tests use an in-memory one.
struct ClaudeTokenVault: Sendable {
    var read: @Sendable () -> StoredLogin
    /// Sign-in: updates or adds, and may show the Keychain's own UI.
    var replace: @Sendable (ClaudeCredentials) -> Bool
    /// Rotation: only updates an existing item, so a deleted login cannot come back.
    var update: @Sendable (ClaudeCredentials) -> VaultUpdate
    /// True once the item is gone, also when there was none.
    var delete: @Sendable () -> Bool

    static let keychain = ClaudeTokenVault(
        read: { ClaudeTokenStore.read(account: ClaudeOwnLogin.account) },
        replace: { creds in
            #if os(macOS)
            return ProviderInteractionContext.allowingInteraction { ClaudeTokenStore.save(creds, account: ClaudeOwnLogin.account, replacing: true) }
            #else
            return false
            #endif
        },
        update: { ClaudeTokenStore.update($0, account: ClaudeOwnLogin.account) },
        delete: {
            #if os(macOS)
            return ProviderInteractionContext.allowingInteraction { ClaudeTokenStore.delete(account: ClaudeOwnLogin.account) }
            #else
            return true
            #endif
        })
}

/// Credentials plus where they came from, so a retry cannot switch to another login.
struct ClaudeAccess: Sendable {
    enum Source: Sendable, Equatable { case own, foreign(service: String?) }
    let creds: ClaudeCredentials
    let source: Source
}

/// The one place Claude tokens are handed out, and the only one that rotates any.
///
/// - **Own** login (QuotaVadis's sign-in): the refresh token is ours. Refreshes are serialized here, and a result is
///   stored only while the login it was derived from is still the current one, so a sign-out or a new sign-in during a
///   refresh always wins.
/// - **Foreign** logins (Claude Code's, default or an extra profile): the access token is borrowed and never renewed.
///   Redeeming their refresh token would rotate it on the server and sign Claude Code out.
actor ClaudeTokenManager {
    static let shared = ClaudeTokenManager()
    /// For the command line tool. A second process redeeming the app's refresh token would race it, and one that exits
    /// right after a failed save would lose the rotated token for good.
    static let readOnly = ClaudeTokenManager(mayRotate: false)

    /// A rotated token the Keychain has not accepted yet. `onDisk` is the refresh token still stored there: after two
    /// rotations without a save it is not the one just redeemed.
    private struct Unsaved {
        let creds: ClaudeCredentials
        let onDisk: String
    }

    /// Newest sign-in or sign-out that was applied.
    private var lastIntent = 0
    /// Bumped whenever the own login is replaced or removed.
    private var generation = 0
    private var refreshing: (generation: Int, task: Task<ClaudeCredentials, any Error>)?
    private var unsaved: Unsaved? {
        didSet {
            let isUnsaved = unsaved != nil
            unsavedFlag.withLock { $0 = isUnsaved }
        }
    }
    /// Mirrors `unsaved != nil` for readers that must not wait for the actor; written only by the observer above.
    private let unsavedFlag = Mutex(false)
    /// Access token minted by the last refresh a 401 forced: if that one is rejected too, refreshing is not the cure.
    private var forcedMint: String?

    private let vault: ClaudeTokenVault
    private let mint: @Sendable (String) async throws -> ClaudeTokenRefresher.TokenResponse
    private let foreign: @Sendable (_ service: String?, _ dropCopies: Bool) throws -> ClaudeCredentials
    private let now: @Sendable () -> Date
    private let mayRotate: Bool

    init(vault: ClaudeTokenVault = .keychain,
         mint: @escaping @Sendable (String) async throws -> ClaudeTokenRefresher.TokenResponse = { try await ClaudeTokenRefresher.mint($0) },
         foreign: @escaping @Sendable (_ service: String?, _ dropCopies: Bool) throws -> ClaudeCredentials = { service, dropCopies in
             if dropCopies { ClaudeCredentials.invalidate(service: service) }
             return try ClaudeCredentials.load(service: service, force: dropCopies)
         },
         now: @escaping @Sendable () -> Date = { Date.now },
         mayRotate: Bool = true) {
        self.vault = vault; self.mint = mint; self.foreign = foreign; self.now = now; self.mayRotate = mayRotate
    }

    // MARK: Reading

    /// The login to use: our own when there is one (for the default service), else Claude Code's as it is. Not isolated:
    /// a foreign read may sit behind a Keychain dialog and must not block a sign-in or sign-out.
    nonisolated func credentials(service: String?) async throws -> ClaudeAccess {
        if service == nil, let own = try await own(rejecting: nil) { return ClaudeAccess(creds: own, source: .own) }
        return ClaudeAccess(creds: try foreign(service, false), source: .foreign(service: service))
    }

    /// After a 401 for `rejected`: another token from the same source, or an error. An own login is refreshed at most
    /// once; a foreign one is only read again, in case its owner has rotated it meanwhile.
    nonisolated func renew(_ rejected: ClaudeAccess) async throws -> ClaudeAccess {
        let token = rejected.creds.accessToken
        switch rejected.source {
        case .own:
            guard let own = try await own(rejecting: token) else { throw ProviderError.notLoggedIn }
            return ClaudeAccess(creds: own, source: .own)
        case .foreign(let service):
            let creds = try foreign(service, true)
            guard creds.accessToken != token else { throw ProviderError.unauthorized }
            return ClaudeAccess(creds: creds, source: rejected.source)
        }
    }

    /// The renewed login works but exists only in memory: it is lost if the app quits before the Keychain takes it.
    /// Not isolated: a Keychain dialog nobody answers holds the actor, and a refresh of every provider ends with this read.
    nonisolated var hasUnsavedToken: Bool { unsavedFlag.withLock { $0 } }

    // MARK: Sign-in and sign-out
    // `intent` is the order of the user's clicks (`ClaudeOwnLogin.nextIntent`), so the last click wins in whatever order
    // the calls arrive here. No suspension point in either, and nothing changes unless the Keychain did.

    func signIn(_ creds: ClaudeCredentials, intent: Int) throws {
        guard intent > lastIntent else { throw ClaudeOwnLogin.LoginError.superseded }
        guard vault.replace(creds) else { throw ClaudeOwnLogin.LoginError.keychainSaveFailed }
        loginChanged(intent)
    }

    func signOut(intent: Int) throws {
        guard intent > lastIntent else { return }
        guard vault.delete() else { throw ClaudeOwnLogin.LoginError.keychainDeleteFailed }
        loginChanged(intent)
    }

    private func loginChanged(_ intent: Int) {
        lastIntent = intent
        generation += 1
        refreshing = nil
        unsaved = nil
        forcedMint = nil
    }

    // MARK: Own login

    private func needsRefresh(_ creds: ClaudeCredentials) -> Bool {
        guard let expiry = creds.expiresAt else { return true }
        return expiry <= now().addingTimeInterval(60)
    }

    /// nil = no own login. `rejected`: the access token the API just answered 401 to.
    private func own(rejecting rejected: String?) async throws -> ClaudeCredentials? {
        guard let (creds, onDisk) = try currentOwn() else { return nil }
        let isRejected = creds.accessToken == rejected
        if !needsRefresh(creds) {
            if !isRejected { return creds }
            if creds.accessToken == forcedMint { throw ProviderError.unauthorized }
        }
        guard mayRotate else { throw isRejected ? ProviderError.unauthorized : ProviderError.tokenExpired }
        if let refreshing, refreshing.generation == generation { return try await refreshing.task.value }
        let started = generation
        // Unstructured: a cancelled caller must not abort a rotation the server may already have made.
        let task = Task { try await self.rotate(creds, onDisk: onDisk, started: started, forced: isRejected) }
        refreshing = (generation: started, task: task)   // before the task can run: nothing suspends in between
        return try await task.value
    }

    /// The login as it stands, after another try at saving a token that is still only in memory.
    private func currentOwn() throws -> (creds: ClaudeCredentials, onDisk: String?)? {
        if let pending = unsaved {
            switch commit(pending.creds, replacing: pending.onDisk) {
            case .saved: return (pending.creds, pending.creds.refreshToken)
            case .kept: return (pending.creds, pending.onDisk)
            case .replaced(let stored): return (stored, stored.refreshToken)
            case .gone: return nil
            }
        }
        switch vault.read() {
        case .missing: return nil
        case .unreadable: throw ProviderError.keychainDenied
        case .value(let stored): return (stored, stored.refreshToken)
        }
    }

    /// The only caller of `mint`, reached only from `own`: no foreign refresh token can get here.
    private func rotate(_ used: ClaudeCredentials, onDisk: String?, started: Int, forced: Bool) async throws -> ClaudeCredentials {
        defer { if refreshing?.generation == started { refreshing = nil } }
        guard started == generation else { throw ProviderError.notLoggedIn }
        guard let token = used.refreshToken, !token.isEmpty, let onDisk else { throw ProviderError.tokenExpired }
        let response: ClaudeTokenRefresher.TokenResponse
        do {
            response = try await mint(token)
        } catch ProviderError.unauthorized {
            guard started == generation else { throw ProviderError.notLoggedIn }
            // Another process may have rotated it first and stored the result.
            if unsaved == nil, case .value(let stored) = vault.read(), stored.refreshToken != token, !needsRefresh(stored) { return stored }
            throw ProviderError.unauthorized
        }
        // Signed out or signed in again while the request ran: this result belongs to nobody.
        guard started == generation else { throw ProviderError.notLoggedIn }
        let minted = ClaudeCredentials(accessToken: response.accessToken, refreshToken: response.refreshToken ?? token,
                                       expiresAt: now().addingTimeInterval(response.expiresIn), subscriptionType: used.subscriptionType)
        if forced { forcedMint = minted.accessToken }
        switch commit(minted, replacing: onDisk) {
        case .saved, .kept: return minted
        case .replaced(let stored): return stored
        case .gone: throw ProviderError.notLoggedIn
        }
    }

    private enum Commit {
        case saved, kept, gone
        case replaced(ClaudeCredentials)
    }

    /// The only place a rotated token is written: compare with what the Keychain holds, then swap. No suspension point.
    /// A write that fails keeps the token in `unsaved`, and every later acquisition tries again.
    /// ponytail: the Keychain has no atomic compare-and-swap, so another process can still write between the read and the
    /// update. The app is the only one that rotates; two running copies of it would need a lock file.
    private func commit(_ minted: ClaudeCredentials, replacing onDisk: String) -> Commit {
        switch vault.read() {
        case .missing:
            unsaved = nil
            return .gone
        case .value(let stored) where stored.refreshToken != onDisk:
            unsaved = nil
            return .replaced(stored)
        case .value:
            switch vault.update(minted) {
            case .saved:
                unsaved = nil
                return .saved
            case .missing:
                unsaved = nil
                return .gone
            case .failed: break
            }
        case .unreadable: break
        }
        unsaved = Unsaved(creds: minted, onDisk: onDisk)
        return .kept
    }
}
