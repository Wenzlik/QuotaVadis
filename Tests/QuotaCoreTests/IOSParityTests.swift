import Foundation
import Testing
@testable import QuotaCore

/// Shared logic the iOS app uses for the Mac's 0.6.0 features: summary items, main-bar pick, per-Mac history.
struct IOSParityTests {
    private let now = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 00:00 UTC

    private func snapshot(_ percent: Double, fetchedAt: Date, instanceID: String? = nil) -> UsageSnapshot {
        UsageSnapshot(provider: .claude, instanceID: instanceID, account: nil, plan: nil, windows: [
            UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: percent, resetsAt: now.addingTimeInterval(3 * 3_600)),
        ], fetchedAt: fetchedAt, deviceName: "test")
    }

    @Test func riskItemsPerSnapshot() {
        let reset = now.addingTimeInterval(86_400)
        let cursor = UsageSnapshot(provider: .cursor, account: nil, plan: nil, windows: [
            UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 32, resetsAt: reset),
            UsageWindow(id: "auto", kind: .model, title: "Auto", usedPercent: 30, resetsAt: reset, prominent: false),
        ], credits: [
            UsageCredits(id: "od", title: "On-demand", used: 1.04, limit: 1.00),
            UsageCredits(id: "plan", title: "Mirrors the window", used: 2, limit: 1),
        ], deviceName: "test")
        let fits = UsageForecast(projectedPercent: 60, runsOutAt: nil, resetsAt: reset, ratePerHour: 1, basis: .recent, risk: .safe)

        // The minor sub-window stays out while it fits; no forecast = "not enough data", not on track.
        let quiet = RiskItem.items(for: cursor, name: "Cursor", now: now) { $0.id == "plan" ? fits : nil }
        #expect(quiet.map(\.title) == ["Cursor · Included total", "Cursor · On-demand"])
        #expect(quiet[0].missingForecast == false)
        #expect(quiet[0].detail == fits.label(now: now))
        #expect(quiet[1].risk == .exhausted)

        // Once it runs out before its reset, it counts.
        let runsOut = UsageForecast(projectedPercent: 140, runsOutAt: now.addingTimeInterval(3_600), resetsAt: reset,
                                    ratePerHour: 5, basis: .recent, risk: .atRisk)
        let hot = RiskItem.items(for: cursor, name: "Cursor", now: now) { $0.id == "auto" ? runsOut : nil }
        #expect(hot.map(\.title) == ["Cursor · Included total", "Cursor · Auto", "Cursor · On-demand"])
        #expect(hot[0].missingForecast)
        #expect(hot[0].detail == UsageForecast.notEnoughDataLabel)
    }

    @Test func savedMainBarPickReadsAsDefaultWhileUnreported() {
        let s = snapshot(10, fetchedAt: now)
        #expect(s.reportedWindowID("session") == "session")
        #expect(s.reportedWindowID("gone") == nil)
        #expect(s.reportedWindowID(nil) == nil)
    }

    @Test func historyFromPayloadsUsesMeasurementTimePerMac() throws {
        var history = UsageHistory()
        let macA = DevicePayload(deviceID: "A", deviceName: "A", snapshots: [snapshot(10, fetchedAt: now)], costs: [])
        let macB = DevicePayload(deviceID: "B", deviceName: "B", snapshots: [snapshot(70, fetchedAt: now)], costs: [])
        history.record(payloads: [macA, macB])
        let keyA = UsageHistory.instanceID(deviceID: "A", instanceID: "claude")
        #expect(history.samples(instanceID: keyA, windowID: "session").map(\.at) == [now])
        // Same instance on another Mac: separate samples.
        #expect(history.samples(instanceID: UsageHistory.instanceID(deviceID: "B", instanceID: "claude"), windowID: "session")
            .map(\.percent) == [70])

        // The same payload read again, or an older one arriving late, adds nothing.
        history.record(payloads: [macA])
        let late = DevicePayload(deviceID: "A", deviceName: "A", snapshots: [snapshot(5, fetchedAt: now.addingTimeInterval(-600))], costs: [])
        history.record(payloads: [late])
        #expect(history.samples(instanceID: keyA, windowID: "session").map(\.percent) == [10])

        // A newer measurement 30 min later: two samples, so a recent-rate forecast from the phone's own history.
        let later = now.addingTimeInterval(1_800)
        let newer = snapshot(20, fetchedAt: later)
        let payload = DevicePayload(deviceID: "A", deviceName: "A", snapshots: [newer], costs: [])
        history.record(payloads: [payload])
        #expect(history.samples(instanceID: keyA, windowID: "session").map(\.percent) == [10, 20])
        let forecast = try #require(history.forecast(for: newer.windows[0], snapshot: newer, in: payload, now: later))
        #expect(forecast.basis == .recent)
        #expect(abs(forecast.ratePerHour - 20) < 0.001)

        // A measurement older than the Mac's stale threshold: no projection, not the current value.
        let stale = later.addingTimeInterval(ProviderSyncStatus.minimumStaleAfter + 60)
        #expect(history.forecast(for: newer.windows[0], snapshot: newer, in: payload, now: stale) == nil)
    }

    @Test func historyWriterNeverPutsBackAnOlderRevision() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("usage-history.json")
        let writer = UsageHistoryWriter(url: url)
        var older = UsageHistory()
        older.record(snapshot(10, fetchedAt: now), at: now)
        var newer = older
        newer.record(snapshot(20, fetchedAt: now.addingTimeInterval(1_800)), at: now.addingTimeInterval(1_800))

        // The newer save lands first; the older one arriving late is skipped.
        try await writer.save(newer, revision: 2)
        try await writer.save(older, revision: 1)
        #expect(UsageHistory.load(from: url) == newer)

        try await writer.save(older, revision: 3)
        #expect(UsageHistory.load(from: url) == older)
    }

    // MARK: - B1 · revised sample acceptance (Docs/redesign-astra-6.3.md §4.3, §5.3)

    private func payload(_ deviceID: String, _ snapshots: UsageSnapshot...) -> DevicePayload {
        DevicePayload(deviceID: deviceID, deviceName: deviceID, snapshots: snapshots, costs: [])
    }

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
    }

    /// Two transfers with the same measurement time are one observation: the second is not strictly newer, whatever it
    /// reads (the transport keeps whole seconds), and repeated reads never add a point.
    @Test func duplicateTimestampsAreOneObservation() {
        var history = UsageHistory()
        let key = UsageHistory.instanceID(deviceID: "A", instanceID: "claude")
        history.record(payloads: [payload("A", snapshot(10, fetchedAt: now))], revised: true)
        history.record(payloads: [payload("A", snapshot(12, fetchedAt: now))], revised: true)
        history.record(payloads: [payload("A", snapshot(10, fetchedAt: now))], revised: true)
        #expect(history.samples(instanceID: key, windowID: "session") == [UsageSample(at: now, percent: 10)])
        var direct = UsageHistory()
        let first = direct.recordMeasurement(snapshot(10, fetchedAt: now), revised: true)
        let sameInstant = direct.recordMeasurement(snapshot(12, fetchedAt: now), revised: true)
        let later = direct.recordMeasurement(snapshot(12, fetchedAt: now.addingTimeInterval(0.4)), revised: true)
        #expect(first)
        #expect(!sameInstant)
        #expect(later)
    }

    /// Two Macs reporting the same instance keep separate series; one Mac's newer reading never blocks the other's.
    @Test func twoMacsKeepSeparateSeries() {
        var history = UsageHistory()
        history.record(payloads: [payload("A", snapshot(10, fetchedAt: now.addingTimeInterval(600))),
                                  payload("B", snapshot(70, fetchedAt: now))], revised: true)
        history.record(payloads: [payload("A", snapshot(10, fetchedAt: now.addingTimeInterval(600))),
                                  payload("B", snapshot(72, fetchedAt: now.addingTimeInterval(300)))], revised: true)
        let a = UsageHistory.instanceID(deviceID: "A", instanceID: "claude")
        let b = UsageHistory.instanceID(deviceID: "B", instanceID: "claude")
        #expect(history.samples(instanceID: a, windowID: "session").map(\.percent) == [10])
        #expect(history.samples(instanceID: b, windowID: "session").map(\.percent) == [70, 72])
    }

    /// A window without a known length (model limit) cannot use its start to split cycles: a reset that moves by more
    /// than two minutes starts a new series, drift within two minutes does not.
    @Test func rolloverStartsANewSeries() {
        func model(_ percent: Double, at date: Date, reset: Date) -> UsageSnapshot {
            UsageSnapshot(provider: .codex, account: nil, plan: nil, windows: [
                UsageWindow(id: "spark", kind: .model, title: "Spark", usedPercent: percent, resetsAt: reset),
            ], fetchedAt: date, deviceName: "test")
        }
        let reset = now.addingTimeInterval(3_600)
        var history = UsageHistory()
        history.recordMeasurement(model(40, at: now, reset: reset), revised: true)
        history.recordMeasurement(model(42, at: now.addingTimeInterval(300), reset: reset.addingTimeInterval(90)), revised: true)
        #expect(history.samples(instanceID: "codex", windowID: "spark").map(\.percent) == [40, 42])
        // The provider moved the reset on by three hours: same numbers could belong to either cycle, so start over.
        history.recordMeasurement(model(43, at: now.addingTimeInterval(600), reset: reset.addingTimeInterval(3 * 3_600)), revised: true)
        #expect(history.samples(instanceID: "codex", windowID: "spark").map(\.percent) == [43])
        // Legacy acceptance keeps mixing them (no reset-sized drop): the flag is what changes it.
        var legacy = UsageHistory()
        legacy.recordMeasurement(model(40, at: now, reset: reset))
        legacy.recordMeasurement(model(43, at: now.addingTimeInterval(600), reset: reset.addingTimeInterval(3 * 3_600)))
        #expect(legacy.samples(instanceID: "codex", windowID: "spark").map(\.percent) == [40, 43])
    }

    /// First use of the revisioned file imports the old store's points and keeps the old file for rollback.
    @Test func fileMigrationImportsTheOldStore() throws {
        let legacyURL = tempURL(), url = tempURL()
        defer { try? FileManager.default.removeItem(at: legacyURL); try? FileManager.default.removeItem(at: url) }
        var old = UsageHistory()
        old.recordMeasurement(snapshot(10, fetchedAt: now))
        try old.save(to: legacyURL)
        let loaded = HistoryStore.load(from: url, legacyURL: legacyURL)
        #expect(loaded.outcome == .migrated)
        #expect(loaded.file.revision == 0)
        #expect(loaded.file.history.samples(instanceID: "claude", windowID: "session") == [UsageSample(at: now, percent: 10)])
        #expect(FileManager.default.fileExists(atPath: legacyURL.path))
        // Imported replay marks still reject the same measurement.
        var history = loaded.file.history
        let replayed = history.recordMeasurement(snapshot(10, fetchedAt: now), revised: true)
        #expect(!replayed)
    }

    /// Exact instants survive a save and load of the revisioned file (the old file keeps whole seconds).
    @Test func revisionedFileKeepsExactInstants() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var history = UsageHistory()
        history.recordMeasurement(snapshot(10, fetchedAt: now.addingTimeInterval(0.25)), revised: true)
        let written = try await HistoryStore(url: url).save(HistoryFile(revision: 1, history: history))
        #expect(written)
        let loaded = HistoryStore.load(from: url, legacyURL: nil)
        #expect(loaded.outcome == .loaded)
        #expect(loaded.file.history == history)
        var again = loaded.file.history
        let sameSecond = again.recordMeasurement(snapshot(11, fetchedAt: now.addingTimeInterval(0.75)), revised: true)
        #expect(sameSecond)
    }

    /// A writer holding an older revision — a late save of this one, or another process's — never replaces a newer file.
    @Test func staleWriterNeverReplacesANewerRevision() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var older = UsageHistory()
        older.recordMeasurement(snapshot(10, fetchedAt: now))
        var newer = older
        newer.recordMeasurement(snapshot(20, fetchedAt: now.addingTimeInterval(1_800)))
        let first = HistoryStore(url: url), second = HistoryStore(url: url)
        let newest = try await first.save(HistoryFile(revision: 2, history: newer))
        let late = try await first.save(HistoryFile(revision: 1, history: older))
        let otherWriter = try await second.save(HistoryFile(revision: 2, history: older))   // same revision, other store
        #expect(newest)
        #expect(!late)
        #expect(!otherWriter)
        #expect(HistoryStore.load(from: url, legacyURL: nil).file.history == newer)
        let next = try await second.save(HistoryFile(revision: 3, history: older))
        #expect(next)
        #expect(HistoryStore.load(from: url, legacyURL: nil).file.revision == 3)
    }

    /// No file at all is a fresh start; an unreadable one is reported and replaced by the next save, never fatal.
    @Test func missingOrUnreadableFile() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let missing = HistoryStore.load(from: url, legacyURL: tempURL())
        #expect(missing.outcome == .missing)
        #expect(missing.file.history == UsageHistory())
        #expect(missing.diagnostic == nil)
        try Data("{ not json".utf8).write(to: url)
        let broken = HistoryStore.load(from: url, legacyURL: nil)
        guard case .unreadable = broken.outcome else { Issue.record("expected unreadable"); return }
        #expect(broken.diagnostic != nil)
        #expect(broken.file.history == UsageHistory())
        let replaced = try await HistoryStore(url: url).save(HistoryFile(revision: 1, history: UsageHistory()))
        #expect(replaced)
        #expect(HistoryStore.load(from: url, legacyURL: nil).outcome == .loaded)
    }

    /// A one-point correction stays a raw observation; a reset-sized drop starts the series again.
    @Test func correctionKeepsDipsAndBreaksOnResetSizedDrops() {
        var history = UsageHistory()
        history.recordMeasurement(snapshot(50, fetchedAt: now), revised: true)
        history.recordMeasurement(snapshot(49, fetchedAt: now.addingTimeInterval(300)), revised: true)
        #expect(history.samples(instanceID: "claude", windowID: "session").map(\.percent) == [50, 49])
        history.recordMeasurement(snapshot(40, fetchedAt: now.addingTimeInterval(600)), revised: true)
        #expect(history.samples(instanceID: "claude", windowID: "session").map(\.percent) == [40])
    }

    /// A capped credit line keeps a series of its own (percent of cap); a changed cap splits it. Balances and mirrors
    /// of a window never get one.
    @Test func capChangeSplitsTheSeries() {
        func spend(_ used: Double, cap: Double, at date: Date) -> UsageSnapshot {
            UsageSnapshot(provider: .cursor, account: nil, plan: nil, windows: [
                UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 3, resetsAt: now.addingTimeInterval(86_400)),
            ], credits: [
                UsageCredits(id: "od", title: "On-demand", used: used, limit: cap, resetsAt: now.addingTimeInterval(86_400), role: .cappedBudget),
                UsageCredits(id: "plan", title: "Included", used: 0.6, limit: 20, role: .includedMirror),
                UsageCredits(id: "bal", title: "Balance", used: 0, limit: 10, role: .balance),
            ], fetchedAt: date, deviceName: "test")
        }
        var history = UsageHistory()
        history.recordMeasurement(spend(4, cap: 20, at: now), revised: true)
        history.recordMeasurement(spend(5, cap: 20, at: now.addingTimeInterval(300)), revised: true)
        let od = UsageHistory.creditKey(instanceID: "cursor", creditID: "od")
        #expect(history.samples[od]?.map(\.percent) == [20, 25])
        history.recordMeasurement(spend(5, cap: 40, at: now.addingTimeInterval(600)), revised: true)
        #expect(history.samples[od]?.map(\.percent) == [12.5])
        #expect(history.samples[UsageHistory.creditKey(instanceID: "cursor", creditID: "bal")] == nil)
        #expect(UsageHistory.seriesKeys(for: spend(5, cap: 40, at: now)) == ["cursor/plan", od])
    }

    /// Inactive series age out after eight days unless still reported; series still reported stay.
    @Test func pruningDropsOnlyInactiveSeries() {
        var history = UsageHistory()
        history.recordMeasurement(snapshot(10, fetchedAt: now), revised: true)
        history.recordMeasurement(snapshot(10, fetchedAt: now, instanceID: "claude:work"), revised: true)
        history.prune(keeping: ["claude/session"], now: now.addingTimeInterval(86_400))
        #expect(history.samples.count == 2)
        history.prune(keeping: ["claude/session"], now: now.addingTimeInterval(9 * 86_400))
        #expect(Set(history.samples.keys) == ["claude/session"])
        // The dropped instance's replay marks go with it: a measurement at its old time is accepted again.
        let returned = history.recordMeasurement(snapshot(10, fetchedAt: now, instanceID: "claude:work"), revised: true)
        #expect(returned)
    }

    /// Replay identity includes credits: a credits-only Codex balance going 10 → 9 within one second is a new reading.
    /// A file written before credits were part of the identity still rejects the replay of its own reading.
    @Test func creditsAreTheReadingOfACreditsOnlySnapshot() throws {
        func balance(_ left: Double, at offset: TimeInterval) -> UsageSnapshot {
            UsageSnapshot(provider: .codex, account: nil, plan: nil, windows: [], credits: [
                UsageCredits(id: "balance", title: "Credit balance", used: 0, limit: left, currency: UsageCredits.creditUnit, role: .balance),
            ], fetchedAt: now.addingTimeInterval(offset), deviceName: "test")
        }
        var history = UsageHistory()
        let ten = history.recordMeasurement(balance(10, at: 0.1))
        let nine = history.recordMeasurement(balance(9, at: 0.8))
        let replay = history.recordMeasurement(balance(9, at: 0.8))
        #expect(ten)
        #expect(nine)
        #expect(!replay)

        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"samples":{},"measuredAt":{"codex":"2025-01-01T00:00:00Z"},"lastReading":{"codex":[]}}"#.utf8).write(to: url)
        var legacy = UsageHistory.load(from: url)
        let oldReplay = legacy.recordMeasurement(balance(9, at: 0.5))
        let nextSecond = legacy.recordMeasurement(balance(9, at: 1.2))
        #expect(!oldReplay)
        #expect(nextSecond)
    }

    /// Codex primary and secondary windows without a length both arrive as "session": each keeps its own series, the
    /// first under the plain key (old files, picks), the second as "session#2". Picks still name the window id.
    @Test func windowsSharingAnIDNeverShareASeries() {
        func codex(_ primary: Double, _ secondary: Double, at offset: TimeInterval) -> UsageSnapshot {
            let reset = now.addingTimeInterval(4 * 3_600)
            return UsageSnapshot(provider: .codex, account: nil, plan: nil, windows: [
                UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: primary, resetsAt: reset),
                UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: secondary, resetsAt: reset),
            ], fetchedAt: now.addingTimeInterval(offset), deviceName: "test")
        }
        var history = UsageHistory()
        history.recordMeasurement(codex(10, 60, at: 0))
        history.recordMeasurement(codex(12, 61, at: 600))
        let snap = codex(12, 61, at: 600)
        #expect(UsageHistory.keys(for: snap) == ["codex/session", "codex/session#2"])
        #expect(history.samples(instanceID: "codex", windowID: "session").map(\.percent) == [10, 12])
        #expect(history.samples(instanceID: "codex", windowID: "session#2").map(\.percent) == [60, 61])
        #expect(history.samples(for: snap.windows[1], in: snap).map(\.percent) == [60, 61])
        #expect(snap.reportedWindowID("session") == "session")
        // Each window forecasts from its own series: 2 vs 1 point in ten minutes.
        let first = history.forecast(for: snap.windows[0], in: snap, now: snap.fetchedAt)
        let second = history.forecast(for: snap.windows[1], in: snap, now: snap.fetchedAt)
        #expect(abs((first?.ratePerHour ?? 0) - 12) < 0.001)
        #expect(abs((second?.ratePerHour ?? 0) - 6) < 0.001)
    }

    /// The tab bar's minute clock sleeps to the next whole minute.
    @Test func secondsToNextMinute() {
        #expect(now.secondsToNextMinute == 60)
        #expect(now.addingTimeInterval(15).secondsToNextMinute == 45)
        #expect(now.addingTimeInterval(59.5).secondsToNextMinute == 0.5)
        #expect(Date(timeIntervalSinceReferenceDate: -15).secondsToNextMinute == 15)
    }
}
