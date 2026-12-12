import Foundation
import Testing
@testable import QuotaCore

@Test func failedSnapshotKeepsAgeAcrossSyncAndLegacyDecode() throws {
    let now = Date(timeIntervalSince1970: 1_788_800_000)
    let old = now.addingTimeInterval(-86400)
    let snapshot = UsageSnapshot(provider: .claude, account: nil, plan: nil, windows: [], fetchedAt: old)
    let status = ProviderSyncStatus(instanceID: "claude", provider: .claude,
                                    state: .failed(.unauthorized, last: snapshot), lastAttemptAt: now)
    let payload = DevicePayload(deviceID: "test", deviceName: "Mac", snapshots: [snapshot], costs: [], providerStatuses: [status], updatedAt: now)
    let decoded = try DevicePayload.decode(payload.encoded())
    #expect(decoded.status(for: snapshot).lastSuccessAt == old)
    #expect(decoded.status(for: snapshot).lastAttemptAt == now)
    #expect(decoded.status(for: snapshot).errorCode == .loginRequired)
    #expect(decoded.status(for: snapshot).freshness(now: now) == .stale)
    var legacy = payload
    legacy.providerStatuses = nil
    let legacyDecoded = try DevicePayload.decode(legacy.encoded())
    #expect(legacyDecoded.status(for: snapshot).freshness(now: now) == .stale)
    #expect(legacyDecoded.updatedAt == now)
}

@Test func freshMeasurementAgesWithoutAnotherPublish() {
    let now = Date()
    let snapshot = UsageSnapshot(provider: .codex, account: nil, plan: nil, windows: [], fetchedAt: now)
    let status = ProviderSyncStatus(instanceID: "codex", provider: .codex, state: .fresh(snapshot), lastAttemptAt: now)
    #expect(status.freshness(now: now) == .fresh)
    #expect(status.freshness(now: now.addingTimeInterval(901)) == .stale)
}

@Test func confirmedEmptyDevicesClearWidgetFile() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let payload = DevicePayload(deviceID: "last-mac", deviceName: "Mac", snapshots: [], costs: [])
    try payload.encoded().write(to: url)
    try SharedStore.clear(at: url)
    #expect(!FileManager.default.fileExists(atPath: url.path))
    try SharedStore.clear(at: url) // Idempotent removal.
}

// MARK: - A3 · one deadline per measurement

private let measuredAt = Date(timeIntervalSince1970: 1_788_800_000)

private func status(_ state: ProviderState, interval: TimeInterval?) -> ProviderSyncStatus {
    ProviderSyncStatus(instanceID: state.snapshot?.instanceID ?? "codex", provider: state.snapshot?.provider ?? .codex,
                       state: state, lastAttemptAt: measuredAt, refreshInterval: interval)
}

private func snapshot(_ provider: ProviderID = .codex, at date: Date = measuredAt) -> UsageSnapshot {
    UsageSnapshot(provider: provider, account: nil, plan: nil,
                  windows: [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 40, resetsAt: date.addingTimeInterval(7_200))],
                  fetchedAt: date, deviceName: "Mac")
}

@Test func providerFloorRaisesTheEffectiveInterval() {
    #expect(MeasurementPolicy.effectiveInterval(scheduled: 120, provider: .claude) == 300)
    #expect(MeasurementPolicy.effectiveInterval(scheduled: 120, provider: .codex) == 120)
    #expect(MeasurementPolicy.effectiveInterval(scheduled: 1_800, provider: .claude) == 1_800)
    #expect(MeasurementPolicy.staleAt(measuredAt: measuredAt, interval: 300) == measuredAt.addingTimeInterval(900))
}

/// The adaptive table is unchanged (2 and 30 min); what changes is that the deadline follows the delay actually
/// scheduled after the measurement, instead of 15 min for status and 61 min for forecasts.
@Test func adaptiveTwoAndThirtyMinuteDeadlines() {
    let now = measuredAt
    let busy = AdaptiveRefreshPolicy.next(.init(now: now, lastPanelOpen: now.addingTimeInterval(-60)))
    let idle = AdaptiveRefreshPolicy.next(.init(now: now))
    #expect(busy.delay == 120 && busy.reason == .recentInteraction)
    #expect(idle.delay == 1_800 && idle.reason == .longIdle)
    #expect(MeasurementPolicy.staleAt(measuredAt: now, interval: 120) == now.addingTimeInterval(900))
    #expect(MeasurementPolicy.staleAt(measuredAt: now, interval: 1_800) == now.addingTimeInterval(3_660))

    let fresh = ProviderState.fresh(snapshot())
    let thirty = status(fresh, interval: 1_800)
    #expect(thirty.freshness(now: now.addingTimeInterval(20 * 60)) == .fresh)       // 20 min into a 30-min wait
    #expect(thirty.freshness(now: now.addingTimeInterval(3_661)) == .stale)
    // What an older Mac sends for adaptive refresh (0): the 15-minute minimum.
    let legacy = status(fresh, interval: 0)
    #expect(legacy.freshness(now: now.addingTimeInterval(20 * 60)) == .stale)
    // The forecast uses the same deadline as the status.
    let window = snapshot().windows[0]
    #expect(UsageForecaster.forecast(window: window, samples: [], now: now.addingTimeInterval(20 * 60), measuredAt: now,
                                     staleAfter: thirty.staleAfter) != nil)
    #expect(UsageForecaster.forecast(window: window, samples: [], now: now.addingTimeInterval(20 * 60), measuredAt: now,
                                     staleAfter: legacy.staleAfter) == nil)
}

/// The phone and the widgets read the Mac's frozen interval and reach the same deadline.
@Test func frozenIntervalTravelsWithThePayload() throws {
    let snap = snapshot()
    let payload = DevicePayload(deviceID: "mac", deviceName: "Mac", snapshots: [snap], costs: [],
                                providerStatuses: [status(.fresh(snap), interval: 900)], updatedAt: measuredAt.addingTimeInterval(5))
    let decoded = try DevicePayload.decode(payload.encoded())
    let phone = decoded.status(for: snap)
    #expect(phone.staleAt == measuredAt.addingTimeInterval(1_860))
    #expect(phone.staleAt == payload.status(for: snap).staleAt)
    let entries = WidgetContent.entryDates(for: decoded, now: measuredAt.addingTimeInterval(20 * 60))
    #expect(entries.contains(measuredAt.addingTimeInterval(1_860)))
    #expect(decoded.status(for: snap).freshness(now: measuredAt.addingTimeInterval(1_860)) == .stale)
}

/// Skew: a measurement up to a few minutes "from the future" (a Mac clock ahead) reads as fresh with age zero; its
/// deadline still counts from its own timestamp, and a forecast never runs ahead of the viewer's clock.
@Test func clockSkewKeepsTheMeasurementDeadline() throws {
    let ahead = measuredAt.addingTimeInterval(90)
    let s = status(.fresh(snapshot(at: ahead)), interval: nil)
    #expect(s.freshness(now: measuredAt) == .fresh)
    #expect(s.staleAt == ahead.addingTimeInterval(900))
    #expect(s.freshness(now: ahead.addingTimeInterval(901)) == .stale)
    let window = snapshot(at: ahead).windows[0]
    let f = try #require(UsageForecaster.forecast(window: window, samples: [], now: measuredAt, measuredAt: ahead))
    #expect(f.basis == .windowAverage)
    // Elapsed up to the viewer's clock (2 h 58.5 min after the window start), not to the skewed timestamp.
    #expect(abs(f.ratePerHour - 40 / (10_710.0 / 3_600)) < 0.001)
}

/// Wake: the deadline is an instant, so after sleep the same status is stale without any new read, and reading it
/// again does not move it.
@Test func wakeFindsTheSameDeadlinePassed() throws {
    let s = status(.fresh(snapshot()), interval: 300)
    let deadline = try #require(s.staleAt)
    #expect(s.freshness(now: measuredAt.addingTimeInterval(60)) == .fresh)
    let afterSleep = measuredAt.addingTimeInterval(8 * 3_600)
    #expect(s.freshness(now: afterSleep) == .stale)
    #expect(s.staleAt == deadline)
    let reread = try DevicePayload.decode(DevicePayload(deviceID: "mac", deviceName: "Mac", snapshots: [snapshot()], costs: [],
                                                        providerStatuses: [s], updatedAt: afterSleep).encoded())
    #expect(reread.status(for: snapshot()).staleAt == deadline)
}

/// Characterization: a failed read with a recent cached snapshot is stale at once, but `alertableSnapshots` still
/// admits it (Docs/redesign-astra-6.3.md §2.2). Phase D3 separates alert eligibility.
@Test func failedRecentSnapshotIsStaleButStillAlertable() {
    let snap = snapshot()
    let failed = ProviderState.failed(.rateLimited, last: snap)
    let s = status(failed, interval: 120)
    #expect(s.freshness(now: measuredAt.addingTimeInterval(1)) == .stale)
    let payload = DevicePayload(deviceID: "mac", deviceName: "Mac", snapshots: [snap], costs: [], providerStatuses: [s])
    #expect(payload.alertableSnapshots.count == 1)
}

/// The deadline instant itself is stale, for the status and the forecast alike (§4.1.3: `n >= staleAt`).
@Test func deadlineInstantIsStaleForStatusAndForecast() throws {
    let s = status(.fresh(snapshot()), interval: 300)
    let deadline = try #require(s.staleAt)
    #expect(s.freshness(now: deadline.addingTimeInterval(-0.001)) == .fresh)
    #expect(s.freshness(now: deadline) == .stale)
    let window = snapshot().windows[0]
    #expect(UsageForecaster.forecast(window: window, samples: [], now: deadline.addingTimeInterval(-0.001), measuredAt: measuredAt,
                                     staleAfter: s.staleAfter) != nil)
    #expect(UsageForecaster.forecast(window: window, samples: [], now: deadline, measuredAt: measuredAt,
                                     staleAfter: s.staleAfter) == nil)
}

/// A snapshot with credits only has no samples to compare with; the history still recognises its replay, also
/// after a save and load that keeps whole seconds, and files written before the field existed still load.
@Test func creditsOnlyReplayIsRecognised() throws {
    let credits = UsageSnapshot(provider: .codex, account: nil, plan: nil, windows: [],
                                credits: [UsageCredits(id: "balance", title: "Credit balance", used: 0, limit: 10, currency: UsageCredits.creditUnit)],
                                fetchedAt: measuredAt, deviceName: "Mac")
    var history = UsageHistory()
    let first = history.recordMeasurement(credits)
    let replay = history.recordMeasurement(credits)
    var later = credits
    later.fetchedAt = measuredAt.addingTimeInterval(60.6)
    let next = history.recordMeasurement(later)
    #expect(first)
    #expect(!replay)
    #expect(next)

    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
    defer { try? FileManager.default.removeItem(at: url) }
    try history.save(to: url)
    var loaded = UsageHistory.load(from: url)
    let replayAfterLoad = loaded.recordMeasurement(later)
    #expect(!replayAfterLoad)

    // A file written before `measuredAt` existed: samples only. It must really decode (a failed decode also yields
    // an empty history that accepts everything), so check its sample and that it still rejects an older reading.
    try Data(#"{"samples":{"codex/session":[{"at":"2026-09-07T16:43:20Z","percent":35}]}}"#.utf8).write(to: url)
    var legacy = UsageHistory.load(from: url)
    let oldSample = UsageSample(at: measuredAt.addingTimeInterval(-600), percent: 35)
    #expect(legacy.samples(instanceID: "codex", windowID: "session") == [oldSample])
    let acceptedOlder = legacy.recordMeasurement(snapshot(at: measuredAt.addingTimeInterval(-900)))
    let acceptedNewer = legacy.recordMeasurement(snapshot())
    #expect(!acceptedOlder)
    #expect(acceptedNewer)
    #expect(legacy.samples(instanceID: "codex", windowID: "session") == [oldSample, UsageSample(at: measuredAt, percent: 40)])
}

/// After a failed read the status is stale at once and there is no forecast at all, not even from the recent cached
/// snapshot (Docs/redesign-astra-6.3.md §4.1.3, phase B3). The same snapshot published as fresh still forecasts.
@Test func failedReadHasNoForecast() {
    let snap = snapshot()
    let failed = status(.failed(.network("offline"), last: snap), interval: 120)
    let payload = DevicePayload(deviceID: "mac", deviceName: "Mac", snapshots: [snap], costs: [], providerStatuses: [failed])
    let oneMinute = measuredAt.addingTimeInterval(60)
    #expect(payload.status(for: snap).freshness(now: oneMinute) == .stale)
    var history = UsageHistory()
    history.record(payloads: [payload])
    #expect(history.forecast(for: snap.windows[0], snapshot: snap, in: payload, now: oneMinute) == nil)
    #expect(history.forecast(for: snap.windows[0], snapshot: snap, in: payload, now: measuredAt) == nil)
    let fresh = DevicePayload(deviceID: "mac", deviceName: "Mac", snapshots: [snap], costs: [],
                              providerStatuses: [status(.fresh(snap), interval: 120)])
    #expect(history.forecast(for: snap.windows[0], snapshot: snap, in: fresh, now: oneMinute) != nil)
    // The assessment pauses it too: no evidence, outside live ranking.
    let frame = AssessmentEngine.ingest([MeasurementInput(snapshot: snap, name: "Codex", failed: true,
                                                          staleAt: measuredAt.addingTimeInterval(900))],
                                        deviceID: "mac", history: history, previous: [:])
    #expect(frame.limits.allSatisfy { $0.evidence == nil && $0.decision.severity == nil && $0.decision.reason == .failed })
    #expect(frame.display(at: oneMinute).ranked.isEmpty)
}

/// Two real acquisitions within one stored second (a manual refresh right after a timer one) with a different reading
/// are both kept; only the same reading in the same second is a replay (as a save/load that drops fractions makes it).
@Test func newReadingWithinTheSameSecondIsNotAReplay() throws {
    var one = snapshot(at: measuredAt.addingTimeInterval(0.1))
    one.windows[0].usedPercent = 10
    var two = snapshot(at: measuredAt.addingTimeInterval(0.9))
    two.windows[0].usedPercent = 20
    var history = UsageHistory()
    let acceptedOne = history.recordMeasurement(one)
    let acceptedTwo = history.recordMeasurement(two)
    let acceptedReplay = history.recordMeasurement(two)
    #expect(acceptedOne)
    #expect(acceptedTwo)
    #expect(!acceptedReplay)
    #expect(history.samples(instanceID: "codex", windowID: "session").map(\.percent) == [10, 20])
}
