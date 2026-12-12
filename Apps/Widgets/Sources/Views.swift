import SwiftUI
import WidgetKit
import QuotaCore
import QuotaUI

extension View {
    /// Theme from the Settings choice the app mirrors into the App Group, Auto resolved against the payload this
    /// widget already read. Only GoodLimits.ai restyles widgets; Observatory never did and still does not, so on the
    /// widget's system background it reads as the standard look (its dark-only warning text would be unreadable).
    func widgetTheme(_ payload: DevicePayload?) -> some View {
        let resolved = SharedStore.appTheme.resolved(for: payload?.snapshots ?? [])
        let theme: AppTheme = resolved == .observatory ? .standard : resolved
        return environment(\.appTheme, theme)
            .containerBackground(theme == .goodLimits ? AnyShapeStyle(GoodLimitsTheme.background) : AnyShapeStyle(.background),
                                 for: .widget)
    }
}

/// The one place a widget says "nothing to show, and here is why". Never a blank tile: a desktop widget that
/// renders only whitespace is indistinguishable from a broken one, which is exactly how this bug was reported.
struct WidgetEmptyState: View {
    let state: WidgetContentState
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            HStack(spacing: 6) {
                Image(systemName: state.symbol)
                    .font(compact ? .caption.weight(.semibold) : .callout.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(state.headline)
                    .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
            }
            Text(state.detail)
                .font(compact ? .caption2 : .caption)
                .foregroundStyle(.secondary)
                .lineLimit(compact ? 3 : 4)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Above numbers that come from the last payload decoded, because the file is missing or unreadable: "Last known ·
/// Measured 06:23" on a tile, "Last known · Updated 06:23" above several accounts. The numbers keep their own
/// measurement times and age to stale like any others; why the file failed is spoken.
struct LastKnownNote: View {
    let failure: SharedStore.ReadFailure
    /// "Measured 06:23", "Stale · measured 06:23", "Updated 06:23".
    let dated: String

    init(failure: SharedStore.ReadFailure, dated: String) {
        self.failure = failure; self.dated = dated
    }

    /// Several accounts: when the payload was written.
    init(failure: SharedStore.ReadFailure, payload: DevicePayload, now: Date) {
        self.init(failure: failure, dated: "Updated \(payload.updatedAt.resetClockLabel(now: now))")
    }

    var body: some View {
        Label { Text(verbatim: "Last known · \(dated)") } icon: { Image(systemName: "clock.arrow.circlepath") }
            .font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "Last known. \(dated). \(failure.headline)"))
    }
}

extension LimitPresentation.Tone {
    /// The bar's fill: risk only (§3.1); neutral is ink, not a verdict. As `LimitCard`.
    func fill(_ theme: AppTheme) -> Color {
        switch self {
        case .danger: warningColor(.danger, theme: theme)
        case .watch: warningColor(.watch, theme: theme)
        case .muted: Color.secondary.opacity(0.45)
        case .neutral: theme == .goodLimits ? GoodLimitsTheme.usageFill(0) : Color.primary.opacity(0.55)
        }
    }
}

extension LimitPresentation {
    /// What a surface without room for a forecast's qualifier says (§3.5): reached, the measured headroom, or the
    /// dated reading; never a predicted time.
    var measuredStatus: String? {
        switch state {
        case .reached, .unavailable: status
        case .likely, .watch: leftText
        case .within, .uncertain: nil
        }
    }

    /// "Resets Wed 22:57 · 7d · near even": absolute, since a countdown on a tile can freeze.
    var resetAndPace: String { [reset, compactPace].compactMap { $0 }.joined(separator: " · ") }
}

/// One limit in widget density, from the same `LimitPresentation` as the cards: title, measured percent, the bar with
/// the neutral even tick, reset, pace and the warning with its shape (§3.5). Re-evaluated at the entry's date.
struct WidgetLimitView: View {
    enum Style { case main, sibling, row }

    let entry: DisplayFrame.Entry
    let now: Date
    var style: Style = .main
    /// false: measured information only.
    var forecast = true
    /// A row of the overview: its provider mark and account name before the limit.
    var provider: ProviderID?
    var name: String?
    @Environment(\.appTheme) private var theme

    var body: some View {
        let p = LimitPresentation(entry, now: now)
        Group {
            switch style {
            case .main: main(p)
            case .sibling: sibling(p)
            case .row: row(p)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [name, p.accessibilityLabel].compactMap { $0 }.joined(separator: ". ")))
    }

    private func main(_ p: LimitPresentation) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: p.title).font(.caption.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 4)
                percent(p, font: .headline.weight(.semibold).monospacedDigit())
                Text(verbatim: p.usedSuffix).font(.caption2).foregroundStyle(.secondary)
            }
            bar(p, height: 7)
            statusLine(p)
            Text(verbatim: p.resetAndPace).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            if forecast, p.status == nil, let estimate = p.compactEstimate {
                Text(verbatim: estimate).font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
    }

    /// A secondary limit beside the others: percent, a thin bar, reset and pace in one line.
    private func sibling(_ p: LimitPresentation) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                if let symbol = p.state.symbol { Image(systemName: symbol).font(.caption2).limitToneStyle(p.tone) }
                Text(verbatim: p.title).font(.caption2).lineLimit(1)
                Spacer(minLength: 2)
                percent(p, font: .caption2.weight(.semibold).monospacedDigit())
            }
            bar(p, height: 4, marker: false)
            Text(verbatim: [p.compactReset ?? p.reset, p.compactPace].compactMap { $0 }.joined(separator: " · "))
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
        }
    }

    /// An overview row: "◆ Codex · Weekly   Thu 09:00   11%", the bar, and with room the warning line.
    private func row(_ p: LimitPresentation) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if let provider { ProviderMark(provider: provider, size: 13) }
                if let symbol = p.state.symbol { Image(systemName: symbol).font(.caption2).limitToneStyle(p.tone) }
                Text(verbatim: [name, p.title].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 4)
                if let reset = p.compactReset {
                    Text(verbatim: reset.components(separatedBy: " · ").first ?? reset).font(.caption2).foregroundStyle(.secondary)
                }
                percent(p, font: .caption.weight(.semibold).monospacedDigit())
            }
            bar(p, height: 5, marker: false)
            if forecast { statusLine(p) }
        }
    }

    private func percent(_ p: LimitPresentation, font: Font) -> some View {
        Text(verbatim: p.percentText)
            .font(font)
            .foregroundStyle(p.tone == .muted ? HierarchicalShapeStyle.secondary : .primary)
            .privacySensitive()
    }

    private func bar(_ p: LimitPresentation, height: CGFloat, marker: Bool = true) -> some View {
        GlowBar(percent: p.usedPercent, height: height, marker: marker ? p.marker : nil, fill: p.tone.fill(theme))
            .widgetAccentable()
    }

    /// The warning in its tone with its shape, so tinted and monochrome rendering keep the state. A predicted time
    /// says where it comes from: "Likely full around 01:06 · blended estimate".
    @ViewBuilder private func statusLine(_ p: LimitPresentation) -> some View {
        if let text = forecast ? p.status.map({ [$0, p.statusSource].compactMap { $0 }.joined(separator: " · ") }) : p.measuredStatus {
            Label {
                Text(verbatim: text)
            } icon: {
                if let symbol = p.state.symbol { Image(systemName: symbol) }
            }
            .font(.caption2.weight(p.tone == .danger ? .semibold : .regular))
            .limitToneStyle(p.tone)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// "! Spark 100%": the one line a tile keeps for a sibling more urgent than its main limit (§3.5).
struct UrgentSiblingLine: View {
    let entry: DisplayFrame.Entry
    let now: Date

    var body: some View {
        let p = LimitPresentation(entry, now: now)
        Label {
            Text(verbatim: "\(p.title) \(p.percentText)").privacySensitive()
        } icon: {
            Image(systemName: p.state.symbol ?? "exclamationmark.triangle.fill")
        }
        .font(.caption2.weight(.semibold))
        .limitToneStyle(p.tone)
        .lineLimit(1)
        .accessibilityLabel(Text(verbatim: p.accessibilityLabel))
    }
}

/// Credit lines of a tile without a limit to draw: a balance or an uncapped meter, never a blank tile.
struct WidgetCreditLines: View {
    let credits: [UsageCredits]
    var count = 2

    var body: some View {
        ForEach(credits.prefix(count)) { line in
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: line.title).font(.caption2)
                Spacer(minLength: 4)
                Text(verbatim: line.valueLabel()).font(.caption2.weight(.semibold).monospacedDigit()).privacySensitive()
            }
        }
    }
}

extension DevicePayload {
    /// "Measured 06:23", "Stale · measured 06:23": absolute, since "5 min ago" freezes between timeline entries.
    func measuredLabel(_ snapshot: UsageSnapshot, now: Date) -> String {
        let health = self.status(for: snapshot)
        let clock = snapshot.fetchedAt.resetClockLabel(now: now)
        switch health.freshness(now: now) {
        case .fresh: return "Measured \(clock)"
        case .stale: return "Stale · measured \(clock)"
        case .error, .unavailable: return health.label(now: now)
        }
    }
}

/// A Tool or Switcher tile (§3.5): the main limit, by the panel's selection, then siblings or the one urgent line.
struct ToolTileView: View {
    let tile: WidgetTile
    let entry: QuotaEntry
    let size: WidgetSize
    /// The switcher's tabs already name the tool; an alias for a second account still shows.
    var header = true

    private var measured: String { entry.payload?.measuredLabel(tile.snapshot, now: entry.date) ?? "" }

    var body: some View {
        let named = header || tile.name != tile.snapshot.provider.displayName
        VStack(alignment: .leading, spacing: 3) {
            if named {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    if header { ProviderMark(provider: tile.snapshot.provider, size: size == .small ? 14 : 16) }
                    Text(verbatim: tile.name).font((size == .small ? Font.caption : .subheadline).weight(.semibold)).lineLimit(1)
                    if size != .small {
                        Spacer(minLength: 4)
                        Text(verbatim: measured).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            if let lastKnown = entry.lastKnown {
                LastKnownNote(failure: lastKnown, dated: measured)
            } else if size == .small || !named {
                Text(verbatim: measured).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let main = tile.main {
                WidgetLimitView(entry: main, now: entry.date, forecast: size.showsForecast)
            } else {
                WidgetCreditLines(credits: tile.credits)
            }
            if !tile.siblings.isEmpty {
                HStack(alignment: .top, spacing: 10) {
                    ForEach(tile.siblings) { sibling in
                        WidgetLimitView(entry: sibling, now: entry.date, style: .sibling).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            if let urgent = tile.urgent { UrgentSiblingLine(entry: urgent, now: entry.date) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Single tool: the main limit on small, with two siblings on medium, Lock Screen accessories.
struct ProviderWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "cz.zmrhal.QuotaVadis.provider", intent: ProviderIntent.self, provider: ProviderTimelineProvider()) { entry in
            ProviderWidgetView(entry: entry).widgetTheme(entry.payload)
        }
        .configurationDisplayName("Tool usage")
        .description("How much of one tool's quota is used.")
        .supportedFamilies(supported)
    }

    private var supported: [WidgetFamily] {
        #if os(iOS)
        [.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline]
        #else
        [.systemSmall, .systemMedium]
        #endif
    }
}

struct ProviderWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: QuotaEntry

    var body: some View {
        switch entry.tile(family.size) {
        case .success(let tile):
            content(tile).widgetURL(WidgetRoute.url(for: tile.main?.id))
        case .failure(let state):
            empty(state)
        }
    }

    @ViewBuilder private func content(_ tile: WidgetTile) -> some View {
        #if os(iOS)
        switch family {
        case .accessoryCircular: circular(tile)
        case .accessoryRectangular: rectangular(tile)
        case .accessoryInline: inline(tile)
        default: ToolTileView(tile: tile, entry: entry, size: family.size)
        }
        #else
        ToolTileView(tile: tile, entry: entry, size: family.size)
        #endif
    }

    @ViewBuilder private func empty(_ state: WidgetContentState) -> some View {
        switch family {
        case .accessoryInline: Text(state.headline)
        case .accessoryCircular: Image(systemName: state.symbol)
        case .accessoryRectangular: WidgetEmptyState(state: state, compact: true)
        default: WidgetEmptyState(state: state)
        }
    }

    #if os(iOS)
    /// The measured percent around its mark; a dated or missing reading shows its shape, never a number or 0.
    @ViewBuilder private func circular(_ tile: WidgetTile) -> some View {
        let p = tile.main.map { LimitPresentation($0, now: entry.date) }
        if let p, let percent = WidgetContent.glancePercent(p) {
            Gauge(value: min(1, max(0, p.usedPercent / 100))) {
                Image(systemName: p.state.symbol ?? "flame.fill")
            } currentValueLabel: {
                Text(verbatim: percent.replacingOccurrences(of: "%", with: "")).privacySensitive()
            }
            .gaugeStyle(.accessoryCircular)
            .widgetAccentable()
            .accessibilityLabel(Text(verbatim: p.accessibilityLabel))
        } else {
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 1) {
                    Image(systemName: p?.state.symbol ?? "clock")
                    Text(verbatim: tile.snapshot.provider.shortName).font(.caption2).lineLimit(1).minimumScaleFactor(0.6)
                }
            }
            .accessibilityLabel(Text(verbatim: p?.accessibilityLabel ?? tile.name))
        }
    }

    /// "Cursor / Grok Bot / 31% · Wed 22:57".
    private func rectangular(_ tile: WidgetTile) -> some View {
        let p = tile.main.map { LimitPresentation($0, now: entry.date) }
        return VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: tile.name).font(.headline).lineLimit(1).widgetAccentable()
            if let p {
                Label {
                    Text(verbatim: p.title).lineLimit(1)
                } icon: {
                    if let symbol = p.state.symbol { Image(systemName: symbol) }
                }
                .font(.caption)
                let clock = p.compactReset?.components(separatedBy: " · ").first
                Text(verbatim: WidgetContent.glancePercent(p).map { [$0, clock].compactMap { $0 }.joined(separator: " · ") }
                     ?? (p.status ?? p.reset ?? ""))
                    .font(.caption.monospacedDigit()).lineLimit(1)
            } else {
                // A balance carries no state of its own: its measurement time says how old it is.
                WidgetCreditLines(credits: tile.credits, count: 1)
                Text(verbatim: entry.payload?.measuredLabel(tile.snapshot, now: entry.date) ?? "")
                    .font(.caption).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .privacySensitive()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// "Grok Bot 31% · Wed 22:57", or "Grok Bot · Last measured at 06:23".
    private func inline(_ tile: WidgetTile) -> some View {
        let p = tile.main.map { LimitPresentation($0, now: entry.date) }
        let text: String
        if let p, let percent = WidgetContent.glancePercent(p) {
            text = [p.title + " " + percent, p.compactReset?.components(separatedBy: " · ").first].compactMap { $0 }.joined(separator: " · ")
        } else if p == nil, let credit = tile.credits.first {
            // A balance: its amount while current; once stale its age, not an old number.
            let fresh = entry.payload.map { $0.status(for: tile.snapshot).freshness(now: entry.date) == .fresh } ?? false
            text = [tile.name, fresh ? credit.valueLabel() : entry.payload?.measuredLabel(tile.snapshot, now: entry.date)]
                .compactMap { $0 }.joined(separator: " · ")
        } else {
            text = [p?.title ?? tile.name, p?.status].compactMap { $0 }.joined(separator: " · ")
        }
        return Label {
            Text(verbatim: text).privacySensitive()
        } icon: {
            if let symbol = p?.state.symbol { Image(systemName: symbol) }
        }
    }
    #endif
}

/// All tools at once (§3.5): one row per account, the most severe first, with the main bar each provider shows in the
/// app; large adds the warning line and the next limits.
struct OverviewWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "cz.zmrhal.QuotaVadis.overview", provider: OverviewTimelineProvider()) { entry in
            OverviewWidgetView(entry: entry).widgetTheme(entry.payload)
        }
        .configurationDisplayName("All tools")
        .description("Claude Code, Codex and Cursor side by side. Limits only, no cost estimates.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

struct OverviewWidgetView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.appTheme) private var theme
    let entry: QuotaEntry

    private var large: Bool { family == .systemLarge || family == .systemExtraLarge }

    var body: some View {
        if let payload = entry.payload, entry.state.isReady {
            let result = entry.rows(family.size.overviewRows)
            VStack(alignment: .leading, spacing: large ? 7 : 4) {
                if large { header(payload) }
                if let lastKnown = entry.lastKnown { LastKnownNote(failure: lastKnown, payload: payload, now: entry.date) }
                ForEach(result.rows) { row in
                    Link(destination: WidgetRoute.url(for: row.main?.id)) { rowView(row) }
                }
                Spacer(minLength: 0)
                footer(payload, overflow: result.overflow)
            }
            .widgetURL(WidgetRoute.url(for: nil))
        } else {
            WidgetEmptyState(state: entry.state)
        }
    }

    /// "1 at risk · 1 unknown      Work Mac".
    private func header(_ payload: DevicePayload) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: AssessmentEngine.companion(payload, now: entry.date).display(at: entry.date).statusLabel)
                .font(.caption.weight(.semibold)).lineLimit(1)
            Spacer(minLength: 4)
            Text(verbatim: payload.deviceName).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    @ViewBuilder private func rowView(_ row: WidgetRow) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let main = row.main {
                WidgetLimitView(entry: main, now: entry.date, style: .row, forecast: large,
                                provider: row.snapshot.provider, name: row.name)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    ProviderMark(provider: row.snapshot.provider, size: 13)
                    Text(verbatim: row.name).font(.caption.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(verbatim: row.snapshot.credits.first?.valueLabel() ?? "No limits")
                        .font(.caption2).foregroundStyle(.secondary).privacySensitive()
                }
            }
            if large {
                if let urgent = row.urgent { UrgentSiblingLine(entry: urgent, now: entry.date) }
                let others = row.siblings.filter { $0.id != row.urgent?.id }
                if !others.isEmpty {
                    Text(verbatim: others.map { entry in
                        let p = LimitPresentation(entry, now: self.entry.date)
                        return "\(p.title) \(p.percentText)"
                    }.joined(separator: "   "))
                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1).privacySensitive()
                }
            }
        }
    }

    private func footer(_ payload: DevicePayload, overflow: Int) -> some View {
        HStack(spacing: 4) {
            if overflow > 0 {
                Text(verbatim: "+\(overflow) more").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if !large {
                // Checked secondary ink: `.tertiary` falls under 4.5:1 on the light widget background.
                Text(verbatim: payload.deviceName).font(.caption2)
                    .foregroundStyle(paletteColor(WarningPalette.secondaryText, theme: theme)).lineLimit(1)
            }
        }
    }
}
