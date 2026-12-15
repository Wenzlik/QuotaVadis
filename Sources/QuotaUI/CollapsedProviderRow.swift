import SwiftUI
import QuotaCore

/// A provider card collapsed to one fixed-height line: mark, account, the main limit's percentage with a mini bar, and
/// its reset; without a reading, a short status instead. Clicking the line (or its chevron) expands the card, the
/// right chevron opens the details. Presentation only: the account still counts in Most at risk, alerts, the menu bar
/// and widgets (`CollapsedCards`).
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
    let showDetails: (() -> Void)?
    let expand: () -> Void
    @Environment(\.appTheme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.calendar) private var calendar

    /// Fixed, so collapsing and refreshing never shift the cards below.
    public static let height: CGFloat = 24

    public init(provider: ProviderID, title: String, state: ProviderState?, entries: [DisplayFrame.Entry], pick: String?,
                now: Date, isLoading: Bool = false, showDetails: (() -> Void)? = nil, expand: @escaping () -> Void) {
        self.provider = provider; self.title = title; self.state = state; self.entries = entries; self.pick = pick
        self.now = now; self.isLoading = isLoading; self.showDetails = showDetails; self.expand = expand
    }

    public var body: some View {
        let main = state?.snapshot.flatMap { LimitSelection.layout($0, entries: entries, pick: pick, expanded: false).main }
        let reading = main.map { LimitPresentation($0, now: now, calendar: calendar, locale: AppLocale.current) }
        let status = CollapsedCards.status(for: state, loading: isLoading) ?? (reading == nil ? "No limits reported" : nil)
        HStack(spacing: 6) {
            Button(action: expand) {
                HStack(spacing: 6) {
                    ProviderMark(provider: provider, size: 18)
                    // The only part that gives way: a long account name truncates, the reading never does.
                    Text(title).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.tail).layoutPriority(-1)
                    Spacer(minLength: 6)
                    if let reading {
                        summary(reading)
                    } else if let status {
                        if isLoading { ProgressView().controlSize(.small) }
                        Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    }
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Expand \(title)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Expand \(title)")
            .accessibilityValue(reading?.accessibilityLabel ?? status ?? "")
            .accessibilityAddTraits(.isButton)
            if let showDetails {
                Button(action: showDetails) { Image(systemName: "chevron.right").font(.caption.weight(.semibold)) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Open \(title) details")
                    .accessibilityLabel("\(title) details")
            }
        }
        .frame(height: Self.height)
        // Text in ink checked on the card's surface, as on `LimitCard`; warnings come from `WarningPalette` (§3.7).
        .foregroundStyle(paletteColor(WarningPalette.primaryText, theme: theme), paletteColor(WarningPalette.secondaryText, theme: theme))
    }

    /// "97%" in its risk tone, a 4 pt bar in the same tone, "22:57 · 36m" (or "Reset time unknown").
    private func summary(_ p: LimitPresentation) -> some View {
        HStack(spacing: 6) {
            Text(p.percentText).font(.caption.weight(.semibold).monospacedDigit()).lineLimit(1).fixedSize()
                .limitToneStyle(p.tone)
            GlowBar(percent: p.usedPercent, height: 4, fill: toneFill(p.tone, theme: theme, increasedContrast: contrast == .increased))
                .frame(width: 40)
            if let reset = p.compactReset ?? p.reset {
                Text(reset).font(.caption2).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            }
        }
        .fixedSize()
        .layoutPriority(1)
    }
}
