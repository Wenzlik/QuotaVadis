import Foundation
import Testing
@testable import QuotaCore

/// Card and detail texts of the redesign (Docs/redesign-astra-6.3.md §3.1–3.2) from the §4.6 fixtures, and the
/// warning palette's contrast (§3.7). Phase C1.
struct LimitPresentationTests {
    typealias F = AssessmentFixtures
    typealias K = AssessmentTestKit
    static let locale = Locale(identifier: "en_US_POSIX")

    func clock(_ date: Date, now: Date) -> String { date.resetClockLabel(now: now, calendar: F.calendar, locale: Self.locale) }

    func present(_ entry: DisplayFrame.Entry, at now: Date, alwaysLeft: Bool = false) -> LimitPresentation {
        LimitPresentation(entry, now: now, calendar: F.calendar, locale: Self.locale, alwaysLeft: alwaysLeft)
    }

    /// The Grok Bot card: neutral 31%, near even, ~97% at reset with low confidence, and the recent conditional.
    @Test func grokBurstCard() throws {
        let entry = try #require(K.frame(F.grokBurst, provider: .cursor, name: "Cursor").display(at: F.grokMeasured).ranked.first)
        let p = present(entry, at: F.grokMeasured)
        #expect(p.title == "Grok Bot")
        #expect(p.state == .uncertain)
        #expect(p.tone == .neutral)
        #expect(p.usedText == "31% used")
        #expect(p.leftText == nil)
        #expect(p.status == nil)
        let marker = try #require(p.marker)
        #expect(abs(marker - F.Intended.Grok.expectedPercent) < 0.05)
        #expect(p.pace == LimitPresentation.Line(label: "7-day pace", value: "31% used / 33% elapsed", detail: "Near even"))
        #expect(p.compactPace == "7d · near even")
        #expect(p.estimate == LimitPresentation.Line(label: "Estimate", value: "~97% at reset",
                                                     detail: "Blended · Low confidence · Last 60 min"))
        #expect(p.compactEstimate == "~97% · blended")
        let full = try #require(entry.limit.evidence?.scenario?.crossing)
        #expect(clock(full, now: F.grokMeasured) == clock(F.Intended.Grok.recentScenarioFull, now: F.grokMeasured))
        #expect(p.scenario == "If the last 60 min continue · full around \(clock(full, now: F.grokMeasured))")
        #expect(p.reset == "Resets \(clock(F.grokReset, now: F.grokMeasured))")
        #expect(p.resetCountdown == "in 4d 16h")
        #expect(p.paceHelp?.hasPrefix("At this reading, 33% of the 7-day window had passed.") == true)
        #expect(p.accessibilityLabel.hasPrefix("Cursor, Grok Bot. 31 percent used. 33 percent of the 7-day window elapsed. Near even."))
        #expect(p.accessibilityLabel.contains("Low confidence"))
        #expect(!p.accessibilityLabel.contains("%"))
    }

    /// The same 31% after one jump: no numeric time on the face, the jump is named.
    @Test func grokOneJumpWaitsForMoreReadings() throws {
        let entry = try #require(K.frame(F.grokOneJump, provider: .cursor, name: "Cursor").display(at: F.grokMeasured).ranked.first)
        let p = present(entry, at: F.grokMeasured)
        #expect(p.tone == .neutral)
        #expect(p.scenario == "Recent jump · waiting for more readings")
        #expect(p.estimate?.value == "~94% at reset")
    }

    /// The Session warning once confirmed: red status with the time and its basis; numerals stay ink.
    @Test func confirmedSessionWarning() throws {
        let earlier = K.frame(F.sessionRise.reading(at: F.sessionEarlier), provider: .claude, name: "Claude Code")
        let frame = K.frame(F.sessionRise, provider: .claude, name: "Claude Code", previous: earlier.states)
        let entry = try #require(frame.display(at: F.sessionMeasured).ranked.first)
        let p = present(entry, at: F.sessionMeasured)
        let crossing = try #require(entry.crossing)
        #expect(p.state == .likely)
        #expect(p.state.label == "Likely early")
        #expect(p.tone == .danger)
        #expect(p.usedText == "97% used")
        #expect(p.leftText == "3% left")
        #expect(p.pace == LimitPresentation.Line(label: "5h pace", value: "97% used / 88% elapsed", detail: "9 pts above even"))
        let full = clock(crossing, now: F.sessionMeasured)
        #expect(p.status == "Likely full around \(full)")
        #expect(p.statusNotes.first == "33 min before reset · blended estimate")
        #expect(p.statusNotes.contains("Sustained rise over 60 min"))
        #expect(p.estimate == nil)
        #expect(p.scenario == nil)
        #expect(p.accessibilityLabel.contains("9 percentage points above even"))
    }

    /// The first 01:03 reading alone: Watch, checking.
    @Test func freshSessionIsChecking() throws {
        let entry = try #require(K.frame(F.sessionRise, provider: .claude, name: "Claude Code").display(at: F.sessionMeasured).ranked.first)
        let p = present(entry, at: F.sessionMeasured)
        #expect(p.state == .watch)
        #expect(p.tone == .watch)
        let crossing = clock(try #require(entry.crossing), now: F.sessionMeasured)
        #expect(p.status == "May fill around \(crossing) · checking")
    }

    /// The confirmed Session at 97% once its estimate expires: Watch on headroom, the time gone, the estimate asks for a
    /// refresh (§4.1.4) although `RiskPolicy.effective` gives no `.expired` reason at or above 90%.
    @Test func expiredEstimateAtHeadroomNeedsRefresh() throws {
        let earlier = K.frame(F.sessionRise.reading(at: F.sessionEarlier), provider: .claude, name: "Claude Code")
        let frame = K.frame(F.sessionRise, provider: .claude, name: "Claude Code", previous: earlier.states)
        let estimate = try #require(frame.limits.first?.evidence?.estimate)
        let now = estimate.validUntil
        let entry = try #require(frame.display(at: now).ranked.first)
        #expect(entry.severity == .watch)
        #expect(entry.reason == nil)
        #expect(entry.crossing == nil)
        let p = present(entry, at: now)
        #expect(p.status == "3% left")
        #expect(p.estimate?.value == "Needs refresh")
        #expect(p.compactEstimate == "Estimate needs refresh")
        #expect(p.scenario == nil)
        #expect(p.accessibilityLabel.components(separatedBy: "3 percent left").count == 2)
        let x = EstimateExplanation(entry, now: now, calendar: F.calendar, locale: Self.locale)
        #expect(x.notes.contains("This estimate needs a new reading."))
        let tellsScenario = x.notes.contains { $0.hasPrefix("If that last") }
        #expect(!tellsScenario)
    }

    /// A card kept open: the entry built at 01:03 is shown again after its estimate expired and after its stale
    /// deadline. The view's clock decides, not the frozen severity and crossing.
    @Test func openCardFollowsTheClock() throws {
        let earlier = K.frame(F.sessionRise.reading(at: F.sessionEarlier), provider: .claude, name: "Claude Code")
        let frame = K.frame(F.sessionRise, provider: .claude, name: "Claude Code", previous: earlier.states)
        let opened = try #require(frame.display(at: F.sessionMeasured).ranked.first)
        #expect(opened.severity == .likely && opened.crossing != nil)
        let estimate = try #require(frame.limits.first?.evidence?.estimate)
        let expired = present(opened, at: estimate.validUntil)
        #expect(expired.state == .watch)
        #expect(expired.status == "3% left")
        #expect(expired.estimate?.value == "Needs refresh")
        let stale = present(opened, at: frame.limits[0].reading.staleAt)
        #expect(stale.state == .unavailable)
        #expect(stale.status == "Last measured at \(clock(F.sessionMeasured, now: frame.limits[0].reading.staleAt))")
        let x = EstimateExplanation(opened, now: estimate.validUntil, calendar: F.calendar, locale: Self.locale)
        #expect(x.notes.contains("This estimate needs a new reading."))
    }

    /// Measured 60 s ahead of this clock (§4.1.2): no estimate, no time, an "approximate time" qualifier.
    @Test func futureMeasurementHoldsPredictions() throws {
        let now = F.grokMeasured.addingTimeInterval(-60)
        let grok = try #require(K.frame(F.grokBurst, provider: .cursor, name: "Cursor").display(at: now).ranked.first)
        let p = present(grok, at: now)
        #expect(p.estimate == LimitPresentation.Line(label: "Estimate", value: "Held until the clock catches up",
                                                     detail: "Approximate time"))
        #expect(p.compactEstimate == "Estimate held · approximate time")
        #expect(p.scenario == nil)
        let x = EstimateExplanation(grok, now: now, calendar: F.calendar, locale: Self.locale)
        #expect(!x.rows.contains { $0.label == "Estimate by reset" })
        let tellsScenario = x.notes.contains { $0.hasPrefix("If that last") }
        #expect(!tellsScenario)

        let earlier = K.frame(F.sessionRise.reading(at: F.sessionEarlier), provider: .claude, name: "Claude Code")
        let frame = K.frame(F.sessionRise, provider: .claude, name: "Claude Code", previous: earlier.states)
        let sessionNow = F.sessionMeasured.addingTimeInterval(-60)
        let session = try #require(frame.display(at: sessionNow).ranked.first)
        #expect(session.crossing == nil)
        let s = present(session, at: sessionNow)
        #expect(s.state == .watch)
        #expect(s.status == "3% left")
    }

    /// Grok Bot after its blended estimate expired: the detail drops the recent-only time as the card does.
    @Test func expiredGrokDetailHidesTheScenario() throws {
        // A stale deadline past the 15-min lifetime, so the reading is still live when the estimate expires.
        let frame = AssessmentEngine.ingest([K.input(F.grokBurst.window, at: F.grokMeasured, provider: .cursor, name: "Cursor",
                                                     staleAfter: 3_600)],
                                            deviceID: "mac", history: K.history(F.grokBurst, provider: .cursor), previous: [:],
                                            calendar: F.calendar)
        let scenario = try #require(frame.limits.first?.evidence?.scenario)
        let estimate = try #require(frame.limits.first?.evidence?.estimate)
        let now = max(scenario.validUntil, estimate.validUntil)
        let entry = try #require(frame.display(at: now).ranked.first)
        let p = present(entry, at: now)
        #expect(p.estimate?.value == "Needs refresh")
        #expect(p.scenario == nil)
        let x = EstimateExplanation(entry, now: now, calendar: F.calendar, locale: Self.locale)
        #expect(x.notes.contains("This estimate needs a new reading."))
        let tellsScenario = x.notes.contains { $0.hasPrefix("If that last") }
        #expect(!tellsScenario)
    }

    @Test func reachedReplacesTheEstimate() throws {
        let window = UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 100, resetsAt: F.sessionReset)
        let frame = AssessmentEngine.ingest([K.input(window, at: F.sessionMeasured)], deviceID: "mac", history: UsageHistory(),
                                            previous: [:], calendar: F.calendar)
        let p = present(try #require(frame.display(at: F.sessionMeasured).ranked.first), at: F.sessionMeasured)
        #expect(p.state == .reached)
        #expect(p.tone == .danger)
        #expect(p.status == "Limit reached · resets \(clock(F.sessionReset, now: F.sessionMeasured))")
        #expect(p.estimate == nil)
        #expect(p.leftText == nil)
    }

    @Test func staleReadingIsDatedAndMuted() throws {
        let measured = F.sessionMeasured.addingTimeInterval(-7_200)
        let window = UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 90, resetsAt: F.sessionReset)
        let frame = AssessmentEngine.ingest([K.input(window, at: measured)], deviceID: "mac", history: UsageHistory(),
                                            previous: [:], calendar: F.calendar)
        let p = present(try #require(frame.display(at: F.sessionMeasured).unavailable.first), at: F.sessionMeasured)
        #expect(p.state == .unavailable)
        #expect(p.tone == .muted)
        #expect(p.usedText == "90% then")
        #expect(p.status == "Last measured at \(clock(measured, now: F.sessionMeasured))")
        #expect(p.statusNotes == ["Estimate paused"] as [String])
        #expect(p.marker == nil)
        #expect(p.pace == nil)
        #expect(p.estimate == nil)
    }

    @Test func justResetOmitsPace() throws {
        let t = F.sessionMeasured
        let window = UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 2,
                                 resetsAt: t.addingTimeInterval(18_000 - 120), windowSeconds: 18_000)
        let frame = AssessmentEngine.ingest([K.input(window, at: t)], deviceID: "mac", history: UsageHistory(), previous: [:],
                                            calendar: F.calendar)
        let p = present(try #require(frame.display(at: t).ranked.first), at: t)
        #expect(p.pace == LimitPresentation.Line(label: "Just reset", value: "2% used"))
        #expect(p.marker == nil)
        #expect(p.estimate?.value == "Learning since reset")
    }

    /// Watch causes in words, through the display path.
    @Test func watchCauses() throws {
        func status(_ cause: WatchCause, used: Double) throws -> LimitPresentation {
            var state = RiskState()
            state.severity = .watch
            state.cause = cause
            let reading = LimitReading(used: used, measuredAt: K.now, start: nil, reset: F.grokReset, staleAt: .distantFuture)
            let limit = LimitAssessment(id: LimitID(deviceID: "mac", instanceID: "i", sourceID: "w"), provider: .claude,
                                        title: "Claude Code · Weekly", sourceKey: "w", kind: .window, isBreakdown: false,
                                        reading: reading, pace: nil, evidence: nil,
                                        decision: RiskDecision(severity: .watch, reason: nil, cause: cause, state: state))
            return present(try #require(K.display([limit]).ranked.first), at: K.now)
        }
        let headroom = try status(.headroom, used: 99.6)
        #expect(headroom.percentText == "99%")
        #expect(headroom.status == "<1% left")
        #expect(headroom.leftText == "<1% left")
        #expect(headroom.accessibilityLabel.components(separatedBy: "less than 1 percent left").count == 2)
        #expect(try status(.closeAtReset, used: 80).status == "Close at reset")
        #expect(try status(.held, used: 80).status == "Easing after a warning")
    }

    // MARK: The glance card and the one-line account

    /// One limit in a given state, "Claude Code · Weekly", resetting at `F.grokReset` (Wed 22:57, in 4d 16h).
    func limit(_ severity: Severity?, used: Double, cause: WatchCause? = nil, crossing: Date? = nil, reset: Date? = F.grokReset,
               kind: LimitAssessment.Kind = .window, staleAt: Date = .distantFuture) -> DisplayFrame.Entry {
        var limit = K.entry("w", used: used, severity: severity, crossing: crossing, reset: reset, staleAt: staleAt)
        limit.title = "Claude Code · Weekly"
        limit.kind = kind
        limit.decision.cause = cause
        return DisplayFrame.Entry(limit, at: K.now)
    }

    /// Each state's three texts: the full card's status, the glance card's warning and the line's "when".
    @Test func statusWarningAndWhenAgree() {
        let full = K.now.addingTimeInterval(86_400)
        let time = clock(full, now: K.now)
        let resets = "resets in 4d 16h"
        typealias Row = (entry: DisplayFrame.Entry, status: String?, warning: String?, when: String, tone: LimitPresentation.Tone)
        let rows: [Row] = [
            (limit(.reached, used: 100), "Limit reached · resets \(clock(F.grokReset, now: K.now))", "Limit reached", "Limit reached", .danger),
            (limit(.reached, used: 100, kind: .budget), "Budget reached · resets \(clock(F.grokReset, now: K.now))", "Budget reached",
             "Limit reached", .danger),
            (limit(.likely, used: 60, crossing: full), "Likely full around \(time)", "Full ~\(time)", "full ~\(time)", .danger),
            (limit(.watch, used: 60, cause: .earlyCrossing, crossing: full), "May fill around \(time)", "May fill ~\(time)",
             "full ~\(time)", .watch),
            (limit(.watch, used: 60, cause: .checking, crossing: full), "May fill around \(time) · checking", "May fill ~\(time)",
             "full ~\(time)", .watch),
            (limit(.watch, used: 97, cause: .headroom), "3% left", "Almost full", resets, .muted),
            (limit(.watch, used: 80, cause: .closeAtReset), "Close at reset", "Close at reset", resets, .muted),
            (limit(.watch, used: 80, cause: .held), "Easing after a warning", "Easing after a warning", resets, .muted),
            (limit(.watch, used: 80), "May fill early", "May fill early", resets, .muted),
            (limit(.within, used: 20), nil, nil, resets, .muted),
            (limit(.uncertain, used: 20), nil, nil, resets, .muted),
            (limit(.uncertain, used: 20, reset: nil), nil, nil, "Reset time unknown", .muted),
        ]
        for row in rows {
            let p = present(row.entry, at: K.now)
            #expect(p.status == row.status)
            #expect(p.warning == row.warning)
            #expect(p.when == LimitPresentation.When(text: row.when, tone: row.tone))
        }
    }

    /// A dated reading keeps the reset, muted, and never a warning; past its reset the line waits for a new window.
    @Test func datedLineShowsTheReset() {
        let stale = limit(.likely, used: 90, crossing: K.now.addingTimeInterval(86_400), staleAt: K.now.addingTimeInterval(60))
        let p = present(stale, at: K.now.addingTimeInterval(120))
        #expect(p.state == .unavailable)
        #expect(p.warning == nil)
        #expect(p.when == LimitPresentation.When(text: "resets in 4d 16h", tone: .muted))
        #expect(present(stale, at: F.grokReset).when == LimitPresentation.When(text: "Waiting for a new window", tone: .muted))
    }

    /// The line follows the caller's clock: its countdown moves and an expired time gives way to the reset.
    @Test func whenFollowsTheClock() {
        let full = K.now.addingTimeInterval(3_600)
        let entry = limit(.likely, used: 60, crossing: full)
        #expect(present(entry, at: K.now).when.text == "full ~\(clock(full, now: K.now))")
        #expect(present(entry, at: full).when == LimitPresentation.When(text: "resets in 4d 15h", tone: .muted))
    }

    /// The main bar always says what is left, also for a limit that is not at risk; a small card only the percentage.
    @Test func glanceSaysUsedLeftAndReset() {
        let p = present(limit(.within, used: 54), at: K.now)
        #expect(p.leftText == nil)
        let main = p.glance(isMain: true)
        #expect(main.used == "54% used · 46% left")
        #expect(main.reset == "Resets \(clock(F.grokReset, now: K.now))")
        #expect(main.countdown == "in 4d 16h")
        #expect(main.warning == nil)
        #expect(main.accessibilityLabel.hasPrefix("Claude Code, Weekly. 54 percent used. 46 percent left. Resets "))
        let small = p.glance(isMain: false)
        #expect(small.used == "54%")
        #expect(small.reset == "\(clock(F.grokReset, now: K.now)) · 4d")
        #expect(small.countdown == nil)
        #expect(small.warning == nil)
        // Without a known reset the small card still says so.
        #expect(present(limit(.uncertain, used: 5, reset: nil), at: K.now).glance(isMain: false).reset == "Reset time unknown")
        let reached = present(limit(.reached, used: 100), at: K.now).glance(isMain: true)
        #expect(reached.used == "100% used · 0% left")
        #expect(reached.warning == "Limit reached")
        #expect(reached.accessibilityLabel.contains("Limit reached"))
    }

    /// The Grok Bot reading has a pace, an estimate and a scenario; none of them reaches the glance, also not spoken.
    @Test func glanceLeavesPaceAndEstimateToTheDetail() throws {
        let entry = try #require(K.frame(F.grokBurst, provider: .cursor, name: "Cursor").display(at: F.grokMeasured).ranked.first)
        let p = present(entry, at: F.grokMeasured)
        #expect(p.pace != nil && p.estimate != nil && p.scenario != nil)
        let label = p.glance(isMain: true).accessibilityLabel
        let reset = try #require(p.reset)
        #expect(label == "Cursor, Grok Bot. 31 percent used. 69 percent left. \(reset).")
    }

    /// Opening the inline detail swaps the glance for the full text; the main bar's "% used · % left" stays, for every
    /// state. Without an inline detail (iPhone) the full text keeps it for a warning only.
    @Test func openingTheDetailKeepsWhatIsLeftOnTheMainBar() {
        func full(_ entry: DisplayFrame.Entry, at now: Date, inline: Bool) -> LimitPresentation {
            let content = PanelCard.content(nil, inline: inline, expanded: true)
            return present(entry, at: now, alwaysLeft: content.mainLeft)
        }
        let entries: [DisplayFrame.Entry] = [limit(.within, used: 54), limit(.uncertain, used: 2), limit(.watch, used: 85),
                                             limit(.likely, used: 60, crossing: K.now.addingTimeInterval(3_600)), limit(.reached, used: 100)]
        for entry in entries {
            let closed = present(entry, at: K.now).glance(isMain: true)
            let open = full(entry, at: K.now, inline: true)
            #expect(open.mainSuffix == closed.suffix)
            #expect(open.leftText != nil)
        }
        let safe = full(entries[0], at: K.now, inline: true)
        #expect(safe.mainSuffix == "used · 46% left")
        #expect(safe.accessibilityLabel.contains("54 percent used. 46 percent left."))

        // A dated value has no "% left", open or closed.
        let stale = limit(.within, used: 54, staleAt: K.now.addingTimeInterval(60))
        #expect(full(stale, at: K.now.addingTimeInterval(120), inline: true).mainSuffix == "then")

        #expect(full(entries[0], at: K.now, inline: false).mainSuffix == "used")
        #expect(full(entries[4], at: K.now, inline: false).mainSuffix == "used")
        #expect(full(entries[3], at: K.now, inline: false).mainSuffix == "used · 40% left")
    }

    /// A dated value is "then", has no "% left", and VoiceOver hears why on a small card too.
    @Test func glanceOfADatedReading() {
        let stale = limit(.within, used: 54, staleAt: K.now.addingTimeInterval(60))
        let p = present(stale, at: K.now.addingTimeInterval(120))
        #expect(p.glance(isMain: true).used == "54% then")
        let small = p.glance(isMain: false)
        #expect(small.used == "54%")
        #expect(small.warning == nil)
        #expect(small.accessibilityLabel.contains("54 percent then. Last measured at \(clock(K.now, now: K.now))"))
        // More than two minutes ahead of this clock.
        let ahead = present(limit(.within, used: 54), at: K.now.addingTimeInterval(-300)).glance(isMain: false)
        #expect(ahead.accessibilityLabel.contains("Clock mismatch"))
    }

    /// Relative times against the panel's clock; a reading just after it is never in the future.
    @Test func relativeLabelFollowsTheGivenClock() {
        #expect(K.now.relativeLabel(now: K.now.addingTimeInterval(180), locale: Self.locale) == "3 minutes ago")
        #expect(K.now.relativeLabel(now: K.now.addingTimeInterval(-20), locale: Self.locale)
            == K.now.relativeLabel(now: K.now, locale: Self.locale))
    }

    /// Dates follow the app's language, not the system's: an English UI on a Czech system says "30 seconds ago" and
    /// "Wed 13:32", never "před 30 sekundami" or "st 13:32", and keeps the system's region (and with it the clock). The
    /// Mac's partial cs.lproj does not make the dates Czech either.
    @Test func datesFollowTheAppLanguage() {
        let system = Locale(identifier: "cs_CZ")
        for localizations: [String] in [["en"], ["cs", "en"], []] {
            let locale = AppLocale.resolve(localizations: localizations, system: system)
            #expect(locale.language.languageCode?.identifier == "en")
            #expect(locale.region?.identifier == "CZ")
            let now = Date(timeIntervalSince1970: 1_796_650_320)  // Mon 7 Dec 2026 13:32 GMT
            let relative = RelativeDateTimeFormatter()
            relative.locale = locale
            #expect(relative.localizedString(for: now.addingTimeInterval(-30), relativeTo: now) == "30 seconds ago")
            let clock = now.addingTimeInterval(2 * 86_400).resetClockLabel(now: now, calendar: F.calendar, locale: locale)
            #expect(clock.hasPrefix("Wed ") && clock.hasSuffix(":32"))
        }
    }

    @Test func formatting() {
        typealias P = LimitPresentation
        #expect(P.percent(0) == "0%")
        #expect(P.percent(0.4) == "<1%")
        #expect(P.percent(31) == "31%")
        #expect(P.percent(99.6) == "99%")
        #expect(P.percent(100) == "100%")
        #expect(P.percent(115.2) == "115%")
        #expect(P.percent(.nan) == "–")
        #expect(P.left(97) == "3% left")
        #expect(P.left(99.6) == "<1% left")
        #expect(P.left(120) == "0% left")
        // Used and left add up to 100 as shown; 100% only when measured.
        #expect(P.percent(96.5) == "97%")
        #expect(P.left(96.5) == "3% left")
        #expect(P.left(96.4) == "4% left")
        #expect(P.left(0) == "100% left")
        #expect(P.left(0.4) == "99% left")
        #expect(P.left(99) == "1% left")
        #expect(P.left(100) == "0% left")
        #expect(P.wholePercent(99.6) == 99)
        #expect(P.wholePercent(99.99) == 99)
        #expect(P.wholePercent(100) == 100)
        #expect(P.wholePercent(115.2) == 115)
        #expect(P.wholePercent(-3) == 0)
        #expect(P.wholePercent(.nan) == 0)
        #expect(P.span(30) == "<1 min")
        #expect(P.span(23 * 60) == "23 min")
        #expect(P.span(3_600) == "60 min")
        #expect(P.span(90 * 60) == "1h 30m")
        #expect(P.span(5 * 3_600) == "5h")
        #expect(P.span(101 * 3_600) == "4d 5h")
        #expect(P.windowName(start: F.grokReset.addingTimeInterval(-604_800), reset: F.grokReset)?.label == "7-day")
        #expect(P.windowName(start: F.sessionReset.addingTimeInterval(-18_000), reset: F.sessionReset)?.compact == "5h")
        #expect(P.windowName(start: F.grokReset.addingTimeInterval(-30 * 86_400), reset: F.grokReset)?.label == "Cycle")
        #expect(P.windowName(start: nil, reset: F.grokReset) == nil)
        // Under an hour in minutes, never "0h" or "1h".
        #expect(P.windowName(start: F.sessionReset.addingTimeInterval(-900), reset: F.sessionReset)?.label == "15 min")
        #expect(P.windowName(start: F.sessionReset.addingTimeInterval(-1_800), reset: F.sessionReset)?.compact == "30m")
        #expect(P.windowName(start: F.sessionReset.addingTimeInterval(-3_600), reset: F.sessionReset)?.label == "1h")
        #expect(P.spoken(["Cursor · Grok Bot", "~97% at reset", "9 pts above even"])
            == "Cursor, Grok Bot. about 97 percent at reset. 9 percentage points above even.")
    }

    /// The estimate detail for Grok Bot (§3.1 "Open the estimate").
    @Test func grokEstimateExplanation() throws {
        let entry = try #require(K.frame(F.grokBurst, provider: .cursor, name: "Cursor").display(at: F.grokMeasured).ranked.first)
        let x = EstimateExplanation(entry, now: F.grokMeasured, calendar: F.calendar, locale: Self.locale)
        let full = try #require(entry.limit.evidence?.scenario?.crossing)
        #expect(x.title == "Grok Bot")
        #expect(x.summary == "31% used. 69% left.")
        #expect(x.limitName == "7-day limit")
        #expect(x.rows.contains(EstimateExplanation.Row(label: "Even use by this reading", value: "33%")))
        #expect(x.rows.contains(EstimateExplanation.Row(label: "Window average", value: "0.56 pts/hour")))
        #expect(x.rows.contains(EstimateExplanation.Row(label: "Last 60 min", value: "5.97 pts/hour")))
        #expect(x.rows.contains(EstimateExplanation.Row(label: "Estimate by reset", value: "~97%")))
        #expect(x.rows.contains(EstimateExplanation.Row(label: "Confidence", value: "Low")))
        #expect(x.notes.contains("We give recent activity extra weight for one hour. After that we use the 7-day average."))
        #expect(x.notes.contains("If that last hour repeated until full, you would hit the limit at \(clock(full, now: F.grokMeasured)), 4d 5h early."))
        #expect(x.notes.contains("Low confidence. Recent use changed sharply."))
    }

    /// Rates keep the system's number format while clocks take the app's language (E0 limits AppLocale to dates).
    @Test func estimateRatesKeepSystemNumberFormat() throws {
        let entry = try #require(K.frame(F.grokBurst, provider: .cursor, name: "Cursor").display(at: F.grokMeasured).ranked.first)
        let x = EstimateExplanation(entry, now: F.grokMeasured, calendar: F.calendar, locale: Self.locale,
                                    numberLocale: Locale(identifier: "fr_CA"))
        #expect(x.rows.contains(EstimateExplanation.Row(label: "Window average", value: "0,56 pts/hour")))
        #expect(x.measured == EstimateExplanation(entry, now: F.grokMeasured, calendar: F.calendar, locale: Self.locale).measured)
    }

    // MARK: Palette fixtures (§3.7)

    @Test func contrastFormula() {
        #expect(abs(WarningPalette.contrast(0x000000, 0xFFFFFF) - 21) < 0.01)
        #expect(abs(WarningPalette.contrast(0xB42318, 0xF2F2F2) - 5.87) < 0.01)     // the proposal's own figure
        #expect(abs(WarningPalette.contrast(0x804000, 0xF2F2F2) - 7.075) < 0.01)
    }

    /// The dashboard's Limits card is checked like the popover: its untinted surfaces are fixtures, and an accent wash
    /// is not one of them (a tinted composite is a surface the palette was never checked on).
    @Test func dashboardLimitSurfacesAreFixtures() {
        for surface in [0xECECEC, 0xFFFFFF] as [UInt32] { #expect(WarningPalette.lightSurfaces.contains(surface)) }
        for surface in [0x323232, 0x1E1E1E, 0x383852] as [UInt32] { #expect(WarningPalette.darkSurfaces.contains(surface)) }
        // Light danger on the dashboard's untinted light card: 5.56:1.
        #expect(WarningPalette.contrast(WarningPalette.text(.danger).light, 0xECECEC) >= 4.5)
    }

    /// Primary and secondary card ink on every surface, Observatory's dark card in a light appearance included
    /// (#383852: it takes the dark ink, as its warnings do).
    @Test(arguments: [WarningPalette.primaryText, WarningPalette.secondaryText])
    func cardTextIsLegibleOnEverySurface(ink: WarningPalette.Variant) {
        for surface in WarningPalette.lightSurfaces {
            #expect(WarningPalette.contrast(ink.light, surface) >= 4.5, "light ink on \(String(surface, radix: 16))")
        }
        for surface in WarningPalette.darkSurfaces {
            #expect(WarningPalette.contrast(ink.dark, surface) >= 4.5, "dark ink on \(String(surface, radix: 16))")
        }
        // The bug this guards: light-appearance ink on Observatory's card.
        #expect(WarningPalette.contrast(ink.light, 0x383852) < 4.5)
    }

    /// The dashboard's Limits heading sits on the same card surfaces, Observatory's #383852 in a light appearance
    /// included. A provider accent is not checked there (Cursor's dark violet #A88CFA is 4.2:1), so it takes the
    /// primary ink, checked above.
    @Test func limitsHeadingInkIsLegibleOnObservatorysCard() {
        #expect(WarningPalette.contrast(0xA88CFA, 0x383852) < 4.5)
        #expect(WarningPalette.contrast(WarningPalette.primaryText.dark, 0x383852) >= 4.5)
        #expect(WarningPalette.darkSurfaces.contains(0x383852))
    }

    @Test(arguments: WarningPalette.Role.allCases, [false, true])
    func warningTextIsLegibleOnEverySurface(role: WarningPalette.Role, increased: Bool) {
        let colour = WarningPalette.text(role, increasedContrast: increased)
        let minimum = increased ? 7.0 : 4.5
        for surface in WarningPalette.lightSurfaces {
            #expect(WarningPalette.contrast(colour.light, surface) >= minimum, "light \(role) on \(String(surface, radix: 16))")
        }
        for surface in WarningPalette.darkSurfaces {
            #expect(WarningPalette.contrast(colour.dark, surface) >= minimum, "dark \(role) on \(String(surface, radix: 16))")
        }
    }
}
