import Foundation

/// Result of one refresh for one provider.
public enum ProviderState: Sendable, Hashable {
    case fresh(UsageSnapshot)
    case failed(ProviderError, last: UsageSnapshot?)
    case unavailable

    public var snapshot: UsageSnapshot? {
        switch self {
        case .fresh(let s): s
        case .failed(_, let last): last
        case .unavailable: nil
        }
    }
}

/// Runs every configured fetcher concurrently and keeps the last good snapshot when a refresh fails.
/// Results are keyed by instance id (`claude`, `claude:<suffix>`, `codex`, `cursor`).
public actor UsageService {
    public enum ClaudeSource: String, Sendable, CaseIterable { case automatic, claudeCode, web }

    /// Claude Code logins first; the claude.ai web session covers people without Claude Code (and, in automatic
    /// mode, organizations the Claude Code logins do not cover). `rotatesOwnLogin`: see `ClaudeUsageFetcher.init`.
    public static func defaultFetchers(extraClaudeServices: [String] = [], claudeSource: ClaudeSource = .automatic,
                                       coveredOrganizations: Set<String> = [], rotatesOwnLogin: Bool = true) -> [any UsageFetcher] {
        var claude: [any UsageFetcher] = []
        let oauth = ClaudeUsageFetcher(rotatesOwnLogin: rotatesOwnLogin)
        switch claudeSource {
        case .claudeCode:
            claude = [oauth] + extraClaudeServices.map { ClaudeUsageFetcher(keychainService: $0) }
        case .web:
            claude = [ClaudeWebUsageFetcher()]
        case .automatic:
            if oauth.isAvailable() {
                claude = [oauth] + extraClaudeServices.map { ClaudeUsageFetcher(keychainService: $0) }
                if ClaudeWebSession.isAvailable() { claude.append(ClaudeWebUsageFetcher(excludedOrganizationNames: coveredOrganizations)) }
            } else {
                claude = [ClaudeWebUsageFetcher()]
            }
        }
        return claude + [CodexUsageFetcher(), CursorUsageFetcher(), AntigravityUsageFetcher()]
    }

    private var fetchers: [any UsageFetcher]
    private var pending: [String: Task<[UsageSnapshot]?, Error>] = [:]
    private var last: [String: UsageSnapshot] = [:]
    private var lastByFetcher: [String: [UsageSnapshot]] = [:]
    private var lastSuccessAt: [String: Date] = [:]
    /// Bumped when a provider's login changes; work started under an older value belongs to the old account.
    private var epochs: [ProviderID: Int] = [:]

    public init(fetchers: [any UsageFetcher] = UsageService.defaultFetchers()) {
        self.fetchers = fetchers
    }

    /// `invalidating`: providers whose account just changed (a new sign-in, a sign-out). Their cached
    /// snapshots, throttle floor and still-running fetches belong to the previous login, so none of it may be
    /// handed out as the new one's — including results of a refresh that is in flight right now.
    public func setFetchers(_ fetchers: [any UsageFetcher], invalidating: Set<ProviderID> = []) {
        self.fetchers = fetchers
        guard !invalidating.isEmpty else { return }
        func affected(_ id: String) -> Bool { invalidating.contains { LoginGenerations.instance(id, of: $0) } }
        for provider in invalidating { epochs[provider, default: 0] += 1 }
        for id in pending.keys where affected(id) { pending[id] = nil }
        last = last.filter { !affected($0.key) }
        lastByFetcher = lastByFetcher.filter { !affected($0.key) }
        lastSuccessAt = lastSuccessAt.filter { !affected($0.key) }
    }

    public func refresh(enabled: Set<ProviderID> = Set(ProviderID.allCases), timeout: Double = 45,
                        onResult: @escaping @Sendable (String, ProviderState) async -> Void = { _, _ in }) async -> [String: ProviderState] {
        await withTaskGroup(of: (String, ProviderID, Int, [(String, ProviderState)]).self) { group in
            for fetcher in fetchers where enabled.contains(fetcher.provider) {
                let id = fetcher.instanceID
                let epoch = epochs[fetcher.provider, default: 0]
                let provider = fetcher.provider
                // Too soon for this provider: hand back the last good snapshots without touching the network.
                // A replay, not a measurement: each keeps the `fetchedAt` of its acquisition, so consumers that
                // record or date it (`UsageHistory.recordMeasurement`, sync status) see nothing new.
                if let floor = MeasurementPolicy.minimumInterval[fetcher.provider], let at = lastSuccessAt[id],
                   let cached = lastByFetcher[id], !cached.isEmpty, Date.now.timeIntervalSince(at) < floor {
                    group.addTask { (id, provider, epoch, cached.map { ($0.instanceID, .fresh($0)) }) }
                    continue
                }
                // Reuse a still-blocked system call rather than accumulate Keychain readers on each retry.
                let work: Task<[UsageSnapshot]?, Error>
                if let existing = pending[id] { work = existing }
                else {
                    // Task.detached starts a task with no parent, so it does not inherit this call's
                    // ProviderInteractionContext — read it here, on the caller's task, and re-establish it
                    // inside the detached task explicitly (plain closure capture survives detachment fine).
                    // `isAvailable()` touches the Keychain too, so it belongs inside the re-established scope.
                    let userInitiated = ProviderInteractionContext.userInitiated
                    work = Task.detached {
                        try await ProviderInteractionContext.$userInitiated.withValue(userInitiated) {
                            guard fetcher.isAvailable() else { return nil }
                            try Task.checkCancellation()
                            return try await fetcher.fetchAll()
                        }
                    }
                    pending[id] = work
                    Task {
                        _ = await work.result
                        // Only clear our own entry: an invalidation may already have put a new fetch here.
                        if epochs[provider, default: 0] == epoch { pending[id] = nil }
                    }
                }
                let previous = lastByFetcher[id] ?? []
                let lastSnapshots = last
                group.addTask {
                    (id, provider, epoch, await Self.wait(for: work, id: id, previous: previous, last: lastSnapshots, timeout: timeout))
                }
            }
            var result: [String: ProviderState] = [:]
            // Login epoch each result entry was taken under, re-checked once every fetcher has answered.
            var resultEpochs: [String: (provider: ProviderID, epoch: Int)] = [:]
            for await (fetcherID, provider, epoch, states) in group {
                // The login changed while this fetch ran: its answer is about the previous account.
                guard epoch == epochs[provider, default: 0] else { continue }
                var freshOnes: [UsageSnapshot] = []
                var invalidated = false
                for (id, state) in states {
                    // Re-checked around every suspension: a sign-in can invalidate this provider while `onResult`
                    // waits, and nothing of the old account may refill the cache, throttle floor or result after it.
                    guard epoch == epochs[provider, default: 0] else { invalidated = true; break }
                    await onResult(id, state)
                    guard epoch == epochs[provider, default: 0] else { invalidated = true; break }
                    result[id] = state
                    resultEpochs[id] = (provider, epoch)
                    if case .fresh(let s) = state { freshOnes.append(s); last[id] = s }
                }
                if invalidated {
                    for (id, _) in states { result[id] = nil }
                    continue
                }
                if !freshOnes.isEmpty {
                    lastByFetcher[fetcherID] = freshOnes
                    if lastSuccessAt[fetcherID] == nil || freshOnes.contains(where: { $0.fetchedAt > (lastSuccessAt[fetcherID] ?? .distantPast) }) {
                        lastSuccessAt[fetcherID] = freshOnes.map(\.fetchedAt).max()
                    }
                }
            }
            // A sign-in may have invalidated a provider while later fetchers were still awaited: an entry stored
            // before that belongs to the previous account and must not be returned (its caches were already cleared).
            result = result.filter { entry in resultEpochs[entry.key].map { epochs[$0.provider, default: 0] == $0.epoch } ?? true }
            // Automatic mode: an organization already served by a Claude Code login is not shown twice via the web.
            let covered = Set(result.filter { $0.key == "claude" || $0.key.hasPrefix("claude:") }.compactMap { $0.value.snapshot?.organization })
            for (key, state) in result where key.hasPrefix("claude-web:") {
                if let org = state.snapshot?.organization, covered.contains(org) { result[key] = nil; last[key] = nil }
            }
            return result
        }
    }

    private static func wait(for work: Task<[UsageSnapshot]?, Error>, id: String, previous: [UsageSnapshot],
                             last lastSnapshots: [String: UsageSnapshot], timeout: Double) async -> [(String, ProviderState)] {
        // A timed-out waiter stops waiting; the shared fetch keeps running so the next refresh can
        // pick up its result (a Keychain prompt answered late must not be thrown away).
        func failed(_ error: ProviderError) -> [(String, ProviderState)] {
            let ids = previous.isEmpty ? [id] : previous.map(\.instanceID)
            return ids.map { ($0, .failed(error, last: lastSnapshots[$0])) }
        }
        do {
            guard let snapshots = try await withTimeout(seconds: timeout, { try await work.value }) else { return [(id, .unavailable)] }
            return snapshots.map { ($0.instanceID, .fresh($0)) }
        } catch is TimeoutError {
            return failed(.network("Timed out after \(Int(timeout)) s"))
        } catch let error as ProviderError {
            return failed(error)
        } catch {
            return failed(.network(error.localizedDescription))
        }
    }
}

/// The app's own count of login changes per provider, read and bumped on one actor (the Mac's MainActor). A result
/// delivered through `UsageService.refresh`'s `onResult` hops to that actor and may arrive after a sign-in there
/// already cleared the old account's rows; the service re-checks its epoch only once `onResult` returns, too late
/// for what the app wrote meanwhile. Take a copy before the refresh and keep a result only if `accepts` says so.
public struct LoginGenerations: Sendable, Equatable {
    private var values: [ProviderID: Int] = [:]
    public init() {}

    /// A provider's account changed (a sign-in, a sign-out): results started before now are about the old one.
    public mutating func invalidate(_ providers: Set<ProviderID>) {
        for provider in providers { values[provider, default: 0] += 1 }
    }

    /// Whether a result for instance `id`, from a refresh that started at `start`, is still about the current login.
    public func accepts(_ id: String, since start: LoginGenerations) -> Bool {
        values.allSatisfy { provider, value in !Self.instance(id, of: provider) || start.values[provider, default: 0] == value }
    }

    /// Instance ids of a provider: `claude`, `claude:<service>`, `claude-web:<org>`.
    static func instance(_ id: String, of provider: ProviderID) -> Bool {
        id == provider.rawValue || id.hasPrefix(provider.rawValue + ":") || id.hasPrefix(provider.rawValue + "-")
    }
}
