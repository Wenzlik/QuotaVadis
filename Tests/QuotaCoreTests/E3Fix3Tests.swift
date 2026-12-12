import Foundation
import Testing
@testable import QuotaCore

/// E3-fix3: the confirming review's findings, one test each.
struct E3Fix3Tests {
    private let t0 = AssessmentFixtures.date(2026, 12, 13, 0, 0)
    private func at(_ offset: TimeInterval) -> Date { t0.addingTimeInterval(offset) }

    private func snap(_ used: Double, at offset: TimeInterval, reset: TimeInterval = 6 * 3_600, credits: [UsageCredits] = [],
                      account: String = "a", organization: String? = nil, instanceID: String = "claude") -> UsageSnapshot {
        UsageSnapshot(provider: .claude, instanceID: instanceID, account: account, organization: organization, plan: nil,
                      windows: [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: used,
                                            resetsAt: at(reset))],
                      credits: credits, fetchedAt: at(offset))
    }

    // #1: a fresh reading of a window already past its reset raises nothing measured, and is not "exhausted".
    @Test func windowPastItsResetRaisesNoMeasuredEvent() {
        var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
        let extra = { (used: Double) in [UsageCredits(id: "extra", title: "Extra usage", used: used, limit: 20, role: .cappedBudget)] }
        _ = engine.evaluate(snapshots: [snap(10, at: 0, credits: extra(1))], now: at(0))
        // Read after the reset, still reporting the old cycle at 100%.
        let late = engine.evaluate(snapshots: [snap(100, at: 7 * 3_600, credits: extra(3))], now: at(7 * 3_600))
        #expect(!late.contains { $0.kind == .threshold })
        #expect(!late.contains { $0.kind == .extraUsageAtLimit })
        #expect(!engine.warned.contains("claude/session"))
    }

    // #2: a Mac a day ahead neither enters the phone's history nor blocks its correct readings after the fix.
    @Test func phoneHistoryIgnoresAMacClockAhead() {
        var history = UsageHistory()
        let key = UsageHistory.instanceID(deviceID: "A", instanceID: "claude")
        func payload(_ s: UsageSnapshot) -> DevicePayload { DevicePayload(deviceID: "A", deviceName: "A", snapshots: [s], costs: []) }
        history.record(payloads: [payload(snap(40, at: 86_400, reset: 3_600))], now: at(0))
        #expect(history.samples(instanceID: key, windowID: "session").isEmpty)
        history.record(payloads: [payload(snap(10, at: 60, reset: 3_600))], now: at(60))
        #expect(history.samples(instanceID: key, windowID: "session").map(\.percent) == [10])

        // A future point an earlier build kept is dropped once a correct reading arrives.
        var old = UsageHistory()
        old.recordMeasurement(UsageHistory.scoped(snap(40, at: 86_400, reset: 3_600), in: payload(snap(40, at: 86_400, reset: 3_600))))
        old.record(payloads: [payload(snap(12, at: 120, reset: 3_600))], now: at(120))
        #expect(old.samples(instanceID: key, windowID: "session").map(\.percent) == [12])
    }
}
