import Foundation

/// Runs the three cost sources concurrently. Local scans are cheap after the first pass (per-file cache);
/// Cursor is a paged network call, so callers throttle this with `isDue`, except for a manual refresh.
public actor CostService {
    public init() {}

    /// Between automatic scans: a cold one reads hundreds of MB of logs, and Cursor's dashboard is paged.
    static let interval: TimeInterval = 15 * 60

    /// Whether an automatic scan may run now: never scanned, a new day, or the interval has passed. Only the Refresh button
    /// goes past this.
    public static func isDue(last: Date?, now: Date, calendar: Calendar = .current) -> Bool {
        guard let last else { return true }
        return !calendar.isDate(last, inSameDayAs: now) || now.timeIntervalSince(last) > interval
    }

    public func refresh(enabled: Set<ProviderID>, fastModeAt2x: Bool = false) async -> [ProviderID: CostReport] {
        await withTaskGroup(of: (ProviderID, CostReport?).self) { group in
            if enabled.contains(.claude) { group.addTask { (.claude, await ClaudeCostScanner().report()) } }
            if enabled.contains(.codex) { group.addTask { (.codex, await CodexCostScanner().report(fastModeAt2x: fastModeAt2x)) } }
            if enabled.contains(.cursor) { group.addTask { (.cursor, try? await CursorCostFetcher().report()) } }
            var out: [ProviderID: CostReport] = [:]
            for await (id, report) in group { if let report { out[id] = report } }
            return out
        }
    }
}
