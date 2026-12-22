import SwiftUI
import QuotaCore

extension DynamicTypeSize {
    /// From this size on (§3.4) secondary cards stack in one column and limit text wraps instead of truncating.
    public static let stacksLimitCards: DynamicTypeSize = .xxLarge
}

/// "2x" beside a limit's name while a promotion boosts it: white on a blue that keeps 5.9:1 in light and dark.
struct BoostBadge: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(LimitCard.font(10, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Color(red: 0x0A / 255, green: 0x5F / 255, blue: 0xCC / 255), in: Capsule())
            .fixedSize()
            .help("Your usage goes \(text) as far for now")
    }
}

/// One limit in the redesign (Docs/redesign-astra-6.3.md §3.1–3.2): the large main bar or a secondary card for the
/// two-up grid, both with pace, reset and the estimate. Renders `LimitPresentation` only; it never calls a
/// forecaster. Colour follows risk, the tick is the neutral even pace. The Mac popover and the iPhone's Limits tab draw
/// it through `ProviderSection`; the older `LimitBar` and `LimitOverview` have no caller left.
public struct LimitCard: View {
    public enum Style: Sendable { case main, card }
    /// Everything about the limit, or only what `LimitPresentation.Glance` holds (the Mac panel with its detail closed).
    public enum Face: Sendable { case full, glance }

    let entry: DisplayFrame.Entry
    let style: Style
    let face: Face
    /// Opens the estimate's explanation (info button, VoiceOver action); nil hides both.
    let explain: (() -> Void)?
    /// The caller's clock, so the card, the badge and Most at risk cross a minute or a deadline together; nil ticks
    /// the card's own minute.
    let now: Date?
    /// The full text says what is left whatever the risk, as the glance does on a main bar.
    let alwaysLeft: Bool
    /// Draws the menu bar mark beside the title and says so to VoiceOver (`MenuBarMarks` decides).
    let inMenuBar: Bool
    @Environment(\.appTheme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.calendar) private var calendar
    private var locale: Locale { AppLocale.current }
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(entry: DisplayFrame.Entry, style: Style = .main, face: Face = .full, now: Date? = nil, alwaysLeft: Bool = false,
                inMenuBar: Bool = false, explain: (() -> Void)? = nil) {
        self.entry = entry; self.style = style; self.face = face; self.now = now; self.alwaysLeft = alwaysLeft
        self.inMenuBar = inMenuBar; self.explain = explain
    }

    public var body: some View {
        // The assessment is frozen at its measurement; the clock only moves resets, countdowns and expiry.
        if let now {
            content(now)
        } else {
            TimelineView(.periodic(from: .now, by: 60)) { content($0.date) }
        }
    }

    private func content(_ now: Date) -> some View {
        let p = LimitPresentation(entry, now: now, calendar: calendar, locale: locale, alwaysLeft: alwaysLeft)
        let glance = face == .glance ? p.glance(isMain: style == .main) : nil
        return Group {
            switch style {
            case .main:
                if let glance { mainGlance(p, glance) } else { mainBar(p) }
            case .card:
                Group {
                    if let glance { cardGlance(p, glance) } else { card(p) }
                }
                .padding(8)
                // Fills the row `SecondaryGrid` gives it, so cards side by side share one height.
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                // A hairline, not a tint: warning text keeps the surface `WarningPalette` is checked on (§3.7).
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.primary.opacity(0.12)))
            }
        }
        // Every text level on the card, `.secondary` included, in ink checked on the card's real surface (§3.7).
        .foregroundStyle(paletteColor(WarningPalette.primaryText, theme: theme), paletteColor(WarningPalette.secondaryText, theme: theme))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(glance?.accessibilityLabel ?? p.accessibilityLabel)
        // The only announcement: the mark itself is inside the ignored children.
        .accessibilityHint(inMenuBar ? Self.menuBarHint : "")
        .accessibilityActions {
            if let explain { Button("Explain estimate", action: explain) }
        }
        .explainsOnTap(explain)
    }

    // MARK: Main bar: 13 pt title, 18 pt percentage, 10 pt track, 12 pt metadata, 13 pt warning.

    private func mainBar(_ p: LimitPresentation) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            mainHeader(p, suffix: p.mainSuffix)
            bar(p, height: 10)
            resetRow(p.reset, countdown: p.resetCountdown)
            if let pace = p.pace { row(pace, note: p.elapsed, help: p.paceHelp) }
            if let status = p.status { statusBlock(p, status: status, size: 13) }
            if let estimate = p.estimate { row(estimate, info: true) }
            if let scenario = p.scenario { scenarioLine(scenario, size: 12) }
        }
    }

    private func mainHeader(_ p: LimitPresentation, suffix: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            title(p).font(Self.font(13)).lineLimit(wraps ? nil : 1)
            if let boost = p.boost { BoostBadge(boost) }
            Spacer(minLength: 6)
            Text(p.percentText)
                .font(Self.font(18, weight: .semibold, monospaced: true))
                .foregroundStyle(p.tone == .muted ? HierarchicalShapeStyle.secondary : .primary)
            Text(suffix).font(Self.font(12)).foregroundStyle(.secondary)
        }
    }

    private func resetRow(_ reset: String?, countdown: String?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            if let reset { Text(reset) }
            Spacer(minLength: 6)
            if let countdown { Text(countdown).monospacedDigit() }
        }
        .font(Self.font(12)).foregroundStyle(.secondary).lineLimit(wraps ? nil : 1)
    }

    // MARK: Glance: what `Glance` holds and the bar, nothing else.

    private func mainGlance(_ p: LimitPresentation, _ glance: LimitPresentation.Glance) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            mainHeader(p, suffix: glance.suffix ?? "")
            bar(p, height: 10)
            resetRow(glance.reset, countdown: glance.countdown)
            if let warning = glance.warning { warningLine(p, warning, size: 13) }
        }
    }

    private func cardGlance(_ p: LimitPresentation, _ glance: LimitPresentation.Glance) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            cardHeader(p)
            bar(p, height: 6)
            if let reset = glance.reset {
                Text(reset).font(Self.font(11)).foregroundStyle(.secondary)
                    .lineLimit(wraps ? nil : 2).fixedSize(horizontal: false, vertical: true)
            }
            if let warning = glance.warning { warningLine(p, warning, size: 11) }
        }
    }

    // MARK: Secondary card: 13 pt value, 6 pt track, 11 pt supporting text.

    private func card(_ p: LimitPresentation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            cardHeader(p)
            bar(p, height: 6)
            Group {
                if let reset = p.compactReset ?? p.reset { Text(reset) }
                if let pace = p.compactPace { Text(pace).help(p.paceHelp ?? "") }
                if let elapsed = p.elapsed { Text(elapsed) }
                if let status = p.status { statusBlock(p, status: status, size: 11) }
                if let estimate = p.compactEstimate {
                    HStack(spacing: 3) {
                        Text(estimate)
                        if explain != nil { infoButton }
                    }
                }
                if let scenario = p.scenario { scenarioLine(scenario, size: 11) }
            }
            .font(Self.font(11)).foregroundStyle(.secondary)
            .lineLimit(wraps ? nil : 3).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func cardHeader(_ p: LimitPresentation) -> some View {
        HStack(alignment: .firstTextBaseline) {
            title(p).font(Self.font(11)).lineLimit(wraps ? nil : 2)
            if let boost = p.boost { BoostBadge(boost) }
            Spacer(minLength: 4)
            Text(p.percentText)
                .font(Self.font(13, weight: .semibold, monospaced: true))
                .foregroundStyle(p.tone == .muted ? HierarchicalShapeStyle.secondary : .primary)
        }
    }

    // MARK: Parts

    static let menuBarHint = "Shown in the menu bar"

    /// The title, with the menu bar mark as its last character when marked: in a tight header the line is cut from the
    /// end, so the mark gives way before the title. The no-break space keeps it off a line of its own.
    @ViewBuilder private func title(_ p: LimitPresentation) -> some View {
        if inMenuBar {
            let mark = Text(Image(systemName: "menubar.rectangle")).font(Self.font(10)).foregroundStyle(.secondary)
            Text("\(Text(p.title))\u{00A0}\(mark)").help(Self.menuBarHint)
        } else {
            Text(p.title)
        }
    }

    /// Large Dynamic Type: text wraps rather than truncating (§3.4).
    private var wraps: Bool { typeSize >= .stacksLimitCards }

    private func bar(_ p: LimitPresentation, height: CGFloat) -> some View {
        GlowBar(percent: p.usedPercent, height: height, marker: p.marker, fill: fill(p.tone))
            // The glance card has no room for the elapsed time; its tick explains itself here.
            .help([p.elapsed, p.paceHelp].compactMap { $0 }.joined(separator: ". "))
    }

    private func fill(_ tone: LimitPresentation.Tone) -> Color { toneFill(tone, theme: theme, increasedContrast: contrast == .increased) }

    /// "7-day pace   31% used / 33% elapsed" with its qualifier (and a note) under the value.
    private func row(_ line: LimitPresentation.Line, note: String? = nil, help: String? = nil, info: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(line.label).foregroundStyle(.secondary).frame(minWidth: 72, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(line.value).monospacedDigit()
                if let detail = line.detail { Text(detail).foregroundStyle(.secondary) }
                if let note { Text(note).foregroundStyle(.secondary).monospacedDigit() }
            }
            Spacer(minLength: 0)
            if info, explain != nil { infoButton }
        }
        .font(Self.font(12))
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
            warningLine(p, status, size: size)
            ForEach(p.statusNotes, id: \.self) { note in
                Text(note).font(Self.font(max(11, size - 1))).limitToneStyle(p.tone == .muted ? .muted : p.tone)
            }
        }
        // A warning is never cut off, whatever line limit the card gives its other text (§3.1).
        .lineLimit(nil)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func warningLine(_ p: LimitPresentation, _ text: String, size: CGFloat) -> some View {
        Label {
            Text(text)
        } icon: {
            if let symbol = Self.symbol(p) { Image(systemName: symbol) }
        }
        .font(Self.font(size, weight: p.tone == .danger ? .semibold : .regular))
        .limitToneStyle(p.tone)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func scenarioLine(_ text: String, size: CGFloat) -> some View {
        Label {
            Text(text).foregroundStyle(.primary)
        } icon: {
            Image(systemName: "waveform.path").foregroundStyle(.secondary)
        }
        .font(Self.font(size))
        .fixedSize(horizontal: false, vertical: true)
    }

    private var infoButton: some View {
        Button { explain?() } label: { Image(systemName: "info.circle") }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Explain this estimate")
            .accessibilityLabel("Explain estimate")
    }

    /// The Mac's fixed point sizes (§3.2); on iOS the semantic style of that size, so Dynamic Type scales it.
    static func font(_ size: CGFloat, weight: Font.Weight = .regular, monospaced: Bool = false) -> Font {
        let design: Font.Design = monospaced ? .monospaced : .default
        #if os(iOS)
        let style: Font.TextStyle = size >= 18 ? .title3 : size >= 13 ? .footnote : size >= 12 ? .caption : .caption2
        return .system(style, design: design, weight: weight)
        #else
        return .system(size: size, weight: weight, design: design)
        #endif
    }

    /// Stop for reached, triangle for likely, diamond for watch, clock for a dated reading (§4.5).
    static func symbol(_ p: LimitPresentation) -> String? { p.state.symbol }
}
