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

// MARK: - B4 · optional rate evidence in the payload (Docs/redesign-astra-6.3.md §5.3)

/// What a build before phase B4 decodes: the synthesized shape without `limitEvidence`.
private struct LegacyDevicePayload: Decodable {
    var schemaVersion: Int
    var deviceID: String
    var deviceName: String
    var snapshots: [UsageSnapshot]
    var costs: [CostReport]
    var providerStatuses: [ProviderSyncStatus]?
    var updatedAt: Date
}

private enum EvidenceFixture {
    typealias F = AssessmentFixtures
    static let snapshot = UsageSnapshot(provider: .claude, account: nil, plan: nil, windows: [F.sessionRise.window],
                                        fetchedAt: F.sessionMeasured, deviceName: "Mac")
    /// The Mac's frame at 01:03 after the one at 00:58: Likely, full at 01:06.
    static var frame: AssessmentFrame {
        let before = AssessmentTestKit.frame(F.sessionRise.reading(at: F.sessionEarlier), provider: .claude, name: "Claude Code")
        return AssessmentTestKit.frame(F.sessionRise, provider: .claude, name: "Claude Code", previous: before.states)
    }
    static var base: DevicePayload {
        DevicePayload(deviceID: "mac", deviceName: "Mac", snapshots: [snapshot], costs: [], updatedAt: F.sessionMeasured.addingTimeInterval(5))
    }
    static var payload: DevicePayload {
        var payload = base
        payload.limitEvidence = EvidenceEnvelope.publishable(frame: frame, for: payload, shareEvidence: true, syncEnabled: true)
        return payload
    }

    /// The encoded payload as a JSON object, edited by `change`, decoded again.
    static func edited(_ change: (inout [String: Any]) -> Void) throws -> DevicePayload {
        var json = try JSONSerialization.jsonObject(with: payload.encoded()) as! [String: Any]
        change(&json)
        return try DevicePayload.decode(JSONSerialization.data(withJSONObject: json))
    }
}

@Test func goldenOldPayloadDecodesAndReencodesUnchanged() throws {
    let old = #"{"schemaVersion":1,"deviceID":"mac","deviceName":"Mac","snapshots":[{"provider":"codex","instanceID":"codex","windows":[{"id":"session","kind":"session","title":"Session","usedPercent":40,"resetsAt":"2026-09-07T18:13:20Z","prominent":true}],"credits":[],"resetCreditExpiries":[],"fetchedAt":"2026-09-07T16:13:20Z","deviceName":"Mac"}],"costs":[],"updatedAt":"2026-09-07T16:13:25Z"}"#
    let decoded = try DevicePayload.decode(Data(old.utf8))
    #expect(decoded.limitEvidence == nil)
    #expect(decoded.snapshots.map(\.windows.count) == [1])
    let reencoded = try #require(String(data: decoded.encoded(), encoding: .utf8))
    #expect(!reencoded.contains("limitEvidence"))
    #expect(try DevicePayload.decode(decoded.encoded()) == decoded)
}

/// New payload: the section round-trips, an older build still reads every record, and no samples travel.
@Test func goldenNewPayloadKeepsOlderReadersWhole() throws {
    let payload = EvidenceFixture.payload
    let envelope = try #require(payload.limitEvidence)
    #expect(envelope.format == 1 && envelope.policyVersion == ForecastPolicy.current.version)
    #expect(envelope.entries.map(\.sourceID) == ["session"])
    let data = try payload.encoded()
    let decoded = try DevicePayload.decode(data)
    #expect(decoded.limitEvidence?.entries.count == 1)
    #expect(decoded.snapshots == payload.snapshots)
    let legacy = try DevicePayload.decoder.decode(LegacyDevicePayload.self, from: data)
    #expect(legacy.snapshots == payload.snapshots)
    #expect(legacy.deviceID == "mac" && legacy.updatedAt == payload.updatedAt)
    let text = try #require(String(data: data, encoding: .utf8))
    #expect(!text.contains("\"samples\"") && !text.contains("\"percent\":"))
}

/// What a 0.6.4 reader (iPhone or widget) decodes: its synthesized shapes, with its strict enums. Unknown keys are
/// ignored, an unknown enum raw value would fail the whole record.
private struct Payload064: Decodable {
    enum Provider: String, Decodable { case claude, codex, cursor, gemini = "antigravity" }
    enum Kind: String, Decodable { case session, weekly, monthly, model, credits }
    enum Code: String, Decodable { case loginRequired, keychainDenied, rateLimited, offline, invalidResponse, unavailable }
    struct Window: Decodable { var id: String; var kind: Kind; var title: String; var usedPercent: Double; var resetsAt: Date?; var prominent: Bool }
    struct Credits: Decodable {
        var id: String; var title: String; var used: Double; var limit: Double?; var currency: String; var resetsAt: Date?
        var approxUSDPerCredit: Double?
    }
    struct Snapshot: Decodable { var provider: Provider; var instanceID: String?; var windows: [Window]?; var credits: [Credits]?; var fetchedAt: Date? }
    struct Status: Decodable {
        var instanceID: String; var provider: Provider; var lastAttemptAt: Date?; var lastSuccessAt: Date?; var errorCode: Code?
        var refreshInterval: TimeInterval?
    }
    /// `CostReport` and its buckets as 0.6.4 synthesizes them: every key required.
    struct Tokens: Decodable { var input: Int; var output: Int; var cacheRead: Int; var cacheWrite: Int }
    struct Bucket: Decodable { var id: String; var tokens: Tokens; var costUSD: Double; var requests: Int }
    struct Cost: Decodable {
        var provider: Provider; var days: [Bucket]; var byModel: [Bucket]; var byProject: [Bucket]; var generatedAt: Date
        var timeZoneID: String?; var source: String
    }
    var schemaVersion: Int
    var deviceID: String
    var deviceName: String
    var snapshots: [Snapshot]
    var costs: [Cost]
    var providerStatuses: [Status]?
    var updatedAt: Date
}

/// Golden new → old: a 0.7 Mac's payload with every new optional field and its evidence on (the E1 default) still
/// decodes whole in the 0.6.4 shapes, so an older iPhone or widget keeps its legacy behaviour; new → new round-trips.
@Test func goldenNewPayloadDecodesInThe064Shapes() throws {
    let t = AssessmentFixtures.grokMeasured
    let cursor = UsageSnapshot(provider: .cursor, account: "a", plan: "Pro", windows: [
        UsageWindow(id: "grok-bot", kind: .weekly, title: "Grok Bot", usedPercent: 31, resetsAt: AssessmentFixtures.grokReset,
                    windowSeconds: 604_800, role: .serviceLimit, durationOrigin: .reported),
        UsageWindow(id: "total", kind: .monthly, title: "Included total", usedPercent: 40, resetsAt: t.addingTimeInterval(9 * 86_400),
                    durationOrigin: .calendarEstimate),
    ], credits: [
        UsageCredits(id: "total", title: "Included usage", used: 8, limit: 20, resetsAt: t.addingTimeInterval(9 * 86_400), role: .includedMirror),
        UsageCredits(id: "od", title: "On-demand", used: 4, limit: 20, resetsAt: t.addingTimeInterval(9 * 86_400), role: .cappedBudget,
                     minorUnit: 0.01),
    ], fetchedAt: t, deviceName: "Mac")
    let statuses = [
        ProviderSyncStatus(instanceID: "cursor", provider: .cursor, state: .fresh(cursor), lastAttemptAt: t, refreshInterval: 300),
        ProviderSyncStatus(instanceID: "claude", provider: .claude, state: .failed(.signInRequired("Sign in"), last: nil), lastAttemptAt: t),
    ]
    let cost = CostReport(provider: .cursor, days: [CostBucket(id: "2026-12-12", tokens: TokenCounts(input: 10, output: 2), costUSD: 0.5, requests: 1)],
                          byModel: [CostBucket(id: "grok", costUSD: 0.5, requests: 1)], byProject: [], generatedAt: t, source: "Cursor usage")
    var payload = DevicePayload(deviceID: "mac", deviceName: "Mac", snapshots: [cursor], costs: [cost], providerStatuses: statuses,
                                updatedAt: t.addingTimeInterval(5))
    let frame = AssessmentEngine.ingest([MeasurementInput(snapshot: cursor, name: "Cursor", failed: false, staleAt: t.addingTimeInterval(900))],
                                        deviceID: "mac", history: UsageHistory(), previous: [:], calendar: AssessmentFixtures.calendar)
    payload.limitEvidence = EvidenceEnvelope.publishable(frame: frame, for: payload, shareEvidence: true, syncEnabled: true)
    #expect(payload.limitEvidence?.entries.isEmpty == false)
    let data = try payload.encoded()

    let old = try DevicePayload.decoder.decode(Payload064.self, from: data)
    #expect(old.schemaVersion == 1 && old.deviceID == "mac" && old.deviceName == "Mac")
    #expect(old.costs.count == 1)
    #expect(old.costs.first?.days.first?.costUSD == 0.5 && old.costs.first?.byModel.first?.id == "grok")
    #expect(old.snapshots.count == 1)
    let windows: [String] = (old.snapshots.first?.windows ?? []).map { $0.id }
    #expect(windows == ["grok-bot", "total"] as [String])
    let credits: [String] = (old.snapshots.first?.credits ?? []).map { $0.id }
    #expect(credits == ["total", "od"] as [String])
    let codes: [String?] = (old.providerStatuses ?? []).map { $0.errorCode?.rawValue }
    #expect(codes == [nil, "loginRequired"] as [String?])

    let new = try DevicePayload.decode(data)
    #expect(new.snapshots == payload.snapshots)
    #expect(new.providerStatuses == payload.providerStatuses)
    #expect(new.costs == payload.costs)
    let sources: [String] = (new.limitEvidence?.entries ?? []).map { $0.sourceID }
    let published: [String] = (payload.limitEvidence?.entries ?? []).map { $0.sourceID }
    #expect(sources == published)
}

/// A malformed entry is dropped alone, wherever it sits; a malformed section is dropped without losing the payload.
@Test func malformedOptionalEvidenceStaysLocal() throws {
    let oneBad = try EvidenceFixture.edited { json in
        var envelope = json["limitEvidence"] as! [String: Any]
        var good = (envelope["entries"] as! [[String: Any]])[0]
        let first = good
        good["sourceID"] = "session#2"
        let bad: [String: Any] = ["instanceID": 5, "weight": "heavy"]
        envelope["entries"] = [first, bad, good, "not an object"] as [Any]
        json["limitEvidence"] = envelope
    }
    #expect(oneBad.limitEvidence?.entries.map(\.sourceID) == ["session", "session#2"])
    let garbage = try EvidenceFixture.edited { $0["limitEvidence"] = "garbage" }
    #expect(garbage.limitEvidence == nil)
    #expect(garbage.snapshots == [EvidenceFixture.snapshot])
    // Non-finite or inconsistent numbers never reach a reader.
    let inconsistent = try EvidenceFixture.edited { json in
        var envelope = json["limitEvidence"] as! [String: Any]
        var entry = (envelope["entries"] as! [[String: Any]])[0]
        entry["baselineRate"] = 1.0
        envelope["entries"] = [entry]
        json["limitEvidence"] = envelope
    }
    let s = EvidenceFixture.snapshot
    #expect(inconsistent.evidence(for: s.windows[0], in: s, now: AssessmentFixtures.sessionMeasured) == nil)
}

/// The section stays under 32 KiB: urgent entries first, the rest counted as omitted, base readings untouched.
@Test func evidenceSizeCapKeepsUrgentEntries() throws {
    let base = try #require(EvidenceFixture.payload.limitEvidence?.entries.first)
    var entries = (0..<400).map { i -> EvidenceEntry in
        var entry = base
        entry.sourceID = "model-\(i)"
        entry.stateCode = "within"
        return entry
    }
    entries[399].stateCode = "likely"
    let envelope = EvidenceEnvelope(entries: entries)
    #expect(envelope.encodedSize <= EvidenceEnvelope.maxEncodedBytes)
    #expect(envelope.omitted > 0)
    #expect(envelope.entries.count + envelope.omitted == 400)
    #expect(envelope.entries.first?.sourceID == "model-399")
    let payload = DevicePayload(deviceID: "mac", deviceName: "Mac", snapshots: [EvidenceFixture.snapshot], costs: [], limitEvidence: envelope)
    #expect(try DevicePayload.decode(payload.encoded()).snapshots == [EvidenceFixture.snapshot])
}

/// A newer section format, or another policy version, is ignored: the reader falls back to its local estimate.
@Test func unsupportedEvidenceVersionFallsBack() throws {
    let s = EvidenceFixture.snapshot
    let now = AssessmentFixtures.sessionMeasured
    let newerFormat = try EvidenceFixture.edited { json in
        var envelope = json["limitEvidence"] as! [String: Any]
        envelope["format"] = 2
        envelope["entries"] = [["a": "shape this build does not know"]]
        json["limitEvidence"] = envelope
    }
    #expect(newerFormat.limitEvidence?.entries == [])
    #expect(newerFormat.evidence(for: s.windows[0], in: s, now: now) == nil)
    let newerPolicy = try EvidenceFixture.edited { json in
        var envelope = json["limitEvidence"] as! [String: Any]
        envelope["policyVersion"] = 2
        json["limitEvidence"] = envelope
    }
    #expect(newerPolicy.limitEvidence?.entries.count == 1)
    #expect(newerPolicy.evidence(for: s.windows[0], in: s, now: now) == nil)
}

/// The phone recomputes exactly the Mac's estimate and scenario from the transferred numbers.
@Test func evidenceReplaysTheMacsEstimate() throws {
    let mac = try #require(EvidenceFixture.frame.limits.first)
    let macEstimate = try #require(mac.evidence?.estimate)
    let phone = try DevicePayload.decode(EvidenceFixture.payload.encoded())
    let s = phone.snapshots[0]
    let entry = try #require(phone.evidence(for: s.windows[0], in: s, now: AssessmentFixtures.sessionMeasured))
    let estimate = try #require(entry.estimate())
    #expect(abs(estimate.projectedPercent - macEstimate.projectedPercent) < 1e-9)
    #expect(abs(try #require(estimate.crossing).timeIntervalSince(try #require(macEstimate.crossing))) < 0.001)
    #expect(entry.severity == mac.decision.severity && entry.severity == .likely)
    #expect(entry.confidence == .strong)
    #expect(entry.confirmedAt == AssessmentFixtures.sessionEarlier)
    let scenario = try #require(entry.scenario())
    #expect(abs(scenario.projectedPercent - (try #require(mac.evidence?.scenario)).projectedPercent) < 1e-9)
}

/// A Likely entry without the confirmed central crossing behind it, on low confidence, or confirmed after (or too
/// shortly before) its own reading is rejected alone: the phone keeps the reading and its labelled local estimate,
/// never predictive red taken on trust.
@Test func likelyEvidenceWithoutItsEstimateFallsBack() throws {
    let s = EvidenceFixture.snapshot
    let now = AssessmentFixtures.sessionMeasured
    let iso = ISO8601DateFormatter()
    let edits: [(name: String, change: (inout [String: Any]) -> Void)] = [
        ("no estimate", { $0["baselineRate"] = nil; $0["validUntil"] = nil }),
        ("no confirmation", { $0["confirmedAt"] = nil }),
        ("low confidence", { $0["confidenceCode"] = "low" }),
        ("no confidence", { $0["confidenceCode"] = nil }),
        ("confirmed after the reading", { $0["confirmedAt"] = iso.string(from: now.addingTimeInterval(60)) }),
        ("confirmed at the reading", { $0["confirmedAt"] = iso.string(from: now) }),
    ]
    for edit in edits {
        let phone = try EvidenceFixture.edited { json in
            var envelope = json["limitEvidence"] as! [String: Any]
            var entry = (envelope["entries"] as! [[String: Any]])[0]
            #expect(entry["stateCode"] as? String == "likely")
            edit.change(&entry)
            envelope["entries"] = [entry]
            json["limitEvidence"] = envelope
        }
        #expect(phone.evidence(for: s.windows[0], in: s, now: now) == nil, "kept with \(edit.name)")
        let frame = AssessmentEngine.companion(phone, now: now, calendar: AssessmentFixtures.calendar)
        let limit = try #require(frame.limits.first)
        #expect(limit.evidence?.isLocal == true)
        #expect(limit.decision.severity != .likely)
        #expect(frame.display(at: now).urgentCount == 0)
    }
}

/// Evidence is used only for the very reading it describes, and only while current.
@Test func staleOrMismatchedEvidenceIsRejected() throws {
    let phone = try DevicePayload.decode(EvidenceFixture.payload.encoded())
    let s = phone.snapshots[0]
    let measured = AssessmentFixtures.sessionMeasured
    #expect(phone.evidence(for: s.windows[0], in: s, now: measured.addingTimeInterval(120)) != nil)
    // Past the estimate's own expiry (the 01:06 crossing) and past the stale deadline.
    #expect(phone.evidence(for: s.windows[0], in: s, now: measured.addingTimeInterval(181)) == nil)
    #expect(phone.evidence(for: s.windows[0], in: s, now: measured.addingTimeInterval(900)) == nil)
    var other = s
    other.windows[0].usedPercent = 96
    #expect(phone.evidence(for: other.windows[0], in: other, now: measured) == nil)
    var later = s
    later.fetchedAt = measured.addingTimeInterval(300)
    #expect(phone.evidence(for: later.windows[0], in: later, now: measured.addingTimeInterval(300)) == nil)
    var moved = s
    moved.windows[0].resetsAt = AssessmentFixtures.sessionReset.addingTimeInterval(600)
    #expect(phone.evidence(for: moved.windows[0], in: moved, now: measured) == nil)
}

/// Nothing is attached with sync or the evidence switch off; the disclosure changes only with the switch.
@Test func disabledSyncOrSwitchSendsNoEvidence() {
    let frame = EvidenceFixture.frame, base = EvidenceFixture.base
    #expect(EvidenceEnvelope.publishable(frame: frame, for: base, shareEvidence: true, syncEnabled: false) == nil)
    #expect(EvidenceEnvelope.publishable(frame: frame, for: base, shareEvidence: false, syncEnabled: true) == nil)
    #expect(EvidenceEnvelope.publishable(frame: nil, for: base, shareEvidence: true, syncEnabled: true) == nil)
    #expect(EvidenceEnvelope.publishable(frame: frame, for: base, shareEvidence: true, syncEnabled: true) != nil)
    let off = SyncPrivacy.summary(includingRateEvidence: false)
    let on = SyncPrivacy.summary(includingRateEvidence: true)
    #expect(off.hasPrefix("Optional iCloud sync sends usage limits, reset times, cost estimates,"))
    #expect(!off.contains("rates"))
    #expect(on.contains("derived recent activity rates and limit estimates"))
    #expect(on.contains("raw usage history are not synced"))
}

/// Phase E1: the three switches are on for a user who never touched them; a stored false (rollback, or "keep rate
/// evidence local") still turns each off, and builds before 0.7, reading `bool(forKey:)`, see off for an unset key.
@Test func releaseSwitchesDefaultOnAndStayOverridable() throws {
    let suite = "qv-e1-switches-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    #expect(HistoryFeature.revisedAcceptance(in: defaults))
    #expect(AssessmentFeature.isEnabled(in: defaults))
    #expect(EvidenceFeature.isEnabled(in: defaults))
    #expect(!defaults.bool(forKey: EvidenceFeature.shareKey))   // what an older build reads: legacy behaviour
    defaults.set(false, forKey: HistoryFeature.revisedAcceptanceKey)
    defaults.set(false, forKey: AssessmentFeature.candidatePolicyKey)
    defaults.set(false, forKey: EvidenceFeature.shareKey)
    #expect(!HistoryFeature.revisedAcceptance(in: defaults))
    #expect(!AssessmentFeature.isEnabled(in: defaults))
    #expect(!EvidenceFeature.isEnabled(in: defaults))
    // Kept local: nothing attached even with sync on, and the disclosure drops the rates again.
    #expect(EvidenceEnvelope.publishable(frame: EvidenceFixture.frame, for: EvidenceFixture.base,
                                         shareEvidence: EvidenceFeature.isEnabled(in: defaults), syncEnabled: true) == nil)
    #expect(!SyncPrivacy.summary(includingRateEvidence: EvidenceFeature.isEnabled(in: defaults)).contains("rates"))
}

/// The sync queue runs a removal and a later publish strictly in order (the retry itself: next test).
@Test @MainActor func queuedRemovalAndPublishStayInOrder() async {
    let queue = SerialOperationQueue()
    let log = OrderLog()
    let failed = queue.enqueue { await log.append("remove: failed") }
    let retry = queue.enqueue { await log.append("remove: retried") }
    let publish = queue.enqueue { await log.append("publish with evidence") }
    await failed.value; await retry.value; await publish.value
    #expect(await log.values == ["remove: failed", "remove: retried", "publish with evidence"])
}

/// A removal that fails stays pending (retried on the next sync request or launch); only a successful one clears it.
@Test @MainActor func failedRemovalStaysPendingUntilARetrySucceeds() async throws {
    struct Offline: Error {}
    let suite = "removal-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: CloudRemoval.pendingKey)
    var attempts = 0
    do {
        try await CloudRemoval.run(in: defaults) { attempts += 1; throw Offline() }
        Issue.record("the failing removal should throw")
    } catch is Offline {}
    #expect(CloudRemoval.isPending(syncEnabled: false, in: defaults))
    #expect(!CloudRemoval.isPending(syncEnabled: true, in: defaults))       // sync back on: nothing to remove
    try await CloudRemoval.run(in: defaults) { attempts += 1 }
    #expect(!CloudRemoval.isPending(syncEnabled: false, in: defaults))
    #expect(attempts == 2)
}

/// Evidence travels only for the measurements the payload publishes: a provider switched off since the frame (its
/// snapshot gone from the payload) or an older measurement of a shown one sends nothing.
@Test func evidenceFollowsThePublishedSnapshots() {
    let frame = EvidenceFixture.frame
    var disabled = EvidenceFixture.base
    disabled.snapshots = []
    #expect(EvidenceEnvelope.publishable(frame: frame, for: disabled, shareEvidence: true, syncEnabled: true)?.entries == [])
    var newer = EvidenceFixture.base
    newer.snapshots[0].fetchedAt = AssessmentFixtures.sessionMeasured.addingTimeInterval(60)
    #expect(EvidenceEnvelope.publishable(frame: frame, for: newer, shareEvidence: true, syncEnabled: true)?.entries == [])
    #expect(EvidenceEnvelope.publishable(frame: frame, for: EvidenceFixture.base, shareEvidence: true, syncEnabled: true)?
        .entries.map(\.instanceID) == ["claude"])
}

/// The reader checks the snapshot's own status: a failed read (same cached snapshot, earlier evidence) and a
/// measurement past its deadline use the local estimate.
@Test func evidenceNeedsAHealthyCurrentStatus() throws {
    let measured = AssessmentFixtures.sessionMeasured
    let s = EvidenceFixture.snapshot
    var failed = try DevicePayload.decode(EvidenceFixture.payload.encoded())
    failed.providerStatuses = [ProviderSyncStatus(instanceID: s.instanceID, provider: .claude,
                                                  state: .failed(.network("offline"), last: s), lastAttemptAt: measured)]
    #expect(failed.evidence(for: s.windows[0], in: s, now: measured.addingTimeInterval(60)) == nil)
    // A status whose deadline (from its own last success) has passed, though the entry's numbers are still valid.
    var early = s
    early.fetchedAt = measured.addingTimeInterval(-890)
    var lapsed = try DevicePayload.decode(EvidenceFixture.payload.encoded())
    lapsed.providerStatuses = [ProviderSyncStatus(instanceID: s.instanceID, provider: .claude, state: .fresh(early), lastAttemptAt: nil)]
    #expect(lapsed.evidence(for: s.windows[0], in: s, now: measured.addingTimeInterval(60)) == nil)
    let healthy = try DevicePayload.decode(EvidenceFixture.payload.encoded())
    #expect(healthy.evidence(for: s.windows[0], in: s, now: measured.addingTimeInterval(60)) != nil)
}

/// An entry's lifetime is recomputed, never taken from the payload: a recent-only scenario (no central estimate,
/// so no `validUntil`) expires 15 min after its measurement even under an hour-long stale deadline, and an estimate
/// whose `validUntil` was stripped from the JSON is malformed, not valid forever (§4.1.4).
@Test func evidenceExpiryIgnoresAMissingValidUntil() throws {
    let measured = AssessmentFixtures.sessionMeasured
    let s = EvidenceFixture.snapshot
    let slow = [ProviderSyncStatus(instanceID: s.instanceID, provider: .claude, state: .fresh(s), lastAttemptAt: nil,
                                   refreshInterval: 1_800)]
    var recentOnly = try EvidenceFixture.edited { json in
        var envelope = json["limitEvidence"] as! [String: Any]
        var entry = (envelope["entries"] as! [[String: Any]])[0]
        entry["validUntil"] = nil
        entry["baselineRate"] = nil
        entry["weight"] = 0.0
        entry["credibleRise"] = true
        entry["recentRate"] = 4.0     // 3 points at 4 per hour: no crossing before the reset
        entry["stateCode"] = "watch"  // without a central crossing a transferred Likely is rejected (5b4a85b)
        entry["staleAt"] = ISO8601DateFormatter().string(from: measured.addingTimeInterval(3_600))
        envelope["entries"] = [entry]
        json["limitEvidence"] = envelope
    }
    recentOnly.providerStatuses = slow
    let entry = try #require(recentOnly.evidence(for: s.windows[0], in: s, now: measured.addingTimeInterval(60)))
    #expect(entry.estimate() == nil && entry.scenario() != nil)
    #expect(recentOnly.evidence(for: s.windows[0], in: s, now: measured.addingTimeInterval(1_200)) == nil)

    var stripped = try EvidenceFixture.edited { json in
        var envelope = json["limitEvidence"] as! [String: Any]
        var entry = (envelope["entries"] as! [[String: Any]])[0]
        entry["validUntil"] = nil
        envelope["entries"] = [entry]
        json["limitEvidence"] = envelope
    }
    stripped.providerStatuses = slow
    #expect(stripped.limitEvidence?.entries.first?.validUntil == nil)
    #expect(stripped.evidence(for: s.windows[0], in: s, now: measured.addingTimeInterval(60)) == nil)
}

/// The recent scenario's 15 min lifetime ends the scenario, not the Mac's confirmed central prediction: the phone
/// keeps Likely as long as the Mac does (E3-fix1 #3).
@Test func expiredScenarioKeepsTheCentralPrediction() throws {
    let measured = AssessmentFixtures.sessionMeasured
    let s = EvidenceFixture.snapshot
    func edit(validUntil: Date?) throws -> DevicePayload {
        var payload = try EvidenceFixture.edited { json in
            var envelope = json["limitEvidence"] as! [String: Any]
            var entry = (envelope["entries"] as! [[String: Any]])[0]
            entry["weight"] = 0.0
            entry["baselineRate"] = 8.0       // 97% + 8/h: full at about 01:25, before the 01:39 reset
            entry["recentRate"] = 20.0        // recent-only: full at about 01:12
            entry["credibleRise"] = true
            entry["validUntil"] = validUntil.map { ISO8601DateFormatter().string(from: $0) }
            entry["staleAt"] = ISO8601DateFormatter().string(from: measured.addingTimeInterval(3_600))
            envelope["entries"] = [entry]
            json["limitEvidence"] = envelope
        }
        payload.providerStatuses = [ProviderSyncStatus(instanceID: s.instanceID, provider: .claude, state: .fresh(s),
                                                       lastAttemptAt: nil, refreshInterval: 1_800)]
        return payload
    }
    let central = try #require(edit(validUntil: nil).limitEvidence?.entries.first?.estimate())
    let payload = try edit(validUntil: central.validUntil)
    let entry = try #require(payload.evidence(for: s.windows[0], in: s, now: measured.addingTimeInterval(60)))
    let scenario = try #require(entry.scenario())
    #expect(scenario.validUntil < central.validUntil)
    let later = scenario.validUntil.addingTimeInterval(60)
    #expect(payload.evidence(for: s.windows[0], in: s, now: later)?.severity == .likely)
    #expect(payload.evidence(for: s.windows[0], in: s, now: central.validUntil) == nil)
}

/// The phone's local forecast follows the same health check: a status past its own deadline has no prediction,
/// though the snapshot's `fetchedAt` is recent.
@Test func localForecastNeedsAHealthyCurrentStatus() throws {
    let measured = AssessmentFixtures.sessionMeasured
    let s = EvidenceFixture.snapshot
    var early = s
    early.fetchedAt = measured.addingTimeInterval(-890)
    var lapsed = EvidenceFixture.base
    lapsed.providerStatuses = [ProviderSyncStatus(instanceID: s.instanceID, provider: .claude, state: .fresh(early), lastAttemptAt: nil)]
    let history = UsageHistory()
    #expect(history.forecast(for: s.windows[0], snapshot: s, in: lapsed, now: measured.addingTimeInterval(60)) == nil)
    #expect(history.forecast(for: s.windows[0], snapshot: s, in: EvidenceFixture.base, now: measured.addingTimeInterval(60)) != nil)
}

/// A measurement ahead of the reader's clock: beyond the 2 min skew a clock mismatch, within it predictions wait
/// (§4.1.2). Either way no evidence until the clock catches up.
@Test func futureMeasurementHasNoEvidenceYet() throws {
    let phone = try DevicePayload.decode(EvidenceFixture.payload.encoded())
    let s = phone.snapshots[0]
    let measured = AssessmentFixtures.sessionMeasured
    #expect(phone.evidence(for: s.windows[0], in: s, now: measured.addingTimeInterval(-600)) == nil)
    #expect(phone.evidence(for: s.windows[0], in: s, now: measured.addingTimeInterval(-60)) == nil)
    #expect(phone.evidence(for: s.windows[0], in: s, now: measured) != nil)
}

/// A budget's evidence is matched on its currency and cap too (§5.3 unit/cap fingerprint): the same percent of
/// another cap or in another unit is another amount.
@Test func budgetEvidenceMatchesUnitAndCap() throws {
    let t = AssessmentFixtures.grokMeasured
    let reset = t.addingTimeInterval(15 * 86_400)
    let snap = UsageSnapshot(provider: .cursor, account: nil, plan: nil, windows: [
        UsageWindow(id: "plan", kind: .monthly, title: "Included", usedPercent: 50, resetsAt: reset,
                    windowSeconds: 30 * 86_400, durationOrigin: .reported),
    ], credits: [
        UsageCredits(id: "od", title: "On-demand", used: 12, limit: 20, resetsAt: reset, role: .cappedBudget),
    ], fetchedAt: t, deviceName: "Mac")
    let frame = AssessmentEngine.ingest([MeasurementInput(snapshot: snap, name: "Cursor", failed: false, staleAt: t.addingTimeInterval(900))],
                                        deviceID: "mac", history: UsageHistory(), previous: [:])
    var payload = DevicePayload(deviceID: "mac", deviceName: "Mac", snapshots: [snap], costs: [])
    payload.limitEvidence = EvidenceEnvelope.publishable(frame: frame, for: payload, shareEvidence: true, syncEnabled: true)
    let phone = try DevicePayload.decode(payload.encoded())
    let s = phone.snapshots[0]
    let now = t.addingTimeInterval(60)
    let entry = try #require(phone.evidence(for: s.credits[0], in: s, now: now))
    #expect(entry.roleCode == "budget" && entry.unit == "USD" && entry.cap == 20)
    #expect(phone.evidence(for: s.windows[0], in: s, now: now)?.unit == "percent")
    var doubled = s
    doubled.credits[0].used = 24
    doubled.credits[0].limit = 40                     // still 60%
    #expect(phone.evidence(for: doubled.credits[0], in: doubled, now: now) == nil)
    var euros = s
    euros.credits[0].currency = "EUR"
    #expect(phone.evidence(for: euros.credits[0], in: euros, now: now) == nil)
}

private actor OrderLog {
    var values: [String] = []
    func append(_ value: String) { values.append(value) }
}

/// An empty section is a successful "nothing to share", not a failure: it decodes, and every limit falls back.
@Test func emptyEvidenceIsASuccessfulNothing() throws {
    let s = EvidenceFixture.snapshot
    let payload = DevicePayload(deviceID: "mac", deviceName: "Mac", snapshots: [s], costs: [],
                                limitEvidence: EvidenceEnvelope(entries: []))
    let decoded = try DevicePayload.decode(payload.encoded())
    #expect(decoded.limitEvidence?.entries == [])
    #expect(decoded.limitEvidence?.omitted == 0)
    #expect(decoded.evidence(for: s.windows[0], in: s, now: AssessmentFixtures.sessionMeasured) == nil)
}

// Writes through `SharedStore.write`, so it runs serialized with the other global-state tests.
extension SharedStoreGlobalStateTests {
    /// The widget hand-off keeps the section, and a malformed one never costs the widget its payload.
    @Test func widgetHandoffCarriesEvidence() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        await SharedStore.write(try EvidenceFixture.payload.encoded(), to: url)
        let read = try SharedStore.readResult(at: url).get()
        #expect(read.limitEvidence?.entries.count == 1)
        var json = try #require(try JSONSerialization.jsonObject(with: EvidenceFixture.payload.encoded()) as? [String: Any])
        json["limitEvidence"] = ["format": "one"]
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        let tolerant = try SharedStore.readResult(at: url).get()
        #expect(tolerant.limitEvidence == nil)
        #expect(tolerant.snapshots == [EvidenceFixture.snapshot])
    }
}
