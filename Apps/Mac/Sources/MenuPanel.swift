import SwiftUI
import QuotaCore
import QuotaUI

/// The whole UI: a header, one card or line per account, the summary, a footer (Docs/redesign-astra-6.3.md §3.1).
/// `PanelCard` decides what an account draws, from one assessment frame per minute: a `ProviderSection` at a glance, the
/// same card with its detail open, or a `CollapsedProviderRow`. Measurement charts live in the dashboard window.
struct MenuPanel: View {
    @Bindable var model: AppModel
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The limit whose estimate explanation is open; a summary jump sets it too.
    @State private var detail: LimitID?
    /// From five instances (§3.1 "Many providers"): the attention filter and a local Find over account names. A view of
    /// the list, not a setting: neither is saved, and a summary jump clears them when they hide its target.
    @State private var attentionOnly = false
    @State private var query = ""

    private var theme: AppTheme { model.resolvedTheme }
    private var isObservatory: Bool { theme == .observatory }
    /// §3.1: 392 pt, 12 pt outer insets, 12 pt card padding, 8 pt gaps (two 168 pt secondary cells).
    static let width: CGFloat = 392

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().opacity(isObservatory ? 0.3 : 1)
            if !model.hasOnboarded {
                setupPrompt
            } else {
                ScrollViewReader { proxy in
                    // A bare ScrollView inside a MenuBarExtra window gets no height proposal and collapses to zero.
                    // fixedSize makes it report its content height; the frame then caps it so long lists scroll.
                    ScrollView(.vertical) {
                        // One display clock for every card and the summary (§5.2); readings change only on refresh.
                        // A stable schedule (see MenuBarLabel.minute); its first date is the minute's start, so the
                        // clock itself is read here.
                        TimelineView(.everyMinute) { _ in
                            list(now: Date(), proxy: proxy)
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    // With a mouse attached macOS uses legacy scrollers that take width. While a card expands the
                    // window resizes a frame late, the scroller pops in, text rewraps, and the panel jitters.
                    .scrollIndicators(.never)
                    .frame(maxHeight: maxListHeight)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider().opacity(isObservatory ? 0.3 : 1)
            footer
        }
        .frame(width: Self.width)
        .themedPanelBackground()
        .environment(\.appTheme, theme)
        .onAppear { model.panelOpened() }
        // However a card closes (its own controls, its collapse, Collapse all), an explanation opened in it goes too, or it
        // would pop up again with the card. A summary jump sets `detail` on a card it has just opened or left alone.
        .onChange(of: [model.expanded, model.collapsedCards]) {
            if let id = detail?.instanceID, form(of: id) != .detail { detail = nil }
        }
        .onDisappear { model.panelNotice = nil }
    }

    private func list(now: Date, proxy: ScrollViewProxy) -> some View {
        let frame = model.assessmentFrame(now: now)
        let display = frame.display(at: now)
        let snapshots = model.visibleInstances.compactMap { model.states[$0.id]?.snapshot }
        // A common measurement age only when every reading shares the displayed minute; otherwise one per provider.
        let minutes = Set(snapshots.map { Int($0.fetchedAt.timeIntervalSince1970 / 60) })
        let many = model.visibleInstances.count >= Self.manyInstances
        let shown = model.visibleInstances.filter { passesFilters($0, frame: frame, now: now) }
        let filtering = shown.count < model.visibleInstances.count || (many && (attentionOnly || !query.isEmpty))
        return VStack(alignment: .leading, spacing: 8) {
            // A widget's limit that this Mac no longer reports (§3.5); cleared when the panel closes.
            if let notice = model.panelNotice {
                Label(notice, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
            }
            if model.showClaudeConnectTip { connectTip }
            if needsClaudeConnect { connectCard }
            if model.visibleInstances.isEmpty && !needsClaudeConnect {
                ContentUnavailableView("Nothing to track on this Mac", systemImage: "flame",
                                       description: Text("Log in to a provider on this Mac, then Refresh."))
            } else {
                if model.riskSummaryPlacement == .top { riskSummary(display, frame: frame, filtering: filtering, proxy: proxy) }
                if many {
                    listTools(attention: model.visibleInstances.filter { needsAttention($0, frame: frame, now: now) }.count)
                }
                HStack(alignment: .firstTextBaseline) {
                    Text("This Mac").font(.caption.weight(.semibold))
                    Spacer()
                    if minutes.count == 1, let measured = snapshots.first?.fetchedAt {
                        Text("Measured \(measured.relativeLabel)").font(.caption)
                    }
                }
                .foregroundStyle(isObservatory ? ObservatoryTheme.secondaryText : .secondary)
                providerRows(shown, frame: frame, now: now, showsAge: minutes.count > 1)
                if shown.isEmpty {
                    Text(attentionOnly && query.isEmpty ? "Nothing needs attention." : "No account matches.")
                        .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 8)
                }
                if model.riskSummaryPlacement == .bottom { riskSummary(display, frame: frame, filtering: filtering, proxy: proxy) }
            }
        }
        .padding(12)
    }

    /// §3.1: Find, the attention filter and Collapse all appear at five instances.
    static let manyInstances = 5

    /// "[All 6] [Needs attention 2] [Find…] [Collapse all]". Nothing is reordered.
    private func listTools(attention: Int) -> some View {
        HStack(spacing: 6) {
            Picker("Show", selection: $attentionOnly) {
                Text("All \(model.visibleInstances.count)").tag(false)
                Text("Needs attention \(attention)").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityLabel("Show accounts")
            TextField("Find", text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Find an account")
            Button { model.expanded.removeAll() } label: { Image(systemName: "rectangle.compress.vertical") }
                .buttonStyle(.borderless)
                .help("Collapse all")
                .accessibilityLabel("Collapse all")
                .disabled(model.expanded.isEmpty)
        }
        .controlSize(.small)
    }

    /// The attention filter (§3.1): watch, reached, likely, failed and stale.
    private func needsAttention(_ instance: AppModel.Instance, frame: AssessmentFrame, now: Date) -> Bool {
        let entries = frame.limits.filter { $0.id.instanceID == instance.id }.map { DisplayFrame.Entry($0, at: now) }
        if entries.contains(where: { ($0.severity ?? .uncertain) >= .watch }) { return true }
        let state = model.states[instance.id] ?? .unavailable
        if case .failed = state { return true }
        let status = ProviderSyncStatus(instanceID: instance.id, provider: instance.provider, state: state, lastAttemptAt: nil,
                                        refreshInterval: model.measurementInterval(for: instance.id))
        return state.snapshot == nil || status.freshness(now: now) != .fresh
    }

    /// Below five instances there is nothing to filter. Find matches the account's name only, never private data.
    private func passesFilters(_ instance: AppModel.Instance, frame: AssessmentFrame, now: Date) -> Bool {
        guard model.visibleInstances.count >= Self.manyInstances else { return true }
        let find = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !find.isEmpty, !model.title(for: instance).localizedCaseInsensitiveContains(find) { return false }
        return !attentionOnly || needsAttention(instance, frame: frame, now: now)
    }

    /// Leave room for the menu bar, header and footer on the smallest common display.
    private var maxListHeight: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 800
        return max(200, screen - 160)
    }

    private var header: some View {
        HStack(spacing: 8) {
            if theme == .goodLimits {
                GoodLimitsWordmark(size: 14)
            } else {
                Image(nsImage: NSImage(named: "AppIcon") ?? NSApp.applicationIconImage).resizable().frame(width: 22, height: 22)
                Text("QuotaVadis")
                    .font(.headline)
                    .foregroundStyle(isObservatory ? ObservatoryTheme.starlight : .primary)
            }
            Spacer()
            if model.isRefreshing {
                ProgressView().controlSize(.small)
            } else if model.hasOnboarded, !model.visibleInstances.isEmpty {
                // Coverage, not completion: a finished refresh can still leave a reading failed or partial (§3.1).
                TimelineView(.everyMinute) { _ in
                    Text(coverage(now: Date()))
                        .font(.caption)
                        .foregroundStyle(isObservatory ? ObservatoryTheme.secondaryText : .secondary)
                }
            }
            Button { model.refreshNow() } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .foregroundStyle(isObservatory ? ObservatoryTheme.starlight : .primary)
                .help("Refresh now (⌘R)")
                .accessibilityLabel("Refresh now")
                .keyboardShortcut("r")
                .disabled(!model.hasOnboarded)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .themedChromeBackground()
    }

    private var setupPrompt: some View {
        VStack(spacing: 10) {
            Image(systemName: "sparkles").font(.largeTitle).foregroundStyle(ProviderID.claude.accent)
            Text("Finish setting up").font(.headline)
            Text("QuotaVadis reads nothing until you choose what to track.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button("Continue setup") { bringToFront { openWindow(id: "welcome") } }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity)
        .padding(24)
    }

    /// Claude is on, but nothing can read it: no QuotaVadis login, no Claude Code, no claude.ai session.
    private var needsClaudeConnect: Bool {
        model.enabledProviders.contains(.claude) && model.claudeConnection == .notConnected
            && !model.visibleInstances.contains { $0.provider == .claude }
    }

    private var connectCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 9) {
                ProviderMark(provider: .claude, size: 26)
                Text("Claude").font(.headline)
                Spacer()
                StatusBadge(connection: .notConnected)
            }
            Text("Connect your Claude subscription to see its limits here.").font(.caption).foregroundStyle(.secondary)
            Button { openAccounts() } label: { Label("Connect Claude…", systemImage: "link") }
                .buttonStyle(.borderedProminent).controlSize(.small).tint(ProviderID.claude.accent)
        }
        .padding(12)
        .themedCard(ProviderID.claude.accent)
    }

    /// Existing installs reading Claude Code's item: one dismissible suggestion, never a forced migration.
    private var connectTip: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "key.fill").foregroundStyle(ProviderID.claude.accent)
            VStack(alignment: .leading, spacing: 4) {
                Text("Stop Keychain prompts for Claude").font(.caption.weight(.semibold))
                Text("Connect QuotaVadis’s own Claude login in Settings.").font(.caption).foregroundStyle(.secondary)
                Button("Connect…") { openAccounts() }.controlSize(.small)
            }
            Spacer()
            Button { model.claudeConnectTipDismissed = true } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless).accessibilityLabel("Dismiss")
        }
        .padding(10)
        .background(tipBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            if isObservatory {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(ProviderID.claude.accent.opacity(0.3), lineWidth: 1)
            }
        }
    }

    private var tipBackground: Color {
        switch theme {
        case .observatory: ObservatoryTheme.cardSurface
        case .goodLimits: GoodLimitsTheme.card
        case .auto, .standard: ProviderID.claude.accent.opacity(0.08)
        }
    }

    /// "2 of 2 current", or "1 current · 1 partial · 2 unavailable": instances by the state of their reading.
    private func coverage(now: Date) -> String {
        var current = 0, partial = 0, unavailable = 0
        for instance in model.visibleInstances {
            let state = model.states[instance.id] ?? .unavailable
            let status = ProviderSyncStatus(instanceID: instance.id, provider: instance.provider, state: state, lastAttemptAt: nil,
                                            refreshInterval: model.measurementInterval(for: instance.id))
            guard let snapshot = state.snapshot, status.freshness(now: now) == .fresh else { unavailable += 1; continue }
            if snapshot.isPartial { partial += 1 } else { current += 1 }
        }
        if partial + unavailable == 0 { return "\(current) of \(current) current" }
        return [(current, "current"), (partial, "partial"), (unavailable, "unavailable")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
    }

    private func isLoading(_ instanceID: String) -> Bool { model.states[instanceID] == nil && model.isRefreshing }

    private func form(of instanceID: String) -> PanelCard.Form {
        PanelCard.form(density: model.panelDensity, expanded: model.expanded.contains(instanceID),
                       collapsed: model.collapsedCards.contains(instanceID), loading: isLoading(instanceID))
    }

    /// The limits the status item shows (§3.3): each keeps its card, and `menuBarMarks` says which cards carry the mark.
    private func menuBarSources(now: Date) -> Set<LimitID> { Set(model.menuBarReadings(now: now).compactMap { $0?.entry.id }) }

    private func entries(of instanceID: String, in frame: AssessmentFrame, now: Date) -> [DisplayFrame.Entry] {
        frame.limits.filter { $0.id.instanceID == instanceID }.map { DisplayFrame.Entry($0, at: now) }
    }

    /// One account's card as `ProviderSection` lays it out, by the same rule; nil without a reading.
    private func layout(of instanceID: String, in frame: AssessmentFrame, now: Date, expanded: Bool,
                        menuBarSources: Set<LimitID>) -> LimitSelection.Layout? {
        model.states[instanceID]?.snapshot.map {
            LimitSelection.layout($0, entries: entries(of: instanceID, in: frame, now: now), pick: model.primaryWindowIDs[instanceID],
                                  expanded: expanded, menuBarSources: menuBarSources)
        }
    }

    /// Decided once for the whole list: whether a mark tells anything depends on every card drawn, not on one account.
    private func menuBarMarks(_ instances: [AppModel.Instance], frame: AssessmentFrame, now: Date,
                              menuBarSources: Set<LimitID>) -> Set<LimitID> {
        let listed = instances.flatMap { instance -> [LimitID] in
            let form = self.form(of: instance.id)
            guard form == .face || form == .detail else { return [] }
            return layout(of: instance.id, in: frame, now: now, expanded: form == .detail, menuBarSources: menuBarSources)?.cardIDs ?? []
        }
        return MenuBarMarks.marked(sources: menuBarSources, listed: listed)
    }

    private func providerRows(_ instances: [AppModel.Instance], frame: AssessmentFrame, now: Date, showsAge: Bool) -> some View {
        let menuBarSources = self.menuBarSources(now: now)
        let marks = menuBarMarks(instances, frame: frame, now: now, menuBarSources: menuBarSources)
        return ForEach(instances) { instance in
            let entries = self.entries(of: instance.id, in: frame, now: now)
            let form = self.form(of: instance.id)
            Group {
                switch form {
                case .loading:
                    // First read after setup: a spinner, not "sign in and refresh" for the second the fetch takes.
                    loadingCard(instance).padding(12)
                case .line(let extras):
                    CollapsedProviderRow(provider: instance.provider, title: model.title(for: instance), state: model.states[instance.id],
                                         entries: entries, pick: model.primaryWindowIDs[instance.id], now: now,
                                         isLoading: isLoading(instance.id), extras: extras, menuBarSources: menuBarSources) {
                        animated {
                            PanelCard.openLine(instance.id, density: model.panelDensity, expanded: &model.expanded,
                                               collapsed: &model.collapsedCards)
                        }
                    }
                    .padding(9)
                case .face, .detail:
                    section(instance, entries: entries, isOpen: form == .detail, now: now, showsAge: showsAge,
                            menuBarSources: menuBarSources, menuBarMarks: marks)
                        .padding(12)
                }
            }
            .themedCard(instance.provider.accent, tinted: form == .loading)
            .contextMenu {
                Button("Open in window") { openDashboard(instance.id, at: nil) }
                if model.panelDensity == .standard {
                    Button(form == .line(extras: false) ? "Expand" : "Collapse") { toggleCollapsed(instance.id) }
                }
                if entries.count > 1 {
                    Picker("Show as main bar", selection: reportedPick(instance.id, entries: entries)) {
                        Text("Automatic").tag(String?.none)
                        ForEach(entries) { Text($0.limit.title.components(separatedBy: " · ").last ?? $0.limit.title)
                            .tag(Optional($0.limit.sourceKey)) }
                    }
                }
            }
        }
    }

    /// The card, the same view at a glance and with its detail open, in both densities. Costs are a provider total, so only
    /// the account that carries them shows them.
    private func section(_ instance: AppModel.Instance, entries: [DisplayFrame.Entry], isOpen: Bool, now: Date, showsAge: Bool,
                         menuBarSources: Set<LimitID>, menuBarMarks: Set<LimitID>) -> some View {
        let inline = InlineDetail(cost: model.isPrimary(instance) ? model.costs[instance.provider] : nil,
                                  openWindow: { openDashboard(instance.id, at: $0) })
        // Simple has no collapse of its own: closing the detail returns to the line.
        let collapse: (() -> Void)? = model.panelDensity == .standard ? { toggleCollapsed(instance.id) } : nil
        return ProviderSection(provider: instance.provider, title: model.title(for: instance),
                               state: model.states[instance.id] ?? .unavailable, entries: entries,
                               pick: pickBinding(instance.id), detail: $detail, isExpanded: isOpen, now: now, showsAge: showsAge,
                               menuBarSources: menuBarSources, menuBarMarks: menuBarMarks,
                               statusInterval: model.measurementInterval(for: instance.id), action: action(for: instance),
                               inline: inline, collapse: collapse) {
            animated { CollapsedCards.toggle(instance.id, in: &model.expanded) }
        }
    }

    private func animated(_ change: () -> Void) {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) { change() }
    }

    /// One line or the card as it was left (`CollapsedCards`): a view of the list, saved per account.
    private func toggleCollapsed(_ instanceID: String) {
        animated { CollapsedCards.toggle(instanceID, in: &model.collapsedCards) }
    }

    /// The saved main pick, as it is stored: a pick this reading lacks stays saved until the user picks again.
    private func pickBinding(_ instanceID: String) -> Binding<String?> {
        Binding(get: { model.primaryWindowIDs[instanceID] }, set: { model.primaryWindowIDs[instanceID] = $0 })
    }

    /// The saved pick as the context menu shows it: the pick while one of `entries` (a window or a capped budget) is
    /// it, Automatic otherwise. Like the visible Main menu, a pick this reading lacks is never written back.
    private func reportedPick(_ instanceID: String, entries: [DisplayFrame.Entry]) -> Binding<String?> {
        Binding(get: {
            model.primaryWindowIDs[instanceID].flatMap { LimitSelection.resolve($0, among: entries.map(\.limit.sourceKey)) }
        }, set: { model.primaryWindowIDs[instanceID] = $0 })
    }

    private func openDashboard(_ instanceID: String, at sourceKey: String?) {
        detail = nil
        model.dashboardFocus[instanceID] = sourceKey
        bringToFront { openWindow(id: "dashboard", value: instanceID) }
    }

    private func loadingCard(_ instance: AppModel.Instance) -> some View {
        HStack(spacing: 9) {
            HStack(spacing: 9) {
                ProviderMark(provider: instance.provider, size: 26)
                Text(model.title(for: instance)).font(.headline)
                Spacer()
                ProgressView().controlSize(.small)
                Text("Reading limits…").font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            // Collapsible from the first read on, like every other card.
            Button { toggleCollapsed(instance.id) } label: { Image(systemName: "chevron.up") }
                .buttonStyle(.borderless)
                .help("Collapse")
                .accessibilityLabel("Collapse \(model.title(for: instance))")
        }
    }

    /// Reconnect lives on the card it fixes; the flow itself is in Settings ▸ Accounts.
    private func action(for instance: AppModel.Instance) -> ProviderRowAction? {
        guard instance.id == "claude", model.claudeConnection == .reconnectRequired else { return nil }
        return ProviderRowAction(title: "Reconnect Claude…", systemImage: "arrow.triangle.2.circlepath", isWarning: true) { openAccounts() }
    }

    private func openAccounts() {
        model.settingsSection = .accounts
        bringToFront { openSettings() }
    }

    /// Bottom by default, top or hidden from Settings (§3.2). Hidden = no summary and no badge; inline warnings stay.
    /// It always covers every account; while the list is filtered it says so ("All accounts").
    private func riskSummary(_ display: DisplayFrame, frame: AssessmentFrame, filtering: Bool, proxy: ScrollViewProxy) -> some View {
        RiskSummaryPanel(frame: display, placement: model.riskSummaryPlacement, scope: filtering ? "All accounts" : nil) {
            jump(to: $0, frame: frame, proxy: proxy)
        }
    }

    /// A summary jump (§3.1): show the limit if its card hides it (`PanelCard.reveal`), scroll it into view, open its
    /// explanation (which also moves focus to it). Nothing is reordered.
    private func jump(to id: LimitID, frame: AssessmentFrame, proxy: ScrollViewProxy) {
        let now = Date()
        // A filter that hides the target gives way (§3.1).
        if let instance = model.visibleInstances.first(where: { $0.id == id.instanceID }),
           !passesFilters(instance, frame: frame, now: now) {
            attentionOnly = false
            query = ""
        }
        // What the closed card shows, by the card's own rule.
        let face = layout(of: id.instanceID, in: frame, now: now, expanded: false, menuBarSources: menuBarSources(now: now))
        let onFace = face.map { $0.cardIDs.contains(id) } ?? true
        PanelCard.reveal(id.instanceID, onFace: onFace, density: model.panelDensity, expanded: &model.expanded,
                         collapsed: &model.collapsedCards)
        // After the card has laid out, so the target exists to scroll to.
        Task { @MainActor in
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) }
            detail = id
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button { bringToFront { openSettings() } } label: { Label("Settings", systemImage: "gearshape") }
                .help("Settings (⌘,)")
                .keyboardShortcut(",")
                .foregroundStyle(isObservatory ? ObservatoryTheme.starlight : .primary)
            Spacer()
            Button { bringToFront { openWindow(id: "about") } } label: { Image(systemName: "info.circle") }
                .help("About QuotaVadis")
                .accessibilityLabel("About QuotaVadis")
                .foregroundStyle(isObservatory ? ObservatoryTheme.secondaryText : .secondary)
            Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                .help("Quit (⌘Q)")
                .accessibilityLabel("Quit QuotaVadis")
                .keyboardShortcut("q")
                .foregroundStyle(isObservatory ? ObservatoryTheme.secondaryText : .secondary)
        }
        .buttonStyle(.borderless)
        .font(.callout)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .themedChromeBackground()
    }
}

extension AppModel {
    /// Main bar pick for one card, a window or a capped budget; nil is Automatic. A pick the snapshot no longer reports
    /// reads as Automatic (a Picker with no matching tag would write its first tag back) but stays saved for its return.
    func primaryWindowBinding(_ instanceID: String) -> Binding<String?> {
        Binding(get: {
            guard let snapshot = self.states[instanceID]?.snapshot, let pick = self.primaryWindowIDs[instanceID] else { return nil }
            let main = LimitSelection.main(in: snapshot, pick: pick)
            return main.unavailablePick == nil ? main.sourceKey : nil
        }, set: { self.primaryWindowIDs[instanceID] = $0 })
    }
}

/// A menu bar app is never the active app, so its windows open behind whatever is frontmost.
/// Go regular and activate first, open, then make the newest window key once SwiftUI has created it.
/// The deprecated ignoringOtherApps form on purpose: cooperative `activate()` may be declined when another
/// app is frontmost, and this is always an explicit user request.
@MainActor
func bringToFront(_ open: () -> Void) {
    WindowActivationController.shared.setRegular(true)
    NSApp.activate(ignoringOtherApps: true)
    open()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        let candidates = NSApp.windows.filter { $0.isVisible && $0.canBecomeKey && !($0.className.contains("StatusBar") || $0.className.contains("MenuBarExtra")) }
        candidates.last?.makeKeyAndOrderFront(nil)
        // Settles the policy even if nothing opened (back to accessory) or the window was already key.
        WindowActivationController.shared.update()
    }
}
