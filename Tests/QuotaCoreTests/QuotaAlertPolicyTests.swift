import Foundation
import Testing
@testable import QuotaCore

/// Phase D3 · events (Docs/redesign-astra-6.3.md §3.6, Decisions 6): one event per threshold and cycle, reset only on a
/// new cycle, paid-only growth, snooze across a restart, the opt-in forecast category with its two-hour horizon and
/// coalescing, delivery off, a device switch and repeated payloads. Fixed clock; `now` is always the measurement time.
struct QuotaAlertPolicyTests {
    private let t0 = AssessmentFixtures.date(2026, 12, 13, 0, 0)
    private var reset: Date { t0.addingTimeInterval(6 * 3_600) }

    private func at(_ offset: TimeInterval) -> Date { t0.addingTimeInterval(offset) }

    private func snap(_ used: Double, at offset: TimeInterval, reset: Date? = nil, credits: [UsageCredits] = [],
                      account: String = "a") -> UsageSnapshot {
        UsageSnapshot(provider: .claude, account: account, plan: nil,
                      windows: [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: used,
                                            resetsAt: reset ?? self.reset)],
                      credits: credits, fetchedAt: at(offset))
    }

    /// One assessed limit with a fixed decision, as a host's frame would carry it.
    private func frame(_ used: Double, at offset: TimeInterval, severity: Severity?, crossingIn: TimeInterval? = nil,
                       kind: LimitAssessment.Kind = .window, source: String = "session", staleAt: Date? = nil,
                       local: Bool = false) -> AssessmentFrame {
        let t = at(offset)
        var state = RiskState()
        state.severity = severity
        var evidence = crossingIn.map { AssessmentTestKit.evidence(crossing: t.addingTimeInterval($0)) }
        evidence?.isLocal = local
        let reading = LimitReading(used: used, measuredAt: t, start: nil, reset: reset, staleAt: staleAt ?? .distantFuture)
        let limit = LimitAssessment(id: LimitID(deviceID: "mac", instanceID: "claude", sourceID: source), provider: .claude,
                                    title: "Claude Code · Session", sourceKey: source, kind: kind, isBreakdown: false,
                                    reading: reading, pace: nil, evidence: evidence,
                                    decision: RiskDecision(severity: severity, reason: nil, cause: nil, state: state))
        return AssessmentFrame(limits: [limit], states: [:])
    }

    private func kinds(_ alerts: [QuotaAlert]) -> [QuotaAlert.Kind] { alerts.map { $0.kind } }

    // MARK: Measured

    @Test func oneEventPerThresholdAndCycle() {
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        #expect(engine.evaluate(snapshots: [snap(50, at: 0)], now: at(0)).isEmpty)
        #expect(kinds(engine.evaluate(snapshots: [snap(85, at: 600)], now: at(600))) == [QuotaAlert.Kind.threshold])
        // A dip below and back is a correction in the same cycle: nothing again, no reset.
        #expect(engine.evaluate(snapshots: [snap(78, at: 1_200)], now: at(1_200)).isEmpty)
        #expect(engine.evaluate(snapshots: [snap(86, at: 1_800)], now: at(1_800)).isEmpty)
        #expect(engine.warned.contains("claude/session"))
        // The next cycle already above: warned once more, and no reset claimed.
        let next = engine.evaluate(snapshots: [snap(85, at: 6 * 3_600 + 60, reset: reset.addingTimeInterval(18_000))],
                                   now: at(6 * 3_600 + 60))
        #expect(kinds(next) == [QuotaAlert.Kind.threshold])
    }

    @Test func resetIsConfirmedOnlyByANewCycle() {
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        _ = engine.evaluate(snapshots: [snap(90, at: 0)], now: at(0))
        // The countdown reaching zero with the old cycle still reported, then a correction: no reset.
        #expect(engine.evaluate(snapshots: [snap(90, at: 6 * 3_600 + 60)], now: at(6 * 3_600 + 60)).isEmpty)
        #expect(engine.evaluate(snapshots: [snap(40, at: 6 * 3_600 + 120)], now: at(6 * 3_600 + 120)).isEmpty)
        // A new cycle with fresh usage confirms it.
        let fresh = engine.evaluate(snapshots: [snap(3, at: 6 * 3_600 + 300, reset: reset.addingTimeInterval(18_000))],
                                    now: at(6 * 3_600 + 300))
        #expect(kinds(fresh) == [QuotaAlert.Kind.reset])
        #expect(!engine.warned.contains("claude/session"))

        // A reset that slides later while usage stays high, before the old one passed, is no new cycle.
        var sliding = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        _ = sliding.evaluate(snapshots: [snap(90, at: 0)], now: at(0))
        #expect(sliding.evaluate(snapshots: [snap(88, at: 600, reset: reset.addingTimeInterval(600))], now: at(600)).isEmpty)
        // An early reset (usage near empty, later reset) is one, even before the old reset.
        let early = sliding.evaluate(snapshots: [snap(2, at: 1_200, reset: reset.addingTimeInterval(3_600))], now: at(1_200))
        #expect(kinds(early) == [QuotaAlert.Kind.reset])
    }

    @Test func repeatedAndOlderPayloadsDoNotRaiseAgain() {
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        let extra = { (used: Double) in [UsageCredits(id: "extra", title: "Extra usage", used: used, limit: 20, role: .cappedBudget)] }
        let current = snap(90, at: 600, credits: extra(2))
        _ = engine.evaluate(snapshots: [snap(50, at: 0, credits: extra(1))], now: at(0))
        #expect(kinds(engine.evaluate(snapshots: [current], now: at(600))).sorted { $0.rawValue < $1.rawValue }
                == [QuotaAlert.Kind.extraUsageUnexpected, .threshold])
        // The same payload again, then an older one replayed: nothing, and the state stays.
        #expect(engine.evaluate(snapshots: [current], now: at(4_300)).isEmpty)
        #expect(engine.evaluate(snapshots: [snap(5, at: 0, credits: extra(1))], now: at(4_400)).isEmpty)
        #expect(engine.warned.contains("claude/session"))
        #expect(engine.creditBaseline["claude/credit/extra"] == 2)
    }

    @Test func growthAlertsReadOnlyPaidSpend() {
        var engine = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false)
        func credits(_ used: Double, cap: Double? = 20) -> [UsageCredits] {
            [UsageCredits(id: "plan", title: "Included", used: used, limit: 20, role: .includedMirror),
             UsageCredits(id: "balance", title: "Credits", used: used, limit: nil, role: .balance),
             UsageCredits(id: "extra", title: "On-demand", used: used, limit: cap, role: .cappedBudget)]
        }
        _ = engine.evaluate(snapshots: [snap(10, at: 0, credits: credits(1))], now: at(0))
        let grown = engine.evaluate(snapshots: [snap(10, at: 600, credits: credits(1.4))], now: at(600))
        // Only the paid line; the included mirror and the balance never raise a paid alert.
        #expect(grown.map { $0.key } == ["claude/credit/extra"])
        #expect(grown.first?.body.contains("Fable") == false)
        #expect(engine.creditBaseline["claude/credit/plan"] == nil)
        // The cooldown is its own map: the user's snooze stays empty.
        #expect(engine.snoozed.isEmpty)
        // A new cap is a new baseline, not a jump; so is another account.
        engine.growthCooldown = [:]
        #expect(engine.evaluate(snapshots: [snap(10, at: 1_200, credits: credits(9, cap: 50))], now: at(1_200)).isEmpty)
        #expect(engine.evaluate(snapshots: [snap(10, at: 1_800, credits: credits(12, cap: 50), account: "b")], now: at(1_800)).isEmpty)
        // A growth within the tolerance of 0.005 is no growth.
        #expect(engine.evaluate(snapshots: [snap(10, at: 2_400, credits: credits(12.004, cap: 50), account: "b")], now: at(2_400)).isEmpty)
    }

    @Test func olderPayloadsWithoutARoleKeepTheMirrorOut() {
        // An older Mac sends Cursor's included dollars without a role: the line shares the "session" window's id here.
        var engine = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false)
        func credits(_ used: Double) -> [UsageCredits] {
            [UsageCredits(id: "session", title: "Included usage", used: used, limit: 20),
             UsageCredits(id: "extra", title: "Extra usage", used: used, limit: nil)]
        }
        _ = engine.evaluate(snapshots: [snap(10, at: 0, credits: credits(1))], now: at(0))
        let grown = engine.evaluate(snapshots: [snap(10, at: 600, credits: credits(2))], now: at(600))
        #expect(grown.map { $0.key } == ["claude/credit/extra"])
    }

    @Test func growthComparesProviderMinorUnits() {
        // Claude states an exponent of 3: one minor unit (0.001) is growth, below the old 0.005 tolerance.
        var engine = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false)
        func extra(_ used: Double) -> [UsageCredits] {
            [UsageCredits(id: "extra", title: "Extra usage", used: used, limit: 20, role: .cappedBudget, minorUnit: 0.001)]
        }
        _ = engine.evaluate(snapshots: [snap(10, at: 0, credits: extra(1))], now: at(0))
        #expect(kinds(engine.evaluate(snapshots: [snap(10, at: 600, credits: extra(1.001))], now: at(600)))
                == [QuotaAlert.Kind.extraUsageUnexpected])

        // After a window hit 100% the alert reports the delta as well as the amount.
        var limit = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false)
        _ = limit.evaluate(snapshots: [snap(100, at: 0, credits: extra(1))], now: at(0))
        let started = limit.evaluate(snapshots: [snap(100, at: 600, credits: extra(1.5))], now: at(600))
        #expect(kinds(started) == [QuotaAlert.Kind.extraUsageAtLimit])
        #expect(started.first?.body.contains("grew by") == true)
    }

    @Test func snoozeAndStateSurviveARestart() throws {
        let suite = "QuotaAlertPolicyTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true, notifyForecast: true)
        _ = engine.evaluate(snapshots: [snap(50, at: 0)], now: at(0))
        engine.snooze(key: "claude/session", now: at(0))
        engine.save(to: defaults)

        var restarted = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true, notifyForecast: true)
        restarted.restore(from: defaults)
        #expect(restarted.snoozed["claude/session"] == at(3_600))
        // Muted across categories: neither the threshold nor a prediction for this limit.
        let muted = restarted.evaluate(snapshots: [snap(85, at: 600)],
                                       frame: frame(85, at: 600, severity: .likely, crossingIn: 1_800), now: at(600))
        #expect(muted.isEmpty)
        // After expiry the next reading is reassessed, but the muted events are not replayed.
        #expect(restarted.evaluate(snapshots: [snap(86, at: 3_900)],
                                   frame: frame(86, at: 3_900, severity: .likely, crossingIn: 1_200), now: at(3_900)).isEmpty)

        // Pre-0.7 keys are read when there is no saved state yet.
        let legacy = "QuotaAlertPolicyTests.legacy.\(UUID().uuidString)"
        let old = try #require(UserDefaults(suiteName: legacy))
        defer { old.removePersistentDomain(forName: legacy) }
        old.set(["claude/session"], forKey: "warnedKeys")
        old.set(["claude/credit/extra": 3.0], forKey: "creditBaseline")
        var migrated = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        migrated.restore(from: old)
        #expect(migrated.warned == ["claude/session"])
        #expect(migrated.creditBaseline["claude/credit/extra"] == 3)
        // Still above after the migration: the same cycle, so a correction and a return warn no second time.
        #expect(migrated.evaluate(snapshots: [snap(85, at: 0)], now: at(0)).isEmpty)
        #expect(migrated.evaluate(snapshots: [snap(78, at: 600)], now: at(600)).isEmpty)
        #expect(migrated.evaluate(snapshots: [snap(85, at: 1_200)], now: at(1_200)).isEmpty)

        // The growth cooldown survives a restart too.
        var paying = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false)
        let extra = { (used: Double) in [UsageCredits(id: "extra", title: "Extra usage", used: used, limit: nil, role: .paidMeter)] }
        _ = paying.evaluate(snapshots: [snap(10, at: 0, credits: extra(1))], now: at(0))
        #expect(paying.evaluate(snapshots: [snap(10, at: 600, credits: extra(2))], now: at(600)).count == 1)
        paying.save(to: defaults)
        var reopened = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false)
        reopened.restore(from: defaults)
        #expect(reopened.evaluate(snapshots: [snap(10, at: 1_200, credits: extra(3))], now: at(1_200)).isEmpty)
    }

    @Test func aWindowWithoutAResetKeepsOneEventPerCycle() {
        // No reset date: a dip above near empty is a correction; a fall to near empty is the reset.
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        func open(_ used: Double, at offset: TimeInterval) -> UsageSnapshot {
            UsageSnapshot(provider: .claude, account: "a", plan: nil,
                          windows: [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: used, resetsAt: nil)],
                          fetchedAt: at(offset))
        }
        #expect(kinds(engine.evaluate(snapshots: [open(85, at: 0)], now: at(0))) == [QuotaAlert.Kind.threshold])
        #expect(engine.evaluate(snapshots: [open(78, at: 600)], now: at(600)).isEmpty)
        #expect(engine.evaluate(snapshots: [open(85, at: 1_200)], now: at(1_200)).isEmpty)
        #expect(kinds(engine.evaluate(snapshots: [open(4, at: 1_800)], now: at(1_800))) == [QuotaAlert.Kind.reset])
        #expect(kinds(engine.evaluate(snapshots: [open(85, at: 2_400)], now: at(2_400))) == [QuotaAlert.Kind.threshold])
    }

    // MARK: Forecast category

    @Test func predictionsNeedOptInConfirmationAndTheHorizon() {
        // Off by default: a confirmed likely limit raises nothing.
        var off = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        #expect(off.evaluate(snapshots: [snap(60, at: 0)], frame: frame(60, at: 0, severity: .likely, crossingIn: 1_800),
                             now: at(0)).isEmpty)

        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true, notifyForecast: true)
        // Unconfirmed (Watch · checking), stale, or a phone-local estimate: never.
        #expect(engine.evaluate(snapshots: [snap(60, at: 0)], frame: frame(60, at: 0, severity: .watch, crossingIn: 1_800),
                                now: at(0)).isEmpty)
        #expect(engine.evaluate(snapshots: [snap(60, at: 300)],
                                frame: frame(60, at: 300, severity: .likely, crossingIn: 1_800, staleAt: at(300)),
                                now: at(300)).isEmpty)
        #expect(engine.evaluate(snapshots: [snap(60, at: 600)],
                                frame: frame(60, at: 600, severity: .likely, crossingIn: 1_800, local: true), now: at(600)).isEmpty)
        // Confirmed but full more than two hours ahead: rechecked on the next measurement.
        #expect(engine.evaluate(snapshots: [snap(60, at: 900)],
                                frame: frame(60, at: 900, severity: .likely, crossingIn: 3 * 3_600), now: at(900)).isEmpty)
        let likely = engine.evaluate(snapshots: [snap(65, at: 1_200)],
                                     frame: frame(65, at: 1_200, severity: .likely, crossingIn: 90 * 60), now: at(1_200))
        #expect(kinds(likely) == [QuotaAlert.Kind.likely])
        #expect(likely.first?.key == "claude/session")
        // Once per cycle.
        #expect(engine.evaluate(snapshots: [snap(70, at: 1_500)],
                                frame: frame(70, at: 1_500, severity: .likely, crossingIn: 60 * 60), now: at(1_500)).isEmpty)

        // The same payload loaded again later is no new measurement: a crossing that has moved into the horizon only
        // by the clock is not announced.
        var reload = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true, notifyForecast: true)
        let measured = snap(60, at: 0)
        let confirmed = frame(60, at: 0, severity: .likely, crossingIn: 125 * 60)
        #expect(reload.evaluate(snapshots: [measured], frame: confirmed, now: at(0)).isEmpty)
        #expect(reload.evaluate(snapshots: [measured], frame: confirmed, now: at(360)).isEmpty)
    }

    @Test func turningPredictionsOnNeverReplaysALikelyLimit() {
        // E3-fix2 #1: likely while the switch is off is handled all the same; turning it on announces nothing old.
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        #expect(engine.evaluate(snapshots: [snap(60, at: 0)], frame: frame(60, at: 0, severity: .likely, crossingIn: 1_800),
                                now: at(0)).isEmpty)
        engine.notifyForecast = true
        #expect(engine.evaluate(snapshots: [snap(65, at: 600)], frame: frame(65, at: 600, severity: .likely, crossingIn: 1_200),
                                now: at(600)).isEmpty)
    }

    @Test func simultaneousEventsCoalesceByPriority() {
        // Reached and the threshold in one refresh: reached only, the threshold handled with it.
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true, notifyForecast: true)
        let reached = engine.evaluate(snapshots: [snap(100, at: 0)], frame: frame(100, at: 0, severity: .reached), now: at(0))
        #expect(kinds(reached) == [QuotaAlert.Kind.reached])
        #expect(engine.warned.contains("claude/session"))
        #expect(engine.evaluate(snapshots: [snap(100, at: 300)], frame: frame(100, at: 300, severity: .reached),
                                now: at(300)).isEmpty)

        // Likely and the threshold together: likely only.
        var other = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true, notifyForecast: true)
        let likely = other.evaluate(snapshots: [snap(85, at: 0)], frame: frame(85, at: 0, severity: .likely, crossingIn: 1_800),
                                    now: at(0))
        #expect(kinds(likely) == [QuotaAlert.Kind.likely])

        // A reached budget uses the credit line's key, so its snooze is shared with growth alerts.
        var budget = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true, notifyForecast: true)
        let cap = budget.evaluate(snapshots: [snap(10, at: 0)],
                                  frame: frame(100, at: 0, severity: .reached, kind: .budget, source: "credit:extra"), now: at(0))
        #expect(cap.map { $0.key } == ["claude/credit/extra"])

        // Paid growth up to the cap: its cooldown does not mute the cap event; reached is sent, the growth merged into it.
        var spend = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true, notifyForecast: true)
        let extra = { (used: Double) in [UsageCredits(id: "extra", title: "Extra usage", used: used, limit: 20, role: .cappedBudget)] }
        _ = spend.evaluate(snapshots: [snap(10, at: 0, credits: extra(16))], now: at(0))
        let growth = spend.evaluate(snapshots: [snap(10, at: 600, credits: extra(18))],
                                    frame: frame(90, at: 600, severity: .watch, kind: .budget, source: "credit:extra"), now: at(600))
        #expect(kinds(growth) == [QuotaAlert.Kind.extraUsageUnexpected])
        let full = spend.evaluate(snapshots: [snap(10, at: 1_200, credits: extra(20))],
                                  frame: frame(100, at: 1_200, severity: .reached, kind: .budget, source: "credit:extra"), now: at(1_200))
        #expect(kinds(full) == [QuotaAlert.Kind.reached])
    }

    @Test func aBudgetWithoutAResetIsReachedAgainAfterANewPeriod() {
        // Claude's extra usage has no reset date: a fall to near empty is a new period, so the cap is reported again.
        var engine = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false, notifyExtraUsage: false, notifyForecast: true)
        func budget(_ used: Double, at offset: TimeInterval, severity: Severity?) -> [QuotaAlert] {
            var f = frame(used, at: offset, severity: severity, kind: .budget, source: "credit:extra")
            f.limits[0].reading.reset = nil
            return engine.evaluate(snapshots: [snap(10, at: offset)], frame: f, now: at(offset))
        }
        #expect(kinds(budget(100, at: 0, severity: .reached)) == [QuotaAlert.Kind.reached])
        #expect(budget(97, at: 600, severity: .reached).isEmpty)          // a correction: same period
        #expect(budget(100, at: 1_200, severity: .reached).isEmpty)
        #expect(budget(2, at: 1_800, severity: nil).isEmpty)                // new period
        #expect(kinds(budget(100, at: 2_400, severity: .reached)) == [QuotaAlert.Kind.reached])
    }

    @Test func windowsSharingAnIdUseTheFramesKey() {
        // Codex primary and secondary without a length both carry the id "session": the threshold takes the same history
        // key as the forecast, so the two coalesce and a snooze of the limit mutes both categories.
        let snapshot = UsageSnapshot(provider: .claude, account: "a", plan: nil, windows: [
            UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 85, resetsAt: reset),
            UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 40, resetsAt: reset.addingTimeInterval(3_600)),
        ], fetchedAt: at(0))
        let likely = frame(85, at: 0, severity: .likely, crossingIn: 1_800, source: "session#reset1of2")
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true, notifyForecast: true)
        let alerts = engine.evaluate(snapshots: [snapshot], frame: likely, now: at(0))
        #expect(kinds(alerts) == [QuotaAlert.Kind.likely])
        #expect(alerts.map { $0.key } == ["claude/session#reset1of2"])
        #expect(engine.warned == Set<String>(["claude/session#reset1of2"]))

        var snoozed = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true, notifyForecast: true)
        snoozed.snooze(key: "claude/session#reset1of2", now: at(0))
        #expect(snoozed.evaluate(snapshots: [snapshot], frame: likely, now: at(0)).isEmpty)
    }

    // MARK: Hosts

    @Test func evaluatingWhileOffNeverReplaysLater() {
        // Delivery off (or permission denied) is the host's: it evaluates as usual and drops what is due. The crossing
        // made while off was due and is dropped; once delivery is back only the next new event comes, never the old one.
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        _ = engine.evaluate(snapshots: [snap(50, at: 0)], now: at(0))
        let droppedWhileOff = engine.evaluate(snapshots: [snap(90, at: 600)], now: at(600))
        #expect(kinds(droppedWhileOff) == [QuotaAlert.Kind.threshold])
        #expect(engine.evaluate(snapshots: [snap(92, at: 1_200)], now: at(1_200)).isEmpty)
        let afterOn = engine.evaluate(snapshots: [snap(3, at: 6 * 3_600 + 60, reset: reset.addingTimeInterval(18_000))],
                                      now: at(6 * 3_600 + 60))
        #expect(kinds(afterOn) == [QuotaAlert.Kind.reset])

        // "Never": no threshold alert. With resets off (where the migration leaves former Never users) nothing at all.
        var never = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false)
        #expect(never.evaluate(snapshots: [snap(100, at: 0)], now: at(0)).isEmpty)
        #expect(never.evaluate(snapshots: [snap(2, at: 6 * 3_600 + 60, reset: reset.addingTimeInterval(18_000))],
                               now: at(6 * 3_600 + 60)).isEmpty)
        // Resets chosen on their own: announced after a reached cycle, still no threshold alert.
        var resetsOnly = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: true)
        #expect(resetsOnly.evaluate(snapshots: [snap(90, at: 0)], now: at(0)).isEmpty)
        #expect(resetsOnly.evaluate(snapshots: [snap(100, at: 600)], now: at(600)).isEmpty)
        #expect(kinds(resetsOnly.evaluate(snapshots: [snap(2, at: 6 * 3_600 + 60, reset: reset.addingTimeInterval(18_000))],
                                          now: at(6 * 3_600 + 60))) == [QuotaAlert.Kind.reset])
    }

    @Test func aDeviceSwitchSeedsInsteadOfAnnouncing() {
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true, notifyForecast: true)
        _ = engine.evaluate(snapshots: [snap(95, at: 0)], now: at(0))
        // The next Mac's first reading is seeded: its warned limit, its likely one and its credit are not announced.
        let extra = [UsageCredits(id: "extra", title: "Extra usage", used: 30, limit: nil, role: .paidMeter)]
        engine.seed(snapshots: [snap(90, at: 300, credits: extra)],
                    frame: frame(90, at: 300, severity: .likely, crossingIn: 1_800), now: at(300))
        #expect(engine.notifyForecast)
        #expect(engine.evaluate(snapshots: [snap(91, at: 600, credits: extra)],
                                frame: frame(91, at: 600, severity: .likely, crossingIn: 1_500), now: at(600)).isEmpty)
        // A measurement older than the seed (the old Mac's) is not evaluated.
        #expect(engine.evaluate(snapshots: [snap(5, at: 0)], now: at(700)).isEmpty)
    }
}
