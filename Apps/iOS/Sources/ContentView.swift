import SwiftUI
import QuotaCore
import QuotaUI
import UIKit
import WidgetKit

struct ContentView: View {
    @Bindable var store: DeviceStore
    @AppStorage("riskSummaryPlacement") private var riskPlacement: RiskSummaryPlacement = .bottom
    @AppStorage(AppTheme.storageKey) private var appTheme: AppTheme = .auto
    @Environment(\.scenePhase) private var scenePhase
    /// One clock for the badge, the cards and the summary, so they never disagree as measurements age. Plain state
    /// ticked by a task, not a TimelineView: one wrapped around the TabView (navigation stacks, badge) re-rendered
    /// without end on launch and the watchdog killed the app (0x8BADF00D, 0.6.0).
    @State private var now = Date.now
    @State private var tab = Tab.limits
    /// A widget's link, waiting for the Limits tab to act on it.
    @State private var widgetLink: URL?

    enum Tab: Hashable { case limits, settings }

    var body: some View {
        TabView(selection: $tab) {
            OverviewView(store: store, now: now, widgetLink: $widgetLink)
                .tabItem { Label("Limits", systemImage: "flame") }
                .tag(Tab.limits)
                // Reached plus likely, from the same frame as the cards; Hidden = no summary and no badge, as on the Mac.
                .badge(store.display(now: now)?.badge(placement: riskPlacement) ?? 0)
            IOSSettingsView(store: store)
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(Tab.settings)
        }
        // A widget tap from any tab lands on Limits, where the route is followed.
        .onOpenURL { url in
            guard url.scheme == WidgetRoute.scheme else { return }
            tab = .limits
            widgetLink = url
        }
        // Ticks on each whole minute while the scene is active; restarts, and so catches up, on return to the foreground.
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                now = .now
                try? await Task.sleep(for: .seconds(Date.now.secondsToNextMinute))
            }
        }
        // The tab bar too stays off the Duo's side status column. The fold is left to each tab's own content, so the
        // two panes are not squeezed onto one half.
        .avoidsReservedRegions(includingFold: false)
        // Auto follows the Mac being shown, the same payload the widgets resolve it from.
        .environment(\.appTheme, appTheme.resolved(for: store.selectedDevice?.snapshots ?? []))
        // Fires only when the answer changes, not on every refresh; nil (nothing read yet) keeps the icon.
        .onChange(of: appTheme.wantsGoodLimitsIcon(for: store.selectedDevice?.snapshots ?? []), initial: true) { _, wanted in
            AppIconSwitcher.apply(goodLimits: wanted)
        }
    }
}

/// The Limits tab (§3.4): the publishing Mac first, then one card per provider as on the Mac (the main bar, two-up
/// cards with pace, reset and estimate, "+N more"), then Most at risk. Every card, the summary and the badge come from
/// one frame at the tab bar's minute.
struct OverviewView: View {
    @Bindable var store: DeviceStore
    /// The tab bar's clock, shared with the Limits badge.
    let now: Date
    /// A widget's link from the tab bar; consumed here.
    @Binding var widgetLink: URL?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("riskSummaryPlacement") private var riskPlacement: RiskSummaryPlacement = .bottom
    @Environment(\.appTheme) private var theme
    /// Provider instance IDs. One column: the pushed detail. Two panes: the last one is the selection. Shared, so a
    /// fold or unfold keeps the provider: a provider picked on the inner display opens pushed on the outer one.
    @State private var path: [String] = []
    /// The limit whose estimate explanation is open (a sheet on iPhone); a summary jump sets it too.
    @State private var detail: LimitID?
    /// "Selection unavailable" after a widget tap whose limit this Mac's reading no longer has (§3.5).
    @State private var routeNotice: String?
    /// A widget's limit, for its account's detail to open once shown.
    @State private var focus: LimitID?

    /// Regular in both axes (iPad, iPhone Duo's inner display) and something to show beside the list. Every other
    /// iPhone has a compact axis, so it keeps the single column.
    private var isTwoPane: Bool {
        horizontalSizeClass == .regular && verticalSizeClass == .regular && store.selectedDevice?.snapshots.isEmpty == false
    }

    /// The tapped provider, or the first one so the detail pane is never empty.
    private var selectedID: String? {
        guard let snapshots = store.selectedDevice?.snapshots else { return nil }
        return (snapshots.first { $0.instanceID == path.last } ?? snapshots.first)?.instanceID
    }

    var body: some View {
        Group {
            if isTwoPane, let id = selectedID {
                SplitPanes {
                    NavigationStack { overview }
                } secondary: {
                    NavigationStack { detail(id).id(id) }
                }
            } else {
                NavigationStack(path: $path) {
                    overview.navigationDestination(for: String.self) { detail($0) }
                }
                .avoidsReservedRegions()
            }
        }
        // A provider that is gone (refresh) leaves the path, so the panes and a later fold agree on what is selected:
        // back to the default first provider, or the list. Nothing else moves the navigation.
        .onChange(of: store.selectedDevice?.snapshots.map(\.instanceID) ?? []) { _, ids in
            path.removeAll { !ids.contains($0) }
        }
        // Another Mac: its providers are other accounts even under the same names. Back to its list, explanation closed.
        .onChange(of: store.selectedDevice?.deviceID) { _, _ in
            path = []
            detail = nil
            followWidgetLink()
        }
        // `initial`: a link that launched the app is set before this view first appears.
        .onChange(of: widgetLink, initial: true) { _, _ in followWidgetLink() }
        // iCloud confirmed there is no Mac any more: a waiting link is answered instead of waiting for one.
        .onChange(of: store.read.outcome) { _, _ in followWidgetLink() }
        .task(id: routeNotice) {
            guard routeNotice != nil else { return }
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { routeNotice = nil }
        }
    }

    /// A widget tap: the account's detail for its limit, the list for the overview, and the list with "Selection
    /// unavailable" when the limit is not in the Mac's reading any more (another Mac, a removed account, no Mac left).
    /// Before any Mac's reading has loaded the link waits for it, unless iCloud confirmed there is none.
    private func followWidgetLink() {
        guard let url = widgetLink else { return }
        let device = store.selectedDevice
        guard device != nil || store.read.outcome == .confirmedEmpty else { return }
        widgetLink = nil
        let limits = device.map { store.frame(of: $0, now: .now).limits.map(\.id) } ?? []
        switch WidgetRoute.resolve(url, among: limits) {
        case .limit(let id)?:
            routeNotice = nil
            detail = nil
            path = [id.instanceID]
            focus = id
        case .overview?:
            routeNotice = nil
            path = []
        case .unavailable?:
            routeNotice = WidgetRoute.unavailableNotice
            path = []
        case nil:
            break
        }
    }

    @ViewBuilder private func detail(_ id: String) -> some View {
        if let device = store.selectedDevice, let snapshot = device.snapshots.first(where: { $0.instanceID == id }) {
            let entries = store.frame(of: device, now: now).limits.filter { $0.id.instanceID == id }.map { DisplayFrame.Entry($0, at: now) }
            ProviderDetailView(snapshot: snapshot, status: device.status(for: snapshot),
                               cost: snapshot.instanceID == snapshot.provider.rawValue ? device.cost(for: snapshot.provider) : nil,
                               deviceName: device.deviceName, entries: entries, now: now,
                               pick: store.pickBinding(snapshot, on: device), focus: $focus)
        } else {
            ContentUnavailableView("Not shared by this Mac", systemImage: "questionmark.circle")
        }
    }

    private var overview: some View {
        Group {
            if let device = store.selectedDevice {
                let frame = store.frame(of: device, now: now)
                ScrollViewReader { proxy in
                    ScrollView {
                        // A plain stack: a summary jump scrolls to a limit inside a card, which a lazy stack may not
                        // have built yet.
                        VStack(spacing: 14) {
                            if let routeNotice {
                                Label(routeNotice, systemImage: "exclamationmark.triangle")
                                    .font(.footnote).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            deviceHeader(device)
                            if riskPlacement == .top { riskSummary(frame, device: device, proxy: proxy) }
                            providerCards(device, frame: frame)
                            unreadCards(device)
                            if device.snapshots.isEmpty && (device.providerStatuses ?? []).isEmpty {
                                Text("No tools shared by this Mac. Enable tools in QuotaVadis Settings on your Mac.")
                                    .font(.callout).padding()
                            }
                            if riskPlacement == .bottom { riskSummary(frame, device: device, proxy: proxy) }
                        }
                        .padding(.horizontal)
                        .padding(.top, 4)
                        .padding(.bottom, 24)
                        // A wide window with nothing to show beside the list keeps it readable.
                        .readableWidth(680)
                    }
                }
                .background(theme.backdrop ?? Color(.systemGroupedBackground))
            } else {
                ScrollView {
                    if let routeNotice {
                        Label(routeNotice, systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).readableWidth(480)
                    }
                    EmptyStateView(store: store).readableWidth(480).frame(minHeight: 420)
                }
                    .background(theme.backdrop ?? Color(.systemGroupedBackground))
            }
        }
        .navigationTitle(theme == .goodLimits ? GoodLimitsTheme.name : "Limits")
        .toolbar {
            if theme == .goodLimits {
                ToolbarItem(placement: .topBarLeading) {
                    GoodDataSymbol()
                        .fill(GoodLimitsTheme.accent)
                        .frame(width: 22 * GoodDataSymbol.aspectRatio, height: 22)
                        .accessibilityHidden(true)
                }
            }
            if !store.devices.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { devicePicker }
            }
        }
        // "Check iCloud": reads what the Macs last published; no Mac polls a provider because of it.
        .refreshable { await store.refresh() }
    }

    /// The publishing Mac, when it transferred, and how the last check went (§3.4). A failed check keeps the last
    /// transfer on screen and says so; a Mac chosen earlier that is missing is offered explicitly.
    private func deviceHeader(_ device: DevicePayload) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Label(device.deviceName, systemImage: "desktopcomputer").font(.subheadline.weight(.semibold))
                    Text("Transferred \(device.updatedAt, style: .relative) ago").font(.footnote).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 8)
                if store.isRefreshing {
                    ProgressView().accessibilityLabel("Checking iCloud")
                } else {
                    Button { Task { await store.refresh() } } label: { Text("Check now").touchTarget() }
                        .font(.subheadline)
                        .accessibilityHint("Reads what your Macs last shared through iCloud")
                }
            }
            if let notice = store.selection.missingNotice(selectedName: nil) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(notice).font(.footnote)
                    Text("Notifications and widgets wait until you choose.").font(.footnote).foregroundStyle(.secondary)
                    Button { store.selectedDeviceID = device.deviceID } label: { Text("Use \(device.deviceName)").touchTarget() }
                        .font(.footnote.weight(.semibold))
                }
            }
            if let failure = store.read.failure {
                Label("Could not check iCloud. Showing the last transfer. \(failure)", systemImage: "exclamationmark.icloud")
                    .font(.footnote).foregroundStyle(.secondary)
            } else if let note = store.note {
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// One card per provider, as on the Mac. The header's chevron and "All limits & spend" open the detail; nothing
    /// card-wide is a link, so the Main menu, "+N more" and the limits stay separate buttons (§3.4).
    private func providerCards(_ device: DevicePayload, frame: AssessmentFrame) -> some View {
        // Every provider shows its own measurement age: the header above gives only the transfer time.
        ForEach(device.snapshots) { snapshot in
            let limits = frame.limits.filter { $0.id.instanceID == snapshot.instanceID }
            let key = Self.expansionKey(device, snapshot)
            let selected = isTwoPane && snapshot.instanceID == selectedID
            ProviderCard(snapshot: snapshot, status: device.status(for: snapshot),
                         entries: limits.map { DisplayFrame.Entry($0, at: now) },
                         pick: store.pickBinding(snapshot, on: device), detail: $detail,
                         isExpanded: store.expanded.contains(key), now: now, isSelected: selected,
                         showDetails: { _ in path = [snapshot.instanceID] }) {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                    if store.expanded.contains(key) { store.expanded.remove(key) } else { store.expanded.insert(key) }
                }
            }
            // Long press: the main bar pick, as in the Mac card's right-click menu.
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 22, style: .continuous))
            .contextMenu {
                Button("All limits & spend") { path = [snapshot.instanceID] }
                if limits.count > 1 {
                    Picker("Show as main bar", selection: store.reportedPickBinding(snapshot, on: device, entries: limits)) {
                        Text("Automatic").tag(String?.none)
                        ForEach(limits) { limit in
                            Text(limit.title.components(separatedBy: " · ").last ?? limit.title).tag(Optional(limit.sourceKey))
                        }
                    }
                }
            }
        }
    }

    static func expansionKey(_ device: DevicePayload, _ snapshot: UsageSnapshot) -> String {
        "\(device.deviceID)|\(snapshot.instanceID)"
    }

    /// Tools the Mac tracks but could not read. Tools not installed on the Mac are not the phone's problem.
    private func unreadCards(_ device: DevicePayload) -> some View {
        ForEach((device.providerStatuses ?? []).filter { status in
            !device.snapshots.contains { $0.instanceID == status.instanceID } && status.freshness(now: now) != .unavailable
        }) { status in
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    ProviderMark(provider: status.provider, size: 28)
                    Text(status.provider.displayName).font(.headline)
                    Spacer()
                }
                MeasurementStatusView(status: status)
                Text("No reading yet. " + (status.errorCode?.nextStep ?? "Open the tool on your Mac, sign in, then refresh."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .themedCard(status.provider.accent, cornerRadius: 18, tinted: false)
            .accessibilityElement(children: .combine)
        }
    }

    /// Bottom by default, top or hidden from Settings (§3.2). Hidden = no summary and no badge; inline warnings stay.
    @ViewBuilder private func riskSummary(_ frame: AssessmentFrame, device: DevicePayload, proxy: ScrollViewProxy) -> some View {
        RiskSummaryPanel(frame: frame.display(at: now), placement: riskPlacement) { id in
            jump(to: id, device: device, frame: frame, proxy: proxy)
        }
        .background(theme == .goodLimits ? GoodLimitsTheme.card : Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// A summary jump (§3.1): reveal the limit if it waits behind "+N more", scroll it into view and open its
    /// explanation, which also moves VoiceOver to it. Nothing is reordered.
    private func jump(to id: LimitID, device: DevicePayload, frame: AssessmentFrame, proxy: ScrollViewProxy) {
        if let snapshot = device.snapshots.first(where: { $0.instanceID == id.instanceID }) {
            let key = Self.expansionKey(device, snapshot)
            let entries = frame.limits.filter { $0.id.instanceID == id.instanceID }.map { DisplayFrame.Entry($0, at: now) }
            let layout = LimitSelection.layout(snapshot, entries: entries, pick: store.pick(snapshot, on: device),
                                               expanded: store.expanded.contains(key))
            if layout.main?.id != id, !layout.cards.contains(where: { $0.id == id }) { store.expanded.insert(key) }
        }
        // After the expansion has laid out, so the target exists to scroll to.
        Task { @MainActor in
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) }
            detail = id
        }
    }

    private var devicePicker: some View {
        Menu {
            Picker("Mac", selection: store.devicePickBinding) { DeviceOptions(store: store) }
        } label: {
            Label(store.selectedDevice?.deviceName ?? "Mac", systemImage: "desktopcomputer")
        }
        .accessibilityLabel("Mac, \(store.selectedDevice?.deviceName ?? "none")")
    }
}

/// The Macs a device picker offers. While no Mac is confirmed (the chosen one is missing) a "Choose a Mac…" row is
/// the selection, so the picker never writes a Mac the user did not pick (§3.4).
struct DeviceOptions: View {
    let store: DeviceStore

    var body: some View {
        if store.selection.pickedID == nil { Text("Choose a Mac…").tag(String?.none) }
        ForEach(store.devices) { d in Text(d.deviceName).tag(Optional(d.deviceID)) }
    }
}

struct EmptyStateView: View {
    let store: DeviceStore

    var body: some View {
        switch store.status {
        case .noAccount:
            unavailable("Sign in to iCloud", systemImage: "icloud.slash",
                        "QuotaVadis syncs through your iCloud account. Sign in in Settings, then retry.")
        case .restricted:
            unavailable("iCloud is restricted", systemImage: "icloud.slash", nil)
        case .unavailable(let why):
            unavailable("iCloud unavailable", systemImage: "icloud.slash", why)
        case .unknown, .available:
            // A failed read is never "no Mac": only a read that confirmed there is no record says so.
            if let failure = store.read.failure {
                unavailable("iCloud read failed", systemImage: "exclamationmark.icloud", failure)
            } else if store.isRefreshing || store.read.outcome == .notYet {
                ProgressView("Looking for your Mac…")
            } else {
                ContentUnavailableView {
                    Label("No Mac publishing yet", systemImage: "desktopcomputer.trianglebadge.exclamationmark")
                } description: {
                    Text("Install QuotaVadis on a Mac signed in to the same iCloud account and keep “Sync to iCloud” on. Then retry here.")
                } actions: {
                    retry
                    Link("Get the Mac app", destination: URL(string: "https://zmrhal.cz/quotavadis/")!)
                }
            }
        }
    }

    /// The iCloud state with a way to check again (§3.4); pull to refresh does the same.
    private func unavailable(_ title: String, systemImage: String, _ description: String?) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: systemImage)
        } description: {
            if let description { Text(description) }
        } actions: {
            retry
        }
    }

    private var retry: some View {
        Button("Retry") { Task { await store.refresh() } }
            .buttonStyle(.borderedProminent)
            .disabled(store.isRefreshing)
    }
}

struct IOSSettingsView: View {
    @Bindable var store: DeviceStore
    @AppStorage("riskSummaryPlacement") private var riskPlacement: RiskSummaryPlacement = .bottom
    @AppStorage(AppTheme.storageKey) private var appTheme: AppTheme = .auto
    @Environment(\.appTheme) private var resolvedTheme

    private var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
        return "\(short) (\(build))"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if store.devices.isEmpty {
                        // Only a confirmed empty read says no Mac; before it, or after a failure, nothing is known yet.
                        Text(store.read.outcome == .confirmedEmpty ? "No Mac found yet." : "No Mac read yet.").foregroundStyle(.secondary)
                    } else {
                        Picker("Show", selection: store.devicePickBinding) { DeviceOptions(store: store) }
                    }
                    LabeledContent("Last sync", value: store.lastRefresh.map { $0.formatted(.relative(presentation: .named)) } ?? "never")
                    if let device = store.selectedDevice {
                        LabeledContent("Mac published", value: device.updatedAt.formatted(.relative(presentation: .named)))
                    }
                    if let error = store.lastError { Text(error).font(.footnote).foregroundStyle(.orange) }
                    Button("Refresh now") { Task { await store.refresh() } }.disabled(store.isRefreshing)
                } header: { Text("Mac") } footer: {
                    Text("Numbers come from QuotaVadis on your Mac through your iCloud private database. This phone reads them; it never talks to the providers.")
                }

                Section {
                    Picker("Most at risk", selection: $riskPlacement) {
                        Text("Below the providers").tag(RiskSummaryPlacement.bottom)
                        Text("Above the providers").tag(RiskSummaryPlacement.top)
                        Text("Hidden").tag(RiskSummaryPlacement.hidden)
                    }
                    if let device = store.selectedDevice {
                        let limits = store.frame(of: device, now: .now).limits
                        ForEach(device.snapshots) { snapshot in
                            let own = limits.filter { $0.id.instanceID == snapshot.instanceID }
                            if own.count > 1 {
                                Picker("Main bar · \(snapshot.displayTitle)",
                                       selection: store.reportedPickBinding(snapshot, on: device, entries: own)) {
                                    Text("Automatic").tag(String?.none)
                                    ForEach(own) { limit in
                                        Text(limit.title.components(separatedBy: " · ").last ?? limit.title).tag(Optional(limit.sourceKey))
                                    }
                                }
                            }
                        }
                    }
                } header: { Text("Overview") } footer: {
                    Text("“Most at risk” lists the limits closest to running out and badges the Limits tab with the number reached or likely to run out. The main bar is the limit drawn large on each card; also in the card’s Main menu and long-press menu, kept per Mac on this phone. Estimates come from the Mac when it shares them; otherwise this phone works out a local estimate from the latest reading, which never marks a limit likely to run out.")
                }

                // Fixed tool widgets: the account for a tool with several on the Mac shown (§3.5).
                if let device = store.selectedDevice,
                   ProviderID.allCases.contains(where: { p in device.snapshots.filter { $0.provider == p }.count > 1 }) {
                    Section {
                        WidgetAccountPickers(snapshots: device.snapshots) { WidgetCenter.shared.reloadAllTimelines() }
                    } header: { Text("Widgets") } footer: {
                        Text("The account a tool’s widget shows when the Mac has several. Most urgent picks the one closest to running out and names it.")
                    }
                }
                
                Section {
                    Picker("Theme", selection: $appTheme) {
                        ForEach(AppTheme.allCases, id: \.self) { Text(verbatim: $0.displayName).tag($0) }
                    }
                    if appTheme == .auto {
                        Text(resolvedTheme == .goodLimits ? "Auto: GoodLimits.ai (GoodData account detected)"
                                                          : "Auto: Default (no GoodData account detected)")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if resolvedTheme == .goodLimits {
                        GoodLimitsWordmark(size: 17)
                    }
                } header: { Text("Visual theme") } footer: {
                    Text("Auto uses GoodLimits.ai when an account shared by the selected Mac belongs to GoodData, otherwise the default look; GoodLimits.ai also styles the widgets. Observatory is a space-inspired look for cards. Themes compose with your layout choices.")
                }
                .onChange(of: appTheme) { _, theme in
                    SharedStore.appTheme = theme
                    WidgetCenter.shared.reloadAllTimelines()
                }

                Section {
                    Toggle("Notify me", isOn: $store.notificationsEnabled)
                    Picker("When a window reaches", selection: $store.warnAtPercent) {
                        Text("70%").tag(70); Text("80%").tag(80); Text("90%").tag(90)
                    }
                    .disabled(!store.notificationsEnabled)
                    Toggle("Also when a window resets", isOn: $store.notifyOnReset).disabled(!store.notificationsEnabled)
                    Toggle("Paid extra usage grows", isOn: $store.notifyExtraUsage).disabled(!store.notificationsEnabled)
                    Toggle("Likely full within 2 hours", isOn: $store.notifyForecast).disabled(!store.notificationsEnabled)
                    if store.notificationsDenied, let url = URL(string: UIApplication.openNotificationSettingsURLString) {
                        Link("Notifications are off in Settings. Open Settings", destination: url)
                    }
                    Button("Send test notifications") { store.sendTestNotifications() }
                } header: { Text("Notifications") } footer: {
                    Text("Evaluated on this phone whenever new numbers arrive from the Mac, including in the background. One alert per limit and cycle; a reset follows only once a new cycle is reported. Extra-usage alerts count paid spend only. Predictions are off unless you turn them on and use only estimates your Mac has confirmed. If the Mac notifies as well, you can get both.")
                }
                .task { await store.checkNotificationPermission() }

                Section("About") {
                    LabeledContent("Version", value: version)
                    Link(destination: URL(string: "https://zmrhal.cz/quotavadis/")!) { Label("QuotaVadis for Mac", systemImage: "arrow.down.circle") }
                    Link(destination: URL(string: "https://zmrhal.cz")!) { Label("Made by Václav Zmrhal", systemImage: "person") }
                }
            }
            // Readable on iPad and other wide windows instead of running edge to edge.
            .readableWidth(680)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Settings")
        }
        .avoidsReservedRegions()
    }
}
