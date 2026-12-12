import Foundation
import Testing
@testable import QuotaCore

/// E3-fix3: the confirming review's findings, one test each.
struct E3Fix3Tests {
    private let t0 = AssessmentFixtures.date(2026, 12, 13, 0, 0)
    private func at(_ offset: TimeInterval) -> Date { t0.addingTimeInterval(offset) }

    private func snap(_ used: Double, at offset: TimeInterval, reset: TimeInterval = 6 * 3_600, credits: [UsageCredits] = [],
                      account: String = "a", organization: String? = nil, instanceID: String = "claude") -> UsageSnapshot {
        UsageSnapshot(provider: .claude, instanceID: instanceID, account: account, organization: organization, plan: nil,
                      windows: [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: used,
                                            resetsAt: at(reset))],
                      credits: credits, fetchedAt: at(offset))
    }

    // #1: a fresh reading of a window already past its reset raises nothing measured, and is not "exhausted".
    @Test func windowPastItsResetRaisesNoMeasuredEvent() {
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        let extra = { (used: Double) in [UsageCredits(id: "extra", title: "Extra usage", used: used, limit: 20, role: .cappedBudget)] }
        _ = engine.evaluate(snapshots: [snap(10, at: 0, credits: extra(1))], now: at(0))
        // Read after the reset, still reporting the old cycle at 100%.
        let late = engine.evaluate(snapshots: [snap(100, at: 7 * 3_600, credits: extra(3))], now: at(7 * 3_600))
        #expect(!late.contains { $0.kind == .threshold })
        #expect(!late.contains { $0.kind == .extraUsageAtLimit })
        #expect(!engine.warned.contains("claude/session"))
    }

    // #2: a Mac a day ahead neither enters the phone's history nor blocks its correct readings after the fix.
    @Test func phoneHistoryIgnoresAMacClockAhead() {
        var history = UsageHistory()
        let key = UsageHistory.instanceID(deviceID: "A", instanceID: "claude")
        func payload(_ s: UsageSnapshot) -> DevicePayload { DevicePayload(deviceID: "A", deviceName: "A", snapshots: [s], costs: []) }
        history.record(payloads: [payload(snap(40, at: 86_400, reset: 3_600))], now: at(0))
        #expect(history.samples(instanceID: key, windowID: "session").isEmpty)
        history.record(payloads: [payload(snap(10, at: 60, reset: 3_600))], now: at(60))
        #expect(history.samples(instanceID: key, windowID: "session").map(\.percent) == [10])

        // A future point an earlier build kept is dropped once a correct reading arrives.
        var old = UsageHistory()
        old.recordMeasurement(UsageHistory.scoped(snap(40, at: 86_400, reset: 3_600), in: payload(snap(40, at: 86_400, reset: 3_600))))
        old.record(payloads: [payload(snap(12, at: 120, reset: 3_600))], now: at(120))
        #expect(old.samples(instanceID: key, windowID: "session").map(\.percent) == [12])
    }

    // #3: after the clock is set back, an older reading of 40% is not "Reached" because a future one was.
    @Test func olderReadingAfterClockRollbackIsDecidedOnItsOwn() {
        func reading(_ used: Double, at offset: TimeInterval) -> LimitReading {
            LimitReading(used: used, measuredAt: at(offset), start: at(-3_600), reset: at(4 * 3_600), staleAt: at(offset + 900))
        }
        let ahead = RiskPolicy.decide(reading(100, at: 3_600), evidence: nil, previous: nil)
        #expect(ahead.severity == .reached)
        let back = RiskPolicy.decide(reading(40, at: 0), evidence: nil, previous: ahead.state)
        #expect(back.severity != .reached)
        #expect(back.state.decidedAt == at(0))
        // The same older reading again is a replay of it, and the next reading continues normally.
        #expect(RiskPolicy.decide(reading(40, at: 0), evidence: nil, previous: back.state).severity == back.severity)
        #expect(RiskPolicy.decide(reading(45, at: 300), evidence: nil, previous: back.state).state.decidedAt == at(300))
    }

    // #4: a snooze on the work Mac does not mute the same limit after switching to the home Mac, and stays for the work Mac.
    @Test func snoozeBelongsToOneMac() {
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        engine.snoozeScope = "work|"
        engine.seed(snapshots: [snap(10, at: 0)], now: at(0))
        let warned = engine.evaluate(snapshots: [snap(85, at: 60)], now: at(60))
        #expect(warned.map(\.kind) == [.threshold])
        engine.snooze(key: engine.snoozeKey(for: warned[0]), now: at(60))

        engine.snoozeScope = "home|"
        engine.seed(snapshots: [snap(10, at: 120)], now: at(120))
        #expect(engine.evaluate(snapshots: [snap(90, at: 180)], now: at(180)).map(\.kind) == [.threshold])

        engine.snoozeScope = "work|"
        engine.seed(snapshots: [snap(10, at: 240)], now: at(240))
        #expect(engine.evaluate(snapshots: [snap(90, at: 300)], now: at(300)).isEmpty)
    }

    // #6: a pre-0.7 paid baseline ($2, no fingerprint) and a new account's $20 at the first refresh: no $18 jump.
    @Test func migratedBaselineWithoutFingerprintIsSeeded() {
        var engine = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false, creditBaseline: ["claude/credit/extra": 2])
        let extra = { (used: Double) in [UsageCredits(id: "extra", title: "Extra usage", used: used, limit: 100, role: .cappedBudget)] }
        #expect(engine.evaluate(snapshots: [snap(10, at: 0, credits: extra(20), account: "new")], now: at(0)).isEmpty)
        #expect(engine.creditBaseline["claude/credit/extra"] == 20)
        // Growth after that is reported as usual.
        #expect(engine.evaluate(snapshots: [snap(10, at: 600, credits: extra(21), account: "new")], now: at(600)).map(\.kind)
                == [.extraUsageUnexpected])
    }

    // #7: Codex reporting a zero window length has an unknown start: no pace, no estimate from the 5 h fallback.
    @Test func codexZeroWindowLengthIsUnknown() throws {
        let json = #"{"rate_limit":{"primary_window":{"used_percent":40,"reset_at":1788806972,"limit_window_seconds":0}}}"#
        let response = try JSONDecoder().decode(CodexUsageResponse.self, from: Data(json.utf8))
        let window = try #require(CodexUsageFetcher.snapshot(from: response, account: nil, fallbackPlan: nil).windows.first)
        #expect(window.durationOrigin == .unknown)
        var legacy = window; legacy.durationOrigin = .reported     // as an older Mac sent it
        let t = Date(timeIntervalSince1970: 1_788_800_000)
        #expect(RateInput(window: legacy, measuredAt: t).origin == .unknown)
        #expect(RateInput(window: window, measuredAt: t).origin == .unknown)
        var older = window; older.durationOrigin = nil            // before origins were sent
        #expect(RateInput(window: older, measuredAt: t).origin == .unknown)
    }

    // #8: two real rises without a qualified blend travel as two, so the phone shows the Mac's conditional ETA, not
    // "Recent jump"; a Mac that does not send the count still falls back to one.
    @Test func phoneTakesTheMacsCountOfRises() throws {
        var evidence = AssessmentTestKit.evidence(crossing: nil)
        evidence.recentWeight = 0; evidence.risingIntervals = 2
        evidence.scenario = Projection(projectedPercent: 130, crossing: at(1_800), validUntil: at(900))
        let reading = LimitReading(used: 60, measuredAt: at(0), start: at(-3_600), reset: at(4 * 3_600), staleAt: at(900))
        let limit = LimitAssessment(id: LimitID(deviceID: "mac", instanceID: "claude", sourceID: "session"), provider: .claude,
                                    title: "Claude Code · Session", sourceKey: "session", kind: .window, isBreakdown: false,
                                    reading: reading, pace: nil, evidence: evidence,
                                    decision: RiskDecision(severity: .watch, reason: nil, cause: .earlyCrossing, state: RiskState()))
        var entry = EvidenceEntry(limit)
        #expect(entry.risingIntervals == 2)
        let decoded = try JSONDecoder().decode(EvidenceEntry.self, from: JSONEncoder().encode(entry))
        #expect(Evidence(mac: decoded, policy: .current).risingIntervals == 2)
        entry.risingIntervals = nil
        #expect(Evidence(mac: entry, policy: .current).risingIntervals == 1)
    }

    // #10: a Codex prepaid balance reads as what is left, with no ratio or bar.
    @Test func prepaidBalanceHasNoRatio() {
        let balance = UsageCredits(id: "balance", title: "Credit balance", used: 0, limit: 500, currency: UsageCredits.creditUnit,
                                   approxUSDPerCredit: 0.04, role: .balance)
        let en = Locale(identifier: "en_US")
        #expect(balance.usedPercent == nil)
        #expect(balance.valueLabel(locale: en) == "500 credits left")
        #expect(balance.approxUSDLabel(locale: en) == "~$20")
        #expect(!balance.isOverLimit)
    }

    // #9: $85 of $100 with no confirmed prediction is not red; reached is; a stale budget is muted.
    @Test func spendLineIsRedOnlyWhenReachedOrLikely() {
        let extra = { (used: Double) in UsageCredits(id: "extra", title: "Extra usage", used: used, limit: 100, role: .cappedBudget) }
        #expect(LimitPresentation.spendTone(extra(85)) == .neutral)
        #expect(LimitPresentation.spendTone(extra(92)) == .watch)
        #expect(LimitPresentation.spendTone(extra(100)) == .danger)
        func entry(_ severity: Severity?) -> DisplayFrame.Entry {
            let reading = LimitReading(used: 85, measuredAt: at(0), start: nil, reset: nil, staleAt: at(900))
            let limit = LimitAssessment(id: LimitID(deviceID: "mac", instanceID: "claude", sourceID: "credit:extra"), provider: .claude,
                                        title: "Claude Code · Extra usage", sourceKey: "credit:extra", kind: .budget, isBreakdown: false,
                                        reading: reading, pace: nil, evidence: nil,
                                        decision: RiskDecision(severity: severity, reason: nil, cause: nil, state: RiskState()))
            return DisplayFrame.Entry(limit, at: at(severity == nil ? 1_000 : 0))
        }
        #expect(LimitPresentation.spendTone(extra(85), entry: entry(.uncertain)) == .neutral)
        #expect(LimitPresentation.spendTone(extra(85), entry: entry(.likely)) == .danger)
        #expect(LimitPresentation.spendTone(extra(85), entry: entry(nil)) == .muted)     // stale
        #expect(LimitPresentation.spendTone(UsageCredits(id: "od", title: "On-demand", used: 85, limit: nil)) == .muted)
    }

    // #11: a second Claude account's organization never reaches a notification preview, measured or predicted.
    @Test func previewsOmitTheOrganization() {
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true, notifyForecast: true)
        let titles = ["claude-2": "Claude Code · Acme Secret"]
        _ = engine.evaluate(snapshots: [snap(10, at: 0, organization: "Acme Secret", instanceID: "claude-2")], titles: titles, now: at(0))
        let reading = LimitReading(used: 100, measuredAt: at(60), start: nil, reset: at(6 * 3_600), staleAt: at(960))
        let reached = LimitAssessment(id: LimitID(deviceID: "mac", instanceID: "claude-2", sourceID: "weekly"), provider: .claude,
                                      title: "Claude Code · Acme Secret · Weekly", sourceKey: "weekly", kind: .window, isBreakdown: false,
                                      reading: reading, pace: nil, evidence: nil,
                                      decision: RiskDecision(severity: .reached, reason: nil, cause: nil, state: RiskState()))
        let due = engine.evaluate(snapshots: [snap(85, at: 60, organization: "Acme Secret", instanceID: "claude-2")], titles: titles,
                                  frame: AssessmentFrame(limits: [reached], states: [:]), now: at(60))
        #expect(Set(due.map(\.kind)) == [.threshold, .reached])
        #expect(due.allSatisfy { !$0.title.contains("Acme") && !$0.body.contains("Acme") })
        #expect(due.contains { $0.title == "Claude Code: Session at 85%" })
    }
}
