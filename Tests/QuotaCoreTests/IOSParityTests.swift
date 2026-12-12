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

    /// Two transfers with the same measurement time are one observation: repeated reads never add a point, a different
    /// reading at that instant (the transport keeps whole seconds) replaces it, and an older one is ignored.
    @Test func duplicateTimestampsAreOneObservation() {
        var history = UsageHistory()
        let key = UsageHistory.instanceID(deviceID: "A", instanceID: "claude")
        history.record(payloads: [payload("A", snapshot(10, fetchedAt: now))], revised: true)
        history.record(payloads: [payload("A", snapshot(12, fetchedAt: now))], revised: true)
        history.record(payloads: [payload("A", snapshot(10, fetchedAt: now))], revised: true)
        #expect(history.samples(instanceID: key, windowID: "session") == [UsageSample(at: now, percent: 10)])
        var direct = UsageHistory()
        let first = direct.recordMeasurement(snapshot(10, fetchedAt: now), revised: true)
        let replay = direct.recordMeasurement(snapshot(10, fetchedAt: now), revised: true)
        let sameInstant = direct.recordMeasurement(snapshot(12, fetchedAt: now), revised: true)
        let later = direct.recordMeasurement(snapshot(12, fetchedAt: now.addingTimeInterval(0.4)), revised: true)
        let older = direct.recordMeasurement(snapshot(14, fetchedAt: now.addingTimeInterval(-1)), revised: true)
        #expect(first)
        #expect(!replay)
        #expect(sameInstant)                                   // a different reading: accepted, still one point
        #expect(later)
        #expect(!older)
        #expect(direct.samples(instanceID: "claude", windowID: "session") == [UsageSample(at: now, percent: 12)])
    }

    /// Revised acceptance uses the same replay identity as legacy, credits included: a credits-only Codex balance
    /// moving 10 → 9 within one transported second is a new reading; the same balance again is a replay.
    @Test func revisedReplayIdentityIncludesCredits() {
        func balance(_ left: Double) -> UsageSnapshot {
            UsageSnapshot(provider: .codex, account: nil, plan: nil, windows: [], credits: [
                UsageCredits(id: "balance", title: "Credit balance", used: 0, limit: left, currency: UsageCredits.creditUnit, role: .balance),
            ], fetchedAt: now, deviceName: "test")
        }
        var history = UsageHistory()
        let ten = history.recordMeasurement(balance(10), revised: true)
        let nine = history.recordMeasurement(balance(9), revised: true)
        let replay = history.recordMeasurement(balance(9), revised: true)
        #expect(ten)
        #expect(nine)
        #expect(!replay)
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

    /// First use of the revisioned file keeps the old file for rollback but imports none of its points: the old store
    /// never recorded the login, so no series is unambiguous (§5.3 "otherwise warm up anew"). Its replay marks carry over.
    @Test func fileMigrationKeepsTheOldStoreAndWarmsUpAnew() throws {
        let legacyURL = tempURL(), url = tempURL()
        defer { try? FileManager.default.removeItem(at: legacyURL); try? FileManager.default.removeItem(at: url) }
        var old = UsageHistory()
        old.recordMeasurement(snapshot(10, fetchedAt: now))
        try old.save(to: legacyURL)
        let loaded = HistoryStore.load(from: url, legacyURL: legacyURL)
        #expect(loaded.outcome == .migrated)
        #expect(loaded.file.revision == 0)
        #expect(loaded.file.history.samples.isEmpty)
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

    /// Two writers saving at the same time (two stores, as two processes would): check and write are one step under the
    /// file lock, so whatever the interleaving the newest revision is what stays on disk.
    @Test func concurrentWritersKeepTheNewestRevision() async throws {
        for round in 0..<20 {
            let url = tempURL()
            defer {
                try? FileManager.default.removeItem(at: url)
                try? FileManager.default.removeItem(atPath: url.path + ".lock")
            }
            let a = HistoryStore(url: url), b = HistoryStore(url: url)
            _ = try await a.save(HistoryFile(revision: 1, history: UsageHistory()))
            async let high = b.save(HistoryFile(revision: 3, history: UsageHistory()))
            async let low = a.save(HistoryFile(revision: 2, history: UsageHistory()))
            let (wroteHigh, _) = try await (high, low)
            #expect(wroteHigh, "round \(round)")
            #expect(HistoryStore.load(from: url, legacyURL: nil).file.revision == 3, "round \(round)")
        }
    }

    /// A file of a newer format (a newer QuotaVadis wrote it) is read as unusable and never overwritten.
    @Test func newerFormatIsNeverOverwritten() async throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(atPath: url.path + ".lock") }
        let newer = #"{"format":3,"revision":7,"history":{"samples":{}},"futureField":true}"#
        try Data(newer.utf8).write(to: url)
        let loaded = HistoryStore.load(from: url, legacyURL: nil)
        guard case .unreadable = loaded.outcome else { Issue.record("expected unreadable"); return }
        await #expect(throws: HistoryStore.SaveError.newerFormat) {
            try await HistoryStore(url: url).save(HistoryFile(revision: loaded.file.revision + 1, history: UsageHistory()))
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == newer)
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
        #expect(history.unexplainedBreak(for: "claude/session") == nil)
        history.recordMeasurement(snapshot(40, fetchedAt: now.addingTimeInterval(600)), revised: true)
        #expect(history.samples(instanceID: "claude", windowID: "session").map(\.percent) == [40])
        // Same reset, so the drop is unexplained: recorded for the estimator (no start-based average this cycle).
        #expect(history.unexplainedBreak(for: "claude/session") == now.addingTimeInterval(600))
    }

    /// Another login of the same instance never inherits the previous account's series (§4.3 "login generation").
    @Test func anotherLoginStartsANewSeries() {
        func signedIn(_ account: String, _ percent: Double, at offset: TimeInterval) -> UsageSnapshot {
            var s = snapshot(percent, fetchedAt: now.addingTimeInterval(offset))
            s.account = account
            return s
        }
        var history = UsageHistory()
        history.recordMeasurement(signedIn("a@example.com", 30, at: 0), revised: true)
        history.recordMeasurement(signedIn("a@example.com", 32, at: 300), revised: true)
        history.recordMeasurement(signedIn("b@example.com", 5, at: 600), revised: true)
        #expect(history.samples(instanceID: "claude", windowID: "session").map(\.percent) == [5])
        #expect(history.unexplainedBreak(for: "claude/session") == nil)      // its own window start is real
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
        // Same reset: the cycle start no longer explains the new percent, so no start-based average (§4.7).
        #expect(history.unexplainedBreak(for: od) == now.addingTimeInterval(600))
        #expect(history.samples[UsageHistory.creditKey(instanceID: "cursor", creditID: "bal")] == nil)
        #expect(UsageHistory.seriesKeys(for: spend(5, cap: 40, at: now)) == ["cursor/plan", od])
    }

    /// A changed unit (currency) with the same cap is another amount: the series splits.
    @Test func currencyChangeSplitsTheSeries() {
        func spend(_ used: Double, currency: String, at offset: TimeInterval) -> UsageSnapshot {
            UsageSnapshot(provider: .codex, account: nil, plan: nil, windows: [], credits: [
                UsageCredits(id: "monthly", title: "Monthly", used: used, limit: 100, currency: currency,
                             resetsAt: now.addingTimeInterval(86_400), role: .cappedBudget),
            ], fetchedAt: now.addingTimeInterval(offset), deviceName: "test")
        }
        var history = UsageHistory()
        history.recordMeasurement(spend(10, currency: "USD", at: 0), revised: true)
        history.recordMeasurement(spend(11, currency: "USD", at: 300), revised: true)
        history.recordMeasurement(spend(12, currency: UsageCredits.creditUnit, at: 600), revised: true)
        #expect(history.samples[UsageHistory.creditKey(instanceID: "codex", creditID: "monthly")]?.map(\.percent) == [12])
    }

    /// A Codex workspace budget "monthly" and a 30-day window also called "monthly" are two limits: a matching id is
    /// no mirror. Only a role says so (or, for older payloads without one, the id still does).
    @Test func budgetSharingAWindowIDIsStillALimit() {
        let reset = now.addingTimeInterval(20 * 86_400)
        var snap = UsageSnapshot(provider: .codex, account: nil, plan: nil, windows: [
            UsageWindow(id: "monthly", kind: .monthly, title: "Monthly", usedPercent: 40, resetsAt: reset, windowSeconds: 30 * 86_400),
        ], credits: [
            UsageCredits(id: "monthly", title: "Monthly credits", used: 300, limit: 1_000, currency: UsageCredits.creditUnit,
                         resetsAt: reset, role: .cappedBudget),
        ], fetchedAt: now, deviceName: "test")
        #expect(UsageHistory.seriesKeys(for: snap) == ["codex/monthly", "codex/credit:monthly"])
        snap.credits[0].role = nil
        #expect(UsageHistory.seriesKeys(for: snap) == ["codex/monthly"])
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

    /// Codex primary and secondary windows without a length both arrive as "session": each keeps its own series, keyed
    /// by its reset within the group ("session#reset1of2", "session#reset2of2"), not by its position. Picks still name
    /// the window id.
    @Test func windowsSharingAnIDNeverShareASeries() {
        let sessionReset = now.addingTimeInterval(4 * 3_600), laterReset = now.addingTimeInterval(4.5 * 3_600)
        func window(_ used: Double, _ reset: Date) -> UsageWindow {
            UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: used, resetsAt: reset)
        }
        func codex(_ windows: [UsageWindow], at offset: TimeInterval) -> UsageSnapshot {
            UsageSnapshot(provider: .codex, account: nil, plan: nil, windows: windows,
                          fetchedAt: now.addingTimeInterval(offset), deviceName: "test")
        }
        var history = UsageHistory()
        history.recordMeasurement(codex([window(10, sessionReset), window(60, laterReset)], at: 0))
        // The provider swaps the order: each series still follows its own limit.
        let snap = codex([window(61, laterReset), window(12, sessionReset)], at: 600)
        history.recordMeasurement(snap)
        #expect(UsageHistory.keys(for: snap) == ["codex/session#reset2of2", "codex/session#reset1of2"])
        #expect(history.samples(instanceID: "codex", windowID: "session#reset1of2").map(\.percent) == [10, 12])
        #expect(history.samples(instanceID: "codex", windowID: "session#reset2of2").map(\.percent) == [60, 61])
        #expect(history.samples(for: snap.windows[0], in: snap).map(\.percent) == [60, 61])
        #expect(snap.reportedWindowID("session") == "session")
        // Each window forecasts from its own series: 2 vs 1 point in ten minutes.
        let session = history.forecast(for: snap.windows[1], in: snap, now: snap.fetchedAt)
        let later = history.forecast(for: snap.windows[0], in: snap, now: snap.fetchedAt)
        #expect(abs((session?.ratePerHour ?? 0) - 12) < 0.001)
        #expect(abs((later?.ratePerHour ?? 0) - 6) < 0.001)
    }

    /// Order is low trust (§5.1): when one of two same-id windows disappears, the other keeps no one's history, and
    /// when it comes back neither inherits the earlier series. Windows whose resets cannot be told apart get no series.
    @Test func sameIDWindowsNeverInheritAnotherSeries() {
        let sessionReset = now.addingTimeInterval(4 * 3_600), laterReset = now.addingTimeInterval(4.5 * 3_600)
        func window(_ used: Double, _ reset: Date) -> UsageWindow {
            UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: used, resetsAt: reset)
        }
        func codex(_ windows: [UsageWindow], at offset: TimeInterval) -> UsageSnapshot {
            UsageSnapshot(provider: .codex, account: nil, plan: nil, windows: windows,
                          fetchedAt: now.addingTimeInterval(offset), deviceName: "test")
        }
        for revised in [false, true] {
            var history = UsageHistory()
            history.recordMeasurement(codex([window(5, laterReset)], at: -600), revised: revised)
            history.recordMeasurement(codex([window(10, sessionReset), window(60, laterReset)], at: 0), revised: revised)
            // The plain key's series is gone once the id became a group.
            #expect(history.samples(instanceID: "codex", windowID: "session").isEmpty)
            history.recordMeasurement(codex([window(12, sessionReset), window(61, laterReset)], at: 600), revised: revised)
            // The session disappears: the later one is alone, under the plain key, with no borrowed samples.
            let alone = codex([window(62, laterReset)], at: 1_200)
            history.recordMeasurement(alone, revised: revised)
            #expect(UsageHistory.keys(for: alone) == ["codex/session"])
            #expect(history.samples(for: alone.windows[0], in: alone).map(\.percent) == [62])
            #expect(history.samples(instanceID: "codex", windowID: "session#reset1of2").isEmpty)
            // Back to two: neither inherits the group's earlier series.
            let again = codex([window(14, sessionReset), window(63, laterReset)], at: 1_800)
            history.recordMeasurement(again, revised: revised)
            #expect(history.samples(for: again.windows[0], in: again).map(\.percent) == [14])
            #expect(history.samples(for: again.windows[1], in: again).map(\.percent) == [63])
            // Same reset (within two minutes): the group cannot be told apart, so no member keeps a series.
            let twins = codex([window(70, sessionReset), window(20, sessionReset.addingTimeInterval(60))], at: 2_400)
            history.recordMeasurement(twins, revised: revised)
            #expect(UsageHistory.keys(for: twins) == ["codex/session#ambiguous1of2", "codex/session#ambiguous2of2"])
            #expect(history.samples(for: twins.windows[0], in: twins).isEmpty)
            #expect(history.samples(for: twins.windows[1], in: twins).isEmpty)
            // Equal in every field: ambiguous too.
            let equal = codex([window(70, sessionReset), window(70, sessionReset)], at: 3_000)
            #expect(UsageHistory.key(for: equal.windows[0], in: equal) == "codex/session#ambiguous")
        }
    }

    /// The tab bar's minute clock sleeps to the next whole minute.
    @Test func secondsToNextMinute() {
        #expect(now.secondsToNextMinute == 60)
        #expect(now.addingTimeInterval(15).secondsToNextMinute == 45)
        #expect(now.addingTimeInterval(59.5).secondsToNextMinute == 0.5)
        #expect(Date(timeIntervalSinceReferenceDate: -15).secondsToNextMinute == 15)
    }
}

// MARK: - Companion (phase D1): the Mac's assessment on the phone, which Mac, failed reads, picks per Mac

extension IOSParityTests {
    private static let gmt: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "GMT")!
        return c
    }()

    /// A Mac's Session reading rising 11.7% → 97% over the last hour of a 5-hour window that resets 36 min after the
    /// last reading, assessed at the last two readings as a running Mac does: confirmed likely. `shares` attaches the
    /// Mac's evidence (B4) to the payload.
    private func workMac(shares: Bool, at t: Date, deviceID: String = "work") -> DevicePayload {
        let reset = t.addingTimeInterval(36 * 60)
        func reading(_ used: Double, at date: Date) -> UsageSnapshot {
            UsageSnapshot(provider: .claude, account: "a", plan: nil, windows: [
                UsageWindow(id: "five_hour", kind: .session, title: "Session", usedPercent: used, resetsAt: reset,
                            windowSeconds: 5 * 3_600),
            ], fetchedAt: date, deviceName: "Work Mac")
        }
        var history = UsageHistory()
        var states: [LimitID: RiskState] = [:]
        var frame = AssessmentFrame(limits: [], states: [:])
        var last = reading(0, at: t)
        for i in 0...12 {
            let date = t.addingTimeInterval(Double(i - 12) * 300)
            last = reading(11.7 + (97 - 11.7) * Double(i) / 12, at: date)
            history.recordMeasurement(last, revised: true)
            guard i >= 11 else { continue }
            let input = MeasurementInput(snapshot: last, name: "Claude Code", failed: false,
                                         staleAt: MeasurementPolicy.staleAt(measuredAt: date, interval: 300))
            frame = AssessmentEngine.ingest([input], deviceID: deviceID, history: history, previous: states, calendar: Self.gmt)
            states = frame.states
        }
        var payload = DevicePayload(deviceID: deviceID, deviceName: "Work Mac", snapshots: [last], costs: [],
                                    providerStatuses: [ProviderSyncStatus(instanceID: "claude", provider: .claude, state: .fresh(last),
                                                                          lastAttemptAt: t, refreshInterval: 300)],
                                    updatedAt: t)
        payload.limitEvidence = EvidenceEnvelope.publishable(frame: frame, for: payload, shareEvidence: shares, syncEnabled: true)
        return payload
    }

    private func spoken(_ entry: DisplayFrame.Entry, at date: Date) -> LimitPresentation {
        LimitPresentation(entry, now: date, calendar: Self.gmt, locale: Locale(identifier: "en_US_POSIX"))
    }

    @Test func companionTakesTheMacsMatchedEvidence() throws {
        let mac = workMac(shares: true, at: now)
        #expect(mac.limitEvidence?.entries.isEmpty == false)
        let display = AssessmentEngine.companion(mac, now: now, calendar: Self.gmt).display(at: now)
        let entry = try #require(display.ranked.first)
        // The Mac confirmed it, so the phone says likely too, with the Mac's crossing and the Mac's device in the id.
        #expect(entry.severity == .likely)
        #expect(entry.crossing != nil)
        #expect(entry.limit.evidence?.isLocal == false)
        #expect(entry.id == LimitID(deviceID: "work", instanceID: "claude", sourceID: "five_hour"))
        #expect(display.urgentCount == 1)
        #expect(display.badge(placement: .bottom) == 1)
        #expect(display.badge(placement: .hidden) == nil)
        let p = spoken(entry, at: now)
        #expect(p.status?.hasPrefix("Likely full around") == true)
        #expect(p.accessibilityLabel.hasPrefix("Claude Code, Session. 97 percent used. 3 percent left."))
        #expect(p.accessibilityLabel.contains("Likely full around"))
    }

    /// E3-fix3 #5: a phone 90 s behind the Mac seeds with a frame built at the seed instant, so the Mac's confirmed
    /// warning is marked handled and the next new reading does not announce it again.
    @Test func seedFromAMacSlightlyAheadMarksItsConfirmedWarning() {
        let mac = workMac(shares: true, at: now)
        let phone = now.addingTimeInterval(-90)
        let instant = QuotaAlertEngine.seedInstant(snapshots: mac.snapshots, now: phone)
        #expect(instant == now)
        // Built at the phone's own clock, the Mac's evidence is not taken yet: only a local estimate.
        #expect(AssessmentEngine.companion(mac, now: phone, calendar: Self.gmt).limits.first?.evidence?.isLocal == true)
        var engine = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false, notifyForecast: true)
        engine.seed(snapshots: mac.snapshots, frame: AssessmentEngine.companion(mac, now: instant, calendar: Self.gmt), now: phone)
        #expect(engine.forecastHandled.keys.contains { $0.hasSuffix("#likely") })
    }

    @Test func companionWithoutEvidenceIsALocalEstimateNeverRed() throws {
        // An older Mac (or evidence kept local): the same reading, assessed on the phone from the reading alone.
        let mac = workMac(shares: false, at: now)
        #expect(mac.limitEvidence == nil)
        let display = AssessmentEngine.companion(mac, now: now, calendar: Self.gmt).display(at: now)
        let entry = try #require(display.ranked.first)
        #expect(entry.limit.evidence?.isLocal == true)
        #expect(entry.limit.evidence?.recentPerHour == nil)
        #expect(entry.severity == .watch)
        #expect(display.urgentCount == 0)
        let p = spoken(entry, at: now)
        #expect(p.tone == .watch)
        #expect(p.statusNotes.contains { $0.hasSuffix("local estimate") })
        // VoiceOver: one grouped reading, units in words, the local basis spoken.
        #expect(p.accessibilityLabel.hasPrefix("Claude Code, Session. 97 percent used. 3 percent left."))
        #expect(p.accessibilityLabel.contains("local estimate"))
        #expect(!p.accessibilityLabel.contains("%"))
        #expect(!p.accessibilityLabel.contains("~"))
        #expect(!p.accessibilityLabel.contains(" · "))
    }

    @Test func localEstimateIsLabelledOnTheCardAndInTheExplanation() throws {
        // 20% of a weekly window two days in: within estimate, labelled local.
        let reset = now.addingTimeInterval(5 * 86_400)
        let snapshot = UsageSnapshot(provider: .codex, account: "a", plan: nil, windows: [
            UsageWindow(id: "weekly", kind: .weekly, title: "Weekly", usedPercent: 20, resetsAt: reset, windowSeconds: 7 * 86_400),
        ], fetchedAt: now, deviceName: "Mac")
        let mac = DevicePayload(deviceID: "m", deviceName: "Mac", snapshots: [snapshot], costs: [], updatedAt: now)
        let entry = try #require(AssessmentEngine.companion(mac, now: now, calendar: Self.gmt).display(at: now).ranked.first)
        #expect(entry.severity == .within)
        let p = spoken(entry, at: now)
        #expect(p.estimate?.detail?.hasPrefix("Local estimate · Window avg") == true)
        #expect(p.compactEstimate == "~70% · local 7d avg")
        #expect(p.accessibilityLabel.contains("Local estimate"))
        let x = EstimateExplanation(entry, now: now, calendar: Self.gmt, locale: Locale(identifier: "en_US_POSIX"))
        #expect(x.notes.contains { $0.hasPrefix("Local estimate:") })
    }

    @Test func sceneResumePausesAnAgedReadingInsteadOfPredicting() throws {
        let mac = workMac(shares: true, at: now)
        // Back in the foreground 20 min later: past the Mac's 15 min deadline, before the reset.
        let later = now.addingTimeInterval(20 * 60)
        let display = AssessmentEngine.companion(mac, now: later, calendar: Self.gmt).display(at: later)
        #expect(display.ranked.isEmpty)
        #expect(display.unavailable.count == 1)
        #expect(display.urgentCount == 0)
        #expect(display.headline == .checkReadings)
        let p = spoken(try #require(display.unavailable.first), at: later)
        #expect(p.state == .unavailable)
        #expect(p.usedText == "97% then")
        #expect(p.marker == nil && p.estimate == nil && p.scenario == nil)
    }

    @Test func minuteBoundaryFlipsAtTheDeadlineItself() {
        // No status from the Mac: the minimum 15 min deadline, a whole minute like the tab bar's clock.
        let mac = DevicePayload(deviceID: "m", deviceName: "Mac", snapshots: [snapshot(40, fetchedAt: now)], costs: [], updatedAt: now)
        let deadline = now.addingTimeInterval(ProviderSyncStatus.minimumStaleAfter)
        #expect(deadline.secondsToNextMinute == 60)
        let before = deadline.addingTimeInterval(-60)
        #expect(AssessmentEngine.companion(mac, now: before).display(at: before).ranked.count == 1)
        let at = AssessmentEngine.companion(mac, now: deadline).display(at: deadline)
        #expect(at.ranked.isEmpty)
        #expect(at.unavailable.first?.reason == .stale)
    }

    @Test func failedAndUnreadInstancesAreNeverAllClear() {
        var failed = snapshot(10, fetchedAt: now)
        failed.instanceID = "claude"
        let mac = DevicePayload(deviceID: "m", deviceName: "Mac", snapshots: [failed], costs: [], providerStatuses: [
            ProviderSyncStatus(instanceID: "claude", provider: .claude, state: .failed(.rateLimited, last: failed), lastAttemptAt: now),
            ProviderSyncStatus(instanceID: "codex", provider: .codex, state: .failed(.notLoggedIn, last: nil), lastAttemptAt: now),
            ProviderSyncStatus(instanceID: "cursor", provider: .cursor, state: .unavailable, lastAttemptAt: now),
        ], updatedAt: now)
        #expect(mac.unreadInstances(now: now) == ["codex"] as [String])
        let display = AssessmentEngine.companion(mac, now: now).display(at: now)
        // The cached reading is shown dated, with no estimate; the unread one counts as unknown; Cursor, not installed, not at all.
        #expect(display.ranked.isEmpty)
        #expect(display.unavailable.first?.reason == .failed)
        #expect(display.unavailable.first?.limit.evidence == nil)
        #expect(display.counts.unavailable == 2)
        #expect(!display.allClear)
    }

    @Test func failedReadKeepsTheLastDevicesConfirmedEmptyClearsThem() {
        let work = workMac(shares: false, at: now)
        var read = CompanionRead(cached: [work])
        #expect(read.outcome == .notYet && !read.isConfirmed)

        read.fail("The request timed out.")
        #expect(read.devices == [work])
        #expect(read.failure == "The request timed out.")
        #expect(!read.isConfirmed)

        // iCloud answered, but no record decoded: a failure too, the cache stays.
        let skipped = read.apply(fetched: [], warning: "Could not read Work Mac. Update QuotaVadis on this device.")
        #expect(!skipped)
        #expect(read.devices == [work])
        #expect(read.failure != nil)

        let same = read.apply(fetched: [work], warning: nil)
        #expect(!same)
        #expect(read.outcome == .loaded && read.isConfirmed && read.failure == nil)

        // Only a confirmed empty read clears, once.
        let cleared = read.apply(fetched: [], warning: nil)
        #expect(cleared)
        #expect(read.devices.isEmpty)
        #expect(read.outcome == .confirmedEmpty && read.isConfirmed)
        let again = read.apply(fetched: [], warning: nil)
        #expect(!again)
    }

    @Test func deviceSwitchKeepsPicksAlertsAndSelectionPerMac() {
        let work = workMac(shares: false, at: now, deviceID: "work")
        var home = workMac(shares: false, at: now.addingTimeInterval(-60), deviceID: "home")
        home.deviceName = "Home Mac"

        // Picks: the pre-0.7 pick is copied to a Mac on first use and stays the fallback elsewhere.
        var picks = MainBarPicks(legacy: ["claude": "seven_day"])
        #expect(picks.pick(device: "home", instance: "claude") == "seven_day")
        let copied = picks.migrate(work), copiedAgain = picks.migrate(work)
        #expect(copied && !copiedAgain)
        #expect(picks.scoped == ["work|claude": "seven_day"] as [String: String])
        picks.set(nil, device: "home", instance: "claude")
        #expect(picks.pick(device: "home", instance: "claude") == nil)
        #expect(picks.pick(device: "work", instance: "claude") == "seven_day")
        #expect(picks.pick(device: "other", instance: "claude") == "seven_day")
        picks.set("five_hour", device: "work", instance: "claude")
        #expect(picks.pick(device: "work", instance: "claude") == "five_hour")
        let homeCopied = picks.migrate(home)
        #expect(!homeCopied)

        // Selection: no choice shows the newest; a choice shows that Mac; a missing choice shows another, but
        // notifications and widgets wait for an explicit pick.
        let devices = [work, home]
        #expect(CompanionSelection(devices: devices, selectedID: nil).confirmed?.deviceID == "work")
        let chosen = CompanionSelection(devices: devices, selectedID: "home")
        #expect(chosen.shown?.deviceID == "home" && chosen.confirmed?.deviceID == "home" && !chosen.selectionMissing)
        let missing = CompanionSelection(devices: devices, selectedID: "office")
        #expect(missing.shown?.deviceID == "work")
        #expect(missing.confirmed == nil && missing.selectionMissing)
        // The picker marks no Mac while the choice is missing, so picking the one on screen is a real choice.
        #expect(missing.pickedID == nil && chosen.pickedID == "home")
        // The "Choose a Mac…" placeholder (nil) a picker shows while the choice is missing writes nothing: the
        // missing choice stays and nothing is confirmed until the user picks a Mac.
        let untouched = CompanionSelection.choice(afterPicking: missing.pickedID, saved: "office")
        #expect(untouched == "office")
        #expect(CompanionSelection(devices: devices, selectedID: untouched).confirmed == nil)
        let picked = CompanionSelection.choice(afterPicking: "work", saved: "office")
        #expect(CompanionSelection(devices: devices, selectedID: picked).confirmed?.deviceID == "work")
        #expect(missing.missingNotice(selectedName: "Office Mac") == "Office Mac is not sharing right now. Showing Work Mac.")
        #expect(chosen.missingNotice(selectedName: "Home Mac") == nil)
        #expect(CompanionSelection(devices: [], selectedID: "office").confirmed == nil)

        // Alerts: the first evaluation of a Mac is seeded, not sent.
        #expect(CompanionSelection.seedsAlerts(lastAlertedDeviceID: nil, device: work))
        #expect(CompanionSelection.seedsAlerts(lastAlertedDeviceID: "work", device: home))
        #expect(!CompanionSelection.seedsAlerts(lastAlertedDeviceID: "home", device: home))
        // Seeding starts over: a session the first Mac warned about, absent from the next Mac's first reading,
        // is no false reset when that Mac later reports it near empty; nor is its credit a jump.
        func claude(session: Double?, extra: Double?) -> UsageSnapshot {
            UsageSnapshot(provider: .claude, account: nil, plan: nil,
                          windows: session.map { [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: $0, resetsAt: nil)] } ?? [],
                          credits: extra.map { [UsageCredits(id: "extra", title: "Extra usage", used: $0, limit: nil)] } ?? [])
        }
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        _ = engine.evaluate(snapshots: [claude(session: 95, extra: 1)])
        #expect(!engine.warned.isEmpty)
        engine.seed(snapshots: [claude(session: nil, extra: 30)])
        #expect(engine.warned.isEmpty)
        #expect(engine.evaluate(snapshots: [claude(session: 5, extra: 30)]).isEmpty)

        // Each Mac's limits keep their own identity, so a summary jump or focus never lands on the other Mac.
        let ids = [work, home].flatMap { AssessmentEngine.companion($0, now: now).limits.map(\.id.deviceID) }
        #expect(ids == ["work", "home"] as [String])
    }
}
