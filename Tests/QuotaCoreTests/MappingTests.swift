import Foundation
import Testing
@testable import QuotaCore

private func fixture(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
    return try Data(contentsOf: url)
}

@Test func claudeMapping() throws {
    let r = try JSONDecoder().decode(ClaudeUsageResponse.self, from: fixture("claude_usage"))
    let s = ClaudeUsageFetcher.snapshot(from: r, plan: "max")
    #expect(s.plan == "Max")
    #expect(s.windows.map(\.id) == ["session", "weekly", "weekly-sonnet", "weekly-fable"])
    #expect(s.primaryWindow?.usedPercent == 42.5)
    #expect(s.secondaryWindow?.usedPercent == 61)
    #expect(s.primaryWindow?.resetsAt != nil)
    #expect(s.worstWindow?.id == "weekly")
    // Over its cap (15.65 of 5) it is still a capped budget; the newer "spend" shape states its minor unit (exponent 2).
    #expect(s.credits == [UsageCredits(id: "extra", title: "Extra usage", used: 15.65, limit: 5, currency: "USD", role: .cappedBudget,
                                       minorUnit: 0.01)])
}

@Test func claudeUsageLimitResets() throws {
    // Live `?cedar_ember=1` payload (Claude Code surface): one launch grant with one reset left.
    let r = try JSONDecoder().decode(ClaudeUsageResponse.self, from: fixture("claude_usage_resets"))
    let s = ClaudeUsageFetcher.snapshot(from: r, plan: "team")
    #expect(s.resetCreditsAvailable == 1)
    #expect(s.resetCreditExpiries == [try #require(ISO8601DateFormatter.parseAny("2026-10-22T16:00:00+00:00"))])
    #expect(s.windows.map(\.id).prefix(2) == ["session", "weekly"])
    #expect(s.credits.first?.used == 15.65)
}

@Test func claudeUsageLimitResetsHiddenWhenIneligible() throws {
    let ineligible = #"{"five_hour":{"utilization":6},"cedar_ember":{"eligible":false,"ineligible_reason":"surface","grants":[]}}"#
    let s = ClaudeUsageFetcher.snapshot(from: try JSONDecoder().decode(ClaudeUsageResponse.self, from: Data(ineligible.utf8)), plan: nil)
    #expect(s.resetCreditsAvailable == nil)
    #expect(s.resetCreditExpiries.isEmpty)
    // No block at all (plain endpoint) and a malformed block both leave the rest of the snapshot intact.
    let plain = ClaudeUsageFetcher.snapshot(from: try JSONDecoder().decode(ClaudeUsageResponse.self, from: fixture("claude_usage")), plan: "max")
    #expect(plain.resetCreditsAvailable == nil)
    let malformed = #"{"five_hour":{"utilization":6},"cedar_ember":"oops"}"#
    let m = ClaudeUsageFetcher.snapshot(from: try JSONDecoder().decode(ClaudeUsageResponse.self, from: Data(malformed.utf8)), plan: nil)
    #expect(m.resetCreditsAvailable == nil)
    #expect(m.windows.first?.usedPercent == 6)
    // Eligible but spent: show 0 so the user sees the program exists.
    let spent = #"{"five_hour":{"utilization":6},"cedar_ember":{"eligible":true,"grants":[{"id":"g","resets_total":1,"resets_left":0,"ends_at":"2026-10-22T16:00:00+00:00"}]}}"#
    let z = ClaudeUsageFetcher.snapshot(from: try JSONDecoder().decode(ClaudeUsageResponse.self, from: Data(spent.utf8)), plan: nil)
    #expect(z.resetCreditsAvailable == 0)
    #expect(z.resetCreditExpiries.isEmpty)
}

@Test func claudeUsageRequestPresentsAsClaudeCode() {
    // cedar_ember grants are gated on surface; only the usage request carries Claude Code's UA.
    let h = ClaudeUsageFetcher.usageHeaders(ClaudeCredentials(accessToken: "t", expiresAt: nil, subscriptionType: nil))
    #expect(h["User-Agent"]?.hasPrefix("claude-cli/") == true)
    #expect(h["User-Agent"]?.hasSuffix("(external, cli)") == true)
    #expect(h["Authorization"] == "Bearer t")
    #expect(h["anthropic-beta"] == "oauth-2025-04-20")
}

@Test func codexWeeklyOnlyPlan() throws {
    let json = #"{"rate_limit":{"primary_window":{"used_percent":94,"reset_at":1788806972,"limit_window_seconds":604800},"secondary_window":null}}"#
    let r = try JSONDecoder().decode(CodexUsageResponse.self, from: Data(json.utf8))
    let s = CodexUsageFetcher.snapshot(from: r, account: nil, fallbackPlan: "self_serve_business_prolite")
    #expect(s.windows.map(\.kind) == [.weekly])
    #expect(s.windows.first?.title == "Weekly")
    #expect(s.plan == "Business")
}

@Test func codexMapping() throws {
    let r = try JSONDecoder().decode(CodexUsageResponse.self, from: fixture("codex_usage"))
    let s = CodexUsageFetcher.snapshot(from: r, account: "me@example.com", fallbackPlan: nil)
    #expect(s.plan == "Plus")
    #expect(s.windows.map(\.id) == ["session", "weekly", "GPT-5.3-Codex-Spark-session"])
    #expect(s.windows.map(\.kind) == [.session, .weekly, .model])
    #expect(s.secondaryWindow?.usedPercent == 55)
    #expect(s.primaryWindow?.resetsAt == Date(timeIntervalSince1970: 1_757_100_000))
    #expect(s.resetCreditsAvailable == 3)
    #expect(s.credits.first?.limit == 1)
    #expect(s.credits.first?.used == 0)
    #expect(s.credits.allSatisfy { $0.isCredits })
}

private let en = Locale(identifier: "en_US")

@Test func codexCreditsAreNotDollars() throws {
    // Business workspace: a 2,500-credit monthly cap with 1,240 used. These are credits, not $1,240.
    let json = #"{"plan_type":"self_serve_business","spend_control":{"individual_limit":{"limit":"2500","used":"1240","reset_at":1790812800}},"credits":{"has_credits":true,"unlimited":false,"balance":"500"}}"#
    let r = try JSONDecoder().decode(CodexUsageResponse.self, from: Data(json.utf8))
    let s = CodexUsageFetcher.snapshot(from: r, account: nil, fallbackPlan: nil)
    let monthly = try #require(s.credits.first { $0.id == "monthly" })
    #expect(monthly.currency == UsageCredits.creditUnit)
    #expect(monthly.valueLabel(locale: en) == "1,240 / 2,500 credits")
    #expect(monthly.approxUSDLabel(locale: en) == "~$49.60 / ~$100")
    #expect(monthly.describe(40, locale: en) == "40 credits (~$1.60)")
    #expect(!monthly.valueLabel(locale: en).contains("$"))
    let balance = try #require(s.credits.first { $0.id == "balance" })
    #expect(balance.isCredits)
    #expect(balance.valueLabel(locale: en) == "500 credits left")      // a balance, not 0% of a cap (§4.7)
    #expect(balance.approxUSDLabel(locale: en) == "~$20")
    // Snapshots synced from an older build lack the rate: credits still render, just without the hint.
    let bare = UsageCredits(id: "monthly", title: "Monthly credits", used: 12.5, limit: nil, currency: UsageCredits.creditUnit)
    #expect(bare.valueLabel(locale: en) == "12.5 credits")
    #expect(bare.approxUSDLabel(locale: en) == nil)
    #expect(bare.describe(1, locale: en) == "1 credit")
    let decoded = try JSONDecoder().decode(UsageCredits.self, from: JSONEncoder().encode(monthly))
    #expect(decoded == monthly)
    // Live Business payload names the unit explicitly.
    let live = #"{"spend_control":{"individual_limit":{"limit":"2500","used":"10.0","unit":"credit","reset_at":1793491200}}}"#
    let l = CodexUsageFetcher.snapshot(from: try JSONDecoder().decode(CodexUsageResponse.self, from: Data(live.utf8)), account: nil, fallbackPlan: nil)
    #expect(l.credits.first?.valueLabel(locale: en) == "10 / 2,500 credits")
    // Should OpenAI ever report a currency, it is money and gets no credit conversion.
    let usd = #"{"spend_control":{"individual_limit":{"limit":"100","used":"12.5","unit":"usd"}}}"#
    let u = CodexUsageFetcher.snapshot(from: try JSONDecoder().decode(CodexUsageResponse.self, from: Data(usd.utf8)), account: nil, fallbackPlan: nil)
    #expect(u.credits.first?.valueLabel(locale: en) == "$12.50 / $100.00")
    #expect(u.credits.first?.approxUSDLabel(locale: en) == nil)
}

@Test func moneyLinesStayMoney() throws {
    let claude = ClaudeUsageFetcher.snapshot(from: try JSONDecoder().decode(ClaudeUsageResponse.self, from: fixture("claude_usage")), plan: "max")
    #expect(claude.credits.first?.valueLabel(locale: en) == "$15.65 / $5.00")
    #expect(claude.credits.first?.approxUSDLabel(locale: en) == nil)
    let cursor = CursorUsageFetcher.snapshot(from: try JSONDecoder().decode(CursorUsageSummary.self, from: fixture("cursor_usage")), account: nil)
    #expect(cursor.credits.first?.valueLabel(locale: en) == "$13.40 / $20.00")
    #expect(cursor.credits.allSatisfy { !$0.isCredits })
}

@Test func cursorMapping() throws {
    let r = try JSONDecoder().decode(CursorUsageSummary.self, from: fixture("cursor_usage"))
    let s = CursorUsageFetcher.snapshot(from: r, account: nil)
    #expect(s.plan == "Pro")
    #expect(s.windows.map(\.id) == ["plan", "auto", "api"])
    #expect(s.windows[0].usedPercent == 67)
    #expect(s.windows[1].usedPercent == 60)
    #expect(s.windows[2].usedPercent == 7)
    #expect(s.windows.map(\.prominent) == [true, false, false])
    #expect(s.worstWindow?.id == "plan")
    #expect(s.seat == nil)
    #expect(s.credits.map(\.id) == ["plan", "on-demand"])
    #expect(s.credits[0].used == 13.40)
    #expect(s.credits[0].limit == 20)   // 1340/2000 = 67% agrees with totalPercentUsed 67
    #expect(s.credits[1].usedPercent == 5)
    #expect(s.secondaryWindow?.id == "plan")
}

@Test func cursorPooledSeatHidesBogusLimit() throws {
    let json = #"{"billingCycleEnd":"2026-09-22T17:25:37.000Z","membershipType":"enterprise","limitType":"team","individualUsage":{"plan":{"enabled":true,"used":713,"limit":2000,"totalPercentUsed":2.852}}}"#
    let r = try JSONDecoder().decode(CursorUsageSummary.self, from: Data(json.utf8))
    let s = CursorUsageFetcher.snapshot(from: r, account: nil)
    #expect(s.windows.first?.usedPercent == 2.852)
    #expect(s.credits.isEmpty)
}

@Test func cursorGrokBot() throws {
    let r = try JSONDecoder().decode(CursorUsageSummary.self, from: fixture("cursor_usage"))
    let bot = CursorBotUsage(nextResetTimestampUtc: "2026-09-08T00:00:00.000Z", usagePercent: 12, hasNonZeroIncludedLimit: true)
    let s = CursorUsageFetcher.snapshot(from: r, bot: bot, account: nil)
    #expect(s.windows.last?.id == "grok-bot")
    #expect(s.windows.last?.usedPercent == 12)
    #expect(s.windows.last?.prominent == true)
    let idle = CursorUsageFetcher.snapshot(from: r, bot: CursorBotUsage(nextResetTimestampUtc: nil, usagePercent: 0, hasNonZeroIncludedLimit: true), account: nil)
    #expect(idle.windows.last?.prominent == false)
    let none = CursorUsageFetcher.snapshot(from: r, bot: CursorBotUsage(nextResetTimestampUtc: nil, usagePercent: 0, hasNonZeroIncludedLimit: false), account: nil)
    #expect(!none.windows.contains { $0.id == "grok-bot" })
}

/// E3-fix2 #2: an out-of-range bot reading is no window, only an unreadable source (as in Antigravity).
@Test func cursorInvalidGrokBotIsNoWindow() throws {
    let r = try JSONDecoder().decode(CursorUsageSummary.self, from: fixture("cursor_usage"))
    let s = CursorUsageFetcher.snapshot(from: r, bot: CursorBotUsage(nextResetTimestampUtc: nil, usagePercent: -0.1, hasNonZeroIncludedLimit: true), account: nil)
    #expect(!s.windows.contains { $0.id == "grok-bot" })
    #expect(s.sourceAvailability?["grok-bot"] == .invalid)
    #expect(AssessmentEngine.missingSources([s]) == ["cursor/grok-bot"])
}

@Test func cursorGrokBotPeriodKind() throws {
    let r = try JSONDecoder().decode(CursorUsageSummary.self, from: fixture("cursor_usage"))
    func kind(_ json: String) throws -> UsageWindow.Kind? {
        let bot = try JSONDecoder().decode(CursorBotUsage.self, from: Data(json.utf8))
        return CursorUsageFetcher.snapshot(from: r, bot: bot, account: nil).windows.first { $0.id == "grok-bot" }?.kind
    }
    #expect(try kind(#"{"currentPeriodStart":"2026-09-01T07:33:00.000Z","nextResetTimestampUtc":"2026-09-08T07:33:00.000Z","usagePercent":40,"hasNonZeroIncludedLimit":true}"#) == .weekly)
    #expect(try kind(#"{"currentPeriodStart":"2026-09-01T07:33:00.000Z","nextResetTimestampUtc":"2026-10-01T07:33:00.000Z","usagePercent":40,"hasNonZeroIncludedLimit":true}"#) == .monthly)
    #expect(try kind(#"{"nextResetTimestampUtc":"2026-09-08T07:33:00.000Z","usagePercent":40,"hasNonZeroIncludedLimit":true}"#) == .weekly)
}

@Test func seatLabels() {
    #expect(ClaudeUsageFetcher.seatLabel(seatTier: "team_tier_1", rateTier: "default_claude_max_5x") == "Premium seat · Max 5x")
    #expect(ClaudeUsageFetcher.seatLabel(seatTier: "team_standard", rateTier: nil) == "Standard seat")
    #expect(ClaudeUsageFetcher.seatLabel(seatTier: nil, rateTier: "default_claude_max_20x") == "Max 20x")
    #expect(ClaudeUsageFetcher.seatLabel(seatTier: nil, rateTier: nil) == nil)
    #expect(ClaudeUsageFetcher.planLabel("claude_team") == "Team")
    #expect(CodexUsageFetcher.seatLabel("self_serve_business_prolite") == "Premium seat")
    #expect(CodexUsageFetcher.planLabel("self_serve_business_prolite") == "Business")
    #expect(CodexUsageFetcher.seatLabel("self_serve_business") == "Standard seat")
    #expect(CodexUsageFetcher.seatLabel("enterprise") == "Standard seat")
    #expect(CursorUsageFetcher.planLabel("enterprise") == "Team")
    #expect(CursorUsageFetcher.seatLabel(billingTier: "TEAM_MEMBER_BILLING_TIER_TIER_1000") == "Standard seat")
    #expect(CursorUsageFetcher.seatLabel(billingTier: "TEAM_MEMBER_BILLING_TIER_TIER_2000") == "Premium seat")
    #expect(CursorUsageFetcher.seatLabel(billingTier: nil) == nil)
    #expect(CodexUsageFetcher.seatLabel("plus") == nil)
}

@Test func claudeCredentialsParsing() throws {
    let json = #"{"claudeAiOauth":{"accessToken":"sk-ant-oat01-x","expiresAt":1893456000000,"subscriptionType":"max"}}"#
    let c = try ClaudeCredentials.parse(Data(json.utf8))
    #expect(c.accessToken == "sk-ant-oat01-x")
    #expect(c.subscriptionType == "max")
    #expect(c.expiresAt == Date(timeIntervalSince1970: 1_893_456_000))
    #expect(throws: ProviderError.notLoggedIn) { try ClaudeCredentials.parse(Data(#"{"mcpOAuth":{}}"#.utf8)) }
}

@Test func codexCredentialsParsing() throws {
    // id_token payload: {"email":"me@example.com","https://api.openai.com/auth":{"chatgpt_account_id":"acc-1","chatgpt_plan_type":"plus"}}
    let payload = Data(#"{"email":"me@example.com","https://api.openai.com/auth":{"chatgpt_account_id":"acc-1","chatgpt_plan_type":"plus"}}"#.utf8)
        .base64EncodedString().replacingOccurrences(of: "=", with: "")
    let json = #"{"tokens":{"access_token":"a.b.c","id_token":"h.\#(payload).s"}}"#
    let c = try CodexCredentials.parse(Data(json.utf8))
    #expect(c.accountID == "acc-1")
    #expect(c.email == "me@example.com")
    #expect(c.plan == "plus")
}

@Test func codexResetCreditsDecoding() throws {
    let json = #"{"available_count":2,"credits":[{"status":"available","expires_at":"2026-10-04T02:34:40.360238Z"},{"status":"redeemed","expires_at":"2026-09-01T00:00:00Z"},{"status":"available","expires_at":"2026-09-21T00:12:35.149476Z"}]}"#
    let r = try JSONDecoder().decode(CodexResetCreditsResponse.self, from: Data(json.utf8))
    #expect(r.availableCount == 2)
    let dates = r.credits.filter { $0.status == "available" }.compactMap { ISO8601DateFormatter.parseAny($0.expiresAt) }.sorted()
    #expect(dates.count == 2)
    #expect(dates.first! < dates.last!)
}

@Test func claudeRefreshTokenParsed() throws {
    let json = #"{"claudeAiOauth":{"accessToken":"a","refreshToken":"r","expiresAt":1893456000000}}"#
    let c = try ClaudeCredentials.parse(Data(json.utf8))
    #expect(c.refreshToken == "r")
}

@Test func codexBinaryLookupHonoursPath() {
    let url = CodexCLI.binaryURL(environment: ["PATH": "/nonexistent"])
    // Either a standard install location resolves or nothing does; never a path from the bogus PATH entry.
    #expect(url == nil || !url!.path.hasPrefix("/nonexistent"))
}

@Test func codexFoundInNewestNvmVersion() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: home) }
    func install(under root: String, _ version: String) throws -> String {
        let bin = home.appendingPathComponent("\(root)/versions/node/\(version)/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let codex = bin.appendingPathComponent("codex")
        try Data("#!/bin/sh\n".utf8).write(to: codex)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codex.path)
        return codex.path
    }
    func found(_ environment: [String: String]) -> String? {
        CodexCLI.binaryURL(environment: environment, home: home.path, systemDirectories: [])?.path
    }
    #expect(found([:]) == nil)
    _ = try install(under: ".nvm", "v9.11.2")
    let newest = try install(under: ".nvm", "v22.1.0")
    #expect(found([:]) == newest)
    // NVM_DIR moves the whole tree; what PATH names wins over nvm.
    let custom = try install(under: "custom", "v20.0.0")
    #expect(found(["NVM_DIR": home.appendingPathComponent("custom").path]) == custom)
    #expect(found(["PATH": "/nonexistent:" + (custom as NSString).deletingLastPathComponent]) == custom)
}

@Test func codexChildPathHasNodeOnce() {
    let binary = URL(fileURLWithPath: "/Users/x/.nvm/versions/node/v22.1.0/bin/codex")
    let env = CodexCLI.childEnvironment(binary: binary, base: ["PATH": "/usr/bin:/usr/local/bin:/bin", "KEEP": "1"], home: "/nonexistent")
    #expect(env["PATH"] == "/Users/x/.nvm/versions/node/v22.1.0/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin")
    #expect(env["NO_COLOR"] == "1" && env["KEEP"] == "1")
}

@Test func antigravityMapping() throws {
    let summary = #"{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"gemini-weekly","displayName":"Weekly Limit Remaining","window":"weekly","remainingFraction":0.75,"resetTime":"2026-09-13T16:59:01Z"}]},{"displayName":"Claude and GPT models","buckets":[{"bucketId":"3p-weekly","window":"weekly","remainingFraction":1,"resetTime":"2026-09-13T16:59:01Z"}]}]}}"#
    let status = #"{"userStatus":{"email":"me@example.com","planStatus":{"planInfo":{"planName":"Pro"}},"userTier":{"id":"free-tier","name":"Antigravity Starter Quota"}}}"#
    let s = AntigravityUsageFetcher.snapshot(summary: try JSONDecoder().decode(AntigravityQuotaSummary.self, from: Data(summary.utf8)),
                                             status: try JSONDecoder().decode(AntigravityUserStatus.self, from: Data(status.utf8)))
    #expect(s.windows.map(\.id) == ["gemini-weekly", "3p-weekly"])
    #expect(s.windows[0].title == "Gemini models")
    #expect(abs(s.windows[0].usedPercent - 25) < 0.001)
    #expect(s.windows[1].usedPercent == 0)
    #expect(s.windows[0].kind == .weekly)
    #expect(s.plan == "Starter")
    #expect(s.seat == nil)
    #expect(s.account == "me@example.com")
}

@Test func antigravityIDWithoutBucketIDIsStable() throws {
    let summary = #"{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"window":"weekly","remainingFraction":0.5},{"window":"session","remainingFraction":0.9}]}]}}"#
    func ids() throws -> [String] {
        AntigravityUsageFetcher.snapshot(summary: try JSONDecoder().decode(AntigravityQuotaSummary.self, from: Data(summary.utf8)), status: nil)
            .windows.map(\.id)
    }
    #expect(try ids() == ["Gemini models·weekly·0", "Gemini models·session·1"])
    #expect(try ids() == ids())
}

@Test func alertEngineThresholdAndReset() {
    var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: true)
    func snap(_ pct: Double) -> UsageSnapshot {
        UsageSnapshot(provider: .codex, account: nil, plan: nil, windows: [UsageWindow(id: "weekly", kind: .weekly, title: "Weekly", usedPercent: pct, resetsAt: nil)])
    }
    #expect(engine.evaluate(snapshots: [snap(50)]).isEmpty)
    let first = engine.evaluate(snapshots: [snap(95)])
    #expect(first.count == 1 && first[0].kind == .threshold)
    #expect(engine.evaluate(snapshots: [snap(97)]).isEmpty)          // no repeat while above
    let reset = engine.evaluate(snapshots: [snap(2)])
    #expect(reset.count == 1 && reset[0].kind == .reset)
    engine.snooze(key: "codex/weekly")
    #expect(engine.evaluate(snapshots: [snap(99)]).isEmpty)          // snoozed
}

@Test func resetLabelShapes() {
    var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "Europe/Prague")!
    cal.locale = Locale(identifier: "en_US_POSIX")
    let now = cal.date(from: DateComponents(year: 2026, month: 9, day: 6, hour: 12, minute: 0))!
    let today = cal.date(byAdding: .hour, value: 1, to: now)!
    let label = today.resetLabel(now: now, calendar: cal)
    #expect(label.contains("·"))
    var todayStyle = Date.FormatStyle(date: .omitted, time: .shortened)
    todayStyle.calendar = cal; todayStyle.timeZone = cal.timeZone; todayStyle.locale = cal.locale!
    #expect(today.resetClockLabel(now: now, calendar: cal, locale: cal.locale!) == today.formatted(todayStyle))
    let twoDays = cal.date(byAdding: .day, value: 2, to: now)!
    var weekdayStyle: Date.FormatStyle = .dateTime.weekday(.abbreviated).hour().minute()
    weekdayStyle.calendar = cal; weekdayStyle.timeZone = cal.timeZone; weekdayStyle.locale = cal.locale!
    #expect(twoDays.resetClockLabel(now: now, calendar: cal, locale: cal.locale!) == twoDays.formatted(weekdayStyle))
    #expect(twoDays.resetClockLabel(now: now, calendar: cal, locale: cal.locale!).contains("Tue"))
    let sameDayLabel = today.resetClockLabel(now: now, calendar: cal, locale: cal.locale!)
    #expect(!sameDayLabel.contains("Sun") && !sameDayLabel.contains("Mon") && !sameDayLabel.contains("Tue"))
    let nextWeek = cal.date(byAdding: .day, value: 10, to: now)!
    #expect(nextWeek.resetLabel(now: now, calendar: cal).contains("·"))
    var dateStyle: Date.FormatStyle = .dateTime.day().month(.abbreviated).hour().minute()
    dateStyle.calendar = cal; dateStyle.timeZone = cal.timeZone; dateStyle.locale = cal.locale!
    #expect(nextWeek.resetClockLabel(now: now, calendar: cal, locale: cal.locale!) == nextWeek.formatted(dateStyle))
    #expect(nextWeek.resetClockLabel(now: now, calendar: cal, locale: cal.locale!).contains("Sep"))
    #expect(nextWeek.resetClockLabel(now: now, calendar: cal, locale: cal.locale!).contains("16"))
    // Mid-day, a reset ~5.2 days away must not round up to "6 days".
    let grok = now.addingTimeInterval(5 * 86400 + 4 * 3600 + 33 * 60)
    #expect(grok.remainingLabel(now: now) == "in 5d 4h")
    #expect(grok.resetLabel(now: now, calendar: cal).hasPrefix("in 5d 4h · "))
    #expect(now.addingTimeInterval(3 * 3600 + 5 * 60).remainingLabel(now: now) == "in 3h 5m")
    #expect(now.addingTimeInterval(42 * 60).remainingLabel(now: now) == "in 42m")
    #expect(now.addingTimeInterval(20).remainingLabel(now: now) == "in 1m")
    #expect(now.addingTimeInterval(6 * 86400 + 59).remainingLabel(now: now) == "in 6d")
    #expect(now.addingTimeInterval(20 * 86400 + 7200).remainingLabel(now: now) == "in 20d 2h")
    #expect(now.addingTimeInterval(-60).remainingLabel(now: now) == "passed")
}

@Test func cursorSubWindowPromotedWhenBinding() throws {
    let json = #"{"billingCycleEnd":"2026-09-22T17:25:37.000Z","membershipType":"enterprise","limitType":"team","individualUsage":{"plan":{"enabled":true,"used":700,"limit":2000,"totalPercentUsed":14,"autoPercentUsed":8.8,"apiPercentUsed":41.5}}}"#
    let r = try JSONDecoder().decode(CursorUsageSummary.self, from: Data(json.utf8))
    let s = CursorUsageFetcher.snapshot(from: r, account: nil)
    #expect(s.windows.first { $0.id == "api" }?.prominent == true)
    #expect(s.windows.first { $0.id == "auto" }?.prominent == false)
    #expect(s.worstWindow?.id == "api")
}

@Test func extraUsageAlerts() {
    var engine = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: false)
    func snap(_ used: Double, weekly: Double) -> UsageSnapshot {
        UsageSnapshot(provider: .claude, account: nil, plan: "Team",
                      windows: [UsageWindow(id: "weekly", kind: .weekly, title: "Weekly", usedPercent: weekly, resetsAt: nil)],
                      credits: [UsageCredits(id: "extra", title: "Extra usage", used: used, limit: 20)])
    }
    #expect(engine.evaluate(snapshots: [snap(1.00, weekly: 40)]).isEmpty)          // baseline only
    let a = engine.evaluate(snapshots: [snap(1.50, weekly: 40)])
    #expect(a.count == 1 && a[0].kind == .extraUsageUnexpected)
    #expect(engine.evaluate(snapshots: [snap(1.80, weekly: 40)]).isEmpty)          // cooldown
    var later = engine; later.growthCooldown = [:]
    let b = later.evaluate(snapshots: [snap(2.50, weekly: 100)])
    #expect(b.contains { $0.kind == .extraUsageAtLimit })     // plus the threshold alert for 100%
    // Reset in 30 minutes: the title says so.
    // The baseline comes from a reading of this account (one saved without its fingerprint is seeded anew, E3-fix3 #6).
    var soon = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false)
    let now = Date()
    func session(_ used: Double, at t: Date) -> UsageSnapshot {
        UsageSnapshot(provider: .claude, account: nil, plan: nil,
                      windows: [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 100, resetsAt: now.addingTimeInterval(1800))],
                      credits: [UsageCredits(id: "extra", title: "Extra usage", used: used, limit: nil)], fetchedAt: t)
    }
    _ = soon.evaluate(snapshots: [session(1, at: now.addingTimeInterval(-60))], now: now.addingTimeInterval(-60))
    let c = soon.evaluate(snapshots: [session(1.4, at: now)], now: now)
    #expect(c.count == 1 && c[0].title.contains("reset in 30 min"))
    var off = QuotaAlertEngine(warnAtPercent: 80, notifyOnReset: false, notifyExtraUsage: false, creditBaseline: ["claude/credit/extra": 1])
    #expect(off.evaluate(snapshots: [snap(5, weekly: 40)]).isEmpty)
}

@Test func codexCreditAlertsSpeakCredits() {
    var engine = QuotaAlertEngine(warnAtPercent: 101, notifyOnReset: false)
    let now = Date()
    func s(_ used: Double, at t: Date) -> UsageSnapshot {
        UsageSnapshot(provider: .codex, account: nil, plan: "Business",
                      windows: [UsageWindow(id: "weekly", kind: .weekly, title: "Weekly", usedPercent: 40, resetsAt: nil)],
                      credits: [UsageCredits(id: "monthly", title: "Monthly credits", used: used, limit: 2500,
                                             currency: UsageCredits.creditUnit, approxUSDPerCredit: CodexUsageFetcher.approxUSDPerCredit)],
                      fetchedAt: t)
    }
    _ = engine.evaluate(snapshots: [s(1200, at: now.addingTimeInterval(-60))], now: now.addingTimeInterval(-60))
    let a = engine.evaluate(snapshots: [s(1240, at: now)], now: now)
    #expect(a.count == 1)
    // "grew by 40 credits (~$1.60) to 1,240 credits (~$49.60)": both amounts in credits; currency style follows the locale.
    #expect(a.first?.body.components(separatedBy: " credits (~").count == 3)
}

@Test func rateLimitGateBacksOff() async {
    let gate = RateLimitGate()
    let now = Date()
    #expect(await gate.isBlocked("api.example.com", now: now) == false)
    await gate.recordLimit("api.example.com", retryAfter: nil, now: now)
    #expect(await gate.isBlocked("api.example.com", now: now.addingTimeInterval(299)) == true)
    #expect(await gate.isBlocked("api.example.com", now: now.addingTimeInterval(301)) == false)
    await gate.recordLimit("api.example.com", retryAfter: "900", now: now)
    #expect(await gate.isBlocked("api.example.com", now: now.addingTimeInterval(899)) == true)
    await gate.recordSuccess("api.example.com")
    #expect(await gate.isBlocked("api.example.com", now: now) == false)
}

private struct CountingFetcher: UsageFetcher {
    let provider: ProviderID
    let counter: Counter
    func isAvailable() -> Bool { true }
    func fetch() async throws -> UsageSnapshot {
        await counter.bump()
        return UsageSnapshot(provider: provider, account: nil, plan: nil, windows: [UsageWindow(id: "w", kind: .session, title: "S", usedPercent: 1, resetsAt: nil)])
    }
    func fetchRaw() async throws -> Data { Data() }
}
private actor Counter { var n = 0; func bump() { n += 1 } }

@Test func claudeIsPolledAtMostEveryFiveMinutes() async {
    let claude = Counter(), codex = Counter()
    let service = UsageService(fetchers: [CountingFetcher(provider: .claude, counter: claude), CountingFetcher(provider: .codex, counter: codex)])
    _ = await service.refresh(); _ = await service.refresh(); _ = await service.refresh()
    #expect(await claude.n == 1)
    #expect(await codex.n == 3)
}

@Test func adaptivePolicyTable() {
    let now = Date()
    func d(_ i: AdaptiveRefreshPolicy.Input) -> (TimeInterval, AdaptiveRefreshPolicy.Reason) { AdaptiveRefreshPolicy.next(i) }
    #expect(d(.init(now: now, lowPowerOrHot: true)) == (1800, .constrained))
    #expect(d(.init(now: now, lastPanelOpen: now.addingTimeInterval(-60))) == (120, .recentInteraction))
    #expect(d(.init(now: now, lastPanelOpen: now.addingTimeInterval(-1800))) == (300, .warm))
    #expect(d(.init(now: now, lastPanelOpen: now.addingTimeInterval(-7200), lastCodingActivity: now.addingTimeInterval(-60))) == (300, .codingActivity))
    #expect(d(.init(now: now, lastPanelOpen: now.addingTimeInterval(-7200))) == (900, .idle))
    #expect(d(.init(now: now)) == (1800, .longIdle))
}

@Test func claudeWebOrganizationDecoding() throws {
    let json = #"[{"uuid":"o1","name":"Acme","capabilities":["chat","raven"],"rate_limit_tier":"default_raven","billing_type":"stripe_subscription"},{"uuid":"o2","name":"API only","capabilities":["api"]}]"#
    let orgs = try JSONDecoder().decode([ClaudeWebUsageFetcher.Organization].self, from: Data(json.utf8))
    #expect(orgs.count == 2)
    #expect(ClaudeWebUsageFetcher.inferredType(orgs[0]) == "claude_team")
    #expect(ClaudeWebUsageFetcher.inferredType(orgs[1]) == nil)
    let profile = ClaudeProfileResponse(account: .init(email: "a@b.c", displayName: nil),
                                        organization: .init(name: "Acme", organizationType: "claude_team", rateLimitTier: "default_raven", seatTier: "team_tier_1"))
    let usage = try JSONDecoder().decode(ClaudeUsageResponse.self, from: fixture("claude_usage"))
    let s = ClaudeUsageFetcher.snapshot(from: usage, plan: nil, profile: profile)
    #expect(s.organization == "Acme" && s.plan == "Team" && s.seat == "Premium seat")
}

@Test func chromiumV10DecryptRoundTrip() throws {
    #if os(macOS)
    let key = try ChromiumCookieStore.deriveKey(password: "test-password")
    #expect(key.count == 16)
    #expect(ChromiumCookieStore.decrypt(Data("v10".utf8), key: key, hostKey: ".claude.ai") == nil)
    #endif
}

// MARK: - A2 · limit classification (optional semantics; display and alerts unchanged)

@Test func claudeLimitsAreServiceLimitsByContract() throws {
    let s = ClaudeUsageFetcher.snapshot(from: try JSONDecoder().decode(ClaudeUsageResponse.self, from: fixture("claude_usage")), plan: "max")
    #expect(s.windows.allSatisfy { $0.role == .serviceLimit && $0.durationOrigin == .providerContract })
    // Scoped model limits (old per-model keys and the newer `limits` list) are their own weekly limits.
    #expect(s.windows.filter { $0.kind == .model }.map(\.id) == ["weekly-sonnet", "weekly-fable"])
    #expect(s.windows.filter { $0.kind == .model }.allSatisfy { $0.windowSeconds == 604_800 })
    #expect(s.credits.first?.role == .cappedBudget)
    #expect(s.credits.first?.resetsAt == nil)          // extra usage never borrows the session reset
    #expect(s.sourceAvailability == nil)
    #expect(!s.isPartial)
}

@Test func claudeExtraUsageWithoutCapIsAPaidMeter() throws {
    for json in [#"{"extra_usage":{"is_enabled":true,"used_credits":250,"currency":"USD"}}"#,
                 #"{"spend":{"enabled":true,"used":{"amount_minor":250,"currency":"USD","exponent":2}}}"#,
                 #"{"extra_usage":{"is_enabled":true,"used_credits":250,"monthly_limit":0,"currency":"USD"}}"#] {
        let s = ClaudeUsageFetcher.snapshot(from: try JSONDecoder().decode(ClaudeUsageResponse.self, from: Data(json.utf8)), plan: nil)
        #expect(s.credits.map(\.role) == [.paidMeter], "\(json)")
    }
}

@Test func codexDurationsBalanceAndUnlimited() throws {
    let json = #"{"rate_limit":{"primary_window":{"used_percent":10,"reset_at":1788806972},"secondary_window":{"used_percent":20,"reset_at":1789306972,"limit_window_seconds":86400}},"credits":{"has_credits":true,"balance":"120"}}"#
    let s = CodexUsageFetcher.snapshot(from: try JSONDecoder().decode(CodexUsageResponse.self, from: Data(json.utf8)), account: nil, fallbackPlan: nil)
    // No length reported: still laid out as a 5 h session, but the length is unknown, not a contract.
    let primary = try #require(s.windows.first)
    #expect(primary.kind == .session && primary.windowSeconds == 18_000)
    #expect(primary.durationOrigin == .unknown)
    // An exact 1-day length is reported, yet the length classes call it "Weekly": ambiguous, kept as is.
    let daily = try #require(s.windows.last)
    #expect(daily.kind == .weekly && daily.title == "Weekly" && daily.windowSeconds == 86_400)
    #expect(daily.durationOrigin == .reported)
    #expect(s.windows.allSatisfy { $0.role == .serviceLimit })
    // A prepaid balance keeps its display (0 used of the balance) but is classified as a balance, not 0% of a cap.
    let balance = try #require(s.credits.first { $0.id == "balance" })
    #expect(balance.role == .balance && balance.used == 0 && balance.limit == 120)
    #expect(s.sourceAvailability == nil)

    let unlimitedJSON = #"{"rate_limit":{"primary_window":{"used_percent":10,"reset_at":1788806972,"limit_window_seconds":18000}},"credits":{"has_credits":true,"unlimited":true,"balance":"0"}}"#
    let u = CodexUsageFetcher.snapshot(from: try JSONDecoder().decode(CodexUsageResponse.self, from: Data(unlimitedJSON.utf8)), account: nil, fallbackPlan: nil)
    #expect(u.credits.isEmpty)
    #expect(u.sourceAvailability == ["balance": .unlimited])
    #expect(!u.isPartial)
    #expect(u.windows.first?.durationOrigin == .reported)
}

@Test func codexWorkspaceCreditCapIsABudget() throws {
    let capped = #"{"spend_control":{"individual_limit":{"limit":"2500","used":"1240","unit":"credit"}}}"#
    let open = #"{"spend_control":{"individual_limit":{"used":"1240","unit":"credit"}}}"#
    func role(_ json: String) throws -> LimitRole? {
        CodexUsageFetcher.snapshot(from: try JSONDecoder().decode(CodexUsageResponse.self, from: Data(json.utf8)), account: nil, fallbackPlan: nil)
            .credits.first?.role
    }
    #expect(try role(capped) == .cappedBudget)
    #expect(try role(open) == .paidMeter)
}

@Test func cursorIncludedDollarsMirrorThePlanWindow() throws {
    let s = CursorUsageFetcher.snapshot(from: try JSONDecoder().decode(CursorUsageSummary.self, from: fixture("cursor_usage")), account: nil)
    #expect(s.windows.allSatisfy { $0.role == .serviceLimit && $0.durationOrigin == .calendarEstimate })
    #expect(s.credits.map(\.role) == [.includedMirror, .cappedBudget])
    // The mirror shares the window's id: one limit, two views.
    #expect(s.windows.contains { $0.id == s.credits[0].id })
}

@Test func cursorPooledSeatHasNoMirror() throws {
    let json = #"{"billingCycleEnd":"2026-09-22T17:25:37.000Z","membershipType":"enterprise","individualUsage":{"plan":{"enabled":true,"used":713,"limit":2000,"totalPercentUsed":2.852,"autoPercentUsed":2.852,"apiPercentUsed":0},"onDemand":{"enabled":true,"used":40}}}"#
    let s = CursorUsageFetcher.snapshot(from: try JSONDecoder().decode(CursorUsageSummary.self, from: Data(json.utf8)), account: nil)
    #expect(s.credits.map(\.id) == ["on-demand"])
    #expect(s.credits.first?.role == .paidMeter)      // on-demand without a cap
    #expect(s.windows.map(\.role) == [.serviceLimit, .serviceLimit, .serviceLimit])
    // Auto equal to the total stays a minor row (not "binding"), but it is still a real allowance.
    #expect(s.windows.first { $0.id == "auto" }?.prominent == false)
}

@Test func cursorBotAvailability() throws {
    let r = try JSONDecoder().decode(CursorUsageSummary.self, from: fixture("cursor_usage"))
    // Failed bot read: the plan stays, the bot is unknown, the snapshot is partial.
    let failed = CursorUsageFetcher.snapshot(from: r, bot: nil, account: nil)
    #expect(failed.sourceAvailability == ["grok-bot": .unavailable])
    #expect(failed.isPartial)
    #expect(failed.windows.map(\.id) == ["plan", "auto", "api"])
    // Answered without a reading: unavailable too.
    let empty = CursorUsageFetcher.snapshot(from: r, bot: CursorBotUsage(nextResetTimestampUtc: nil, usagePercent: nil, hasNonZeroIncludedLimit: true), account: nil)
    #expect(empty.sourceAvailability == ["grok-bot": .unavailable])
    // The provider says there is no bot allocation: explicit, not a failure.
    let none = CursorUsageFetcher.snapshot(from: r, bot: CursorBotUsage(nextResetTimestampUtc: nil, usagePercent: 0, hasNonZeroIncludedLimit: false), account: nil)
    #expect(none.sourceAvailability == ["grok-bot": .notAllocated])
    #expect(!none.isPartial)
    // Own period reported: length is reported. Reset without start: unknown, though it still lays out as weekly.
    let dated = try JSONDecoder().decode(CursorBotUsage.self, from: Data(#"{"currentPeriodStart":"2026-09-01T07:33:00.000Z","nextResetTimestampUtc":"2026-09-08T07:33:00.000Z","usagePercent":31,"hasNonZeroIncludedLimit":true}"#.utf8))
    let bot = try #require(CursorUsageFetcher.snapshot(from: r, bot: dated, account: nil).windows.first { $0.id == "grok-bot" })
    #expect(bot.role == .serviceLimit && bot.durationOrigin == .reported && bot.windowSeconds == 604_800)
    let undated = CursorBotUsage(nextResetTimestampUtc: "2026-09-08T07:33:00.000Z", usagePercent: 31, hasNonZeroIncludedLimit: true)
    let loose = try #require(CursorUsageFetcher.snapshot(from: r, bot: undated, account: nil).windows.first { $0.id == "grok-bot" })
    #expect(loose.kind == .weekly && loose.durationOrigin == .unknown && loose.windowSeconds == nil)
    let ok = CursorUsageFetcher.snapshot(from: r, bot: dated, account: nil)
    #expect(ok.sourceAvailability == nil)
    // A nonsensical percentage is kept as reported but flagged.
    let bad = CursorBotUsage(nextResetTimestampUtc: nil, usagePercent: -4, hasNonZeroIncludedLimit: true)
    #expect(CursorUsageFetcher.snapshot(from: r, bot: bad, account: nil).sourceAvailability == ["grok-bot": .invalid])
}

@Test func antigravityDurationsAndInvalidBuckets() throws {
    let summary = #"{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"g-week","window":"weekly","remainingFraction":0.75},{"bucketId":"g-odd","window":"daily","remainingFraction":0.5},{"bucketId":"g-bad","window":"weekly","remainingFraction":1.5},{"bucketId":"g-none","window":"weekly"},{"bucketId":"g-model","window":"model","remainingFraction":0.9}]}]}}"#
    let s = AntigravityUsageFetcher.snapshot(summary: try JSONDecoder().decode(AntigravityQuotaSummary.self, from: Data(summary.utf8)), status: nil)
    // A bucket without a reading is skipped, as before, but recorded as unavailable.
    // An out-of-range fraction is no reading: skipped like a missing one, flagged invalid; the snapshot is partial.
    #expect(s.windows.map(\.id) == ["g-week", "g-odd", "g-model"])
    #expect(s.windows.allSatisfy { $0.role == .serviceLimit })
    // An unknown bucket kind still displays as weekly; its length is unknown.
    #expect(s.windows.map(\.kind) == [.weekly, .weekly, .model])
    // A "model" bucket has no length of its own either.
    #expect(s.windows.map(\.durationOrigin) == [.reported, .unknown, .unknown])
    #expect(s.sourceAvailability == ["g-bad": .invalid, "g-none": .unavailable])
    #expect(s.isPartial)
    // Slightly below zero remaining would read as 110% used: never a live (reached) limit.
    let over = #"{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"g-over","window":"weekly","remainingFraction":-0.1}]}]}}"#
    let o = AntigravityUsageFetcher.snapshot(summary: try JSONDecoder().decode(AntigravityQuotaSummary.self, from: Data(over.utf8)), status: nil)
    #expect(o.windows.isEmpty && o.sourceAvailability == ["g-over": .invalid])
}

/// One valid bucket next to a named one without a reading is a partial snapshot, not a complete one.
@Test func antigravityBucketWithoutReadingMakesItPartial() throws {
    let summary = #"{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"g-week","window":"weekly","remainingFraction":0.75},{"bucketId":"g-none","window":"weekly"}]}]}}"#
    let s = AntigravityUsageFetcher.snapshot(summary: try JSONDecoder().decode(AntigravityQuotaSummary.self, from: Data(summary.utf8)), status: nil)
    #expect(s.windows.map(\.id) == ["g-week"])
    #expect(s.sourceAvailability == ["g-none": .unavailable])
    #expect(s.isPartial)
}

@Test func semanticFieldsAreOptionalOnTheWire() throws {
    // Older payloads (no semantic keys) decode with nil.
    let oldWindow = #"{"id":"w1","kind":"session","title":"Session","usedPercent":50,"prominent":true}"#
    let w = try JSONDecoder().decode(UsageWindow.self, from: Data(oldWindow.utf8))
    #expect(w.role == nil && w.durationOrigin == nil && w.windowSeconds == nil)
    let oldCredit = #"{"id":"extra","title":"Extra usage","used":1.5,"currency":"USD"}"#
    let c = try JSONDecoder().decode(UsageCredits.self, from: Data(oldCredit.utf8))
    #expect(c.role == nil && c.limit == nil)
    let oldSnapshot = #"{"provider":"cursor","windows":[],"credits":[]}"#
    #expect(try JSONDecoder().decode(UsageSnapshot.self, from: Data(oldSnapshot.utf8)).sourceAvailability == nil)

    // Values this build does not know decode as nil (or are dropped) instead of failing the snapshot.
    let future = #"{"provider":"cursor","windows":[{"id":"w1","kind":"session","title":"S","usedPercent":5,"prominent":true,"role":"somethingNew","durationOrigin":"lunar"}],"credits":[{"id":"x","title":"X","used":1,"currency":"USD","role":"futureRole"}],"sourceAvailability":{"grok-bot":"unavailable","other":"futureState"}}"#
    let f = try JSONDecoder().decode(UsageSnapshot.self, from: Data(future.utf8))
    #expect(f.windows.first?.role == nil && f.windows.first?.durationOrigin == nil)
    #expect(f.credits.first?.role == nil)
    #expect(f.sourceAvailability == ["grok-bot": .unavailable])

    // Without semantics nothing new is written, so older readers see the same shape.
    let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(UsageWindow(id: "w", kind: .weekly, title: "W", usedPercent: 1, resetsAt: nil))) as? [String: Any]
    #expect(plain?.keys.sorted() == ["id", "kind", "prominent", "title", "usedPercent"])

    // With semantics, a round trip keeps them.
    var snapshot = UsageSnapshot(provider: .cursor, account: nil, plan: nil,
                                 windows: [UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 3, resetsAt: nil,
                                                       role: .serviceLimit, durationOrigin: .calendarEstimate)],
                                 credits: [UsageCredits(id: "plan", title: "Included usage", used: 0.6, limit: 20, role: .includedMirror)],
                                 fetchedAt: Date(timeIntervalSince1970: 1_788_800_000), deviceName: "Mac")
    snapshot.sourceAvailability = ["grok-bot": .unavailable]
    #expect(try JSONDecoder().decode(UsageSnapshot.self, from: JSONEncoder().encode(snapshot)) == snapshot)
}

/// A bucket without an id keeps its fallback id when its reading goes missing: the same id is marked unavailable,
/// so the snapshot next to a valid bucket is partial and a pick on it lines up again when it reads.
@Test func antigravityUnnamedBucketWithoutReadingKeepsItsFallbackID() throws {
    func snapshot(_ json: String) throws -> UsageSnapshot {
        AntigravityUsageFetcher.snapshot(summary: try JSONDecoder().decode(AntigravityQuotaSummary.self, from: Data(json.utf8)), status: nil)
    }
    let reading = try snapshot(#"{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"g-week","window":"weekly","remainingFraction":0.75},{"window":"session","remainingFraction":0.5}]}]}}"#)
    let missing = try snapshot(#"{"response":{"groups":[{"displayName":"Gemini Models","buckets":[{"bucketId":"g-week","window":"weekly","remainingFraction":0.75},{"window":"session"}]}]}}"#)
    let fallbackID = try #require(reading.windows.last?.id)
    #expect(fallbackID == "Gemini models·session·1")
    #expect(missing.windows.map(\.id) == ["g-week"])
    #expect(missing.sourceAvailability == [fallbackID: .unavailable])
    #expect(missing.isPartial)
}
