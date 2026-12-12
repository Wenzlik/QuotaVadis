import SwiftUI
import QuotaCore

/// One limit in the redesign (Docs/redesign-astra-6.3.md §3.1–3.2): the large main bar or a secondary card for the
/// two-up grid, both with pace, reset and the estimate. Renders `LimitPresentation` only; it never calls a
/// forecaster. Colour follows risk, the tick is the neutral even pace. Stands beside `LimitBar` until the popover is
/// switched over (phase C2).
public struct LimitCard: View {
    public enum Style: Sendable { case main, card }

    let entry: DisplayFrame.Entry
    let style: Style
    /// Opens the estimate's explanation (info button, VoiceOver action); nil hides both.
    let explain: (() -> Void)?
    @Environment(\.appTheme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.calendar) private var calendar
    @Environment(\.locale) private var locale

    public init(entry: DisplayFrame.Entry, style: Style = .main, explain: (() -> Void)? = nil) {
        self.entry = entry; self.style = style; self.explain = explain
    }

    public var body: some View {
        // The assessment is frozen at its measurement; the clock only moves resets, countdowns and expiry.
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let p = LimitPresentation(entry, now: context.date, calendar: calendar, locale: locale)
            Group {
                switch style {
                case .main: mainBar(p)
                case .card:
                    card(p)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(p.accessibilityLabel)
            .accessibilityActions {
                if let explain { Button("Explain estimate", action: explain) }
            }
        }
    }

    // MARK: Main bar: 13 pt title, 18 pt percentage, 10 pt track, 12 pt metadata, 13 pt warning.

    private func mainBar(_ p: LimitPresentation) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(p.title).font(.system(size: 13)).lineLimit(1)
                Spacer(minLength: 6)
                Text(p.percentText)
                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
                    .foregroundStyle(p.tone == .muted ? HierarchicalShapeStyle.secondary : .primary)
                Text(p.leftText.map { "\(p.usedSuffix) · \($0)" } ?? p.usedSuffix)
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            bar(p, height: 10)
            HStack(alignment: .firstTextBaseline) {
                if let reset = p.reset { Text(reset) }
                Spacer(minLength: 6)
                if let countdown = p.resetCountdown { Text(countdown).monospacedDigit() }
            }
            .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            if let pace = p.pace { row(pace, help: p.paceHelp) }
            if let status = p.status { statusBlock(p, status: status, size: 13) }
            if let estimate = p.estimate { row(estimate, info: true) }
            if let scenario = p.scenario { scenarioLine(scenario, size: 12) }
        }
    }

    // MARK: Secondary card: 13 pt value, 6 pt track, 11 pt supporting text.

    private func card(_ p: LimitPresentation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(p.title).font(.system(size: 11)).lineLimit(2)
                Spacer(minLength: 4)
                Text(p.percentText)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(p.tone == .muted ? HierarchicalShapeStyle.secondary : .primary)
            }
            bar(p, height: 6)
            Group {
                if let reset = p.compactReset ?? p.reset { Text(reset) }
                if let pace = p.compactPace { Text(pace).help(p.paceHelp ?? "") }
                if let status = p.status { statusBlock(p, status: status, size: 11) }
                if let estimate = p.compactEstimate {
                    HStack(spacing: 3) {
                        Text(estimate)
                        if explain != nil { infoButton }
                    }
                }
                if let scenario = p.scenario { scenarioLine(scenario, size: 11) }
            }
            .font(.system(size: 11)).foregroundStyle(.secondary)
            .lineLimit(3).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Parts

    private func bar(_ p: LimitPresentation, height: CGFloat) -> some View {
        GlowBar(percent: p.usedPercent, height: height, marker: p.marker, fill: fill(p.tone))
            .help(p.paceHelp ?? "")
    }

    /// Risk drives the fill; neutral is ink, not a verdict.
    private func fill(_ tone: LimitPresentation.Tone) -> Color {
        switch tone {
        case .danger: warningColor(.danger, theme: theme, increasedContrast: contrast == .increased)
        case .watch: warningColor(.watch, theme: theme, increasedContrast: contrast == .increased)
        case .muted: Color.secondary.opacity(0.45)
        case .neutral: theme == .goodLimits ? GoodLimitsTheme.usageFill(0) : Color.primary.opacity(0.55)
        }
    }

    /// "7-day pace   31% used / 33% elapsed" with its qualifier under the value.
    private func row(_ line: LimitPresentation.Line, help: String? = nil, info: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(line.label).foregroundStyle(.secondary).frame(minWidth: 72, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(line.value).monospacedDigit()
                if let detail = line.detail { Text(detail).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            if info, explain != nil { infoButton }
        }
        .font(.system(size: 12))
        .fixedSize(horizontal: false, vertical: true)
        .help(help ?? "")
    }

    /// The warning lines carry the warning colour, with a shape so colour is never the only cue.
    /// A Likely or Watch time replaces the estimate line, so the explanation opens from the warning (§3.1).
    private func statusBlock(_ p: LimitPresentation, status: String, size: CGFloat) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 3) {
            statusLines(p, status: status, size: size)
            if explain != nil, p.estimate == nil, p.state == .likely || p.state == .watch { infoButton }
        }
    }

    private func statusLines(_ p: LimitPresentation, status: String, size: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Label {
                Text(status)
            } icon: {
                if let symbol = Self.symbol(p) { Image(systemName: symbol) }
            }
            .font(.system(size: size, weight: p.tone == .danger ? .semibold : .regular))
            .limitToneStyle(p.tone)
            ForEach(p.statusNotes, id: \.self) { note in
                Text(note).font(.system(size: max(11, size - 1))).limitToneStyle(p.tone == .muted ? .muted : p.tone)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func scenarioLine(_ text: String, size: CGFloat) -> some View {
        Label {
            Text(text).foregroundStyle(.primary)
        } icon: {
            Image(systemName: "waveform.path").foregroundStyle(.secondary)
        }
        .font(.system(size: size))
        .fixedSize(horizontal: false, vertical: true)
    }

    private var infoButton: some View {
        Button { explain?() } label: { Image(systemName: "info.circle") }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Explain this estimate")
            .accessibilityLabel("Explain estimate")
    }

    /// Stop for reached, triangle for likely, diamond for watch, clock for a dated reading (§4.5).
    static func symbol(_ p: LimitPresentation) -> String? {
        switch p.state {
        case .reached: "xmark.octagon.fill"
        case .likely: "exclamationmark.triangle.fill"
        case .watch: "diamond.fill"
        case .unavailable: "clock"
        case .within, .uncertain: nil
        }
    }
}
