import Foundation
import Testing
@testable import QuotaCore

/// Phase E1 · forecast replay (Docs/redesign-astra-6.3.md "How to decide whether to ship", points 2–3). Synthetic
/// traces only: each is replayed measurement by measurement, the way a Mac takes them (revised acceptance, then the
/// assessment with the previous states), and at the same instants through today's forecaster and a baseline-only
/// rule. A cycle that ends below the cap has its last reading within 30 min of the reset, so no lack of measurements
/// is scored as success.
struct HistoryReplayTests {
    private typealias F = AssessmentFixtures

    /// One limit's readings over a cycle (or the slice of it that matters plus its last reading before the reset).
    struct Trace {
        var name: String
        var window: UsageWindow
        var samples: [UsageSample]
        var provider: ProviderID = .claude
        /// Cursor's plan dollars listed beside the window as its included mirror, reading the same.
        var mirrored = false
        /// The samples are a capped budget of this many dollars (the limit replayed), beside its plan window at half
        /// the percent. 0.6.4 had no forecast for budgets, so today's policy never warns on one.
        var budgetCap: Double? = nil

        /// The first measured reading at or past the cap; nil when the cycle ended below it.
        var crossedAt: Date? { samples.first { $0.percent >= 100 }?.at }

        func snapshot(_ sample: UsageSample) -> UsageSnapshot {
            var window = self.window
            window.usedPercent = budgetCap == nil ? sample.percent : sample.percent / 2
            var credits = mirrored ? [UsageCredits(id: window.id, title: "Included usage", used: sample.percent, limit: 100,
                                                   resetsAt: window.resetsAt, role: .includedMirror)] : []
            if let cap = budgetCap {
                credits.append(UsageCredits(id: "od", title: "On-demand", used: sample.percent * cap / 100, limit: cap,
                                            resetsAt: window.resetsAt, role: .cappedBudget))
            }
            return UsageSnapshot(provider: provider, account: "a", plan: nil, windows: [window], credits: credits,
                                 fetchedAt: sample.at, deviceName: "Mac")
        }
    }

    /// The three policies at one measurement.
    struct Step {
        var at: Date
        var used: Double
        /// Today's forecaster (recent hour, else window average) predicts a crossing: today's red.
        var today: Bool
        /// The window average alone crosses before the reset.
        var baseline: Bool
        /// The proposed policy's severity at the measurement.
        var proposed: Severity?
        /// Likely-full notifications the opt-in forecast category raised here.
        var likelyAlerts: Int
        /// The proposed central estimate at reset, in percent; nil without one.
        var estimate: Double?
        var frame: AssessmentFrame
    }

    static func replay(_ trace: Trace, staleAfter: TimeInterval = 900) -> [Step] {
        var history = UsageHistory()
        var states: [LimitID: RiskState] = [:]
        var alerts = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true, notifyForecast: true)
        var steps: [Step] = []
        for (index, sample) in trace.samples.enumerated() {
            let snapshot = trace.snapshot(sample)
            let today = UsageForecaster.forecast(window: snapshot.windows[0], samples: Array(trace.samples[..<index]),
                                                 now: sample.at, measuredAt: sample.at, calendar: F.calendar)
            history.recordMeasurement(snapshot, revised: true)
            let input = MeasurementInput(snapshot: snapshot, name: trace.name, failed: false,
                                         staleAt: sample.at.addingTimeInterval(staleAfter))
            let frame = AssessmentEngine.ingest([input], deviceID: "mac", history: history, previous: states, calendar: F.calendar)
            states = frame.states
            let limit = frame.limits.first { trace.budgetCap == nil || $0.kind == .budget } ?? frame.limits[0]
            let raised = alerts.evaluate(snapshots: [snapshot], frame: frame, now: sample.at)
            steps.append(Step(at: sample.at, used: sample.percent, today: trace.budgetCap == nil && today?.risk == .atRisk,
                              baseline: sample.percent < 100 && limit.evidence?.baselineCrossing != nil,
                              proposed: DisplayFrame.Entry(limit, at: sample.at).severity,
                              likelyAlerts: raised.filter { $0.kind == .likely }.count,
                              estimate: limit.evidence?.estimate?.projectedPercent, frame: frame))
        }
        return steps
    }

    struct Score: Equatable {
        /// Cycles that ended below the cap with a predicted crossing on the way.
        var falseAlarms = 0
        /// Cycles that crossed with no predicted crossing before the measured one.
        var missed = 0
    }

    static func score(_ runs: [(Trace, [Step])], red: (Step) -> Bool) -> Score {
        var score = Score()
        for (trace, steps) in runs {
            if let crossed = trace.crossedAt {
                if !steps.contains(where: { $0.at < crossed && red($0) }) { score.missed += 1 }
            } else if steps.contains(where: red) {
                score.falseAlarms += 1
            }
        }
        return score
    }

    /// The rest of point 2 for the proposed policy: lead from the first confirmed warning to the measured full,
    /// entries into Likely (flapping), estimate coverage while below the cap, and the last estimate's error against
    /// where a cycle that stayed below the cap ended.
    struct Metrics {
        var score = Score()
        var leads: [TimeInterval] = []
        /// Per trace, in order.
        var likelyEntries: [Int] = []
        /// Per trace, in order: entries into the warning band (Watch or above) from below it. More than one in a
        /// cycle is Watch/Likely flapping against Within or Uncertain.
        var warningEntries: [Int] = []
        var covered = 0
        var measured = 0
        var endErrors: [Double] = []
        var coverage: Double { measured == 0 ? 0 : Double(covered) / Double(measured) }
    }

    static func metrics(_ runs: [(Trace, [Step])]) -> Metrics {
        var m = Metrics()
        m.score = score(runs) { $0.proposed == .likely }
        for (trace, steps) in runs {
            if let crossed = trace.crossedAt, let first = steps.first(where: { $0.proposed == .likely })?.at, first < crossed {
                m.leads.append(crossed.timeIntervalSince(first))
            }
            let previous: [Severity?] = [nil] + steps.map { $0.proposed }
            m.likelyEntries.append(zip(previous, steps).filter { $1.proposed == .likely && $0 != .likely }.count)
            let warns = { (severity: Severity?) in (severity ?? .uncertain) >= .watch }
            m.warningEntries.append(zip(previous, steps).filter { !warns($0) && warns($1.proposed) }.count)
            let open = steps.filter { $0.used < 100 }
            m.measured += open.count
            m.covered += open.filter { $0.estimate != nil }.count
            if trace.crossedAt == nil, let last = steps.last, let projected = steps.dropLast().last(where: { $0.estimate != nil })?.estimate {
                m.endErrors.append(abs(projected - last.used))
            }
        }
        return m
    }

    // MARK: Traces

    /// Flat at 31% after the last reading of a slice, every 5 min for two hours.
    private static func flatAfterGrok(_ count: Int = 24) -> [UsageSample] {
        (1...count).map { UsageSample(at: F.grokMeasured.addingTimeInterval(Double($0) * 300), percent: 31) }
    }
    /// The weekly cycle's last reading: 94% at Wed 22:50, seven minutes before the reset.
    private static let grokEnd = UsageSample(at: F.date(2026, 12, 16, 22, 50), percent: 94)

    /// Cursor Grok Bot: the §4.6 hour of sustained rise, two quiet hours, then the week ends at 94%.
    static let weeklyBurst = Trace(name: "Cursor", window: F.grokWindow(),
                                   samples: F.grokBurst.samples + flatAfterGrok() + [grokEnd], provider: .cursor)
    /// The same 31% after a single jump.
    static let weeklyOneJump = Trace(name: "Cursor", window: F.grokWindow(),
                                     samples: F.grokOneJump.samples + flatAfterGrok() + [grokEnd], provider: .cursor)
    /// The burst on Cursor's included total, with its plan dollars listed as the mirror.
    static let mirroredPlan = Trace(name: "Cursor",
                                    window: UsageWindow(id: "total", kind: .weekly, title: "Included total", usedPercent: 31,
                                                        resetsAt: F.grokReset, windowSeconds: 604_800),
                                    samples: F.grokBurst.samples + flatAfterGrok() + [grokEnd], provider: .cursor, mirrored: true)
    /// Claude Code session: the §4.6 hour, then full at the next reading (01:08).
    static let sessionCrossing = Trace(name: "Claude Code", window: F.sessionRise.window,
                                       samples: F.sessionRise.samples + [UsageSample(at: F.sessionMeasured.addingTimeInterval(300), percent: 100)])

    private static let sessionStart = F.date(2026, 12, 14, 9, 0)
    private static func session(_ name: String) -> UsageWindow {
        UsageWindow(id: "session", kind: .session, title: name, usedPercent: 0,
                    resetsAt: sessionStart.addingTimeInterval(18_000), windowSeconds: 18_000)
    }
    /// A steady 12 points an hour from the start: ends at 59% five minutes before the reset.
    static let sessionSteady = Trace(name: "Claude Code", window: session("Session"),
                                     samples: (0..<60).map { UsageSample(at: sessionStart.addingTimeInterval(Double($0) * 300), percent: Double($0)) })
    /// A steady 30 points an hour from the start: full at 3h20, 1h40 before the reset.
    static let sessionHeavy = Trace(name: "Claude Code", window: session("Session"),
                                    samples: (0...40).map { UsageSample(at: sessionStart.addingTimeInterval(Double($0) * 300), percent: 2.5 * Double($0)) })

    /// The heavy session read every 10 min instead of 5.
    static let sessionHeavyEvery10 = Trace(name: "Claude Code", window: session("Session"),
                                           samples: (0...20).map { UsageSample(at: sessionStart.addingTimeInterval(Double($0) * 600), percent: 5 * Double($0)) })

    /// A $20 capped budget on a reported weekly plan, read hourly: $0.08 an hour from the start, 67.1% ten minutes
    /// before the reset (67.2% projected).
    private static let budgetStart = F.date(2026, 12, 7, 0, 0)
    static let budgetSteady = Trace(name: "Cursor",
                                    window: UsageWindow(id: "plan", kind: .weekly, title: "Included", usedPercent: 0,
                                                        resetsAt: budgetStart.addingTimeInterval(604_800), windowSeconds: 604_800,
                                                        durationOrigin: .reported),
                                    samples: (0...167).map { UsageSample(at: budgetStart.addingTimeInterval(Double($0) * 3_600), percent: 0.4 * Double($0)) }
                                        + [UsageSample(at: budgetStart.addingTimeInterval(604_200), percent: 0.4 * (167 + 50.0 / 60))],
                                    provider: .cursor, budgetCap: 20)

    static let syntheticSet = [weeklyBurst, weeklyOneJump, sessionCrossing, sessionSteady, sessionHeavy]

    // MARK: Policies compared

    @Test func everyOutcomeIsMeasured() throws {
        for trace in Self.syntheticSet + [Self.mirroredPlan, Self.sessionHeavyEvery10, Self.budgetSteady] {
            let last = try #require(trace.samples.last)
            let reset = try #require(trace.window.resetsAt)
            if trace.crossedAt == nil { #expect(reset.timeIntervalSince(last.at) <= 1_800, "\(trace.name) ends unmeasured") }
            #expect(zip(trace.samples, trace.samples.dropFirst()).allSatisfy { $0.at < $1.at })
        }
    }

    /// Gate 3: fewer false alarms than today's policy, without more missed short-session crossings.
    @Test func proposedPolicyRaisesFewerFalseAlarmsWithoutMissingSessions() {
        let runs = Self.syntheticSet.map { ($0, Self.replay($0)) }
        let today = Self.score(runs) { $0.today }
        let baseline = Self.score(runs) { $0.baseline }
        let proposed = Self.score(runs) { $0.proposed == .likely }
        // Today's recent hour turns both weekly bursts red, days ahead of a week that ends at 94%.
        #expect(today == Score(falseAlarms: 2, missed: 0))
        #expect(baseline == Score(falseAlarms: 0, missed: 0))
        #expect(proposed == Score(falseAlarms: 0, missed: 0))
        #expect(proposed.falseAlarms < today.falseAlarms)
        let sessions = runs.filter { $0.0.window.kind == .session }
        let sessionsProposed = Self.score(sessions) { $0.proposed == .likely }
        let sessionsToday = Self.score(sessions) { $0.today }
        #expect(sessionsProposed.missed <= sessionsToday.missed)
        // Confirmed well ahead of the measured crossings, and notified once each.
        for (trace, steps) in runs {
            guard let crossed = trace.crossedAt else {
                #expect(steps.allSatisfy { $0.likelyAlerts == 0 }, "\(trace.name) notified a likely crossing")
                continue
            }
            let confirmed = steps.first { $0.proposed == .likely }?.at
            let notified = steps.reduce(0) { $0 + $1.likelyAlerts }
            #expect(confirmed.map { $0 < crossed } ?? false, "\(trace.name) confirmed only after the crossing")
            #expect(notified == 1)
        }
    }

    /// Point 2, scored apart: sessions, multi-day plans and capped amounts each keep zero false alarms and misses,
    /// enter Likely at most once per cycle, carry an estimate on nearly every reading and end where it said.
    @Test func separatedSetsKeepLeadCoverageAndEndError() {
        let sessions = Self.metrics([Self.sessionCrossing, Self.sessionSteady, Self.sessionHeavy].map { ($0, Self.replay($0)) })
        #expect(sessions.score == Score())
        #expect(sessions.leads.count == 2 && sessions.leads.allSatisfy { $0 >= 300 })
        #expect(sessions.likelyEntries == [1, 0, 1] as [Int])
        #expect(sessions.warningEntries.allSatisfy { $0 <= 1 })
        #expect(sessions.coverage >= 0.9)
        // 60% projected all along, 59% measured five minutes before the reset.
        #expect(sessions.endErrors.count == 1 && sessions.endErrors.allSatisfy { $0 <= 1.5 })

        let plans = Self.metrics([Self.weeklyBurst, Self.weeklyOneJump, Self.mirroredPlan].map { ($0, Self.replay($0)) })
        #expect(plans.score == Score())
        #expect(plans.likelyEntries == [0, 0, 0] as [Int])
        #expect(plans.warningEntries.allSatisfy { $0 <= 1 })
        #expect(plans.coverage >= 0.8)
        // Two flat hours after the burst leave the window average alone: 31% over 57.4h since Wed 22:57, so about
        // 90.7% at reset against 94% measured seven minutes before it.
        #expect(plans.endErrors.count == 3 && plans.endErrors.allSatisfy { $0 <= 5 })

        let capped = Self.metrics([(Self.budgetSteady, Self.replay(Self.budgetSteady, staleAfter: 7_200))])
        #expect(capped.score == Score())
        #expect(capped.likelyEntries == [0] as [Int])
        #expect(capped.warningEntries == [0] as [Int])
        #expect(capped.coverage >= 0.9)
        #expect(capped.endErrors.count == 1 && capped.endErrors.allSatisfy { $0 <= 1 })
    }

    /// Point 2, sampling cadence: the same heavy session read every 5 or every 10 min is confirmed once, hours
    /// ahead, and the warning moves by no more than one interval.
    @Test func samplingCadenceMovesTheWarningByAtMostOneInterval() throws {
        let every5 = Self.replay(Self.sessionHeavy)
        let every10 = Self.replay(Self.sessionHeavyEvery10, staleAfter: 1_200)
        let m5 = Self.metrics([(Self.sessionHeavy, every5)])
        let m10 = Self.metrics([(Self.sessionHeavyEvery10, every10)])
        #expect(m5.score == Score() && m10.score == Score())
        #expect(m5.likelyEntries == [1] as [Int] && m10.likelyEntries == [1] as [Int])
        #expect(m5.warningEntries == [1] as [Int] && m10.warningEntries == [1] as [Int])
        let lead5 = try #require(m5.leads.first)
        let lead10 = try #require(m10.leads.first)
        #expect(lead5 >= 3_600 && lead10 >= 3_600)
        #expect(abs(lead5 - lead10) <= 600)
        #expect(every10.reduce(0) { $0 + $1.likelyAlerts } == 1)
    }

    /// Gate 3: both §4.6 timelines, replayed, match to the minute and to 0.1 point.
    @Test func workedReplaysMatchToTheMinuteAndTenthOfAPoint() throws {
        let grok = try #require(Self.replay(Self.weeklyBurst).first { $0.at == F.grokMeasured })
        let g = try #require(grok.frame.limits.first)
        let gPace = try #require(g.pace)
        #expect(abs(gPace.expectedPercent - F.Intended.Grok.expectedPercent) < 0.1)
        #expect(abs(gPace.deltaPercent - F.Intended.Grok.gap) < 0.1)
        #expect(abs(try #require(g.evidence?.estimate).projectedPercent - F.Intended.Grok.blendedAtReset) < 0.1)
        let scenario = try #require(g.evidence?.scenario?.crossing)
        #expect(abs(scenario.timeIntervalSince(F.Intended.Grok.recentScenarioFull)) < 60)
        #expect(grok.proposed == .uncertain)

        let session = try #require(Self.replay(Self.sessionCrossing).first { $0.at == F.sessionMeasured })
        let s = try #require(session.frame.limits.first)
        let sPace = try #require(s.pace)
        #expect(abs(sPace.expectedPercent - F.Intended.Session.expectedPercent) < 0.1)
        #expect(abs(sPace.deltaPercent - F.Intended.Session.gap) < 0.1)
        #expect(abs(try #require(s.evidence?.baselinePerHour) - F.Intended.Session.baselinePerHour) < 0.1)
        let full = try #require(s.evidence?.estimate?.crossing)
        #expect(abs(full.timeIntervalSince(F.Intended.Session.likelyFull)) < 60)
        #expect(session.proposed == .likely)
    }

    // MARK: Fixtures that must never turn red

    @Test func isolatedBurstsNeverTurnRed() {
        for trace in [Self.weeklyBurst, Self.weeklyOneJump] {
            let steps = Self.replay(trace)
            #expect(steps.contains { $0.today }, "today's policy is expected to warn on \(trace.name)")
            #expect(steps.allSatisfy { $0.proposed != .likely && $0.proposed != .reached })
            #expect(steps.allSatisfy { $0.likelyAlerts == 0 })
        }
    }

    @Test func aMirroredPlanIsOneLimitAndNeverRed() {
        for step in Self.replay(Self.mirroredPlan) {
            #expect(step.frame.limits.count == 1)
            #expect(step.frame.limits.allSatisfy { $0.kind == .window })
            #expect(step.proposed != .likely)
            #expect(step.likelyAlerts == 0)
            #expect(step.frame.display(at: step.at).urgentCount == 0)
        }
    }

    @Test func aStaleReadingIsNeverRed() throws {
        let steps = Self.replay(Self.sessionCrossing)
        let likely = try #require(steps.first { $0.at == F.sessionMeasured })
        #expect(likely.proposed == .likely)
        // The same frame once its deadline (15 min) has passed: no red, nothing to announce.
        let deadline = F.sessionMeasured.addingTimeInterval(900)
        let display = likely.frame.display(at: deadline)
        #expect(display.ranked.isEmpty)
        #expect(display.urgentCount == 0)
        var alerts = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false, notifyForecast: true)
        let snapshot = Self.sessionCrossing.snapshot(UsageSample(at: F.sessionMeasured, percent: 97))
        let raised = alerts.evaluate(snapshots: [snapshot], frame: likely.frame, now: deadline)
        #expect(raised.isEmpty)
        // A reading stale on arrival after the confirming 00:58 one: paused, its run ended.
        let earlier = try #require(steps.first { $0.at == F.sessionEarlier })
        let history = AssessmentTestKit.history(F.sessionRise, provider: .claude)
        let stale = AssessmentEngine.ingest([MeasurementInput(snapshot: snapshot, name: "Claude Code", failed: false,
                                                              staleAt: F.sessionMeasured)],
                                            deviceID: "mac", history: history, previous: earlier.frame.states, calendar: F.calendar)
        let limit = try #require(stale.limits.first)
        #expect(limit.decision.severity == nil && limit.decision.reason == .stale)
        #expect(limit.evidence == nil)
    }

    @Test func aDuplicateTransferNeverConfirms() throws {
        // On the Mac: the fresh-only 01:03 reading is Watch; the same reading again adds nothing and confirms nothing.
        let input = AssessmentTestKit.input(F.sessionRise.window, at: F.sessionMeasured)
        var history = AssessmentTestKit.history(F.sessionRise, provider: .claude)
        var states: [LimitID: RiskState] = [:]
        var frame = AssessmentFrame(limits: [], states: [:])
        for copy in 0..<3 {
            let accepted = history.recordMeasurement(input.snapshot, revised: true)
            #expect(accepted == (copy == 0))
            frame = AssessmentEngine.ingest([input], deviceID: "mac", history: history, previous: states, calendar: F.calendar)
            states = frame.states
            #expect(frame.limits.first?.decision.severity == .watch)
        }
        // On the phone: that payload delivered three times, with and without the Mac's evidence.
        var payload = DevicePayload(deviceID: "mac", deviceName: "Mac", snapshots: [input.snapshot], costs: [],
                                    updatedAt: F.sessionMeasured.addingTimeInterval(5))
        let bare = try payload.encoded()
        payload.limitEvidence = EvidenceEnvelope.publishable(frame: frame, for: payload, shareEvidence: true, syncEnabled: true)
        #expect(payload.limitEvidence?.entries.count == 1)
        let shared = try payload.encoded()
        for data in [bare, shared] {
            var read = CompanionRead()
            var alerts = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false, notifyForecast: true)
            for copy in 0..<3 {
                let device = try DevicePayload.decode(data)
                let changed = read.apply(fetched: [device], warning: nil)
                #expect(changed == (copy == 0))
                let phone = AssessmentEngine.companion(device, now: F.sessionMeasured, calendar: F.calendar)
                #expect(phone.display(at: F.sessionMeasured).ranked.first?.severity == .watch)
                let raised = alerts.evaluate(snapshots: device.snapshots, frame: phone, now: F.sessionMeasured)
                #expect(raised.isEmpty)
            }
        }
    }

    // MARK: Compatibility

    /// Rolled back (switches stored false): today's forecast through the same presentation, never predictive red,
    /// and the pre-0.7 picks and payload shape are still there for the older build.
    @Test func rollbackKeepsAMatchedPairAndThePicks() throws {
        let input = AssessmentTestKit.input(F.sessionRise.window, at: F.sessionMeasured)
        let prior = F.sessionRise.samples.filter { $0.at < F.sessionMeasured }
        let legacy = AssessmentEngine.legacy([input], deviceID: "mac", calendar: F.calendar) { measurement, window in
            UsageForecaster.forecast(window: window, samples: prior, now: measurement.snapshot.fetchedAt,
                                     measuredAt: measurement.snapshot.fetchedAt, calendar: F.calendar)
        }
        let entry = try #require(legacy.display(at: F.sessionMeasured).ranked.first)
        #expect(entry.severity == .watch)
        #expect(legacy.display(at: F.sessionMeasured).urgentCount == 0)

        // iPhone picks: a pick made after the update is scoped per Mac; the pre-0.7 key is never rewritten.
        var picks = MainBarPicks(legacy: ["cursor": "grok-bot"])
        picks.set("total", device: "mac", instance: "cursor")
        #expect(picks.legacy == ["cursor": "grok-bot"] as [String: String])
        #expect(picks.pick(device: "mac", instance: "cursor") == "total")
        #expect(picks.pick(device: "other", instance: "cursor") == "grok-bot")
        // Mac menu bar: a typed pick is stored under the existing key and reads back unchanged.
        let typed = MenuBarSource.window("cursor", windowID: "grok-bot")
        #expect(MenuBarSource(storageKey: typed.storageKey) == typed)
        #expect(MenuBarPreferences.sourceKey == "menuBarSource")
    }

    /// Widgets updated while a pre-0.7 Mac (or one keeping evidence local) still writes the App Group file: the
    /// installed tiles draw the reading with a labelled local estimate, never red, and keep their timeline entries.
    @Test func updatedWidgetsReadAnOldMacsFile() throws {
        let old = #"{"schemaVersion":1,"deviceID":"mac","deviceName":"Mac","snapshots":[{"provider":"claude","instanceID":"claude","windows":[{"id":"session","kind":"session","title":"Session","usedPercent":97,"resetsAt":"2026-12-13T01:39:00Z","prominent":true}],"credits":[],"resetCreditExpiries":[],"fetchedAt":"2026-12-13T01:03:00Z","deviceName":"Mac"}],"costs":[],"updatedAt":"2026-12-13T01:03:05Z"}"#
        let payload = try DevicePayload.decode(Data(old.utf8))
        let now = F.sessionMeasured
        #expect(WidgetContent.providerState(.success(payload), provider: .claude) == .ready)
        let tile = try WidgetContent.tile(payload, provider: .claude, picks: [:], size: .small, now: now).get()
        let main = try #require(tile.main)
        #expect(main.limit.sourceKey == "session")
        #expect(main.limit.evidence?.isLocal == true)
        #expect(main.severity != nil && main.severity != .likely && main.severity != .reached)
        #expect(WidgetContent.rows(payload, picks: [:], limit: 4, now: now).rows.count == 1)
        #expect(WidgetContent.entryDates(for: payload, now: now).count > 1)
    }

    /// Widgets placed under 0.6.4 are found again after the update: every kind it registered is still registered,
    /// spelled the same (WidgetKit matches an installed widget by kind alone).
    @Test func installedWidgetKindsSurviveTheUpdate() {
        let shipped064: [String] = [
            "cz.zmrhal.QuotaVadis.switcher", "cz.zmrhal.QuotaVadis.overview", "cz.zmrhal.QuotaVadis.pace",
            "cz.zmrhal.QuotaVadis.fixed.claude", "cz.zmrhal.QuotaVadis.fixed.codex", "cz.zmrhal.QuotaVadis.fixed.cursor",
            "cz.zmrhal.QuotaVadis.fixed.antigravity", "cz.zmrhal.QuotaVadis.provider",
        ]
        let registered = QuotaWidgetKind.all
        #expect(registered == shipped064)
        #expect(Set(registered).count == registered.count)
    }
}
