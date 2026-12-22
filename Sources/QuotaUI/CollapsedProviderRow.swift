import SwiftUI
import QuotaCore

/// One account as a line: mark, name, the main limit's percentage with a mini bar, and when it runs out or resets;
/// without a reading, a short status instead. A collapsed card in Standard (one fixed-height line), every account in
/// Simple (`extras`), where each other limit that is reached, likely or in the menu bar follows as its own line.
/// Clicking any of them opens the card. Presentation only: the account still counts in Most at risk, alerts, the menu
/// bar and widgets (`CollapsedCards`).
public struct CollapsedProviderRow: View {
    let provider: ProviderID
    let title: String
    /// nil: never read yet.
    let state: ProviderState?
    let entries: [DisplayFrame.Entry]
    /// The saved main pick, as `ProviderSection` takes it.
    let pick: String?
    let now: Date
    let isLoading: Bool
    /// Simple: lines for the account's other urgent limits.
    let extras: Bool
    /// The limits the status item shows now: in Simple each gets a line (§3.3). Lines carry no mark.
    let menuBarSources: Set<LimitID>
    let expand: () -> Void
    @Environment(\.appTheme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.calendar) private var calendar

    /// Fixed, so collapsing and refreshing never shift the cards below.
    public static let height: CGFloat = 24

    public init(provider: ProviderID, title: String, state: ProviderState?, entries: [DisplayFrame.Entry], pick: String?,
                now: Date, isLoading: Bool = false, extras: Bool = false, menuBarSources: Set<LimitID> = [],
                expand: @escaping () -> Void) {
        self.provider = provider; self.title = title; self.state = state; self.entries = entries; self.pick = pick
        self.now = now; self.isLoading = isLoading; self.extras = extras; self.menuBarSources = menuBarSources; self.expand = expand
    }

    public var body: some View {
        let lines = state?.snapshot.map { LimitSelection.lines($0, entries: entries, pick: pick, menuBarSources: menuBarSources) }
        VStack(alignment: .leading, spacing: 6) {
            accountLine(lines)
                .frame(minHeight: Self.height, maxHeight: extras ? nil : Self.height)
            if extras, let lines {
                ForEach(lines.extras) { extraLine($0) }
            }
        }
        // Text in ink checked on the card's surface, as on `LimitCard`; warnings come from `WarningPalette` (§3.7).
        .foregroundStyle(paletteColor(WarningPalette.primaryText, theme: theme), paletteColor(WarningPalette.secondaryText, theme: theme))
    }

    /// "Show details for Cursor" where the click opens the detail, "Expand Cursor" where it returns the card.
    private var actionLabel: String { extras ? "Show details for \(title)" : "Expand \(title)" }

    private func presentation(_ entry: DisplayFrame.Entry) -> LimitPresentation {
        LimitPresentation(entry, now: now, calendar: calendar, locale: AppLocale.current)
    }

    private func accountLine(_ lines: LimitSelection.Lines?) -> some View {
        let reading = lines?.main.map { presentation($0) }
        let status = CollapsedCards.status(for: state, loading: isLoading) ?? (reading == nil ? "No limits reported" : nil)
        // The line does not name its limit, so another one standing in for a missing pick must.
        let notice = state?.snapshot.flatMap { snapshot in
            lines.flatMap { ProviderSection.unavailablePickNotice(snapshot, layout: $0.layout) }
        }
        let spoken = [notice, reading?.glance(isMain: true).accessibilityLabel ?? status].compactMap { $0 }.joined(separator: " ")
        return Button(action: expand) {
            HStack(spacing: 6) {
                ProviderMark(provider: provider, size: 18)
                // The only part that gives way: a long account name truncates, the reading never does.
                Text(title).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.tail).layoutPriority(-1)
                if let boost = reading?.boost { BoostBadge(boost) }
                if notice != nil, let reading {
                    Text(reading.title).font(.caption2).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1)
                }
                Spacer(minLength: 6)
                if let reading {
                    summary(reading)
                } else if let status {
                    if isLoading { ProgressView().controlSize(.small) }
                    Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                }
                Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .rotationEffect(.degrees(extras ? -90 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // In Simple the first read shows this line whatever the click would change.
        .disabled(extras && isLoading)
        .help(notice ?? actionLabel)
        .accessibilityLabel(actionLabel)
        .accessibilityValue(spoken)
    }

    /// "Session  97%  ▬▬  full ~22:57", indented under the account's name.
    private func extraLine(_ entry: DisplayFrame.Entry) -> some View {
        let reading = presentation(entry)
        return Button(action: expand) {
            HStack(spacing: 6) {
                Text(reading.title).font(.caption).lineLimit(1).truncationMode(.tail).layoutPriority(-1)
                if let boost = reading.boost { BoostBadge(boost) }
                Spacer(minLength: 6)
                summary(reading)
            }
            .padding(.leading, 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(actionLabel)
        .accessibilityLabel(reading.glance(isMain: true).accessibilityLabel)
    }

    /// "97%" in its risk tone, a 4 pt bar in the same tone, then the state's symbol and "full ~22:57" or the reset.
    private func summary(_ p: LimitPresentation) -> some View {
        HStack(spacing: 6) {
            Text(p.percentText).font(.caption.weight(.semibold).monospacedDigit()).lineLimit(1).fixedSize()
                .limitToneStyle(p.tone)
            GlowBar(percent: p.usedPercent, height: 4, fill: toneFill(p.tone, theme: theme, increasedContrast: contrast == .increased))
                .frame(width: 40)
            HStack(spacing: 3) {
                if let symbol = p.state.symbol { Image(systemName: symbol).limitToneStyle(p.tone) }
                Text(p.when.text).lineLimit(1).fixedSize().limitToneStyle(p.when.tone)
            }
            .font(.caption2)
        }
        .fixedSize()
        .layoutPriority(1)
    }
}
