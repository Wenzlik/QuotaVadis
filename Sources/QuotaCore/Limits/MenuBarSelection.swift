import Foundation

/// What the menu bar number (or one bar, in the bars style) represents (Docs/redesign-astra-6.3.md §3.3). Stored as
/// `storageKey` under the existing `menuBarSource` / `menuBarBarSources` defaults keys; the strings are a persistence
/// contract. An older build reads the new keys as Highest usage ("risk", "|budget|") or the first window ("|main").
public enum MenuBarSource: Hashable, Sendable {
    /// Highest usage: the highest current window after the user's exclusions. The default.
    case worst
    /// The top of the panel's ranking, falling back to the closest limit, then the highest current reading.
    case mostAtRisk
    /// Whatever an instance's card shows as its main bar (the saved pick, else Automatic).
    case followMain(String)
    /// Legacy: an instance's primary (session) or secondary (weekly/monthly) window, whichever it is now.
    case provider(String, secondary: Bool)
    /// Legacy: an instance's first credit line. Becomes `.budget` once that is unambiguous (`concretized`).
    case spend(String)
    /// One instance's capped budget by credit id.
    case budget(String, creditID: String)
    /// One instance's window by id (Cursor's Grok Bot, Claude's per-model weekly windows…).
    case window(String, windowID: String)

    public var storageKey: String {
        switch self {
        case .worst: "worst"
        case .mostAtRisk: "risk"
        case .followMain(let id): "\(id)|main"
        case .provider(let id, let secondary): "\(id)|\(secondary ? "secondary" : "primary")"
        case .spend(let id): "\(id)|spend"
        case .budget(let id, let creditID): "\(id)|budget|\(creditID)"
        case .window(let id, let windowID): "\(id)|window|\(windowID)"
        }
    }

    /// Unknown or empty keys read as Highest usage.
    public init(storageKey: String) {
        if storageKey == "risk" { self = .mostAtRisk; return }
        let parts = storageKey.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2, !parts[0].isEmpty else { self = .worst; return }
        let id = parts[0]
        switch (parts[1], parts.count == 3 ? parts[2] : nil) {
        case ("window", let windowID?) where !windowID.isEmpty: self = .window(id, windowID: windowID)
        case ("budget", let creditID?) where !creditID.isEmpty: self = .budget(id, creditID: creditID)
        case ("main", nil): self = .followMain(id)
        case ("spend", nil): self = .spend(id)
        case ("primary", nil): self = .provider(id, secondary: false)
        case ("secondary", nil): self = .provider(id, secondary: true)
        default: self = .worst
        }
    }

    /// The instance a fixed choice belongs to; nil for Highest usage and Most at risk.
    public var instanceID: String? {
        switch self {
        case .worst, .mostAtRisk: nil
        case .followMain(let id), .provider(let id, _), .spend(let id), .budget(let id, _), .window(let id, _): id
        }
    }

    /// A legacy first-credit pin as a typed cap pin, only when the instance has exactly one capped budget and it is
    /// the line the pin showed. Anything else stays as stored (§5.3: never a silent change of a pinned source).
    /// Cursor's first line is never settled: its included mirror ("Included usage", which the pin showed) is listed
    /// only on fetches where its dollars agree with the percentage, so one reading without it proves nothing. Such a
    /// pin stays `.spend` and `MenuBarContext.reading` resolves it per reading.
    public func concretized(_ snapshots: [String: UsageSnapshot]) -> MenuBarSource {
        guard case .spend(let id) = self, let snapshot = snapshots[id], snapshot.provider != .cursor,
              let first = snapshot.credits.first,
              LimitSelection.budgets(in: snapshot) == [LimitSelection.budgetKey(first.id)] else { return self }
        return .budget(id, creditID: first.id)
    }
}

/// The 1–4 bar slots of the bars style, in the user's order. Every edit keeps the four-slot cap and at least one bar.
public enum MenuBarSlots {
    public static let max = 4

    /// Stored slots as shown: at most four, Highest usage when nothing is stored.
    public static func normalized(_ sources: [MenuBarSource]) -> [MenuBarSource] {
        sources.isEmpty ? [.worst] : Array(sources.prefix(max))
    }

    public static func set(_ source: MenuBarSource, at index: Int, in sources: [MenuBarSource]) -> [MenuBarSource] {
        guard index >= 0, index < max else { return normalized(sources) }
        var out = sources
        while out.count <= index { out.append(.worst) }
        out[index] = source
        return normalized(out)
    }

    public static func adding(to sources: [MenuBarSource]) -> [MenuBarSource] {
        normalized(sources.count < max ? sources + [.worst] : sources)
    }

    public static func removing(at index: Int, from sources: [MenuBarSource]) -> [MenuBarSource] {
        guard sources.count > 1, sources.indices.contains(index) else { return normalized(sources) }
        var out = sources
        out.remove(at: index)
        return normalized(out)
    }

    /// Moves one slot left (-1) or right (+1); out of range is a no-op.
    public static func moving(at index: Int, by offset: Int, in sources: [MenuBarSource]) -> [MenuBarSource] {
        let target = index + offset
        guard sources.indices.contains(index), sources.indices.contains(target) else { return normalized(sources) }
        var out = sources
        out.swapAt(index, target)
        return normalized(out)
    }
}

/// The menu bar settings as stored under their existing keys (§5.3). Loading never rewrites a stored source.
public struct MenuBarPreferences: Equatable, Sendable {
    public static let sourceKey = "menuBarSource"
    public static let barsKey = "menuBarBarSources"
    public static let excludedKey = "menuBarExcluded"

    public var source: MenuBarSource
    public var bars: [MenuBarSource]
    /// Windows left out of Highest usage, as "<instanceID>/<windowID>".
    public var excluded: Set<String>

    public init(source: MenuBarSource = .worst, bars: [MenuBarSource] = [.worst], excluded: Set<String> = []) {
        self.source = source; self.bars = MenuBarSlots.normalized(bars); self.excluded = excluded
    }

    public static func load(from defaults: UserDefaults) -> MenuBarPreferences {
        MenuBarPreferences(source: MenuBarSource(storageKey: defaults.string(forKey: sourceKey) ?? "worst"),
                           bars: (defaults.stringArray(forKey: barsKey) ?? []).map(MenuBarSource.init(storageKey:)),
                           excluded: Set(defaults.stringArray(forKey: excludedKey) ?? []))
    }

    /// Whether `excluded` leaves a window out of Highest usage: by its key, or by the plain id saved before windows
    /// shared it ("codex/session" leaves out every window keyed "session#…").
    public static func excludes(_ excluded: Set<String>, instanceID: String, windowKey: String) -> Bool {
        excluded.contains("\(instanceID)/\(windowKey)") || excluded.contains("\(instanceID)/\(baseWindowID(windowKey))")
    }

    /// `excluded` with one window counted again or left out. Counting a window that a plain-id exclusion covers
    /// replaces it with its siblings' keys (`windowKeys`: the instance's keys), so they stay out.
    public static func excluding(_ excluded: Set<String>, instanceID: String, windowKey: String, counted: Bool,
                                 windowKeys: [String]) -> Set<String> {
        var out = excluded
        let base = baseWindowID(windowKey)
        guard counted else { out.insert("\(instanceID)/\(windowKey)"); return out }
        if base != windowKey, out.remove("\(instanceID)/\(base)") != nil {
            out.formUnion(windowKeys.filter { $0 != windowKey && baseWindowID($0) == base }.map { "\(instanceID)/\($0)" })
        }
        out.remove("\(instanceID)/\(windowKey)")
        return out
    }

    /// "session#reset1of2" → "session"; a plain id is itself.
    static func baseWindowID(_ key: String) -> String { String(key.prefix { $0 != "#" }) }
}

/// One resolved menu bar slot: the limit it shows and why it was chosen.
public struct MenuBarReading: Sendable, Hashable {
    public enum Basis: Sendable, Hashable { case selected, highestUsage, mostAtRisk, highestReading }
    /// Neutral fill carries the length; the mark carries the status (§3.3).
    public enum Mark: Sendable, Hashable { case plain, watch, likely, reached, lastRead }

    public var entry: DisplayFrame.Entry
    public var basis: Basis

    public var percent: Double { entry.limit.used }
    /// Current reading; a fixed choice whose reading is stale or failed shows its last value with a clock.
    public var isCurrent: Bool { entry.severity != nil }

    public var mark: Mark {
        switch entry.severity {
        case nil: .lastRead
        case .reached?: .reached
        case .likely?: .likely
        case .watch?: .watch
        case .within?, .uncertain?: .plain
        }
    }

    /// How an automatic choice names itself: "Most at risk", "Watch", "Closest limit", "Highest reading", "Highest usage".
    public var heading: String? {
        switch basis {
        case .selected: nil
        case .highestUsage: "Highest usage"
        case .highestReading: "Highest reading"
        case .mostAtRisk:
            switch entry.severity {
            case .reached?, .likely?: "Most at risk"
            case .watch?: "Watch"
            default: "Closest limit"
            }
        }
    }

    /// VoiceOver and the tooltip: source, limit, percentage, status, age and reset.
    public func accessibilityLabel(now: Date, locale: Locale = AppLocale.current) -> String {
        let relative = RelativeDateTimeFormatter()
        relative.locale = locale
        let status = switch entry.severity {
        case nil: "last reading, not current"
        case .reached?: "limit reached"
        case .likely?: "likely to run out before reset"
        case .watch?: "watch"
        case .within?: "within estimate"
        case .uncertain?: "no estimate yet"
        }
        var parts = [(heading.map { "\($0): " } ?? "") + entry.limit.title,
                     "\(LimitPresentation.wholePercent(percent)) percent used", status,
                     "measured \(relative.localizedString(for: entry.limit.reading.measuredAt, relativeTo: now))"]
        if let reset = entry.limit.reading.reset, reset > now {
            parts.append("resets \(relative.localizedString(for: reset, relativeTo: now))")
        }
        return parts.joined(separator: ", ")
    }
}

/// Resolves menu bar choices against one assessment frame at one instant (§3.3), so the bar, the panel and the
/// summary agree. Only shown instances take part: a disabled or removed source cannot supply a cached value.
public struct MenuBarContext: Sendable {
    public struct Instance: Sendable {
        public var id: String
        public var name: String
        public var snapshot: UsageSnapshot
        public init(id: String, name: String, snapshot: UsageSnapshot) { self.id = id; self.name = name; self.snapshot = snapshot }
    }

    public let instances: [Instance]
    public let mainPicks: [String: String]
    public let excluded: Set<String>
    /// Every limit of the shown instances at `now`, minor breakdowns included, in frame order.
    let entries: [DisplayFrame.Entry]
    let ranked: [DisplayFrame.Entry]

    public init(frame: AssessmentFrame, now: Date, instances: [Instance], mainPicks: [String: String] = [:],
                excluded: Set<String> = []) {
        let shown = Set(instances.map(\.id))
        self.instances = instances; self.mainPicks = mainPicks; self.excluded = excluded
        entries = frame.limits.filter { shown.contains($0.id.instanceID) }.map { DisplayFrame.Entry($0, at: now) }
        ranked = frame.display(at: now).ranked.filter { shown.contains($0.id.instanceID) }
    }

    private func snapshot(_ id: String) -> UsageSnapshot? { instances.first { $0.id == id }?.snapshot }

    /// nil: nothing to show (a dash).
    public func reading(_ source: MenuBarSource) -> MenuBarReading? {
        switch source {
        case .worst:
            return highest(forHighestUsage: true).map { MenuBarReading(entry: $0, basis: .highestUsage) }
        case .mostAtRisk:
            if let top = ranked.first, top.severity != .uncertain { return MenuBarReading(entry: top, basis: .mostAtRisk) }
            return highest(forHighestUsage: false).map { MenuBarReading(entry: $0, basis: .highestReading) }
        case .followMain(let id):
            guard let snapshot = snapshot(id), let key = LimitSelection.main(in: snapshot, pick: mainPicks[id]).sourceKey else { return nil }
            return fixed(id, key)
        case .provider(let id, let secondary):
            guard let snapshot = snapshot(id),
                  let window = (secondary ? snapshot.secondaryWindow : snapshot.primaryWindow) ?? snapshot.worstWindow,
                  let index = snapshot.windows.firstIndex(of: window) else { return nil }
            return fixed(id, LimitSelection.windowKeys(snapshot)[index])
        case .spend(let id):
            guard let snapshot = snapshot(id), let first = snapshot.credits.first else { return nil }
            // The old pin showed this line's percentage. An included mirror (Cursor's "Included usage") is no limit of
            // its own: its percentage is the window it mirrors (same id, "plan"). Never Automatic, which may be a
            // Grok Bot whose short period makes it a session.
            if first.role == .includedMirror { return fixed(id, first.id) }
            return fixed(id, LimitSelection.budgetKey(first.id))
        case .budget(let id, let creditID):
            return fixed(id, LimitSelection.budgetKey(creditID))
        case .window(let id, let windowID):
            return fixed(id, windowID)
        }
    }

    /// A plain window id saved before windows shared it ("session") shows the first of them, as the card's pick does.
    private func fixed(_ instanceID: String, _ sourceKey: String) -> MenuBarReading? {
        let own = entries.filter { $0.id.instanceID == instanceID }
        guard let key = LimitSelection.resolve(sourceKey, among: own.map(\.limit.sourceKey)) else { return nil }
        return own.first { $0.limit.sourceKey == key }.map { MenuBarReading(entry: $0, basis: .selected) }
    }

    /// The highest current reading that counts for alerts (§3.3). Highest usage takes windows only, after the user's
    /// exclusions; Most at risk's fallback takes every limit its ranking has, capped budgets included (Decisions 3).
    private func highest(forHighestUsage: Bool) -> DisplayFrame.Entry? {
        entries.filter { entry in
            entry.severity != nil && !entry.limit.isBreakdown
                && (!forHighestUsage || entry.limit.kind == .window
                    && !MenuBarPreferences.excludes(excluded, instanceID: entry.id.instanceID, windowKey: entry.limit.sourceKey))
        }.max { $0.limit.used < $1.limit.used }
    }

    /// The option a saved choice selects: a window pin saved by a plain id now shared ("session") is the first
    /// window's option, so a picker shows it selected and a new pick saves the distinct key. Anything else is itself.
    public func listed(_ source: MenuBarSource) -> MenuBarSource {
        guard case .window(let id, let windowID) = source, let key = reading(source)?.entry.limit.sourceKey,
              key != windowID else { return source }
        return .window(id, windowID: key)
    }

    /// Picker choices: the two automatic ones, then per instance Follow main and every limit it reports now. A saved
    /// choice missing from them (`keeping`, as `listed`) is listed too, so a picker never drops or rewrites it.
    public func options(keeping saved: [MenuBarSource] = []) -> [(source: MenuBarSource, label: String)] {
        var out: [(source: MenuBarSource, label: String)] = [(.worst, "Highest usage"), (.mostAtRisk, "Most at risk")]
        for instance in instances {
            out.append((.followMain(instance.id), "\(instance.name) · Follow main bar"))
            for entry in entries where entry.id.instanceID == instance.id {
                let key = entry.limit.sourceKey
                let source: MenuBarSource = entry.limit.kind == .budget
                    ? .budget(instance.id, creditID: String(key.dropFirst(LimitSelection.budgetKey("").count)))
                    : .window(instance.id, windowID: key)
                out.append((source, entry.limit.kind == .budget ? "\(entry.limit.title) (budget)" : entry.limit.title))
            }
        }
        for source in saved.map(listed) where !out.contains(where: { $0.source == source }) {
            if let reading = reading(source) {
                out.append((source, reading.entry.limit.title))
            } else {
                let name = source.instanceID.map { id in instances.first { $0.id == id }?.name ?? id } ?? "Saved choice"
                out.append((source, "\(name) · not available now"))
            }
        }
        return out
    }
}

extension LimitSelection {
    /// Main bar choices for Settings: every window, then every capped budget, by key and title ("Automatic" is nil).
    public static func mainChoices(in snapshot: UsageSnapshot) -> [(key: String, title: String)] {
        let budgets = Set(Self.budgets(in: snapshot))
        return zip(windowKeys(snapshot), windowTitles(snapshot)).map { ($0, $1) }
            + snapshot.credits.filter { budgets.contains(budgetKey($0.id)) }.map { (budgetKey($0.id), "\($0.title) (budget)") }
    }
}

/// How the panel draws each account: a card (the default), or one line with its main limit and when it runs out.
public enum PanelDensity: String, CaseIterable, Sendable {
    case standard, simple
    public static let storageKey = "panelDensity"

    /// The stored value; "compact" (0.7.0-beta's compact list) reads as Simple, missing or unknown as Standard.
    public init(storedValue: String?) {
        switch storedValue {
        case "simple", "compact": self = .simple
        default: self = .standard
        }
    }
}
