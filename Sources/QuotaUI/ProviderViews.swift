import Charts
import SwiftUI
import QuotaCore

/// A contextual button on a provider card (Connect, Reconnect), owned by the app, not by QuotaUI.
public struct ProviderRowAction {
    public let title: String
    public let systemImage: String
    public let isWarning: Bool
    public let perform: () -> Void
    public init(title: String, systemImage: String, isWarning: Bool = false, perform: @escaping () -> Void) {
        self.title = title; self.systemImage = systemImage; self.isWarning = isWarning; self.perform = perform
    }
}

/// Collapsed: coloured mark, name, plan and the main bars. Expanded: every window, credits, resets, account,
/// freshness and a compact cost section. Provider colour marks identity only; bar colours keep meaning usage.
public struct ProviderRow: View {
    let provider: ProviderID
    let title: String
    let state: ProviderState
    let cost: CostReport?
    let isExpanded: Bool
    /// Forecast for a window at a given moment; called on every timeline tick so the projection stays current.
    let forecast: ((UsageWindow, Date) -> UsageForecast?)?
    /// The window the user picked for the big bar; nil or missing from the data = the default.
    let primaryWindowID: String?
    /// The measurement's frozen deadline interval (`ProviderSyncStatus.refreshInterval`); nil = the 15-minute minimum.
    let statusInterval: TimeInterval?
    let toggle: () -> Void
    let action: ProviderRowAction?
    let showDetails: (() -> Void)?

    public init(provider: ProviderID, title: String? = nil, state: ProviderState, cost: CostReport?, isExpanded: Bool,
                forecast: ((UsageWindow, Date) -> UsageForecast?)? = nil, primaryWindowID: String? = nil, statusInterval: TimeInterval? = nil,
                action: ProviderRowAction? = nil, showDetails: (() -> Void)? = nil, toggle: @escaping () -> Void) {
        self.provider = provider; self.title = title ?? provider.displayName; self.state = state; self.cost = cost
        self.isExpanded = isExpanded; self.forecast = forecast; self.primaryWindowID = primaryWindowID; self.statusInterval = statusInterval
        self.toggle = toggle; self.action = action; self.showDetails = showDetails
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button(action: toggle) {
                HStack(alignment: .center, spacing: 9) {
                    ProviderMark(provider: provider, size: 26)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(title).font(.headline).lineLimit(1)
                        if let snapshot = state.snapshot, let plan = [snapshot.plan, isExpanded ? snapshot.seat : nil].compactMap({ $0 }).nonEmptyJoined {
                            Text(plan).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(isExpanded ? "hide details" : "show details")")
            // Only speak up when something is wrong: a fresh row stays quiet.
            let status = ProviderSyncStatus(instanceID: state.snapshot?.instanceID ?? provider.rawValue, provider: provider, state: state, lastAttemptAt: nil,
                                            refreshInterval: statusInterval)
            if status.freshness() != .fresh, state.snapshot != nil || status.errorCode != .unavailable {
                MeasurementStatusView(status: status)
            }
            if case .failed(let error, _) = state, action == nil {
                Text(ProviderFailureCode(error).nextStep).font(.caption).foregroundStyle(.orange)
            }
            if let action {
                Button(action: action.perform) { Label(action.title, systemImage: action.systemImage) }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .tint(action.isWarning ? .orange : provider.accent)
            }

            if let snapshot = state.snapshot {
                if let notice = snapshot.modelLimitNotice {
                    Label(notice, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                }
                let layout = LimitOverview.layout(snapshot, primaryWindowID: primaryWindowID, forecast: forecast)
                let others = layout.cards
                if layout.main != nil || !others.isEmpty {
                    LimitOverview(main: layout.main, cards: others, forecast: forecast)
                }
                // Money spent shows up front whenever there is any; zero-spend lines stay in the detail.
                ForEach(snapshot.credits.filter { $0.used > 0 }) { credits in
                    CreditsLine(credits: credits)
                }
                if isExpanded {
                    ForEach(snapshot.credits.filter { $0.used == 0 }) { credits in
                        CreditsLine(credits: credits)
                    }
                    ForEach(snapshot.windows.filter { w in w.id != layout.main?.id && !others.contains { $0.id == w.id } }) { window in
                        UsageBar(window: window, compact: true, forecast: { forecast?(window, $0) })
                    }
                    if let resets = snapshot.resetCreditsAvailable {
                        DetailLine(title: "Limit resets available", value: "\(resets)")
                        if !snapshot.resetCreditExpiries.isEmpty {
                            DetailLine(title: "Expire", value: snapshot.resetCreditExpiries
                                .map { $0.formatted(.dateTime.day().month(.abbreviated).locale(AppLocale.current)) }.joined(separator: ", "))
                        }
                    }
                    if let org = snapshot.organization {
                        DetailLine(title: "Organization", value: org)
                    }
                    if let account = snapshot.account {
                        DetailLine(title: "Account", value: account)
                    }
                    if case .failed(let error, _) = state {
                        DetailLine(title: "Last error", value: error.localizedDescription).foregroundStyle(.orange)
                    }
                    DetailLine(title: "Updated", value: snapshot.fetchedAt.relativeLabel)
                    if let cost {
                        Divider().padding(.vertical, 2)
                        // The glance: figures and the daily chart. Models, projects and the token mix are a
                        // window of their own, one click below.
                        CostSection(report: cost, style: .glance)
                    }
                    HStack(spacing: 12) {
                        if let showDetails {
                            Button(action: showDetails) { Label(cost == nil ? "View details" : "Models & projects", systemImage: "chart.bar.xaxis") }
                                .buttonStyle(.bordered).controlSize(.small).tint(provider.accent)
                                .help("Open a window with every limit, the daily history and the model and project breakdowns")
                        }
                        Spacer()
                        Link(destination: provider.dashboardURL) { Label("Website", systemImage: "arrow.up.right.square") }
                            .help("Open \(provider.displayName)’s usage page in the browser")
                        Link(destination: provider.statusURL) { Label("Status", systemImage: "waveform.path.ecg") }
                    }
                    .font(.caption)
                    .padding(.top, 2)
                }
            } else if case .unavailable = state, action == nil {
                Text("Open \(provider.displayName) on this Mac and sign in, then use Refresh above.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// The collapsed card's limits: one big bar (session by default, or the user's pick), the rest as small cards,
/// two per row. Shared by the Mac panel and the iPhone overview and detail.
public struct LimitOverview: View {
    let main: UsageWindow?
    let cards: [UsageWindow]
    let forecast: ((UsageWindow, Date) -> UsageForecast?)?

    public init(main: UsageWindow?, cards: [UsageWindow], forecast: ((UsageWindow, Date) -> UsageForecast?)?) {
        self.main = main; self.cards = cards; self.forecast = forecast
    }

    public init(snapshot: UsageSnapshot, primaryWindowID: String?, forecast: ((UsageWindow, Date) -> UsageForecast?)?) {
        let layout = Self.layout(snapshot, primaryWindowID: primaryWindowID, forecast: forecast)
        self.init(main: layout.main, cards: layout.cards, forecast: forecast)
    }

    /// A sub-window that runs out before its reset is a card even when the provider marks it minor.
    public static func layout(_ snapshot: UsageSnapshot, primaryWindowID: String?,
                              forecast: ((UsageWindow, Date) -> UsageForecast?)?) -> (main: UsageWindow?, cards: [UsageWindow]) {
        snapshot.overviewLayout(primaryWindowID: primaryWindowID) { w in
            UsageForecast.Risk(usedPercent: w.usedPercent, forecast: forecast?(w, .now), thresholds: w.thresholds) >= .atRisk
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let main {
                LimitBar(window: main, forecast: { forecast?(main, $0) }, style: .main)
            }
            // Plain stacks, not a lazy grid: the menu panel sizes itself from intrinsic content height (fixedSize),
            // which a lazy container does not report.
            if !cards.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(stride(from: 0, to: cards.count, by: 2)), id: \.self) { row in
                        HStack(alignment: .top, spacing: 8) {
                            ForEach(cards[row..<min(row + 2, cards.count)]) { window in
                                LimitBar(window: window, forecast: { forecast?(window, $0) }, style: .card)
                            }
                        }
                    }
                }
            }
        }
    }
}

/// "Most at risk" / "Closest limit": the most threatened limit and the "N limits at risk" count. Text-only risk
/// colours on a faint neutral backdrop, as everywhere else.
public struct RiskSummaryCard: View {
    let summary: RiskSummary
    let now: Date

    public init(summary: RiskSummary, now: Date) { self.summary = summary; self.now = now }

    public var body: some View {
        let top = summary.top
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(top.risk >= .atRisk ? "Most at risk" : "Closest limit").font(.caption).foregroundStyle(.secondary)
                Text("\(LimitPresentation.wholePercent(top.usedPercent))%")
                    .font(.title.weight(.semibold).monospacedDigit())
                    .riskTextStyle(top.risk)
                Text(top.title).font(.caption).lineLimit(1)
                if let reset = top.resetsAt, reset > now {
                    Text("resets \(reset.resetClockLabel(now: now)) · \(reset.remainingLabel(now: now))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 4) {
                if summary.atRiskCount > 0 {
                    Label(summary.statusLabel, systemImage: "exclamationmark.triangle.fill")
                        .riskTextStyle(.atRisk)
                } else if summary.allOnTrack {
                    Label(summary.statusLabel, systemImage: "checkmark.circle.fill")
                        .riskTextStyle(.safe)
                } else {
                    // Unknown forecast: neither green nor a warning.
                    Label(summary.statusLabel, systemImage: "questionmark.circle")
                        .foregroundStyle(.secondary)
                }
                if let detail = top.detail {
                    Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                }
            }
            .font(.caption)
        }
        .padding(12)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

/// Pace and forecast helpers for per-window bars.
internal func paceTint(_ pace: UsagePace) -> Color {
    switch pace.status {
    case .under, .onPace: usageTint(0)
    case .over where pace.deltaPercent < 15: usageTint(60)
    default: usageTint(100)
    }
}

/// A per-window bar: main (session) style or compact card style.
public struct LimitBar: View {
    public enum Style: Sendable { case main, card }
    let window: UsageWindow
    /// Evaluated inside the timeline, so "runs out at…" and the projected % move with the clock.
    let forecast: (Date) -> UsageForecast?
    let style: Style

    public init(window: UsageWindow, forecast: @escaping (Date) -> UsageForecast? = { _ in nil }, style: Style = .main) {
        self.window = window; self.forecast = forecast; self.style = style
    }

    public var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let now = context.date
            let pace = window.pace(now: now)
            let projection = forecast(now)
            // Bar and percentage follow the forecast's risk (usage level without one); pace text keeps its own colour.
            let risk = UsageForecast.Risk(usedPercent: window.usedPercent, forecast: projection, thresholds: window.thresholds)
            let tint = riskTintPercent(risk)

            switch style {
            case .main:
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(window.title).font(.callout)
                        Spacer()
                        Text("\(LimitPresentation.wholePercent(window.usedPercent))%")
                            .font(.callout.weight(.semibold).monospacedDigit())
                            .riskTextStyle(risk)
                    }
                    GlowBar(percent: window.usedPercent, height: 10, marker: pace?.expectedPercent, tintPercent: tint)
                    HStack {
                        resetLine(now)
                        Spacer(minLength: 6)
                        if let pace {
                            Text(pace.label).font(.caption2.weight(.medium)).foregroundStyle(paceTint(pace))
                                .help(pace.explanation).accessibilityHint(pace.explanation)
                        }
                    }
                    if let projection {
                        forecastLine(projection, now)
                    } else if needsForecastData(now) {
                        noDataLine
                    }
                }
                .accessibilityElement(children: .combine)
            case .card:
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(window.title).font(.caption)
                        Spacer()
                        Text("\(LimitPresentation.wholePercent(window.usedPercent))%")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .riskTextStyle(risk)
                    }
                    GlowBar(percent: window.usedPercent, height: 6, marker: pace?.expectedPercent, tintPercent: tint)
                    // Card width: short labels, and room for a second line rather than an ellipsis.
                    resetLine(now, compact: true)
                    if let pace {
                        Text(pace.label).font(.caption2.weight(.medium)).foregroundStyle(paceTint(pace))
                            .help(pace.explanation).accessibilityHint(pace.explanation)
                    }
                    if let projection {
                        forecastLine(projection, now, compact: true)
                    } else if needsForecastData(now) {
                        noDataLine
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func resetLine(_ now: Date, compact: Bool = false) -> some View {
        Group {
            if let reset = window.resetsAt {
                let left = compact ? reset.compactRemainingLabel(now: now) : reset.remainingLabel(now: now)
                Label {
                    Text(reset <= now ? "reset passed" : "resets \(reset.resetClockLabel(now: now)) · \(left)")
                } icon: {
                    Image(systemName: "clock")
                }
                .font(.caption2).foregroundStyle(.secondary)
                .lineLimit(compact ? 2 : 1).fixedSize(horizontal: false, vertical: compact)
                .help(reset.appFormatted(date: .complete, time: .shortened))
            } else {
                EmptyView()
            }
        }
    }

    /// An active, not yet full window without enough history for a projection: say so instead of staying silent.
    private func needsForecastData(_ now: Date) -> Bool {
        window.usedPercent < 100 && (window.resetsAt.map { $0 > now } ?? false)
    }

    private var noDataLine: some View {
        Label(UsageForecast.notEnoughDataLabel, systemImage: "chart.line.uptrend.xyaxis")
            .font(.caption2).foregroundStyle(.secondary)
            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            .help("A forecast needs a few minutes of this window or ten minutes of rising usage")
    }

    private func forecastLine(_ forecast: UsageForecast, _ now: Date, compact: Bool = false) -> some View {
        Label(compact ? forecast.compactLabel(now: now) : forecast.label(now: now),
              systemImage: forecast.risk >= .atRisk ? "exclamationmark.triangle.fill" : "chart.line.uptrend.xyaxis")
        .font(.caption2)
        .lineLimit(compact ? 3 : nil).fixedSize(horizontal: false, vertical: true)
        .riskTextStyle(forecast.risk)
        .help("\(forecast.label(now: now)). " +
              (forecast.basis == .recent ? "Forecast from the last hour of usage" : "Forecast from the average since the window started"))
    }
}

private extension Array where Element == String {
    var nonEmptyJoined: String? { isEmpty ? nil : joined(separator: " · ") }
}

public struct DetailLine: View {
    let title: String
    let value: String

    public init(title: String, value: String) { self.title = title; self.value = value }

    public var body: some View {
        HStack {
            Text(title).font(.caption)
            Spacer()
            Text(value).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
        }
    }
}

/// The extras of an open detail (`UsageSnapshot.detailBlocks`): each a heading over compact rows.
public struct DetailBlocks: View {
    let blocks: [DetailBlock]

    public init(_ blocks: [DetailBlock]) { self.blocks = blocks }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks) { block in
                VStack(alignment: .leading, spacing: 3) {
                    Text(block.title).font(.caption.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    ForEach(block.rows.indices, id: \.self) { index in row(block.rows[index]) }
                }
            }
        }
    }

    private func row(_ row: DetailBlock.Row) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline) {
                Text(row.title).font(.caption).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if let value = row.value {
                    Text(value).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                }
            }
            if let note = row.note {
                Text(note).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Spend against a cap as a bar: "Extra usage  $15.65 / $5.00". Without a cap, a plain line. Credit pools
/// (Codex) count credits, with the approximate dollar value as a quiet hint: "1,240 / 2,500 credits  ~$49.60 / ~$100".
public struct CreditsLine: View {
    let credits: UsageCredits
    /// The budget's assessed limit on a redesigned card; nil elsewhere (measured headroom only).
    let entry: DisplayFrame.Entry?
    /// The caller's clock for the reset; nil ticks the label's own minute.
    let now: Date?
    @Environment(\.appTheme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast

    public init(credits: UsageCredits, entry: DisplayFrame.Entry? = nil, now: Date? = nil) {
        self.credits = credits; self.entry = entry; self.now = now
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(credits.title).font(.caption)
                Spacer()
                if let reset = credits.resetsAt, credits.usedPercent != nil {
                    ResetLabel(reset: reset, now: now)
                }
                if credits.usedPercent == nil {
                    Text(credits.valueLabel()).font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    Text(credits.valueLabel()).font(.caption.weight(.semibold).monospacedDigit()).limitToneStyle(tone)
                }
            }
            if let usd = credits.approxUSDLabel() {
                Text(usd).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .help("Approximate: credits valued at their list price")
            }
            if let percent = credits.usedPercent {
                GlowBar(percent: percent, height: 6, fill: toneFill(tone, theme: theme, increasedContrast: contrast == .increased))
            }
        }
    }

    private var tone: LimitPresentation.Tone { LimitPresentation.spendTone(credits, entry: entry) }
}

/// The "Resets in 2 hours · 13:30" line next to a bar. A plain `Text` of the formatted string goes stale:
/// SwiftUI only re-evaluates a row whose data changed, so a window sitting at the same percentage for hours
/// keeps the relative distance it was first drawn with (a 13:30 reset still claiming "in 5 hours"). The
/// timeline makes the clock, not the usage numbers, the thing that drives this label; a caller with a clock passes it.
struct ResetLabel: View {
    let reset: Date
    var now: Date? = nil

    var body: some View {
        if let now {
            label(now)
        } else {
            TimelineView(.periodic(from: .now, by: 60)) { label($0.date) }
        }
    }

    /// "Resets in 5d 4h · 13:30"; the tooltip shows the full date/time.
    private func label(_ now: Date) -> some View {
        Text(reset <= now ? "Reset passed" : "Resets \(reset.resetLabel(now: now))")
            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            .help(reset.appFormatted(date: .complete, time: .shortened))
    }
}

public struct UsageBar: View {
    let window: UsageWindow
    /// Sub-window (per-model breakdown): indented, thinner bar.
    var compact = false
    /// Same rule as `LimitBar`: bar and percentage follow the forecast's risk, the usage level without one.
    let forecast: (Date) -> UsageForecast?

    public init(window: UsageWindow, compact: Bool = false, forecast: @escaping (Date) -> UsageForecast? = { _ in nil }) {
        self.window = window; self.compact = compact; self.forecast = forecast
    }

    public var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let risk = UsageForecast.Risk(usedPercent: window.usedPercent, forecast: forecast(context.date), thresholds: window.thresholds)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(window.title).font(.caption).foregroundStyle(compact ? .secondary : .primary)
                    Spacer()
                    if let reset = window.resetsAt {
                        ResetLabel(reset: reset)
                    }
                    // A fixed column: "5%" and "32%" line up, so the reset labels beside them do too.
                    Text("\(LimitPresentation.wholePercent(window.usedPercent))%")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .riskTextStyle(risk)
                        .frame(minWidth: 34, alignment: .trailing)
                }
                GlowBar(percent: window.usedPercent, height: compact ? 4 : 7, tintPercent: riskTintPercent(risk))
            }
            .padding(.leading, compact ? 12 : 0)
            .accessibilityElement(children: .combine)
        }
    }
}

public extension ProviderID {
    /// The provider's own usage page.
    var dashboardURL: URL {
        switch self {
        case .claude: URL(string: "https://claude.ai/settings/usage")!
        case .codex: URL(string: "https://chatgpt.com/codex/settings/usage")!
        case .cursor: URL(string: "https://cursor.com/dashboard")!
        case .gemini: URL(string: "https://antigravity.google/")!
        }
    }

    var statusURL: URL {
        switch self {
        case .claude: URL(string: "https://status.anthropic.com")!
        case .codex: URL(string: "https://status.openai.com")!
        case .cursor: URL(string: "https://status.cursor.com")!
        case .gemini: URL(string: "https://status.cloud.google.com")!
        }
    }
}

// MARK: - Redesigned panel (Docs/redesign-astra-6.3.md §3.1–3.2, phase C2)

/// What the Mac panel's card opens in place, and the way out of it. With one, the card is a glance until its detail is
/// open, and only `openWindow` (a button in the detail, "Show measurements") leaves the panel.
public struct InlineDetail {
    /// The provider's cost report, on the account that carries it; nil shows no cost block.
    public let cost: CostReport?
    /// Opens the dashboard, at a limit's source key or at the top.
    public let openWindow: (String?) -> Void
    public init(cost: CostReport?, openWindow: @escaping (String?) -> Void) { self.cost = cost; self.openWindow = openWindow }
}

/// One provider in the redesigned panel: a header with a visible "Main" menu and the detail chevron, the chosen limit
/// as the large bar, the other limits as two-up cards, and paid spend as a concise line. On the Mac (`inline`) limits
/// are a glance and the chevron opens everything else in place; on the iPhone each has its pace and estimate, with
/// "+N more", and the chevron pushes the detail (`PanelCard`). Draws `DisplayFrame.Entry` values through `LimitCard`; it
/// never calls a forecaster. Return on a focused limit, or its info button, opens the estimate's explanation in a popover
/// anchored to that limit.
public struct ProviderSection: View {
    let provider: ProviderID
    let title: String
    let state: ProviderState
    /// This instance's limits at `now`, in provider order (`AssessmentFrame.limits`), breakdowns included.
    let entries: [DisplayFrame.Entry]
    /// The saved main pick; it may name a limit this reading lacks, and stays saved for its return.
    @Binding var pick: String?
    /// The limit whose explanation is open, shared with the panel so a summary jump can open it.
    @Binding var detail: LimitID?
    let isExpanded: Bool
    let now: Date
    /// Shows "Measured 3 min ago" in the header when the panel's rows were not measured in the same minute.
    let showsAge: Bool
    /// The limits the status item shows now, never left behind "+N more" (§3.3).
    let menuBarSources: Set<LimitID>
    /// The cards that carry the menu bar mark (`MenuBarMarks.marked` over the whole panel); empty marks none.
    let menuBarMarks: Set<LimitID>
    let statusInterval: TimeInterval?
    /// The health the publishing Mac reported (iPhone); nil derives it from `state`, as on the Mac.
    let syncStatus: ProviderSyncStatus?
    let action: ProviderRowAction?
    /// Pushes the detail screen (iPhone).
    let showDetails: ((String?) -> Void)?
    /// Opens the detail in the card instead (Mac).
    let inline: InlineDetail?
    /// Collapses the card to `CollapsedProviderRow`; nil hides the header button.
    let collapse: (() -> Void)?
    /// Opens or closes the inline detail, or the limits behind "+N more" without one.
    let toggle: () -> Void
    @FocusState private var focused: LimitID?
    @Environment(\.appTheme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var typeSize

    public init(provider: ProviderID, title: String, state: ProviderState, entries: [DisplayFrame.Entry], pick: Binding<String?>,
                detail: Binding<LimitID?>, isExpanded: Bool, now: Date, showsAge: Bool = false, menuBarSources: Set<LimitID> = [],
                menuBarMarks: Set<LimitID> = [], statusInterval: TimeInterval? = nil, syncStatus: ProviderSyncStatus? = nil,
                action: ProviderRowAction? = nil, showDetails: ((String?) -> Void)? = nil, inline: InlineDetail? = nil, collapse: (() -> Void)? = nil,
                toggle: @escaping () -> Void) {
        self.provider = provider; self.title = title; self.state = state; self.entries = entries
        _pick = pick; _detail = detail
        self.isExpanded = isExpanded; self.now = now; self.showsAge = showsAge; self.menuBarSources = menuBarSources
        self.menuBarMarks = menuBarMarks
        self.statusInterval = statusInterval; self.syncStatus = syncStatus; self.action = action; self.showDetails = showDetails
        self.inline = inline; self.collapse = collapse; self.toggle = toggle
    }

    private var control: PanelCard.Control { PanelCard.control(inline: inline != nil, screen: showDetails != nil) }

    public var body: some View {
        let content = PanelCard.content(state.snapshot, inline: inline != nil, expanded: isExpanded, now: now)
        let layout = state.snapshot.map {
            LimitSelection.layout($0, entries: entries, pick: pick, expanded: isExpanded, menuBarSources: menuBarSources)
        }
        VStack(alignment: .leading, spacing: 9) {
            header
            status
            if let snapshot = state.snapshot, let layout {
                if let notice = snapshot.modelLimitNotice {
                    Text(notice).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let main = layout.main { limit(main, style: .main, content: content, isMain: true) }
                ForEach(gaps(snapshot, layout: layout), id: \.self) { line in
                    Text(line).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if !layout.cards.isEmpty {
                    SecondaryGrid(singleColumn: typeSize >= .stacksLimitCards) {
                        ForEach(layout.cards) { limit($0, style: .card, content: content, isMain: false) }
                    }
                }
                // Money already spent stays visible as its own line (§3.2), also beside its budget's card, which shows
                // only the percentage: "$95.00 / $100.00".
                ForEach(content.spend) { line in
                    let budget = entries.first { $0.limit.sourceKey == LimitSelection.budgetKey(line.id) }
                    CreditsLine(credits: line, entry: budget, now: now)
                }
                if let resets = content.resets {
                    Text(resets).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } else if case .unavailable = state, action == nil {
                Text("No reading yet. Open \(provider.displayName) on this Mac and sign in, then Refresh.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            // A card without a reading opens too: its last error and the provider's links.
            if content.detailOpen, let inline { inlineDetail(inline, blocks: content.blocks) }
            footer(more: layout.map { hiddenCount($0, spend: content.spend) } ?? 0)
        }
        // Focus follows an opened explanation (also a summary jump) and returns to the limit when it closes.
        .onChange(of: detail) { _, new in
            if let new, entries.contains(where: { $0.id == new }) { focused = new }
        }
    }

    /// Limits behind the footer. A budget waiting there already shows as its spend line: not counted twice.
    private func hiddenCount(_ layout: LimitSelection.Layout, spend: [UsageCredits]) -> Int {
        let shown = Set(([layout.main].compactMap { $0 } + layout.cards).map(\.limit.sourceKey))
        let budgets = Set(entries.filter { $0.limit.kind == .budget }.map(\.limit.sourceKey))
        let hidden = spend.map { LimitSelection.budgetKey($0.id) }.filter { budgets.contains($0) && !shown.contains($0) }
        return max(0, layout.more - hidden.count)
    }

    /// "Details · 2 more limits" on the Mac; "+2 more" and "All limits & spend" where the detail is a screen.
    @ViewBuilder private func footer(more: Int) -> some View {
        if control == .disclosure {
            Button(action: toggle) { Text(PanelCard.detailsLabel(open: isExpanded, more: more)).touchTarget() }
                .buttonStyle(.borderless).font(.caption)
                .accessibilityLabel(disclosureLabel)
                .accessibilityValue(more > 0 && !isExpanded ? "\(more) more \(more == 1 ? "limit" : "limits")" : "")
        } else if state.snapshot != nil, more > 0 || isExpanded || showDetails != nil {
            HStack {
                if more > 0 || isExpanded {
                    Button(action: toggle) { Text(isExpanded ? "Show fewer" : "+\(more) more").touchTarget() }
                        .accessibilityLabel(isExpanded ? "Show fewer limits" : "Show \(more) more limits")
                }
                Spacer(minLength: 8)
                if let showDetails {
                    Button { showDetails(nil) } label: { Text("All limits & spend").touchTarget() }
                }
            }
            .buttonStyle(.borderless).font(.caption)
        }
    }

    private var disclosureLabel: String { "\(isExpanded ? "Hide" : "Show") details for \(title)" }

    /// Under the limits while the detail is open: promotions, the week's breakdown, reset grants, the
    /// account, the last error, the age, the cost glance and the links.
    @ViewBuilder private func inlineDetail(_ inline: InlineDetail, blocks: [DetailBlock]) -> some View {
        if !blocks.isEmpty {
            Divider()
            DetailBlocks(blocks)
        }
        Divider()
        VStack(alignment: .leading, spacing: 4) {
            if let organization = state.snapshot?.organization { DetailLine(title: "Organization", value: organization) }
            if let account = state.snapshot?.account { DetailLine(title: "Account", value: account) }
            if case .failed(let error, _) = state {
                Text("Last error: \(error.localizedDescription)").font(.caption)
                    .foregroundStyle(warningColor(.watch, theme: theme, increasedContrast: contrast == .increased))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let snapshot = state.snapshot { DetailLine(title: "Updated", value: snapshot.fetchedAt.relativeLabel(now: now)) }
        }
        if let cost = inline.cost {
            Divider()
            CostSection(report: cost, style: .glance, now: now)
        }
        HStack(spacing: 12) {
            Button { inline.openWindow(nil) } label: { Label("Open in window", systemImage: "macwindow") }
                .buttonStyle(.borderless)
                .help("Open a window with every limit, its history, and the model and project costs")
            Spacer(minLength: 8)
            Link(destination: provider.dashboardURL) { Label("Website", systemImage: "arrow.up.right.square") }
                .help("Open \(provider.displayName)’s usage page in the browser")
            Link(destination: provider.statusURL) { Label("Status", systemImage: "waveform.path.ecg") }
        }
        .font(.caption)
    }

    private var header: some View {
        HStack(spacing: 8) {
            ProviderMark(provider: provider, size: 26)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.headline).lineLimit(1)
                let age = showsAge ? state.snapshot.map { "Measured \($0.fetchedAt.relativeLabel)" } : nil
                if let line = [state.snapshot?.plan, age].compactMap({ $0 }).nonEmptyJoined {
                    Text(line).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 6)
            if entries.count > 1 { mainMenu }
            if let collapse {
                Button(action: collapse) {
                    Image(systemName: "chevron.up").font(.caption.weight(.semibold))
                        .touchTarget()
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Collapse")
                .accessibilityLabel("Collapse \(title)")
            }
            switch control {
            case .disclosure:
                Button(action: toggle) {
                    // Points right while closed, so it never looks like the collapse chevron beside it.
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(isExpanded ? 0 : -90))
                        .touchTarget()
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help(isExpanded ? "Hide details" : "Show details")
                .accessibilityLabel(disclosureLabel)
            case .screen:
                Button { showDetails?(nil) } label: {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        .touchTarget()
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Open \(title) details")
                .accessibilityLabel("\(title) details")
            case .none: EmptyView()
            }
        }
    }

    /// "Main ▾" / "Main: Grok Bot ▾": Automatic plus every limit with a reading. A saved pick this reading lacks shows
    /// as Automatic but is not overwritten until the user chooses.
    private var mainMenu: some View {
        let keys = entries.map(\.limit.sourceKey)
        let reported = pick.flatMap { LimitSelection.resolve($0, among: keys) }.flatMap { key in entries.first { $0.limit.sourceKey == key } }
        let selection = Binding<String?>(get: { reported?.limit.sourceKey }, set: { pick = $0 })
        return Menu {
            Picker("Main bar", selection: selection) {
                Text("Automatic").tag(String?.none)
                ForEach(entries) { Text(Self.shortTitle($0)).tag(Optional($0.limit.sourceKey)) }
            }
            .pickerStyle(.inline)
        } label: {
            Text(reported.map { "Main: \(Self.shortTitle($0))" } ?? "Main").font(.caption).touchTarget()
        }
        .menuStyle(.button)
        .buttonStyle(.borderless)
        .fixedSize()
        .help("Choose the limit shown as the large bar")
        .accessibilityLabel("Main bar, \(reported.map(Self.shortTitle) ?? "Automatic")")
    }

    @ViewBuilder private var status: some View {
        // Only speak up when something is wrong: a current reading stays quiet.
        let sync = syncStatus ?? ProviderSyncStatus(instanceID: state.snapshot?.instanceID ?? provider.rawValue, provider: provider,
                                                    state: state, lastAttemptAt: nil, refreshInterval: statusInterval)
        if sync.freshness(now: now) != .fresh, state.snapshot != nil || sync.errorCode != .unavailable {
            MeasurementStatusView(status: sync)
        }
        if let failure = failure(sync), action == nil {
            Text(failure.nextStep).font(.caption)
                .foregroundStyle(warningColor(.watch, theme: theme, increasedContrast: contrast == .increased))
                .fixedSize(horizontal: false, vertical: true)
        }
        if let action {
            Button(action: action.perform) { Label(action.title, systemImage: action.systemImage) }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .tint(action.isWarning ? .orange : provider.accent)
        }
    }

    /// A failed read's code: from the Mac's report when given, else from the state (`.unavailable` is no failure there).
    private func failure(_ sync: ProviderSyncStatus) -> ProviderFailureCode? {
        if syncStatus != nil { return sync.errorCode }
        if case .failed(let error, _) = state { return ProviderFailureCode(error) }
        return nil
    }

    /// "Showing Included total · Grok Bot unavailable. Main choice saved." and other optional sources without a reading.
    /// A source the provider explicitly did not allocate says so instead of "unavailable" (§3.1); without a pick it is
    /// a plan without that source, not a gap, and only the dashboard mentions it.
    private func gaps(_ snapshot: UsageSnapshot, layout: LimitSelection.Layout) -> [String] {
        var lines = Self.unavailablePickNotice(snapshot, layout: layout).map { [$0] } ?? []
        let availability = snapshot.sourceAvailability ?? [:]
        let failed = availability.filter { key, value in
            (value == .unavailable || value == .invalid) && key != layout.unavailablePick && !entries.contains { $0.limit.sourceKey == key }
        }
        lines += failed.sorted { $0.key < $1.key }.map { "\(Self.sourceName($0.key)) \($0.value.phrase)" }
        return lines
    }

    private func limit(_ entry: DisplayFrame.Entry, style: LimitCard.Style, content: PanelCard.Content, isMain: Bool) -> some View {
        let open = Binding<Bool>(get: { detail == entry.id }, set: { if !$0, detail == entry.id { detail = nil } })
        let showMeasurements: (() -> Void)? = (inline?.openWindow ?? showDetails).map { show in { show(entry.limit.sourceKey) } }
        let makeMain: (() -> Void)? = isMain ? nil : {
            pick = entry.limit.sourceKey
            detail = nil
        }
        let face: LimitCard.Face = content.glance ? .glance : .full
        return LimitCard(entry: entry, style: style, face: face, now: now, alwaysLeft: isMain && content.mainLeft,
                         inMenuBar: menuBarMarks.contains(entry.id), explain: { detail = entry.id })
            .focusable()
            .focused($focused, equals: entry.id)
            .onKeyPress(.return) {
                detail = entry.id
                return .handled
            }
            // Escape closes the explanation before the panel (§3.7); with none open it falls through to close the panel.
            .onKeyPress(.escape) {
                guard detail == entry.id else { return .ignored }
                detail = nil
                return .handled
            }
            .id(entry.id)
            .popover(isPresented: open) {
                EstimateDetail(entry: entry, showMeasurements: showMeasurements, makeMain: makeMain)
            }
    }

    /// "Showing Included total · Grok Bot unavailable. Main choice saved." while the saved main pick is missing (§3.2).
    public static func unavailablePickNotice(_ snapshot: UsageSnapshot, layout: LimitSelection.Layout) -> String? {
        guard let missing = layout.unavailablePick else { return nil }
        let showing = layout.main.map { "Showing \(Self.shortTitle($0)) · " } ?? ""
        let why = (snapshot.sourceAvailability?[missing] ?? .unavailable).phrase
        return "\(showing)\(Self.sourceName(missing)) \(why). Main choice saved."
    }

    /// The limit alone ("Grok Bot"), as `LimitPresentation.title`.
    static func shortTitle(_ entry: DisplayFrame.Entry) -> String {
        entry.limit.title.components(separatedBy: " · ").last ?? entry.limit.title
    }

    /// A source this reading lacks has no title of its own: "grok-bot" → "Grok Bot", "session#reset2of2" → "Session 2".
    /// ponytail: humanized id; keep the last seen title per source if an id ever reads badly.
    public static func sourceName(_ key: String) -> String {
        let name = String(key.prefix { $0 != "#" }).replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").capitalized
        return LimitSelection.rank(key).map { "\(name) \($0)" } ?? name
    }
}

extension View {
    /// The 44 pt minimum touch target on iOS (§3.4); the Mac's pointer keeps the compact control.
    public func touchTarget() -> some View {
        #if os(iOS)
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        #else
        self
        #endif
    }

    /// iOS: a tap anywhere on a limit opens its explanation, a target well above 44 pt; the small info button stays
    /// as its sign. On the Mac the info button, Return and the VoiceOver action do it.
    @ViewBuilder func explainsOnTap(_ explain: (() -> Void)?) -> some View {
        #if os(iOS)
        if let explain {
            contentShape(Rectangle())
                .onTapGesture(perform: explain)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(.default, explain)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

public extension SourceAvailability {
    /// What follows the source's name: "Grok Bot not allocated to this account".
    var phrase: String {
        switch self {
        case .unavailable: "unavailable"
        case .invalid: "unavailable · unreadable value"
        case .notAllocated: "not allocated to this account"
        case .unlimited: "has no limit"
        }
    }
}

/// Secondary cards two-up (two 168 pt cells in the 392 pt panel), one column when a cell would get under 156 pt (§3.1)
/// or at large Dynamic Type (§3.4); an odd final card takes the whole row and the cards of a row share its height. A `Layout`, not a lazy grid: the
/// menu panel sizes itself from intrinsic content height (fixedSize), which a lazy container does not report.
public struct SecondaryGrid: Layout {
    var spacing: CGFloat = 8
    var minimumCell: CGFloat = 156
    /// Width when nothing is proposed: the 392 pt panel less its outer and card insets.
    static let idealWidth: CGFloat = 344
    var singleColumn = false

    public init(singleColumn: Bool = false) { self.singleColumn = singleColumn }

    private func rows(_ subviews: Subviews, width: CGFloat) -> [(range: Range<Int>, height: CGFloat)] {
        let columns = !singleColumn && width >= 2 * minimumCell + spacing ? 2 : 1
        return stride(from: 0, to: subviews.count, by: columns).map { start in
            let range = start..<min(start + columns, subviews.count)
            let cell = cellWidth(range.count, width: width)
            let height = range.map { subviews[$0].sizeThatFits(ProposedViewSize(width: cell, height: nil)).height }.max() ?? 0
            return (range, height)
        }
    }

    private func cellWidth(_ count: Int, width: CGFloat) -> CGFloat {
        count > 1 ? (width - spacing * CGFloat(count - 1)) / CGFloat(count) : width
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? Self.idealWidth
        let lines = rows(subviews, width: width)
        let height = lines.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(0, lines.count - 1))
        return CGSize(width: width, height: height)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, width: bounds.width) {
            let cell = cellWidth(row.range.count, width: bounds.width)
            for (column, index) in row.range.enumerated() {
                subviews[index].place(at: CGPoint(x: bounds.minX + CGFloat(column) * (cell + spacing), y: y), anchor: .topLeading,
                                      proposal: ProposedViewSize(width: cell, height: row.height))
            }
            y += row.height + spacing
        }
    }
}

/// "Most at risk" / "Watch" / "Closest limit" / "Check readings" (§3.2): the ranked reasons, worst first, each a jump
/// to its limit, and the counts ("1 reached · 1 at risk · 2 watching · 1 unknown"). Nil content when hidden.
public struct RiskSummaryPanel: View {
    let frame: DisplayFrame
    let placement: RiskSummaryPlacement
    /// "All accounts" while the panel's list is filtered: the summary still covers everything.
    let scope: String?
    let jump: (LimitID) -> Void
    /// Every reason in rank order (§3.2 "Detail lists every reason"), each a jump; four by default.
    @State private var showsAll = false
    @Environment(\.calendar) private var calendar
    private var locale: Locale { AppLocale.current }

    public init(frame: DisplayFrame, placement: RiskSummaryPlacement, scope: String? = nil, jump: @escaping (LimitID) -> Void) {
        self.frame = frame; self.placement = placement; self.scope = scope; self.jump = jump
    }

    public var body: some View {
        if let summary = frame.summary(placement: placement) {
            let reasons = Self.reasons(frame, limit: showsAll ? .max : 4)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text([Self.headline(summary.headline), scope].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption.weight(.semibold))
                    Spacer(minLength: 8)
                    Text(summary.label).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                }
                ForEach(reasons.shown) { row($0) }
                if reasons.more > 0 || showsAll {
                    Button { showsAll.toggle() } label: { Text(showsAll ? "Show fewer" : "+\(reasons.more) more").touchTarget() }
                        .buttonStyle(.borderless).font(.caption)
                        .accessibilityLabel(showsAll ? "Show fewer reasons" : "Show \(reasons.more) more reasons")
                }
            }
            .padding(12)
            // A hairline, not a tint: warning text keeps the surface `WarningPalette` is checked on (§3.7).
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(0.12)))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Self.headline(summary.headline))
        }
    }

    /// Watch or worse in rank order; otherwise the closest limit; with nothing live, the readings to check.
    static func reasons(_ frame: DisplayFrame, limit: Int = 4) -> (shown: [DisplayFrame.Entry], more: Int) {
        let urgent = frame.ranked.filter { ($0.severity ?? .uncertain) >= .watch }
        let all = !urgent.isEmpty ? urgent : !frame.ranked.isEmpty ? Array(frame.ranked.prefix(1)) : frame.unavailable
        return (Array(all.prefix(limit)), max(0, all.count - limit))
    }

    static func headline(_ headline: DisplayFrame.Headline) -> String {
        switch headline {
        case .mostAtRisk: "Most at risk"
        case .watch: "Watch"
        case .closestLimit: "Closest limit"
        case .checkReadings: "Check readings"
        }
    }

    private func row(_ entry: DisplayFrame.Entry) -> some View {
        let p = LimitPresentation(entry, now: frame.now, calendar: calendar, locale: locale)
        return Button { jump(entry.id) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.limit.title).font(.callout).lineLimit(1)
                    let line = p.status ?? p.estimate?.value ?? p.reset
                    if let line {
                        Label {
                            Text(line)
                        } icon: {
                            if let symbol = LimitCard.symbol(p) { Image(systemName: symbol) }
                        }
                        .font(.caption)
                        .limitToneStyle(p.tone)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 6)
                Text(p.percentText).font(.callout.weight(.semibold).monospacedDigit())
                    .foregroundStyle(p.tone == .muted ? HierarchicalShapeStyle.secondary : .primary)
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(p.accessibilityLabel)
        .accessibilityHint("Shows this limit")
    }
}

/// Settings ▸ Widgets (§3.5): which account each fixed tool widget shows, for a tool with several accounts in the
/// reading. "Most urgent" is the default; a chosen account that leaves the reading falls back to it, named by its alias.
public struct WidgetAccountPickers: View {
    let snapshots: [UsageSnapshot]
    /// After a change: the host asks WidgetKit for new timelines.
    let changed: () -> Void
    @State private var accounts = SharedStore.widgetAccounts

    public init(snapshots: [UsageSnapshot], changed: @escaping () -> Void) {
        self.snapshots = snapshots; self.changed = changed
    }

    public var body: some View {
        ForEach(ProviderID.allCases.filter { p in snapshots.filter { $0.provider == p }.count > 1 }) { provider in
            Picker("\(provider.displayName) widget", selection: Binding(
                get: { accounts[provider.rawValue] },
                set: {
                    accounts[provider.rawValue] = $0
                    SharedStore.widgetAccounts = accounts
                    changed()
                })) {
                Text("Most urgent").tag(String?.none)
                ForEach(snapshots.filter { $0.provider == provider }) { snapshot in
                    Text(snapshot.displayTitle).tag(Optional(snapshot.instanceID))
                }
            }
        }
    }
}
