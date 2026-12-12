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
}
