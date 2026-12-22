import SwiftUI
import QuotaCore
import QuotaUI
import WidgetKit

/// Settings sidebar sections. Kept on the model so the panel can open Settings straight at Accounts.
enum SettingsSection: String, CaseIterable, Identifiable {
    case general, accounts, limits, appearance, notifications, sync, updates, cost
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .accounts: "Accounts"
        case .limits: "Limits & appearance"
        case .appearance: "Menu Bar"
        case .notifications: "Notifications"
        case .sync: "Sync & Widgets"
        case .updates: "Updates"
        case .cost: "Cost Estimates"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape.fill"
        case .accounts: "person.2.fill"
        case .limits: "rectangle.3.group.fill"
        case .appearance: "menubar.rectangle"
        case .notifications: "bell.badge.fill"
        case .sync: "icloud.fill"
        case .updates: "arrow.down.circle.fill"
        case .cost: "dollarsign.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .general: .gray
        case .accounts: ProviderID.claude.accent
        case .limits: .orange
        case .appearance: .indigo
        case .notifications: .red
        case .sync: .blue
        case .updates: .green
        case .cost: .teal
        }
    }
}

struct SettingsView: View {
    @Bindable var model: AppModel
    @Bindable var updater: Updater
    @State private var showKeychainPicker = false
    @State private var showAdvancedClaude = false

    private var refreshDescription: String {
        var text = model.isAdaptiveRefresh
            ? "Adaptive: every 2 min right after you open the panel, 5 min while you work with the tools or looked within the hour, 15–30 min when idle, 30 min on Low Power. Opening the panel always refreshes."
            : "Fixed interval. Claude is still read at most every 5 minutes: Anthropic's usage API throttles faster polling."
        if let reason = model.adaptiveReason, let next = model.nextRefreshAt {
            text += " Now: \(reasonLabel(reason)), next check \(next.relativeLabel)."
        }
        text += " After an HTTP 429 the app backs off and keeps the last values."
        return text
    }

    /// Plain words for the policy's reason, not its enum case.
    private func reasonLabel(_ reason: AdaptiveRefreshPolicy.Reason) -> String {
        switch reason {
        case .constrained: "Low Power or hot, 30 min"
        case .recentInteraction: "panel opened just now, 2 min"
        case .warm: "looked within the hour, 5 min"
        case .codingActivity: "tools in use, 5 min"
        case .idle: "idle, 15 min"
        case .longIdle: "idle for hours, 30 min"
        }
    }

    private var syncDescription: String {
        if let error = model.lastSyncError { return error }
        guard model.syncEnabled else {
            return model.isSyncing ? "Removing this Mac's published data…" : "Sync is off. Local widget data stays on this Mac."
        }
        switch model.syncStatus {
        case .noAccount: return "Sign in to iCloud in System Settings to sync."
        case .restricted: return "iCloud is restricted on this Mac."
        case .unavailable(let why): return why
        case .unknown, .available:
            if let error = model.lastSyncError { return "Last push failed: \(error)" }
            if let date = model.lastSyncPush { return "Last pushed \(date.relativeLabel). " }
            return "Publishes this Mac's numbers to your iCloud private database for the iOS app. No credentials leave this Mac."
        }
    }

    var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: Binding(get: { model.settingsSection }, set: { if let s = $0 { model.settingsSection = s } })) { section in
                Label {
                    Text(section.title)
                } icon: {
                    Image(systemName: section.symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(section.color.gradient, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .tag(section)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
        } detail: {
            detail(model.settingsSection)
                .navigationTitle(model.settingsSection.title)
        }
        .frame(minWidth: 700, idealWidth: 760, minHeight: 480, idealHeight: 560)
        .onAppear {
            model.refreshCredentialStatuses()
            showAdvancedClaude = model.claudeSource != .automatic || !model.extraClaudeServices.isEmpty || !model.manualClaudeSessionKey.isEmpty
        }
    }

    @ViewBuilder private func detail(_ section: SettingsSection) -> some View {
        switch section {
        case .general: general
        case .accounts: accounts
        case .limits: limits
        case .appearance: appearance
        case .notifications: notifications
        case .sync: syncAndWidgets
        case .updates: updates
        case .cost: cost
        }
    }

    // MARK: - Panes

    private var general: some View {
        pane {
            Section {
                Picker("Refresh", selection: $model.refreshIntervalSeconds) {
                    Text("Adaptive (2–30 min)").tag(0)
                    Text("30 seconds").tag(30)
                    Text("1 minute").tag(60)
                    Text("5 minutes").tag(300)
                    Text("15 minutes").tag(900)
                    Text("30 minutes").tag(1800)
                }
                Toggle("Launch at login", isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                Text(refreshDescription).font(.caption).foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Button(model.cliInstalled ? "Reinstall command line tool" : "Install command line tool") { model.installCLI() }
                    Spacer()
                    Text(model.cliInstalled ? "installed at /usr/local/bin/quotavadis" : "").font(.caption).foregroundStyle(.secondary)
                }
                if let message = model.cliInstallMessage { Text(message).font(.caption).foregroundStyle(.secondary) }
                Text("`quotavadis` prints the same limits in Terminal: a table, `--json`, `--watch 60`, `--provider codex`, `cost`. Uses the same logins as the app.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("Command line") }
        }
    }

    private var accounts: some View {
        pane {
            Section {
                ClaudeConnectionView(model: model)
                    .padding(.vertical, 6)
            } header: {
                Text("Claude")
            } footer: {
                if model.claudeConnection == .notConnected, model.claudeCodeAvailable {
                    Text("Until you connect, Claude limits come from Claude Code’s login, which makes macOS ask for Keychain access.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Track") {
                ForEach(ProviderID.allCases) { id in
                    ProviderToggleRow(model: model, provider: id)
                }
            }
            Section {
                Toggle("Show advanced Claude sources", isOn: $showAdvancedClaude)
            } footer: {
                Text("Claude Code’s login, a claude.ai web session and extra organizations. Most people don’t need these.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if showAdvancedClaude { advancedClaude }
        }
    }

    @ViewBuilder private var advancedClaude: some View {
        Section {
            Picker("Read limits from", selection: $model.claudeSource) {
                Text("Automatic").tag(UsageService.ClaudeSource.automatic)
                Text("Claude login only").tag(UsageService.ClaudeSource.claudeCode)
                Text("claude.ai web session").tag(UsageService.ClaudeSource.web)
            }
            LabeledContent("Claude Code", value: model.claudeCodeAvailable ? "logged in on this Mac" : "not found")
            LabeledContent("claude.ai session", value: model.claudeWebAvailable ? "found (Claude app, Chrome or pasted key)" : "not found")
            ClaudeSessionKeyField(model: model)
        } header: {
            Text("Claude sources")
        } footer: {
            Text("Automatic uses your QuotaVadis login when connected, otherwise Claude Code’s, and adds organizations from a claude.ai session (the Claude desktop app, Chrome, or a pasted sessionKey; Safari is not read). “Claude login only” skips the web session.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section {
            ForEach(model.extraClaudeServices, id: \.self) { service in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(model.states["claude:" + AppModel.suffix(service)]?.snapshot?.organization ?? "Organization (\(AppModel.suffix(service)))")
                        Text(service).font(.caption2).foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Button(role: .destructive) { model.extraClaudeServices.removeAll { $0 == service } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                }
            }
            Button("Add organization…") { showKeychainPicker = true }
                .popover(isPresented: $showKeychainPicker) { ClaudeKeychainPicker(model: model, isPresented: $showKeychainPicker) }
        } header: {
            Text("Claude organizations")
        } footer: {
            Text("Only for several Claude organizations with Claude Code: each needs its own Claude Code login. With a claude.ai web session, organizations are picked up automatically.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// §3.3 "Limits & appearance": theme, where the summary goes, density and each account's main bar. Every change
    /// applies at once; the card menus bind to the same values.
    private typealias MainBarPick = (instance: AppModel.Instance, choices: [(key: String, title: String)])

    /// Accounts with more than one limit to choose the main bar from.
    private var mainBarPicks: [MainBarPick] {
        var picks: [MainBarPick] = []
        for instance in model.visibleInstances {
            guard let snapshot = model.states[instance.id]?.snapshot else { continue }
            let choices: [(key: String, title: String)] = LimitSelection.mainChoices(in: snapshot)
            if choices.count > 1 { picks.append((instance: instance, choices: choices)) }
        }
        return picks
    }

    private func mainBarsSection(_ pickable: [MainBarPick]) -> some View {
        Section {
            ForEach(pickable, id: \.instance) { (item: MainBarPick) in
                Picker(model.title(for: item.instance), selection: model.primaryWindowBinding(item.instance.id)) {
                    Text("Automatic").tag(String?.none)
                    ForEach(item.choices, id: \.key) { (choice: (key: String, title: String)) in
                        Text(choice.title).tag(Optional(choice.key))
                    }
                }
            }
        } header: {
            Text("Main bars")
        } footer: {
            Text("Which limit gets the big bar on each card; the others move to the small cards below. Automatic shows the session, else the first limit. Also in the card’s right-click menu.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Per account, one line in the Standard panel or the card; the card's chevron and right-click menu
    /// change the same choice.
    private var collapsedCardsSection: some View {
        Section {
            ForEach(model.visibleInstances) { instance in
                Toggle(model.title(for: instance), isOn: Binding(
                    get: { model.collapsedCards.contains(instance.id) },
                    set: { collapse in
                        if collapse { _ = model.collapsedCards.insert(instance.id) } else { _ = model.collapsedCards.remove(instance.id) }
                    }))
            }
        } header: {
            Text("Collapsed cards")
        } footer: {
            Text("A collapsed card is one line in the panel: the account’s main limit, its percentage and when it runs out or resets. It still counts in Most at risk, notifications, the menu bar and widgets. Also from the card’s chevron or right-click menu.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var limits: some View {
        let pickable = mainBarPicks
        return pane {
            Section {
                Picker("Theme", selection: $model.appTheme) {
                    ForEach(AppTheme.allCases, id: \.self) { Text(verbatim: $0.displayName).tag($0) }
                }
                if model.appTheme == .auto {
                    Text(model.autoThemeExplanation).font(.caption).foregroundStyle(.secondary)
                }
                if model.resolvedTheme == .goodLimits {
                    GoodLimitsWordmark(size: 15)
                }
            } header: {
                Text("Visual theme")
            } footer: {
                Text("Auto uses GoodLimits.ai when a tracked account belongs to GoodData, otherwise the default look; GoodLimits.ai also styles the widgets. Observatory is a space-inspired look for the popover and cards. Themes compose with your layout and main-bar choices.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Picker("Most at risk", selection: $model.riskSummaryPlacement) {
                    Text("Bottom").tag(RiskSummaryPlacement.bottom)
                    Text("Top").tag(RiskSummaryPlacement.top)
                    Text("Hidden").tag(RiskSummaryPlacement.hidden)
                }
                .pickerStyle(.segmented)
                Picker("Density", selection: $model.panelDensity) {
                    Text("Standard").tag(PanelDensity.standard)
                    Text("Simple").tag(PanelDensity.simple)
                }
            } header: {
                Text("Panel")
            } footer: {
                Text("Most at risk sums up the limit closest to running out, with the “1 reached · 1 at risk” count. Hidden removes the summary only: warnings on the cards and notifications stay. Standard shows a card per account. Simple shows one line: the main limit, its percentage and when it runs out or resets; click it for the card.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            // Simple is all lines: the choice waits, unchanged, for Standard.
            if model.panelDensity == .standard, !model.visibleInstances.isEmpty {
                collapsedCardsSection
            }
            if !pickable.isEmpty {
                mainBarsSection(pickable)
            }
        }
    }

    /// Whether any shown number or bar is Highest usage, the only choice exclusions apply to.
    private var usesHighestUsage: Bool {
        model.menuBarDisplayStyle == .icon ? model.menuBarSource == .worst : model.menuBarBarSources.contains(.worst)
    }

    /// §3.3 "Menu Bar": the preview, then the source, then the look.
    private var appearance: some View {
        let context = model.menuBarContext()
        let options = context.options(keeping: [model.menuBarSource] + model.menuBarBarSources)
        return pane {
            Section {
                MenuBarPreview(model: model)
                MenuBarExamples(model: model)
            } header: {
                Text("Preview")
            } footer: {
                Text("Top: your menu bar now. Below: the same look without a current reading, with a fresh one, a likely limit and a last reading.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Picker("Show", selection: $model.menuBarDisplayStyle) {
                    Text("Icon and number").tag(MenuBarDisplayStyle.icon)
                    Text("Filled bars").tag(MenuBarDisplayStyle.bars)
                }
                .pickerStyle(.segmented)
                if model.menuBarDisplayStyle == .icon {
                    Picker("Number", selection: Binding(get: { context.listed(model.menuBarSource) }, set: { model.menuBarSource = $0 })) {
                        ForEach(options, id: \.source) { Text($0.label).tag($0.source) }
                    }
                } else {
                    let count = model.menuBarBarSources.count
                    ForEach(Array(model.menuBarBarSources.enumerated()), id: \.offset) { index, source in
                        HStack {
                            Picker("Bar \(index + 1)", selection: Binding(get: { context.listed(source) }, set: { model.setBarSource($0, at: index) })) {
                                ForEach(options, id: \.source) { Text($0.label).tag($0.source) }
                            }
                            Button { model.moveBar(at: index, by: -1) } label: { Image(systemName: "chevron.left") }
                                .disabled(index == 0)
                                .help("Move left")
                                .accessibilityLabel("Move bar \(index + 1) left")
                            Button { model.moveBar(at: index, by: 1) } label: { Image(systemName: "chevron.right") }
                                .disabled(index == count - 1)
                                .help("Move right")
                                .accessibilityLabel("Move bar \(index + 1) right")
                            if count > 1 {
                                Button(role: .destructive) { model.removeBar(at: index) } label: { Image(systemName: "minus.circle") }
                                    .help("Remove")
                                    .accessibilityLabel("Remove bar \(index + 1)")
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                    if count < MenuBarSlots.max {
                        Button("Add bar") { model.addBar() }
                    }
                }
            } header: {
                Text("Source")
            } footer: {
                Text("Highest usage: the highest current limit, leaving out the ones unticked below. Most at risk: the panel’s top limit, else the closest one, else the highest reading. Follow main bar: whatever that card shows big. A chosen limit stays fixed: while it is not current it shows its last reading with a clock, and a dash while its account is off. Up to \(MenuBarSlots.max) bars.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if usesHighestUsage {
                Section {
                    ForEach(model.menuBarCandidates, id: \.key) { candidate in
                        Toggle(candidate.label, isOn: Binding(
                            get: { model.isCountedInHighestUsage(instanceID: candidate.instanceID, windowKey: candidate.windowKey) },
                            set: { model.setCountedInHighestUsage($0, instanceID: candidate.instanceID, windowKey: candidate.windowKey) }))
                    }
                } header: {
                    Text("Counted in “Highest usage”")
                } footer: {
                    Text("Untick a limit to leave it out of Highest usage. New limits count by default. Most at risk and fixed choices ignore this list.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section {
                if model.menuBarDisplayStyle == .icon {
                    Toggle("Show percentage", isOn: $model.showPercentInMenuBar)
                    Toggle("Colour icon", isOn: $model.useAppIconInMenuBar)
                } else {
                    Picker("Bar look", selection: $model.menuBarStyle) {
                        Text("Circular").tag(MenuBarBadgeStyle.circular)
                        Text("Classic").tag(MenuBarBadgeStyle.classic)
                    }
                    .pickerStyle(.segmented)
                    Toggle("Show percentage", isOn: $model.showPercentInMenuBar)
                    if model.showPercentInMenuBar {
                        Picker("Percentage", selection: $model.menuBarPercentPlacement) {
                            Text("Beside each bar").tag(MenuBarPercentPlacement.beside)
                            Text("Inside each bar").tag(MenuBarPercentPlacement.inside)
                        }
                    }
                    Toggle("Show vendor mark", isOn: $model.menuBarShowVendorIcons)
                }
            } header: {
                Text("Look")
            } footer: {
                Text("The fill shows how much is used, in one neutral colour. A mark after it shows the status: a diamond to watch, a triangle when likely to run out, a stop sign when reached, a clock for a last reading. Marks stay with the percentage off.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var notifications: some View {
        pane {
            if model.notificationsDenied {
                Section {
                    Text("Notifications for QuotaVadis are off in System Settings, so none of the alerts below can appear.")
                    Button("Open System Settings") { model.openNotificationSettings() }
                }
            }
            Section("Notifications") {
                Picker("Notify when a limit reaches", selection: $model.warnAtPercent) {
                    Text("Never (no threshold alerts)").tag(101)
                    Text("70% used").tag(70)
                    Text("80% used").tag(80)
                    Text("90% used").tag(90)
                }
                Toggle("Notify when a window resets", isOn: $model.notifyOnReset)
                Text("One alert per limit and cycle when it crosses the threshold, with a “Snooze 1 hour” action that mutes that limit. A reset alert follows only once the provider reports a new cycle after the threshold, or 100% with Never, was reached.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Predictions") {
                Toggle("Warn when a limit is likely full within 2 hours", isOn: $model.notifyForecast)
                Text("Off unless you turn it on. Sent once per cycle, only after the estimate has been confirmed on current readings; a limit already at its cap is reported as reached instead. If your iPhone notifies as well, you can get both.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Extra usage") {
                Toggle("Alert when paid extra usage grows", isOn: $model.notifyExtraUsage)
                Text("Only paid spend counts, never included plan dollars. Two cases: extra usage grows while your limits are not exhausted, and extra usage starts after a window hit 100%. At most once per hour per account.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Button("Send test notifications") { model.sendTestNotifications() }
                Text("Delivers one sample of each kind so you can see the wording, the sound and the Snooze action. If nothing appears, allow QuotaVadis in System Settings ▸ Notifications.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .task { await model.checkNotificationPermission() }
    }

    private var syncAndWidgets: some View {
        pane {
            Section("iCloud") {
                Toggle("Sync to iCloud", isOn: $model.syncEnabled)
                HStack {
                    Button(model.syncEnabled ? "Sync now" : "Retry removal") { Task { await model.publishToCloud() } }
                        .disabled(model.isSyncing)
                    if model.isSyncing { ProgressView().controlSize(.small) }
                    Spacer()
                    if let attempt = model.lastSyncAttempt {
                        Text("Last attempt \(attempt.relativeLabel)").font(.caption).foregroundStyle(.tertiary)
                    }
                }
                // Settable with sync off too, so evidence can be kept on this Mac before the first publish.
                Toggle("Share estimates with other devices", isOn: $model.shareRateEvidence)
                Text(SyncPrivacy.summary(includingRateEvidence: model.shareRateEvidence))
                    .font(.caption).foregroundStyle(.secondary)
                if !model.shareRateEvidence {
                    Text("Rate evidence stays on this Mac. Your iPhone shows measured values with its own local estimate, without predictive warnings.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(syncDescription).font(.caption).foregroundStyle(model.lastSyncError == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
            }
            // Widgets read an App Group file the app writes after every refresh. When that write fails the
            // widgets simply stay empty, and until now nothing on the Mac said so — only the iOS app did.
            Section("Widgets") {
                if let error = model.widgetHandoffError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                } else if let written = model.widgetHandoffWrittenAt {
                    Text("Desktop widgets updated \(written.relativeLabel).")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Nothing written for the widgets yet. Refresh once and come back.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                // Fixed tool widgets: the account for a tool with several (§3.5).
                WidgetAccountPickers(snapshots: model.visibleInstances.compactMap { model.states[$0.id]?.snapshot }) {
                    WidgetCenter.shared.reloadAllTimelines()
                }
                // After a Sparkle update the old extension process can linger and chronod drops what it draws.
                if let stale = model.staleWidgetExtensionVersion {
                    Label("The widget is still running build \(stale) from before the update.", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                // Multiple registered copies of the app break chronod's extension lookup.
                if !model.unregisteredWidgetCopies.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Unregistered duplicate app copies that were breaking widgets:", systemImage: "doc.on.doc")
                            .font(.caption).foregroundStyle(.orange)
                        ForEach(model.unregisteredWidgetCopies, id: \.self) { path in
                            Text(path).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Text("Delete these copies to prevent the issue from recurring.")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                HStack {
                    Button("Refresh widgets now") { model.refreshWidgetsNow() }
                    if model.staleWidgetExtensionVersion != nil {
                        Button("Restart widget") { model.restartWidgetExtension() }
                    }
                    Spacer()
                }
            }
            .onAppear { model.checkWidgetExtension() }
        }
    }

    private var updates: some View {
        pane {
            Section("Updates") {
                Toggle("Check for updates automatically", isOn: $updater.automaticChecks)
                Picker("Update channel", selection: $updater.channel) {
                    Text("Stable").tag(Updater.Channel.stable)
                    Text("Development").tag(Updater.Channel.development)
                }
                .pickerStyle(.segmented)
                Text(updater.channel == .stable
                     ? "Production releases."
                     : "Experimental builds, may be less polished. Switching doesn't change the installed app until an update is downloaded.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Check for Updates…") { updater.check() }.disabled(!updater.canCheck)
                    Spacer()
                    if let date = updater.lastCheck {
                        Text("Last checked \(date.relativeLabel)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var cost: some View {
        pane {
            Section("Cost estimates") {
                Toggle("Price Codex Fast mode at 2x", isOn: $model.fastModeAt2x)
                Text("Costs are estimates at API list prices from local logs (Cursor: from its dashboard). Subscriptions are not billed per token.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// A grouped, scrolling settings pane.
    private func pane<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        Form { content() }
            .formStyle(.grouped)
            .scrollContentBackground(.automatic)
    }
}

/// Live preview of the menu bar item with the current style, drawn from the same model values.
private struct MenuBarPreview: View {
    let model: AppModel

    var body: some View {
        HStack {
            Spacer()
            MenuBarLabel(model: model)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(.bar, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.separator))
            Spacer()
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Menu bar preview")
    }
}

/// The same look for the states a reading can be in: none, fresh, likely and a last reading (§3.3).
private struct MenuBarExamples: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 14) {
            example("No reading", MenuBarSlot(percent: nil, mark: .plain))
            example("Fresh", MenuBarSlot(percent: 42, mark: .plain))
            example("Likely", MenuBarSlot(percent: 88, mark: .likely))
            example("Last reading", MenuBarSlot(percent: 64, mark: .lastRead))
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 4)
    }

    private func example(_ title: String, _ slot: MenuBarSlot) -> some View {
        VStack(spacing: 4) {
            MenuBarLabelContent(model: model, slots: [slot])
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(.bar, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title) example")
    }
}

struct ProviderToggleRow: View {
    @Bindable var model: AppModel
    let provider: ProviderID

    private var isOn: Binding<Bool> {
        Binding(get: { model.enabledProviders.contains(provider) },
                set: { on in if on { model.enabledProviders.insert(provider) } else { model.enabledProviders.remove(provider) } })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(isOn: isOn) {
                HStack(spacing: 8) {
                    ProviderMark(provider: provider, size: 20)
                    Text(provider.displayName)
                }
            }
            if let status = model.credentialStatuses[provider] {
                if provider == .claude, status.problem != nil, model.claudeConnection == .notConnected, model.claudeSource == .automatic {
                    // Without an own login the probe reports on Claude Code's item. Telling people to "choose
                    // Always Allow" here would undo the point of the Connect card above it.
                    Text("No QuotaVadis login yet — use Connect above. Claude Code’s login: \(status.problem ?? "")")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                } else {
                    Text(status.summary).font(.caption)
                        .foregroundStyle(status.problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
                        .lineLimit(2).truncationMode(.middle)
                }
            }
        }
    }
}

/// Guides the user through adding another organization's Claude Code login and picks its Keychain item.
struct ClaudeKeychainPicker: View {
    @Bindable var model: AppModel
    @Binding var isPresented: Bool
    @State private var profileName = "work"
    @State private var copied = false
    @State private var refreshTick = 0

    private var command: String { "CLAUDE_CONFIG_DIR=~/.claude-\(profileName.isEmpty ? "work" : profileName) claude login" }

    private var entries: [ClaudeCredentials.KeychainEntry] {
        _ = refreshTick
        return ClaudeCredentials.keychainEntries().filter { $0.service != ClaudeCredentials.keychainService && !model.extraClaudeServices.contains($0.service) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add another Claude organization").font(.headline)

            step(1, "Claude Code keeps one login per profile. Create a profile for the other organization and log in:")
            HStack(spacing: 6) {
                Text("Profile name").font(.caption).foregroundStyle(.secondary)
                TextField("work", text: $profileName).textFieldStyle(.roundedBorder).frame(width: 120)
            }
            HStack {
                Text(command).font(.caption.monospaced()).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button(copied ? "Copied" : "Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                    copied = true
                }
                .controlSize(.small)
            }
            .padding(8)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            Text("Run it in Terminal and pick the organization when asked. It does not touch your normal `claude` login.")
                .font(.caption).foregroundStyle(.secondary)

            step(2, "Pick the login it created. The newest item is the one you just made; the others are older profiles.")
            HStack {
                Spacer()
                Button { refreshTick += 1 } label: { Label("Refresh list", systemImage: "arrow.clockwise") }.controlSize(.small)
            }
            if entries.isEmpty {
                Text("No extra Claude Code logins in the Keychain yet.").font(.caption).foregroundStyle(.secondary).padding(.vertical, 4)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(entries) { entry in
                            Button {
                                model.extraClaudeServices.append(entry.service)
                                isPresented = false
                            } label: {
                                HStack {
                                    Text(entry.suffix).font(.body.monospaced())
                                    Spacer()
                                    Text(entry.modified.map { $0.relativeLabel } ?? "")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 4).padding(.horizontal, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .background(entry == entries.first ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                }
                .frame(maxHeight: 160)
            }

            step(3, "macOS asks once for Keychain access to that item. Choose Always Allow, otherwise it asks on every refresh.")
        }
        .padding(16)
        .frame(width: 420)
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(n)").font(.caption.weight(.bold)).frame(width: 18, height: 18)
                .background(Color.accentColor.opacity(0.15), in: Circle())
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The pasted claude.ai session key. Edits a draft; only Save or Return hands it to the model, so a half-typed key never
/// reaches the Keychain or Claude. Closing the window drops the draft.
private struct ClaudeSessionKeyField: View {
    let model: AppModel
    @State private var draft = ""
    @State private var problem: String?

    private var isChanged: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines) != model.manualClaudeSessionKey }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                SecureField("Paste a claude.ai sessionKey (optional)", text: $draft)
                    .onSubmit(save)
                Button("Save", action: save).disabled(!isChanged)
            }
            if let problem {
                Text(problem).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { draft = model.manualClaudeSessionKey; problem = nil }
        .onChange(of: draft) { problem = nil }
    }

    private func save() {
        guard isChanged else { return }
        do {
            try model.saveClaudeSessionKey(draft)
            draft = model.manualClaudeSessionKey
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }
}
