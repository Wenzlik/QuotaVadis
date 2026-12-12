import Foundation

/// One clock per measurement (Docs/redesign-astra-6.3.md §4.1.3). A snapshot's `fetchedAt` is its acquisition time
/// and the only measurement time; its stale deadline is fixed when it is acquired, from the delay to the next
/// scheduled refresh, and is the same for status, forecast, widgets and the phone.
public enum MeasurementPolicy {
    /// Providers whose usage API throttles aggressively are polled no more often than this, whatever the user's
    /// refresh interval (`UsageService` enforces it). Anthropic's /api/oauth/usage answers 429 to sub-minute polling
    /// (claude-code #31021, #31637); CodexBar's default cadence there is 5 minutes.
    public static let minimumInterval: [ProviderID: TimeInterval] = [.claude: 300]

    /// The interval a measurement's deadline is based on: the delay to the next scheduled refresh, never below the
    /// provider's polling floor (a 2-minute adaptive tick still reads Claude at most every 5 minutes).
    public static func effectiveInterval(scheduled: TimeInterval, provider: ProviderID) -> TimeInterval {
        max(scheduled, minimumInterval[provider] ?? 0)
    }

    /// When a measurement stops being current usage: `t + max(15 min, 2 × interval + 1 min)`. A fixed instant, so
    /// sleep, wake and repeated reads cannot move it.
    public static func staleAt(measuredAt: Date, interval: TimeInterval?) -> Date {
        measuredAt.addingTimeInterval(ProviderSyncStatus.staleAfter(refreshInterval: interval))
    }
}
