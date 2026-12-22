import Foundation
import Testing
@testable import QuotaCore

/// "Now: 3h 13m of 5h" beside the even-pace tick (`UsagePace.elapsedLabel`).
@Suite struct ElapsedLabelTests {
    static let start = AssessmentFixtures.date(2026, 12, 20, 20, 0)

    static func label(hours: Double, after seconds: TimeInterval) -> String? {
        UsagePace.elapsedLabel(start: start, reset: start.addingTimeInterval(hours * 3_600), now: start.addingTimeInterval(seconds))
    }

    @Test func shortWindowsCountHoursAndMinutes() {
        #expect(Self.label(hours: 5, after: 3 * 3_600 + 13 * 60 + 59) == "Now: 3h 13m of 5h")
        #expect(Self.label(hours: 5, after: 0) == "Now: 0m of 5h")
        #expect(Self.label(hours: 5, after: 3_600) == "Now: 1h of 5h")
        #expect(Self.label(hours: 0.5, after: 12 * 60) == "Now: 12m of 30m")
        #expect(Self.label(hours: 24, after: 5 * 3_600) == "Now: 5h of 24h")
    }

    @Test func longWindowsCountDays() {
        let day = 86_400.0
        #expect(Self.label(hours: 168, after: 0) == "Now: day 1 of 7")
        #expect(Self.label(hours: 168, after: day - 1) == "Now: day 1 of 7")
        #expect(Self.label(hours: 168, after: day) == "Now: day 2 of 7")
        #expect(Self.label(hours: 168, after: 7 * day - 1) == "Now: day 7 of 7")
        // A month an hour longer than 30 days (a clock change) never reads "day 31 of 30".
        #expect(Self.label(hours: 721, after: 30 * day + 60) == "Now: day 30 of 30")
    }

    @Test func nothingOutsideOrWithoutAWindow() {
        #expect(Self.label(hours: 5, after: -1) == nil)
        #expect(Self.label(hours: 5, after: 5 * 3_600) == nil)
        #expect(Self.label(hours: 0, after: 0) == nil)
        #expect(UsagePace.elapsedLabel(start: nil, reset: Self.start, now: Self.start) == nil)
        #expect(UsagePace.elapsedLabel(start: Self.start, reset: nil, now: Self.start) == nil)
    }

    /// Any provider's window of known length has it, following the clock rather than the measurement; a dated reading not.
    @Test func cardFollowsTheClock() {
        let now = AssessmentTestKit.now
        let window = UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 20, resetsAt: now.addingTimeInterval(4 * 3_600),
                                 windowSeconds: 18_000)
        let frame = AssessmentEngine.legacy([AssessmentTestKit.input(window, at: now, provider: .codex, name: "Codex")],
                                            deviceID: "mac") { _, _ in nil }
        func elapsed(_ seconds: TimeInterval) -> String? {
            let at = now.addingTimeInterval(seconds)
            return LimitPresentation(DisplayFrame.Entry(frame.limits[0], at: at), now: at).elapsed
        }
        #expect(elapsed(0) == "Now: 1h of 5h")
        #expect(elapsed(600) == "Now: 1h 10m of 5h")
        #expect(elapsed(1_000) == nil)      // stale after 15 min
    }
}
