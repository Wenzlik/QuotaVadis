import Foundation
import Testing
@testable import QuotaCore

@Test func codexModelLimitRemainsSignificantWhenCollapsed() throws {
    let json = #"{"rate_limit":{"primary_window":{"used_percent":10,"reset_at":1788806972}},"additional_rate_limits":[{"limit_name":"Spark","rate_limit":{"primary_window":{"used_percent":100,"reset_at":1788806972}}}]}"#
    let response = try JSONDecoder().decode(CodexUsageResponse.self, from: Data(json.utf8))
    var snapshot = CodexUsageFetcher.snapshot(from: response, account: nil, fallbackPlan: nil)
    // Measured before the reset: a window past it raises nothing (E3-fix3 #1), so the test keeps its own clock.
    snapshot.fetchedAt = Date(timeIntervalSince1970: 1_788_800_000)
    #expect(snapshot.worstWindow?.usedPercent == 100)
    #expect(snapshot.worstWindow?.title == "Spark session")
    #expect(snapshot.compactWindows.first?.id == snapshot.worstWindow?.id)
    #expect(snapshot.overviewWindows.count == 2)
    #expect(snapshot.windows.last?.prominent == false)
    // No limit_window_seconds: same 5h fallback as `kind`, so the .model window still gets a pace marker.
    let spark = try #require(snapshot.windows.last)
    #expect(spark.windowSeconds == 18_000)
    #expect(spark.windowLength() == 18_000)
    var alerts = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
    let due = alerts.evaluate(snapshots: [snapshot], now: snapshot.fetchedAt)
    #expect(due.count == 1)
    #expect(due.first?.title.contains("Spark") == true)
    #expect(due.first?.body.contains("this model limit only") == true)
}

@Test func emptySchemasRejectedButCreditsOnlyAndUnlimitedAccepted() throws {
    for json in ["{}", #"{"rate_limit":{"primary_window":{"unexpected":true}}}"#] {
        let r = try JSONDecoder().decode(CodexUsageResponse.self, from: Data(json.utf8))
        #expect(throws: ProviderError.self) { try CodexUsageFetcher.snapshot(from: r, account: nil, fallbackPlan: nil).validated() }
    }
    let claude = try JSONDecoder().decode(ClaudeUsageResponse.self, from: Data("{}".utf8))
    #expect(throws: ProviderError.self) { try ClaudeUsageFetcher.snapshot(from: claude, plan: nil).validated() }
    for json in [#"{"credits":{"has_credits":true,"balance":10}}"#, #"{"credits":{"unlimited":true}}"#] {
        let r = try JSONDecoder().decode(CodexUsageResponse.self, from: Data(json.utf8))
        _ = try CodexUsageFetcher.snapshot(from: r, account: nil, fallbackPlan: nil).validated(allowUnlimited: r.credits?.unlimited == true)
    }
}

// MARK: - A2 · classification is optional semantics: what is shown and alerted stays as it was

private func cursorFixture() throws -> CursorUsageSummary {
    let url = try #require(Bundle.module.url(forResource: "cursor_usage", withExtension: "json", subdirectory: "Fixtures"))
    return try JSONDecoder().decode(CursorUsageSummary.self, from: Data(contentsOf: url))
}

@Test func failedBotLeavesPlanLayoutAndAlertsAsTheyWere() throws {
    let r = try cursorFixture()
    let failed = CursorUsageFetcher.snapshot(from: r, bot: nil, account: nil)
    let none = CursorUsageFetcher.snapshot(from: r, bot: CursorBotUsage(nextResetTimestampUtc: nil, usagePercent: 0, hasNonZeroIncludedLimit: false), account: nil)
    // Same windows, credits and layout whether the bot read failed or the account has no bot; only the
    // availability note differs.
    #expect(failed.windows == none.windows)
    #expect(failed.credits == none.credits)
    #expect(failed.overviewLayout().main?.id == "plan")
    #expect(failed.overviewWindows.map(\.id) == none.overviewWindows.map(\.id))
    #expect(failed.sourceAvailability != none.sourceAvailability)
    var a = QuotaAlertEngine(warnAtPercent: 60, notifyOnReset: true)
    var b = QuotaAlertEngine(warnAtPercent: 60, notifyOnReset: true)
    let failedAlerts = a.evaluate(snapshots: [failed]).map(\.id)
    let noneAlerts = b.evaluate(snapshots: [none]).map(\.id)
    #expect(failedAlerts == noneAlerts)
    // A saved Grok Bot pick survives the failed read (the picker shows Default, the stored value stays).
    #expect(failed.reportedWindowID("grok-bot") == nil)
}

/// Phase D3 gates growth alerts on `.cappedBudget`/`.paidMeter` (Docs/redesign-astra-6.3.md §3.6): growth of Cursor's
/// included dollars no longer raises the paid extra-usage alert.
@Test func includedMirrorNeverEntersGrowthAlerts() throws {
    let r = try cursorFixture()
    let fixture = CursorUsageFetcher.snapshot(from: r, bot: nil, account: nil)
    #expect(fixture.credits[0].role == .includedMirror)
    // A later measurement (a repeated fetchedAt is skipped) where the line grew by $1, with the line in `role`.
    func growthAlerts(_ role: LimitRole) -> [QuotaAlert] {
        var before = fixture
        before.credits[0].role = role
        var after = before
        after.fetchedAt = before.fetchedAt.addingTimeInterval(300)
        after.credits[0].used += 1
        var engine = QuotaAlertEngine(warnAtPercent: 90, notifyOnReset: false)
        _ = engine.evaluate(snapshots: [before], now: before.fetchedAt)
        return engine.evaluate(snapshots: [after], now: after.fetchedAt)
            .filter { $0.kind == .extraUsageUnexpected || $0.kind == .extraUsageAtLimit }
    }
    #expect(growthAlerts(.includedMirror).isEmpty)
    // The same growth on paid spend alerts: the role gate, not the setup, keeps the mirror out.
    #expect(growthAlerts(.paidMeter).count == 1)
}

@Test func unlimitedAndBalanceOnlyCodexStillValidate() throws {
    let unlimited = try JSONDecoder().decode(CodexUsageResponse.self, from: Data(#"{"credits":{"unlimited":true}}"#.utf8))
    let u = try CodexUsageFetcher.snapshot(from: unlimited, account: nil, fallbackPlan: nil).validated(allowUnlimited: true)
    #expect(u.windows.isEmpty && u.credits.isEmpty)
    #expect(u.sourceAvailability == ["balance": .unlimited])
    let balance = try JSONDecoder().decode(CodexUsageResponse.self, from: Data(#"{"credits":{"has_credits":true,"balance":10}}"#.utf8))
    let b = try CodexUsageFetcher.snapshot(from: balance, account: nil, fallbackPlan: nil).validated()
    #expect(b.credits.map(\.role) == [.balance])
    #expect(b.credits.first?.usedPercent == nil)        // a balance has no ratio: "10 credits left" (§4.7)
}

/// Characterization: an Antigravity answer without usable buckets maps to an empty snapshot that `validated()` would
/// reject, but the fetcher does not validate yet, so it is shown as an empty success. Left for a later phase.
@Test func antigravityWithoutBucketsIsNotValidatedYet() throws {
    let cases: [(String, [String: SourceAvailability]?)] = [
        (#"{"response":{"groups":[]}}"#, nil),
        // A bucket without id and reading is recorded as unavailable under the id it would have with a reading.
        (#"{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"window":"weekly"}]}]}}"#, ["Gemini models·weekly·0": .unavailable]),
    ]
    for (json, availability) in cases {
        let s = AntigravityUsageFetcher.snapshot(summary: try JSONDecoder().decode(AntigravityQuotaSummary.self, from: Data(json.utf8)), status: nil)
        #expect(s.windows.isEmpty)
        #expect(s.sourceAvailability == availability)
        #expect(throws: ProviderError.self) { try s.validated() }
    }
}
