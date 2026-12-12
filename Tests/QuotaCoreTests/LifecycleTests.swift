import Foundation
import Testing
@testable import QuotaCore

@Test func timeoutDoesNotWaitForUncooperativeCallback() async {
    let callback = AsyncResult<Int>()
    let start = ContinuousClock.now
    do {
        _ = try await withTimeout(seconds: 0.04) { try await callback.value() }
        Issue.record("Expected timeout")
    } catch { #expect(error is TimeoutError) }
    #expect(start.duration(to: .now) < .seconds(1))
    callback.finish(.success(1)) // A late callback must neither crash nor replace the timeout.
}

@Test func cancellationBeforeCallbackRegistration() async {
    let callback = AsyncResult<Int>()
    callback.finish(.failure(CancellationError()))
    do { _ = try await callback.value(); Issue.record("Expected cancellation") }
    catch { #expect(error is CancellationError) }
    callback.finish(.success(2))
}

private struct FakeFetcher: UsageFetcher {
    let provider: ProviderID
    let body: @Sendable () async throws -> UsageSnapshot
    func fetchRaw() async throws -> Data { Data() }
    func isAvailable() -> Bool { true }
    func fetch() async throws -> UsageSnapshot { try await body() }
}

@Test func fastProviderArrivesBeforeBlockedProvider() async {
    let blocked = AsyncResult<UsageSnapshot>()
    let arrived = AsyncResult<Void>()
    let service = UsageService(fetchers: [
        FakeFetcher(provider: .codex) { try await blocked.value() },
        FakeFetcher(provider: .claude) { UsageSnapshot(provider: .claude, account: nil, plan: nil, windows: []) }
    ])
    let refresh = Task {
        await service.refresh(timeout: 0.2) { id, state in
            if id == "claude", case .fresh = state { arrived.finish(.success(())) }
        }
    }
    do { try await withTimeout(seconds: 0.1) { try await arrived.value() } }
    catch { Issue.record("Fast provider was held behind slow provider") }
    let result = await refresh.value
    if case .failed = result["codex"] {} else { Issue.record("Expected timeout state") }
    blocked.finish(.failure(CancellationError()))
}

@Test @MainActor func removalCannotOvertakeSuspendedPublish() async {
    let queue = SerialOperationQueue()
    let accountCheck = AsyncResult<Void>()
    let events = EventLog()
    let publish = queue.enqueue {
        try? await accountCheck.value()
        await events.append("publish")
    }
    let remove = queue.enqueue { await events.append("remove") }
    accountCheck.finish(.success(()))
    await publish.value
    await remove.value
    #expect(await events.values == ["publish", "remove"])
}

private actor EventLog {
    var values: [String] = []
    func append(_ value: String) { values.append(value) }
}

#if os(macOS)
@Test(arguments: [false, true]) func helperWithNoResponseAndFullStderrIsKilled(cancel: Bool) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let helper = dir.appendingPathComponent("helper")
    let pidFile = dir.appendingPathComponent("pid")
    // Shell builtins only: no grandchildren to leak. Ignore TERM and continuously fill stderr.
    try "#!/bin/sh\necho $$ > '\(pidFile.path)'\ntrap '' TERM\nwhile :; do echo 'stderr noise stderr noise stderr noise' >&2; done\n".write(to: helper, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)
    let start = ContinuousClock.now
    let task = Task { try await CodexCLI.readRateLimits(binary: helper, timeout: 1) }
    if cancel {
        // Wait for a confirmed launch, then cancel the caller rather than the internal deadline.
        for _ in 0..<100 where !FileManager.default.fileExists(atPath: pidFile.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
    }
    do { _ = try await task.value; Issue.record("Expected cancellation or timeout") }
    catch { #expect(cancel ? error is CancellationError : error is TimeoutError) }
    #expect(start.duration(to: .now) < .seconds(4))
    let pid = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
    #expect(kill(pid, 0) == -1)
    #expect(errno == ESRCH)
}
#endif

private actor ChangingSchemaFetcher: UsageFetcher {
    nonisolated let provider: ProviderID = .codex
    private var requests = 0
    nonisolated func isAvailable() -> Bool { true }
    func fetchRaw() async throws -> Data { Data() }
    func fetch() async throws -> UsageSnapshot {
        requests += 1
        if requests == 1 {
            return UsageSnapshot(provider: .codex, account: nil, plan: nil,
                                 windows: [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 42, resetsAt: nil)])
        }
        let empty = try JSONDecoder().decode(CodexUsageResponse.self, from: Data("{}".utf8))
        return try CodexUsageFetcher.snapshot(from: empty, account: nil, fallbackPlan: nil).validated()
    }
}

@Test func unusableResponseKeepsLastGoodSnapshot() async {
    let service = UsageService(fetchers: [ChangingSchemaFetcher()])
    let first = await service.refresh()
    #expect(first["codex"]?.snapshot?.worstWindow?.usedPercent == 42)
    let second = await service.refresh()
    if case .failed(.decoding, let last) = second["codex"] {
        #expect(last?.worstWindow?.usedPercent == 42)
    } else { Issue.record("Unrecognized schema must preserve the previous snapshot as failed") }
}

// MARK: - A3 · replay versus acquisition

private func measured(_ provider: ProviderID, account: String? = nil, percent: Double = 10) -> UsageSnapshot {
    UsageSnapshot(provider: provider, account: account, plan: nil,
                  windows: [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: percent, resetsAt: nil)])
}

/// A Claude refresh inside the 5-minute floor hands back the cached snapshot as `.fresh`, but with its original
/// `fetchedAt`: a replay. History takes it once, so a cache hit never manufactures a sample at refresh time.
@Test func cachedClaudeIsAReplayNotAMeasurement() async throws {
    let fetches = EventLog()
    let service = UsageService(fetchers: [FakeFetcher(provider: .claude) { await fetches.append("fetch"); return measured(.claude) }])
    let firstResult = await service.refresh()
    let first = try #require(firstResult["claude"]?.snapshot)
    let second = await service.refresh()["claude"]
    guard case .fresh(let replay) = second else { Issue.record("Cached Claude must still read as a good result"); return }
    #expect(await fetches.values == ["fetch"])
    #expect(replay.fetchedAt == first.fetchedAt)
    var history = UsageHistory()
    let acceptedFirst = history.recordMeasurement(first)
    let acceptedReplay = history.recordMeasurement(replay)
    #expect(acceptedFirst)
    #expect(!acceptedReplay)
    #expect(history.samples(instanceID: "claude", windowID: "session").map(\.at) == [first.fetchedAt])
}

/// Refresh race: two refreshes overlapping one slow fetch share it, so both report the same single measurement.
/// Deterministic without sleeps: A's fetch reports when it started and then waits on a gate; B also reads a probe
/// fetcher listed after Codex, whose start proves B already took Codex's in-flight fetch in the same actor turn.
@Test func overlappingRefreshesShareOneMeasurement() async throws {
    let gate = AsyncResult<Void>()
    let started = AsyncResult<Void>()
    let bTookCodex = AsyncResult<Void>()
    let fetches = EventLog()
    let service = UsageService(fetchers: [
        FakeFetcher(provider: .codex) {
            await fetches.append("fetch")
            started.finish(.success(()))
            try await gate.value()
            return measured(.codex)
        },
        FakeFetcher(provider: .cursor) {
            bTookCodex.finish(.success(()))
            return measured(.cursor)
        },
    ])
    let a = Task { await service.refresh(enabled: [.codex], timeout: 5) }
    try await started.value()
    let b = Task { await service.refresh(enabled: [.codex, .cursor], timeout: 5) }
    try await bTookCodex.value()
    gate.finish(.success(()))
    let resultA = await a.value
    let resultB = await b.value
    let one = try #require(resultA["codex"]?.snapshot)
    let two = try #require(resultB["codex"]?.snapshot)
    #expect(await fetches.values == ["fetch"])
    #expect(one.fetchedAt == two.fetchedAt)
    var history = UsageHistory()
    let acceptedOne = history.recordMeasurement(one)
    let acceptedTwo = history.recordMeasurement(two)
    #expect(acceptedOne)
    #expect(!acceptedTwo)
    // An older measurement arriving late is a replay too.
    var older = one
    older.fetchedAt = one.fetchedAt.addingTimeInterval(-60)
    let acceptedOlder = history.recordMeasurement(older)
    #expect(!acceptedOlder)
}

/// A new login is not served the old account's cached result, even inside the polling floor.
@Test func newLoginIsNotServedTheCachedOldAccount() async throws {
    let service = UsageService(fetchers: [FakeFetcher(provider: .claude) { measured(.claude, account: "old") }])
    #expect(await service.refresh()["claude"]?.snapshot?.account == "old")
    await service.setFetchers([FakeFetcher(provider: .claude) { measured(.claude, account: "new") }], invalidating: [.claude])
    #expect(await service.refresh()["claude"]?.snapshot?.account == "new")
}

/// A failed read keeps the recent snapshot for display but it is stale at once, and it is not a new measurement.
@Test func failedRecentSnapshotIsStaleAndNotRemeasured() async throws {
    let service = UsageService(fetchers: [ChangingSchemaFetcher()])
    let firstResult = await service.refresh()
    let secondResult = await service.refresh()
    let good = try #require(firstResult["codex"]?.snapshot)
    let failed = try #require(secondResult["codex"])
    guard case .failed(_, let last?) = failed else { Issue.record("Expected a failure that keeps the last snapshot"); return }
    #expect(last.fetchedAt == good.fetchedAt)
    let status = ProviderSyncStatus(instanceID: "codex", provider: .codex, state: failed, lastAttemptAt: .now, refreshInterval: 120)
    #expect(status.freshness(now: good.fetchedAt.addingTimeInterval(1)) == .stale)
    #expect(status.staleAt == good.fetchedAt.addingTimeInterval(900))
    var history = UsageHistory()
    let acceptedGood = history.recordMeasurement(good)
    let acceptedLast = history.recordMeasurement(last)
    #expect(acceptedGood)
    #expect(!acceptedLast)
}

/// A sign-in that invalidates Claude while the service waits in `onResult` (actor reentrancy): the old account's
/// answer is dropped from the result and does not refill the cache, so the next refresh inside the 5-minute floor
/// fetches the new login instead of replaying the old one.
@Test func invalidationDuringOnResultDoesNotRefillTheCache() async throws {
    let newFetches = EventLog()
    let service = UsageService(fetchers: [FakeFetcher(provider: .claude) { measured(.claude, account: "old") }])
    let newLogin = FakeFetcher(provider: .claude) { await newFetches.append("fetch"); return measured(.claude, account: "new") }
    let stale = await service.refresh { _, state in
        if state.snapshot?.account == "old" { await service.setFetchers([newLogin], invalidating: [.claude]) }
    }
    #expect(stale["claude"] == nil)
    let fresh = await service.refresh()
    #expect(fresh["claude"]?.snapshot?.account == "new")
    #expect(await newFetches.values == ["fetch"])
}

/// Claude answers first and is stored; while the refresh still waits for a slow Codex, Claude's login changes.
/// The old account's entry must not be returned (the Mac would otherwise record it into the new login's history).
/// Deterministic without sleeps: Codex is released only once Claude's `onResult` ran, and the sign-in happens in
/// Codex's own `onResult`. Results are handled one after another, so by then Claude's entry is stored and only the
/// final epoch check can drop it (Codex's login did not change, so it stays).
@Test func resultInvalidatedWhileWaitingForSiblingsIsDropped() async throws {
    let slow = AsyncResult<Void>()
    let service = UsageService(fetchers: [
        FakeFetcher(provider: .claude) { measured(.claude, account: "old") },
        FakeFetcher(provider: .codex) { try await slow.value(); return measured(.codex) },
    ])
    let result = await service.refresh(timeout: 5) { id, _ in
        if id == "claude" { slow.finish(.success(())) }
        if id == "codex" {
            await service.setFetchers([FakeFetcher(provider: .claude) { measured(.claude, account: "new") },
                                       FakeFetcher(provider: .codex) { measured(.codex) }], invalidating: [.claude])
        }
    }
    #expect(result["claude"] == nil)
    #expect(result["codex"]?.snapshot != nil)
}

/// Codex primary and secondary windows without a length both map to id "session". A replay of that payload (here
/// read back from disk, so it looks up to 1 s newer) must be recognised by the whole reading in order; comparing
/// each window with the key's last sample (20%) let the 10% window pass, re-recorded both and reset the series.
@Test func replayWithDuplicateWindowIDsIsRecognised() throws {
    let json = #"{"rate_limit":{"primary_window":{"used_percent":10,"reset_at":1788806972},"secondary_window":{"used_percent":20,"reset_at":1788807972}}}"#
    var snapshot = CodexUsageFetcher.snapshot(from: try JSONDecoder().decode(CodexUsageResponse.self, from: Data(json.utf8)),
                                              account: nil, fallbackPlan: nil)
    #expect(snapshot.windows.map(\.id) == ["session", "session"])
    snapshot.fetchedAt = Date(timeIntervalSince1970: 1_788_800_000.4)
    var history = UsageHistory()
    let accepted = history.recordMeasurement(snapshot)
    #expect(accepted)
    let before = history.samples(instanceID: "codex", windowID: "session#reset1of2")

    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
    defer { try? FileManager.default.removeItem(at: url) }
    try history.save(to: url)
    var loaded = UsageHistory.load(from: url)
    let replayed = loaded.recordMeasurement(snapshot)
    #expect(!replayed)
    #expect(before.map(\.percent) == [10])
    #expect(loaded.samples(instanceID: "codex", windowID: "session#reset1of2").map(\.percent) == before.map(\.percent))

    // In memory too, and a genuinely new reading in the same second is still taken.
    let again = history.recordMeasurement(snapshot)
    #expect(!again)
    var changed = snapshot
    changed.windows[1].usedPercent = 21
    let taken = history.recordMeasurement(changed)
    #expect(taken)
}

/// The Mac's path: a sign-in on the app's actor while `onResult` for the old Claude account is on its way there.
/// The app checks the login generation taken before the refresh, both in the callback and on the returned result,
/// so the old account is neither written nor published, even before the service's own invalidation lands.
@Test func loginChangeBeforeOnResultIsDeliveredDropsTheOldAccount() async throws {
    @MainActor final class App {
        var logins = LoginGenerations()
        var states: [String: ProviderState] = [:]
    }
    let app = await App()
    let service = UsageService(fetchers: [
        FakeFetcher(provider: .claude) { measured(.claude, account: "old") },
        FakeFetcher(provider: .codex) { measured(.codex) },
    ])
    let started = await app.logins
    let result = await service.refresh(timeout: 5) { id, state in
        await MainActor.run {
            // The sign-in lands first; the service has not been told yet.
            if id == "claude" { app.logins.invalidate([.claude]) }
            if app.logins.accepts(id, since: started) { app.states[id] = state }
        }
    }
    let kept = await MainActor.run { result.filter { app.logins.accepts($0.key, since: started) } }
    #expect(result["claude"] != nil)                 // the service could not know
    #expect(kept["claude"] == nil)
    #expect(kept["codex"] != nil)
    let states = await app.states
    #expect(states["claude"] == nil)
    #expect(states["codex"] != nil)
    // Every instance id of the provider is covered; other providers are not.
    var logins = LoginGenerations()
    let before = logins
    logins.invalidate([.claude])
    #expect(["claude", "claude:work", "claude-web:org"].allSatisfy { !logins.accepts($0, since: before) })
    #expect(logins.accepts("codex", since: before))
    #expect(logins.accepts("claude", since: logins))
}
