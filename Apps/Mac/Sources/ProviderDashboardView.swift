import SwiftUI
import QuotaCore
import QuotaUI

/// One provider instance in a resizable window (Docs/redesign-astra-6.3.md §3.2): Limits, Costs and Account. Limits
/// draws every limit with the popover's presentation and its explanation; opened at a limit, it brings that one into
/// view. Opened from the panel's chevron, "All limits & spend" or "Show measurements".
struct ProviderDashboardView: View {
    enum Pane: String, CaseIterable { case limits = "Limits", costs = "Costs", account = "Account" }

    @Bindable var model: AppModel
    let instanceID: String
    @Environment(\.openSettings) private var openSettings
    @State private var pane: Pane = .limits
    @State private var detail: LimitID?
    /// Limits whose measurements (chart and data table) are open; "Show measurements" opens its limit's.
    @State private var measurementsOpen: Set<LimitID> = []

    private var instance: AppModel.Instance? { model.visibleInstances.first { $0.id == instanceID } }

    var body: some View {
        Group {
            if let instance {
                content(instance)
            } else {
                // The account was removed, the provider turned off, or its login went away since the window opened.
                ContentUnavailableView("Not available", systemImage: "questionmark.folder",
                                       description: Text("This account is no longer tracked. Turn it on in Settings ▸ Accounts."))
            }
        }
        .frame(minWidth: 520, idealWidth: 640, minHeight: 480, idealHeight: 720)
        .environment(\.appTheme, model.resolvedTheme)
    }

    private func content(_ instance: AppModel.Instance) -> some View {
        let state = model.states[instance.id] ?? .unavailable
        let snapshot = state.snapshot
        // Local logs are not split per organization, so only the provider's first shown instance carries the cost
        // report: "claude", or with claude.ai only, its first "claude-web:<org>".
        let isPrimary = model.visibleInstances.first { $0.provider == instance.provider }?.id == instance.id
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 12) {
                        ProviderMark(provider: instance.provider, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.title(for: instance)).font(.title2.weight(.semibold))
                            if let plan = snapshot?.subtitle { Text(plan).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Button { model.refreshNow() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                            .disabled(model.isRefreshing)
                    }
                    Picker("Show", selection: $pane) {
                        ForEach(Pane.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden()

                    switch pane {
                    case .limits: limits(instance, state: state)
                    case .costs: costs(instance, isPrimary: isPrimary)
                    case .account: account(instance, snapshot: snapshot)
                    }
                }
                .padding(20)
            }
            .onAppear { focusRequested(instance, proxy: proxy) }
            .onChange(of: model.dashboardFocus[instance.id]) { focusRequested(instance, proxy: proxy) }
        }
        .navigationTitle(model.title(for: instance))
    }

    /// A limit asked for by the panel ("Show measurements"): Limits pane, its measurements open, scrolled to it. Taken once.
    private func focusRequested(_ instance: AppModel.Instance, proxy: ScrollViewProxy) {
        guard let key = model.dashboardFocus.removeValue(forKey: instance.id) else { return }
        pane = .limits
        guard let limit = model.assessmentFrame().limits.first(where: { $0.id.instanceID == instance.id && $0.sourceKey == key })
        else { return }
        measurementsOpen.insert(limit.id)
        Task { @MainActor in proxy.scrollTo(limit.id, anchor: .top) }
    }

    private func limits(_ instance: AppModel.Instance, state: ProviderState) -> some View {
        section("Limits", systemImage: "gauge.with.dots.needle.50percent", accent: instance.provider.accent, tinted: false) {
            // A stable schedule (see MenuBarLabel.minute); its first date is the minute's start, so the clock is read here.
            TimelineView(.everyMinute) { _ in
                let now = Date()
                let entries = model.assessmentFrame(now: now).limits
                    .filter { $0.id.instanceID == instance.id }.map { DisplayFrame.Entry($0, at: now) }
                VStack(alignment: .leading, spacing: 12) {
                    if entries.isEmpty {
                        Text("No limits read yet.").foregroundStyle(.secondary)
                    }
                    // Every limit at full size, breakdowns included, in provider order.
                    ForEach(entries) { entry in
                        let open = Binding<Bool>(get: { detail == entry.id }, set: { if !$0, detail == entry.id { detail = nil } })
                        let shows = Binding<Bool>(get: { measurementsOpen.contains(entry.id) }, set: { show in
                            if show { measurementsOpen.insert(entry.id) } else { measurementsOpen.remove(entry.id) }
                        })
                        VStack(alignment: .leading, spacing: 6) {
                            LimitCard(entry: entry, style: .main, explain: { detail = entry.id })
                                .popover(isPresented: open) { EstimateDetail(entry: entry) }
                            DisclosureGroup("Measurements", isExpanded: shows) {
                                LimitHistoryChart(entry: entry, samples: samples(of: entry), now: now,
                                                  accent: instance.provider.accent)
                                    .padding(.top, 4)
                            }
                            .font(.callout)
                        }
                        .id(entry.id)
                    }
                }
            }
            if let snapshot = state.snapshot {
                if let notice = snapshot.modelLimitNotice {
                    Label(notice, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                }
                // Every amount in money: paid meters, balances, the included plan, and each capped budget's spend and cap,
                // which its card above shows only as a percentage.
                ForEach(snapshot.credits) { CreditsLine(credits: $0) }
                // Optional sources without a reading, including one the provider did not allocate (Grok Bot, §3.1).
                ForEach((snapshot.sourceAvailability ?? [:]).sorted { $0.key < $1.key }, id: \.key) { source in
                    Label("\(ProviderSection.sourceName(source.key)) \(source.value.phrase)", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if case .failed(let error, _) = state {
                Label(ProviderFailureCode(error).nextStep, systemImage: "exclamationmark.circle").font(.callout)
            }
            // The fix for a rejected Claude login lives in Settings; offer it where the failure is shown.
            if instance.id == "claude", model.claudeConnection == .reconnectRequired {
                Button {
                    model.settingsSection = .accounts
                    bringToFront { openSettings() }
                } label: { Label("Reconnect Claude…", systemImage: "arrow.triangle.2.circlepath") }
                    .buttonStyle(.borderedProminent).tint(.orange)
            }
        }
    }

    /// The kept readings behind a limit, on this Mac's history (both with and without the revised switches).
    private func samples(of entry: DisplayFrame.Entry) -> [UsageSample] {
        model.measurements.history.samples[UsageHistory.key(instanceID: entry.id.instanceID, windowID: entry.id.sourceID)] ?? []
    }

    @ViewBuilder private func costs(_ instance: AppModel.Instance, isPrimary: Bool) -> some View {
        section("Tokens & estimated cost", systemImage: "chart.bar.fill", accent: instance.provider.accent) {
            if let cost = isPrimary ? model.costs[instance.provider] : nil {
                CostSection(report: cost, style: .dashboard)
            } else if isPrimary {
                Text(model.isRefreshingCosts ? "Reading local logs…" : "No cost data for this provider yet.")
                    .foregroundStyle(.secondary)
            } else {
                // Logs on this Mac cannot be split per organization: the total sits on the provider's first account.
                Text("Costs are a provider total on this Mac, shown on the first \(instance.provider.displayName) account.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func account(_ instance: AppModel.Instance, snapshot: UsageSnapshot?) -> some View {
        section("Account", systemImage: "person.crop.circle", accent: instance.provider.accent) {
            if let plan = snapshot?.plan { DetailLine(title: "Plan", value: plan) }
            if let org = snapshot?.organization { DetailLine(title: "Organization", value: org) }
            if let account = snapshot?.account { DetailLine(title: "Account", value: account) }
            if let seat = snapshot?.seat { DetailLine(title: "Seat", value: seat) }
            if let resets = snapshot?.resetCreditsAvailable {
                DetailLine(title: "Limit resets available", value: "\(resets)")
                if let expiries = snapshot?.resetCreditExpiries, !expiries.isEmpty {
                    DetailLine(title: "Expire", value: expiries.map { $0.formatted(.dateTime.day().month(.abbreviated).locale(AppLocale.current)) }.joined(separator: ", "))
                }
            }
            if let fetched = snapshot?.fetchedAt {
                DetailLine(title: "Measured", value: fetched.relativeLabel)
            }
            HStack(spacing: 14) {
                Link(destination: instance.provider.dashboardURL) { Label("Open provider website", systemImage: "arrow.up.right.square") }
                Link(destination: instance.provider.statusURL) { Label("Status", systemImage: "waveform.path.ecg") }
                Spacer()
            }
            .font(.callout)
        }
    }

    /// `tinted: false` under warning text (Limits): the theme's plain card, as the popover's provider sections, the
    /// surfaces `WarningPalette` is checked on (§3.7). An accent wash, or Observatory's dark-variant text on the light
    /// glass, would leave them. Its heading takes the checked primary ink: an accent (Cursor's violet, 4.2:1 on
    /// Observatory's card) is not checked there.
    @ViewBuilder private func section<Content: View>(_ title: String, systemImage: String, accent: Color, tinted: Bool = true,
                                                     @ViewBuilder _ content: () -> Content) -> some View {
        let card = VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: systemImage).font(.headline)
                .foregroundStyle(tinted ? accent : paletteColor(WarningPalette.primaryText, theme: model.resolvedTheme))
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        if tinted {
            card.accentCard(accent, cornerRadius: 14)
        } else {
            card.themedCard(accent, cornerRadius: 14, tinted: false)
        }
    }
}
