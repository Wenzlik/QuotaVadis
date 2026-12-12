import Foundation
@testable import QuotaCore

/// Synthetic readings for the Astra 6.3 redesign (Docs/redesign-astra-6.3.md §4.6). Fixed clocks in GMT, five-minute
/// samples with linear rises across the last hour. No live data: these reproduce the two documented times only.
///
/// `Intended` holds the values the proposed estimator (§4.2–4.5) must produce. `RateEstimatorTests` and
/// `IntendedForecastTests` hold `RateEstimator` to them (phase B2), `IntendedRiskTests` the risk policy (phase B3).
enum AssessmentFixtures {
    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "GMT")!
        return c
    }()

    static func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    /// One limit as measured at `measuredAt`, with the history a host would have kept up to then.
    struct Timeline {
        let window: UsageWindow
        let measuredAt: Date
        let samples: [UsageSample]

        /// The same limit as it read at an earlier sample time (a replay that starts there).
        func reading(at date: Date) -> Timeline {
            let kept = samples.filter { $0.at <= date }
            var earlier = window
            earlier.usedPercent = kept.last?.percent ?? window.usedPercent
            return Timeline(window: earlier, measuredAt: date, samples: kept)
        }

        /// The proposed estimator (phase B2) on the same readings.
        func evidence(staleAt: Date? = nil) -> Evidence? {
            RateEstimator.evidence(window: window, samples: samples, measuredAt: measuredAt, staleAt: staleAt,
                                   calendar: AssessmentFixtures.calendar)
        }

        func forecast(now: Date? = nil) -> UsageForecast? {
            UsageForecaster.forecast(window: window, samples: samples, now: now ?? measuredAt, measuredAt: measuredAt,
                                     calendar: AssessmentFixtures.calendar)
        }
    }

    /// `count` samples five minutes apart ending at `end`, rising linearly from `from` to `to`.
    static func linear(endingAt end: Date, from: Double, to: Double, count: Int = 13) -> [UsageSample] {
        (0..<count).map { i in
            let fraction = Double(i) / Double(count - 1)
            return UsageSample(at: end.addingTimeInterval(Double(i - count + 1) * 300), percent: from + (to - from) * fraction)
        }
    }

    // MARK: Cursor · Grok Bot — Sat 06:23, 31% used, resets Wed 22:57 (7-day window, 112h34 left)

    static let grokReset = date(2026, 12, 16, 22, 57)
    static let grokMeasured = AssessmentFixtures.date(2026, 12, 12, 6, 23)
    static func grokWindow(used: Double = 31) -> UsageWindow {
        UsageWindow(id: "grok-bot", kind: .weekly, title: "Grok Bot", usedPercent: used, resetsAt: grokReset, windowSeconds: 604_800)
    }

    /// Sustained rise: 25.0346% → 31% across the last hour.
    static let grokBurst = Timeline(window: grokWindow(), measuredAt: grokMeasured,
                                    samples: linear(endingAt: grokMeasured, from: 25.0346, to: 31))
    /// The same 31% reading after a single jump: flat at 25.0346% for the hour, then one step at the endpoint.
    static let grokOneJump = Timeline(window: grokWindow(), measuredAt: grokMeasured,
                                      samples: linear(endingAt: grokMeasured.addingTimeInterval(-300), from: 25.0346, to: 25.0346, count: 12)
                                        + [UsageSample(at: grokMeasured, percent: 31)])
    /// No change for the whole hour.
    static let grokFlat = Timeline(window: grokWindow(), measuredAt: grokMeasured,
                                   samples: linear(endingAt: grokMeasured, from: 31, to: 31))

    // MARK: Claude Code · Session — 01:03, 97% used, resets 01:39 (5-hour window, 36 min left)

    static let sessionReset = AssessmentFixtures.date(2026, 12, 13, 1, 39)
    static let sessionMeasured = AssessmentFixtures.date(2026, 12, 13, 1, 3)
    /// 11.7% at 00:03 → 97% at 01:03; the 00:58 reading is about 89.89%.
    static let sessionRise = Timeline(
        window: UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 97, resetsAt: sessionReset, windowSeconds: 18_000),
        measuredAt: sessionMeasured,
        samples: linear(endingAt: sessionMeasured, from: 11.7, to: 97))
    static let sessionEarlier = AssessmentFixtures.date(2026, 12, 13, 0, 58)

    /// §4.6 outcomes of the proposed policy. Rates in points per hour, times as instants.
    enum Intended {
        enum Grok {
            static let expectedPercent = 33.0       // even marker, ±0.05
            static let gap = -2.0                   // "near even"
            static let baselinePerHour = 0.5592
            static let baselineAtReset = 93.95
            static let recentPerHour = 5.9654
            static let blendedPerHour = 3.803
            static let blendedAtReset = 97.19       // central estimate
            static let recentScenarioFull = AssessmentFixtures.date(2026, 12, 12, 17, 57)   // "if the last 60 min continue"
            /// Low confidence: divergent recent rate on a long horizon. Score 0, no red, no alert.
            static let severity = "uncertain"
        }
        enum Session {
            static let expectedPercent = 88.0
            static let gap = 9.0
            static let baselinePerHour = 22.045
            static let baselineAtReset = 110.23
            static let blendedPerHour = 60.0
            static let likelyFull = AssessmentFixtures.date(2026, 12, 13, 1, 6)            // 33 min before reset
            /// Strong evidence, confirmed by the qualifying 00:58 reading. A fresh-only replay from 01:03 is Watch first.
            static let severity = "likely"
            static let freshOnlySeverity = "watch"
        }
    }
}
