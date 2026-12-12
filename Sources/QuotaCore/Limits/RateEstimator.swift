import Foundation

/// Quality of the evidence behind an estimate (§4.3). Not a probability.
public enum Confidence: Int, Sendable, Hashable, Comparable, Codable, CaseIterable {
    case low, moderate, strong
    public static func < (lhs: Confidence, rhs: Confidence) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Why a limit has no estimate, or no live assessment at all (§4.1, §4.3, §5.1). Raw values travel in sync.
public enum PauseReason: String, Sendable, Hashable, Codable {
    case learning, missingStart, missingReset, sparse, failed, stale
    case clockMismatch, expired, awaitingReset, incompatible, unsupported
}

/// One limit's measured state, as the estimator sees it: percent of the limit at `measuredAt`, with the window's
/// boundaries when they are known.
public struct RateInput: Sendable, Hashable {
    public var used: Double
    public var measuredAt: Date
    public var start: Date?
    public var reset: Date?
    /// Provenance of `start`: `.unknown` means no start, `.calendarEstimate` gives at most low confidence.
    public var origin: DurationOrigin?
    /// Smallest credible change in points; nil = 1 for integer feeds, 0.1 otherwise.
    public var resolution: Double?
    /// The measurement's stale deadline; no estimate outlives it.
    public var staleAt: Date?
    /// An unexplained break the history recorded in this cycle (`UsageHistory.unexplainedBreak(for:)`): a reset-sized
    /// drop with unchanged dates, or a cap or unit change. No start-based average until a new cycle (§4.3, §4.7).
    public var brokenAt: Date?

    public init(used: Double, measuredAt: Date, start: Date?, reset: Date?, origin: DurationOrigin? = nil,
                resolution: Double? = nil, staleAt: Date? = nil, brokenAt: Date? = nil) {
        self.used = used; self.measuredAt = measuredAt; self.start = start; self.reset = reset
        self.origin = origin; self.resolution = resolution; self.staleAt = staleAt; self.brokenAt = brokenAt
    }
}

/// What the history says about one limit at one measurement (§4.3–4.4).
public struct Evidence: Sendable, Hashable {
    /// Window average since the start, points per hour; nil without a known, valid origin or while learning.
    public var baselinePerHour: Double?
    /// Rise over the newest contiguous samples of the last hour; nil when they span under ten minutes.
    public var recentPerHour: Double?
    /// The span `recentPerHour` really covers ("Last 23 min").
    public var recentSpan: TimeInterval
    /// Samples in that recent slice, the measurement included.
    public var sampleCount: Int
    /// Weight of the recent rate in the blend; 0 = window average only.
    public var recentWeight: Double
    /// nil when there is no basis at all.
    public var confidence: Confidence?
    /// Why there is no estimate (or why it is only conditional).
    public var reason: PauseReason?
    /// Rising intervals in the recent slice, by the running maximum.
    public var risingIntervals: Int
    /// Central estimate; nil without a baseline or a reset still ahead.
    public var estimate: Projection?
    /// Recent rate alone continued; nil for a flat or sub-resolution change.
    public var scenario: Projection?
    /// When the baseline alone would cross; for the long-window candidate rule (§4.5).
    public var baselineCrossing: Date?
    /// The only rise in the slice is one jump, and the baseline just before it fit or was unknown: predictive
    /// severity stays at Watch until a second rise or the jump leaves the slice (§4.5).
    public var jumpCapsSeverity: Bool
    /// Worked out on the reading device from the reading alone, because the publishing Mac's evidence is missing,
    /// expired or does not match (the iPhone's "Local estimate", §5.3). Window average only, never confirmed.
    public var isLocal = false
}

/// The proposed estimator (§4.3–4.4). Pure: same input, same evidence. It runs beside `UsageForecaster` until the
/// release gate switches the hosts over.
public enum RateEstimator {
    /// Readings above this many percent are rejected as invalid; far beyond any real overrun, far below overflow.
    static let maxPercent = 1_000_000.0
    public static func evidence(for input: RateInput, history: [UsageSample], policy: ForecastPolicy = .current) -> Evidence? {
        let u = input.used, t = input.measuredAt
        // Bounded inputs keep every rate and projection finite (a raw value above 100 stays valid).
        guard u.isFinite, u >= 0, u <= Self.maxPercent else { return nil }
        let hour = 3_600.0
        let reset = input.reset
        var start = input.origin == .unknown ? nil : input.start
        if let s = start, s > t || (reset.map { s >= $0 } ?? false) { start = nil }   // contradictory boundaries

        // Same-cycle samples before the measurement, then the measurement itself as the endpoint.
        var series = history.filter { sample in
            sample.percent.isFinite && sample.percent >= 0 && sample.percent <= Self.maxPercent
                && sample.at < t.addingTimeInterval(-1) && (start.map { $0 <= sample.at } ?? true)
        }.sorted { $0.at < $1.at }
        series.append(UsageSample(at: t, percent: u))
        // A reset-sized drop breaks the series; with unchanged dates the origin is unexplained until verified.
        var broken = false
        if let last = series.indices.dropFirst().last(where: { UsageForecaster.isReset(from: series[$0 - 1].percent, to: series[$0].percent) }) {
            series = Array(series[last...])
            broken = true
        }
        if let at = input.brokenAt, let s = start, at >= s { broken = true }

        // Baseline: cumulative average since a known, valid origin.
        let length = start.flatMap { s in reset.map { $0.timeIntervalSince(s) } }
        var baseline: Double?
        var learning = false
        if let s = start, !broken {
            let age = t.timeIntervalSince(s)
            if age >= policy.minimumBaselineAge(length: length) { baseline = u / (age / hour) } else { learning = true }
        }

        // Recent: newest contiguous samples within the last hour.
        var slice = [series[series.count - 1]]
        for sample in series.dropLast().reversed() {
            guard sample.at >= t.addingTimeInterval(-policy.recentWindow),
                  slice[0].at.timeIntervalSince(sample.at) <= policy.maxRecentGap else { break }
            slice.insert(sample, at: 0)
        }
        let span = slice[slice.count - 1].at.timeIntervalSince(slice[0].at)
        let recent: Double? = slice.count >= 2 && span >= policy.minRecentSpan ? max(0, u - slice[0].percent) / (span / hour) : nil

        // Credible rises by the running maximum; an unresolved decline over a point suppresses blending.
        let q = input.resolution ?? (slice.allSatisfy { $0.percent == $0.percent.rounded() } ? 1 : 0.1)
        var runningMax = slice[0].percent
        var risingEnds: [Int] = []
        var decline = false
        for i in slice.indices.dropFirst() {
            if slice[i].percent > runningMax { risingEnds.append(i); runningMax = slice[i].percent; decline = false }
            else if runningMax - slice[i].percent > 1 { decline = true }
        }
        let credible = runningMax - slice[0].percent >= q - 1e-9
        let maxGap = zip(slice, slice.dropFirst()).map { $1.at.timeIntervalSince($0.at) }.max() ?? 0
        let qualified = slice.count >= policy.qualifyPoints && span >= policy.qualifySpan && maxGap <= policy.qualifyMaxGap
            && credible && !decline && risingEnds.count >= 2
            && slice[risingEnds[risingEnds.count - 1]].at.timeIntervalSince(slice[risingEnds[0]].at) >= policy.qualifyRiseSeparation

        let weight = qualified && baseline != nil ? policy.maxWeight * min(1, span / hour) : 0
        let blended = baseline.map { b in weight > 0 ? (1 - weight) * b + weight * (recent ?? 0) : b }

        // Projections, only for a reset still ahead.
        var estimate: Projection?
        var scenario: Projection?
        var baselineCrossing: Date?
        let staleAt = input.staleAt ?? .distantFuture
        if let e = reset, e > t {
            if let b = baseline, let v = blended {
                let central = ProjectionMath.central(used: u, measuredAt: t, reset: e, blended: v, baseline: b, policy: policy)
                let lifetime = weight > 0 ? t.addingTimeInterval(policy.recentLifetime) : .distantFuture
                estimate = Projection(projectedPercent: central.projected, crossing: central.crossing,
                                      validUntil: min(staleAt, e, central.crossing ?? .distantFuture, lifetime))
                baselineCrossing = ProjectionMath.central(used: u, measuredAt: t, reset: e, blended: b, baseline: b, policy: policy).crossing
            }
            if let r = recent, r > 0, credible {
                let alone = ProjectionMath.scenario(used: u, measuredAt: t, reset: e, rate: r, policy: policy)
                scenario = Projection(projectedPercent: alone.projected, crossing: alone.crossing,
                                      validUntil: min(staleAt, e, alone.crossing ?? .distantFuture, t.addingTimeInterval(policy.recentLifetime)))
            }
        }

        // One jump: the baseline just before it decides whether the jump may raise severity above Watch.
        var jumpCaps = false
        if risingEnds.count == 1, let e = reset, e > t {
            let before = slice[risingEnds[0] - 1]
            if let s = start, !broken, before.at.timeIntervalSince(s) >= policy.minimumBaselineAge(length: length) {
                let b0 = before.percent / (before.at.timeIntervalSince(s) / hour)
                jumpCaps = ProjectionMath.central(used: before.percent, measuredAt: before.at, reset: e, blended: b0,
                                                  baseline: b0, policy: policy).crossing == nil
            } else {
                jumpCaps = true
            }
        }

        // Confidence (§4.3 table).
        let remaining = reset.map { $0.timeIntervalSince(t) } ?? .infinity
        let ratio = baseline.map { b in max(b, recent ?? 0) / max(min(b, recent ?? 0), 0.01) }
        let divergent = (ratio ?? 0) > policy.divergentRatio && (recent ?? 0) > 0 && credible
        var confidence: Confidence?
        var reason: PauseReason?
        if reset == nil {
            reason = .missingReset
        } else if remaining <= 0 {
            reason = .awaitingReset
        } else if estimate != nil, let s = start {
            let low = input.origin == .calendarEstimate || t.timeIntervalSince(s) < policy.lowConfidenceAge
                || (divergent && remaining > policy.divergentHorizon)
            let strong = qualified && span >= policy.strongSpan && slice.count >= policy.strongPoints
                && ((ratio ?? .infinity) <= policy.strongRatio || remaining <= hour)
            confidence = low ? .low : (strong ? .strong : .moderate)
        } else {
            reason = learning ? .learning : .missingStart
            if scenario != nil { confidence = .low }     // conditional recent projection only
        }
        if reason == nil, recent == nil, estimate == nil { reason = .sparse }

        // Belt and braces: a non-finite number never leaves the estimator.
        func finite(_ p: Projection?) -> Projection? { p.flatMap { $0.projectedPercent.isFinite ? $0 : nil } }
        estimate = finite(estimate); scenario = finite(scenario)
        if !(baseline?.isFinite ?? true) || !(recent?.isFinite ?? true) { return nil }
        return Evidence(baselinePerHour: baseline, recentPerHour: recent, recentSpan: span, sampleCount: slice.count,
                        recentWeight: weight, confidence: confidence, reason: reason, risingIntervals: risingEnds.count,
                        estimate: estimate, scenario: scenario, baselineCrossing: baselineCrossing, jumpCapsSeverity: jumpCaps)
    }
}
