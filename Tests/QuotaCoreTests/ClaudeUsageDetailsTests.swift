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
