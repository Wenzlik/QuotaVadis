import Foundation
import Testing
@testable import QuotaCore

/// What the Mac panel draws per account and what its clicks change (`PanelCard`), and the lines of Simple.
@Suite struct PanelCardTests {
    typealias K = AssessmentTestKit

    // MARK: Form

    @Test func standardForms() {
        func form(_ expanded: Bool, _ collapsed: Bool, _ loading: Bool) -> PanelCard.Form {
            PanelCard.form(density: .standard, expanded: expanded, collapsed: collapsed, loading: loading)
        }
        #expect(form(false, false, false) == .face)
        #expect(form(true, false, false) == .detail)
        // Collapsed wins over an open detail and over the first read.
        for expanded in [false, true] {
            for loading in [false, true] {
                #expect(form(expanded, true, loading) == .line(extras: false))
            }
            // Loading beats a detail left open.
            #expect(form(expanded, false, true) == .loading)
        }
    }

    @Test func simpleForms() {
        // `collapsed` belongs to Standard: Simple never reads it.
        for collapsed in [false, true] {
            func form(_ expanded: Bool, _ loading: Bool) -> PanelCard.Form {
                PanelCard.form(density: .simple, expanded: expanded, collapsed: collapsed, loading: loading)
            }
            #expect(form(false, false) == .line(extras: true))
            // Also a failed or unavailable account, which is never loading.
            #expect(form(true, false) == .detail)
            #expect(form(false, true) == .line(extras: true))
            #expect(form(true, true) == .line(extras: true))
        }
    }

    // MARK: Clicks

    @Test func standardLineReturnsTheCardAsItWasLeft() {
        var expanded: Set<String> = ["codex"], collapsed: Set<String> = ["codex", "cursor"]
        PanelCard.openLine("codex", density: .standard, expanded: &expanded, collapsed: &collapsed)
        #expect(collapsed == ["cursor"] as Set<String>)
        #expect(expanded == ["codex"] as Set<String>)
        PanelCard.openLine("cursor", density: .standard, expanded: &expanded, collapsed: &collapsed)
        #expect(collapsed.isEmpty)
        #expect(expanded == ["codex"] as Set<String>)
    }

    @Test func simpleLineOpensTheDetailAndKeepsStandardsChoice() {
        var expanded: Set<String> = [], collapsed: Set<String> = ["codex"]
        PanelCard.openLine("codex", density: .simple, expanded: &expanded, collapsed: &collapsed)
        #expect(expanded == ["codex"] as Set<String>)
        #expect(collapsed == ["codex"] as Set<String>)
        #expect(PanelCard.form(density: .simple, expanded: expanded.contains("codex"), collapsed: collapsed.contains("codex"),
                               loading: false) == .detail)
    }

    @Test func revealInStandard() {
        func reveal(onFace: Bool, collapsed wasCollapsed: Bool) -> (expanded: Set<String>, collapsed: Set<String>) {
            var expanded: Set<String> = [], collapsed: Set<String> = wasCollapsed ? ["codex", "cursor"] : ["cursor"]
            PanelCard.reveal("codex", onFace: onFace, density: .standard, expanded: &expanded, collapsed: &collapsed)
            return (expanded, collapsed)
        }
        // On the face already: nothing opens needlessly.
        #expect(reveal(onFace: true, collapsed: false).expanded.isEmpty)
        #expect(reveal(onFace: false, collapsed: false).expanded == ["codex"] as Set<String>)
        let opened = reveal(onFace: true, collapsed: true)
        #expect(opened.expanded == ["codex"] as Set<String>)
        #expect(opened.collapsed == ["cursor"] as Set<String>)
    }

    @Test func revealInSimpleOpensTheDetail() {
        for onFace in [false, true] {
            var expanded: Set<String> = [], collapsed: Set<String> = ["codex"]
            PanelCard.reveal("codex", onFace: onFace, density: .simple, expanded: &expanded, collapsed: &collapsed)
            #expect(expanded == ["codex"] as Set<String>)
            #expect(collapsed == ["codex"] as Set<String>)
        }
    }

    // MARK: Controls

    @Test func inlineDetailNeverOpensAWindow() {
        #expect(PanelCard.control(inline: true, screen: true) == .disclosure)
        #expect(PanelCard.control(inline: true, screen: false) == .disclosure)
        #expect(PanelCard.control(inline: false, screen: true) == .screen)
        #expect(PanelCard.control(inline: false, screen: false) == PanelCard.Control.none)
    }

    @Test func detailsLabels() {
        #expect(PanelCard.detailsLabel(open: false, more: 0) == "Details")
        #expect(PanelCard.detailsLabel(open: false, more: 1) == "Details · 1 more limit")
        #expect(PanelCard.detailsLabel(open: false, more: 2) == "Details · 2 more limits")
        #expect(PanelCard.detailsLabel(open: true, more: 0) == "Hide details")
        #expect(PanelCard.detailsLabel(open: true, more: 2) == "Hide details")
    }

    // MARK: Content

    static func codex(resets: Int?, expiries: [Date] = []) -> UsageSnapshot {
        UsageSnapshot(provider: .codex, account: nil, plan: nil, windows: [],
                      credits: [UsageCredits(id: "balance", title: "Credit balance", used: 0, limit: 10, role: .balance),
                                UsageCredits(id: "monthly", title: "Monthly spend", used: 12, limit: 50),
                                UsageCredits(id: "plan", title: "Included usage", used: 8, limit: 20, role: .includedMirror),
                                UsageCredits(id: "none", title: "Included usage", used: 0, limit: 20, role: .includedMirror)],
                      resetCreditsAvailable: resets, resetCreditExpiries: expiries, fetchedAt: K.now, deviceName: "test")
    }

    static func content(_ snapshot: UsageSnapshot?, inline: Bool = true, expanded: Bool) -> PanelCard.Content {
        PanelCard.content(snapshot, inline: inline, expanded: expanded, calendar: AssessmentFixtures.calendar,
                          locale: Locale(identifier: "en_GB"))
    }

    static func ids(_ content: PanelCard.Content) -> [String] { content.spend.map { $0.id } }

    static let expiries: [Date] = [AssessmentFixtures.date(2026, 12, 20, 12, 0), AssessmentFixtures.date(2027, 1, 3, 12, 0)]

    /// What Václav misses at a glance: the number of resets is on the closed card, and so is money spent.
    @Test func closedMacCardShowsTheResetsCount() {
        let closed = Self.content(Self.codex(resets: 2, expiries: Self.expiries), expanded: false)
        #expect(closed.resets == "2 limit resets available")
        #expect(closed.glance)
        #expect(closed.mainLeft)
        #expect(!closed.detailOpen)
        #expect(Self.ids(closed) == ["monthly"] as [String])
    }

    @Test func openMacCardAddsExpiriesAndZeroSpend() {
        let open = Self.content(Self.codex(resets: 2, expiries: Self.expiries), expanded: true)
        #expect(open.resets == "2 limit resets available · expire 20 Dec, 3 Jan")
        #expect(!open.glance)
        #expect(open.mainLeft)
        #expect(open.detailOpen)
        // An included plan is its window, open or closed.
        #expect(Self.ids(open) == ["monthly", "balance"] as [String])
    }

    @Test func resetsCountInWords() {
        #expect(Self.content(Self.codex(resets: 0), expanded: false).resets == "No limit resets available")
        #expect(Self.content(Self.codex(resets: 1), expanded: false).resets == "1 limit reset available")
        #expect(Self.content(Self.codex(resets: 1, expiries: [Self.expiries[0]]), expanded: true).resets
            == "1 limit reset available · expires 20 Dec")
        #expect(Self.content(Self.codex(resets: nil, expiries: Self.expiries), expanded: true).resets == nil)
    }

    /// The iPhone's card is unchanged: full limits, paid spend, no resets line, whether "+N more" is open or not.
    @Test func cardWithoutAnInlineDetailIsUnchanged() {
        for expanded in [false, true] {
            let phone = Self.content(Self.codex(resets: 2, expiries: Self.expiries), inline: false, expanded: expanded)
            #expect(phone.resets == nil)
            #expect(!phone.glance)
            #expect(!phone.mainLeft)
            #expect(!phone.detailOpen)
            #expect(Self.ids(phone) == ["monthly"] as [String])
        }
    }

    /// A failed account without a reading still opens: its detail has the last error and the links.
    @Test func contentWithoutAReading() {
        let open = Self.content(nil, expanded: true)
        #expect(open.detailOpen)
        #expect(open.spend.isEmpty)
        #expect(open.resets == nil)
    }

    // MARK: Simple's lines

    /// Cursor's three windows (Included total, Auto, Grok Bot) in given states.
    static func cursor(plan: Severity = .within, auto: Severity = .within, grok: Severity = .within) -> [DisplayFrame.Entry] {
        [K.entry("plan", used: 40, severity: plan), K.entry("auto", used: 41, severity: auto, breakdown: true),
         K.entry("grok-bot", used: 42, severity: grok)].map { DisplayFrame.Entry($0, at: K.now) }
    }

    static func lines(_ entries: [DisplayFrame.Entry], pick: String? = "grok-bot", sources: Set<String> = []) -> LimitSelection.Lines {
        LimitSelection.lines(PanelFrameTests.cursor, entries: entries, pick: pick,
                             menuBarSources: Set(entries.filter { sources.contains($0.limit.sourceKey) }.map { $0.id }))
    }

    static func keys(_ lines: LimitSelection.Lines) -> [String] { lines.extras.map { $0.limit.sourceKey } }

    @Test func quietAccountIsOneLine() {
        let lines = Self.lines(Self.cursor())
        #expect(lines.main?.limit.sourceKey == "grok-bot")
        #expect(lines.extras.isEmpty)
        // Watch is not urgent enough for a line of its own.
        #expect(Self.lines(Self.cursor(plan: .watch)).extras.isEmpty)
    }

    @Test func likelyAndReachedLimitsGetTheirOwnLine() {
        #expect(Self.keys(Self.lines(Self.cursor(plan: .likely))) == ["plan"] as [String])
        #expect(Self.keys(Self.lines(Self.cursor(plan: .likely, auto: .reached))) == ["plan", "auto"] as [String])
    }

    @Test func menuBarSourceGetsALine() {
        #expect(Self.keys(Self.lines(Self.cursor(), sources: ["auto"])) == ["auto"] as [String])
    }

    @Test func mainLimitIsNeverAnExtraLine() {
        let lines = Self.lines(Self.cursor(grok: .reached), sources: ["grok-bot"])
        #expect(lines.main?.limit.sourceKey == "grok-bot")
        #expect(lines.extras.isEmpty)
    }

    /// A missing pick stays known to the line, which shows another limit in its place.
    @Test func missingPickIsReported() {
        let lines = Self.lines(Self.cursor(), pick: "gone")
        #expect(lines.main != nil)
        #expect(lines.layout.unavailablePick == "gone")
    }

    /// The card and the jump keep a status item's limit on the face by the same rule.
    @Test func faceKeepsTheMenuBarSource() {
        var snapshot = PanelFrameTests.cursor
        snapshot.windows.append(UsageWindow(id: "api", kind: .model, title: "Other models", usedPercent: 2,
                                            resetsAt: K.now.addingTimeInterval(86_400), prominent: false, windowSeconds: 30 * 86_400))
        let entries = Self.cursor() + [DisplayFrame.Entry(K.entry("api", used: 2, severity: .within, breakdown: true), at: K.now)]
        let sources = Set(entries.filter { $0.limit.sourceKey == "api" }.map { $0.id })
        let plain = LimitSelection.layout(snapshot, entries: entries, pick: nil, expanded: false, menuBarSources: [])
        let hidden = plain.cards.map { $0.limit.sourceKey }
        #expect(hidden == ["grok-bot", "auto"] as [String])
        let kept = LimitSelection.layout(snapshot, entries: entries, pick: nil, expanded: false, menuBarSources: sources)
        let shown = kept.cards.map { $0.limit.sourceKey }
        #expect(shown == ["grok-bot", "auto", "api"] as [String])
    }
}
