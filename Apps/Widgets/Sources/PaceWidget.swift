import SwiftUI
import WidgetKit
import QuotaCore
import QuotaUI

// MARK: - Widget Definition

/// Pace (§3.5): the measured bar with the neutral even tick, never an implied time series. One comparison in small,
/// one with both numbers and the explanation in medium, two in large, four in extra large. The limits are the main
/// bars the app shows, the most severe account first.
struct PaceWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "cz.zmrhal.QuotaVadis.pace", provider: OverviewTimelineProvider()) { entry in
            PaceWidgetView(entry: entry).widgetTheme(entry.payload)
        }
        .configurationDisplayName("Quota pace")
        .description("See whether a provider's quota lasts until it resets.")
        .supportedFamilies(families)
    }

    private var families: [WidgetFamily] {
        #if os(iOS)
        [.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge]
        #else
        [.systemSmall, .systemMedium, .systemLarge]
        #endif
    }
}

// MARK: - Widget Views

struct PaceWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: QuotaEntry

    var body: some View {
        let rows = entry.rows(family.size.paceComparisons).rows.filter { $0.main != nil }
        if entry.state.isReady, !rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if let lastKnown = entry.lastKnown, let payload = entry.payload {
                    LastKnownNote(failure: lastKnown, payload: payload, now: entry.date)
                }
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { Divider().opacity(0.3) }
                    if let main = row.main {
                        Link(destination: WidgetRoute.url(for: main.id)) {
                            PaceComparison(row: row, entry: main, now: entry.date, detailed: family != .systemSmall,
                                           explains: family == .systemMedium)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .widgetURL(WidgetRoute.url(for: rows.first?.main?.id))
        } else {
            WidgetEmptyState(state: entry.state.isReady ? .noLimits(nil) : entry.state)
        }
    }
}

/// "7-day pace · Cursor", "Grok Bot 31%", the bar with the even tick, "31% used / 33% elapsed · Near even".
struct PaceComparison: View {
    let row: WidgetRow
    let entry: DisplayFrame.Entry
    let now: Date
    /// Both numbers and the qualifier; small says "7d · 2 pts below".
    var detailed = true
    /// The pace tooltip's sentence (medium, one comparison).
    var explains = false
    @Environment(\.appTheme) private var theme

    var body: some View {
        let p = LimitPresentation(entry, now: now)
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                ProviderMark(provider: row.snapshot.provider, size: 12)
                Text(verbatim: row.name).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                if let label = p.pace?.label { Text(verbatim: label).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if let symbol = p.state.symbol { Image(systemName: symbol).font(.caption2).limitToneStyle(p.tone) }
                Text(verbatim: p.title).font(.caption.weight(.semibold)).lineLimit(1)
                Spacer(minLength: 4)
                Text(verbatim: p.percentText)
                    .font(.callout.weight(.semibold).monospacedDigit())
                    .foregroundStyle(p.tone == .muted ? HierarchicalShapeStyle.secondary : .primary)
                    .privacySensitive()
            }
            GlowBar(percent: p.usedPercent, height: 7, marker: p.marker, fill: p.tone.fill(theme)).widgetAccentable()
            comparison(p)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "\(row.name). \(p.accessibilityLabel)"))
    }

    @ViewBuilder private func comparison(_ p: LimitPresentation) -> some View {
        if p.state == .unavailable {
            // A dated reading: when it was measured, no pace from it.
            Text(verbatim: p.status ?? "Reading unavailable").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        } else if let pace = p.pace {
            if detailed {
                Text(verbatim: [pace.value, pace.detail].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption2).lineLimit(1).minimumScaleFactor(0.8)
                if explains, let help = p.paceHelp {
                    Text(verbatim: help).font(.caption2).foregroundStyle(.secondary).lineLimit(3).minimumScaleFactor(0.9)
                }
            } else {
                Text(verbatim: p.compactPace ?? pace.value).font(.caption2).lineLimit(1).minimumScaleFactor(0.8)
            }
            if let reset = p.reset { Text(verbatim: reset).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
        } else {
            Text(verbatim: "Window length unknown").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

// MARK: - Preview

#Preview("Small", as: .systemSmall) {
    PaceWidget()
} timeline: {
    QuotaEntry(date: .now, payload: .preview, provider: nil)
}

#Preview("Medium", as: .systemMedium) {
    PaceWidget()
} timeline: {
    QuotaEntry(date: .now, payload: .preview, provider: nil)
}

#Preview("Large", as: .systemLarge) {
    PaceWidget()
} timeline: {
    QuotaEntry(date: .now, payload: .preview, provider: nil)
}
