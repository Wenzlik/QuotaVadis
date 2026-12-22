import Foundation
import Testing
@testable import QuotaCore

/// A Claude usage response as `ClaudeUsageFetcher` maps it.
private func claude(_ json: String) throws -> UsageSnapshot {
    var s = ClaudeUsageFetcher.snapshot(from: try JSONDecoder().decode(ClaudeUsageResponse.self, from: Data(json.utf8)), plan: "max")
    s.fetchedAt = date("2026-12-22T09:07:31Z")
    s.deviceName = "Mac"
    return s
}

private func date(_ iso: String) -> Date { ISO8601DateFormatter.parseAny(iso)! }

private let locale = Locale(identifier: "en_GB")

/// Through the sync payload's own coders.
private func roundTrip(_ snapshot: UsageSnapshot) throws -> UsageSnapshot {
    try DevicePayload.decoder.decode(UsageSnapshot.self, from: DevicePayload.encoder.encode(snapshot))
}

/// `utilization_precise` / `percent_precise` and the server's `meter` thresholds.
@Suite struct ClaudePreciseUsageTests {
    static let live = #"""
        {"five_hour":{"utilization":17.0,"utilization_precise":16.4,"resets_at":"2026-12-22T11:00:00+00:00"},
         "seven_day":{"utilization":13.0,"utilization_precise":12.6,"resets_at":"2026-12-27T20:00:00+00:00"},
         "limits":[{"kind":"session","percent":17,"percent_precise":16.4,"severity":"normal","is_active":true,"scope":null},
                   {"kind":"weekly_scoped","percent":5,"percent_precise":4.7,"severity":"normal","is_active":false,
                    "scope":{"model":{"display_name":"Fable"}}}],
         "meter":{"show_from":70.0,"warning":75.0,"critical":90.0}}
        """#

    @Test func preciseWinsOverRounded() throws {
        let s = try claude(Self.live)
        #expect(s.windows.map(\.id) == ["session", "weekly", "weekly-fable"])
        #expect(s.windows.map(\.usedPercent) == [16.4, 12.6, 4.7])
        #expect(s.windows.allSatisfy { $0.thresholds == UsageThresholds(warning: 75, critical: 90) })
    }

    @Test func roundedWhenPreciseIsMissingOrUnusable() throws {
        for precise in ["", #","utilization_precise":null"#, #","utilization_precise":"16.4""#, #","utilization_precise":-3"#,
                        #","utilization_precise":0.164"#] {
            let s = try claude(#"{"five_hour":{"utilization":17"# + precise + "}}")
            #expect(s.windows.map(\.usedPercent) == [17], "\(precise)")
            #expect(s.windows.first?.thresholds == nil)
        }
        #expect(ClaudeUsageFetcher.percent(nil, precise: 16.4) == 16.4)
        #expect(ClaudeUsageFetcher.percent(nil, precise: nil) == nil)
    }

    @Test func meterOnTheWindowOrItsLimitEntryWins() throws {
        let s = try claude(#"""
            {"five_hour":{"utilization":10,"meter":{"warning":60,"critical":70}},"seven_day":{"utilization":10},
             "limits":[{"kind":"weekly_all","percent":10,"meter":{"warning":65,"critical":85}}],"meter":{"warning":75,"critical":90}}
            """#)
        #expect(s.windows.map(\.thresholds) == [UsageThresholds(warning: 60, critical: 70), UsageThresholds(warning: 65, critical: 85)])
    }

    @Test func oddMeterFallsBackToOurThresholds() throws {
        for meter in [#""oops""#, "null", #"{"warning":90}"#, #"{"warning":90,"critical":75}"#, #"{"warning":0,"critical":0}"#] {
            let s = try claude(#"{"five_hour":{"utilization":17},"meter":"# + meter + "}")
            #expect(s.windows.first?.usedPercent == 17, "\(meter)")
            #expect(s.windows.first?.thresholds == nil, "\(meter)")
        }
    }

    @Test func thresholdsSurviveSyncAndOlderPayloadsDecode() throws {
        let s = try claude(Self.live)
        #expect(try roundTrip(s) == s)
        let old = #"{"id":"w1","kind":"session","title":"Session","usedPercent":50,"prominent":true}"#
        #expect(try JSONDecoder().decode(UsageWindow.self, from: Data(old.utf8)).thresholds == nil)
        let odd = #"{"id":"w1","kind":"session","title":"Session","usedPercent":50,"prominent":true,"thresholds":"later"}"#
        #expect(try JSONDecoder().decode(UsageWindow.self, from: Data(odd.utf8)).usedPercent == 50)
    }

    @Test func levelsFollowTheThresholds() {
        let meter = UsageThresholds(warning: 75, critical: 90)
        #expect(UsageLevel(74.9, thresholds: meter) == .ok)
        #expect(UsageLevel(75, thresholds: meter) == .warning)
        #expect(UsageLevel(90, thresholds: meter) == .critical)
        #expect(UsageLevel(60) == .warning && UsageLevel(80) == .critical)
        #expect(UsageForecast.Risk(usedPercent: 60, forecast: nil, thresholds: meter) == .safe)
        #expect(UsageForecast.Risk(usedPercent: 60, forecast: nil) == .watch)
    }

    /// Watch from the provider's warning threshold, in red from its critical one; without thresholds as before.
    @Test func cardWarnsAtTheThresholds() {
        let now = AssessmentTestKit.now
        func card(_ used: Double, _ thresholds: UsageThresholds?) -> LimitPresentation {
            let window = UsageWindow(id: "weekly", kind: .weekly, title: "Weekly", usedPercent: used, resetsAt: now.addingTimeInterval(86_400),
                                     windowSeconds: 604_800, thresholds: thresholds)
            let frame = AssessmentEngine.legacy([AssessmentTestKit.input(window, at: now)], deviceID: "mac") { _, _ in nil }
            return LimitPresentation(DisplayFrame.Entry(frame.limits[0], at: now), now: now, locale: locale)
        }
        let meter = UsageThresholds(warning: 75, critical: 90)
        #expect(card(74, meter).tone == .neutral)
        #expect(card(76, meter).state == .watch)
        #expect(card(76, meter).tone == .watch)
        #expect(card(76, meter).warning == "Nearing limit")
        #expect(card(91, meter).state == .watch)
        #expect(card(91, meter).tone == .danger)
        #expect(card(91, meter).warning == "Almost full")
        #expect(card(76, nil).tone == .neutral)
        #expect(card(91, nil).tone == .watch)
    }

    /// A prediction says more than the bare headroom between the provider's threshold and 90%.
    @Test func predictionOutranksEarlyHeadroom() {
        let now = AssessmentTestKit.now
        let reading = LimitReading(used: 80, measuredAt: now, start: nil, reset: now.addingTimeInterval(86_400), staleAt: .distantFuture,
                                   thresholds: UsageThresholds(warning: 75, critical: 90))
        let close = AssessmentTestKit.evidence(crossing: nil, projected: 98.5)
        #expect(RiskPolicy.decide(reading, evidence: close, previous: nil).cause == .closeAtReset)
        #expect(RiskPolicy.decide(reading, evidence: nil, previous: nil).cause == .headroom)
    }
}

/// Boost multipliers and promotions. The API sends null for every promotion key today, so these shapes are guesses the
/// decoder must survive, not contracts.
@Suite struct ClaudePromotionTests {
    static let calendar = AssessmentFixtures.calendar

    @Test func boostFromTheWindowOrItsLimitEntry() throws {
        let s = try claude(#"""
            {"five_hour":{"utilization":10,"boost_multiplier":2},"seven_day":{"utilization":10},
             "limits":[{"kind":"weekly_all","percent":10,"multiplier":1.5},
                       {"kind":"weekly_scoped","percent":5,"multiplier":1,"scope":{"model":{"display_name":"Fable"}}}]}
            """#)
        #expect(s.windows.map(\.boostMultiplier) == [2, 1.5, nil])
        #expect(try roundTrip(s) == s)
    }

    @Test func oddBoostKeepsTheReading() throws {
        for value in ["null", #""2x""#, "0", "-2", "1", "{}"] {
            let s = try claude(#"{"five_hour":{"utilization":10,"multiplier":"# + value + "}}")
            #expect(s.windows.map(\.usedPercent) == [10], "\(value)")
            #expect(s.windows.first?.boostMultiplier == nil, "\(value)")
        }
    }

    @Test func boostLabels() {
        #expect(UsageBoost.label(2, locale: locale) == "2x")
        #expect(UsageBoost.label(1.5, locale: locale) == "1.5x")
        for none in [nil, 1, 1.001, 0.5, -2, 1_000, .infinity, .nan] as [Double?] { #expect(UsageBoost.label(none, locale: locale) == nil) }
    }

    @Test func promotionObjectsAndLists() throws {
        let s = try claude(#"""
            {"five_hour":{"utilization":10},
             "holiday_usage":{"multiplier":2,"ends_at":"2026-12-31T12:00:00+00:00"},
             "promotions":[{"id":"p1","title":"Launch week","description":"On all models"},7,{"title":"Over","is_active":false}]}
            """#)
        #expect(s.promotions == [UsagePromotion(id: "p1", title: "Launch week", detail: "On all models"),
                                 UsagePromotion(id: "holiday_usage-0", title: "Holiday usage", multiplier: 2, endsAt: date("2026-12-31T12:00:00Z"))])
        #expect(try roundTrip(s) == s)
    }

    /// Null today; tomorrow perhaps a plain window or something else: logged by name, never shown, never in the way.
    @Test func unknownShapesAreOnlyNoticed() throws {
        let json = #"""
            {"five_hour":{"utilization":10},"omelette_promotional":{"utilization":0,"resets_at":null},"promo_credits":"soon",
             "tangelo":null,"amber_gauge":3}
            """#
        #expect(try claude(json).promotions == nil)
        #expect(try claude(json).windows.map(\.usedPercent) == [10])
        let r = try JSONDecoder().decode(ClaudeUsageResponse.self, from: Data(json.utf8))
        #expect(r.liveWatchedKeys == ["promo_credits", "omelette_promotional", "amber_gauge"])
    }

    @Test func promotionBlock() {
        var s = UsageSnapshot(provider: .claude, account: nil, plan: nil, windows: [], deviceName: "Mac")
        let now = date("2026-12-22T09:00:00Z")
        #expect(s.detailBlocks(now: now, calendar: Self.calendar, locale: locale).isEmpty)
        s.promotions = [UsagePromotion(id: "a", title: "Holiday usage", detail: "On all models", multiplier: 2, endsAt: date("2026-12-31T12:00:00Z")),
                        UsagePromotion(id: "b", title: "Over", endsAt: date("2026-12-22T09:00:00Z"))]
        #expect(s.detailBlocks(now: now, calendar: Self.calendar, locale: locale) == [
            DetailBlock(title: "Usage we're covering for you",
                        rows: [DetailBlock.Row(title: "Holiday usage", value: "Ends 31 Dec", note: "2x as far · On all models")])])
        // Only the open Mac detail draws it; the glance card stays as it was.
        func blocks(expanded: Bool) -> [DetailBlock] {
            PanelCard.content(s, inline: true, expanded: expanded, now: now, calendar: Self.calendar, locale: locale).blocks
        }
        #expect(blocks(expanded: true).count == 1)
        #expect(blocks(expanded: false).isEmpty)
    }

    @Test func badgeTextAndVoiceOver() {
        let now = AssessmentTestKit.now
        func card(_ boost: Double?, at later: TimeInterval = 0) -> LimitPresentation {
            let window = UsageWindow(id: "weekly", kind: .weekly, title: "Weekly", usedPercent: 20, resetsAt: now.addingTimeInterval(86_400),
                                     windowSeconds: 604_800, boostMultiplier: boost)
            let frame = AssessmentEngine.legacy([AssessmentTestKit.input(window, at: now)], deviceID: "mac") { _, _ in nil }
            let at = now.addingTimeInterval(later)
            return LimitPresentation(DisplayFrame.Entry(frame.limits[0], at: at), now: at, locale: locale)
        }
        #expect(card(2).boost == "2x")
        #expect(card(2).accessibilityLabel.hasPrefix("Claude Code, Weekly. 2x usage. 20 percent used."))
        #expect(card(2).glance(isMain: false).accessibilityLabel.contains("2x usage"))
        #expect(card(nil).boost == nil)
        // A dated reading does not promise a boost that may be over.
        #expect(card(2, at: 1_000).boost == nil)
    }

    @Test func olderAndNewerPayloadsDecode() throws {
        let old = #"{"provider":"claude","windows":[],"credits":[]}"#
        #expect(try JSONDecoder().decode(UsageSnapshot.self, from: Data(old.utf8)).promotions == nil)
        let odd = #"{"provider":"claude","windows":[{"id":"w","kind":"session","title":"S","usedPercent":5,"prominent":true,"boostMultiplier":"2x"}],"promotions":"later"}"#
        let s = try JSONDecoder().decode(UsageSnapshot.self, from: Data(odd.utf8))
        #expect(s.windows.map(\.usedPercent) == [5])
        #expect(s.promotions == nil)
    }
}

/// `seven_day_breakdown`: what the week's usage went to.
@Suite struct ClaudeBreakdownTests {
    static let live = #"""
        {"seven_day":{"utilization":13,"resets_at":"2026-12-27T20:00:00+00:00"},
         "seven_day_breakdown":{"as_of":"2026-12-22T09:07:31.737750+00:00","window_started_at":"2026-12-20T20:00:00+00:00","rows":[
            {"key":"claude_code","display_name":"Claude Code","percent":99,"percent_of_limit":13},
            {"key":"chat","display_name":"Chats","percent":1,"percent_of_limit":0},
            {"key":"cowork","display_name":"Cowork","percent":0,"percent_of_limit":0},
            {"key":"other","display_name":"Other","percent":0,"percent_of_limit":0}]}}
        """#

    static func blocks(_ s: UsageSnapshot, at iso: String = "2026-12-22T09:10:00Z") -> [DetailBlock] {
        s.detailBlocks(now: date(iso), calendar: AssessmentFixtures.calendar, locale: locale)
    }

    @Test func liveShape() throws {
        let s = try claude(Self.live)
        let breakdown = try #require(s.weeklyBreakdown)
        #expect(breakdown.rows.map(\.id) == ["claude_code", "chat", "cowork", "other"])
        #expect(breakdown.rows.first == UsageBreakdown.Row(id: "claude_code", title: "Claude Code", percent: 99, percentOfLimit: 13))
        #expect(breakdown.windowStartedAt == date("2026-12-20T20:00:00Z"))
        #expect(breakdown.asOf != nil)
        // Zero rows are noise.
        #expect(Self.blocks(s) == [DetailBlock(title: "This week's usage", rows: [DetailBlock.Row(title: "Claude Code", value: "99% · 13% of limit"),
                                                                                  DetailBlock.Row(title: "Chats", value: "1%")])])
        // The next week starts without it, even before a new reading.
        #expect(Self.blocks(s, at: "2026-12-27T20:00:00Z").isEmpty)
    }

    @Test func nothingUsedShowsNothing() throws {
        let s = try claude(#"{"seven_day":{"utilization":0},"seven_day_breakdown":{"rows":[{"key":"chat","percent":0}]}}"#)
        #expect(s.weeklyBreakdown?.rows.map(\.title) == ["Chat"])
        #expect(Self.blocks(s).isEmpty)
    }

    @Test func oddShapesKeepTheRest() throws {
        for value in ["null", #""oops""#, "{}", #"{"rows":null}"#, #"{"rows":[1,{"key":"chat"}]}"#] {
            let s = try claude(#"{"seven_day":{"utilization":13},"seven_day_breakdown":"# + value + "}")
            #expect(s.weeklyBreakdown == nil, "\(value)")
            #expect(s.windows.map(\.usedPercent) == [13], "\(value)")
        }
        let partial = try claude(#"{"seven_day":{"utilization":13},"seven_day_breakdown":{"rows":[1,{"key":"chat","percent":4}]}}"#)
        #expect(partial.weeklyBreakdown?.rows.map(\.id) == ["chat"])
    }
}

/// `cedar_ember` grants in the open detail, beside the unchanged count.
@Suite struct ClaudeResetGrantTests {
    static func json(cooldown: String = "null", grant: String = #""usable_now":true,"unavailable_reason":null"#) -> String {
        #"{"five_hour":{"utilization":17},"cedar_ember":{"eligible":true,"at_limit":false,"next_grant_id":"full-reset-2612","cooldown_until":"#
            + cooldown + #","grants":[{"id":"full-reset-2612","label":"One full limit reset (December 2026)","resets_total":1,"resets_left":1,"#
            + #""starts_at":"2026-12-01T08:00:00+00:00","ends_at":"2026-12-25T07:59:00+00:00","clears":["five_hour","seven_day"],"#
            + grant + #","gives_back_weekly":false},{"id":"spent","label":"Spent","resets_total":1,"resets_left":0}]}}"#
    }

    static let now = date("2026-12-22T09:00:00Z")

    static func rows(_ s: UsageSnapshot, at time: Date = ClaudeResetGrantTests.now) -> [DetailBlock.Row] {
        s.detailBlocks(now: time, calendar: AssessmentFixtures.calendar, locale: locale).flatMap(\.rows)
    }

    @Test func liveShape() throws {
        let s = try claude(Self.json())
        #expect(s.resetCreditsAvailable == 1)
        #expect(s.resetCreditExpiries == [date("2026-12-25T07:59:00Z")])
        #expect(s.resetCooldownUntil == nil)
        #expect(s.resetGrants == [ResetGrant(id: "full-reset-2612", title: "One full limit reset (December 2026)", resetsLeft: 1,
                                             startsAt: date("2026-12-01T08:00:00Z"), expiresAt: date("2026-12-25T07:59:00Z"),
                                             clears: ["five_hour", "seven_day"], usableNow: true)])
        #expect(Self.rows(s) == [DetailBlock.Row(title: "One full limit reset (December 2026)", value: "Session & Weekly",
                                                 note: "Ready to use · Expires 25 Dec")])
        #expect(Self.rows(s, at: date("2026-12-25T07:59:00Z")).isEmpty)
        #expect(try roundTrip(s) == s)
    }

    @Test func cooldownAndReasons() throws {
        let cooling = try claude(Self.json(cooldown: #""2026-12-22T12:05:00+00:00""#))
        #expect(cooling.resetCooldownUntil == date("2026-12-22T12:05:00Z"))
        #expect(Self.rows(cooling).first?.note == "Available in 3h 5m · Expires 25 Dec")
        let refused = try claude(Self.json(grant: #""usable_now":false,"unavailable_reason":"not_at_limit""#))
        #expect(Self.rows(refused).first?.note == "Not usable now · not at limit · Expires 25 Dec")
        #expect(ResetGrant(id: "g", title: "G", resetsLeft: 1).availability(now: Self.now, cooldownUntil: nil) == nil)
    }

    @Test func scopes() {
        func scope(_ clears: [String]?) -> String? { ResetGrant(id: "g", title: "G", resetsLeft: 1, clears: clears).scopeLabel }
        #expect(scope(["five_hour"]) == "Session")
        #expect(scope(["seven_day", "seven_day_overage_included"]) == "Weekly")
        #expect(scope(["lunar"]) == nil)
        #expect(scope(nil) == nil)
    }

    /// The count line stays as it was; with grants listed below, the open card does not repeat their expiry.
    @Test func countLineStaysClean() throws {
        let s = try claude(Self.json())
        func resets(expanded: Bool) -> String? {
            PanelCard.content(s, inline: true, expanded: expanded, now: Self.now, calendar: AssessmentFixtures.calendar, locale: locale).resets
        }
        #expect(resets(expanded: false) == "1 limit reset available")
        #expect(resets(expanded: true) == "1 limit reset available")
    }

    @Test func oddDescriptionsKeepTheCount() throws {
        let s = try claude(#"{"five_hour":{"utilization":6},"cedar_ember":{"eligible":true,"cooldown_until":5,"grants":[{"id":7,"label":{},"resets_left":2,"clears":"all","usable_now":"yes"}]}}"#)
        #expect(s.resetCreditsAvailable == 2)
        #expect(s.resetGrants == [ResetGrant(id: "grant-0", title: "Limit reset", resetsLeft: 2)])
        #expect(Self.rows(s) == [DetailBlock.Row(title: "Limit reset", note: "2 left")])
    }

    @Test func olderPayloadsDecode() throws {
        let old = #"{"provider":"claude","windows":[],"credits":[],"resetCreditsAvailable":1}"#
        let s = try JSONDecoder().decode(UsageSnapshot.self, from: Data(old.utf8))
        #expect(s.resetCreditsAvailable == 1)
        #expect(s.resetGrants == nil && s.resetCooldownUntil == nil && s.weeklyBreakdown == nil)
    }
}
