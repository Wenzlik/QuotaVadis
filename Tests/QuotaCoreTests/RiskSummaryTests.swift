import Foundation
import Testing
@testable import QuotaCore

struct RiskSummaryTests {
    private let cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Prague")!
        return c
    }()
    private let locale = Locale(identifier: "en_US_POSIX")
    private let now = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 00:00 UTC

    @Test func severityFollowsForecastThenUsageLevel() {
        let watch = UsageForecast(projectedPercent: 86, runsOutAt: nil, resetsAt: now.addingTimeInterval(86_400),
                                  ratePerHour: 1, basis: .recent, risk: .watch)
        // A forecast decides on its own, however low the current usage.
        #expect(UsageForecast.Risk(usedPercent: 26, forecast: watch) == .watch)
        // Without one, the usage level: < 50 ok, < 80 warning, else critical; 100 is a limit hit.
        #expect(UsageForecast.Risk(usedPercent: 26, forecast: nil) == .safe)
        #expect(UsageForecast.Risk(usedPercent: 60, forecast: nil) == .watch)
        #expect(UsageForecast.Risk(usedPercent: 85, forecast: nil) == .atRisk)
        #expect(UsageForecast.Risk(usedPercent: 100, forecast: nil) == .exhausted)
    }

    @Test func summaryPlacementDecodesWithBottomDefault() {
        #expect(RiskSummaryPlacement(storedValue: nil) == .bottom)
        #expect(RiskSummaryPlacement(storedValue: "") == .bottom)
        #expect(RiskSummaryPlacement(storedValue: "sideways") == .bottom)
        #expect(RiskSummaryPlacement(storedValue: "Top") == .bottom) // raw values are case-sensitive
        #expect(RiskSummaryPlacement(storedValue: "bottom") == .bottom)
        #expect(RiskSummaryPlacement(storedValue: "top") == .top)
        #expect(RiskSummaryPlacement(storedValue: "hidden") == .hidden)
        // Stored strings are a persistence contract: never rename them.
        #expect(RiskSummaryPlacement.allCases.map(\.rawValue) == ["bottom", "top", "hidden"])
        for placement in RiskSummaryPlacement.allCases {
            #expect(RiskSummaryPlacement(storedValue: placement.rawValue) == placement)
        }
    }

    @Test func rankingRiskThenUsageThenReset() {
        let soon = now.addingTimeInterval(3_600), later = now.addingTimeInterval(7_200)
        let grok = RiskItem(title: "Grok Bot", usedPercent: 53, resetsAt: later, risk: .safe)
        let auto = RiskItem(title: "Auto", usedPercent: 36, resetsAt: later, risk: .atRisk)
        #expect(auto.outranks(grok))
        #expect(!grok.outranks(auto))
        let higher = RiskItem(title: "A", usedPercent: 60, resetsAt: later, risk: .watch)
        let lower = RiskItem(title: "B", usedPercent: 40, resetsAt: soon, risk: .watch)
        #expect(higher.outranks(lower))
        let early = RiskItem(title: "C", usedPercent: 40, resetsAt: soon, risk: .watch)
        let late = RiskItem(title: "D", usedPercent: 40, resetsAt: later, risk: .watch)
        let never = RiskItem(title: "E", usedPercent: 40, resetsAt: nil, risk: .watch)
        #expect(early.outranks(late))
        #expect(late.outranks(never))
        #expect(!early.outranks(early))
    }

    @Test func summaryHeadlinesTheMostThreatenedLimit() throws {
        let reset = now.addingTimeInterval(86_400)
        let windows = [
            RiskItem(title: "Cursor · Grok Bot", usedPercent: 53, resetsAt: reset, risk: .safe),
            RiskItem(title: "Cursor · Auto", usedPercent: 36, resetsAt: reset, risk: .atRisk),
            RiskItem(title: "Codex · Weekly", usedPercent: 26, resetsAt: reset, risk: .watch),
        ]
        let summary = try #require(RiskSummary(items: windows))
        #expect(summary.top.title == "Cursor · Auto")
        #expect(summary.atRiskCount == 1)
        #expect(summary.limitCount == 3)

        let spend = RiskItem(title: "Cursor · On-demand spend", usedPercent: 104, resetsAt: reset, risk: .exhausted)
        let withSpend = try #require(RiskSummary(items: windows + [spend]))
        #expect(withSpend.top.title == "Cursor · On-demand spend")
        #expect(withSpend.atRiskCount == 2)
        #expect(withSpend.limitCount == 4)

        #expect(RiskSummary(items: []) == nil)
    }

    @Test func missingForecastIsNotOnTrack() throws {
        let reset = now.addingTimeInterval(86_400)
        let weekly = RiskItem(title: "Codex · Weekly", usedPercent: 20, resetsAt: reset, risk: .safe)
        let model = RiskItem(title: "Cursor · Auto", usedPercent: 26, resetsAt: reset, risk: .safe, missingForecast: true)

        let known = try #require(RiskSummary(items: [weekly]))
        #expect(known.allOnTrack)
        #expect(known.statusLabel == "All 1 limits on track")

        // Low usage but no forecast: the summary says so instead of "All 2 limits on track".
        let mixed = try #require(RiskSummary(items: [weekly, model]))
        #expect(mixed.noForecastCount == 1)
        #expect(!mixed.allOnTrack)
        #expect(mixed.statusLabel == "1 on track · 1 limit without forecast")

        let unknownOnly = try #require(RiskSummary(items: [model]))
        #expect(unknownOnly.statusLabel == "1 limit without forecast")

        // An at-risk limit still headlines; a high-usage limit without a forecast is at risk by level, not unknown.
        let hot = RiskItem(title: "Claude · Session", usedPercent: 90, resetsAt: reset, risk: .atRisk, missingForecast: true)
        let risky = try #require(RiskSummary(items: [weekly, model, hot]))
        #expect(risky.noForecastCount == 1)
        #expect(risky.statusLabel == "1 limit at risk")
    }

    @Test func spendOverLimit() {
        #expect(UsageCredits(id: "od", title: "On-demand", used: 1.04, limit: 1.00).isOverLimit)
        #expect(UsageCredits(id: "od", title: "On-demand", used: 1.00, limit: 1.00).isOverLimit)
        #expect(!UsageCredits(id: "od", title: "On-demand", used: 0.50, limit: 1.00).isOverLimit)
        #expect(!UsageCredits(id: "od", title: "On-demand", used: 5, limit: nil).isOverLimit)
    }

    @Test func compactForecastLabel() {
        let reset = now.addingTimeInterval(4 * 86_400)
        let runsOut = now.addingTimeInterval(86_400 + 3_600)
        let atRisk = UsageForecast(projectedPercent: 140, runsOutAt: runsOut, resetsAt: reset, ratePerHour: 2, basis: .recent, risk: .atRisk)
        #expect(atRisk.compactLabel(now: now, calendar: cal, locale: locale)
                == "runs out \(runsOut.resetClockLabel(now: now, calendar: cal, locale: locale))")
        // The full label keeps the gap to the reset; the compact one drops it.
        #expect(atRisk.label(now: now, calendar: cal, locale: locale).hasSuffix("before reset"))
        #expect(!atRisk.compactLabel(now: now, calendar: cal, locale: locale).contains("before reset"))

        let fits = UsageForecast(projectedPercent: 82.4, runsOutAt: nil, resetsAt: reset, ratePerHour: 1, basis: .recent, risk: .safe)
        #expect(fits.compactLabel(now: now, calendar: cal, locale: locale) == "fits, ends at ~82%")
        let done = UsageForecast(projectedPercent: 100, runsOutAt: nil, resetsAt: reset, ratePerHour: 0, basis: .recent, risk: .exhausted)
        #expect(done.compactLabel(now: now, calendar: cal, locale: locale) == "limit reached")
    }

    @Test func compactRemaining() {
        #expect(now.addingTimeInterval(4 * 86_400 + 21 * 3_600).compactRemainingLabel(now: now) == "4d")
        #expect(now.addingTimeInterval(2 * 3_600 + 6 * 60).compactRemainingLabel(now: now) == "2h")
        #expect(now.addingTimeInterval(35 * 60).compactRemainingLabel(now: now) == "35m")
        #expect(now.addingTimeInterval(30).compactRemainingLabel(now: now) == "1m")
        #expect(now.addingTimeInterval(-1).compactRemainingLabel(now: now) == "passed")
    }

    @Test func primaryWindowChoice() {
        let reset = now.addingTimeInterval(86_400)
        let cursor = UsageSnapshot(provider: .cursor, account: nil, plan: nil, windows: [
            UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 32, resetsAt: reset),
            UsageWindow(id: "auto", kind: .model, title: "Auto", usedPercent: 39, resetsAt: reset),
            UsageWindow(id: "api", kind: .model, title: "Other models", usedPercent: 5, resetsAt: reset, prominent: false),
            UsageWindow(id: "grok-bot", kind: .weekly, title: "Grok Bot", usedPercent: 53, resetsAt: reset),
        ], deviceName: "test")

        let standard = cursor.overviewLayout()
        #expect(standard.main?.id == "plan")
        #expect(standard.cards.map(\.id) == ["auto", "grok-bot"])

        let grok = cursor.overviewLayout(primaryWindowID: "grok-bot")
        #expect(grok.main?.id == "grok-bot")
        #expect(grok.cards.map(\.id) == ["plan", "auto"])

        // A sub-window the user picked becomes the big bar even though the overview hides it.
        let api = cursor.overviewLayout(primaryWindowID: "api")
        #expect(api.main?.id == "api")
        #expect(api.cards.map(\.id) == ["plan", "auto", "grok-bot"])

        // A pick that is no longer reported falls back to the default.
        #expect(cursor.overviewLayout(primaryWindowID: "gone").main?.id == "plan")

        let claude = UsageSnapshot(provider: .claude, account: nil, plan: nil, windows: [
            UsageWindow(id: "weekly", kind: .weekly, title: "Weekly", usedPercent: 2, resetsAt: reset),
            UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 16, resetsAt: reset),
        ], deviceName: "test")
        #expect(claude.overviewLayout().main?.id == "session")
        #expect(claude.overviewLayout().cards.map(\.id) == ["weekly"])
    }

    @Test func atRiskSubWindowBecomesACard() {
        let reset = now.addingTimeInterval(86_400)
        // Auto just under the total: the provider marks it minor, so the overview alone hides it.
        let cursor = UsageSnapshot(provider: .cursor, account: nil, plan: nil, windows: [
            UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 32, resetsAt: reset),
            UsageWindow(id: "auto", kind: .model, title: "Auto", usedPercent: 30, resetsAt: reset, prominent: false),
            UsageWindow(id: "grok-bot", kind: .weekly, title: "Grok Bot", usedPercent: 53, resetsAt: reset),
        ], deviceName: "test")
        #expect(cursor.overviewLayout().cards.map(\.id) == ["grok-bot"])
        let promoted = cursor.overviewLayout { $0.id == "auto" }
        #expect(promoted.main?.id == "plan")
        #expect(promoted.cards.map(\.id) == ["grok-bot", "auto"])
        // Promoting an already shown window does not duplicate it.
        #expect(cursor.overviewLayout { _ in true }.cards.map(\.id) == ["grok-bot", "auto"])
    }
}

/// Phase A1 · current behaviour, enforced. How today's forecast risk drives the summary (Docs/redesign-astra-6.3.md
/// §2.1 step 5). Characterizations for phase B to change on purpose, not requirements.
struct CurrentRiskCharacterizationTests {
    private typealias F = AssessmentFixtures
    private let now = AssessmentFixtures.grokMeasured

    private var cursor: UsageSnapshot {
        let cycleEnd = F.date(2026, 12, 30, 6, 23)
        return UsageSnapshot(provider: .cursor, account: nil, plan: "Team", windows: [
            UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 3, resetsAt: cycleEnd),
            UsageWindow(id: "auto", kind: .model, title: "Auto (Cursor models)", usedPercent: 3, resetsAt: cycleEnd, prominent: false),
            F.grokWindow(),
        ], credits: [
            UsageCredits(id: "plan", title: "Included usage", used: 600, limit: 20, resetsAt: cycleEnd),
            UsageCredits(id: "on-demand", title: "On-demand spend", used: 2.1, limit: 2, resetsAt: cycleEnd),
        ], fetchedAt: now, deviceName: "test")
    }

    /// A recent burst on a 31% weekly limit headlines the summary as "at risk".
    @Test func grokBurstHeadlinesTheSummary() throws {
        let items = RiskItem.items(for: cursor, name: "Cursor", now: now) { $0.id == "grok-bot" ? F.grokBurst.forecast() : nil }
        let summary = try #require(RiskSummary(items: items))
        #expect(summary.top.title == "Cursor · On-demand spend")      // spend over its cap outranks a forecast
        let grok = try #require(items.first { $0.title == "Cursor · Grok Bot" })
        #expect(grok.risk == .atRisk)
        #expect(summary.atRiskCount == 2)
        #expect(summary.statusLabel == "2 limits at risk")
        // The included-usage line mirrors the "plan" window and is never a second limit, even far over its cap.
        #expect(!items.contains { $0.title == "Cursor · Included usage" })
        // The minor Auto row stays out while nothing predicts it runs out.
        #expect(!items.contains { $0.title == "Cursor · Auto (Cursor models)" })
    }

    /// A minor sub-window joins the summary once its own forecast crosses before reset.
    @Test func minorWindowJoinsWhenItsForecastRunsOut() {
        let atRisk = UsageForecast(projectedPercent: 140, runsOutAt: now.addingTimeInterval(3_600), resetsAt: now.addingTimeInterval(86_400),
                                   ratePerHour: 1, basis: .recent, risk: .atRisk)
        let items = RiskItem.items(for: cursor, name: "Cursor", now: now) { $0.id == "auto" ? atRisk : nil }
        #expect(items.contains { $0.title == "Cursor · Auto (Cursor models)" && $0.risk == .atRisk })
    }

    /// "Watch" counts as on track: the headline claims every limit fits.
    @Test func watchCountsAsOnTrack() throws {
        let watch = RiskItem(title: "Cursor · Grok Bot", usedPercent: 31, resetsAt: F.grokReset, risk: .watch)
        let summary = try #require(RiskSummary(items: [watch]))
        #expect(summary.allOnTrack)
        #expect(summary.statusLabel == "All 1 limits on track")
    }

    /// Losing the forecast falls back to 50/80 usage levels, so 81% turns red and 79% amber without new evidence.
    @Test func losingEvidenceRecoloursByUsageLevel() {
        #expect(UsageForecast.Risk(usedPercent: 81, forecast: nil) == .atRisk)
        #expect(UsageForecast.Risk(usedPercent: 79, forecast: nil) == .watch)
        #expect(UsageForecast.Risk(usedPercent: 49, forecast: nil) == .safe)
    }

    /// A stale reading has no forecast but still ranks by threshold and counts toward "at risk".
    @Test func staleReadingStillRanksByThreshold() throws {
        let snapshot = UsageSnapshot(provider: .claude, account: nil, plan: nil, windows: [
            UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 90, resetsAt: F.sessionReset),
        ], fetchedAt: now.addingTimeInterval(-7_200), deviceName: "test")
        let items = RiskItem.items(for: snapshot, name: "Claude Code", now: now) { _ in nil }
        let summary = try #require(RiskSummary(items: items))
        #expect(summary.top.risk == .atRisk)
        #expect(summary.top.missingForecast)
        #expect(summary.atRiskCount == 1)
        #expect(summary.noForecastCount == 0)                          // hidden behind the risk headline
    }

    /// Equal risk, usage and reset: neither outranks, so input order picks the headline.
    @Test func exactTieKeepsInputOrder() throws {
        let a = RiskItem(title: "A", usedPercent: 40, resetsAt: F.grokReset, risk: .watch)
        let b = RiskItem(title: "B", usedPercent: 40, resetsAt: F.grokReset, risk: .watch)
        #expect(!a.outranks(b) && !b.outranks(a))
        let ab = try #require(RiskSummary(items: [a, b]))
        let ba = try #require(RiskSummary(items: [b, a]))
        #expect(ab.top.title == "A")
        #expect(ba.top.title == "B")
    }
}

/// Rules of Docs/redesign-astra-6.3.md §4.5 on the new API since phase B3 (`AssessmentEngine`, `RiskPolicy`,
/// `DisplayFrame`). The legacy `RiskItem`/`RiskSummary` keep today's behaviour (see `CurrentRiskCharacterizationTests`).
struct IntendedRiskTests {
    private typealias F = AssessmentFixtures

    @Test func burstAloneNeverCountsAtRisk() throws {
        let frame = AssessmentTestKit.frame(F.grokBurst, provider: .cursor, name: "Cursor")
        let display = frame.display(at: F.grokMeasured)
        #expect(display.urgentCount == 0)
        #expect(display.ranked.first?.severity == .uncertain)
    }

    @Test func watchIsNotOnTrack() throws {
        let display = AssessmentTestKit.display([AssessmentTestKit.entry("a", used: 92, severity: .watch)])
        #expect(!display.allClear)
        #expect(display.headline == .watch)
    }

    @Test func missingEvidenceDoesNotRecolour() throws {
        let model = UsageWindow(id: "m", kind: .model, title: "Model", usedPercent: 81, resetsAt: F.grokReset)
        let frame = AssessmentEngine.ingest([AssessmentTestKit.input(model, at: F.grokMeasured)], deviceID: "mac",
                                            history: UsageHistory(), previous: [:], calendar: F.calendar)
        let entry = try #require(frame.display(at: F.grokMeasured).ranked.first)
        #expect(try #require(entry.severity) < .watch)
    }

    @Test func staleReadingIsOutsideLiveRanking() throws {
        let measured = F.sessionMeasured.addingTimeInterval(-7_200)
        let window = UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 90, resetsAt: F.sessionReset)
        let frame = AssessmentEngine.ingest([AssessmentTestKit.input(window, at: measured)], deviceID: "mac",
                                            history: UsageHistory(), previous: [:], calendar: F.calendar)
        let display = frame.display(at: F.sessionMeasured)
        #expect(display.urgentCount == 0)
        #expect(display.ranked.isEmpty)
        #expect(display.unavailable.first?.reason == .stale)
        #expect(display.headline == .checkReadings)
    }

    @Test func tieBrokenByStableIdentity() throws {
        let a = AssessmentTestKit.entry("A", used: 40, severity: .watch)
        let b = AssessmentTestKit.entry("B", used: 40, severity: .watch)
        #expect(AssessmentTestKit.display([b, a]).ranked.first?.limit.id.sourceID == "A")
        #expect(AssessmentTestKit.display([a, b]).ranked.first?.limit.id.sourceID == "A")
    }
}

/// Builders for assessment tests: frames from fixture timelines, and limits with a given decision.
enum AssessmentTestKit {
    typealias F = AssessmentFixtures

    static func input(_ window: UsageWindow, at date: Date, provider: ProviderID = .claude, instanceID: String? = nil,
                      name: String = "Claude Code", failed: Bool = false, staleAfter: TimeInterval = 900) -> MeasurementInput {
        MeasurementInput(snapshot: UsageSnapshot(provider: provider, instanceID: instanceID, account: nil, plan: nil, windows: [window],
                                                 fetchedAt: date, deviceName: "test"),
                         name: name, failed: failed, staleAt: date.addingTimeInterval(staleAfter))
    }

    /// The history a host would have kept for a timeline, up to (not including) its measurement.
    static func history(_ timeline: AssessmentFixtures.Timeline, provider: ProviderID, instanceID: String? = nil) -> UsageHistory {
        var history = UsageHistory()
        for sample in timeline.samples where sample.at < timeline.measuredAt {
            var window = timeline.window
            window.usedPercent = sample.percent
            history.record(UsageSnapshot(provider: provider, instanceID: instanceID, account: nil, plan: nil, windows: [window],
                                         fetchedAt: sample.at, deviceName: "test"), at: sample.at)
        }
        return history
    }

    static func frame(_ timeline: AssessmentFixtures.Timeline, provider: ProviderID, name: String,
                      previous: [LimitID: RiskState] = [:]) -> AssessmentFrame {
        AssessmentEngine.ingest([input(timeline.window, at: timeline.measuredAt, provider: provider, name: name)], deviceID: "mac",
                                history: history(timeline, provider: provider), previous: previous, calendar: F.calendar)
    }

    static let now = AssessmentFixtures.grokMeasured

    static func evidence(crossing: Date?, projected: Double = 120, confidence: Confidence = .strong,
                         validUntil: Date? = nil, baselineCrossing: Date? = nil, jumpCaps: Bool = false) -> Evidence {
        Evidence(baselinePerHour: 1, recentPerHour: 1, recentSpan: 3_600, sampleCount: 13, recentWeight: 0.6,
                 confidence: confidence, reason: nil, risingIntervals: 12,
                 estimate: Projection(projectedPercent: projected, crossing: crossing,
                                      validUntil: validUntil ?? crossing ?? .distantFuture),
                 scenario: nil, baselineCrossing: baselineCrossing, jumpCapsSeverity: jumpCaps)
    }

    /// A limit with a fixed decision, for ranking and counting.
    static func entry(_ source: String, used: Double, severity: Severity?, crossing: Date? = nil, reset: Date? = F.grokReset,
                      reason: PauseReason? = nil, breakdown: Bool = false, staleAt: Date = .distantFuture) -> LimitAssessment {
        var state = RiskState()
        state.severity = severity
        let reading = LimitReading(used: used, measuredAt: now, start: nil, reset: reset, staleAt: staleAt)
        return LimitAssessment(id: LimitID(deviceID: "mac", instanceID: "i", sourceID: source), provider: .claude,
                               title: source, sourceKey: source, kind: .window, isBreakdown: breakdown, reading: reading, pace: nil,
                               evidence: crossing.map { evidence(crossing: $0) },
                               decision: RiskDecision(severity: severity, reason: reason, cause: nil, state: state))
    }

    static func display(_ limits: [LimitAssessment], at date: Date = now) -> DisplayFrame {
        AssessmentFrame(limits: limits, states: [:]).display(at: date)
    }
}

/// Phase B3 · persistence, confirmation, recovery and expiry of the risk policy (§4.5), and the frame's ranking,
/// counts and placement.
struct RiskPolicyTests {
    private typealias F = AssessmentFixtures
    private typealias K = AssessmentTestKit
    private let t = AssessmentFixtures.date(2026, 12, 13, 1, 0)
    private var reset: Date { t.addingTimeInterval(3_600) }

    private func reading(_ used: Double, at offset: TimeInterval, reset: Date? = nil, failed: Bool = false) -> LimitReading {
        let r = reset ?? self.reset
        return LimitReading(used: used, measuredAt: t.addingTimeInterval(offset), start: r.addingTimeInterval(-18_000), reset: r,
                            staleAt: t.addingTimeInterval(offset + 900), failed: failed)
    }

    /// A candidate crossing 40 min after `offset`, valid 15 min.
    private func candidate(at offset: TimeInterval, confidence: Confidence = .strong, validFor: TimeInterval = 900) -> Evidence {
        K.evidence(crossing: t.addingTimeInterval(offset + 1_200), confidence: confidence, validUntil: t.addingTimeInterval(offset + validFor))
    }

    private let fits = AssessmentTestKit.evidence(crossing: nil, projected: 80)

    // MARK: §4.6 session replay

    @Test func sessionIsWatchFirstAndLikelyOnceConfirmed() throws {
        let staleAfter: TimeInterval = 900
        let earlier = F.sessionRise.reading(at: F.sessionEarlier)
        func decide(_ timeline: AssessmentFixtures.Timeline, previous: RiskState?) throws -> RiskDecision {
            let window = timeline.window
            let reading = LimitReading(used: window.usedPercent, measuredAt: timeline.measuredAt,
                                       start: window.windowStart(calendar: F.calendar), reset: window.resetsAt,
                                       staleAt: timeline.measuredAt.addingTimeInterval(staleAfter))
            return RiskPolicy.decide(reading, evidence: timeline.evidence(staleAt: reading.staleAt), previous: previous)
        }
        let first = try decide(earlier, previous: nil)
        #expect(first.severity == .watch)
        #expect(first.cause == .checking)
        let confirmed = try decide(F.sessionRise, previous: first.state)
        #expect(confirmed.severity == .likely)                       // F.Intended.Session.severity
        let freshOnly = try decide(F.sessionRise, previous: nil)
        #expect(freshOnly.severity == .watch)                        // F.Intended.Session.freshOnlySeverity
        // Through the engine: the frame of 01:03 after the one of 00:58.
        let before = K.frame(earlier, provider: .claude, name: "Claude Code")
        let after = K.frame(F.sessionRise, provider: .claude, name: "Claude Code", previous: before.states)
        let top = try #require(after.display(at: F.sessionMeasured).ranked.first)
        #expect(top.severity == .likely)
        #expect(abs(try #require(top.crossing).timeIntervalSince(F.Intended.Session.likelyFull)) < 10)
        #expect(after.display(at: F.sessionMeasured).headline == .mostAtRisk)
    }

    @Test func grokBurstScoresUncertain() throws {
        let frame = K.frame(F.grokBurst, provider: .cursor, name: "Cursor")
        let limit = try #require(frame.limits.first)
        #expect(limit.decision.severity == .uncertain)              // F.Intended.Grok.severity
        #expect(limit.evidence?.confidence == .low)
        #expect(limit.title == "Cursor · Grok Bot")
        #expect(limit.pace.map { abs($0.expectedPercent - F.Intended.Grok.expectedPercent) < 0.05 } == true)
    }

    // MARK: Persistence and confirmation

    @Test func confirmationNeedsFiveMinutesOfCandidates() {
        let a = RiskPolicy.decide(reading(80, at: 0), evidence: candidate(at: 0), previous: nil)
        let b = RiskPolicy.decide(reading(82, at: 120), evidence: candidate(at: 120), previous: a.state)
        let c = RiskPolicy.decide(reading(84, at: 300), evidence: candidate(at: 300), previous: b.state)
        #expect(a.severity == .watch && a.cause == .checking)
        #expect(b.severity == .watch)
        #expect(c.severity == .likely)
        // Staying a candidate stays likely.
        #expect(RiskPolicy.decide(reading(85, at: 600), evidence: candidate(at: 600), previous: c.state).severity == .likely)
    }

    @Test func aGapExpiryOrNonCandidateStartsOver() {
        let a = RiskPolicy.decide(reading(80, at: 0), evidence: candidate(at: 0, validFor: 3_600), previous: nil)
        // More than 30 min between observations.
        #expect(RiskPolicy.decide(reading(82, at: 2_400), evidence: candidate(at: 2_400), previous: a.state).severity == .watch)
        // The first candidate's estimate expired before the next observation.
        let short = RiskPolicy.decide(reading(80, at: 0), evidence: candidate(at: 0, validFor: 180), previous: nil)
        #expect(RiskPolicy.decide(reading(82, at: 300), evidence: candidate(at: 300), previous: short.state).severity == .watch)
        // A non-candidate in between.
        let fit = RiskPolicy.decide(reading(81, at: 180), evidence: fits, previous: a.state)
        #expect(fit.severity == .within)
        #expect(RiskPolicy.decide(reading(82, at: 360), evidence: candidate(at: 360), previous: fit.state).severity == .watch)
        // A failure in between.
        let failed = RiskPolicy.decide(reading(81, at: 180, failed: true), evidence: nil, previous: a.state)
        #expect(failed.severity == nil && failed.reason == .failed)
        #expect(RiskPolicy.decide(reading(82, at: 360), evidence: candidate(at: 360), previous: failed.state).severity == .watch)
    }

    /// u ≥ 95, strong, full within 10 min: two qualifying observations 2 min apart confirm.
    @Test func imminentCaseConfirmsAfterTwoMinutes() {
        func soon(_ offset: TimeInterval) -> Evidence {
            K.evidence(crossing: t.addingTimeInterval(offset + 300), validUntil: t.addingTimeInterval(offset + 300))
        }
        let a = RiskPolicy.decide(reading(96, at: 0), evidence: soon(0), previous: nil)
        let b = RiskPolicy.decide(reading(97.5, at: 120), evidence: soon(120), previous: a.state)
        #expect(a.severity == .watch)
        #expect(b.severity == .likely)
        // Not imminent (moderate evidence): the full five minutes.
        let m = RiskPolicy.decide(reading(96, at: 0), evidence: K.evidence(crossing: t.addingTimeInterval(300), confidence: .moderate),
                                  previous: nil)
        let n = RiskPolicy.decide(reading(97.5, at: 120), evidence: K.evidence(crossing: t.addingTimeInterval(420), confidence: .moderate),
                                  previous: m.state)
        #expect(n.severity == .watch)
    }

    /// A likely confirmed by the imminent exception stays likely while its run continues, even when the next
    /// candidate is only moderate and the full five minutes have not passed (§4.5 hysteresis).
    @Test func confirmedRunStaysLikelyWhileItContinues() {
        func soon(_ offset: TimeInterval) -> Evidence {
            K.evidence(crossing: t.addingTimeInterval(offset + 300), validUntil: t.addingTimeInterval(offset + 300))
        }
        let a = RiskPolicy.decide(reading(96, at: 0), evidence: soon(0), previous: nil)
        let b = RiskPolicy.decide(reading(97.5, at: 120), evidence: soon(120), previous: a.state)
        #expect(b.severity == .likely)
        let moderate = K.evidence(crossing: t.addingTimeInterval(480), confidence: .moderate, validUntil: t.addingTimeInterval(480))
        let c = RiskPolicy.decide(reading(98, at: 180), evidence: moderate, previous: b.state)
        #expect(c.severity == .likely)
        // A run interrupted by its expired estimate must be confirmed again.
        let later = K.evidence(crossing: t.addingTimeInterval(900), confidence: .moderate, validUntil: t.addingTimeInterval(900))
        let restarted = RiskPolicy.decide(reading(98, at: 600), evidence: later, previous: b.state)
        #expect(restarted.severity == .watch && restarted.cause == .checking)
    }

    /// A corrected reading at the same measurement time is decided anew: 80% → 100% is reached at once. The same
    /// reading again stays a replay.
    @Test func sameInstantCorrectionIsDecidedAnew() {
        let first = RiskPolicy.decide(reading(80, at: 0), evidence: fits, previous: nil)
        #expect(first.severity == .within)
        let corrected = RiskPolicy.decide(reading(100, at: 0), evidence: nil, previous: first.state)
        #expect(corrected.severity == .reached)
        let replay = RiskPolicy.decide(reading(100, at: 0), evidence: nil, previous: corrected.state)
        #expect(replay == corrected)
    }

    /// A replay of the same measurement, or viewing it later, never advances confirmation.
    @Test func replayNeverConfirms() {
        let a = RiskPolicy.decide(reading(80, at: 0), evidence: candidate(at: 0), previous: nil)
        let replay = RiskPolicy.decide(reading(80, at: 0), evidence: candidate(at: 0), previous: a.state)
        #expect(replay == a)
        let display = RiskPolicy.effective(a, reading: reading(80, at: 0), estimate: candidate(at: 0).estimate,
                                           now: t.addingTimeInterval(600))
        #expect(display.severity == .watch)
        #expect(replay.state == a.state)
    }

    // MARK: Recovery and hysteresis

    @Test func confirmedWarningHoldsWatchUntilTwoNonCandidatesFiveMinutesApart() {
        let a = RiskPolicy.decide(reading(80, at: 0), evidence: candidate(at: 0), previous: nil)
        let likely = RiskPolicy.decide(reading(82, at: 300), evidence: candidate(at: 300), previous: a.state)
        #expect(likely.severity == .likely)
        let first = RiskPolicy.decide(reading(82, at: 600), evidence: fits, previous: likely.state)
        #expect(first.severity == .watch && first.cause == .held)      // red cleared at once, Watch held
        let tooSoon = RiskPolicy.decide(reading(82, at: 720), evidence: fits, previous: first.state)
        #expect(tooSoon.severity == .watch)
        let released = RiskPolicy.decide(reading(82, at: 900), evidence: fits, previous: tooSoon.state)
        #expect(released.severity == .within)
        // A candidate in between must be confirmed again, and restarts the release.
        let again = RiskPolicy.decide(reading(83, at: 720), evidence: candidate(at: 720), previous: first.state)
        #expect(again.severity == .watch && again.cause == .checking)
        let afterAgain = RiskPolicy.decide(reading(83, at: 900), evidence: fits, previous: again.state)
        #expect(afterAgain.severity == .watch)
    }

    @Test func lostConfidenceOrNewCycleClearsAtOnce() {
        let a = RiskPolicy.decide(reading(80, at: 0), evidence: candidate(at: 0), previous: nil)
        let likely = RiskPolicy.decide(reading(82, at: 300), evidence: candidate(at: 300), previous: a.state)
        let lost = RiskPolicy.decide(reading(82, at: 600), evidence: K.evidence(crossing: nil, projected: 80, confidence: .low),
                                     previous: likely.state)
        #expect(lost.severity == .uncertain)
        let nextCycle = reset.addingTimeInterval(18_000)
        let rolled = RiskPolicy.decide(reading(2, at: 600, reset: nextCycle), evidence: fits, previous: likely.state)
        #expect(rolled.severity == .within)
        #expect(!rolled.state.confirmed)
    }

    // MARK: Candidate rule

    @Test func longWindowsAndSingleJumpsNeedMoreThanACrossing() {
        let weekReset = t.addingTimeInterval(4 * 86_400)
        let week = LimitReading(used: 31, measuredAt: t, start: weekReset.addingTimeInterval(-604_800), reset: weekReset,
                                staleAt: t.addingTimeInterval(900))
        let early = t.addingTimeInterval(86_400)
        // A central crossing a day early, but the baseline alone fits and it is not close and high: Watch.
        let blendedOnly = RiskPolicy.decide(week, evidence: K.evidence(crossing: early), previous: nil)
        #expect(blendedOnly.severity == .watch && blendedOnly.cause == .earlyCrossing)
        #expect(blendedOnly.state.candidateSince == nil)
        // The baseline alone crosses materially early too: a candidate.
        let both = RiskPolicy.decide(week, evidence: K.evidence(crossing: early, baselineCrossing: early), previous: nil)
        #expect(both.cause == .checking)
        // One jump whose baseline before it fit: Watch at most, never a candidate.
        let jump = RiskPolicy.decide(reading(80, at: 0), evidence: K.evidence(crossing: t.addingTimeInterval(1_200), jumpCaps: true),
                                     previous: nil)
        #expect(jump.severity == .watch && jump.cause == .earlyCrossing)
        // An immaterial gap: crossing 4 min before the session reset.
        let late = RiskPolicy.decide(reading(80, at: 0), evidence: K.evidence(crossing: reset.addingTimeInterval(-240)), previous: nil)
        #expect(late.cause == .earlyCrossing)
    }

    @Test func tableBelowCandidates() {
        #expect(RiskPolicy.decide(reading(91, at: 0), evidence: fits, previous: nil).cause == .headroom)
        #expect(RiskPolicy.decide(reading(91, at: 0), evidence: nil, previous: nil).severity == .watch)
        #expect(RiskPolicy.decide(reading(60, at: 0), evidence: K.evidence(crossing: nil, projected: 98.5), previous: nil).cause == .closeAtReset)
        #expect(RiskPolicy.decide(reading(60, at: 0), evidence: fits, previous: nil).severity == .within)
        // §4.5 is read top down: P ≥ 98 is Watch whatever the confidence; low confidence only rules out red and "within".
        #expect(RiskPolicy.decide(reading(60, at: 0), evidence: K.evidence(crossing: nil, projected: 99, confidence: .low),
                                  previous: nil).cause == .closeAtReset)
        #expect(RiskPolicy.decide(reading(60, at: 0), evidence: K.evidence(crossing: nil, projected: 90, confidence: .low),
                                  previous: nil).severity == .uncertain)
        #expect(RiskPolicy.decide(reading(100, at: 0), evidence: nil, previous: nil).severity == .reached)
        #expect(RiskPolicy.decide(reading(50, at: 0, reset: t), evidence: nil, previous: nil).reason == .awaitingReset)
    }

    // MARK: Expiry at display time

    @Test func expiryAndStalenessAtDisplay() {
        let r = reading(80, at: 0)
        let c = candidate(at: 0)
        let a = RiskPolicy.decide(r, evidence: c, previous: nil)
        #expect(RiskPolicy.effective(a, reading: r, estimate: c.estimate, now: t.addingTimeInterval(899)).severity == .watch)
        let expired = RiskPolicy.effective(a, reading: r, estimate: c.estimate, now: t.addingTimeInterval(900))
        #expect(expired.severity == nil && expired.reason == .stale)             // stale deadline == estimate expiry here
        let long = LimitReading(used: 80, measuredAt: t, start: nil, reset: reset, staleAt: t.addingTimeInterval(3_000))
        let lapsed = RiskPolicy.effective(a, reading: long, estimate: c.estimate, now: t.addingTimeInterval(1_000))
        #expect(lapsed.severity == .uncertain && lapsed.reason == .expired)
        var high = long
        high.used = 93
        #expect(RiskPolicy.effective(a, reading: high, estimate: c.estimate, now: t.addingTimeInterval(1_000)).cause == .headroom)
        let full = LimitReading(used: 100, measuredAt: t, start: nil, reset: reset, staleAt: t.addingTimeInterval(900))
        let reached = RiskPolicy.decide(full, evidence: nil, previous: nil)
        #expect(RiskPolicy.effective(reached, reading: full, estimate: nil, now: t.addingTimeInterval(600)).severity == .reached)
        #expect(RiskPolicy.effective(reached, reading: full, estimate: nil, now: t.addingTimeInterval(900)).reason == .stale)
        #expect(RiskPolicy.effective(reached, reading: full, estimate: nil, now: reset).reason == .stale)
    }

    // MARK: Ranking, counts, placement

    @Test func rankingOrderWithinEachState() {
        let soon = K.now.addingTimeInterval(3_600), later = K.now.addingTimeInterval(7_200)
        let likelyLate = K.entry("likely-late", used: 90, severity: .likely, crossing: later)
        let likelySoon = K.entry("likely-soon", used: 40, severity: .likely, crossing: soon)
        let reachedShort = K.entry("reached-short", used: 100, severity: .reached, reset: soon)
        let reachedLong = K.entry("reached-long", used: 100, severity: .reached, reset: later)
        let reachedUnknown = K.entry("reached-unknown", used: 100, severity: .reached, reset: nil)
        let watchCrossing = K.entry("watch-crossing", used: 50, severity: .watch, crossing: later)
        let watchHigh = K.entry("watch-high", used: 95, severity: .watch)
        let withinHigh = K.entry("within-high", used: 60, severity: .within)
        let withinSooner = K.entry("within-sooner", used: 50, severity: .within, reset: soon)
        let withinUnknown = K.entry("within-unknown", used: 50, severity: .within, reset: nil)
        let inputs = [withinUnknown, watchHigh, likelyLate, reachedUnknown, withinSooner, reachedShort, watchCrossing,
                      likelySoon, withinHigh, reachedLong]
        let expected = ["reached-long", "reached-short", "reached-unknown", "likely-soon", "likely-late", "watch-crossing",
                        "watch-high", "within-high", "within-sooner", "within-unknown"]
        #expect(K.display(inputs).ranked.map(\.limit.id.sourceID) == expected)
        #expect(K.display(inputs.reversed()).ranked.map(\.limit.id.sourceID) == expected)
    }

    @Test func countsLabelsAndAllClear() {
        let limits = [
            K.entry("reached", used: 100, severity: .reached),
            K.entry("likely", used: 70, severity: .likely, crossing: K.now.addingTimeInterval(600)),
            K.entry("watch", used: 92, severity: .watch),                     // measured headroom, no forecast
            K.entry("within", used: 30, severity: .within),
            K.entry("uncertain", used: 20, severity: .uncertain),
            K.entry("stale", used: 50, severity: .within, staleAt: K.now),
            K.entry("minor", used: 10, severity: .within, breakdown: true),   // breakdown: not counted until likely
        ]
        let display = K.display(limits)
        let c = display.counts
        let tally: [Int] = [c.reached, c.likely, c.watch, c.within, c.uncertain, c.unavailable]
        #expect(tally == [1, 1, 1, 1, 1, 1])
        #expect(display.statusLabel == "1 reached · 1 at risk · 1 watching · 2 unknown")
        #expect(display.urgentCount == 2)
        #expect(!display.allClear)
        #expect(display.headline == .mostAtRisk)
        let clear = K.display([K.entry("a", used: 30, severity: .within), K.entry("b", used: 20, severity: .within)])
        #expect(clear.allClear)
        #expect(clear.statusLabel == "2 within estimate")
        #expect(clear.headline == .closestLimit)
        // One gap is enough to withhold the all-clear.
        #expect(!K.display([K.entry("a", used: 30, severity: .within), K.entry("b", used: 20, severity: .uncertain)]).allClear)
        #expect(K.display([K.entry("u", used: 20, severity: .uncertain)]).headline == .checkReadings)
    }

    /// Cursor's included-usage line mirrors the plan window: one limit, however far over its cap. Balances stay out;
    /// a real capped budget counts once.
    @Test func mirrorsAndBalancesAreNotLimits() throws {
        let cycleEnd = F.date(2026, 12, 30, 6, 23)
        let cursor = UsageSnapshot(provider: .cursor, account: nil, plan: "Team", windows: [
            UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 3, resetsAt: cycleEnd),
            UsageWindow(id: "auto", kind: .model, title: "Auto", usedPercent: 3, resetsAt: cycleEnd, prominent: false),
        ], credits: [
            UsageCredits(id: "plan", title: "Included usage", used: 600, limit: 20, resetsAt: cycleEnd),
            UsageCredits(id: "mirror", title: "Included dollars", used: 600, limit: 20, resetsAt: cycleEnd, role: .includedMirror),
            UsageCredits(id: "balance", title: "Credits", used: 0, limit: 50, role: .balance),
            UsageCredits(id: "on-demand", title: "On-demand spend", used: 2.1, limit: 2, resetsAt: cycleEnd, role: .cappedBudget),
        ], fetchedAt: F.grokMeasured, deviceName: "test")
        let frame = AssessmentEngine.ingest([MeasurementInput(snapshot: cursor, name: "Cursor", failed: false,
                                                              staleAt: F.grokMeasured.addingTimeInterval(900))],
                                            deviceID: "mac", history: UsageHistory(), previous: [:], calendar: F.calendar)
        #expect(frame.limits.map(\.title) == ["Cursor · Included total", "Cursor · Auto", "Cursor · On-demand spend"])
        let display = frame.display(at: F.grokMeasured)
        #expect(display.ranked.map(\.limit.title) == ["Cursor · On-demand spend", "Cursor · Included total"])
        #expect(display.counts.reached == 1)
    }

    /// A capped budget takes its cycle start from the plan window resetting with it, through the production ingest:
    /// $12 of $20 halfway through a 30-day cycle projects $24 and crosses the cap on day 25. Alone, it has no start.
    @Test func cappedBudgetTakesItsCycleFromThePlanWindow() throws {
        let t = F.grokMeasured
        let cycleEnd = t.addingTimeInterval(15 * 86_400)
        let onDemand = UsageCredits(id: "on-demand", title: "On-demand spend", used: 12, limit: 20, resetsAt: cycleEnd,
                                    role: .cappedBudget)
        let plan = UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 40, resetsAt: cycleEnd,
                               windowSeconds: 30 * 86_400, durationOrigin: .reported)
        func budget(_ windows: [UsageWindow]) throws -> LimitAssessment {
            let snapshot = UsageSnapshot(provider: .cursor, account: nil, plan: "Team", windows: windows, credits: [onDemand],
                                         fetchedAt: t, deviceName: "test")
            let frame = AssessmentEngine.ingest([MeasurementInput(snapshot: snapshot, name: "Cursor", failed: false,
                                                                  staleAt: t.addingTimeInterval(900))],
                                                deviceID: "mac", history: UsageHistory(), previous: [:], calendar: F.calendar)
            return try #require(frame.limits.first { $0.kind == .budget })
        }
        let withPlan = try budget([plan])
        #expect(withPlan.reading.start == t.addingTimeInterval(-15 * 86_400))
        let estimate = try #require(withPlan.evidence?.estimate)
        #expect(abs(estimate.projectedAmount(cap: 20) - 24) < 1e-9)
        #expect(abs(try #require(estimate.crossing).timeIntervalSince(t) - 10 * 86_400) < 1)
        // Known boundaries give the budget its own pace: $12 of $20 halfway is 60% against an even 50%.
        let pace = try #require(withPlan.pace)
        #expect(abs(pace.expectedPercent - 50) < 1e-9)
        #expect(pace.evenLabel == "10 pts above even")
        let alone = try budget([])
        #expect(alone.pace == nil)
        #expect(alone.reading.start == nil)
        #expect(alone.evidence?.estimate == nil)
        #expect(alone.evidence?.reason == .missingStart)
    }

    @Test func placementTopBottomHidden() throws {
        let display = K.display([K.entry("a", used: 100, severity: .reached), K.entry("b", used: 30, severity: .within)])
        let bottom = try #require(display.summary(placement: .bottom))
        let top = try #require(display.summary(placement: .top))
        #expect(bottom.headline == top.headline && bottom.label == top.label && bottom.top == top.top)
        #expect(display.summary(placement: .hidden).map { _ in true } == nil)
        #expect(display.badge(placement: .bottom) == 1)
        #expect(display.badge(placement: .hidden) == nil)
        // Hidden placement changes nothing about the ranking itself.
        #expect(display.ranked.first?.severity == .reached)
    }

    @Test func truncationRanksFirst() {
        let limits = (0..<5).map { K.entry("l\($0)", used: Double($0 * 10), severity: .within) }
        let (shown, overflow) = K.display(limits).top(2)
        #expect(shown.map(\.limit.id.sourceID) == ["l4", "l3"])
        #expect(overflow == 3)
        #expect(K.display(limits).top(9).overflow == 0)
    }

    // MARK: Selection

    @Test func missingMainIsRecoveredWhenItReturns() {
        let reset = F.grokReset
        var cursor = UsageSnapshot(provider: .cursor, account: nil, plan: nil, windows: [
            UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 3, resetsAt: reset),
            F.grokWindow(),
        ], deviceName: "test")
        #expect(LimitSelection.main(in: cursor, pick: "grok-bot") == .init(sourceKey: "grok-bot", unavailablePick: nil))
        cursor.windows.removeLast()                                          // the bot read failed
        let fallback = LimitSelection.main(in: cursor, pick: "grok-bot")
        #expect(fallback.sourceKey == "plan")
        #expect(fallback.unavailablePick == "grok-bot")
        cursor.windows.append(F.grokWindow())
        #expect(LimitSelection.main(in: cursor, pick: "grok-bot").sourceKey == "grok-bot")
        // No windows at all: the first capped budget.
        let spendOnly = UsageSnapshot(provider: .claude, account: nil, plan: nil, windows: [],
                                      credits: [UsageCredits(id: "extra", title: "Extra usage", used: 1, limit: 5, role: .cappedBudget)],
                                      deviceName: "test")
        #expect(LimitSelection.main(in: spendOnly, pick: nil).sourceKey == "credit:extra")
        // A pick equal to what Automatic shows is not unavailable.
        #expect(LimitSelection.main(in: spendOnly, pick: "credit:extra") == .init(sourceKey: "credit:extra", unavailablePick: nil))
    }

    /// An independent capped budget can be picked as the main bar beside windows; balances and mirrors cannot.
    @Test func cappedBudgetIsAPickableMain() {
        let reset = F.grokReset
        let cursor = UsageSnapshot(provider: .cursor, account: nil, plan: nil, windows: [
            UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 3, resetsAt: reset),
        ], credits: [
            UsageCredits(id: "od", title: "On-demand", used: 40, limit: 50, role: .cappedBudget),
            UsageCredits(id: "balance", title: "Balance", used: 0, limit: 12, role: .balance),
        ], deviceName: "test")
        #expect(LimitSelection.main(in: cursor, pick: "credit:od") == .init(sourceKey: "credit:od", unavailablePick: nil))
        #expect(LimitSelection.main(in: cursor, pick: nil) == .init(sourceKey: "plan", unavailablePick: nil))
        #expect(LimitSelection.main(in: cursor, pick: "credit:balance") == .init(sourceKey: "plan", unavailablePick: "credit:balance"))
    }

    /// A reached or likely capped budget is always a visible secondary card; a quiet one waits until watch.
    @Test func urgentBudgetIsAlwaysASecondaryCard() {
        let reset = F.grokReset
        let claude = UsageSnapshot(provider: .claude, account: nil, plan: nil, windows: [
            UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 10, resetsAt: reset),
            UsageWindow(id: "weekly", kind: .weekly, title: "Weekly", usedPercent: 20, resetsAt: reset),
            UsageWindow(id: "sonnet", kind: .weekly, title: "Sonnet", usedPercent: 30, resetsAt: reset),
        ], credits: [
            UsageCredits(id: "extra", title: "Extra usage", used: 5, limit: 5, role: .cappedBudget),
        ], deviceName: "test")
        let reached = LimitSelection.secondary(in: claude, main: "session", severity: { $0 == "credit:extra" ? .reached : .within })
        #expect(reached.shown.first == "credit:extra")
        #expect(reached.shown.contains("credit:extra"))
        let quiet = LimitSelection.secondary(in: claude, main: "session", severity: { _ in .within })
        #expect(!quiet.shown.contains("credit:extra"))
        // Picked as main, it is not repeated below.
        let asMain = LimitSelection.secondary(in: claude, main: "credit:extra", severity: { _ in .reached })
        #expect(!asMain.shown.contains("credit:extra"))
    }

    @Test func secondaryCardsPutUrgentFirstAndKeepThemVisible() {
        let reset = F.grokReset
        let claude = UsageSnapshot(provider: .claude, account: nil, plan: nil, windows: [
            UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 10, resetsAt: reset),
            UsageWindow(id: "weekly", kind: .weekly, title: "Weekly", usedPercent: 20, resetsAt: reset),
            UsageWindow(id: "fable", kind: .model, title: "Fable", usedPercent: 0, resetsAt: reset),
            UsageWindow(id: "sonnet", kind: .model, title: "Sonnet", usedPercent: 99, resetsAt: reset),
            UsageWindow(id: "opus", kind: .model, title: "Opus", usedPercent: 98, resetsAt: reset, prominent: false),
        ], deviceName: "test")
        let severities: [String: Severity] = ["sonnet": .likely, "opus": .reached, "weekly": .within, "fable": .within]
        let pick = LimitSelection.secondary(in: claude, main: "session", severity: { severities[$0] })
        #expect(pick.shown == ["sonnet", "opus"])
        #expect(pick.more == 2)
        let quiet = LimitSelection.secondary(in: claude, main: "session", severity: { _ in .within })
        #expect(quiet.shown == ["weekly", "fable"])
        #expect(quiet.more == 1)                                            // the minor Opus row stays out while within
    }
}

/// Fix round B2: expiry boundary, the imminent exception, low confidence, failures, clock skew, cycle identity,
/// unread providers and pace.
struct RiskPolicyEdgeTests {
    private typealias K = AssessmentTestKit
    private let t = AssessmentFixtures.date(2026, 12, 13, 1, 0)
    private var reset: Date { t.addingTimeInterval(3_600) }

    private func reading(_ used: Double, at offset: TimeInterval, failed: Bool = false, identity: String? = nil) -> LimitReading {
        LimitReading(used: used, measuredAt: t.addingTimeInterval(offset), start: reset.addingTimeInterval(-18_000), reset: reset,
                     staleAt: t.addingTimeInterval(offset + 900), failed: failed, cycleIdentity: identity)
    }

    private func candidate(at offset: TimeInterval, validFor: TimeInterval = 900) -> Evidence {
        K.evidence(crossing: t.addingTimeInterval(offset + 1_200), validUntil: t.addingTimeInterval(offset + validFor))
    }

    /// u ≥ 95, strong, full within 10 min after `offset`.
    private func soon(_ offset: TimeInterval) -> Evidence {
        K.evidence(crossing: t.addingTimeInterval(offset + 300), validUntil: t.addingTimeInterval(offset + 300))
    }

    /// An estimate is expired at its `validUntil` itself, so an observation exactly then starts a new run.
    @Test func candidateExpiresAtItsOwnDeadline() {
        let a = RiskPolicy.decide(reading(80, at: 0), evidence: candidate(at: 0, validFor: 300), previous: nil)
        let b = RiskPolicy.decide(reading(82, at: 300), evidence: candidate(at: 300), previous: a.state)
        #expect(b.severity == .watch && b.cause == .checking)
        #expect(b.state.candidateSince == t.addingTimeInterval(300))
    }

    /// The 2 min exception counts from the first imminent observation, not from an ordinary candidate before it.
    @Test func imminentSpanStartsAtTheFirstImminentObservation() {
        let ordinary = RiskPolicy.decide(reading(80, at: 0), evidence: candidate(at: 0), previous: nil)
        let first = RiskPolicy.decide(reading(96, at: 110), evidence: soon(110), previous: ordinary.state)
        let ten = RiskPolicy.decide(reading(96.5, at: 120), evidence: soon(120), previous: first.state)
        #expect(first.severity == .watch)
        #expect(ten.severity == .watch)                         // 10 s of imminent evidence is not 2 min
        let two = RiskPolicy.decide(reading(97, at: 230), evidence: soon(230), previous: ten.state)
        #expect(two.severity == .likely)                        // 2 min since the first imminent one
    }

    /// Watch rules apply before the confidence split; low confidence never reaches red.
    @Test func lowConfidenceCanBeWatchNeverLikely() {
        let low = K.evidence(crossing: t.addingTimeInterval(1_200), confidence: .low, validUntil: t.addingTimeInterval(900))
        let a = RiskPolicy.decide(reading(60, at: 0), evidence: low, previous: nil)
        #expect(a.severity == .watch && a.cause == .earlyCrossing)
        let b = RiskPolicy.decide(reading(62, at: 400), evidence: low, previous: a.state)
        #expect(b.severity == .watch && b.state.candidateSince == nil)
    }

    /// The cached measurement served again as fresh after a failure is a replay: it cannot clear the failure or start
    /// a run (§5.2). A newer acquisition can.
    @Test func replayAfterAFailureCannotClearIt() {
        let a = RiskPolicy.decide(reading(80, at: 0), evidence: candidate(at: 0), previous: nil)
        let failed = RiskPolicy.decide(reading(80, at: 0, failed: true), evidence: nil, previous: a.state)
        let replay = RiskPolicy.decide(reading(80, at: 0), evidence: candidate(at: 0), previous: failed.state)
        #expect(replay.severity == nil && replay.reason == .failed)
        #expect(replay.state.candidateSince == nil)
        let newer = RiskPolicy.decide(reading(81, at: 60), evidence: candidate(at: 60), previous: replay.state)
        #expect(newer.severity == .watch && newer.state.candidateSince == t.addingTimeInterval(60))
    }

    /// A measurement from the future (§4.1.2): beyond 2 min a clock mismatch outside ranking; within, no prediction
    /// until the clock catches up, while a measured state still holds.
    @Test func futureMeasurementsWaitForTheClock() {
        let r = reading(80, at: 0)
        let a = RiskPolicy.decide(r, evidence: candidate(at: 0), previous: nil)
        let skewed = RiskPolicy.effective(a, reading: r, estimate: candidate(at: 0).estimate, now: t.addingTimeInterval(-600))
        #expect(skewed.severity == nil && skewed.reason == .clockMismatch)
        let early = RiskPolicy.effective(a, reading: r, estimate: candidate(at: 0).estimate, now: t.addingTimeInterval(-60))
        #expect(early.severity == .uncertain)
        let full = reading(100, at: 0)
        let reached = RiskPolicy.decide(full, evidence: nil, previous: nil)
        #expect(RiskPolicy.effective(reached, reading: full, estimate: nil, now: t.addingTimeInterval(-60)).severity == .reached)
    }

    /// Another login, cap or unit (`cycleIdentity`) ends confirmation like a new reset (§4.7).
    @Test func anotherLoginCapOrUnitStartsOver() {
        let a = RiskPolicy.decide(reading(80, at: 0, identity: "a|20.0|USD"), evidence: candidate(at: 0), previous: nil)
        let b = RiskPolicy.decide(reading(82, at: 300, identity: "a|20.0|USD"), evidence: candidate(at: 300), previous: a.state)
        #expect(b.severity == .likely)
        let c = RiskPolicy.decide(reading(41, at: 360, identity: "a|40.0|USD"), evidence: candidate(at: 360), previous: b.state)
        #expect(c.severity == .watch && c.cause == .checking)
        #expect(!c.state.confirmed)
    }

    /// A shown provider that failed with nothing cached keeps "all clear" away and counts as unknown.
    @Test func unreadProviderIsNeverAllClear() {
        let within = K.entry("w", used: 30, severity: .within)
        let frame = AssessmentFrame(limits: [within], states: [:], unreadInstances: ["codex"]).display(at: K.now)
        #expect(!frame.allClear)
        #expect(frame.counts.unavailable == 1)
        #expect(frame.statusLabel == "1 unknown")
        let nothing = AssessmentFrame(limits: [], states: [:], unreadInstances: ["codex"]).display(at: K.now)
        #expect(nothing.headline == .checkReadings)
        let ingested = AssessmentEngine.ingest([], unread: ["codex"], deviceID: "mac", history: UsageHistory(), previous: [:])
        #expect(ingested.unreadInstances == ["codex"])
    }

    /// Pace needs a known start and five minutes of window (§4.2); a length the provider did not report is no start.
    @Test func paceOnlyForAKnownStartAfterFiveMinutes() throws {
        let start = reset.addingTimeInterval(-18_000)
        func pace(_ window: UsageWindow, at date: Date) throws -> LimitAssessment {
            let frame = AssessmentEngine.ingest([K.input(window, at: date, provider: .codex, name: "Codex")], deviceID: "mac",
                                                history: UsageHistory(), previous: [:], calendar: AssessmentFixtures.calendar)
            return try #require(frame.limits.first)
        }
        let unknown = UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 10, resetsAt: reset,
                                  windowSeconds: 18_000, durationOrigin: .unknown)
        let guessed = try pace(unknown, at: start.addingTimeInterval(3_600))
        #expect(guessed.pace == nil && guessed.reading.start == nil)
        let known = UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 1, resetsAt: reset,
                                windowSeconds: 18_000, durationOrigin: .reported)
        #expect(try pace(known, at: start.addingTimeInterval(120)).pace == nil)          // "Just reset"
        #expect(try pace(known, at: start.addingTimeInterval(600)).pace != nil)
    }
}
