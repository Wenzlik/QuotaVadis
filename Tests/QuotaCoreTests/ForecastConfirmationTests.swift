import Foundation
import Testing
@testable import QuotaCore

/// The one extra read that lets a forecast be confirmed at a slow cadence (`RiskPolicy.nextConfirmation`).
@Suite struct ForecastConfirmationTests {
    private typealias K = AssessmentTestKit
    private let t = AssessmentFixtures.date(2026, 12, 13, 1, 0)

    private func at(_ offset: TimeInterval) -> Date { t.addingTimeInterval(offset) }

    /// A read `offset` seconds after the first, of a 5-hour window that resets three hours after it.
    private func read(_ offset: TimeInterval, used: Double = 80, evidence: Evidence?, failed: Bool = false,
                      after previous: RiskDecision? = nil) -> RiskDecision {
        let reset = at(10_800)
        let reading = LimitReading(used: used, measuredAt: at(offset), start: reset.addingTimeInterval(-18_000), reset: reset,
                                   staleAt: at(offset + 4_000), failed: failed)
        return RiskPolicy.decide(reading, evidence: evidence, previous: previous?.state)
    }

    /// Fills 20 minutes after `offset`; a blended estimate holds for 15.
    private func candidate(_ offset: TimeInterval, validFor: TimeInterval = 900) -> Evidence {
        K.evidence(crossing: at(offset + 1_200), validUntil: at(offset + validFor))
    }

    private func next(_ decisions: RiskDecision..., now offset: TimeInterval) -> TimeInterval? {
        let limits = decisions.enumerated().map { index, decision -> LimitAssessment in
            var limit = K.entry("limit\(index)", used: 80, severity: nil)
            limit.decision = decision
            return limit
        }
        let due = RiskPolicy.nextConfirmation(in: AssessmentFrame(limits: limits, states: [:]), now: at(offset))
        return due.map { $0.timeIntervalSince(t) }
    }

    @Test func firstCandidateSchedulesOneReadAt330Seconds() {
        let first = read(0, evidence: candidate(0))
        #expect(first.cause == .checking)
        #expect(next(first, now: 0) == 330)
        // Several limits share the earliest.
        let later = read(100, evidence: candidate(100))
        #expect(next(later, first, now: 100) == 330)
    }

    @Test func earlierReadDoesNotPostponeIt() {
        let first = read(0, evidence: candidate(0))
        let second = read(120, evidence: candidate(120), after: first)
        #expect(second.cause == .checking)
        #expect(next(second, now: 120) == 330)
    }

    @Test(arguments: [900.0, 1_800.0]) func confirmedAtSlowCadence(cadence: TimeInterval) throws {
        let first = read(0, evidence: candidate(0))
        let due = try #require(next(first, now: 0))
        #expect(due < cadence)
        let confirmed = read(due, evidence: candidate(due), after: first)
        #expect(confirmed.severity == .likely)
        #expect(next(confirmed, now: due) == nil)
    }

    /// Without it: the run expires before the next regular read, so every read is a first candidate.
    @Test(arguments: [900.0, 1_800.0]) func withoutTheReadSlowCadenceNeverConfirms(cadence: TimeInterval) {
        var last = read(0, evidence: candidate(0))
        for step in 1...4 {
            let offset = Double(step) * cadence
            last = read(offset, evidence: candidate(offset), after: last)
            #expect(last.severity == .watch && last.cause == .checking)
        }
    }

    @Test func passedDueTimeIsNotRescheduled() {
        let first = read(0, evidence: candidate(0))
        #expect(next(first, now: 330) == nil)
        #expect(next(first, now: 400) == nil)
    }

    /// A refresh that began before the due time and ended after it cancelled the timer: judged by its start, the read is
    /// still owed.
    @Test func refreshStraddlingTheDueTimeStillOwesTheRead() {
        let first = read(0, evidence: candidate(0))
        let second = read(296, evidence: candidate(296), after: first)
        #expect(second.cause == .checking)
        #expect(next(second, now: 295) == 330)
    }

    @Test func nonCandidateFailureAndReachedCancel() {
        let first = read(0, evidence: candidate(0))
        let fits = read(120, evidence: K.evidence(crossing: nil, projected: 80), after: first)
        let failed = read(120, evidence: nil, failed: true, after: first)
        let reached = read(120, used: 100, evidence: nil, after: first)
        #expect(next(fits, failed, reached, now: 120) == nil)
    }

    @Test func newRunAfterGapSchedulesAgain() {
        let first = read(0, evidence: candidate(0))
        let woken = read(2_400, evidence: candidate(2_400), after: first)
        #expect(next(woken, now: 2_400) == 2_730)
    }

    @Test func estimateExpiringBeforeTheReadIsNotScheduled() {
        #expect(next(read(0, evidence: candidate(0, validFor: 380)), now: 0) == nil)
        #expect(next(read(0, evidence: candidate(0, validFor: 390)), now: 0) == 330)
    }
}
