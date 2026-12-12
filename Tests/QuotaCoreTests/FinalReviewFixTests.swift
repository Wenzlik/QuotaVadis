import Foundation
import Testing
@testable import QuotaCore

/// E3 final review fixes: each test fails if its finding comes back.
struct FinalReviewFixTests {
    private let t0 = AssessmentFixtures.date(2026, 12, 13, 0, 0)
    private var reset: Date { t0.addingTimeInterval(6 * 3_600) }
    private func at(_ offset: TimeInterval) -> Date { t0.addingTimeInterval(offset) }

    private func snap(_ used: Double, at offset: TimeInterval, reset: Date? = nil, credits: [UsageCredits] = [],
                      account: String = "a") -> UsageSnapshot {
        UsageSnapshot(provider: .claude, account: account, plan: nil,
                      windows: [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: used,
                                            resetsAt: reset ?? self.reset, windowSeconds: 18_000)],
                      credits: credits, fetchedAt: at(offset))
    }

    private func input(_ snapshot: UsageSnapshot) -> MeasurementInput {
        MeasurementInput(snapshot: snapshot, name: "Claude Code", failed: false, staleAt: snapshot.fetchedAt.addingTimeInterval(900))
    }

    /// 1: a finite reading beyond `Int` never crashes pace, alerts or the frame; a fetcher rejects it.
    @Test func hugeReadingDoesNotCrash() throws {
        let huge = snap(1e30, at: 3_600)
        #expect(huge.windows[0].pace(now: at(3_600)) == nil)
        #expect(throws: ProviderError.self) { try huge.validated() }
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        let alerts = engine.evaluate(snapshots: [huge], now: at(3_600))
        #expect(alerts.map(\.kind) == [.threshold])
        let frame = AssessmentEngine.ingest([input(huge)], deviceID: "mac", history: UsageHistory(), previous: [:])
        #expect(frame.limits.first?.pace == nil)
        _ = frame.limits.map { LimitPresentation(DisplayFrame.Entry($0, at: at(3_600)), now: at(3_600)) }
    }

    /// 8: a source named without a reading counts as unknown, so the summary is never "all clear".
    @Test func missingSourceIsNeverAllClear() {
        var s = snap(10, at: 3_600)
        s.sourceAvailability = ["g-none": .unavailable]
        let frame = AssessmentEngine.ingest([input(s)], deviceID: "mac", history: UsageHistory(), previous: [:])
        #expect(frame.missingSources == ["claude/g-none"])
        let display = frame.display(at: at(3_600))
        #expect(!display.allClear)
        #expect(display.counts.unavailable == 1)
        // A flagged source that still has its own (paused) reading is counted once, as that limit.
        s.sourceAvailability = ["session": .invalid]
        #expect(AssessmentEngine.missingSources([s]).isEmpty)
    }

    /// 11: 99.6% is not exhausted: the threshold says 99% and "<1% left", and paid growth does not claim an exhausted window.
    @Test func nearlyFullIsNotExhausted() {
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        let alert = engine.evaluate(snapshots: [snap(99.6, at: 0)], now: at(0)).first
        #expect(alert?.title == "Claude Code: Session at 99%")
        #expect(alert?.body.hasPrefix("<1% left") == true)
        let paid = { (used: Double) in [UsageCredits(id: "extra", title: "Extra usage", used: used, limit: nil, role: .paidMeter)] }
        var growth = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false)
        _ = growth.evaluate(snapshots: [snap(99.6, at: 0, credits: paid(1))], now: at(0))
        let grew = growth.evaluate(snapshots: [snap(99.6, at: 60, credits: paid(2))], now: at(60))
        #expect(grew.map(\.kind) == [.extraUsageUnexpected])
    }

    /// 4: a reading from a Mac clock ten minutes ahead raises nothing and does not hold back the next correct one.
    @Test func readingFromTheFutureIsNotEvaluated() {
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        _ = engine.evaluate(snapshots: [snap(50, at: 0)], now: at(0))
        #expect(engine.evaluate(snapshots: [snap(85, at: 600 + 600)], now: at(600)).isEmpty)
        #expect(!engine.warned.contains("claude/session"))
        #expect(engine.evaluate(snapshots: [snap(86, at: 900)], now: at(900)).map(\.kind) == [.threshold])
        // A future time saved by an older build is dropped instead of blocking readings.
        var restored = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        restored.measuredAt = ["claude": at(3_600)]
        #expect(restored.evaluate(snapshots: [snap(86, at: 900)], now: at(900)).map(\.kind) == [.threshold])
    }

    /// 5: another login under the same instance gets its own threshold, and no reset from the old account's cycle.
    @Test func anotherAccountStartsItsLimitsOver() {
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        _ = engine.evaluate(snapshots: [snap(85, at: 0, account: "a")], now: at(0))
        #expect(engine.evaluate(snapshots: [snap(90, at: 300, account: "b")], now: at(300)).map(\.kind) == [.threshold])
        var low = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        _ = low.evaluate(snapshots: [snap(85, at: 0, account: "a")], now: at(0))
        #expect(low.evaluate(snapshots: [snap(5, at: 300, reset: reset.addingTimeInterval(3_600), account: "b")], now: at(300)).isEmpty)
        // Kept across a restart.
        let defaults = UserDefaults(suiteName: "FinalReviewFixTests.accounts")!
        defaults.removePersistentDomain(forName: "FinalReviewFixTests.accounts")
        low.save(to: defaults)
        var restored = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        restored.restore(from: defaults)
        #expect(restored.accounts == ["claude": "b"])
    }

    /// 7: a pre-role Codex payload's prepaid balance is a balance, not a capped budget in the frame or the picker.
    @Test func oldCodexBalanceIsNoBudget() throws {
        let old = #"{"provider":"codex","windows":[],"credits":[{"id":"balance","title":"Credit balance","used":0,"limit":250,"currency":"credits"}],"fetchedAt":"2026-12-13T00:00:00Z","deviceName":"Mac"}"#
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let s = try decoder.decode(UsageSnapshot.self, from: Data(old.utf8))
        #expect(s.credits.first?.role == .balance)
        #expect(UsageHistory.creditSeries(of: s).isEmpty)
        let frame = AssessmentEngine.ingest([input(s)], deviceID: "mac", history: UsageHistory(), previous: [:])
        #expect(frame.limits.isEmpty)
    }

    /// 9: a reset date moved by three minutes mid-cycle starts a new series with its start uncertain; a real rollover
    /// or an early reset (a reset-sized drop) does not.
    @Test func driftedResetMarksTheStartUncertain() {
        var history = UsageHistory()
        history.recordMeasurement(snap(40, at: 4_000), revised: true)
        history.recordMeasurement(snap(42, at: 4_600), revised: true)
        history.recordMeasurement(snap(43, at: 5_200, reset: reset.addingTimeInterval(180)), revised: true)
        #expect(history.samples(instanceID: "claude", windowID: "session").map(\.percent) == [43])
        #expect(history.unexplainedBreak(for: "claude/session") == at(5_200))
        var early = UsageHistory()
        early.recordMeasurement(snap(40, at: 4_000), revised: true)
        early.recordMeasurement(snap(1, at: 4_600, reset: at(4_600 + 18_000)), revised: true)
        #expect(early.unexplainedBreak(for: "claude/session") == nil)
        var rollover = UsageHistory()
        rollover.recordMeasurement(snap(40, at: 4_000), revised: true)
        rollover.recordMeasurement(snap(41, at: 6 * 3_600 + 60, reset: reset.addingTimeInterval(18_000)), revised: true)
        #expect(rollover.unexplainedBreak(for: "claude/session") == nil)
    }

    /// 10: a snooze survives switching to another Mac and back (each switch seeds), until it runs out.
    @Test func snoozeSurvivesADeviceSwitch() {
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        _ = engine.evaluate(snapshots: [snap(50, at: 0)], now: at(0))
        engine.snooze(key: "claude/session", now: at(0))
        engine.seed(snapshots: [snap(20, at: 60)], now: at(60))           // Mac B
        engine.seed(snapshots: [snap(50, at: 120)], now: at(120))         // back to Mac A
        #expect(engine.evaluate(snapshots: [snap(85, at: 600)], now: at(600)).isEmpty)
        engine.seed(snapshots: [snap(50, at: 3_700)], now: at(3_700))
        #expect(engine.snoozed.isEmpty)
    }

    /// 12: an early crossing on low confidence says so next to "May fill around…", where the estimate line is skipped.
    @Test func lowConfidenceShowsWithTheCrossing() {
        let now = at(3_600)
        var state = RiskState()
        state.severity = .watch
        let evidence = AssessmentTestKit.evidence(crossing: now.addingTimeInterval(1_800), confidence: .low)
        let limit = LimitAssessment(id: LimitID(deviceID: "mac", instanceID: "cursor", sourceID: "plan"), provider: .cursor,
                                    title: "Cursor · Included total", sourceKey: "plan", kind: .window, isBreakdown: false,
                                    reading: LimitReading(used: 70, measuredAt: now, start: nil, reset: reset, staleAt: .distantFuture),
                                    pace: nil, evidence: evidence,
                                    decision: RiskDecision(severity: .watch, reason: nil, cause: nil, state: state))
        let p = LimitPresentation(DisplayFrame.Entry(limit, at: now), now: now)
        #expect(p.status?.hasPrefix("May fill around") == true)
        #expect(p.estimate == nil)
        #expect(p.statusNotes.contains("Low confidence"))
    }

    /// E3-fix2 #3: a Codex model limit at 100% is an exhausted window for paid growth.
    @Test func codexModelLimitCountsAsExhausted() {
        let paid = { (used: Double) in [UsageCredits(id: "extra", title: "Credits", used: used, limit: nil, role: .paidMeter)] }
        let codex = { (used: Double, offset: TimeInterval) in
            UsageSnapshot(provider: .codex, account: "a", plan: nil,
                          windows: [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 40, resetsAt: self.reset),
                                    UsageWindow(id: "Spark-weekly", kind: .model, title: "Spark weekly", usedPercent: 100,
                                                resetsAt: self.reset, prominent: false)],
                          credits: paid(used), fetchedAt: self.at(offset))
        }
        var engine = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false)
        _ = engine.evaluate(snapshots: [codex(1, 0)], now: at(0))
        let grew = engine.evaluate(snapshots: [codex(2, 60)], now: at(60))
        #expect(grew.map(\.kind) == [.extraUsageAtLimit])
        #expect(grew.first?.body.hasPrefix("Spark weekly is exhausted") == true)
    }

    /// E3-fix2 #4: a reading up to 2 min ahead of this clock raises nothing yet; once the clock catches up it does, once.
    @Test func slightlyFutureReadingWaitsForTheClock() {
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        let ahead = snap(81, at: 90)
        #expect(engine.evaluate(snapshots: [ahead], now: at(0)).isEmpty)
        #expect(engine.evaluate(snapshots: [ahead], now: at(120)).map(\.kind) == [.threshold])
        #expect(engine.evaluate(snapshots: [ahead], now: at(180)).isEmpty)
        // Seeded from a Mac whose clock is ahead: still handled, never announced once this clock catches up.
        var seeded = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        seeded.seed(snapshots: [ahead], now: at(0))
        #expect(seeded.evaluate(snapshots: [ahead], now: at(120)).isEmpty)
    }
}
