import SwiftUI
import QuotaCore

@main
struct QuotaVadisApp: App {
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

        // Keyed by instance id: one window per provider account, reopened in place rather than duplicated.
        WindowGroup("Usage details", id: "dashboard", for: String.self) { $instanceID in
            if let instanceID {
                ProviderDashboardView(model: model, instanceID: instanceID)
            }
        }
        .defaultSize(width: 640, height: 720)

        Settings {
            SettingsView(model: model, updater: updater)
        }
        .windowResizability(.contentMinSize)

        Window("About QuotaVadis", id: "about") {
            AboutView(updater: updater, model: model)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
    }
}

/// Menu bar item: either a flame glyph (monochrome, or the colour app icon) plus the chosen percentage,
/// or 1–4 CodexBar/Headroom-style filled bars. Every slot is resolved from the panel's frame (§3.3).
struct MenuBarLabel: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    /// Per launch: the label is the one view that exists from startup, so it presents the welcome window once.
    @State private var presentedWelcome = false

    var body: some View {
        // Re-resolved every minute like the panel, so a reset, a reading going stale or an estimate expiring between
        // two refreshes reaches the number, its mark and VoiceOver.
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let readings = model.menuBarReadings(now: context.date)
            let text = model.menuBarAccessibilityLabel(readings, now: context.date)
            MenuBarLabelContent(model: model, slots: readings.map { model.menuBarSlot($0) })
                .accessibilityLabel(text)
                .help(text)
        }
            .task {
                guard !model.hasOnboarded, !presentedWelcome else { return }
                presentedWelcome = true
                bringToFront { openWindow(id: "welcome") }
            }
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

    /// "31%", "97% ▲", "–" without a current reading. With numbers off the mark stays.
    static func iconText(_ slot: MenuBarSlot?, showsPercent: Bool) -> Text? {
        let symbol: String? = switch slot?.mark ?? .plain {
        case .plain: nil
        case .watch: "diamond.fill"
        case .likely: "exclamationmark.triangle.fill"
        case .reached: "xmark.octagon.fill"
        case .lastRead: "clock"
        }
        let number = showsPercent ? (slot?.percent.map { "\(LimitPresentation.wholePercent($0))%" } ?? "–") : nil
        switch (number, symbol) {
        case let (number?, symbol?): return Text("\(number) \(Image(systemName: symbol))")
        case let (number?, nil): return Text(verbatim: number)
        case let (nil, symbol?): return Text(Image(systemName: symbol))
        case (nil, nil): return nil
        }
    }
}
