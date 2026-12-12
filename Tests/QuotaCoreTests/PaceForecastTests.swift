import Foundation
import Testing
@testable import QuotaCore

struct PaceForecastTests {
    private let cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Prague")!
        return c
    }()

    @Test func windowLengthByKindAndOverride() {
        let reset = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 10:00 UTC
        #expect(UsageWindow(id: "s", kind: .session, title: "S", usedPercent: 0, resetsAt: reset).windowLength(calendar: cal) == 18_000)
        #expect(UsageWindow(id: "w", kind: .weekly, title: "W", usedPercent: 0, resetsAt: reset).windowLength(calendar: cal) == 604_800)
        #expect(UsageWindow(id: "m", kind: .monthly, title: "M", usedPercent: 0, resetsAt: reset).windowLength(calendar: cal) != nil)
        #expect(UsageWindow(id: "m", kind: .model, title: "M", usedPercent: 0, resetsAt: reset).windowLength(calendar: cal) == nil)
        #expect(UsageWindow(id: "c", kind: .credits, title: "C", usedPercent: 0, resetsAt: reset).windowLength(calendar: cal) == nil)
        #expect(UsageWindow(id: "x", kind: .session, title: "X", usedPercent: 0, resetsAt: reset, windowSeconds: 7_200).windowLength(calendar: cal) == 7_200)
        #expect(UsageWindow(id: "x", kind: .session, title: "X", usedPercent: 0, resetsAt: nil).windowLength(calendar: cal) == 18_000)
    }

    @Test func paceSessionWindow() throws {
        let reset = Date(timeIntervalSince1970: 1_735_689_600) // 10:00
        let start = reset.addingTimeInterval(-18_000) // 05:00
        let now = start.addingTimeInterval(10_800) // 08:00 -> 60% elapsed
        let window = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 40, resetsAt: reset)

        let pace = try #require(window.pace(now: now, calendar: cal))
        #expect(abs(pace.elapsedFraction - 0.6) < 0.001)
        #expect(abs(pace.expectedPercent - 60) < 0.001)
        #expect(abs(pace.deltaPercent - (-20)) < 0.001)
        #expect(pace.status == .under)
        #expect(pace.label == "20% under pace")

        let over = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 75, resetsAt: reset)
        let pace2 = try #require(over.pace(now: now, calendar: cal))
        #expect(pace2.status == .over)
        #expect(pace2.label == "15% over pace")

        let on = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 62, resetsAt: reset)
        let pace3 = try #require(on.pace(now: now, calendar: cal))
        #expect(pace3.status == .onPace)
        #expect(pace3.label == "on pace")

        #expect(window.pace(now: start.addingTimeInterval(-1), calendar: cal) == nil)
        #expect(window.pace(now: reset, calendar: cal) == nil)
    }

    @Test func paceExplanation() {
        let marker = "The marker on the bar shows the even pace."
        #expect(UsagePace(elapsedFraction: 0.884, expectedPercent: 88.4, deltaPercent: 8.6).explanation
                == "9% over pace: you've used 97%, an even pace would be 88% by now (window elapsed 88%). \(marker)")
        #expect(UsagePace(elapsedFraction: 0.6, expectedPercent: 60, deltaPercent: -48).explanation
                == "48% under pace: you've used 12%, an even pace would be 60% by now (window elapsed 60%). \(marker)")
        #expect(UsagePace(elapsedFraction: 0.6, expectedPercent: 60, deltaPercent: 2).explanation
                == "On pace: you've used 62%, an even pace would be 60% by now (window elapsed 60%); within 3 points counts as on pace. \(marker)")
    }

    @Test func paceExplanationEdges() {
        // Each number is rounded on its own: 51.4 -> 51, 47.6 -> 48, even though the label rounds 3.8 to 4.
        let mixed = UsagePace(elapsedFraction: 0.476, expectedPercent: 47.6, deltaPercent: 3.8)
        #expect(mixed.label == "4% over pace")
        #expect(mixed.explanation.hasPrefix("4% over pace: you've used 51%, an even pace would be 48% by now (window elapsed 48%)."))
        // Window just started.
        #expect(UsagePace(elapsedFraction: 0, expectedPercent: 0, deltaPercent: 5).explanation
                .hasPrefix("5% over pace: you've used 5%, an even pace would be 0% by now (window elapsed 0%)."))
        // Window almost over.
        #expect(UsagePace(elapsedFraction: 0.996, expectedPercent: 99.6, deltaPercent: -9.6).explanation
                .hasPrefix("10% under pace: you've used 90%, an even pace would be 100% by now (window elapsed 100%)."))
        // The 3-point boundary: below is on pace, at it the label and the text carry the number.
        #expect(UsagePace(elapsedFraction: 0.5, expectedPercent: 50, deltaPercent: 2.99).explanation
                .hasPrefix("On pace: you've used 53%, an even pace would be 50% by now"))
        #expect(UsagePace(elapsedFraction: 0.5, expectedPercent: 50, deltaPercent: 3).explanation
                .hasPrefix("3% over pace: you've used 53%, an even pace would be 50% by now"))
        #expect(UsagePace(elapsedFraction: 0.5, expectedPercent: 50, deltaPercent: -3).explanation
                .hasPrefix("3% under pace: you've used 47%, an even pace would be 50% by now"))
        // Out-of-range inputs are clamped to 0...100 for the even pace and elapsed share.
        #expect(UsagePace(elapsedFraction: 1.006, expectedPercent: 100.6, deltaPercent: -10.6).explanation
                .hasPrefix("11% under pace: you've used 90%, an even pace would be 100% by now (window elapsed 100%)."))
    }

    @Test func forecastRecentRate() throws {
        let reset = Date(timeIntervalSince1970: 1_735_689_600 + 7_200) // +2h
        let now = reset.addingTimeInterval(-7_200)
        let window = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 50, resetsAt: reset)
        let samples = (0..<6).map { i in
            UsageSample(at: now.addingTimeInterval(Double(i - 5) * 360), percent: 40 + Double(i) * 2)
        } // 40..50 over 30 min ending at now -> 20 pt/h
        let f = try #require(UsageForecaster.forecast(window: window, samples: samples, now: now, calendar: cal))
        #expect(abs(f.projectedPercent - 90) < 0.5)
        #expect(f.risk == .watch)
        #expect(f.runsOutAt == nil)
        #expect(f.basis == .recent)
        #expect(abs(f.ratePerHour - 20) < 0.5)
    }

    @Test func forecastRunsOut() throws {
        let reset = Date(timeIntervalSince1970: 1_735_689_600 + 7_200)
        let now = reset.addingTimeInterval(-7_200)
        let window = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 60, resetsAt: reset)
        let samples = (0..<6).map { i in
            UsageSample(at: now.addingTimeInterval(Double(i - 5) * 360), percent: 40 + Double(i) * 4)
        } // 40..60 over 30 min -> 40 pts/h
        let f = try #require(UsageForecaster.forecast(window: window, samples: samples, now: now, calendar: cal))
        #expect(f.risk == .atRisk)
        let runsOut = try #require(f.runsOutAt)
        #expect(abs(runsOut.timeIntervalSince(now) - 3_600) < 1, "runsOutAt should be now + 1h")
        #expect(f.label(now: now, calendar: cal, locale: Locale(identifier: "en_US_POSIX")).contains("before reset"))
    }

    @Test func forecastWindowAverageFallback() throws {
        let reset = Date(timeIntervalSince1970: 1_735_689_600 + 7_200)
        let now = reset.addingTimeInterval(-7_200)
        let window = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 30, resetsAt: reset, windowSeconds: 18_000)
        let f = try #require(UsageForecaster.forecast(window: window, samples: [], now: now, calendar: cal))
        #expect(f.basis == .windowAverage)
        #expect(abs(f.ratePerHour - 10) < 0.01) // 30 pts / 3 h = 10 pt/h
        #expect(abs(f.projectedPercent - 50) < 0.5) // 30 + 10 * 2
    }

    @Test func forecastNilWhenNoData() {
        let reset = Date(timeIntervalSince1970: 1_735_689_600 + 7_200)
        let now = reset.addingTimeInterval(-7_200)
        let window = UsageWindow(id: "s", kind: .model, title: "Model", usedPercent: 30, resetsAt: reset)
        #expect(UsageForecaster.forecast(window: window, samples: [], now: now, calendar: cal) == nil)
    }

    @Test func forecastResetDrop() throws {
        let reset = Date(timeIntervalSince1970: 1_735_689_600 + 7_200)
        let now = reset.addingTimeInterval(-7_200)
        let window = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 10, resetsAt: reset)
        let samples = [
            UsageSample(at: now.addingTimeInterval(-3_600), percent: 80),
            UsageSample(at: now.addingTimeInterval(-1_800), percent: 90),
            UsageSample(at: now.addingTimeInterval(-600), percent: 5),
        ]
        let f = try #require(UsageForecaster.forecast(window: window, samples: samples, now: now, calendar: cal))
        // Samples before the drop are discarded: 5 -> 10 over the last 10 min = 30 pt/h, 10 + 30 * 2 = 70.
        #expect(f.basis == .recent)
        #expect(abs(f.ratePerHour - 30) < 0.01)
        #expect(abs(f.projectedPercent - 70) < 0.01)
    }

    @Test func forecastIgnoresOnePointDip() throws {
        // Integer providers (Codex) can dip 51 -> 50 within the same window; that is not a reset.
        let reset = Date(timeIntervalSince1970: 1_735_689_600 + 7_200)
        let now = reset.addingTimeInterval(-7_200)
        let window = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 50, resetsAt: reset)
        let samples = [
            UsageSample(at: now.addingTimeInterval(-1_800), percent: 40),
            UsageSample(at: now.addingTimeInterval(-1_200), percent: 46),
            UsageSample(at: now.addingTimeInterval(-600), percent: 51),
            UsageSample(at: now.addingTimeInterval(-300), percent: 50),
        ]
        let f = try #require(UsageForecaster.forecast(window: window, samples: samples, now: now, calendar: cal))
        // 40 -> 50 over 30 min = 20 pt/h, 50 + 20 * 2 = 90 (a reset would leave only 300 s -> window average).
        #expect(f.basis == .recent)
        #expect(abs(f.ratePerHour - 20) < 0.01)
        #expect(abs(f.projectedPercent - 90) < 0.01)
        #expect(!UsageForecaster.isReset(from: 51, to: 50))
        #expect(UsageForecaster.isReset(from: 3, to: 0))
        #expect(UsageForecaster.isReset(from: 60, to: 50))
    }

    @Test func forecastExhausted() throws {
        let reset = Date(timeIntervalSince1970: 1_735_689_600 + 7_200)
        let now = reset.addingTimeInterval(-7_200)
        let window = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 100, resetsAt: reset)
        let f = try #require(UsageForecaster.forecast(window: window, samples: [], now: now, calendar: cal))
        #expect(f.risk == .exhausted)
        #expect(f.label() == "limit reached")
        #expect(f.runsOutAt == nil)
    }

    /// Regression: Session 16% / Weekly 2% / Codex 26% showed "fits, ends at ~16/2/26%". A flat last hour gave a
    /// recent rate of 0, so the "projection" was the current value. It must fall back to the window average.
    @Test func flatLastHourIsNotAProjectionOfCurrent() throws {
        let locale = Locale(identifier: "en_US_POSIX")
        let reset = Date(timeIntervalSince1970: 1_735_689_600)
        let now = reset.addingTimeInterval(-7_200) // session: 3 h elapsed, 2 h left
        let flat = (0...12).map { UsageSample(at: now.addingTimeInterval(Double(-300 * $0)), percent: 16) }
        let session = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 16, resetsAt: reset)
        let f = try #require(UsageForecaster.forecast(window: session, samples: flat, now: now, calendar: cal))
        #expect(f.basis == .windowAverage)
        #expect(abs(f.ratePerHour - 16.0 / 3) < 0.01)
        #expect(abs(f.projectedPercent - (16 + 16.0 / 3 * 2)) < 0.01) // ~26.7
        #expect(f.label(now: now, calendar: cal, locale: locale) == "fits, ends at ~27%")

        // Weekly 2% one day in, flat for the last hour: 2 + 2 pt/day * 6 days = 14.
        let weekReset = now.addingTimeInterval(6 * 86_400)
        let weekly = UsageWindow(id: "w", kind: .weekly, title: "Weekly", usedPercent: 2, resetsAt: weekReset)
        let flat2 = flat.map { UsageSample(at: $0.at, percent: 2) }
        let w = try #require(UsageForecaster.forecast(window: weekly, samples: flat2, now: now, calendar: cal))
        #expect(abs(w.projectedPercent - 14) < 0.01)
        #expect(w.projectedPercent > weekly.usedPercent)
    }

    @Test func projectionIsCurrentPlusRateTimesRemaining() throws {
        let reset = Date(timeIntervalSince1970: 1_735_689_600)
        let now = reset.addingTimeInterval(-3 * 86_400)
        let window = UsageWindow(id: "w", kind: .weekly, title: "Weekly", usedPercent: 30, resetsAt: reset)
        let samples = [UsageSample(at: now.addingTimeInterval(-3_600), percent: 29), UsageSample(at: now, percent: 30)]
        let f = try #require(UsageForecaster.forecast(window: window, samples: samples, now: now, calendar: cal))
        #expect(f.basis == .recent)
        #expect(abs(f.ratePerHour - 1) < 0.001)
        #expect(abs(f.projectedPercent - (30 + 1 * 72)) < 0.01)
        #expect(f.risk == .atRisk) // 30 + 72 > 100: runs out ~70 h from now
    }

    @Test func zeroRateIsAMeasurementNotMissingData() throws {
        // Nothing used one hour into a session: a measured rate of 0 projects 0, honestly.
        let reset = Date(timeIntervalSince1970: 1_735_689_600)
        let now = reset.addingTimeInterval(-4 * 3_600)
        let window = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 0, resetsAt: reset)
        let f = try #require(UsageForecaster.forecast(window: window, samples: [], now: now, calendar: cal))
        #expect(f.basis == .windowAverage)
        #expect(f.ratePerHour == 0)
        #expect(f.projectedPercent == 0)
        #expect(f.risk == .safe)
    }

    @Test func notEnoughDataGivesNoForecast() {
        let reset = Date(timeIntervalSince1970: 1_735_689_600)
        let now = reset.addingTimeInterval(-7_200)
        // No known start (model window) and a flat hour: used to project the current 26%, now no forecast.
        let model = UsageWindow(id: "m", kind: .model, title: "Model", usedPercent: 26, resetsAt: reset)
        let flat = (0...12).map { UsageSample(at: now.addingTimeInterval(Double(-300 * $0)), percent: 26) }
        #expect(UsageForecaster.forecast(window: model, samples: flat, now: now, calendar: cal) == nil)
        // Window just started (< 5 min) and no history.
        let session = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 3, resetsAt: reset)
        let justStarted = reset.addingTimeInterval(-18_000 + 120)
        #expect(UsageForecaster.forecast(window: session, samples: [], now: justStarted, calendar: cal) == nil)
        // Without a forecast the risk is the usage level, never a forecast's "fits".
        #expect(UsageForecast.Risk(usedPercent: 26, forecast: nil) == .safe)
        #expect(UsageForecast.Risk(usedPercent: 95, forecast: nil) == .atRisk)
    }

    @Test func staleMeasurementGivesNoForecast() throws {
        let reset = Date(timeIntervalSince1970: 1_735_689_600)
        let start = reset.addingTimeInterval(-7 * 86_400)
        let measured = start.addingTimeInterval(86_400) // 50% one day into the week
        let weekly = UsageWindow(id: "w", kind: .weekly, title: "Weekly", usedPercent: 50, resetsAt: reset)
        // Refreshes failing for 2 h: the old 50% is not current usage, so no projection (and no warning).
        #expect(UsageForecaster.forecast(window: weekly, samples: [], now: measured.addingTimeInterval(7_200),
                                         measuredAt: measured, staleAfter: 900, calendar: cal) == nil)
        // Fresh enough: the window average runs to the measurement, not to the clock (50% per 24 h).
        let f = try #require(UsageForecaster.forecast(window: weekly, samples: [], now: measured.addingTimeInterval(600),
                                                      measuredAt: measured, staleAfter: 900, calendar: cal))
        #expect(f.basis == .windowAverage)
        #expect(abs(f.ratePerHour - 50.0 / 24) < 0.000_1)
        // A stale 100% is "last measured at 100%", not a live exhausted forecast (§4.1.4).
        let full = UsageWindow(id: "w", kind: .weekly, title: "Weekly", usedPercent: 100, resetsAt: reset)
        #expect(UsageForecaster.forecast(window: full, samples: [], now: measured.addingTimeInterval(7_200),
                                         measuredAt: measured, staleAfter: 900, calendar: cal) == nil)
        let current = try #require(UsageForecaster.forecast(window: full, samples: [], now: measured.addingTimeInterval(60),
                                                            measuredAt: measured, staleAfter: 900, calendar: cal))
        #expect(current.risk == .exhausted)
        #expect(ProviderSyncStatus.staleAfter(refreshInterval: 1_800) == 3_660)
    }

    @Test func resetInThePastOrNowGivesNoForecast() {
        let reset = Date(timeIntervalSince1970: 1_735_689_600)
        let window = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 40, resetsAt: reset)
        #expect(UsageForecaster.forecast(window: window, samples: [], now: reset, calendar: cal) == nil)
        #expect(UsageForecaster.forecast(window: window, samples: [], now: reset.addingTimeInterval(60), calendar: cal) == nil)
        let noReset = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 40, resetsAt: nil)
        #expect(UsageForecaster.forecast(window: noReset, samples: [], now: reset, calendar: cal) == nil)
    }

    @Test func windowEdges() throws {
        let reset = Date(timeIntervalSince1970: 1_735_689_600)
        let window = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 50, resetsAt: reset)
        // One second before the reset: projection is current + rate * 1 s.
        let late = reset.addingTimeInterval(-1)
        let f = try #require(UsageForecaster.forecast(window: window, samples: [], now: late, calendar: cal))
        #expect(f.projectedPercent > 50 && f.projectedPercent < 50.01)
        #expect(f.runsOutAt == nil)
        // Exactly 5 min into the window: the window average is just allowed.
        let early = reset.addingTimeInterval(-18_000 + 300)
        let e = try #require(UsageForecaster.forecast(window: window, samples: [], now: early, calendar: cal))
        #expect(e.basis == .windowAverage)
        #expect(e.risk == .atRisk) // 50% in 5 min of a 5 h window
    }

    @Test func historyDedupeAndReset() {
        var history = UsageHistory()
        let now = Date(timeIntervalSince1970: 1_735_689_600)
        let snap1 = UsageSnapshot(provider: .claude, account: "a", plan: "Pro", windows: [
            UsageWindow(id: "w1", kind: .session, title: "S", usedPercent: 50, resetsAt: now.addingTimeInterval(3_600))
        ], credits: [])
        history.record(snap1, at: now)
        #expect(history.samples(instanceID: "claude", windowID: "w1").count == 1)
        history.record(snap1, at: now.addingTimeInterval(60)) // same percent within 120s -> skipped
        #expect(history.samples(instanceID: "claude", windowID: "w1").count == 1)
        let snap2 = UsageSnapshot(provider: .claude, account: "a", plan: "Pro", windows: [
            UsageWindow(id: "w1", kind: .session, title: "S", usedPercent: 10, resetsAt: now.addingTimeInterval(3_600))
        ], credits: [])
        history.record(snap2, at: now.addingTimeInterval(300)) // reset drop -> only new sample
        #expect(history.samples(instanceID: "claude", windowID: "w1").count == 1)
        #expect(history.samples(instanceID: "claude", windowID: "w1").first?.percent == 10)
    }

    @Test func historyKeepsOnePointDipAndResetsOnNewWindow() {
        var history = UsageHistory()
        let now = Date(timeIntervalSince1970: 1_735_689_600)
        func snap(_ percent: Double, resetsAt: Date) -> UsageSnapshot {
            UsageSnapshot(provider: .codex, account: "a", plan: "Plus", windows: [
                UsageWindow(id: "w1", kind: .session, title: "S", usedPercent: percent, resetsAt: resetsAt)
            ], credits: [])
        }
        let reset1 = now.addingTimeInterval(3_600)
        history.record(snap(51, resetsAt: reset1), at: now)
        history.record(snap(50, resetsAt: reset1), at: now.addingTimeInterval(300)) // 1-point dip, same window
        #expect(history.samples(instanceID: "codex", windowID: "w1").map(\.percent) == [51, 50])
        // Next window: resetsAt moved 5 h on, so its start (reset1) is after both old samples.
        let reset2 = reset1.addingTimeInterval(18_000)
        history.record(snap(47, resetsAt: reset2), at: reset1.addingTimeInterval(60))
        #expect(history.samples(instanceID: "codex", windowID: "w1").map(\.percent) == [47])
    }

    @Test func historySaveLoadRoundtrip() throws {
        var history = UsageHistory()
        let now = Date(timeIntervalSince1970: 1_735_689_600)
        let snap = UsageSnapshot(provider: .claude, account: "a", plan: "Pro", windows: [
            UsageWindow(id: "w1", kind: .session, title: "S", usedPercent: 50, resetsAt: now.addingTimeInterval(3_600))
        ], credits: [])
        history.record(snap, at: now)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        try history.save(to: url)
        let loaded = UsageHistory.load(from: url)
        #expect(loaded.samples.count == history.samples.count)
        try? FileManager.default.removeItem(at: url)
    }

    @Test func usageWindowDecodesWithoutWindowSeconds() throws {
        let json = """
        {"id":"w1","kind":"session","title":"Session","usedPercent":50,"resetsAt":null,"prominent":true}
        """.data(using: .utf8)!
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let w = try decoder.decode(UsageWindow.self, from: json)
        #expect(w.windowSeconds == nil)
    }
}

/// Phase A1 · current behaviour, enforced. Pins what `UsageForecaster` and `UsageWindow.pace` do today so the
/// redesign (Docs/redesign-astra-6.3.md §2.1, §4) changes it on purpose. These are characterizations, not
/// requirements: phase B replaces the rules they describe and updates them together.
struct CurrentForecastCharacterizationTests {
    private typealias F = AssessmentFixtures
    private let cal = AssessmentFixtures.calendar
    private let now = AssessmentFixtures.date(2026, 12, 12, 12, 0)

    /// Short rise: first and last samples of the trailing hour 600 s apart are enough to extrapolate over days.
    @Test func shortRiseOfTenMinutesExtrapolatesOverTheWholeWindow() throws {
        let reset = now.addingTimeInterval(4 * 86_400)
        let weekly = UsageWindow(id: "w", kind: .weekly, title: "Weekly", usedPercent: 20, resetsAt: reset)
        let rise = [UsageSample(at: now.addingTimeInterval(-600), percent: 19), UsageSample(at: now, percent: 20)]
        let f = try #require(UsageForecaster.forecast(window: weekly, samples: rise, now: now, calendar: cal))
        #expect(f.basis == .recent)
        #expect(abs(f.ratePerHour - 6) < 0.001)                   // 1 point in 10 min
        #expect(abs(f.projectedPercent - (20 + 6 * 96)) < 0.01)
        #expect(f.risk == .atRisk)
        let out = try #require(f.runsOutAt)
        #expect(abs(out.timeIntervalSince(now) - 80.0 / 6 * 3_600) < 1)
        // 540 s is below the threshold: the window average decides instead (20% after 3 days).
        let shorter = [UsageSample(at: now.addingTimeInterval(-540), percent: 19), UsageSample(at: now, percent: 20)]
        let g = try #require(UsageForecaster.forecast(window: weekly, samples: shorter, now: now, calendar: cal))
        #expect(g.basis == .windowAverage)
        #expect(g.risk == .safe)
    }

    /// Tooltip span: `.recent` reads as "Forecast from the last hour of usage" although the evidence may span only
    /// ten minutes; the forecast does not carry its real span. Samples older than an hour are ignored.
    @Test func recentBasisDoesNotRecordItsActualSpan() throws {
        let reset = now.addingTimeInterval(7_200)
        let session = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 50, resetsAt: reset)
        let tenMinutes = [UsageSample(at: now.addingTimeInterval(-3_700), percent: 10),
                          UsageSample(at: now.addingTimeInterval(-600), percent: 48), UsageSample(at: now, percent: 50)]
        let f = try #require(UsageForecaster.forecast(window: session, samples: tenMinutes, now: now, calendar: cal))
        #expect(f.basis == .recent)
        #expect(abs(f.ratePerHour - 12) < 0.001)                  // 2 points in 10 min, not 40 in 61 min
    }

    /// Flat hour: no recent rate, so the window average decides; for Grok that alone is "watch" (93.95% ≥ 85).
    @Test func flatHourFallsBackToWindowAverage() throws {
        let f = try #require(F.grokFlat.forecast())
        #expect(f.basis == .windowAverage)
        #expect(abs(f.ratePerHour - F.Intended.Grok.baselinePerHour) < 0.000_1)
        #expect(abs(f.projectedPercent - F.Intended.Grok.baselineAtReset) < 0.01)
        #expect(f.runsOutAt == nil)
        #expect(f.risk == .watch)
    }

    /// Stale readings have no forecast, 100% included: a stale full reading is the last measurement, not "exhausted"
    /// now (§4.1.4). While current, 100% is exhausted.
    @Test func staleReadingsHaveNoForecastNotEvenAtHundred() throws {
        let measured = F.sessionMeasured
        let later = measured.addingTimeInterval(2 * 3_600)
        func window(_ used: Double) -> UsageWindow {
            UsageWindow(id: "w", kind: .weekly, title: "Weekly", usedPercent: used, resetsAt: later.addingTimeInterval(86_400))
        }
        #expect(UsageForecaster.forecast(window: window(100), samples: [], now: later, measuredAt: measured,
                                         staleAfter: 900, calendar: cal) == nil)
        let fresh = try #require(UsageForecaster.forecast(window: window(100), samples: [], now: measured.addingTimeInterval(60),
                                                          measuredAt: measured, staleAfter: 900, calendar: cal))
        #expect(fresh.risk == .exhausted)
        #expect(UsageForecaster.forecast(window: window(99.6), samples: [], now: later, measuredAt: measured,
                                         staleAfter: 900, calendar: cal) == nil)
    }

    /// Equality: exactly 100% at reset is not a crossing (strictly before reset), only "watch". Pace treats a gap of
    /// exactly 3 points as off pace (the deadband is `< 3`) and labels points with a percent sign.
    @Test func boundaryEqualities() throws {
        // 8 192 s window, 4 096 s in, 50% used: window average lands on exactly 100% at reset (binary-exact values).
        let reset = now.addingTimeInterval(4_096)
        let half = UsageWindow(id: "x", kind: .session, title: "X", usedPercent: 50, resetsAt: reset, windowSeconds: 8_192)
        let f = try #require(UsageForecaster.forecast(window: half, samples: [], now: now, calendar: cal))
        #expect(f.projectedPercent == 100)
        #expect(f.runsOutAt == nil)
        #expect(f.risk == .watch)

        func pace(_ used: Double) throws -> UsagePace {
            var w = half
            w.usedPercent = used
            return try #require(w.pace(now: now, calendar: cal))
        }
        #expect(try pace(53).status == .over)
        #expect(try pace(53).label == "3% over pace")
        #expect(try pace(47).status == .under)
        #expect(try pace(52.999).status == .onPace)
    }

    /// §4.6 Grok Bot today: the last hour is extrapolated to the reset, so 31% used is "at risk", out at 17:57.
    @Test func grokBurstIsAtRiskToday() throws {
        let pace = try #require(F.grokBurst.window.pace(now: F.grokMeasured, calendar: cal))
        #expect(abs(pace.expectedPercent - F.Intended.Grok.expectedPercent) < 0.05)
        #expect(pace.status == .onPace)                          // pace already says "near even"…
        let f = try #require(F.grokBurst.forecast())
        #expect(f.basis == .recent)
        #expect(abs(f.ratePerHour - F.Intended.Grok.recentPerHour) < 0.001)
        #expect(f.risk == .atRisk)                               // …while the forecast paints 31% red.
        let out = try #require(f.runsOutAt)
        #expect(abs(out.timeIntervalSince(F.Intended.Grok.recentScenarioFull)) < 60)
        // A single jump is read exactly like a sustained rise.
        let jump = try #require(F.grokOneJump.forecast())
        #expect(jump.risk == .atRisk)
        #expect(abs(jump.ratePerHour - f.ratePerHour) < 0.001)
    }

    /// §4.6 Session today: recent-only rate, red from the first reading, out about a minute before the blended 01:06.
    @Test func sessionRiseIsAtRiskFromTheFirstReading() throws {
        let pace = try #require(F.sessionRise.window.pace(now: F.sessionMeasured, calendar: cal))
        #expect(abs(pace.expectedPercent - F.Intended.Session.expectedPercent) < 0.001)
        #expect(pace.label == "9% over pace")
        let f = try #require(F.sessionRise.forecast())
        #expect(f.basis == .recent)
        #expect(abs(f.ratePerHour - 85.3) < 0.001)
        #expect(f.risk == .atRisk)
        let out = try #require(f.runsOutAt)
        #expect(abs(out.timeIntervalSince(F.sessionMeasured) - 126.6) < 1)   // 01:05:07
        // No confirmation step: the 00:58 reading alone is already "at risk".
        let earlier = F.sessionRise.reading(at: F.sessionEarlier)
        #expect(abs(earlier.window.usedPercent - 89.89) < 0.01)
        let earlierForecast = try #require(earlier.forecast())
        #expect(earlierForecast.risk == .atRisk)
    }
}

/// Phase A1 · fixture arithmetic, enforced. Checks that the synthetic readings reproduce the numbers of §4.6 under
/// the documented formulas (§4.2–4.4), so phase B can test its estimator against `AssessmentFixtures.Intended`.
/// Pure arithmetic on fixture data: no product rule is enforced here.
struct AssessmentFixtureArithmeticTests {
    private typealias F = AssessmentFixtures

    /// §4.3/§4.4 with qualified recent data over a full hour: weight 0.6, blended for min(R, 1 h), then baseline.
    private func documented(_ t: AssessmentFixtures.Timeline, start: Date)
        -> (baseline: Double, recent: Double, blended: Double, atReset: Double, full: Date?) {
        let hour = 3_600.0
        let u = t.window.usedPercent
        let a = t.measuredAt.timeIntervalSince(start) / hour
        let remaining = t.window.resetsAt!.timeIntervalSince(t.measuredAt) / hour
        let first = t.samples.first { $0.at >= t.measuredAt.addingTimeInterval(-hour) }!
        let span = t.measuredAt.timeIntervalSince(first.at) / hour
        let b = u / a
        let r = max(0, u - first.percent) / span
        let w = 0.6 * min(1, span)
        let v = (1 - w) * b + w * r
        let h = min(remaining, 1)
        let need = 100 - u
        let tau: Double? = need <= v * h ? need / v : (b > 0 ? h + (need - v * h) / b : nil)
        let full = tau.flatMap { $0 < remaining ? t.measuredAt.addingTimeInterval($0 * hour) : nil }
        return (b, r, v, u + v * h + b * (remaining - h), full)
    }

    @Test func grokReproducesDocumentedEstimate() {
        let start = F.grokReset.addingTimeInterval(-604_800)
        let d = documented(F.grokBurst, start: start)
        #expect(abs(d.baseline - F.Intended.Grok.baselinePerHour) < 0.000_1)
        #expect(abs(31 + d.baseline * F.grokReset.timeIntervalSince(F.grokMeasured) / 3_600 - F.Intended.Grok.baselineAtReset) < 0.01)
        #expect(abs(d.recent - F.Intended.Grok.recentPerHour) < 0.000_1)
        #expect(abs(d.blended - F.Intended.Grok.blendedPerHour) < 0.001)
        #expect(abs(d.atReset - F.Intended.Grok.blendedAtReset) < 0.01)
        #expect(d.full == nil)                                   // the central estimate fits
        let scenario = F.grokMeasured.addingTimeInterval((100 - 31) / d.recent * 3_600)
        #expect(abs(scenario.timeIntervalSince(F.Intended.Grok.recentScenarioFull)) < 60)
        #expect(abs(F.grokReset.timeIntervalSince(scenario) / 3_600 - 101) < 0.1)   // 101 hours early
    }

    @Test func sessionReproducesDocumentedEstimate() throws {
        let start = F.sessionReset.addingTimeInterval(-18_000)
        let d = documented(F.sessionRise, start: start)
        #expect(abs(d.baseline - F.Intended.Session.baselinePerHour) < 0.001)
        #expect(abs(97 + d.baseline * 0.6 - F.Intended.Session.baselineAtReset) < 0.01)
        #expect(abs(d.blended - F.Intended.Session.blendedPerHour) < 0.01)
        let full = try #require(d.full)
        #expect(abs(full.timeIntervalSince(F.Intended.Session.likelyFull)) < 60)
        #expect(abs(F.sessionReset.timeIntervalSince(full) - 33 * 60) < 60)
        // The 00:58 reading has 55 min of history and already projects an early fill on its own baseline.
        let earlier = F.sessionRise.reading(at: F.sessionEarlier)
        let e = documented(earlier, start: start)
        #expect(abs(earlier.window.usedPercent - 89.89) < 0.01)
        #expect(e.full != nil)
        #expect(earlier.window.usedPercent + e.baseline * F.sessionReset.timeIntervalSince(F.sessionEarlier) / 3_600 > 100)
    }
}

/// Proposed rules of Docs/redesign-astra-6.3.md §4, enforced on the new API since phase B2 (`RateEstimator`). The
/// legacy `UsageForecaster` keeps its behaviour (see `CurrentForecastCharacterizationTests`) until the release gate.
/// Tolerances follow the ship gate: a minute and 0.1 point; the session time is held to 10 s so the blended 01:06:00
/// is told apart from today's recent-only 01:05:06.6.
struct IntendedForecastTests {
    private typealias F = AssessmentFixtures

    @Test func burstBlendsIntoAtMostOneHourThenWindowAverage() throws {
        let e = try #require(F.grokBurst.evidence())
        let estimate = try #require(e.estimate)
        #expect(abs(estimate.projectedPercent - F.Intended.Grok.blendedAtReset) < 0.01)
        #expect(estimate.crossing == nil)
        #expect(e.confidence == .low)                              // divergent recent rate, long horizon
        #expect(abs(e.recentWeight - 0.6) < 1e-9)
        // Today's forecast extrapolates the burst to the reset instead.
        let legacy = try #require(F.grokBurst.forecast())
        #expect(abs(legacy.projectedPercent - estimate.projectedPercent) > 0.1)
    }

    @Test func singleJumpUsesBaselineOnly() throws {
        let e = try #require(F.grokOneJump.evidence())
        #expect(e.recentWeight == 0)
        #expect(e.risingIntervals == 1)
        #expect(e.jumpCapsSeverity)
        #expect(abs(try #require(e.estimate).projectedPercent - F.Intended.Grok.baselineAtReset) < 0.01)
    }

    @Test func tenMinuteRiseCannotChangeTheCentralRate() throws {
        let now = F.grokMeasured
        let rise = [UsageSample(at: now.addingTimeInterval(-600), percent: 30), UsageSample(at: now, percent: 31)]
        let e = try #require(RateEstimator.evidence(window: F.grokWindow(), samples: rise, measuredAt: now, calendar: F.calendar))
        #expect(e.recentWeight == 0)
        #expect(abs(try #require(e.estimate).projectedPercent - F.Intended.Grok.baselineAtReset) < 0.01)
    }

    @Test func sessionCrossesAtBlendedTime() throws {
        let e = try #require(F.sessionRise.evidence())
        let out = try #require(e.estimate?.crossing)
        #expect(abs(out.timeIntervalSince(F.Intended.Session.likelyFull)) < 10)
        #expect(e.confidence == .strong)
        // Today: 01:05:06.6, outside the tolerance.
        let legacy = try #require(F.sessionRise.forecast()?.runsOutAt)
        #expect(abs(legacy.timeIntervalSince(F.Intended.Session.likelyFull)) > 10)
    }

    @Test func paceSpeaksPointsAndEven() throws {
        let pace = try #require(F.sessionRise.window.pace(now: F.sessionMeasured, calendar: F.calendar))
        #expect(pace.evenLabel == "9 pts above even")
        let grok = try #require(F.grokBurst.window.pace(now: F.grokMeasured, calendar: F.calendar))
        #expect(grok.evenLabel == "Near even")
        let quiet = F.grokWindow(used: 2)
        #expect(try #require(quiet.pace(now: F.grokMeasured, calendar: F.calendar)).evenLabel == "31 pts below even")
    }

    /// A 100% reading is "reached" only while current; stale, it is the last measurement, outside live ranking.
    @Test func staleHundredIsLastMeasuredNotLive() throws {
        let full = UsageWindow(id: "s", kind: .session, title: "Session", usedPercent: 100, resetsAt: F.sessionReset)
        let measured = F.sessionReset.addingTimeInterval(-3 * 3_600)
        let frame = AssessmentEngine.ingest([AssessmentTestKit.input(full, at: measured)], deviceID: "mac",
                                            history: UsageHistory(), previous: [:], calendar: F.calendar)
        #expect(frame.display(at: measured.addingTimeInterval(60)).ranked.first?.severity == .reached)
        let later = frame.display(at: measured.addingTimeInterval(7_200))
        #expect(later.ranked.isEmpty)
        #expect(later.unavailable.first?.reason == .stale)
        #expect(later.unavailable.first?.limit.used == 100)
    }
}
