import Foundation
import Testing
@testable import QuotaCore

/// Menu bar choices and their stored settings (Docs/redesign-astra-6.3.md §3.3, §5.3). Phase C3.
struct MenuBarSelectionTests {
    static let now = Date(timeIntervalSince1970: 1_765_000_000)

    static func window(_ id: String, _ title: String, _ used: Double, kind: UsageWindow.Kind = .weekly,
                       prominent: Bool = true) -> UsageWindow {
        UsageWindow(id: id, kind: kind, title: title, usedPercent: used, resetsAt: now.addingTimeInterval(3 * 86_400),
                    prominent: prominent, windowSeconds: 7 * 86_400)
    }

    static let claude = UsageSnapshot(provider: .claude, account: "a", plan: "Max",
                                      windows: [window("five_hour", "Session", 40, kind: .session), window("seven_day", "Weekly", 20)],
                                      fetchedAt: now, deviceName: "Mac")
    static let cursor = UsageSnapshot(provider: .cursor, account: "a", plan: "Team",
                                      windows: [window("plan", "Included total", 3), window("auto", "Auto", 70, kind: .model, prominent: false),
                                                window("grok-bot", "Grok Bot", 31)],
                                      credits: [UsageCredits(id: "on-demand", title: "On-demand", used: 50, limit: 100)],
                                      fetchedAt: now, deviceName: "Mac")

    /// The legacy frame (no forecasts): every reading below 90% is current but uncertain.
    static func frame(_ inputs: [(UsageSnapshot, String, TimeInterval)]) -> AssessmentFrame {
        AssessmentEngine.legacy(inputs.map { MeasurementInput(snapshot: $0.0, name: $0.1, failed: false, staleAt: now.addingTimeInterval($0.2)) },
                                deviceID: "mac") { _, _ in nil }
    }

    static func context(_ snapshots: [(UsageSnapshot, String, TimeInterval)], shown: [String]? = nil, at time: Date = now,
                        picks: [String: String] = [:], excluded: Set<String> = []) -> MenuBarContext {
        let instances = snapshots.filter { shown?.contains($0.0.instanceID) ?? true }
            .map { MenuBarContext.Instance(id: $0.0.instanceID, name: $0.1, snapshot: $0.0) }
        return MenuBarContext(frame: frame(snapshots), now: time, instances: instances, mainPicks: picks, excluded: excluded)
    }

    static let both: [(UsageSnapshot, String, TimeInterval)] = [(claude, "Claude", 1_800), (cursor, "Cursor", 1_800)]

    // MARK: Stored keys

    @Test func storageKeysRoundTripAndKeepTheirLegacySpelling() {
        let sources: [MenuBarSource] = [.worst, .mostAtRisk, .followMain("claude:work"), .provider("claude", secondary: false),
                                        .provider("codex", secondary: true), .spend("cursor"), .budget("cursor", creditID: "on-demand"),
                                        .window("cursor", windowID: "grok-bot")]
        for source in sources { #expect(MenuBarSource(storageKey: source.storageKey) == source) }
        // Existing users' stored strings are a persistence contract.
        #expect(MenuBarSource.worst.storageKey == "worst")
        #expect(MenuBarSource.provider("claude", secondary: false).storageKey == "claude|primary")
        #expect(MenuBarSource.provider("claude", secondary: true).storageKey == "claude|secondary")
        #expect(MenuBarSource.spend("cursor").storageKey == "cursor|spend")
        #expect(MenuBarSource.window("cursor", windowID: "grok-bot").storageKey == "cursor|window|grok-bot")
        // Unknown or damaged keys read as Highest usage.
        for key in ["", "|", "garbage", "|window|x", "cursor|window|", "cursor|budget|", "cursor|nonsense|x"] {
            #expect(MenuBarSource(storageKey: key) == .worst)
        }
        // A window id with the separator in it survives.
        #expect(MenuBarSource(storageKey: "cursor|window|a|b") == .window("cursor", windowID: "a|b"))
    }

    @Test func loadingKeepsStoredChoicesAndCapsFourSlots() throws {
        let suite = "MenuBarSelectionTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // A fresh install: Highest usage, one bar, nothing excluded.
        #expect(MenuBarPreferences.load(from: defaults) == MenuBarPreferences())

        // An existing user: every stored value is kept as it was; a fifth bar from an older build is dropped.
        defaults.set("claude|secondary", forKey: MenuBarPreferences.sourceKey)
        defaults.set(["cursor|spend", "worst", "claude|primary", "cursor|window|grok-bot", "codex|primary"], forKey: MenuBarPreferences.barsKey)
        defaults.set(["claude/five_hour"], forKey: MenuBarPreferences.excludedKey)
        defaults.set("hidden", forKey: "riskSummaryPlacement")
        let before = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("menuBar") || $0.key == "riskSummaryPlacement" }
        let loaded = MenuBarPreferences.load(from: defaults)
        #expect(loaded.source == .provider("claude", secondary: true))
        #expect(loaded.bars == [MenuBarSource.spend("cursor"), .worst, .provider("claude", secondary: false), .window("cursor", windowID: "grok-bot")])
        #expect(loaded.excluded == Set(["claude/five_hour"]))
        // Loading writes nothing: the source is never changed automatically, the hidden summary stays hidden.
        let after = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("menuBar") || $0.key == "riskSummaryPlacement" }
        #expect(NSDictionary(dictionary: before).isEqual(to: after))
        #expect(RiskSummaryPlacement(storedValue: defaults.string(forKey: "riskSummaryPlacement")) == .hidden)
    }

    /// The compact list of 0.7.0-beta becomes Simple; its full cards, a missing and an unknown value are Standard.
    @Test func densityDefaultsToStandardAndCompactReadsAsSimple() {
        #expect(PanelDensity(storedValue: nil) == .standard)
        #expect(PanelDensity(storedValue: "full") == .standard)
        #expect(PanelDensity(storedValue: "dense") == .standard)
        #expect(PanelDensity(storedValue: "compact") == .simple)
        let stored = PanelDensity.allCases.map { $0.rawValue }
        #expect(stored == ["standard", "simple"] as [String])
        for density in PanelDensity.allCases {
            #expect(PanelDensity(storedValue: density.rawValue) == density)
        }
    }

    // MARK: Four slots and their order

    @Test func slotsStayWithinOneToFour() {
        let grok = MenuBarSource.window("cursor", windowID: "grok-bot")
        #expect(MenuBarSlots.normalized([]) == [MenuBarSource.worst])
        #expect(MenuBarSlots.set(grok, at: 2, in: [.worst]) == [MenuBarSource.worst, .worst, grok])
        #expect(MenuBarSlots.set(grok, at: 4, in: [.worst]) == [MenuBarSource.worst])
        var four: [MenuBarSource] = [.worst]
        for _ in 0..<5 { four = MenuBarSlots.adding(to: four) }
        #expect(four.count == MenuBarSlots.max)
        #expect(MenuBarSlots.removing(at: 0, from: [grok]) == [grok])
        #expect(MenuBarSlots.removing(at: 0, from: [grok, .mostAtRisk]) == [MenuBarSource.mostAtRisk])
    }

    @Test func slotsReorder() {
        let order: [MenuBarSource] = [.worst, .mostAtRisk, .followMain("cursor")]
        #expect(MenuBarSlots.moving(at: 2, by: -1, in: order) == [MenuBarSource.worst, .followMain("cursor"), .mostAtRisk])
        #expect(MenuBarSlots.moving(at: 0, by: 1, in: order) == [MenuBarSource.mostAtRisk, .worst, .followMain("cursor")])
        #expect(MenuBarSlots.moving(at: 0, by: -1, in: order) == order)
        #expect(MenuBarSlots.moving(at: 2, by: 1, in: order) == order)
    }

    // MARK: Cap pins

    @Test func firstCreditPinBecomesTypedOnlyWhenUnambiguous() {
        var claude = Self.claude
        claude.credits = [UsageCredits(id: "extra", title: "Extra usage", used: 10, limit: 50)]
        #expect(MenuBarSource.spend("claude").concretized(["claude": claude]) == .budget("claude", creditID: "extra"))
        // Not read yet: kept as stored.
        #expect(MenuBarSource.spend("claude").concretized([:]) == .spend("claude"))
        // Two capped budgets: which one the old pin meant is a guess, so it stays.
        var two = claude
        two.credits.append(UsageCredits(id: "team", title: "Team pool", used: 10, limit: 1_000))
        #expect(MenuBarSource.spend("claude").concretized(["claude": two]) == .spend("claude"))
        // The first line is not a capped budget (a balance before the cap): no concrete match.
        var balanceFirst = claude
        balanceFirst.credits.insert(UsageCredits(id: "balance", title: "Balance", used: 5, limit: 20, role: .balance), at: 0)
        #expect(MenuBarSource.spend("claude").concretized(["claude": balanceFirst]) == .spend("claude"))
        // Cursor lists its included mirror first only on some fetches: a reading without it is no proof, so the pin
        // stays and still shows on-demand now, the plan number once the mirror is back.
        let snapshots = ["cursor": Self.cursor]
        #expect(MenuBarSource.spend("cursor").concretized(snapshots) == .spend("cursor"))
        // Other choices never change.
        #expect(MenuBarSource.provider("cursor", secondary: false).concretized(snapshots) == .provider("cursor", secondary: false))
        // A typed pin resolves to the same budget the old one showed.
        let context = Self.context([(Self.cursor, "Cursor", 1_800)])
        #expect(context.reading(.spend("cursor"))?.entry.id == context.reading(.budget("cursor", creditID: "on-demand"))?.entry.id)
        #expect(context.reading(.budget("cursor", creditID: "on-demand"))?.percent == 50)
    }

    @Test func firstCreditPinOnAnIncludedMirrorKeepsThePlanNumber() throws {
        // Cursor Individual lists "Included usage" (the plan window in dollars) before on-demand: the old pin showed it.
        var individual = Self.cursor
        individual.credits.insert(UsageCredits(id: "plan", title: "Included usage", used: 0.6, limit: 20, role: .includedMirror), at: 0)
        let context = Self.context([(individual, "Cursor", 1_800)])
        let reading = try #require(context.reading(.spend("cursor")))
        #expect(reading.entry.limit.sourceKey == "plan")
        #expect(reading.percent == 3)
        // Not unambiguous as a cap pin: kept as stored.
        #expect(MenuBarSource.spend("cursor").concretized(["cursor": individual]) == .spend("cursor"))
    }

    /// The mirror pin keeps the plan number even when Automatic would show something else: a Grok Bot period of five
    /// hours or less is a session.
    @Test func firstCreditPinOnAnIncludedMirrorIgnoresAShortGrokBot() throws {
        var individual = Self.cursor
        individual.credits.insert(UsageCredits(id: "plan", title: "Included usage", used: 0.6, limit: 20, role: .includedMirror), at: 0)
        individual.windows[2].kind = .session
        #expect(LimitSelection.main(in: individual, pick: nil).sourceKey == "grok-bot")
        let reading = try #require(Self.context([(individual, "Cursor", 1_800)]).reading(.spend("cursor")))
        #expect(reading.entry.limit.sourceKey == "plan")
        #expect(reading.percent == 3)
    }

    /// VoiceOver never says 100 percent below a measured 100.
    @Test func accessibilityLabelNeverRoundsUpToFull() throws {
        var claude = Self.claude
        claude.windows[0].usedPercent = 99.6
        let reading = try #require(Self.context([(claude, "Claude", 1_800)]).reading(.window("claude", windowID: "five_hour")))
        #expect(reading.accessibilityLabel(now: Self.now).contains("99 percent used"))
    }

    // MARK: Highest usage

    @Test func highestUsageTakesTheHighestCurrentCountedWindow() throws {
        let context = Self.context(Self.both)
        let reading = try #require(context.reading(.worst))
        // Cursor Auto (70%) is a breakdown and the budget is no window: Claude Session (40%) is the highest.
        #expect(reading.entry.limit.title == "Claude · Session")
        #expect(reading.basis == .highestUsage)
        #expect(reading.heading == "Highest usage")
        #expect(reading.mark == .plain)
        // An excluded window no longer counts.
        let excluded = Self.context(Self.both, excluded: ["claude/five_hour"])
        #expect(excluded.reading(.worst)?.entry.limit.title == "Cursor · Grok Bot")
    }

    @Test func highestUsageSkipsStaleReadingsAndShowsADashWithoutAny() {
        // Claude went stale an hour ago; Cursor is current.
        let mixed = Self.context([(Self.claude, "Claude", -3_600), (Self.cursor, "Cursor", 1_800)])
        #expect(mixed.reading(.worst)?.entry.limit.title == "Cursor · Grok Bot")
        let stale = Self.context(Self.both, at: Self.now.addingTimeInterval(3_600))
        #expect(stale.reading(.worst) == nil)
        #expect(stale.reading(.mostAtRisk) == nil)
    }

    // MARK: Most at risk

    @Test func mostAtRiskFollowsTheRankingThenTheHighestReading() throws {
        var full = Self.cursor
        full.windows[2].usedPercent = 100
        let ranked = Self.context([(Self.claude, "Claude", 1_800), (full, "Cursor", 1_800)], excluded: ["cursor/grok-bot"])
        let top = try #require(ranked.reading(.mostAtRisk))
        // Exclusions are for Highest usage only.
        #expect(top.entry.limit.title == "Cursor · Grok Bot")
        #expect(top.heading == "Most at risk")
        #expect(top.mark == .reached)

        // Nothing has a prediction: the clearly named highest current reading, exclusions ignored and capped budgets
        // counted like in the ranking (Cursor on-demand 50% over Claude Session 40%).
        let unassessed = Self.context(Self.both, excluded: ["claude/five_hour"])
        let fallback = try #require(unassessed.reading(.mostAtRisk))
        #expect(fallback.basis == .highestReading)
        #expect(fallback.heading == "Highest reading")
        #expect(fallback.entry.limit.title == "Cursor · On-demand")
        var claudeFirst = Self.claude
        claudeFirst.windows[0].usedPercent = 60
        let windowFirst = Self.context([(claudeFirst, "Claude", 1_800), (Self.cursor, "Cursor", 1_800)])
        #expect(windowFirst.reading(.mostAtRisk)?.entry.limit.title == "Claude · Session")
        // A budget alone is a reading, not a dash; Highest usage still takes windows only.
        var budgetOnly = Self.cursor
        budgetOnly.windows = []
        let onlyBudget = Self.context([(budgetOnly, "Cursor", 1_800)])
        #expect(onlyBudget.reading(.mostAtRisk)?.entry.limit.title == "Cursor · On-demand")
        #expect(onlyBudget.reading(.worst) == nil)
    }

    // MARK: Follow main and fixed choices

    @Test func followMainTracksTheCardsMainBar() {
        #expect(Self.context(Self.both).reading(.followMain("cursor"))?.entry.limit.title == "Cursor · Included total")
        let picked = Self.context(Self.both, picks: ["cursor": "grok-bot"])
        #expect(picked.reading(.followMain("cursor"))?.entry.limit.title == "Cursor · Grok Bot")
        // A picked budget is followed as well.
        let budget = Self.context(Self.both, picks: ["cursor": LimitSelection.budgetKey("on-demand")])
        #expect(budget.reading(.followMain("cursor"))?.entry.limit.title == "Cursor · On-demand")
        // A pick the reading lacks falls back to Automatic, like the card.
        let missing = Self.context(Self.both, picks: ["claude": "seven_day_opus"])
        #expect(missing.reading(.followMain("claude"))?.entry.limit.title == "Claude · Session")
    }

    @Test func staleFixedChoiceShowsItsLastReadingWithAClock() throws {
        let context = Self.context([(Self.claude, "Claude", 1_800), (Self.cursor, "Cursor", -60)])
        let grok = try #require(context.reading(.window("cursor", windowID: "grok-bot")))
        #expect(grok.percent == 31)
        #expect(!grok.isCurrent)
        #expect(grok.mark == .lastRead)
        #expect(grok.basis == .selected)
        #expect(grok.heading == nil)
        let label = grok.accessibilityLabel(now: Self.now, locale: Locale(identifier: "en_US_POSIX"))
        #expect(label.hasPrefix("Cursor · Grok Bot, 31 percent used, last reading, not current, measured"))
        #expect(label.contains("resets in 3 days"))
        // Follow main of a stale instance is a fixed choice too.
        #expect(context.reading(.followMain("cursor"))?.mark == .lastRead)
    }

    @Test func disabledSourcesSupplyNothing() {
        // Cursor is still in the frame but no longer shown (turned off in Settings): no cached value anywhere.
        let context = Self.context(Self.both, shown: ["claude"])
        #expect(context.reading(.window("cursor", windowID: "grok-bot")) == nil)
        #expect(context.reading(.followMain("cursor")) == nil)
        #expect(context.reading(.budget("cursor", creditID: "on-demand")) == nil)
        #expect(context.reading(.provider("cursor", secondary: false)) == nil)
        #expect(context.reading(.worst)?.entry.id.instanceID == "claude")
        // A window the provider stopped reporting is a dash, not another window.
        #expect(Self.context(Self.both).reading(.window("claude", windowID: "seven_day_opus")) == nil)
    }

    @Test func optionsListEveryLimitAndKeepASavedMissingChoice() {
        let context = Self.context(Self.both, shown: ["cursor"])
        let saved: [MenuBarSource] = [.window("claude", windowID: "five_hour"), .spend("cursor")]
        let options = context.options(keeping: saved)
        let labels = options.map { $0.label }
        #expect(Array(labels.prefix(3)) == ["Highest usage", "Most at risk", "Cursor · Follow main bar"])
        #expect(labels.contains("Cursor · Auto"))
        #expect(options.contains { $0.source == .budget("cursor", creditID: "on-demand") && $0.label == "Cursor · On-demand (budget)" })
        // Saved choices stay selectable: a disabled one says so, a legacy one names what it shows.
        #expect(options.contains { $0.source == .window("claude", windowID: "five_hour") && $0.label == "claude · not available now" })
        #expect(options.contains { $0.source == .spend("cursor") && $0.label == "Cursor · On-demand" })
        // Every source is listed once.
        #expect(Set(options.map { $0.source }).count == options.count)
    }

    @Test func mainChoicesListWindowsThenCappedBudgets() {
        let choices = LimitSelection.mainChoices(in: Self.cursor)
        #expect(choices.map { $0.key } == ["plan", "auto", "grok-bot", "credit:on-demand"])
        #expect(choices.last?.title == "On-demand (budget)")
        #expect(LimitSelection.mainChoices(in: Self.claude).map { $0.key } == ["five_hour", "seven_day"])
    }

    // MARK: Windows sharing an id

    /// Codex primary and secondary without a length both arrive as "session", with different resets.
    static let codexPair = UsageSnapshot(provider: .codex, account: "a", plan: "Plus",
                                         windows: [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 10,
                                                               resetsAt: now.addingTimeInterval(4 * 3_600)),
                                                   UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 60,
                                                               resetsAt: now.addingTimeInterval(3 * 86_400))],
                                         fetchedAt: now, deviceName: "Mac")

    /// Two limits with the history's keys in cards, picks, the menu bar and the dashboard focus; a pick or pin saved as
    /// "session" before is the first window, the one Automatic shows.
    @Test func windowsSharingAnIDStayTwoLimits() {
        let snapshot = Self.codexPair
        let keys: [String] = ["session#reset1of2", "session#reset2of2"]
        #expect(LimitSelection.windowKeys(snapshot) == keys)
        let frame = Self.frame([(snapshot, "Codex", 1_800)])
        #expect(frame.limits.map { $0.sourceKey } == keys)
        #expect(frame.limits.allSatisfy { $0.sourceKey == $0.id.sourceID })
        let entries = frame.limits.map { DisplayFrame.Entry($0, at: Self.now) }
        for pick in [nil, "session"] as [String?] {
            let layout = LimitSelection.layout(snapshot, entries: entries, pick: pick, expanded: false)
            #expect(layout.main?.limit.sourceKey == "session#reset1of2")
            #expect(layout.unavailablePick == nil)
            #expect(layout.cards.map { $0.limit.sourceKey } == ["session#reset2of2"] as [String])
        }
        let picked = LimitSelection.layout(snapshot, entries: entries, pick: "session#reset2of2", expanded: true)
        #expect(picked.main?.limit.used == 60)
        #expect(picked.cards.map { $0.limit.sourceKey } == ["session#reset1of2"] as [String])
        #expect(LimitSelection.mainChoices(in: snapshot).map { $0.key } == keys)
        // In the provider's other order, "session" still means the first window, as Automatic does.
        var swapped = snapshot
        swapped.windows.reverse()
        #expect(LimitSelection.main(in: swapped, pick: "session") == LimitSelection.Main(sourceKey: "session#reset2of2", unavailablePick: nil))
        #expect(LimitSelection.main(in: swapped, pick: nil) == LimitSelection.Main(sourceKey: "session#reset2of2", unavailablePick: nil))
        // Menu bar: each window by its key, a legacy pin on the first, Follow main on the pick, distinct options.
        let context = Self.context([(snapshot, "Codex", 1_800)], picks: ["codex": "session#reset2of2"])
        #expect(context.reading(.window("codex", windowID: "session#reset2of2"))?.percent == 60)
        #expect(context.reading(.window("codex", windowID: "session"))?.percent == 10)
        #expect(context.reading(.followMain("codex"))?.percent == 60)
        let options = context.options()
        #expect(options.contains { $0.source == .window("codex", windowID: "session#reset1of2") })
        #expect(options.contains { $0.source == .window("codex", windowID: "session#reset2of2") })
        #expect(Set(options.map { $0.source }).count == options.count)
    }

    /// An exclusion saved as "codex/session" before the two windows got their own keys still leaves both out, and
    /// counting one of them again keeps the other out.
    @Test func plainExclusionCoversWindowsSharingItsID() {
        let pair: [(UsageSnapshot, String, TimeInterval)] = [(Self.codexPair, "Codex", 1_800), (Self.claude, "Claude", 1_800)]
        #expect(Self.context(pair).reading(.worst)?.percent == 60)
        let legacy: Set<String> = ["codex/session"]
        // Both Codex windows (10%, 60%) are out: Claude Session (40%) is the highest.
        #expect(Self.context(pair, excluded: legacy).reading(.worst)?.entry.limit.title == "Claude · Session")
        let keys = LimitSelection.windowKeys(Self.codexPair)
        for key in keys {
            #expect(MenuBarPreferences.excludes(legacy, instanceID: "codex", windowKey: key))
        }
        #expect(!MenuBarPreferences.excludes(legacy, instanceID: "claude", windowKey: "five_hour"))
        let counted = MenuBarPreferences.excluding(legacy, instanceID: "codex", windowKey: "session#reset2of2",
                                                   counted: true, windowKeys: keys)
        #expect(counted == ["codex/session#reset1of2"] as Set<String>)
        #expect(Self.context(pair, excluded: counted).reading(.worst)?.percent == 60)
        let off = MenuBarPreferences.excluding(counted, instanceID: "codex", windowKey: "session#reset2of2",
                                               counted: false, windowKeys: keys)
        #expect(off == ["codex/session#reset1of2", "codex/session#reset2of2"] as Set<String>)
        // A plain window id is its own key.
        #expect(MenuBarPreferences.excluding(["claude/five_hour"], instanceID: "claude", windowKey: "five_hour",
                                             counted: true, windowKeys: ["five_hour", "seven_day"]).isEmpty)
    }

    /// A pin saved as "session" before Codex windows shared it selects the first window's option, not a twin of it;
    /// the option keeps the distinct key, so a bar pinned from it later stays on that window. The picks resolve to the
    /// first window's key, so pickers show the saved choice rather than Automatic.
    @Test func aPinSavedByASharedIDIsTheFirstWindowsOption() {
        let context = Self.context([(Self.codexPair, "Codex", 1_800)])
        let legacy = MenuBarSource.window("codex", windowID: "session")
        let first = MenuBarSource.window("codex", windowID: "session#reset1of2")
        let expected: [MenuBarSource] = [.followMain("codex"), first, .window("codex", windowID: "session#reset2of2")]
        #expect(context.listed(legacy) == first)
        #expect(context.listed(first) == first)
        // Old and new pins of the same window, in either order: one option each, no two labels alike.
        for saved in [[legacy], [legacy, first], [first, legacy]] {
            let options = context.options(keeping: saved).filter { $0.source.instanceID == "codex" }
            #expect(options.map { $0.source } == expected)
            #expect(Set(options.map { $0.label }).count == options.count)
        }
        // The option's key holds its window when the windows come in the other order; the plain id reads the first.
        let reversed = UsageSnapshot(provider: .codex, account: "a", plan: "Plus", windows: Self.codexPair.windows.reversed(),
                                     fetchedAt: Self.now, deviceName: "Mac")
        let later = Self.context([(reversed, "Codex", 1_800)])
        #expect(context.reading(first)?.entry.limit.used == 10)
        #expect(later.reading(first)?.entry.limit.used == 10)
        #expect(later.reading(legacy)?.entry.limit.used == 60)
        #expect(context.reading(legacy)?.entry.limit.sourceKey == "session#reset1of2")
        let keys = LimitSelection.windowKeys(Self.codexPair)
        #expect(LimitSelection.resolve("session", among: keys) == "session#reset1of2")
        #expect(LimitSelection.main(in: Self.codexPair, pick: "session").unavailablePick == nil)
    }

    /// Two windows sharing an id and title read apart everywhere their titles go: the frame (cards, pickers, menu bar,
    /// VoiceOver), menu bar options and main bar choices. By reset when ranked by it, else by rank.
    @Test func windowsSharingATitleReadApart() {
        let snapshot = Self.codexPair
        let resets = snapshot.windows.map { $0.resetsAt!.resetClockLabel(now: snapshot.fetchedAt) }
        let titles: [String] = ["Session (resets \(resets[0]))", "Session (resets \(resets[1]))"]
        #expect(LimitSelection.windowTitles(snapshot) == titles)
        #expect(Self.frame([(snapshot, "Codex", 1_800)]).limits.map { $0.title } == titles.map { "Codex · \($0)" })
        #expect(LimitSelection.mainChoices(in: snapshot).map { $0.title } == titles)
        let context = Self.context([(snapshot, "Codex", 1_800)])
        let labels = context.options().filter { $0.source.instanceID == "codex" }.map { $0.label }
        #expect(Set(labels).count == labels.count)
        let label = context.reading(.window("codex", windowID: "session#reset2of2"))?.accessibilityLabel(now: Self.now)
        #expect(label?.hasPrefix("Codex · \(titles[1])") == true)
        // Resets that cannot tell them apart: by rank.
        var ambiguous = snapshot
        ambiguous.windows = ambiguous.windows.map { var w = $0; w.resetsAt = nil; return w }
        #expect(LimitSelection.windowTitles(ambiguous) == ["Session 1", "Session 2"] as [String])
        // Resets an hour apart across the autumn clock change (02:30 CEST, then 02:30 CET): by rank.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Prague")!
        var autumn = snapshot
        autumn.fetchedAt = Date(timeIntervalSince1970: 1_792_886_400) // 2026-10-25 00:00 UTC
        autumn.windows[0].resetsAt = Date(timeIntervalSince1970: 1_792_888_200) // 00:30 UTC, 02:30 CEST
        autumn.windows[1].resetsAt = Date(timeIntervalSince1970: 1_792_891_800) // 01:30 UTC, 02:30 CET
        let wallClock = autumn.windows.map { $0.resetsAt!.resetClockLabel(now: autumn.fetchedAt, calendar: calendar) }
        #expect(wallClock[0] == wallClock[1])
        #expect(LimitSelection.windowKeys(autumn) == ["session#reset1of2", "session#reset2of2"] as [String])
        #expect(LimitSelection.windowTitles(autumn, calendar: calendar) == ["Session 1", "Session 2"] as [String])
        // A plain id keeps its title.
        #expect(LimitSelection.windowTitles(Self.claude) == ["Session", "Weekly"] as [String])
        #expect(LimitSelection.rank("session#reset2of2") == 2)
        #expect(LimitSelection.rank("session") == nil)
    }
}
