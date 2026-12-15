import Foundation
import Testing

// 0.7.0-dev hung at launch: the menu bar label sat in `TimelineView(.periodic(from: .now, by: 60))`. MenuBarExtra
// re-evaluates its label on every status button update, `.now` made the schedule a new value each time, the timeline
// reset and invalidated the label, the host called setImage again, and the main thread spun at 100 % forever with no
// status item. A schedule anchored at the moment of evaluation is never safe in the app's views; use a stable one
// (`.everyMinute`) or a `@State` clock moved by a `.task` (see `MenuBarLabel.minute`).
@Suite struct MenuBarLabelClockGuardTests {
    /// The Mac app's sources, found from this file; absent when only the package is checked out.
    static let macSources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Apps/Mac/Sources")

    static let selfInvalidating = ["TimelineView(.periodic(from: .now", ".periodic(from: Date()", ".periodic(from: Date.now"]

    @Test(.enabled(if: FileManager.default.fileExists(atPath: MenuBarLabelClockGuardTests.macSources.path),
                   "Apps/Mac/Sources is not checked out"))
    func noTimelineScheduleIsAnchoredAtEvaluationTime() throws {
        let files = FileManager.default.enumerator(at: Self.macSources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        #expect(!files.isEmpty)
        for file in files.sorted(by: { $0.path < $1.path }) {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
            for (index, line) in lines.enumerated() {
                for pattern in Self.selfInvalidating where line.contains(pattern) {
                    Issue.record("""
                        \(file.lastPathComponent):\(index + 1) uses `\(pattern)`: the schedule is a new value on every \
                        body evaluation, so the TimelineView resets and invalidates its view; in the MenuBarExtra label \
                        that loops forever at launch (100 % CPU, no status item). Use `.everyMinute` or a `@State` clock \
                        moved by a `.task`.
                        """)
                }
            }
        }
    }

    static let uiSources = macSources.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/QuotaUI")

    /// The source of one top-level type, from its declaration to the closing brace in column 0.
    static func source(of declaration: String, in file: String) throws -> [String] {
        let lines = try String(contentsOf: uiSources.appendingPathComponent(file), encoding: .utf8).components(separatedBy: .newlines)
        let declared = lines.firstIndex { $0.contains(declaration) }
        let start = try #require(declared, "\(declaration) is not in \(file)")
        let closed = lines[start...].firstIndex(of: "}")
        let end = try #require(closed)
        return Array(lines[start...end])
    }

    /// `CostSection`, `CreditsLine` and `ResetLabel` tick on their own `.periodic(from: .now …)` only when no clock is
    /// given. The panel's card has one, so it must hand it on, down to the last label.
    @Test func panelCardsHandTheirClockDown() throws {
        func calls(_ name: String, in lines: [String]) -> [String] { lines.filter { $0.contains(name + "(") && !$0.contains("func ") } }
        let section = try Self.source(of: "public struct ProviderSection: View", in: "ProviderViews.swift")
        for name in ["CreditsLine", "CostSection", "LimitCard"] {
            let found = calls(name, in: section)
            #expect(!found.isEmpty)
            for call in found { #expect(call.contains("now: now"), "\(call)") }
        }
        // The same call carries the main bar's "% left" into the open detail (`PanelCard.Content.mainLeft`).
        for call in calls("LimitCard", in: section) { #expect(call.contains("alwaysLeft: isMain && content.mainLeft"), "\(call)") }
        let resets = calls("ResetLabel", in: try Self.source(of: "public struct CreditsLine: View", in: "ProviderViews.swift"))
        #expect(!resets.isEmpty)
        for call in resets { #expect(call.contains("now: now"), "\(call)") }
        let cost = try Self.source(of: "public struct CostSection: View", in: "CostCharts.swift")
        for name in ["CostSummaryCards", "UsageHistoryChart"] {
            let found = calls(name, in: cost)
            #expect(!found.isEmpty)
            for call in found { #expect(call.contains("now: clock"), "\(call)") }
        }
        // One self-ticking fallback each, for hosts without a clock.
        let fallbacks = cost.filter { $0.contains("TimelineView(") }
        #expect(fallbacks.count == 1)
    }
}
