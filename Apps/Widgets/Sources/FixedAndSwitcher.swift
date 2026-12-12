import AppIntents
import SwiftUI
import WidgetKit
import QuotaCore
import QuotaUI

// MARK: - Fixed single-tool widgets (no configuration step)

struct FixedProviderTimelineProvider: TimelineProvider {
    let provider: ProviderID
    func placeholder(in context: Context) -> QuotaEntry { QuotaEntry(date: .now, payload: .preview, provider: provider) }
    func getSnapshot(in context: Context, completion: @escaping (QuotaEntry) -> Void) {
        completion(.sample(provider: provider, isPreview: context.isPreview))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<QuotaEntry>) -> Void) {
        completion(Timeline(entries: QuotaEntry.entries(provider: provider), policy: .after(QuotaEntry.nextReload)))
    }
}

/// Helper building the configuration for one fixed tool; the three Widget types below wrap it.
struct FixedProviderWidget {
    let provider: ProviderID

    var kind: String { "cz.zmrhal.QuotaVadis.fixed.\(provider.rawValue)" }

    @MainActor var configuration: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: FixedProviderTimelineProvider(provider: provider)) { entry in
            ProviderWidgetView(entry: entry).widgetTheme(entry.payload)
        }
        // Plain strings only: an interpolated literal becomes a formatted LocalizedStringKey, which WidgetKit
        // rejects with a fatal error ("Formatted text for `description` is not supported").
        .configurationDisplayName(Text(verbatim: provider.displayName))
        .description(Text(verbatim: "\(provider.displayName) limits at a glance."))
        .supportedFamilies(families)
    }

    private var families: [WidgetFamily] {
        #if os(iOS)
        [.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline]
        #else
        [.systemSmall, .systemMedium]
        #endif
    }
}

struct ClaudeWidget: Widget { var body: some WidgetConfiguration { FixedProviderWidget(provider: .claude).configuration } }
struct CodexWidget: Widget { var body: some WidgetConfiguration { FixedProviderWidget(provider: .codex).configuration } }
struct CursorWidget: Widget { var body: some WidgetConfiguration { FixedProviderWidget(provider: .cursor).configuration } }
struct AntigravityWidget: Widget { var body: some WidgetConfiguration { FixedProviderWidget(provider: .gemini).configuration } }

// MARK: - Switcher: every tool in one compact widget, tabs on top

enum SwitcherSelection {
    static let key = "switcherProvider"
    static var defaults: UserDefaults { UserDefaults(suiteName: SharedStore.appGroup) ?? .standard }

    static var current: ProviderID {
        get { defaults.string(forKey: key).flatMap(ProviderID.init(rawValue:)) ?? .claude }
        set { defaults.set(newValue.rawValue, forKey: key) }
    }
}

/// Tapping a tab in the widget runs this; WidgetKit reloads the timeline afterwards.
struct SelectProviderIntent: AppIntent {
    static let title: LocalizedStringResource = "Show tool"
    static let isDiscoverable = false

    @Parameter(title: "Tool") var provider: String

    init() {}
    init(provider: ProviderID) { self.provider = provider.rawValue }

    func perform() async throws -> some IntentResult {
        if let id = ProviderID(rawValue: provider) { SwitcherSelection.current = id }
        return .result()
    }
}

struct SwitcherTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> QuotaEntry { QuotaEntry(date: .now, payload: .preview, provider: .claude) }
    func getSnapshot(in context: Context, completion: @escaping (QuotaEntry) -> Void) {
        completion(.sample(provider: SwitcherSelection.current, isPreview: context.isPreview))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<QuotaEntry>) -> Void) {
        completion(Timeline(entries: QuotaEntry.entries(provider: SwitcherSelection.current), policy: .after(QuotaEntry.nextReload)))
    }
}

struct SwitcherWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "cz.zmrhal.QuotaVadis.switcher", provider: SwitcherTimelineProvider()) { entry in
            SwitcherWidgetView(entry: entry).widgetTheme(entry.payload)
        }
        .configurationDisplayName("Switcher")
        .description("All tools in one compact widget. Tap a tab to switch.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct SwitcherWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: QuotaEntry

    private var available: [ProviderID] {
        let present = entry.payload?.snapshots.map(\.provider) ?? []
        return ProviderID.allCases.filter { present.contains($0) }
    }

    private var selected: ProviderID {
        let wanted = entry.provider ?? .claude
        return available.contains(wanted) ? wanted : (available.first ?? wanted)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            tabs
            // The same tile as the fixed widgets, for the tool on the selected tab; its own empty state otherwise.
            switch entry.tile(family.size, provider: selected) {
            case .success(let tile):
                // The tabs are buttons; the rest of the tile opens its main limit, as on the fixed widgets.
                ToolTileView(tile: tile, entry: entry, size: family.size, header: false)
                    .widgetURL(WidgetRoute.url(for: tile.main?.id))
            case .failure(let state):
                Spacer(minLength: 0)
                WidgetEmptyState(state: state, compact: true)
                Spacer(minLength: 0)
            }
        }
    }

    /// Tabs select tools; the selected one is bold on its accent and says so to VoiceOver.
    private var tabs: some View {
        HStack(spacing: 4) {
            ForEach(available.isEmpty ? ProviderID.allCases : available) { p in
                Button(intent: SelectProviderIntent(provider: p)) {
                    HStack(spacing: 3) {
                        if family != .systemSmall && available.count <= 3 {
                            ProviderMark(provider: p, size: 12)
                        }
                        Text(short(p))
                            .font(.caption2.weight(p == selected ? .bold : .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .background(
                        p == selected ? p.accent.opacity(0.18) : Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(p == selected ? .isSelected : [])
            }
        }
    }

    private func short(_ p: ProviderID) -> String {
        family == .systemSmall || available.count > 3 ? p.shortName : p.displayName
    }
}
