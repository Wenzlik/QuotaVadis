import AppKit
import SwiftUI
import QuotaCore

@main
struct QuotaVadisApp: App {
    @NSApplicationDelegateAdaptor(WidgetLinkDelegate.self) private var links
    @State private var model = AppModel()
    @State private var updater = Updater()

    init() { _ = WindowActivationController.shared }

    var body: some Scene {
        MenuBarExtra {
            MenuPanel(model: model)
        } label: {
            MenuBarLabel(model: model)
        }
        .menuBarExtraStyle(.window)

        Window("Welcome to QuotaVadis", id: "welcome") {
            WelcomeView(model: model)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        // No scene takes a widget's link: it goes to `WidgetLinkDelegate`, not to a Welcome, About or Settings window.
        .handlesExternalEvents(matching: [])

        // Keyed by instance id: one window per provider account, reopened in place rather than duplicated.
        WindowGroup("Usage details", id: "dashboard", for: String.self) { $instanceID in
            if let instanceID {
                ProviderDashboardView(model: model, instanceID: instanceID)
            }
        }
        .defaultSize(width: 640, height: 720)
        // A widget's link goes to `WidgetLinkDelegate`, never to a new empty dashboard window.
        .handlesExternalEvents(matching: [])

        Settings {
            SettingsView(model: model, updater: updater)
        }
        .windowResizability(.contentMinSize)
        .handlesExternalEvents(matching: [])

        Window("About QuotaVadis", id: "about") {
            AboutView(updater: updater, model: model)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .handlesExternalEvents(matching: [])
    }
}

/// Menu bar item: either a flame glyph (monochrome, or the colour app icon) plus the chosen percentage,
/// or 1–4 CodexBar/Headroom-style filled bars. Every slot is resolved from the panel's frame (§3.3).
struct MenuBarLabel: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    /// Per launch: the label is the one view that exists from startup, so it presents the welcome window once.
    @State private var presentedWelcome = false
    /// Re-resolved every minute like the panel, so a reset, a reading going stale or an estimate expiring between two
    /// refreshes reaches the number, its mark and VoiceOver. Not a TimelineView: MenuBarExtra re-evaluates the label on
    /// every button update, a `.periodic(from: .now, …)` schedule is then new each time, resets and invalidates the label
    /// again, and the app hangs at launch with the main thread at 100 % (0.7.0-dev). See `MenuBarLabelClockGuardTests`.
    @State private var minute = Date()

    var body: some View {
        // Never behind the newest reading: one newer than `now` is "from the future" to the assessment, which then holds
        // its prediction back, so a refresh mid-minute would drop the mark until the next tick. A refresh streams each
        // provider's reading into `states` before `lastRefresh` moves at its end, so the floor is the newest `fetchedAt`
        // too. All inputs are state, not the evaluation time, so the label stays a pure function of what it observes.
        let newest = model.states.values.compactMap { $0.snapshot?.fetchedAt }.max()
        let now = max(minute, model.lastRefresh ?? minute, newest ?? minute)
        let readings = model.menuBarReadings(now: now)
        let text = model.menuBarAccessibilityLabel(readings, now: now)
        MenuBarLabelContent(model: model, slots: readings.map { model.menuBarSlot($0) })
            .accessibilityLabel(text)
            .help(text)
            .task { await tickEveryMinute() }
            .task {
                guard !model.hasOnboarded, !presentedWelcome else { return }
                presentedWelcome = true
                bringToFront { openWindow(id: "welcome") }
            }
            // The label lives as long as the app: the one view that can always take a widget's link. `initial`: a link
            // that launched the app arrived before the label existed.
            .onChange(of: WidgetLinks.shared.pending, initial: true) { _, _ in followPending() }
            // A link that came before the first reading waits for it rather than saying "Selection unavailable".
            .onChange(of: model.lastRefresh) { _, _ in followPending() }
    }

    /// Sleeps to the next whole minute and moves `minute`; ends when the label goes away (sleep throws on cancellation).
    private func tickEveryMinute() async {
        while true {
            let toNextMinute = 60 - Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 60)
            do { try await Task.sleep(for: .seconds(toNextMinute)) } catch { return }
            minute = Date()
        }
    }

    /// A widget tap (§3.5): its limit in the dashboard, scrolled to and opened; the panel for the overview; and when the
    /// limit is no longer in this Mac's reading, the panel with "Selection unavailable".
    private func followPending() {
        guard let url = WidgetLinks.shared.pending else { return }
        let limits = model.assessmentFrame().limits.map(\.id)
        let target = WidgetRoute.resolve(url, among: limits)
        if target == .unavailable, limits.isEmpty, model.lastRefresh == nil { return }
        WidgetLinks.shared.pending = nil
        switch target {
        case .limit(let id)?:
            model.dashboardFocus[id.instanceID] = id.sourceID
            bringToFront { openWindow(id: "dashboard", value: id.instanceID) }
        case .overview?:
            model.panelNotice = nil
            WidgetLinks.openPanel()
        case .unavailable?:
            model.panelNotice = WidgetRoute.unavailableNotice
            WidgetLinks.openPanel()
        case nil:
            break
        }
    }
}

/// Links from the widgets arrive here (an `NSApplicationDelegate`, so SwiftUI does not open a window for them) and wait
/// for the menu bar label to act on them.
@MainActor @Observable final class WidgetLinks {
    static let shared = WidgetLinks()
    var pending: URL?

    /// Opens the menu bar panel as a click on the status item does; MenuBarExtra has no API for it.
    static func openPanel() {
        for window in NSApp.windows where window.className.contains("NSStatusBarWindow") {
            if let button = window.contentView?.subviews.lazy.compactMap({ $0 as? NSStatusBarButton }).first
                ?? (window.contentView as? NSStatusBarButton) {
                button.performClick(nil)
                return
            }
        }
    }
}

@MainActor final class WidgetLinkDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.last(where: { $0.scheme == WidgetRoute.scheme }) { WidgetLinks.shared.pending = url }
    }
}

/// What the status item draws for `slots` in the current look. The Settings preview and its examples draw this same
/// view, so what Settings shows is what the menu bar renders.
struct MenuBarLabelContent: View {
    let model: AppModel
    let slots: [MenuBarSlot]

    var body: some View {
        // MenuBarExtra labels reliably render only one Image plus one Text; a second sibling Image (e.g. a
        // 2nd bar) silently doesn't show up. So the bars, all their percent numbers and the status marks are
        // baked into one composed image (MenuBarBarImage) instead of separate SwiftUI views per bar.
        HStack(spacing: 3) {
            if model.menuBarDisplayStyle == .bars {
                Image(nsImage: MenuBarBarImage.render(
                    slots: slots,
                    placement: model.showPercentInMenuBar ? model.menuBarPercentPlacement : nil,
                    style: model.menuBarStyle,
                    showsIcons: model.menuBarShowVendorIcons))
            } else {
                Image(model.useAppIconInMenuBar ? "MenuBarColor" : "MenuBarMono")
                if let text = Self.iconText(slots.first, showsPercent: model.showPercentInMenuBar) {
                    text.monospacedDigit()
                }
            }
        }
    }

    /// "31%", "97% ▲", "–" without a current reading. With numbers off the mark stays, and so does the dash: an icon
    /// alone would read as a quiet 0% (§3.3).
    static func iconText(_ slot: MenuBarSlot?, showsPercent: Bool) -> Text? {
        let symbol: String? = switch slot?.mark ?? .plain {
        case .plain: nil
        case .watch: "diamond.fill"
        case .likely: "exclamationmark.triangle.fill"
        case .reached: "xmark.octagon.fill"
        case .lastRead: "clock"
        }
        let number: String? = switch slot?.percent {
        case nil: "–"
        case let percent?: showsPercent ? "\(LimitPresentation.wholePercent(percent))%" : nil
        }
        switch (number, symbol) {
        case let (number?, symbol?): return Text("\(number) \(Image(systemName: symbol))")
        case let (number?, nil): return Text(verbatim: number)
        case let (nil, symbol?): return Text(Image(systemName: symbol))
        case (nil, nil): return nil
        }
    }
}
