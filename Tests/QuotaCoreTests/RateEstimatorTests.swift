import Foundation
import Testing
@testable import QuotaCore

/// Phase B2 · the proposed estimator (Docs/redesign-astra-6.3.md §4.3–4.4, §4.7) on synthetic readings.
struct RateEstimatorTests {
    private typealias F = AssessmentFixtures
    private let hour = 3_600.0

    // MARK: §4.6 worked replays

    @Test func grokReplayMatchesTheDocument() throws {
        let e = try #require(F.grokBurst.evidence())
        #expect(abs(try #require(e.baselinePerHour) - F.Intended.Grok.baselinePerHour) < 0.000_1)
        #expect(abs(try #require(e.recentPerHour) - F.Intended.Grok.recentPerHour) < 0.000_1)
        #expect(e.recentSpan == hour)
        #expect(e.sampleCount == 13)
        let estimate = try #require(e.estimate)
        #expect(abs(estimate.projectedPercent - F.Intended.Grok.blendedAtReset) < 0.01)
        #expect(estimate.crossing == nil)
        // The blend lasts at most an hour: the estimate is shown for 15 min after the measurement.
        #expect(estimate.validUntil == F.grokMeasured.addingTimeInterval(900))
        let scenario = try #require(e.scenario)
        let full = try #require(scenario.crossing)
        #expect(abs(full.timeIntervalSince(F.Intended.Grok.recentScenarioFull)) < 60)
        #expect(e.confidence == .low)
        #expect(e.reason == nil)
    }

    @Test func sessionReplayMatchesTheDocument() throws {
        let e = try #require(F.sessionRise.evidence())
        #expect(abs(try #require(e.baselinePerHour) - F.Intended.Session.baselinePerHour) < 0.001)
        let estimate = try #require(e.estimate)
        #expect(abs(estimate.projectedPercent - (97 + 60 * 0.6)) < 0.01)     // blended for all 36 remaining minutes
        let crossing = try #require(estimate.crossing)
        #expect(abs(crossing.timeIntervalSince(F.Intended.Session.likelyFull)) < 1)
        #expect(estimate.validUntil == crossing)                            // earlier than the 15-min lifetime
        #expect(e.confidence == .strong)
        #expect(try #require(e.baselineCrossing) < F.sessionReset)
        // The 00:58 reading qualifies on its own 55 min of history.
        let earlier = try #require(F.sessionRise.reading(at: F.sessionEarlier).evidence())
        #expect(earlier.confidence == .strong)
        #expect(earlier.estimate?.crossing != nil)
    }

    // MARK: Sparse, flat and short series

    @Test func sparseSeriesUsesTheBaseline() throws {
        let t = F.grokMeasured
        let samples = (1...4).map { UsageSample(at: t.addingTimeInterval(Double(-$0) * 2_400), percent: 31 - Double($0)) }
        let e = try #require(RateEstimator.evidence(window: F.grokWindow(), samples: samples, measuredAt: t, calendar: F.calendar))
        #expect(e.sampleCount == 1)                                         // a 40-min gap breaks the recent series
        #expect(e.recentPerHour == nil)
        #expect(e.recentWeight == 0)
        #expect(abs(try #require(e.estimate).projectedPercent - F.Intended.Grok.baselineAtReset) < 0.01)
        #expect(e.scenario == nil)
    }

    @Test func flatHourKeepsTheBaselineAndNoScenario() throws {
        let e = try #require(F.grokFlat.evidence())
        #expect(e.recentPerHour == 0)
        #expect(e.recentWeight == 0)
        #expect(e.scenario == nil)
        #expect(e.risingIntervals == 0)
        #expect(abs(try #require(e.estimate).projectedPercent - F.Intended.Grok.baselineAtReset) < 0.01)
        #expect(e.confidence == .moderate)
    }

    /// An integer feed that ticks below its resolution is flat; a rise in one interval only cannot blend.
    @Test func subResolutionAndSingleRiseDoNotBlend() throws {
        let t = F.grokMeasured
        let ticks = F.linear(endingAt: t, from: 30.95, to: 31)              // 0.05 points over an hour
        var integer = F.grokWindow()
        integer.usedPercent = 31
        let flat = try #require(RateEstimator.evidence(for: RateInput(window: integer, measuredAt: t, calendar: F.calendar),
                                                       history: ticks.map { UsageSample(at: $0.at, percent: $0.percent.rounded()) }))
        #expect(flat.scenario == nil)
        #expect(flat.recentWeight == 0)
        let fractional = try #require(RateEstimator.evidence(window: F.grokWindow(), samples: ticks, measuredAt: t, calendar: F.calendar))
        #expect(fractional.recentWeight == 0)                               // 0.05 < 0.1 resolution
        #expect(fractional.scenario == nil)
    }

    // MARK: Boundaries

    /// Exactly 100% at reset is no early crossing, nor is one within the one-second tolerance.
    @Test func exactResetIsNoCrossing() throws {
        let t = F.grokMeasured
        let half = UsageWindow(id: "x", kind: .session, title: "X", usedPercent: 50, resetsAt: t.addingTimeInterval(4_096),
                               windowSeconds: 8_192, durationOrigin: .reported)
        let e = try #require(RateEstimator.evidence(window: half, samples: [], measuredAt: t))
        let estimate = try #require(e.estimate)
        #expect(abs(estimate.projectedPercent - 100) < 1e-9)
        #expect(estimate.crossing == nil)
        var tiny = half
        tiny.usedPercent = 50.001
        #expect(try #require(RateEstimator.evidence(window: tiny, samples: [], measuredAt: t)?.estimate).crossing == nil)
        var over = half
        over.usedPercent = 51
        #expect(try #require(RateEstimator.evidence(window: over, samples: [], measuredAt: t)?.estimate).crossing != nil)
    }

    /// A measured zero is a zero rate: it fits, with no crossing and no infinity anywhere.
    @Test func zeroRateFitsWithoutCrossing() throws {
        let t = F.grokMeasured
        let e = try #require(RateEstimator.evidence(window: F.grokWindow(used: 0), samples: F.linear(endingAt: t, from: 0, to: 0),
                                                    measuredAt: t, calendar: F.calendar))
        #expect(e.baselinePerHour == 0)
        #expect(e.estimate?.projectedPercent == 0)
        #expect(e.estimate?.crossing == nil)
        #expect(e.baselineCrossing == nil)
        #expect(e.scenario == nil)
    }

    /// Measured 100% is reached, not a prediction: no crossing, demand stays at least the reading.
    @Test func measuredFullIsNotAPrediction() throws {
        let e = try #require(RateEstimator.evidence(window: F.grokWindow(used: 100), samples: [], measuredAt: F.grokMeasured,
                                                    calendar: F.calendar))
        #expect(e.estimate?.crossing == nil)
        #expect(try #require(e.estimate).projectedPercent >= 100)
    }

    // MARK: Unknown dates

    @Test func unknownResetHasNoEstimate() throws {
        var window = F.grokWindow()
        window.resetsAt = nil
        let e = try #require(RateEstimator.evidence(window: window, samples: F.grokBurst.samples, measuredAt: F.grokMeasured))
        #expect(e.estimate == nil)
        #expect(e.scenario == nil)
        #expect(e.reason == .missingReset)
        #expect(e.confidence == nil)
    }

    /// Unknown start, known reset: no baseline and no central estimate, only a low-confidence conditional scenario.
    @Test func unknownStartGivesOnlyAConditionalScenario() throws {
        let model = UsageWindow(id: "spark", kind: .model, title: "Spark", usedPercent: 31, resetsAt: F.grokReset)
        let e = try #require(RateEstimator.evidence(window: model, samples: F.grokBurst.samples, measuredAt: F.grokMeasured))
        #expect(e.baselinePerHour == nil)
        #expect(e.estimate == nil)
        #expect(e.scenario?.crossing != nil)
        #expect(e.confidence == .low)
        #expect(e.reason == .missingStart)
        // An unknown provenance is no start either, even when the mapper put in a fallback length.
        var fallback = F.grokWindow()
        fallback.durationOrigin = .unknown
        #expect(RateEstimator.evidence(window: fallback, samples: [], measuredAt: F.grokMeasured)?.baselinePerHour == nil)
    }

    /// The first quarter hour of a session is learning, the first half hour low confidence.
    @Test func youngWindowIsLearningThenLow() throws {
        let reset = F.grokMeasured.addingTimeInterval(5 * hour - 600)
        let session = UsageWindow(id: "s", kind: .session, title: "S", usedPercent: 4, resetsAt: reset, windowSeconds: 18_000)
        #expect(RateEstimator.evidence(window: session, samples: [], measuredAt: F.grokMeasured)?.reason == .learning)
        let later = F.grokMeasured.addingTimeInterval(600)                  // 20 min into the window
        let e = try #require(RateEstimator.evidence(window: session, samples: [], measuredAt: later))
        #expect(e.estimate != nil)
        #expect(e.confidence == .low)
    }

    /// An unexplained reset-sized drop with unchanged dates withholds the start-based average.
    @Test func unexplainedBreakWithholdsTheBaseline() throws {
        let t = F.grokMeasured
        let samples = [UsageSample(at: t.addingTimeInterval(-1_200), percent: 40), UsageSample(at: t.addingTimeInterval(-600), percent: 30)]
        let e = try #require(RateEstimator.evidence(window: F.grokWindow(), samples: samples, measuredAt: t, calendar: F.calendar))
        #expect(e.baselinePerHour == nil)
        #expect(e.estimate == nil)
    }

    /// The same through the production path: the history truncates at the drop, yet records the break, so the
    /// estimator still withholds the start-based average (legacy and revised acceptance alike).
    @Test func unexplainedBreakSurvivesTheHistoryPath() throws {
        let t = F.grokMeasured
        func snap(_ used: Double, at offset: TimeInterval) -> UsageSnapshot {
            UsageSnapshot(provider: .cursor, account: nil, plan: nil, windows: [F.grokWindow(used: used)],
                          fetchedAt: t.addingTimeInterval(offset), deviceName: "test")
        }
        for revised in [false, true] {
            var history = UsageHistory()
            history.recordMeasurement(snap(40, at: -1_200), revised: revised)
            history.recordMeasurement(snap(30, at: -600), revised: revised)
            let current = snap(30.5, at: 0)
            history.recordMeasurement(current, revised: revised)
            #expect(history.samples(instanceID: "cursor", windowID: "grok-bot").map(\.percent) == [30, 30.5])
            let frame = AssessmentEngine.ingest([MeasurementInput(snapshot: current, name: "Cursor", failed: false,
                                                                  staleAt: t.addingTimeInterval(900))],
                                                deviceID: "mac", history: history, previous: [:], calendar: F.calendar)
            let e = try #require(frame.limits.first?.evidence)
            #expect(e.baselinePerHour == nil, "revised: \(revised)")
            #expect(e.estimate == nil, "revised: \(revised)")
        }
    }

    /// A capped budget falling 60% → 30% with an unchanged reset: its series has no start of its own, yet the break
    /// is recorded, so the plan window's start (borrowed by the assessment) gives no start-based average (§4.7).
    @Test func budgetBreakWithholdsTheBorrowedBaseline() throws {
        let t = F.grokMeasured
        let reset = t.addingTimeInterval(15 * 86_400)
        func snap(_ used: Double, at offset: TimeInterval) -> UsageSnapshot {
            UsageSnapshot(provider: .cursor, account: nil, plan: nil, windows: [
                UsageWindow(id: "plan", kind: .monthly, title: "Included", usedPercent: 50, resetsAt: reset,
                            windowSeconds: 30 * 86_400, durationOrigin: .reported),
            ], credits: [
                UsageCredits(id: "od", title: "On-demand", used: used, limit: 20, resetsAt: reset, role: .cappedBudget),
            ], fetchedAt: t.addingTimeInterval(offset), deviceName: "test")
        }
        var history = UsageHistory()
        history.recordMeasurement(snap(12, at: -1_200), revised: true)
        history.recordMeasurement(snap(6, at: -600), revised: true)
        let current = snap(6.1, at: 0)
        history.recordMeasurement(current, revised: true)
        let od = UsageHistory.creditKey(instanceID: "cursor", creditID: "od")
        #expect(history.unexplainedBreak(for: od) == t.addingTimeInterval(-600))
        let frame = AssessmentEngine.ingest([MeasurementInput(snapshot: current, name: "Cursor", failed: false,
                                                              staleAt: t.addingTimeInterval(900))],
                                            deviceID: "mac", history: history, previous: [:], calendar: F.calendar)
        let budget = try #require(frame.limits.first { $0.kind == .budget })
        #expect(budget.reading.start != nil)
        #expect(budget.evidence?.baselinePerHour == nil)
        #expect(budget.evidence?.estimate == nil)
    }

    // MARK: Units and calendars

    /// $12 of a $20 cap halfway through a known 30-day cycle: 60%, baseline demand $24, budget reached on day 25.
    @Test func cappedDollarsProjectNativeDemand() throws {
        let t = F.grokMeasured
        let cap = UsageCredits(id: "od", title: "On-demand", used: 12, limit: 20, resetsAt: t.addingTimeInterval(15 * 86_400),
                               role: .cappedBudget)
        let input = try #require(RateInput(credits: cap, measuredAt: t, start: t.addingTimeInterval(-15 * 86_400), origin: .reported))
        #expect(abs(input.used - 60) < 1e-9)
        #expect(abs(try #require(input.resolution) - 0.05) < 1e-12)         // one cent of $20
        let e = try #require(RateEstimator.evidence(for: input, history: []))
        let estimate = try #require(e.estimate)
        #expect(abs(estimate.projectedAmount(cap: 20) - 24) < 1e-9)
        #expect(abs(try #require(estimate.crossing).timeIntervalSince(t) - 10 * 86_400) < 1)
        // No cap: no ratio, no estimate.
        #expect(RateInput(credits: UsageCredits(id: "od", title: "On-demand", used: 12, limit: nil), measuredAt: t, start: nil) == nil)
    }

    /// A monthly window across the end of summer time is 745 hours long; elapsed time is counted in absolute hours.
    @Test func monthAcrossDSTUsesAbsoluteHours() throws {
        var prague = Calendar(identifier: .gregorian)
        prague.timeZone = TimeZone(identifier: "Europe/Prague")!
        let reset = prague.date(from: DateComponents(year: 2026, month: 11, day: 1))!
        let t = prague.date(from: DateComponents(year: 2026, month: 10, day: 26))!
        let monthly = UsageWindow(id: "m", kind: .monthly, title: "Monthly", usedPercent: 60.1, resetsAt: reset,
                                  durationOrigin: .reported)
        #expect(monthly.windowLength(calendar: prague) == 745 * hour)
        let e = try #require(RateEstimator.evidence(window: monthly, samples: [], measuredAt: t, calendar: prague))
        #expect(try #require(e.baselinePerHour) == 60.1 / 601)
        #expect(abs(try #require(e.estimate).projectedPercent - (60.1 + 60.1 / 601 * 144)) < 1e-9)
        // A calendar-derived month is approximate: at most low confidence.
        var estimated = monthly
        estimated.durationOrigin = .calendarEstimate
        #expect(RateEstimator.evidence(window: estimated, samples: [], measuredAt: t, calendar: prague)?.confidence == .low)
    }

    // MARK: Invariants

    /// Whatever the input, every number is finite, the weight bounded, demand never below the reading, a crossing
    /// strictly between measurement and reset, and nothing valid after its stale deadline.
    @Test func outputsAreFiniteAndOrdered() {
        let t = F.grokMeasured
        let usages: [Double] = [0, 0.5, 31, 99.99, 100, 150]
        let resets: [TimeInterval] = [-60, 0, 1, 600, 36 * 60, 4 * 86_400]
        let histories: [[UsageSample]] = [
            [], F.grokBurst.samples, F.grokFlat.samples, F.grokOneJump.samples,
            [UsageSample(at: t, percent: 5), UsageSample(at: t, percent: 7)],                         // duplicate times
            F.linear(endingAt: t, from: 60, to: 20),                                                  // falling
            [UsageSample(at: t.addingTimeInterval(-300), percent: .nan), UsageSample(at: t.addingTimeInterval(-200), percent: .infinity)],
        ]
        for used in usages {
            for offset in resets {
                for history in histories {
                    var window = F.grokWindow(used: used)
                    window.resetsAt = t.addingTimeInterval(offset)
                    let staleAt = t.addingTimeInterval(900)
                    guard let e = RateEstimator.evidence(window: window, samples: history, measuredAt: t, staleAt: staleAt) else {
                        Issue.record("valid input without evidence"); continue
                    }
                    let numbers = [e.baselinePerHour, e.recentPerHour, e.recentWeight, e.recentSpan,
                                   e.estimate?.projectedPercent, e.scenario?.projectedPercent].compactMap { $0 }
                    #expect(numbers.allSatisfy { $0.isFinite })
                    #expect((0...0.6).contains(e.recentWeight))
                    for projection in [e.estimate, e.scenario].compactMap({ $0 }) {
                        #expect(projection.projectedPercent >= used - 1e-9)
                        #expect(projection.validUntil <= staleAt)
                        if let crossing = projection.crossing {
                            #expect(crossing > t && crossing < window.resetsAt!)
                        }
                    }
                    if offset <= 0 { #expect(e.estimate == nil && e.reason == .awaitingReset) }
                }
            }
        }
        for bad in [-1, Double.nan, .infinity, .greatestFiniteMagnitude] {
            #expect(RateEstimator.evidence(window: F.grokWindow(used: bad), samples: [], measuredAt: t) == nil)
        }
        // Finite but huge: rejected rather than overflowing the baseline (u / a) to infinity 15 min into a window.
        let young = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: .greatestFiniteMagnitude,
                                resetsAt: t.addingTimeInterval(18_000 - 900), windowSeconds: 18_000)
        #expect(RateEstimator.evidence(window: young, samples: [], measuredAt: t) == nil)
        // The largest accepted reading stays finite end to end; a huge sample in the history is ignored.
        var big = young
        big.usedPercent = RateEstimator.maxPercent
        let e = RateEstimator.evidence(window: big, samples: [UsageSample(at: t.addingTimeInterval(-600), percent: .greatestFiniteMagnitude)],
                                       measuredAt: t)
        let numbers = [e?.baselinePerHour, e?.recentPerHour, e?.estimate?.projectedPercent].compactMap { $0 }
        #expect(numbers.allSatisfy { $0.isFinite })
    }
}
