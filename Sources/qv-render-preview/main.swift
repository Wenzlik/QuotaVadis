// Renders the redesigned popover's provider sections (Docs/redesign-astra-6.3.md §3.1, phase C2) from QuotaUI with
// fixture data, 392 pt wide at scale 2, light and dark, into PNG files in the directory given as the first argument.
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
    /// main, Most at risk at the bottom (the default placement).
    static func content(now: Date, dark: Bool) -> some View {
        let (snapshots, frame) = fixtures(now: now)
        let picks: [ProviderID: String] = [.cursor: "grok-bot"]
        let card = dark ? Color(red: 0.17, green: 0.17, blue: 0.18) : Color.white
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(snapshots, id: \.instanceID) { snapshot in
                ProviderSection(provider: snapshot.provider, title: snapshot.provider == .claude ? "Claude Code" : "Cursor",
                                state: .fresh(snapshot),
                                entries: frame.limits.filter { $0.id.instanceID == snapshot.instanceID }.map { DisplayFrame.Entry($0, at: now) },
                                pick: .constant(picks[snapshot.provider]), detail: .constant(nil),
                                isExpanded: false, now: now, showDetails: { _ in }, toggle: {})
                    .padding(12)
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

    static func render(to directory: URL) throws {
        let now = Date()
        for (name, dark) in [("popover-light", false), ("popover-dark", true)] {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
            var image: CGImage?
            // Dynamic system colours resolve against the current drawing appearance, not only the SwiftUI scheme.
            appearance.performAsCurrentDrawingAppearance {
                let renderer = ImageRenderer(content: content(now: now, dark: dark))
                renderer.scale = 2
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
