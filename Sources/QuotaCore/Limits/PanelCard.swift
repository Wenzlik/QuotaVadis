import Foundation

/// What the Mac panel draws for one account, and what a click on it changes. Presentation only: nothing here is stored
/// beyond the panel's existing sets (`expanded` = the inline detail is open, `collapsed` = `CollapsedCards`), and the
/// frame, alerts, menu bar and widgets never read it.
public enum PanelCard {
    public enum Form: Sendable, Hashable {
        /// One line (`CollapsedProviderRow`), with lines for its other urgent limits or without.
        case line(extras: Bool)
        /// The first read is on its way: a card with a spinner.
        case loading
        /// The card with its inline detail open.
        case detail
        /// The card at a glance.
        case face
    }

    /// `loading`: no state yet and a refresh is running, so an account that failed is never loading. The first rule
    /// that applies wins; a collapsed card counts in Standard only.
    public static func form(density: PanelDensity, expanded: Bool, collapsed: Bool, loading: Bool) -> Form {
        if density == .standard, collapsed { return .line(extras: false) }
        if loading { return density == .simple ? .line(extras: true) : .loading }
        if expanded { return .detail }
        return density == .simple ? .line(extras: true) : .face
    }

    /// A click on an account's line. Standard un-collapses the card, which returns as it was left; Simple opens the card
    /// with its detail and leaves `collapsed` to Standard.
    public static func openLine(_ id: String, density: PanelDensity, expanded: inout Set<String>, collapsed: inout Set<String>) {
        switch density {
        case .standard: CollapsedCards.toggle(id, in: &collapsed)
        case .simple: CollapsedCards.toggle(id, in: &expanded)
        }
    }

    /// Makes a limit of `id` visible for a summary jump. `onFace`: the closed card shows that limit.
    public static func reveal(_ id: String, onFace: Bool, density: PanelDensity, expanded: inout Set<String>,
                              collapsed: inout Set<String>) {
        switch density {
        case .standard:
            let wasCollapsed = collapsed.remove(id) != nil
            if wasCollapsed || !onFace { expanded.insert(id) }
        case .simple: expanded.insert(id)
        }
    }

    /// What a card's header chevron and footer do.
    public enum Control: Sendable, Hashable {
        /// Open and close the inline detail (Mac).
        case disclosure
        /// Push the detail screen (iPhone).
        case screen
        case none
    }

    /// An inline detail wins: with one, no primary click leaves the panel.
    public static func control(inline: Bool, screen: Bool) -> Control {
        inline ? .disclosure : screen ? .screen : .none
    }

    /// The footer control: "Details", "Details · 2 more limits", "Hide details".
    public static func detailsLabel(open: Bool, more: Int) -> String {
        if open { return "Hide details" }
        return more > 0 ? "Details · \(more) more \(more == 1 ? "limit" : "limits")" : "Details"
    }

    public struct Content: Sendable, Hashable {
        public var detailOpen: Bool
        /// Limits draw `LimitPresentation.Glance` instead of their full text.
        public var glance: Bool
        /// The main bar says "54% used · 46% left" for every live reading, at a glance and in full: opening the detail
        /// never takes away what the closed card shows. Without an inline detail only a warning says what is left.
        public var mainLeft: Bool
        /// Spend lines, money spent first.
        public var spend: [UsageCredits]
        /// "2 limit resets available", with their expiries while the detail is open and no grant lists them.
        public var resets: String?
        /// Promotions, the week's breakdown and reset grants, only while the detail is open.
        public var blocks: [DetailBlock]
    }

    /// The only gate on what a card shows besides its limits. Money spent and the number of resets left are visible open
    /// or closed; lines without spend and the expiries only open. An included plan is its window, never a spend line.
    /// Without an inline detail (iPhone) a card has no resets line: the detail screen has it.
    public static func content(_ snapshot: UsageSnapshot?, inline: Bool, expanded: Bool, now: Date = .now, calendar: Calendar = .current,
                               locale: Locale = AppLocale.current) -> Content {
        let open = inline && expanded
        let credits = (snapshot?.credits ?? []).filter { $0.role != .includedMirror }
        return Content(detailOpen: open, glance: inline && !expanded, mainLeft: inline,
                       spend: credits.filter { $0.used > 0 } + (open ? credits.filter { $0.used == 0 } : []),
                       resets: inline ? snapshot.flatMap { resets($0, expiries: open, calendar: calendar, locale: locale) } : nil,
                       blocks: open ? snapshot?.detailBlocks(now: now, calendar: calendar, locale: locale) ?? [] : [])
    }

    private static func resets(_ snapshot: UsageSnapshot, expiries: Bool, calendar: Calendar, locale: Locale) -> String? {
        guard let count = snapshot.resetCreditsAvailable else { return nil }
        let text = "\(count > 0 ? "\(count)" : "No") limit \(count == 1 ? "reset" : "resets") available"
        let dates = snapshot.resetCreditExpiries
        // Grants with a detail of their own state their expiry there (`UsageSnapshot.detailBlocks`).
        guard expiries, !dates.isEmpty, (snapshot.resetGrants ?? []).isEmpty else { return text }
        return text + " · \(dates.count == 1 ? "expires" : "expire") "
            + dates.map { $0.dayLabel(calendar: calendar, locale: locale) }.joined(separator: ", ")
    }
}
