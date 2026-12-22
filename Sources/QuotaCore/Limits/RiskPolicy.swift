import Foundation

/// Ordinal state of one limit (Docs/redesign-astra-6.3.md §4.5). Orders interventions; not a likelihood.
public enum Severity: Int, Sendable, Hashable, Comparable, Codable, CaseIterable {
    /// Current, but low confidence or no estimate, and no higher rule applies.
    case uncertain
    /// The central estimate fits, moderate or strong evidence.
    case within
    /// 90% used (or the provider's own warning threshold), an unconfirmed or immaterial early crossing,
    /// demand of 98% or more that still fits, or a held warning.
    case watch
    /// A confirmed predictive candidate: likely full well before reset.
    case likely
    /// Measured at or past a real cap.
    case reached

    public static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Why a limit is at Watch, for the card's cause line ("3% left", "May fill early · checking", "Close at reset").
public enum WatchCause: String, Sendable, Hashable, Codable {
    case headroom, checking, earlyCrossing, closeAtReset, held
}

/// One limit as measured, for the risk policy.
public struct LimitReading: Sendable, Hashable {
    public var used: Double
    public var measuredAt: Date
    public var start: Date?
    public var reset: Date?
    public var staleAt: Date
    /// The last read failed; the reading is the cached one.
    public var failed: Bool
    /// A real cap: measured 100% is "Reached" (not for an explanatory breakdown).
    public var isCap: Bool
    /// What else makes the cycle: login, and for a capped amount its cap and unit. A change invalidates confirmation
    /// like a new reset does (§4.3, §4.7).
    public var cycleIdentity: String?
    /// The provider's own warning thresholds; nil = Watch from 90%.
    public var thresholds: UsageThresholds?

    /// Used percent from which the measurement alone is a Watch.
    var headroomFrom: Double { thresholds?.warning ?? 90 }
    /// At or past the provider's critical threshold; false when it states none.
    var isCritical: Bool { thresholds.map { used >= $0.critical } ?? false }

    public init(used: Double, measuredAt: Date, start: Date?, reset: Date?, staleAt: Date, failed: Bool = false, isCap: Bool = true,
                cycleIdentity: String? = nil, thresholds: UsageThresholds? = nil) {
        self.used = used; self.measuredAt = measuredAt; self.start = start; self.reset = reset
        self.staleAt = staleAt; self.failed = failed; self.isCap = isCap; self.cycleIdentity = cycleIdentity
        self.thresholds = thresholds
    }
}

/// What the policy remembers about one limit between measurements: the current candidate run and a confirmed
/// warning's hold. Advanced only by `RiskPolicy.decide` on a new measurement, never by viewing.
public struct RiskState: Codable, Sendable, Hashable {
    /// Reset of the cycle this state belongs to; a different cycle starts from scratch.
    public var cycleReset: Date?
    /// `LimitReading.cycleIdentity` of that cycle.
    public var cycleIdentity: String?
    /// Measurement time of the last decision, so a replay of the same measurement cannot advance anything.
    public var decidedAt: Date?
    /// The reading decided at `decidedAt`: a different reading at that same instant is a correction, decided anew
    /// (history replaces that instant's point too). nil from states saved before it: every same-instant reading is a replay.
    public var decidedUsed: Double?
    public var severity: Severity?
    public var reason: PauseReason?
    public var cause: WatchCause?
    /// First and latest qualifying candidate of the run in progress.
    public var candidateSince: Date?
    public var lastCandidateAt: Date?
    /// When the latest candidate's estimate expired; an observation after it starts a new run.
    public var candidateValidUntil: Date?
    public var lastCandidateImminent = false
    /// First of the consecutive imminent candidates; the 2 min exception counts from here, not from the run's start.
    public var imminentSince: Date?
    /// A warning was confirmed; Watch is held until two non-candidates at least 5 min apart.
    public var confirmed = false
    public var releaseSince: Date?

    public init() {}

    mutating func endRun() {
        candidateSince = nil; lastCandidateAt = nil; candidateValidUntil = nil; lastCandidateImminent = false; imminentSince = nil
    }
}

/// The decision for one measurement.
public struct RiskDecision: Sendable, Hashable {
    /// nil: outside live ranking (failed, stale, past reset), see `reason`.
    public var severity: Severity?
    public var reason: PauseReason?
    public var cause: WatchCause?
    public var state: RiskState
}

/// §4.5: entry rules, confirmation, recovery and expiry. Pure; the caller persists `RiskDecision.state`.
public enum RiskPolicy {
    /// Decides a measurement. A failed or stale reading never carries a prediction; a measurement older than the last
    /// one decided, or the same one again, returns that decision unchanged. A corrected reading at the same instant is
    /// decided anew; it adds no time, so it cannot confirm or release anything the earlier reading could not.
    public static func decide(_ reading: LimitReading, evidence: Evidence?, previous: RiskState?,
                              policy: ForecastPolicy = .current) -> RiskDecision {
        var state = previous ?? RiskState()
        let t = reading.measuredAt
        // A different cycle, login, cap or unit: nothing carries over (no hold, no run).
        if let old = state.cycleReset, let reset = reading.reset, abs(old.timeIntervalSince(reset)) > 120 { state = RiskState() }
        if previous != nil, state.cycleIdentity != reading.cycleIdentity { state = RiskState() }
        if reading.reset != nil { state.cycleReset = reading.reset }
        state.cycleIdentity = reading.cycleIdentity
        // An older measurement that reads differently is no replay: the clock was set back after a reading from a clock
        // running ahead. It is decided on its own from scratch (it cannot confirm anything), never given the decision
        // of another value, and the readings after it continue from it.
        if let decided = state.decidedAt, t < decided, let used = state.decidedUsed, used != reading.used {
            state = RiskState()
            state.cycleReset = reading.reset; state.cycleIdentity = reading.cycleIdentity
        }

        func paused(_ reason: PauseReason) -> RiskDecision {
            state.endRun()
            state.confirmed = false
            state.releaseSince = nil
            state.severity = nil; state.reason = reason; state.cause = nil
            return RiskDecision(severity: nil, reason: reason, cause: nil, state: state)
        }
        // A failure interrupts and pauses, even for the cached measurement already decided. That measurement served
        // again as fresh is a replay: it cannot clear the failure or start a run; only a newer acquisition can (§5.2).
        if reading.failed {
            if t >= (state.decidedAt ?? t) { state.decidedAt = t; state.decidedUsed = reading.used }
            return paused(.failed)
        }
        if let decided = state.decidedAt, t < decided || (t == decided && (state.decidedUsed.map { $0 == reading.used } ?? true)) {
            return RiskDecision(severity: state.severity, reason: state.reason, cause: state.cause, state: state)
        }
        state.decidedAt = t
        state.decidedUsed = reading.used
        guard reading.used.isFinite, reading.used >= 0 else { return paused(.incompatible) }
        if t >= reading.staleAt { return paused(.stale) }
        if let reset = reading.reset, reset <= t { return paused(.awaitingReset) }

        func finish(_ severity: Severity, _ reason: PauseReason? = nil, _ cause: WatchCause? = nil) -> RiskDecision {
            state.severity = severity; state.reason = reason; state.cause = cause
            return RiskDecision(severity: severity, reason: reason, cause: cause, state: state)
        }
        if reading.isCap, reading.used >= 100 {
            state.endRun()
            return finish(.reached)
        }

        let estimate = evidence?.estimate
        let confidence = evidence?.confidence
        let credible = confidence.map { $0 >= .moderate } ?? false
        var candidate = false, imminent = false
        if credible, let evidence, let crossing = estimate?.crossing, let reset = reading.reset {
            let length = reading.start.map { reset.timeIntervalSince($0) } ?? 0
            let material = min(7_200, max(300, 0.03 * length))
            candidate = reset.timeIntervalSince(crossing) >= material && !evidence.jumpCapsSeverity
            if length > 86_400 {
                let baselineEarly = evidence.baselineCrossing.map { reset.timeIntervalSince($0) >= material } ?? false
                let closeAndHigh = crossing.timeIntervalSince(t) <= 7_200 && reading.used >= 90
                candidate = candidate && (baselineEarly || closeAndHigh)
            }
            imminent = candidate && reading.used >= 95 && confidence == .strong && crossing.timeIntervalSince(t) <= 600
        }

        if candidate {
            state.releaseSince = nil
            // An estimate is expired at its `validUntil` itself (as at display), so it cannot carry the run there.
            let continues = state.candidateSince != nil
                && (state.lastCandidateAt.map { t.timeIntervalSince($0) <= policy.maxRecentGap } ?? false)
                && (state.candidateValidUntil.map { t < $0 } ?? false)
            if !continues { state.candidateSince = t; state.imminentSince = nil }
            // The imminent exception needs both ends imminent: it counts from the first of the consecutive imminent ones.
            if imminent { if !(continues && state.lastCandidateImminent) || state.imminentSince == nil { state.imminentSince = t } }
            else { state.imminentSince = nil }
            state.lastCandidateAt = t
            state.candidateValidUntil = estimate?.validUntil
            state.lastCandidateImminent = imminent
            let ordinary = state.candidateSince.map { t.timeIntervalSince($0) >= 300 } ?? false
            let quick = imminent && (state.imminentSince.map { t.timeIntervalSince($0) >= 120 } ?? false)
            // A run already confirmed stays likely while it continues, whichever rule confirmed it (§4.5 hysteresis).
            let held = state.severity == .likely
            if continues, ordinary || quick || held {
                state.confirmed = true
                return finish(.likely)
            }
            return finish(.watch, nil, .checking)
        }

        state.endRun()
        // The table without a candidate.
        var severity: Severity
        var cause: WatchCause?
        let reason = evidence?.reason
        // Watch comes before the confidence split (§4.5 is read top down); low confidence only rules out red and
        // "within" (§4.3 "Suppress predictive red").
        if reading.used >= max(90, reading.headroomFrom) { severity = .watch; cause = .headroom }
        else if estimate?.crossing != nil { severity = .watch; cause = .earlyCrossing }
        else if let estimate, estimate.projectedPercent >= 98 { severity = .watch; cause = .closeAtReset }
        // A provider that warns below 90%: Watch too, but a prediction above says more than the bare headroom.
        else if reading.used >= reading.headroomFrom { severity = .watch; cause = .headroom }
        else if credible, estimate != nil { severity = .within }
        else { severity = .uncertain }
        // Recovery: red clears at once; a confirmed warning holds Watch until two non-candidates 5 min apart.
        if state.confirmed {
            let lost = !credible || estimate == nil
            if lost {
                state.confirmed = false; state.releaseSince = nil
            } else if let since = state.releaseSince, t.timeIntervalSince(since) >= 300 {
                state.confirmed = false; state.releaseSince = nil
            } else {
                if state.releaseSince == nil { state.releaseSince = t }
                if severity < .watch { severity = .watch; cause = .held }
            }
        }
        return finish(severity, severity == .watch || severity == .within ? nil : reason, cause)
    }

    /// When to read once more so that a limit still "checking" can be confirmed or cleared: at a slow cadence the next
    /// regular read comes only after the run has expired. Worked out from the run itself, so other reads do not postpone
    /// it, and once `now` has reached it there is none until a new run starts. nil also when the estimate would expire first.
    /// `now`: when the refresh behind `frame` started; a read that began before the due time does not count as that read.
    public static func nextConfirmation(in frame: AssessmentFrame, now: Date, policy: ForecastPolicy = .current) -> Date? {
        frame.limits.compactMap { limit -> Date? in
            let decision = limit.decision
            guard decision.severity == .watch, decision.cause == .checking,
                  let since = decision.state.candidateSince, let validUntil = decision.state.candidateValidUntil else { return nil }
            let due = since.addingTimeInterval(policy.confirmationDelay)
            guard due > now, validUntil >= due.addingTimeInterval(policy.confirmationMargin) else { return nil }
            return due
        }.min()
    }

    /// The decision as it stands at `now` (§4.1.4): stale, past reset or failed leaves live ranking; an expired
    /// estimate no longer counts as predicted risk. Measured headroom and reached hold until stale or reset.
    public static func effective(_ decision: RiskDecision, reading: LimitReading, estimate: Projection?, now: Date)
        -> (severity: Severity?, reason: PauseReason?, cause: WatchCause?) {
        if reading.failed { return (nil, .failed, nil) }
        // A measurement from the future (§4.1.2): beyond 2 min quarantined; within, predictions wait for the clock.
        if reading.measuredAt.timeIntervalSince(now) > 120 { return (nil, .clockMismatch, nil) }
        if now >= reading.staleAt { return (nil, .stale, nil) }
        if let reset = reading.reset, now >= reset { return (nil, .awaitingReset, nil) }
        guard let severity = decision.severity else { return (nil, decision.reason, nil) }
        if severity == .reached { return (severity, nil, nil) }
        if now < reading.measuredAt {
            return reading.used >= reading.headroomFrom ? (.watch, nil, .headroom) : (.uncertain, nil, nil)
        }
        if let estimate, now >= estimate.validUntil {
            return reading.used >= reading.headroomFrom ? (.watch, nil, .headroom) : (.uncertain, .expired, nil)
        }
        return (severity, decision.reason, decision.cause)
    }
}
