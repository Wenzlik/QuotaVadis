import Foundation
import Testing
@testable import QuotaCore

/// The popover's frame without the phase-B switches, and its per-provider layout (Docs/redesign-astra-6.3.md §3.1–3.2,
/// §5.3). Phase C2.
struct PanelFrameTests {
    static let now = Date(timeIntervalSince1970: 1_765_000_000)
    static let locale = Locale(identifier: "en_US_POSIX")
    static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    static let claude = UsageSnapshot(
        provider: .claude, account: "a", plan: "Max",
        windows: [
            UsageWindow(id: "five_hour", kind: .session, title: "Session", usedPercent: 97, resetsAt: now.addingTimeInterval(36 * 60),
                        windowSeconds: 5 * 3_600),
            UsageWindow(id: "seven_day", kind: .weekly, title: "Weekly", usedPercent: 20, resetsAt: now.addingTimeInterval(4 * 86_400),
                        windowSeconds: 7 * 86_400),
        ],
        fetchedAt: now, deviceName: "Mac")

    static let cursor = UsageSnapshot(
        provider: .cursor, account: "a", plan: "Team",
        windows: [
            UsageWindow(id: "plan", kind: .monthly, title: "Included total", usedPercent: 3, resetsAt: now.addingTimeInterval(18 * 86_400),
                        windowSeconds: 30 * 86_400),
            UsageWindow(id: "auto", kind: .model, title: "Auto (Cursor models)", usedPercent: 3, resetsAt: now.addingTimeInterval(18 * 86_400),
                        prominent: false, windowSeconds: 30 * 86_400),
            UsageWindow(id: "grok-bot", kind: .weekly, title: "Grok Bot", usedPercent: 31, resetsAt: now.addingTimeInterval(4.7 * 86_400),
                        windowSeconds: 7 * 86_400),
        ],
        fetchedAt: now, deviceName: "Mac")

    static func frame(_ snapshot: UsageSnapshot, name: String, failed: Bool = false,
                      forecast: @escaping (UsageWindow) -> UsageForecast?) -> AssessmentFrame {
        AssessmentEngine.legacy([MeasurementInput(snapshot: snapshot, name: name, failed: failed, staleAt: now.addingTimeInterval(1_800))],
                                deviceID: "mac", calendar: calendar) { _, window in forecast(window) }
    }

    static func entries(_ frame: AssessmentFrame, at time: Date = now) -> [DisplayFrame.Entry] {
        frame.limits.map { DisplayFrame.Entry($0, at: time) }
    }

    /// Today's forecast running out early is a Watch with its time, never a red "Likely" (§5.3): legacy evidence cannot
    /// confirm. The fitting weekly window is an ordinary estimate.
    @Test func legacyForecastNeverTurnsRed() throws {
        let session = Self.claude.windows[0]
        let frame = Self.frame(Self.claude, name: "Claude Code") { window in
            window.id == session.id
                ? UsageForecast(projectedPercent: 130, runsOutAt: Self.now.addingTimeInterval(3 * 60), resetsAt: session.resetsAt!,
                                ratePerHour: 60, basis: .windowAverage, risk: .atRisk)
                : UsageForecast(projectedPercent: 50, runsOutAt: nil, resetsAt: window.resetsAt!, ratePerHour: 0.3,
                                basis: .windowAverage, risk: .safe)
        }
        let all = Self.entries(frame)
        let first = try #require(all.first)
        #expect(first.severity == .watch)
        #expect(first.crossing == Self.now.addingTimeInterval(3 * 60))
        let p = LimitPresentation(first, now: Self.now, calendar: Self.calendar, locale: Self.locale)
        #expect(p.tone == .watch)
        #expect(p.status?.hasPrefix("May fill around") == true)
        #expect(p.status?.contains("checking") == false)
        #expect(p.pace != nil)
        let weekly = try #require(all.last)
        #expect(weekly.severity == .within)
        let w = LimitPresentation(weekly, now: Self.now, calendar: Self.calendar, locale: Self.locale)
        #expect(w.estimate?.value == "~50% at reset")
        #expect(frame.display(at: Self.now).headline == .watch)
    }

    /// Today's last-hour forecast is shown as the last hour's rate, never as the average of the whole window (§4.3).
    @Test func legacyRecentRateIsNotTheWindowAverage() throws {
        let frame = Self.frame(Self.claude, name: "Claude Code") { window in
            UsageForecast(projectedPercent: 60, runsOutAt: nil, resetsAt: window.resetsAt!, ratePerHour: 6, basis: .recent, risk: .safe)
        }
        let weekly = try #require(Self.entries(frame).last)
        let evidence = try #require(weekly.limit.evidence)
        #expect(evidence.recentPerHour == 6)
        #expect(evidence.baselinePerHour != 6)
        let p = LimitPresentation(weekly, now: Self.now, calendar: Self.calendar, locale: Self.locale)
        #expect(p.estimate?.detail?.hasPrefix("Blended") == true)
    }

    /// A failed read keeps its cached values muted and dated, with the estimate paused.
    @Test func legacyFailedReadIsDated() throws {
        let frame = Self.frame(Self.claude, name: "Claude Code", failed: true) { _ in nil }
        let entry = try #require(Self.entries(frame).first)
        #expect(entry.severity == nil)
        let p = LimitPresentation(entry, now: Self.now, calendar: Self.calendar, locale: Self.locale)
        #expect(p.state == .unavailable)
        #expect(p.usedText == "97% then")
        #expect(p.statusNotes == ["Estimate paused"])
    }

    /// Grok Bot picked as Cursor's main bar: Included total and the minor Auto fill the pair side by side (§3.1).
    @Test func pickedMainAndSecondaryCards() {
        let entries = Self.entries(Self.frame(Self.cursor, name: "Cursor") { _ in nil })
        let collapsed = LimitSelection.layout(Self.cursor, entries: entries, pick: "grok-bot", expanded: false)
        #expect(collapsed.main?.limit.sourceKey == "grok-bot")
        #expect(collapsed.unavailablePick == nil)
        #expect(collapsed.cards.map { $0.limit.sourceKey } == ["plan", "auto"] as [String])
        #expect(collapsed.more == 0)
        let expanded = LimitSelection.layout(Self.cursor, entries: entries, pick: "grok-bot", expanded: true)
        #expect(expanded.cards.map { $0.limit.sourceKey } == ["plan", "auto"] as [String])
        #expect(expanded.more == 0)
    }

    /// The limit the status item shows never waits behind "+N more" (§3.3: opening the panel outlines it in place).
    @Test func menuBarSourceIsNeverHiddenBehindMore() {
        var snapshot = Self.cursor
        snapshot.windows.append(UsageWindow(id: "api", kind: .model, title: "Other models", usedPercent: 2,
                                            resetsAt: Self.now.addingTimeInterval(18 * 86_400), prominent: false, windowSeconds: 30 * 86_400))
        let entries = Self.entries(Self.frame(snapshot, name: "Cursor") { _ in nil })
        // Automatic main is Included total; Grok Bot and Auto make the pair, Other models waits behind "+1 more".
        let plain = LimitSelection.layout(snapshot, entries: entries, pick: nil, expanded: false)
        #expect(plain.cards.map { $0.limit.sourceKey } == ["grok-bot", "auto"] as [String])
        #expect(plain.more == 1)
        let kept = LimitSelection.layout(snapshot, entries: entries, pick: nil, expanded: false, keeping: ["api"])
        #expect(kept.cards.map { $0.limit.sourceKey } == ["grok-bot", "auto", "api"] as [String])
        #expect(kept.more == 0)
        // A kept main bar is not drawn twice.
        let keptMain = LimitSelection.layout(snapshot, entries: entries, pick: nil, expanded: false, keeping: ["plan"])
        #expect(keptMain == plain)
    }

    /// A saved pick the snapshot does not report: Automatic shows, the pick stays saved and is named.
    @Test func missingPickFallsBackAndIsNamed() {
        var snapshot = Self.cursor
        snapshot.windows.removeAll { $0.id == "grok-bot" }
        let entries = Self.entries(Self.frame(snapshot, name: "Cursor") { _ in nil })
        let layout = LimitSelection.layout(snapshot, entries: entries, pick: "grok-bot", expanded: false)
        #expect(layout.main?.limit.sourceKey == "plan")
        #expect(layout.unavailablePick == "grok-bot")
    }
}
