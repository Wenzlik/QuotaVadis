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
                                       rotatesOwnLogin: Bool = true) -> [any UsageFetcher] {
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
                if ClaudeWebSession.isAvailable() { claude.append(ClaudeWebUsageFetcher()) }
            } else {
                claude = [ClaudeWebUsageFetcher()]
            }
        }
        return claude + [CodexUsageFetcher(), CursorUsageFetcher(), AntigravityUsageFetcher()]
    }

    private var fetchers: [any UsageFetcher]
    private var pending: [String: Task<[InstanceResult]?, Error>] = [:]
    private var last: [String: UsageSnapshot] = [:]
    /// The last fetch of each fetcher that brought anything new, failed instances included, so a replay keeps their rows.
    private var lastByFetcher: [String: [(id: String, state: ProviderState)]] = [:]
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
                    group.addTask { (id, provider, epoch, cached.map { ($0.id, $0.state) }) }
                    continue
                }
                // Reuse a still-blocked system call rather than accumulate Keychain readers on each retry.
                let work: Task<[InstanceResult]?, Error>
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
                            return try await fetcher.fetchEach()
                        }
                    }
                    pending[id] = work
                    Task {
                        _ = await work.result
                        // Only clear our own entry: an invalidation may already have put a new fetch here.
                        if epochs[provider, default: 0] == epoch { pending[id] = nil }
                    }
                }
                let previous = (lastByFetcher[id] ?? []).map { $0.id }   // no key paths into tuples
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
                    lastByFetcher[fetcherID] = states.map { (id: $0.0, state: $0.1) }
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
            // Its snapshot stays in `last`: should the next web fetch fail, the failed row is still known to be covered
            // and does not come back as a nameless one.
            for (key, state) in result where key.hasPrefix("claude-web:") {
                if let org = state.snapshot?.organization, covered.contains(org) { result[key] = nil }
            }
            return result
        }
    }

    /// `previous`: instance ids of the fetcher's last good fetch, all marked failed when the whole fetch fails.
    private static func wait(for work: Task<[InstanceResult]?, Error>, id: String, previous: [String],
                             last lastSnapshots: [String: UsageSnapshot], timeout: Double) async -> [(String, ProviderState)] {
        // A timed-out waiter stops waiting; the shared fetch keeps running so the next refresh can
        // pick up its result (a Keychain prompt answered late must not be thrown away).
        func failed(_ error: ProviderError) -> [(String, ProviderState)] {
            let ids = previous.isEmpty ? [id] : previous
            return ids.map { ($0, .failed(error, last: lastSnapshots[$0])) }
        }
        do {
            guard let results = try await withTimeout(seconds: timeout, { try await work.value }) else { return [(id, .unavailable)] }
            return results.compactMap { instance -> (String, ProviderState)? in
                switch instance.result {
                case .success(let snapshot): return (instance.instanceID, .fresh(snapshot))
                case .failure(let error):
                    // Never read successfully: left out, or an organization without access would show an error for good.
                    guard let last = lastSnapshots[instance.instanceID] else { return nil }
                    return (instance.instanceID, .failed(error, last: last))
                }
            }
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
