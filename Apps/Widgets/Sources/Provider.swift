import AppIntents
import SwiftUI
import WidgetKit
import QuotaCore
import QuotaUI

/// Widget configuration: which tool a single-provider widget shows. Raw values are stored in placed widgets: never
/// change them (`gemini` stays "antigravity").
enum ProviderChoice: String, AppEnum {
    case claude, codex, cursor
    case gemini = "antigravity"
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Tool")
    static let caseDisplayRepresentations: [ProviderChoice: DisplayRepresentation] = [
        .claude: "Claude Code", .codex: "Codex", .cursor: "Cursor", .gemini: "Gemini",
    ]
    var providerID: ProviderID { ProviderID(rawValue: rawValue)! }
}

/// An account of the handoff (§3.5): only records in the local file, never every Mac's.
struct AccountEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Account")
    static let defaultQuery = AccountQuery()
    /// The instance id.
    let id: String
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct AccountQuery: EntityQuery {
    /// Every requested id comes back, also one the handoff lost: a pin is kept and shown as "Selection unavailable",
    /// never dropped to Automatic in silence.
    func entities(for identifiers: [String]) async throws -> [AccountEntity] {
        let known = try await suggestedEntities()
        return identifiers.map { id in known.first { $0.id == id } ?? AccountEntity(id: id, name: WidgetRoute.unavailableNotice) }
    }

    func suggestedEntities() async throws -> [AccountEntity] {
        (SharedStore.read()?.snapshots ?? []).map { AccountEntity(id: $0.instanceID, name: $0.displayTitle) }
    }
}

/// A limit of the handoff: "Cursor · Grok Bot". Implies its account.
struct LimitEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Limit")
    static let defaultQuery = LimitQuery()
    /// "<instance id>\u{1F}<source key>".
    let id: String
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

    static let separator: Character = "\u{1F}"
    var instanceID: String { String(id.split(separator: Self.separator, maxSplits: 1).first ?? "") }
    var sourceKey: String { String(id.split(separator: Self.separator, maxSplits: 1).last ?? "") }
}

struct LimitQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [LimitEntity] {
        let known = try await suggestedEntities()
        return identifiers.map { id in known.first { $0.id == id } ?? LimitEntity(id: id, name: WidgetRoute.unavailableNotice) }
    }

    func suggestedEntities() async throws -> [LimitEntity] {
        guard let payload = SharedStore.read() else { return [] }
        return AssessmentEngine.companion(payload, now: .now).limits.map {
            LimitEntity(id: "\($0.id.instanceID)\(LimitEntity.separator)\($0.sourceKey)", name: $0.title)
        }
    }
}

struct ProviderIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Tool"
    static let description = IntentDescription("Which tool this widget tracks, and optionally which account and limit.")
    @Parameter(title: "Tool", default: .claude) var provider: ProviderChoice
    /// Optional: without it the most urgent account of the tool.
    @Parameter(title: "Account") var account: AccountEntity?
    /// Optional: without it the main bar chosen in the app.
    @Parameter(title: "Limit") var limit: LimitEntity?

    /// A limit names its account; otherwise the account alone, or nothing.
    var pin: WidgetPin {
        if let limit { return WidgetPin(instanceID: limit.instanceID, sourceKey: limit.sourceKey) }
        return WidgetPin(instanceID: account?.id)
    }
}

extension WidgetFamily {
    var size: WidgetSize {
        switch self {
        case .systemMedium: .medium
        case .systemLarge: .large
        case .systemExtraLarge: .extraLarge
        case .accessoryCircular: .circular
        case .accessoryRectangular: .rectangular
        case .accessoryInline: .inline
        default: .small
        }
    }
}

struct QuotaEntry: TimelineEntry {
    let date: Date
    /// The read *and its reason for failing*: an empty widget has to be able to say why it is empty.
    let result: Result<DevicePayload, SharedStore.ReadFailure>
    /// Set when `result` is the last known payload because the file is missing or unreadable.
    var lastKnown: SharedStore.ReadFailure?
    let provider: ProviderID?
    var pin = WidgetPin()
    /// The host's main bar picks, instance id → source key.
    var picks: [String: String] = [:]

    init(date: Date, result: Result<DevicePayload, SharedStore.ReadFailure>, provider: ProviderID?) {
        self.date = date
        self.result = result
        self.provider = provider
    }

    init(date: Date, payload: DevicePayload, provider: ProviderID?) {
        self.init(date: date, result: .success(payload), provider: provider)
    }

    var payload: DevicePayload? { try? result.get() }

    /// What the view should draw. `provider == nil` is the all-tools overview.
    var state: WidgetContentState {
        provider.map { WidgetContent.providerState(result, provider: $0) } ?? WidgetContent.overviewState(result)
    }

    /// The tile of `provider` (or the entry's own) at this entry's date.
    func tile(_ size: WidgetSize, provider other: ProviderID? = nil) -> Result<WidgetTile, WidgetContentState> {
        guard let tool = other ?? provider else { return .failure(.noTrackedTools) }
        switch result {
        case .failure(let failure): return .failure(.unavailable(failure))
        case .success(let payload):
            return WidgetContent.tile(payload, provider: tool, pin: other == nil ? pin : WidgetPin(), picks: picks, size: size, now: date)
        }
    }

    /// Overview and pace rows at this entry's date.
    func rows(_ count: Int) -> (rows: [WidgetRow], overflow: Int) {
        payload.map { WidgetContent.rows($0, picks: picks, limit: count, now: date) } ?? ([], 0)
    }

    /// One entry per moment the tile changes by itself (`WidgetContent.entryDates`); re-reading an unchanged file
    /// never rejuvenates a sample.
    static func entries(read: SharedStore.WidgetRead = SharedStore.widgetRead(), provider: ProviderID?,
                        pin: WidgetPin = WidgetPin(), now: Date = .now) -> [QuotaEntry] {
        let picks = SharedStore.mainPicks
        return WidgetContent.entryDates(for: try? read.result.get(), now: now).map {
            var entry = QuotaEntry(date: $0, result: read.result, provider: provider)
            entry.lastKnown = read.lastKnown
            entry.pin = pin
            entry.picks = picks
            return entry
        }
    }

    /// A snapshot reads as the timeline does: the file, else the last known payload with its date, else the
    /// placeholder that says why. Only the gallery (`isPreview`) falls back to sample data.
    static func sample(provider: ProviderID?, pin: WidgetPin = WidgetPin(), isPreview: Bool) -> QuotaEntry {
        var read = SharedStore.widgetRead()
        if isPreview, case .failure = read.result { read = SharedStore.WidgetRead(result: .success(.preview)) }
        var entry = QuotaEntry(date: .now, result: read.result, provider: provider)
        entry.lastKnown = read.lastKnown
        entry.pin = pin
        entry.picks = SharedStore.mainPicks
        return entry
    }

    /// The next time WidgetKit should ask for a timeline.
    static var nextReload: Date { .now.addingTimeInterval(WidgetContent.reloadInterval) }

    static let placeholder = QuotaEntry(date: .now, payload: .preview, provider: .claude)
}

/// Entries from the App Group file; the app asks for a reload whenever it writes a new payload or a new main pick.
struct ProviderTimelineProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> QuotaEntry { .placeholder }
    func snapshot(for configuration: ProviderIntent, in context: Context) async -> QuotaEntry {
        .sample(provider: configuration.provider.providerID, pin: configuration.pin, isPreview: context.isPreview)
    }
    func timeline(for configuration: ProviderIntent, in context: Context) async -> Timeline<QuotaEntry> {
        Timeline(entries: QuotaEntry.entries(provider: configuration.provider.providerID, pin: configuration.pin),
                 policy: .after(QuotaEntry.nextReload))
    }
}

/// The all-tools overview and the pace widget.
struct OverviewTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> QuotaEntry { QuotaEntry(date: .now, payload: .preview, provider: nil) }
    func getSnapshot(in context: Context, completion: @escaping (QuotaEntry) -> Void) {
        completion(.sample(provider: nil, isPreview: context.isPreview))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<QuotaEntry>) -> Void) {
        completion(Timeline(entries: QuotaEntry.entries(provider: nil), policy: .after(QuotaEntry.nextReload)))
    }
}

extension DevicePayload {
    /// Gallery preview and placeholder content.
    /// IMPORTANT: Pass explicit `deviceName` to avoid `DeviceInfo.name` which calls `Host.current().localizedName`
    /// — that blocks or fails in widget extension sandbox, causing black previews in the widget gallery.
    static let preview: DevicePayload = {
        func w(_ id: String, _ kind: UsageWindow.Kind, _ title: String, _ pct: Double, hours: Double) -> UsageWindow {
            UsageWindow(id: id, kind: kind, title: title, usedPercent: pct, resetsAt: .now.addingTimeInterval(hours * 3600))
        }
        return DevicePayload(deviceID: "preview", deviceName: "MacBook Pro", snapshots: [
            UsageSnapshot(provider: .claude, account: nil, plan: "Max", windows: [w("session", .session, "Session", 42, hours: 2), w("weekly", .weekly, "Weekly", 61, hours: 70)], deviceName: "MacBook Pro"),
            UsageSnapshot(provider: .codex, account: nil, plan: "Plus", windows: [w("session", .session, "Session", 18, hours: 4), w("weekly", .weekly, "Weekly", 55, hours: 120)], deviceName: "MacBook Pro"),
            UsageSnapshot(provider: .cursor, account: nil, plan: "Pro", windows: [w("plan", .monthly, "Included total", 27, hours: 400)], deviceName: "MacBook Pro"),
        ], costs: [])
    }()
}
