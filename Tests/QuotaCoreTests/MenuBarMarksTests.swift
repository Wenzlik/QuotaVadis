import Foundation
import Testing
@testable import QuotaCore

/// Which cards say "Shown in the menu bar": only while that tells one card from another.
@Suite struct MenuBarMarksTests {
    static func id(_ source: String, instance: String = "claude") -> LimitID {
        LimitID(deviceID: "mac", instanceID: instance, sourceID: source)
    }

    static let session = id("session"), weekly = id("weekly"), model = id("model")

    static func marked(_ sources: Set<LimitID>, _ listed: [LimitID]) -> Set<LimitID> {
        MenuBarMarks.marked(sources: sources, listed: listed)
    }

    @Test func noSourceMarksNothing() {
        #expect(Self.marked([], [Self.session, Self.weekly]).isEmpty)
        #expect(Self.marked([], []).isEmpty)
    }

    /// The report behind this rule: a bar per limit outlined every card.
    @Test func coveringEveryCardMarksNothing() {
        #expect(Self.marked([Self.session, Self.weekly], [Self.session, Self.weekly]).isEmpty)
        // Also with a source that has no card, such as a collapsed account's.
        #expect(Self.marked([Self.session, Self.weekly, Self.model], [Self.session, Self.weekly]).isEmpty)
    }

    @Test func subsetIsMarked() {
        let expected: Set<LimitID> = [Self.session, Self.model]
        #expect(Self.marked([Self.session, Self.model], [Self.session, Self.weekly, Self.model]) == expected)
    }

    @Test func sourcesWithoutACardAreIgnored() {
        let expected: Set<LimitID> = [Self.session]
        #expect(Self.marked([Self.session, Self.model], [Self.session, Self.weekly]) == expected)
        #expect(Self.marked([Self.model], [Self.session, Self.weekly]).isEmpty)
        // Every account is a line: no card to mark.
        #expect(Self.marked([Self.session], []).isEmpty)
    }

    @Test func oneAccountWithOneLimitIsNotMarked() {
        #expect(Self.marked([Self.session], [Self.session]).isEmpty)
    }

    /// Two Claude accounts report the same source key; only the one in the menu bar is marked.
    @Test func identityIsTheLimitNotItsSourceKey() {
        let other = Self.id("session", instance: "claude-2")
        let expected: Set<LimitID> = [Self.session]
        #expect(Self.marked([Self.session], [Self.session, other]) == expected)
        #expect(Self.marked([Self.session, other], [Self.session, other]).isEmpty)
    }

    /// One account, one bar, several limits, through the ids of the card's own layout.
    @Test func oneBarAmongTheCardsOfOneAccount() {
        let entries = PanelCardTests.cursor()
        let sources = Set(entries.map { $0.id }.filter { $0.sourceID == "grok-bot" })
        #expect(sources.count == 1)
        for expanded in [false, true] {
            let layout = LimitSelection.layout(PanelFrameTests.cursor, entries: entries, pick: "grok-bot", expanded: expanded,
                                               menuBarSources: sources)
            let listed = layout.cardIDs
            let drawn = listed.map { $0.sourceID }
            #expect(drawn == ["grok-bot", "plan", "auto"] as [String])
            #expect(MenuBarMarks.marked(sources: sources, listed: listed) == sources)
        }
    }

    @Test func layoutWithoutAMainBarListsItsCards() {
        let card = DisplayFrame.Entry(AssessmentTestKit.entry("auto", used: 41, severity: .within), at: AssessmentTestKit.now)
        let ids = LimitSelection.Layout(main: nil, unavailablePick: nil, cards: [card], more: 0).cardIDs
        #expect(ids == [card.id] as [LimitID])
    }
}
