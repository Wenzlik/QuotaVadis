import Foundation

/// Which limit a card shows as its main bar, and which secondary limits it shows (Docs/redesign-astra-6.3.md §3.2).
/// Independent of view density: the same answer for every surface.
public enum LimitSelection {
    public struct Main: Sendable, Hashable {
        /// The window (or capped credit line) shown as the main bar; nil without any limit.
        public var sourceKey: String?
        /// The saved pick when the snapshot does not report it now ("Showing Weekly · Session unavailable"). The pick
        /// itself stays saved and wins again as soon as it returns.
        public var unavailablePick: String?
    }

    /// A capped budget's key among picks, cards and dashboard focus: "credit:<id>", as its `LimitID.sourceID`. A
    /// budget never shares a key with a window of the same id (Codex "monthly" window and "monthly" credits).
    public static func budgetKey(_ creditID: String) -> String { "credit:" + creditID }

    /// Independent capped budgets of `snapshot`, the same set the assessment ranks (`kind == .budget`): never a
    /// balance, an included mirror or an uncapped meter. Keyed by `budgetKey`.
    static func budgets(in snapshot: UsageSnapshot) -> [String] {
        UsageHistory.creditSeries(of: snapshot).filter { $0.credits.role == nil || $0.credits.role == .cappedBudget }
            .map { budgetKey($0.credits.id) }
    }

    /// Each window's key among picks, cards, focus and menu bar choices, in snapshot order: its `LimitID.sourceID`, the
    /// history key suffix. A unique id is its own key; windows sharing an id (Codex primary and secondary without a
    /// length, both "session") get the history's distinct keys ("session#reset1of2"), so no two limits share a key.
    public static func windowKeys(_ snapshot: UsageSnapshot) -> [String] {
        UsageHistory.keys(for: snapshot).map { String($0.dropFirst(snapshot.instanceID.count + 1)) }
    }

    /// Each window's title, in snapshot order. Windows sharing an id (Codex primary and secondary without a length, both
    /// "Session") are told apart as their keys are: by reset ("Session (resets 14:20)"), else by rank ("Session 2").
    /// Resets an hour apart across the autumn clock change read alike ("02:30" twice): those go by rank too.
    /// No " · " inside, so the limit stays the last part of "<account> · <limit>".
    public static func windowTitles(_ snapshot: UsageSnapshot, calendar: Calendar = .current) -> [String] {
        let keys = windowKeys(snapshot)
        let byReset = zip(snapshot.windows, keys).map { window, key -> String? in
            guard key.contains("#reset"), let reset = window.resetsAt else { return nil }
            return "\(window.title) (resets \(reset.resetClockLabel(now: snapshot.fetchedAt, calendar: calendar)))"
        }
        return zip(snapshot.windows, zip(keys, byReset)).map { window, pair in
            let (key, title) = pair
            guard let position = Self.rank(key) else { return window.title }
            if let title, byReset.filter({ $0 == title }).count == 1 { return title }
            return "\(window.title) \(position)"
        }
    }

    /// The rank in a shared id's key ("session#reset2of2" → 2); nil for a plain id.
    public static func rank(_ key: String) -> Int? {
        guard let suffix = key.split(separator: "#", maxSplits: 1).dropFirst().first else { return nil }
        return Int(suffix.drop { !$0.isNumber }.prefix { $0.isNumber })
    }

    /// `key` among `keys`: itself, or for a plain id saved before its window shared that id ("session") the first
    /// window with it, which is also the one Automatic shows.
    public static func resolve(_ key: String, among keys: [String]) -> String? {
        if keys.contains(key) { return key }
        guard !key.contains("#") else { return nil }
        return keys.first { $0.split(separator: "#", maxSplits: 1).first.map(String.init) == key }
    }

    /// The pick while reported (a window or an independent capped budget); otherwise Automatic: the session, then the
    /// first overview window, then the first capped budget when there are no windows. A pick equal to what Automatic
    /// shows is never reported as unavailable.
    public static func main(in snapshot: UsageSnapshot, pick: String?) -> Main {
        let capped = Self.budgets(in: snapshot), keys = Self.windowKeys(snapshot)
        if let pick, let key = Self.resolve(pick, among: keys + capped) {
            return Main(sourceKey: key, unavailablePick: nil)
        }
        let index = snapshot.windows.firstIndex { $0.kind == .session }
            ?? snapshot.overviewWindows.first.flatMap { snapshot.windows.firstIndex(of: $0) }
        let automatic = index.map { keys[$0] } ?? keys.first ?? capped.first
        return Main(sourceKey: automatic, unavailablePick: pick == automatic ? nil : pick)
    }

    /// Secondary cards: reached and likely first, then watch, then provider order (windows, then capped budgets);
    /// overview windows always qualify, a minor breakdown or a budget only at watch or worse. The first `visible` are
    /// shown by default, every reached or likely one in any case; `more` counts the rest ("+N more").
    public static func secondary(in snapshot: UsageSnapshot, main: String?, severity: (String) -> Severity?,
                                 visible: Int = 2) -> (shown: [String], more: Int) {
        let keys = Self.windowKeys(snapshot)
        let overview = Set(zip(snapshot.windows, keys).filter { snapshot.overviewWindows.contains($0.0) }.map { $0.1 })
        var seen: Set<String> = []
        let candidates = (keys + Self.budgets(in: snapshot)).enumerated().filter { _, id in
            guard id != main, seen.insert(id).inserted else { return false }
            return overview.contains(id) || (severity(id) ?? .uncertain) >= .watch
        }
        func group(_ id: String) -> Int {
            switch severity(id) {
            case .reached?, .likely?: 0
            case .watch?: 1
            default: 2
            }
        }
        let ordered = candidates.sorted { a, b in
            let ga = group(a.element), gb = group(b.element)
            return ga != gb ? ga < gb : a.offset < b.offset
        }.map(\.element)
        let urgent = ordered.filter { group($0) == 0 }.count
        let count = min(ordered.count, max(visible, urgent))
        return (Array(ordered.prefix(count)), ordered.count - count)
    }
}

extension LimitSelection {
    /// One provider card of the panel: the main bar, the secondary cards in order and what stays behind "+N more".
    public struct Layout: Sendable, Hashable {
        public var main: DisplayFrame.Entry?
        /// The saved pick this snapshot does not report ("Showing Weekly · Grok Bot unavailable").
        public var unavailablePick: String?
        public var cards: [DisplayFrame.Entry]
        public var more: Int
    }

    /// `entries`: this instance's limits at the viewing instant. Expanded shows every limit, minor breakdowns included,
    /// in `secondary` order first; collapsed shows the first pair (topped up with the remaining windows in provider
    /// order) plus every reached or likely one, and counts the rest. `keeping` (source keys, the limits the status
    /// item shows) is never left behind "+N more", so opening the panel can outline it in place (§3.3).
    public static func layout(_ snapshot: UsageSnapshot, entries: [DisplayFrame.Entry], pick: String?,
                              expanded: Bool, keeping kept: Set<String> = []) -> Layout {
        let byKey = Dictionary(entries.map { ($0.limit.sourceKey, $0) }, uniquingKeysWith: { first, _ in first })
        let main = Self.main(in: snapshot, pick: pick)
        let secondary = Self.secondary(in: snapshot, main: main.sourceKey, severity: { byKey[$0]?.severity },
                                       visible: expanded ? .max : 2)
        var keys = secondary.shown
        var rest = entries.map(\.limit.sourceKey).filter { $0 != main.sourceKey && !keys.contains($0) }
        // The pair is filled in provider order with useful sublimits (§3.2): Grok Bot as main leaves Included total
        // and Auto side by side rather than one wide card and "+1 more".
        // Only windows top up: a quiet budget still waits for watch.
        let windows = Set(Self.windowKeys(snapshot))
        let fill = expanded ? rest : Array(rest.filter { windows.contains($0) }.prefix(max(0, 2 - keys.count)))
        keys += fill
        rest.removeAll { fill.contains($0) }
        keys += rest.filter { kept.contains($0) }
        rest.removeAll { kept.contains($0) }
        return Layout(main: main.sourceKey.flatMap { byKey[$0] }, unavailablePick: main.unavailablePick,
                      cards: keys.compactMap { byKey[$0] }, more: rest.count)
    }

    /// `layout` keeping the limits the status item shows, by id: the one rule for a card, a line and a summary jump.
    public static func layout(_ snapshot: UsageSnapshot, entries: [DisplayFrame.Entry], pick: String?, expanded: Bool,
                              menuBarSources: Set<LimitID>) -> Layout {
        layout(snapshot, entries: entries, pick: pick, expanded: expanded,
               keeping: Set(entries.filter { menuBarSources.contains($0.id) }.map(\.limit.sourceKey)))
    }

    /// One account as lines (Simple): its main limit, then the other limits that may not be missed.
    public struct Lines: Sendable, Hashable {
        public var layout: Layout
        public var extras: [DisplayFrame.Entry]
        public var main: DisplayFrame.Entry? { layout.main }
    }

    /// The card's own main limit and, of its small cards, every reached or likely one and whatever the status item shows.
    /// The main limit is never repeated.
    public static func lines(_ snapshot: UsageSnapshot, entries: [DisplayFrame.Entry], pick: String?,
                             menuBarSources: Set<LimitID> = []) -> Lines {
        let layout = Self.layout(snapshot, entries: entries, pick: pick, expanded: false, menuBarSources: menuBarSources)
        let extras = layout.cards.filter {
            $0.id != layout.main?.id && ($0.severity == .reached || $0.severity == .likely || menuBarSources.contains($0.id))
        }
        return Lines(layout: layout, extras: extras)
    }
}
