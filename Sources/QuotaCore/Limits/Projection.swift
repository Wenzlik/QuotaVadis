import Foundation

/// Parameters of the proposed estimator and risk policy (Docs/redesign-astra-6.3.md §4.3–4.5). Starting values,
/// versioned so a host and its readers can tell which rules produced an estimate. Deterministic: no clock inside.
public struct ForecastPolicy: Sendable, Hashable {
    public static let current = ForecastPolicy()

    public var version = 1
    /// Recent rate: newest contiguous samples within this much of the measurement.
    public var recentWindow: TimeInterval = 3_600
    /// A recent rate needs at least this span.
    public var minRecentSpan: TimeInterval = 600
    /// A larger gap breaks the recent series (sleep, missed polls).
    public var maxRecentGap: TimeInterval = 1_800
    /// Blending: weight `maxWeight × min(1, span / 1 h)`, applied for at most `blendHorizon`.
    public var maxWeight = 0.6
    public var blendHorizon: TimeInterval = 3_600
    /// Qualified for blending: this many points over this span, no larger gap, rises in two intervals this far apart.
    public var qualifyPoints = 4
    public var qualifySpan: TimeInterval = 1_800
    public var qualifyMaxGap: TimeInterval = 1_200
    public var qualifyRiseSeparation: TimeInterval = 600
    /// Strong evidence: qualified data over this span with this many samples, rates within `strongRatio` or reset soon.
    public var strongSpan: TimeInterval = 2_700
    public var strongPoints = 5
    public var strongRatio = 2.0
    /// Rates further apart than this with a long horizon left make the estimate low confidence.
    public var divergentRatio = 3.0
    public var divergentHorizon: TimeInterval = 6 * 3_600
    /// A window younger than this gives a low-confidence baseline.
    public var lowConfidenceAge: TimeInterval = 1_800
    /// A blended or recent estimate is shown for at most this long after its measurement.
    public var recentLifetime: TimeInterval = 900
    /// Delay from a run's first candidate to the read that can confirm it: over the 5 min a run needs and the 5 min Claude
    /// is polled at most (`MeasurementPolicy.minimumInterval`), with room for a fetcher reading several accounts in turn.
    public var confirmationDelay: TimeInterval = 330
    /// The candidate must stay valid this long past that read's start (timer tolerance and the fetch itself).
    public var confirmationMargin: TimeInterval = 60
    /// Crossings within this of the reset are "about full at reset", not early.
    public var boundaryTolerance: TimeInterval = 1

    public init() {}

    /// Minimum window age for a baseline: `max(5 min, min(15 min, L / 4))`; 15 min when the length is unknown.
    func minimumBaselineAge(length: TimeInterval?) -> TimeInterval {
        max(300, min(900, (length ?? 3_600) / 4))
    }
}

/// Usage expected at reset and the first time 100% is crossed before it, with how long it may be shown.
public struct Projection: Sendable, Hashable {
    /// Unconstrained demand at reset in percent of the limit (may exceed 100).
    public var projectedPercent: Double
    /// When 100% is reached, only when strictly before the reset (beyond the boundary tolerance).
    public var crossing: Date?
    /// After this the estimate is hidden: stale deadline, reset, crossing or the recent lifetime, whichever is first.
    public var validUntil: Date

    public init(projectedPercent: Double, crossing: Date?, validUntil: Date) {
        self.projectedPercent = projectedPercent
        self.crossing = crossing
        self.validUntil = validUntil
    }

    /// Native demand at reset for a capped amount: `C × P / 100` (§4.7).
    public func projectedAmount(cap: Double) -> Double { cap * projectedPercent / 100 }
}

/// §4.4 arithmetic. Rates in percentage points per hour, instants absolute; nothing is rounded.
public enum ProjectionMath {
    /// Two-stage demand: `blended` for the first `min(R, horizon)`, then `baseline` until the reset.
    public static func central(used u: Double, measuredAt t: Date, reset e: Date, blended v: Double, baseline b: Double,
                               policy: ForecastPolicy = .current) -> (projected: Double, crossing: Date?) {
        let remaining = e.timeIntervalSince(t) / 3_600
        let h = min(remaining, policy.blendHorizon / 3_600)
        let projected = u + v * h + b * (remaining - h)
        let need = 100 - u
        let tau: Double?
        if need <= 0 { tau = 0 }                                    // measured reached: not a prediction
        else if v > 0, need <= v * h { tau = need / v }
        else if b > 0 { tau = h + (need - v * h) / b }
        else { tau = nil }
        return (projected, crossing(after: tau, measuredAt: t, reset: e, policy: policy))
    }

    /// "If the recent rate continued": `u + r × R`, crossing at `need / r`. Never mixed with the central estimate.
    public static func scenario(used u: Double, measuredAt t: Date, reset e: Date, rate r: Double,
                                policy: ForecastPolicy = .current) -> (projected: Double, crossing: Date?) {
        let remaining = e.timeIntervalSince(t) / 3_600
        let need = 100 - u
        let tau: Double? = need <= 0 ? 0 : (r > 0 ? need / r : nil)
        return (u + r * remaining, crossing(after: tau, measuredAt: t, reset: e, policy: policy))
    }

    private static func crossing(after tau: Double?, measuredAt t: Date, reset e: Date, policy: ForecastPolicy) -> Date? {
        guard let tau, tau > 0, tau.isFinite else { return nil }
        let seconds = tau * 3_600
        guard seconds < e.timeIntervalSince(t) - policy.boundaryTolerance else { return nil }
        return t.addingTimeInterval(seconds)
    }
}
