// Renders the redesigned popover's provider sections (Docs/redesign-astra-6.3.md §3.1, phase C2) from QuotaUI with
// fixture data, 392 pt wide at scale 2, light and dark, into PNG files in the directory given as the first argument;
// collapsed-light/-dark show the same two cards with Cursor collapsed to one line, plus a collapsed second Claude
// account with a long name and no reset time. standard-*, standard-detail-light and simple-* are the Mac panel as it opens:
// glance cards, one card with its inline detail, and one line per account with a likely limit and a failed account.
// Also the iPhone's Limits tab (§3.4, phase D1), 393 pt wide at scale 3: the iOS app's views are not in the package,
// so it lays out the same QuotaUI sections the app draws, from the Mac's payload through the companion assessment.
// No network, no Keychain: the readings below go through the real history, estimator and risk policy in memory.
//
//     swift run qv-render-preview /tmp/qv-preview
#if os(macOS)
import AppKit
import SwiftUI
import QuotaCore
import QuotaUI

@MainActor
enum Preview {
    static let width: CGFloat = 392

    /// Thirteen readings five minutes apart, the last just now: Session rising 11.7% → 97% (resets in 36 min), Grok Bot
    /// 25% → 31% in the last hour of a 7-day window, everything else flat. Assessed at the last two readings, so the
    /// Session warning is confirmed as it would be on a running Mac.
    static func fixtures(now: Date) -> (snapshots: [UsageSnapshot], frame: AssessmentFrame) {
        let sessionReset = now.addingTimeInterval(36 * 60)
        let weeklyReset = now.addingTimeInterval(4 * 86_400 + 4 * 3_600 + 48 * 60)
        let grokReset = now.addingTimeInterval(4 * 86_400 + 16 * 3_600 + 34 * 60)
        let cycleEnd = now.addingTimeInterval(18 * 86_400)
        func snapshots(at t: Date, progress f: Double) -> [UsageSnapshot] {
            let claude = UsageSnapshot(
                provider: .claude, account: "preview", plan: "Max 5x",
                windows: [
                    UsageWindow(id: "five_hour", kind: .session, title: "Session", usedPercent: 11.7 + (97 - 11.7) * f,
                                resetsAt: sessionReset, windowSeconds: 5 * 3_600),
                    UsageWindow(id: "seven_day", kind: .weekly, title: "Weekly", usedPercent: 20, resetsAt: weeklyReset,
                                windowSeconds: 7 * 86_400),
                    UsageWindow(id: "seven_day_fable", kind: .model, title: "Fable", usedPercent: 0, resetsAt: weeklyReset,
                                windowSeconds: 7 * 86_400),
                ],
                fetchedAt: t, deviceName: "Preview")
            let cursor = UsageSnapshot(
                provider: .cursor, account: "preview", plan: "Team",
                windows: [
                    UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 3, resetsAt: cycleEnd,
                                windowSeconds: 30 * 86_400),
                    UsageWindow(id: "auto", kind: .model, title: "Auto (Cursor models)", usedPercent: 3, resetsAt: cycleEnd,
                                prominent: false, windowSeconds: 30 * 86_400),
                    UsageWindow(id: "grok-bot", kind: .weekly, title: "Grok Bot", usedPercent: 25.0346 + (31 - 25.0346) * f,
                                resetsAt: grokReset, windowSeconds: 7 * 86_400),
                ],
                fetchedAt: t, deviceName: "Preview")
            return [claude, cursor]
        }

        let last = now.addingTimeInterval(-30)
        var history = UsageHistory()
        var states: [LimitID: RiskState] = [:]
        var frame = AssessmentFrame(limits: [], states: [:])
        var latest: [UsageSnapshot] = []
        for i in 0...12 {
            let t = last.addingTimeInterval(Double(i - 12) * 300)
            latest = snapshots(at: t, progress: Double(i) / 12)
            for snapshot in latest { history.recordMeasurement(snapshot, revised: true) }
            guard i >= 11 else { continue }
            let inputs = zip(latest, ["Claude Code", "Cursor"]).map {
                MeasurementInput(snapshot: $0, name: $1, failed: false, staleAt: t.addingTimeInterval(30 * 60))
            }
            frame = AssessmentEngine.ingest(inputs, deviceID: "preview", history: history, previous: states)
            states = frame.states
        }
        return (latest, frame)
    }

    /// The scroll content of the popover: Claude with Session as its automatic main bar, Cursor with Grok Bot picked as
    /// main, Most at risk at the bottom (the default placement). `collapsed` cards are one line (`CollapsedProviderRow`)
    /// and still count in Most at risk.
    static func content(now: Date, dark: Bool, collapsed: Set<ProviderID> = []) -> some View {
        let (snapshots, frame) = fixtures(now: now)
        let picks: [ProviderID: String] = [.cursor: "grok-bot"]
        let card = dark ? Color(red: 0.17, green: 0.17, blue: 0.18) : Color.white
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(snapshots, id: \.instanceID) { snapshot in
                let title = snapshot.provider == .claude ? "Claude Code" : "Cursor"
                let entries = frame.limits.filter { $0.id.instanceID == snapshot.instanceID }.map { DisplayFrame.Entry($0, at: now) }
                Group {
                    if collapsed.contains(snapshot.provider) {
                        CollapsedProviderRow(provider: snapshot.provider, title: title, state: .fresh(snapshot), entries: entries,
                                             pick: picks[snapshot.provider], now: now, expand: {})
                    } else {
                        ProviderSection(provider: snapshot.provider, title: title, state: .fresh(snapshot), entries: entries,
                                        pick: .constant(picks[snapshot.provider]), detail: .constant(nil),
                                        isExpanded: false, now: now, showDetails: { _ in },
                                        collapse: collapsed.isEmpty ? nil : {}, toggle: {})
                    }
                }
                .padding(collapsed.contains(snapshot.provider) ? 9 : 12)
                .background(card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.primary.opacity(0.1)))
            }
            if !collapsed.isEmpty {
                // A second Claude account with a long name and no reset time: the name truncates, never the reading.
                let other = UsageSnapshot(
                    provider: .claude, account: "gooddata-test", plan: "Team",
                    windows: [UsageWindow(id: "five_hour", kind: .session, title: "Session", usedPercent: 42,
                                          resetsAt: nil, windowSeconds: 5 * 3_600)],
                    fetchedAt: now, deviceName: "Preview")
                let otherFrame = AssessmentEngine.ingest(
                    [MeasurementInput(snapshot: other, name: "Claude · GoodData Test", failed: false, staleAt: now.addingTimeInterval(1_800))],
                    deviceID: "preview", history: UsageHistory(), previous: [:])
                let otherEntries = otherFrame.limits.map { DisplayFrame.Entry($0, at: now) }
                CollapsedProviderRow(provider: .claude, title: "Claude · GoodData Test", state: .fresh(other), entries: otherEntries,
                                     pick: nil, now: now, expand: {})
                    .padding(9)
                    .background(card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.primary.opacity(0.1)))
            }
            RiskSummaryPanel(frame: frame.display(at: now), placement: .bottom) { _ in }
        }
        .padding(12)
        .frame(width: width)
        // §3.7 reference surfaces: #F2F2F2 light, #222224 dark.
        .background(dark ? Color(red: 0x22 / 255, green: 0x22 / 255, blue: 0x24 / 255) : Color(white: 0xF2 / 255))
        .environment(\.colorScheme, dark ? .dark : .light)
        .environment(\.appTheme, .standard)
    }

    /// A Codex account with two limit resets left, an organization and an unused credit balance.
    static func codex(now: Date) -> (snapshot: UsageSnapshot, limits: [LimitAssessment]) {
        let snapshot = UsageSnapshot(
            provider: .codex, account: "preview@example.com", organization: "Example Workspace", plan: "Pro",
            windows: [
                UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 54, resetsAt: now.addingTimeInterval(2 * 3_600 + 600),
                            windowSeconds: 5 * 3_600),
                UsageWindow(id: "weekly", kind: .weekly, title: "Weekly", usedPercent: 38, resetsAt: now.addingTimeInterval(3 * 86_400 + 19 * 3_600),
                            windowSeconds: 7 * 86_400),
            ],
            credits: [UsageCredits(id: "balance", title: "Credit balance", used: 0, limit: 120, currency: UsageCredits.creditUnit, role: .balance)],
            resetCreditsAvailable: 2, resetCreditExpiries: [now.addingTimeInterval(5 * 86_400), now.addingTimeInterval(19 * 86_400)],
            fetchedAt: now.addingTimeInterval(-30), deviceName: "Preview")
        let frame = AssessmentEngine.ingest(
            [MeasurementInput(snapshot: snapshot, name: "Codex", failed: false, staleAt: now.addingTimeInterval(1_800))],
            deviceID: "preview", history: UsageHistory(), previous: [:])
        return (snapshot, frame.limits)
    }

    /// The Mac panel through `PanelCard`, as `MenuPanel` draws it. Claude's main bar is Weekly, so its likely Session is a
    /// small card, or an extra line in Simple. The menu bar shows Claude's Weekly (a main bar) and Codex's Weekly (a small
    /// card), so in Standard those two carry the mark. `open`: the account whose inline detail is open (without a cost report).
    static func panel(now: Date, dark: Bool, density: PanelDensity, open: String? = nil) -> some View {
        let (measured, assessed) = fixtures(now: now)
        let codex = Self.codex(now: now)
        let frame = AssessmentFrame(limits: assessed.limits + codex.limits, states: [:])
        let picks: [String: String] = ["claude": "seven_day", "cursor": "grok-bot"]
        var accounts: [(id: String, provider: ProviderID, title: String, state: ProviderState)] =
            zip(measured, ["Claude Code", "Cursor"]).map { ($0.instanceID, $0.provider, $1, .fresh($0)) }
        accounts.insert(("codex", .codex, "Codex", .fresh(codex.snapshot)), at: 1)
        if density == .simple {
            accounts.append(("gemini", .gemini, "Gemini", .failed(.signInRequired("Sign in again"), last: nil)))
        }
        func limits(of id: String) -> [DisplayFrame.Entry] {
            frame.limits.filter { $0.id.instanceID == id }.map { DisplayFrame.Entry($0, at: now) }
        }
        func cardForm(of id: String) -> PanelCard.Form {
            PanelCard.form(density: density, expanded: id == open, collapsed: false, loading: false)
        }
        let bars: [String: String] = ["claude": "seven_day", "codex": "weekly"]
        let sources: Set<LimitID> = Set(frame.limits.map { $0.id }.filter { bars[$0.instanceID] == $0.sourceID })
        let listed = accounts.flatMap { account -> [LimitID] in
            let form = cardForm(of: account.id)
            guard form == .face || form == .detail, let snapshot = account.state.snapshot else { return [] }
            return LimitSelection.layout(snapshot, entries: limits(of: account.id), pick: picks[account.id],
                                         expanded: form == .detail, menuBarSources: sources).cardIDs
        }
        let marks = MenuBarMarks.marked(sources: sources, listed: listed)
        let card = dark ? Color(red: 0.17, green: 0.17, blue: 0.18) : Color.white
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(accounts, id: \.id) { account in
                let entries = limits(of: account.id)
                let form = cardForm(of: account.id)
                Group {
                    if case .line(let extras) = form {
                        CollapsedProviderRow(provider: account.provider, title: account.title, state: account.state, entries: entries,
                                             pick: picks[account.id], now: now, extras: extras, expand: {})
                            .padding(9)
                    } else {
                        ProviderSection(provider: account.provider, title: account.title, state: account.state, entries: entries,
                                        pick: .constant(picks[account.id]), detail: .constant(nil), isExpanded: form == .detail, now: now,
                                        menuBarSources: sources, menuBarMarks: marks,
                                        inline: InlineDetail(cost: nil, openWindow: { _ in }),
                                        collapse: density == .standard ? {} : nil, toggle: {})
                            .padding(12)
                    }
                }
                .background(card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.primary.opacity(0.1)))
            }
            RiskSummaryPanel(frame: frame.display(at: now), placement: .bottom) { _ in }
        }
        .padding(12)
        .frame(width: width)
        .background(dark ? Color(red: 0x22 / 255, green: 0x22 / 255, blue: 0x24 / 255) : Color(white: 0xF2 / 255))
        .environment(\.colorScheme, dark ? .dark : .light)
        .environment(\.appTheme, .standard)
    }

    /// iPhone 16 / 17 portrait width.
    static let phoneWidth: CGFloat = 393

    /// The iPhone's Limits tab for the same readings: the publishing Mac's header, the two provider cards (Grok Bot
    /// picked as Cursor's main bar) and Most at risk at the bottom. The Mac shares its evidence, so the phone shows the
    /// Mac's own estimates. Light: grouped #F2F2F7 with white cards; dark: black with #1C1C1E cards. Fonts are the
    /// Mac's point sizes here; on a phone `LimitCard` maps them to Dynamic Type styles.
    static func phone(now: Date, dark: Bool) -> some View {
        let (snapshots, macFrame) = fixtures(now: now)
        var payload = DevicePayload(deviceID: "preview", deviceName: "Work Mac", snapshots: snapshots, costs: [],
                                    updatedAt: now.addingTimeInterval(-60))
        payload.limitEvidence = EvidenceEnvelope.publishable(frame: macFrame, for: payload, shareEvidence: true, syncEnabled: true)
        let device = payload
        let frame = AssessmentEngine.companion(device, now: now)
        let picks: [ProviderID: String] = [.cursor: "grok-bot"]
        let card = dark ? Color(red: 0x1C / 255, green: 0x1C / 255, blue: 0x1E / 255) : Color.white
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Work Mac", systemImage: "desktopcomputer").font(.subheadline.weight(.semibold))
                    Text("Transferred 1 min ago").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Text("Check now").font(.subheadline).foregroundStyle(Color.accentColor)
            }
            ForEach(snapshots, id: \.instanceID) { snapshot in
                ProviderSection(provider: snapshot.provider, title: snapshot.displayTitle, state: .fresh(snapshot),
                                entries: frame.limits.filter { $0.id.instanceID == snapshot.instanceID }.map { DisplayFrame.Entry($0, at: now) },
                                pick: .constant(picks[snapshot.provider]), detail: .constant(nil),
                                isExpanded: false, now: now, showsAge: true, syncStatus: device.status(for: snapshot), showDetails: { _ in }, toggle: {})
                    .padding(16)
                    .background(card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            RiskSummaryPanel(frame: frame.display(at: now), placement: .bottom) { _ in }
                .background(card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: phoneWidth)
        .background(dark ? Color.black : Color(red: 0xF2 / 255, green: 0xF2 / 255, blue: 0xF7 / 255))
        .environment(\.colorScheme, dark ? .dark : .light)
        .environment(\.appTheme, .standard)
    }

    static func render(to directory: URL) throws {
        let now = Date()
        try write(content(now: now, dark: false), name: "popover-light", dark: false, width: width, scale: 2, to: directory)
        try write(content(now: now, dark: true), name: "popover-dark", dark: true, width: width, scale: 2, to: directory)
        // Two cards, Cursor collapsed to one line; its Grok Bot still counts in Most at risk.
        try write(content(now: now, dark: false, collapsed: [.cursor]), name: "collapsed-light", dark: false, width: width, scale: 2,
                  to: directory)
        try write(content(now: now, dark: true, collapsed: [.cursor]), name: "collapsed-dark", dark: true, width: width, scale: 2,
                  to: directory)
        for dark in [false, true] {
            let scheme = dark ? "dark" : "light"
            try write(panel(now: now, dark: dark, density: .standard), name: "standard-\(scheme)", dark: dark, width: width, scale: 2,
                      to: directory)
            try write(panel(now: now, dark: dark, density: .simple), name: "simple-\(scheme)", dark: dark, width: width, scale: 2,
                      to: directory)
        }
        try write(panel(now: now, dark: false, density: .standard, open: "codex"), name: "standard-detail-light", dark: false,
                  width: width, scale: 2, to: directory)
        try write(phone(now: now, dark: false), name: "ios-light", dark: false, width: phoneWidth, scale: 3, to: directory)
        try write(phone(now: now, dark: true), name: "ios-dark", dark: true, width: phoneWidth, scale: 3, to: directory)
    }

    static func write<Content: View>(_ view: Content, name: String, dark: Bool, width: CGFloat, scale: CGFloat,
                                     to directory: URL) throws {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        var image: CGImage?
        // Dynamic system colours resolve against the current drawing appearance, not only the SwiftUI scheme.
        appearance.performAsCurrentDrawingAppearance {
            let renderer = ImageRenderer(content: view)
            renderer.scale = scale
            renderer.proposedSize = ProposedViewSize(width: width, height: nil)
            image = renderer.cgImage
        }
        guard let image, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let url = directory.appendingPathComponent("\(name).png")
        try png.write(to: url)
        print(url.path)
    }
}

guard CommandLine.arguments.count > 1 else {
    FileHandle.standardError.write(Data("usage: qv-render-preview <output-directory>\n".utf8))
    exit(2)
}
let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
do {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    _ = NSApplication.shared
    try MainActor.assumeIsolated { try Preview.render(to: directory) }
} catch {
    FileHandle.standardError.write(Data("qv-render-preview: \(error.localizedDescription)\n".utf8))
    exit(1)
}
#else
print("qv-render-preview renders with AppKit and runs on macOS only.")
#endif
