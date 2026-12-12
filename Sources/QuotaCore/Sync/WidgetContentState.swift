import Foundation

/// What a widget should draw, decided once from the App Group payload instead of by each view separately.
///
/// Every case that is not `.ready` carries a headline and a sentence. That is the whole point: a widget with
/// nothing to show must say so and say why — before this existed, a payload that decoded but happened to carry
/// no usable windows fell through every `if let` in the views and rendered an empty tile.
public enum WidgetContentState: Error, Sendable, Equatable {
    /// No payload at all; the reason comes straight from the store.
    case unavailable(SharedStore.ReadFailure)
    /// A payload, but the app is not tracking any tool (Settings ▸ Track is empty, or nothing measured yet).
    case noTrackedTools
    /// A payload, but this widget's tool is not among the tracked ones.
    case toolNotTracked(ProviderID)
    /// A snapshot exists but carries no limit window this widget can draw.
    case noLimits(ProviderID?)
    /// The account or limit this widget is pinned to is not in the latest reading. Never replaced by another (§3.5).
    case selectionUnavailable
    /// There is something to draw.
    case ready

    public var isReady: Bool { self == .ready }

    public var headline: String {
        switch self {
        case .unavailable(let failure): failure.headline
        case .noTrackedTools: "No tools tracked"
        case .toolNotTracked(let provider): "\(provider.shortName) not tracked"
        case .noLimits: "No limits reported"
        case .selectionUnavailable: WidgetRoute.unavailableNotice
        case .ready: ""
        }
    }

    public var detail: String {
        switch self {
        case .unavailable(let failure): failure.detail
        case .noTrackedTools: "Turn a tool on in QuotaVadis ▸ Settings ▸ Track."
        case .toolNotTracked(let provider): "Turn \(provider.displayName) on in Settings ▸ Track, or pick another tool for this widget."
        case .noLimits(let provider): provider.map { "\($0.displayName) reported no usage limits on the last refresh." }
            ?? "The tracked tools reported no usage limits on the last refresh."
        case .selectionUnavailable: "The account or limit this widget is set to is not in the latest reading. Edit the widget to pick another."
        case .ready: ""
        }
    }

    /// SF Symbol for the empty state; `flame` stays the "all good, just open the app" mark.
    public var symbol: String {
        switch self {
        case .unavailable(.neverWritten), .noTrackedTools: "flame"
        case .unavailable, .noLimits, .toolNotTracked, .selectionUnavailable: "exclamationmark.triangle"
        case .ready: "flame.fill"
        }
    }
}

/// A widget family as Core sees it (WidgetKit's `WidgetFamily` is not available here), with what each one carries
/// under pressure (§3.5).
public enum WidgetSize: Sendable, Hashable, CaseIterable {
    case small, medium, large, extraLarge, circular, rectangular, inline

    /// Secondary limits a Tool or Switcher tile lists beside its main bar: two from medium on. Small lists none; it
    /// keeps one line for a more urgent sibling instead (`WidgetTile.urgent`).
    public var toolSiblings: Int {
        switch self {
        case .medium, .large, .extraLarge: 2
        case .small, .circular, .rectangular, .inline: 0
        }
    }

    /// Instances the overview lists before "+N more".
    public var overviewRows: Int {
        switch self {
        case .medium, .large, .extraLarge: 4
        case .small, .rectangular: 2
        case .circular, .inline: 1
        }
    }

    /// Pace comparisons: one in small and medium, two in large, four in extra large.
    public var paceComparisons: Int {
        switch self {
        case .large: 2
        case .extraLarge: 4
        default: 1
        }
    }

    /// A surface too small for a forecast's qualifier shows measured information only (§3.5).
    public var showsForecast: Bool {
        switch self {
        case .medium, .large, .extraLarge: true
        case .small, .circular, .rectangular, .inline: false
        }
    }
}

/// An explicit choice in the configurable Tool widget: an account (instance id) and a limit (source key), on the Mac
/// whose handoff offered them. A pinned choice is never silently replaced; a missing one is
/// `WidgetContentState.selectionUnavailable`. `deviceID`: instance ids repeat across Macs ("claude" is every Mac's
/// first Claude account), so a pin made on one Mac is unavailable once another Mac is handed over.
public struct WidgetPin: Sendable, Hashable {
    public var deviceID: String?
    public var instanceID: String?
    public var sourceKey: String?

    public init(deviceID: String? = nil, instanceID: String? = nil, sourceKey: String? = nil) {
        self.deviceID = deviceID; self.instanceID = instanceID; self.sourceKey = sourceKey
    }

    public var isEmpty: Bool { instanceID == nil && sourceKey == nil }
}

/// One Tool or Switcher tile: the instance, its main limit by the same selection as the panel, and its siblings.
public struct WidgetTile: Sendable, Hashable {
    public var snapshot: UsageSnapshot
    /// "Claude Code", or "Claude Code · Work" for a second instance.
    public var name: String
    public var main: DisplayFrame.Entry?
    /// The saved main pick this reading lacks; the panel's notice says so too.
    public var unavailablePick: String?
    /// Secondary limits shown, in the panel's order.
    public var siblings: [DisplayFrame.Entry]
    /// A sibling more urgent than the main limit that `siblings` does not show: one reserved line ("! Spark 100%").
    public var urgent: DisplayFrame.Entry?
    /// Limits left out.
    public var more: Int
    /// Credit lines that are no capped budget (balance, uncapped meter): shown when there is no limit to draw.
    public var credits: [UsageCredits]
}

/// One instance in the overview and pace widgets.
public struct WidgetRow: Sendable, Hashable, Identifiable {
    public var snapshot: UsageSnapshot
    public var name: String
    public var main: DisplayFrame.Entry?
    /// A sibling more urgent than the main limit.
    public var urgent: DisplayFrame.Entry?
    /// The next limits for compact secondary detail (large).
    public var siblings: [DisplayFrame.Entry]
    public var id: String { snapshot.instanceID }
}

public enum WidgetContent {
    /// How long one widget timeline lasts before WidgetKit asks again; the app also reloads after every write.
    public static let reloadInterval: TimeInterval = 30 * 60
    /// How far entries reach past the requested reload, which WidgetKit may postpone: a stale deadline, an estimate's
    /// end or a reset that falls after it still gets its entry.
    public static let entryHorizon: TimeInterval = 6 * 3_600
    /// iOS `BGAppRefreshTask` that refetches the payloads for the widgets; must be listed in the iOS Info.plist's
    /// BGTaskSchedulerPermittedIdentifiers or every submit fails.
    public static let backgroundRefreshID = "cz.zmrhal.QuotaVadis.refresh"

    /// Entry dates for one timeline: now, plus every moment before the next reload at which the tile changes by itself
    /// (§3.5), also past the reload up to `entryHorizon`: a measurement turns stale, a window or a capped budget resets, an estimate or its scenario expires, a
    /// crossing time passes, or a reading measured ahead of this clock comes due. Each boundary is assessed again,
    /// because what follows it has boundaries of its own (the Mac's estimate expires and a local one with its own time
    /// takes over). So no time outlives its estimate. Re-reading an unchanged file never rejuvenates a sample. The
    /// stale entry sits at the deadline itself, the first instant the status reads stale (`now >= staleAt`).
    public static func entryDates(for payload: DevicePayload?, now: Date) -> [Date] {
        let end = now.addingTimeInterval(entryHorizon)
        guard let payload else { return [now] }
        let fixed = payload.snapshots.flatMap { snapshot in
            [snapshot.fetchedAt.addingTimeInterval(payload.status(for: snapshot).staleAfter)]
                + snapshot.windows.compactMap(\.resetsAt) + snapshot.credits.compactMap(\.resetsAt)
        }
        func boundaries(at t: Date) -> [Date] {
            AssessmentEngine.companion(payload, now: t).limits.flatMap { limit -> [Date] in
                let e = limit.evidence
                return [limit.reading.staleAt, limit.reading.reset, limit.reading.measuredAt, e?.estimate?.validUntil,
                        e?.estimate?.crossing, e?.scenario?.validUntil, e?.scenario?.crossing].compactMap { $0 }
            }
        }
        var dates = Set(fixed.filter { $0 > now && $0 < end })
        var pending = [now]
        // ponytail: at most 64 re-assessments per timeline, earliest first, so a postponed reload loses only the far end.
        for _ in 0..<64 {
            guard let t = pending.min() else { break }
            pending.removeAll { $0 == t }
            for date in boundaries(at: t) where date > now && date < end && dates.insert(date).inserted {
                pending.append(date)
            }
        }
        return [now] + dates.sorted()
    }

    /// Something to draw: a window, or a credit line (a credits-only snapshot is no empty tile).
    static func hasContent(_ snapshot: UsageSnapshot) -> Bool { !snapshot.windows.isEmpty || !snapshot.credits.isEmpty }

    /// Single-tool widgets (fixed, configurable and the switcher).
    public static func providerState(_ result: Result<DevicePayload, SharedStore.ReadFailure>, provider: ProviderID) -> WidgetContentState {
        switch result {
        case .failure(let failure): return .unavailable(failure)
        case .success(let payload):
            guard !payload.snapshots.isEmpty else { return .noTrackedTools }
            let instances = payload.snapshots.filter { $0.provider == provider }
            guard !instances.isEmpty else { return .toolNotTracked(provider) }
            return instances.contains(where: hasContent) ? .ready : .noLimits(provider)
        }
    }

    /// The all-tools overview.
    public static func overviewState(_ result: Result<DevicePayload, SharedStore.ReadFailure>) -> WidgetContentState {
        switch result {
        case .failure(let failure): return .unavailable(failure)
        case .success(let payload):
            guard !payload.snapshots.isEmpty else { return .noTrackedTools }
            return payload.snapshots.contains(where: hasContent) ? .ready : .noLimits(nil)
        }
    }

    /// Every limit of the payload at `now`: the Mac's assessment where its evidence matches, a local one elsewhere,
    /// exactly as the iPhone draws it (`AssessmentEngine.companion`).
    static func entries(_ payload: DevicePayload, now: Date) -> [DisplayFrame.Entry] {
        AssessmentEngine.companion(payload, now: now).limits.map { DisplayFrame.Entry($0, at: now) }
    }

    /// The most urgent live limit among `entries`, by the summary's ranking; nil when none is live.
    static func mostUrgent(_ entries: [DisplayFrame.Entry]) -> DisplayFrame.Entry? {
        entries.filter { $0.severity != nil }.min(by: DisplayFrame.outranks)
    }

    /// The first of `cards` that is at Watch or worse and outranks the main limit.
    static func urgent(_ cards: [DisplayFrame.Entry], over main: DisplayFrame.Entry?) -> DisplayFrame.Entry? {
        cards.first { card in
            guard let severity = card.severity, severity >= .watch else { return false }
            guard let main, main.severity != nil else { return true }
            return DisplayFrame.outranks(card, main)
        }
    }

    /// What a Tool or Switcher tile shows for `provider` (§3.5). The account: the pinned one, else the host Settings'
    /// account for the provider (`accounts`, provider raw value → instance id) while it is in the reading, else the
    /// most urgent one with something to draw (named by its alias). The limit: the pinned one, else the host's main
    /// pick, else Automatic — the same `LimitSelection` as the panel. A pin that is missing, or made on another Mac, is
    /// `selectionUnavailable`, never a substitute.
    public static func tile(_ payload: DevicePayload, provider: ProviderID, pin: WidgetPin = WidgetPin(),
                            accounts: [String: String] = [:], picks: [String: String], size: WidgetSize,
                            now: Date) -> Result<WidgetTile, WidgetContentState> {
        guard !payload.snapshots.isEmpty else { return .failure(.noTrackedTools) }
        let instances = payload.snapshots.filter { $0.provider == provider }
        guard !instances.isEmpty else { return .failure(.toolNotTracked(provider)) }
        if !pin.isEmpty, let device = pin.deviceID, device != payload.deviceID { return .failure(.selectionUnavailable) }
        let all = entries(payload, now: now)
        func limits(of snapshot: UsageSnapshot) -> [DisplayFrame.Entry] { all.filter { $0.id.instanceID == snapshot.instanceID } }

        let snapshot: UsageSnapshot
        if let pinned = pin.instanceID {
            guard let match = instances.first(where: { $0.instanceID == pinned }) else { return .failure(.selectionUnavailable) }
            snapshot = match
        } else if let chosen = accounts[provider.rawValue], let match = instances.first(where: { $0.instanceID == chosen }) {
            snapshot = match
        } else {
            // An account with nothing to draw never wins over one with a credit line to show.
            let drawable = instances.filter(hasContent)
            snapshot = (drawable.isEmpty ? instances : drawable).enumerated().min { a, b in
                switch (mostUrgent(limits(of: a.element)), mostUrgent(limits(of: b.element))) {
                case let (x?, y?): return DisplayFrame.outranks(x, y)
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return a.offset < b.offset
                }
            }!.element
        }

        let own = limits(of: snapshot)
        if let key = pin.sourceKey, !own.contains(where: { $0.limit.sourceKey == key }) { return .failure(.selectionUnavailable) }
        let budgets = Set(own.filter { $0.limit.kind == .budget }.map(\.limit.sourceKey))
        let credits = snapshot.credits.filter { !budgets.contains(LimitSelection.budgetKey($0.id)) }
        guard !own.isEmpty || !credits.isEmpty else { return .failure(.noLimits(provider)) }

        let layout = LimitSelection.layout(snapshot, entries: own, pick: pin.sourceKey ?? picks[snapshot.instanceID], expanded: false)
        let siblings = Array(layout.cards.prefix(size.toolSiblings))
        let urgent = Self.urgent(Array(layout.cards.dropFirst(siblings.count)), over: layout.main)
        return .success(WidgetTile(snapshot: snapshot, name: snapshot.displayTitle, main: layout.main,
                                   unavailablePick: pin.sourceKey == nil ? layout.unavailablePick : nil,
                                   siblings: siblings, urgent: urgent,
                                   more: layout.cards.count - siblings.count - (urgent == nil ? 0 : 1) + layout.more,
                                   credits: credits))
    }

    /// Overview and pace rows (§3.5): one per instance, each with the host's main choice, ordered by the instance's
    /// worst severity and then the host's own order; `size.overviewRows` of them and an accurate overflow count.
    public static func rows(_ payload: DevicePayload, picks: [String: String], limit count: Int,
                            now: Date) -> (rows: [WidgetRow], overflow: Int) {
        let all = entries(payload, now: now)
        let rows = payload.snapshots.filter(hasContent).map { snapshot in
            let own = all.filter { $0.id.instanceID == snapshot.instanceID }
            let layout = LimitSelection.layout(snapshot, entries: own, pick: picks[snapshot.instanceID], expanded: false)
            return WidgetRow(snapshot: snapshot, name: snapshot.displayTitle, main: layout.main,
                             urgent: urgent(layout.cards, over: layout.main), siblings: Array(layout.cards.prefix(2)))
        }
        func worst(_ row: WidgetRow) -> Int {
            all.filter { $0.id.instanceID == row.id && !($0.limit.isBreakdown && ($0.severity ?? .uncertain) < .likely) }
                .compactMap(\.severity?.rawValue).max() ?? -1
        }
        let ordered = rows.enumerated().sorted { a, b in
            let wa = worst(a.element), wb = worst(b.element)
            return wa != wb ? wa > wb : a.offset < b.offset
        }.map(\.element)
        let shown = Array(ordered.prefix(max(0, count)))
        return (shown, ordered.count - shown.count)
    }

    /// An accessory's number: nil for a reading that is not current, so a stale or missing value never shows as a
    /// number, let alone as 0 (§3.5).
    public static func glancePercent(_ presentation: LimitPresentation) -> String? {
        presentation.state == .unavailable ? nil : presentation.percentText
    }
}

/// Widget taps (§3.5): an opaque route id per limit, resolved against the current handoff. No account name, path or
/// instance id travels in the URL; an id that no longer resolves opens the overview with "Selection unavailable".
public enum WidgetRoute {
    public static let scheme = "quotavadis"
    public static let unavailableNotice = "Selection unavailable"

    public enum Target: Sendable, Hashable {
        case overview
        case limit(LimitID)
        case unavailable
    }

    /// Stable across processes and launches (FNV-1a over the limit's identity), unlike `hashValue`.
    public static func id(_ limit: LimitID) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in "\(limit.deviceID)\u{1F}\(limit.instanceID)\u{1F}\(limit.sourceID)".utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    /// The link for a limit, or the overview without one.
    public static func url(for limit: LimitID?) -> URL {
        URL(string: limit.map { "\(scheme)://limit/\(id($0))" } ?? "\(scheme)://overview")!
    }

    /// `limits`: the limits the host shows now. nil for a URL that is no widget link.
    public static func resolve(_ url: URL, among limits: [LimitID]) -> Target? {
        guard url.scheme == scheme else { return nil }
        switch url.host {
        case "overview"?: return .overview
        case "limit"?:
            let route = url.lastPathComponent
            return limits.first { id($0) == route }.map(Target.limit) ?? .unavailable
        default: return .unavailable
        }
    }
}

/// The kinds the widget extension registers. WidgetKit finds an installed widget by its kind alone, so a renamed or
/// dropped kind leaves a tile placed under an older build blank after the update: these never change.
public enum QuotaWidgetKind {
    public static let switcher = "cz.zmrhal.QuotaVadis.switcher"
    public static let overview = "cz.zmrhal.QuotaVadis.overview"
    public static let pace = "cz.zmrhal.QuotaVadis.pace"
    public static let provider = "cz.zmrhal.QuotaVadis.provider"
    /// One fixed widget per tool, named by the provider's raw value.
    public static func fixed(_ provider: ProviderID) -> String { "cz.zmrhal.QuotaVadis.fixed.\(provider.rawValue)" }

    /// Every kind, in `QuotaWidgetBundle` order.
    public static var all: [String] {
        [switcher, overview, pace] + [ProviderID.claude, .codex, .cursor, .gemini].map(fixed) + [provider]
    }
}
