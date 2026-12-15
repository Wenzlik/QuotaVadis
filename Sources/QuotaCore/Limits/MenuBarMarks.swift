import Foundation

/// Which limit cards of the Mac panel carry the "Shown in the menu bar" mark.
public enum MenuBarMarks {
    /// `sources`: the limits the status item shows now. `listed`: the limit cards the panel draws (`Layout.cardIDs` of
    /// every account drawn as a card; not collapsed or Simple lines, not Most at risk).
    ///
    /// The mark only tells cards apart: the listed sources are marked while at least one card is not a source. When the
    /// menu bar covers every card, or none, nothing is marked. Identity is the `LimitID`, so two accounts with the same
    /// source key stay separate. This is the only place that decides it; views just draw the result.
    public static func marked(sources: Set<LimitID>, listed: some Collection<LimitID>) -> Set<LimitID> {
        let listed = Set(listed)
        return listed.isSubset(of: sources) ? [] : sources.intersection(listed)
    }
}

extension LimitSelection.Layout {
    /// The limits the card draws, main bar first: `ProviderSection` renders exactly these entries.
    public var cardIDs: [LimitID] { ([main].compactMap { $0 } + cards).map { $0.id } }
}
