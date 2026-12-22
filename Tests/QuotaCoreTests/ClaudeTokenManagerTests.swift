import Foundation
import Testing
@testable import QuotaCore

// Synthetic values only; the Keychain and the network are never touched.

private func login(_ name: String, refresh: String?, expiresIn: TimeInterval = 3_600) -> ClaudeCredentials {
    ClaudeCredentials(accessToken: name, refreshToken: refresh, expiresAt: .now.addingTimeInterval(expiresIn), subscriptionType: nil)
}

private func response(_ access: String, refresh: String?, expiresIn: Double = 3_600) -> ClaudeTokenRefresher.TokenResponse {
    ClaudeTokenRefresher.TokenResponse(accessToken: access, refreshToken: refresh, expiresIn: expiresIn)
}

/// The own-login item in memory. Tests change it as another process would.
private final class MemoryVault: @unchecked Sendable {
    private let lock = NSLock()
    private var item: ClaudeCredentials?
    private var isLocked = false
    private var refusesWrites = false
    private var dialog: (@Sendable () -> Void)?

    init(_ item: ClaudeCredentials? = nil) { self.item = item }

    var stored: ClaudeCredentials? {
        get { lock.withLock { item } }
        set { lock.withLock { item = newValue } }
    }
    func setLocked(_ value: Bool) { lock.withLock { isLocked = value } }
    func setRefusesWrites(_ value: Bool) { lock.withLock { refusesWrites = value } }
    /// Runs at the start of every read, outside the lock: blocking in it is a Keychain dialog nobody has answered.
    func setDialog(_ value: @escaping @Sendable () -> Void) { lock.withLock { dialog = value } }

    var vault: ClaudeTokenVault {
        ClaudeTokenVault(
            read: {
                let dialog = self.lock.withLock { self.dialog }
                dialog?()
                return self.lock.withLock { () -> StoredLogin in
                    if self.isLocked { return .unreadable }
                    guard let item = self.item else { return .missing }
                    return .value(item)
                }
            },
            replace: { creds in
                self.lock.withLock { () -> Bool in
                    guard !self.refusesWrites else { return false }
                    self.item = creds
                    return true
                }
            },
            update: { creds in
                self.lock.withLock { () -> VaultUpdate in
                    guard !self.refusesWrites, !self.isLocked else { return .failed }
                    guard self.item != nil else { return .missing }
                    self.item = creds
                    return .saved
                }
            },
            delete: {
                self.lock.withLock { () -> Bool in
                    guard !self.refusesWrites else { return false }
                    self.item = nil
                    return true
                }
            })
    }
}

/// Scripted token endpoint: records the refresh tokens it was sent and can hold a request open.
private actor TokenServer {
    private(set) var redeemed: [String] = []
    private var answers: [Result<ClaudeTokenRefresher.TokenResponse, ProviderError>]
    private let gate: AsyncResult<Void>?
    let reached = AsyncResult<Void>()

    init(_ answers: [Result<ClaudeTokenRefresher.TokenResponse, ProviderError>], gate: AsyncResult<Void>? = nil) {
        self.answers = answers; self.gate = gate
    }

    func mint(_ token: String) async throws -> ClaudeTokenRefresher.TokenResponse {
        redeemed.append(token)
        reached.finish(.success(()))
        if let gate { try await gate.value() }
        guard !answers.isEmpty else { throw ProviderError.unauthorized }
        return try answers.removeFirst().get()
    }
}

private func manager(_ vault: MemoryVault, _ server: TokenServer, mayRotate: Bool = true,
                     foreign: @escaping @Sendable (String?, Bool) throws -> ClaudeCredentials = { _, _ in throw ProviderError.notLoggedIn }) -> ClaudeTokenManager {
    ClaudeTokenManager(vault: vault.vault, mint: { try await server.mint($0) }, foreign: foreign, mayRotate: mayRotate)
}

@Suite struct ClaudeTokenManagerTests {
    // MARK: Foreign logins

    @Test func foreignLoginIsNeverRotated() async throws {
        let server = TokenServer([.success(response("minted", refresh: "r"))])
        let tokens = manager(MemoryVault(), server) { service, _ in login("borrowed-\(service ?? "default")", refresh: "cc", expiresIn: -60) }
        let services: [String?] = [nil, "extra"]
        for service in services {
            let access = try await tokens.credentials(service: service)
            #expect(access.source == .foreign(service: service))
            #expect(access.creds.accessToken == "borrowed-\(service ?? "default")")
        }
        #expect(await server.redeemed.isEmpty)
    }

    /// Also for a copy an older version stored with its refresh token.
    @Test func foreignCredentialsCarryNoRefreshToken() throws {
        let key = "test-\(UUID().uuidString)"
        var saved: [ClaudeCredentials] = []
        let fresh = try ClaudeCredentials.borrow(key, force: false, stored: { _ in nil }, save: { creds, _ in saved.append(creds) },
                                                 fresh: { login("fresh", refresh: "cc") })
        #expect(fresh.accessToken == "fresh" && fresh.refreshToken == nil)
        #expect(saved.map(\.accessToken) == ["fresh"])
        #expect(saved.allSatisfy { $0.refreshToken == nil })
        let cached = try ClaudeCredentials.borrow(key, force: false, stored: { _ in nil }, save: { _, _ in }, fresh: { throw ProviderError.keychainDenied })
        #expect(cached.accessToken == "fresh" && cached.refreshToken == nil)
        let old = try ClaudeCredentials.borrow("test-\(UUID().uuidString)", force: false, stored: { _ in login("old", refresh: "cc") },
                                               save: { _, _ in }, fresh: { throw ProviderError.keychainDenied })
        #expect(old.accessToken == "old" && old.refreshToken == nil)
    }

    // MARK: Refreshing the own login

    @Test func validOwnLoginIsUsedAsItIs() async throws {
        let server = TokenServer([])
        let access = try await manager(MemoryVault(login("a0", refresh: "r0")), server).credentials(service: nil)
        #expect(access.source == .own && access.creds.accessToken == "a0")
        #expect(await server.redeemed.isEmpty)
    }

    @Test func concurrentCallersShareOneRefresh() async throws {
        let gate = AsyncResult<Void>()
        let server = TokenServer([.success(response("a1", refresh: "r1"))], gate: gate)
        let vault = MemoryVault(login("a0", refresh: "r0", expiresIn: 10))
        let tokens = manager(vault, server)
        let callers = (0..<5).map { _ in Task { try await tokens.credentials(service: nil).creds.accessToken } }
        try await server.reached.value()
        gate.finish(.success(()))
        for caller in callers { #expect(try await caller.value == "a1") }
        #expect(await server.redeemed == ["r0"])
        #expect(vault.stored?.refreshToken == "r1")
    }

    @Test func cancelledCallerDoesNotAbortRotation() async throws {
        let gate = AsyncResult<Void>()
        let server = TokenServer([.success(response("a1", refresh: "r1"))], gate: gate)
        let vault = MemoryVault(login("a0", refresh: "r0", expiresIn: 10))
        let tokens = manager(vault, server)
        let caller = Task { try await tokens.credentials(service: nil) }
        try await server.reached.value()
        caller.cancel()
        gate.finish(.success(()))
        _ = try? await caller.value
        #expect(vault.stored?.refreshToken == "r1")
    }

    @Test func commandLineToolNeverRotates() async throws {
        let server = TokenServer([.success(response("a1", refresh: "r1"))])
        let vault = MemoryVault(login("a0", refresh: "r0", expiresIn: 10))
        await #expect(throws: ProviderError.tokenExpired) { try await manager(vault, server, mayRotate: false).credentials(service: nil) }
        vault.stored = login("a0", refresh: "r0")
        let tokens = manager(vault, server, mayRotate: false)
        let access = try await tokens.credentials(service: nil)
        await #expect(throws: ProviderError.unauthorized) { try await tokens.renew(access) }
        #expect(await server.redeemed.isEmpty)
    }

    // MARK: Sign-out and sign-in during a refresh

    @Test func signOutDuringRefreshStaysSignedOut() async throws {
        let gate = AsyncResult<Void>()
        let server = TokenServer([.success(response("a1", refresh: "r1"))], gate: gate)
        let vault = MemoryVault(login("a0", refresh: "r0", expiresIn: 10))
        let tokens = manager(vault, server)
        let caller = Task { try await tokens.credentials(service: nil) }
        try await server.reached.value()
        try await tokens.signOut(intent: 1)
        gate.finish(.success(()))
        await #expect(throws: ProviderError.notLoggedIn) { try await caller.value }
        #expect(vault.stored == nil)
        #expect(tokens.hasUnsavedToken == false)
    }

    /// The old account's token expires later, which used to be what decided.
    @Test func newLoginDuringRefreshIsNotOverwritten() async throws {
        let gate = AsyncResult<Void>()
        let server = TokenServer([.success(response("old1", refresh: "old-r1", expiresIn: 90_000))], gate: gate)
        let vault = MemoryVault(login("old0", refresh: "old-r0", expiresIn: 10))
        let tokens = manager(vault, server)
        let caller = Task { try await tokens.credentials(service: nil) }
        try await server.reached.value()
        try await tokens.signIn(login("new0", refresh: "new-r0"), intent: 1)
        gate.finish(.success(()))
        await #expect(throws: ProviderError.notLoggedIn) { try await caller.value }
        #expect(vault.stored?.accessToken == "new0")
        #expect(try await tokens.credentials(service: nil).creds.accessToken == "new0")
    }

    @Test func loginReplacedByAnotherProcessWins() async throws {
        let gate = AsyncResult<Void>()
        let server = TokenServer([.success(response("a1", refresh: "r1"))], gate: gate)
        let vault = MemoryVault(login("a0", refresh: "r0", expiresIn: 10))
        let tokens = manager(vault, server)
        let caller = Task { try await tokens.credentials(service: nil).creds.accessToken }
        try await server.reached.value()
        vault.stored = login("other", refresh: "other-r")
        gate.finish(.success(()))
        #expect(try await caller.value == "other")
        #expect(vault.stored?.accessToken == "other")
    }

    @Test func loginDeletedByAnotherProcessIsNotRecreated() async throws {
        let gate = AsyncResult<Void>()
        let server = TokenServer([.success(response("a1", refresh: "r1"))], gate: gate)
        let vault = MemoryVault(login("a0", refresh: "r0", expiresIn: 10))
        let tokens = manager(vault, server)
        let caller = Task { try await tokens.credentials(service: nil) }
        try await server.reached.value()
        vault.stored = nil
        gate.finish(.success(()))
        await #expect(throws: ProviderError.notLoggedIn) { try await caller.value }
        #expect(vault.stored == nil)
    }

    @Test func rejectedRefreshAdoptsLoginStoredByAnotherProcess() async throws {
        let gate = AsyncResult<Void>()
        let server = TokenServer([.failure(.unauthorized)], gate: gate)
        let vault = MemoryVault(login("a0", refresh: "r0", expiresIn: 10))
        let tokens = manager(vault, server)
        let caller = Task { try await tokens.credentials(service: nil).creds.accessToken }
        try await server.reached.value()
        vault.stored = login("a1", refresh: "r1")
        gate.finish(.success(()))
        #expect(try await caller.value == "a1")
    }

    @Test func lateSignInCannotUndoNewerSignOut() async throws {
        let vault = MemoryVault(login("a0", refresh: "r0"))
        let tokens = manager(vault, TokenServer([]))
        try await tokens.signOut(intent: 2)
        await #expect(throws: ClaudeOwnLogin.LoginError.superseded) { try await tokens.signIn(login("late", refresh: "l"), intent: 1) }
        #expect(vault.stored == nil)
    }

    @Test func lateSignOutCannotUndoNewerSignIn() async throws {
        let vault = MemoryVault()
        let tokens = manager(vault, TokenServer([]))
        try await tokens.signIn(login("new", refresh: "n"), intent: 2)
        try await tokens.signOut(intent: 1)
        #expect(vault.stored?.accessToken == "new")
    }

    /// A refused write changes nothing, the order of clicks included: the same click can be tried again.
    @Test func failedSignInAndSignOutKeepTheLogin() async throws {
        let vault = MemoryVault(login("a0", refresh: "r0"))
        let tokens = manager(vault, TokenServer([]))
        vault.setRefusesWrites(true)
        await #expect(throws: ClaudeOwnLogin.LoginError.keychainSaveFailed) { try await tokens.signIn(login("new", refresh: "n"), intent: 1) }
        await #expect(throws: ClaudeOwnLogin.LoginError.keychainDeleteFailed) { try await tokens.signOut(intent: 2) }
        #expect(try await tokens.credentials(service: nil).creds.accessToken == "a0")
        vault.setRefusesWrites(false)
        try await tokens.signOut(intent: 1)
        #expect(vault.stored == nil)
    }

    // MARK: A rotated token the Keychain refuses

    @Test func failedSaveKeepsRotatedTokenAndRetries() async throws {
        let server = TokenServer([.success(response("a1", refresh: "r1"))])
        let vault = MemoryVault(login("a0", refresh: "r0", expiresIn: 10))
        let tokens = manager(vault, server)
        vault.setRefusesWrites(true)
        #expect(try await tokens.credentials(service: nil).creds.accessToken == "a1")
        #expect(tokens.hasUnsavedToken)
        // Still refused: the kept token serves, and the spent one is not redeemed again.
        #expect(try await tokens.credentials(service: nil).creds.accessToken == "a1")
        #expect(vault.stored?.refreshToken == "r0")
        vault.setRefusesWrites(false)
        #expect(try await tokens.credentials(service: nil).creds.accessToken == "a1")
        #expect(vault.stored?.refreshToken == "r1")
        #expect(tokens.hasUnsavedToken == false)
        #expect(await server.redeemed == ["r0"])
    }

    /// The app reads the flag at the end of every refresh: waiting for the actor here stopped all providers.
    @Test func unsavedFlagIsReadableWhileAKeychainReadBlocks() async throws {
        let vault = MemoryVault(login("a0", refresh: "r0", expiresIn: 10))
        let tokens = manager(vault, TokenServer([.success(response("a1", refresh: "r1"))]))
        vault.setRefusesWrites(true)
        _ = try await tokens.credentials(service: nil)
        vault.setRefusesWrites(false)
        let opened = AsyncResult<Void>(), answered = DispatchSemaphore(value: 0)
        vault.setDialog {
            opened.finish(.success(()))
            answered.wait()
        }
        let caller = Task { try await tokens.credentials(service: nil).creds.accessToken }
        try await opened.value()
        #expect(tokens.hasUnsavedToken)   // no `await`: isolated to the actor again, this would not compile
        answered.signal()
        #expect(try await caller.value == "a1")
        #expect(!tokens.hasUnsavedToken)
    }

    /// r0 on disk, r1 and r2 only in memory: the save must compare with r0.
    @Test func secondRotationWhileUnsavedComparesWithTheTokenOnDisk() async throws {
        let server = TokenServer([.success(response("a1", refresh: "r1", expiresIn: 10)), .success(response("a2", refresh: "r2"))])
        let vault = MemoryVault(login("a0", refresh: "r0", expiresIn: 10))
        let tokens = manager(vault, server)
        vault.setRefusesWrites(true)
        #expect(try await tokens.credentials(service: nil).creds.accessToken == "a1")
        #expect(try await tokens.credentials(service: nil).creds.accessToken == "a2")
        #expect(await server.redeemed == ["r0", "r1"])
        vault.setRefusesWrites(false)
        #expect(try await tokens.credentials(service: nil).creds.accessToken == "a2")
        #expect(vault.stored?.refreshToken == "r2")
    }

    @Test func lockedKeychainStillReturnsTheUnsavedToken() async throws {
        let server = TokenServer([.success(response("a1", refresh: "r1"))])
        let vault = MemoryVault(login("a0", refresh: "r0", expiresIn: 10))
        let tokens = manager(vault, server)
        vault.setRefusesWrites(true)
        _ = try await tokens.credentials(service: nil)
        vault.setLocked(true)
        #expect(try await tokens.credentials(service: nil).creds.accessToken == "a1")
    }

    /// An own login that cannot be read is an error, not a reason to borrow Claude Code's.
    @Test func lockedKeychainDoesNotFallBackToClaudeCode() async {
        let vault = MemoryVault(login("a0", refresh: "r0"))
        vault.setLocked(true)
        let tokens = manager(vault, TokenServer([])) { _, _ in login("claude-code", refresh: nil) }
        await #expect(throws: ProviderError.keychainDenied) { try await tokens.credentials(service: nil) }
    }
}

// MARK: - 401 handling

/// The usage API: accepts the tokens it is told to, 401 for any other. Records each usage request's token.
private actor UsageAPI {
    private(set) var requests: [String] = []
    private let accepts: Set<String>
    init(accepts: Set<String>) { self.accepts = accepts }

    func get(_ url: URL, _ headers: [String: String]) throws -> Data {
        guard url.path().hasSuffix("/usage") else { throw ProviderError.http(500) }   // the profile is best effort
        let token = (headers["Authorization"] ?? "").replacingOccurrences(of: "Bearer ", with: "")
        requests.append(token)
        guard accepts.contains(token) else { throw ProviderError.unauthorized }
        return Data(#"{"five_hour":{"utilization":42,"resets_at":null}}"#.utf8)
    }
}

/// Claude Code's item: a list of tokens, one per read of the source.
private final class ForeignSource: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String]
    private var forced = 0
    init(_ tokens: [String]) { self.tokens = tokens }
    var forcedReads: Int { lock.withLock { forced } }
    func load(_ service: String?, _ dropCopies: Bool) -> ClaudeCredentials {
        lock.withLock {
            if dropCopies {
                forced += 1
                if tokens.count > 1 { tokens.removeFirst() }
            }
            return login(tokens[0], refresh: nil)
        }
    }
}

@Suite struct ClaudeUsageFetcherAuthTests {
    private func fetcher(_ service: String? = nil, _ tokens: ClaudeTokenManager, _ api: UsageAPI) -> ClaudeUsageFetcher {
        ClaudeUsageFetcher(keychainService: service, tokens: tokens, get: { try await api.get($0, $1) })
    }

    @Test func ownLogin401RefreshesOnceAndRetries() async throws {
        let server = TokenServer([.success(response("a1", refresh: "r1"))])
        let api = UsageAPI(accepts: ["a1"])
        let vault = MemoryVault(login("a0", refresh: "r0"))
        let snapshot = try await fetcher(nil, manager(vault, server), api).fetch()
        #expect(snapshot.windows.first?.usedPercent == 42)
        #expect(await api.requests == ["a0", "a1"])
        #expect(await server.redeemed == ["r0"])
        #expect(vault.stored?.refreshToken == "r1")
    }

    @Test func second401AfterForcedRefreshStops() async throws {
        let server = TokenServer([.success(response("a1", refresh: "r1")), .success(response("a2", refresh: "r2"))])
        let api = UsageAPI(accepts: [])
        let claude = fetcher(nil, manager(MemoryVault(login("a0", refresh: "r0")), server), api)
        await #expect(throws: ProviderError.unauthorized) { try await claude.fetch() }
        #expect(await api.requests == ["a0", "a1"])
        // The next scheduled read does not burn another refresh on a login the API keeps rejecting.
        await #expect(throws: ProviderError.unauthorized) { try await claude.fetch() }
        #expect(await api.requests == ["a0", "a1", "a1"])
        #expect(await server.redeemed == ["r0"])
    }

    @Test func extraProfile401DropsCacheAndReadsSourceOnce() async throws {
        let server = TokenServer([.success(response("minted", refresh: "x"))])
        let api = UsageAPI(accepts: ["rotated"])
        let source = ForeignSource(["stale", "rotated"])
        let tokens = manager(MemoryVault(login("own", refresh: "r0")), server) { source.load($0, $1) }
        let snapshot = try await fetcher("extra", tokens, api).fetch()
        #expect(snapshot.windows.first?.usedPercent == 42)
        #expect(await api.requests == ["stale", "rotated"])
        #expect(source.forcedReads == 1)
        #expect(await server.redeemed.isEmpty)
    }

    @Test func extraProfile401WithSameTokenDoesNotRetryRequest() async throws {
        let server = TokenServer([])
        let api = UsageAPI(accepts: [])
        let source = ForeignSource(["stale"])
        let tokens = manager(MemoryVault(), server) { source.load($0, $1) }
        await #expect(throws: ProviderError.unauthorized) { try await fetcher("extra", tokens, api).fetch() }
        #expect(await api.requests == ["stale"])
        #expect(await server.redeemed.isEmpty)
    }

    @Test func expiredExtraProfileIsNeverRefreshed() async throws {
        let server = TokenServer([.success(response("minted", refresh: "x"))])
        let api = UsageAPI(accepts: ["minted"])
        let tokens = manager(MemoryVault(), server) { _, _ in login("expired", refresh: "cc", expiresIn: -60) }
        await #expect(throws: ProviderError.tokenExpired) { try await fetcher("extra", tokens, api).fetch() }
        #expect(await api.requests.isEmpty)
        #expect(await server.redeemed.isEmpty)
    }

    /// Signed out while the request ran: the retry must not quietly read Claude Code's login instead.
    @Test func ownLoginRemovedMidFetchDoesNotUseClaudeCode() async throws {
        let source = ForeignSource(["claude-code"])
        let tokens = manager(MemoryVault(login("a0", refresh: "r0")), TokenServer([])) { source.load($0, $1) }
        let api = UsageAPI(accepts: ["claude-code"])
        let claude = ClaudeUsageFetcher(keychainService: nil, tokens: tokens) { url, headers in
            if url.path().hasSuffix("/usage") { try await tokens.signOut(intent: 1) }
            return try await api.get(url, headers)
        }
        await #expect(throws: ProviderError.notLoggedIn) { try await claude.fetch() }
        #expect(await api.requests == ["a0"])
    }
}
