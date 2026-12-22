import Foundation

/// Local switch for the proposed assessment (Docs/redesign-astra-6.3.md §4–5, phases B2–B3): when on, a host runs
/// `RateEstimator` and `RiskPolicy` on every new measurement, and the panel, dashboard and widgets draw that frame;
/// off, they draw today's forecast through the same presentation (`AssessmentEngine.legacy`), so estimator and
/// renderer always switch as a pair. On unless set to false (phase E1); never synced.
public enum AssessmentFeature {
    public static let candidatePolicyKey = "assessmentCandidatePolicy"

    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: candidatePolicyKey) as? Bool ?? true
    }
}

/// Identity of one limit across devices (§5.1): the publishing Mac, the provider instance and the namespaced source
/// (a window's history key suffix, or `credit:<id>`). Ordered for deterministic ties.
public struct LimitID: Hashable, Codable, Sendable, Comparable {
    public var deviceID: String
    public var instanceID: String
    public var sourceID: String

    public init(deviceID: String, instanceID: String, sourceID: String) {
        self.deviceID = deviceID; self.instanceID = instanceID; self.sourceID = sourceID
    }

    public static func < (lhs: LimitID, rhs: LimitID) -> Bool {
        (lhs.deviceID, lhs.instanceID, lhs.sourceID) < (rhs.deviceID, rhs.instanceID, rhs.sourceID)
    }
}

/// One limit at one measurement: what was measured, the evidence and the decision. Immutable; `display(at:)` applies
/// the clock.
public struct LimitAssessment: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable { case window, budget }

    public var id: LimitID
    public var provider: ProviderID
    /// "Codex · Weekly".
    public var title: String
    /// `LimitSelection.windowKeys` of the window (its id, unless windows share it), or `LimitSelection.budgetKey` of the
    /// credit id: the key of this limit among picks, cards, focus and menu bar choices. Equal to `id.sourceID`.
    public var sourceKey: String
    public var kind: Kind
    /// A breakdown the provider marks minor (Cursor Auto): ranked only once it is likely or reached.
    public var isBreakdown: Bool
    public var reading: LimitReading
    /// Pace frozen at the measurement.
    public var pace: UsagePace?
    public var evidence: Evidence?
    public var decision: RiskDecision

    /// A budget's currency and cap (§4.7 unit/cap fingerprint); nil for a window.
    public var unit: String?
    public var cap: Double?
    /// The window's promotional multiplier (`UsageWindow.boostMultiplier`).
    public var boostMultiplier: Double?

    public var used: Double { reading.used }
}

/// Every limit of one host at one evaluation, plus the risk states to persist. Only `AssessmentEngine.ingest` makes
/// one; the clock only enters through `display(at:)`.
public struct AssessmentFrame: Sendable, Hashable {
    public var limits: [LimitAssessment]
    /// Next risk state per limit; the caller commits it once.
    public var states: [LimitID: RiskState]
    /// Shown instances whose read failed with nothing cached: no limit to assess, but never "all clear" (§4.5
    /// "provider-only failures").
    public var unreadInstances: [String]
    /// "<instance>/<source>" of optional sources a snapshot names without a usable reading (a bucket with no value or
    /// an invalid one): no limit to assess, but counted as unavailable, so a partial reading is never "all clear".
    public var missingSources: [String]

    public init(limits: [LimitAssessment], states: [LimitID: RiskState], unreadInstances: [String] = [],
                missingSources: [String] = []) {
        self.limits = limits; self.states = states; self.unreadInstances = unreadInstances; self.missingSources = missingSources
    }

    public func display(at now: Date) -> DisplayFrame { DisplayFrame(frame: self, now: now) }
}

/// One provider instance's measurement as the engine takes it.
public struct MeasurementInput: Sendable {
    public var snapshot: UsageSnapshot
    /// "Codex", "Claude Code · Work": prefixes limit titles.
    public var name: String
    /// The last read failed and `snapshot` is the cached one.
    public var failed: Bool
    public var staleAt: Date

    public init(snapshot: UsageSnapshot, name: String, failed: Bool, staleAt: Date) {
        self.snapshot = snapshot; self.name = name; self.failed = failed; self.staleAt = staleAt
    }
}

/// Builds frames from measurements (§5.1 `ingest`). Pure: the history, previous states and calendar come in, the
/// frame and the states to persist come out.
public enum AssessmentEngine {
    /// `unread`: shown instances whose read failed without any cached snapshot.
    public static func ingest(_ inputs: [MeasurementInput], unread: [String] = [], deviceID: String, history: UsageHistory,
                              previous: [LimitID: RiskState], policy: ForecastPolicy = .current,
                              calendar: Calendar = .current) -> AssessmentFrame {
        assess(inputs, unread: unread, deviceID: deviceID, previous: previous, policy: policy, calendar: calendar) { _, key, input in
            var rate = input
            rate.brokenAt = history.unexplainedBreak(for: key)
            return RateEstimator.evidence(for: rate, history: history.samples[key] ?? [], policy: policy)
        }
    }

    /// The frame without the phase-B switches (no revised history): today's forecast and pace through the same
    /// presentation, so the panel draws one way either way. Rebuilt at each viewing instant, never persisted. Legacy
    /// evidence gives no predictive red (§5.3): no confirmation, an early crossing stays at Watch. Budgets get no estimate.
    public static func legacy(_ inputs: [MeasurementInput], unread: [String] = [], deviceID: String,
                              calendar: Calendar = .current,
                              forecast: (MeasurementInput, UsageWindow) -> UsageForecast?) -> AssessmentFrame {
        assess(inputs, unread: unread, deviceID: deviceID, previous: [:], policy: .current, calendar: calendar) { measurement, _, rate in
            guard let window = measurement.window, let f = forecast(measurement.input, window) else { return nil }
            return Evidence(legacy: f, rate: rate)
        }
    }

    /// One limit to estimate: the measurement it belongs to, and its window (nil for a budget).
    struct Source {
        var input: MeasurementInput
        var window: UsageWindow?
    }

    /// Shared by `ingest` and `legacy`: everything but where the evidence comes from (`evidence(source, historyKey, rate)`).
    static func assess(_ inputs: [MeasurementInput], unread: [String], deviceID: String, previous: [LimitID: RiskState],
                       policy: ForecastPolicy, calendar: Calendar,
                       evidence estimate: (Source, String, RateInput) -> Evidence?) -> AssessmentFrame {
        var limits: [LimitAssessment] = []
        var states: [LimitID: RiskState] = [:]
        for input in inputs {
            let snapshot = input.snapshot
            let t = snapshot.fetchedAt
            let alert = snapshot.alertWindows.isEmpty ? snapshot.windows : snapshot.alertWindows
            let titles = LimitSelection.windowTitles(snapshot)
            for (index, (window, key)) in zip(snapshot.windows, UsageHistory.keys(for: snapshot)).enumerated() {
                let id = LimitID(deviceID: deviceID, instanceID: snapshot.instanceID,
                                 sourceID: String(key.dropFirst(snapshot.instanceID.count + 1)))
                let isBreakdown = !alert.contains(window)
                let rate = RateInput(window: window, measuredAt: t, staleAt: input.staleAt, calendar: calendar)
                // A start inferred for a window of unknown length is no start: no pace, no length-based rule (§4.1.1).
                let start = rate.origin == .unknown ? nil : rate.start
                let reading = LimitReading(used: window.usedPercent, measuredAt: t, start: start, reset: window.resetsAt,
                                           staleAt: input.staleAt, failed: input.failed, isCap: true,
                                           cycleIdentity: Self.identity(account: snapshot.account), thresholds: window.thresholds)
                // No estimate from a failed read or a stale one, however recent its cached data (§4.1.3).
                let evidence = input.failed || t >= input.staleAt ? nil
                    : estimate(Source(input: input, window: window), key, rate)
                let decision = RiskPolicy.decide(reading, evidence: evidence, previous: previous[id], policy: policy)
                states[id] = decision.state
                // Pace only for a known start, and not in the first five minutes ("Just reset", §4.2).
                let pace = start.flatMap { t.timeIntervalSince($0) >= 300 ? window.pace(now: t, calendar: calendar) : nil }
                limits.append(LimitAssessment(id: id, provider: snapshot.provider, title: "\(input.name) · \(titles[index])",
                                              sourceKey: id.sourceID, kind: .window, isBreakdown: isBreakdown, reading: reading,
                                              pace: pace, evidence: evidence, decision: decision,
                                              boostMultiplier: window.boostMultiplier))
            }
            for (line, percent) in UsageHistory.creditSeries(of: snapshot) where line.role == nil || line.role == .cappedBudget {
                let cycle = Self.cycle(of: line, in: snapshot, calendar: calendar)
                let id = LimitID(deviceID: deviceID, instanceID: snapshot.instanceID, sourceID: LimitSelection.budgetKey(line.id))
                let reading = LimitReading(used: percent, measuredAt: t, start: cycle?.start, reset: line.resetsAt, staleAt: input.staleAt,
                                           failed: input.failed, isCap: true,
                                           cycleIdentity: Self.identity(account: snapshot.account, cap: line.limit, unit: line.currency))
                let key = UsageHistory.creditKey(instanceID: snapshot.instanceID, creditID: line.id)
                let evidence = input.failed || t >= input.staleAt ? nil
                    : RateInput(credits: line, measuredAt: t, start: cycle?.start, origin: cycle?.origin ?? .unknown, staleAt: input.staleAt)
                        .flatMap { estimate(Source(input: input, window: nil), key, $0) }
                let decision = RiskPolicy.decide(reading, evidence: evidence, previous: previous[id], policy: policy)
                states[id] = decision.state
                limits.append(LimitAssessment(id: id, provider: snapshot.provider, title: "\(input.name) · \(line.title)",
                                              sourceKey: LimitSelection.budgetKey(line.id), kind: .budget, isBreakdown: false, reading: reading,
                                              pace: Self.pace(used: percent, start: cycle?.start, reset: line.resetsAt, at: t),
                                              evidence: evidence, decision: decision, unit: line.currency, cap: line.limit))
            }
        }
        return AssessmentFrame(limits: limits, states: states, unreadInstances: unread.sorted(),
                               missingSources: missingSources(inputs.map(\.snapshot)))
    }

    /// Sources marked unavailable or invalid that have no reading of their own in the snapshot (see `missingSources`).
    public static func missingSources(_ snapshots: [UsageSnapshot]) -> [String] {
        snapshots.flatMap { snapshot in
            (snapshot.sourceAvailability ?? [:]).filter { key, value in
                (value == .unavailable || value == .invalid)
                    && !snapshot.windows.contains { $0.id == key } && !snapshot.credits.contains { $0.id == key }
            }.keys.map { "\(snapshot.instanceID)/\($0)" }
        }.sorted()
    }

    /// §4.2 pace of a budget whose cycle start is known, from the fifth minute on (as for windows).
    static func pace(used: Double, start: Date?, reset: Date?, at t: Date) -> UsagePace? {
        guard UsagePace.measurable(used), let start, let reset, t.timeIntervalSince(start) >= 300, t < reset else { return nil }
        let length = reset.timeIntervalSince(start)
        guard length > 0 else { return nil }
        let expected = min(max(t.timeIntervalSince(start) / length, 0), 1) * 100
        return UsagePace(elapsedFraction: expected / 100, expectedPercent: expected, deltaPercent: used - expected)
    }

    /// Login, cap and unit of a cycle, for `LimitReading.cycleIdentity`.
    static func identity(account: String?, cap: Double? = nil, unit: String? = nil) -> String {
        [account ?? "-", cap.map { "\($0)" } ?? "-", unit ?? "-"].joined(separator: "|")
    }

    /// A budget's cycle start: the start of a window in the same snapshot that resets with it (within 1 s), e.g.
    /// Cursor's on-demand cap and its plan month. Credit lines carry no length of their own; without such a window
    /// the start stays unknown and the budget pauses as `missingStart`.
    static func cycle(of line: UsageCredits, in snapshot: UsageSnapshot,
                      calendar: Calendar) -> (start: Date, origin: DurationOrigin?)? {
        guard let reset = line.resetsAt else { return nil }
        for window in snapshot.windows {
            guard let windowReset = window.resetsAt, abs(windowReset.timeIntervalSince(reset)) <= 1 else { continue }
            let input = RateInput(window: window, measuredAt: snapshot.fetchedAt, calendar: calendar)
            if input.origin != .unknown, let start = input.start { return (start, input.origin) }
        }
        return nil
    }
}

extension Evidence {
    /// Today's forecast in the new shape, valid until the measurement's stale deadline or the reset. A window-average
    /// forecast is that average, moderate confidence. A last-hour one is the recent rate, weighted as a blend (today's
    /// forecaster uses the trailing hour while it rises, else the average), low confidence, with the window average from
    /// the measured start beside it; it has no sample count to show. `jumpCapsSeverity` keeps it from ever confirming.
    init(legacy f: UsageForecast, rate: RateInput) {
        let recent = f.basis == .recent
        let hours = rate.start.map { rate.measuredAt.timeIntervalSince($0) / 3_600 } ?? 0
        let average = rate.origin != .unknown && hours > 0 ? rate.used / hours : nil
        self.init(baselinePerHour: recent ? average : f.ratePerHour, recentPerHour: recent ? f.ratePerHour : nil,
                  recentSpan: recent ? 3_600 : 0, sampleCount: 0, recentWeight: recent ? 1 : 0,
                  confidence: recent ? .low : .moderate, reason: nil, risingIntervals: 0,
                  estimate: Projection(projectedPercent: f.projectedPercent, crossing: f.runsOutAt,
                                       validUntil: min(rate.staleAt ?? f.resetsAt, f.resetsAt)),
                  scenario: nil, baselineCrossing: nil, jumpCapsSeverity: true)
    }
}

extension DisplayFrame.Entry {
    /// `limit` with the clock applied at `now`: expiry, staleness, reset and a measurement from the future. Views that
    /// keep an entry on screen rebuild it at each tick, so a frozen severity or crossing never outlives its estimate.
    public init(_ limit: LimitAssessment, at now: Date) {
        let estimate = limit.evidence?.estimate
        let effective = RiskPolicy.effective(limit.decision, reading: limit.reading, estimate: estimate, now: now)
        // A time only while the estimate is valid and the clock has caught up with the measurement (§4.1.2, §4.1.4).
        let live = effective.severity != nil && now >= limit.reading.measuredAt && estimate.map { now < $0.validUntil } == true
        self.init(limit: limit, severity: effective.severity, reason: effective.reason, cause: effective.cause,
                  crossing: live ? estimate?.crossing : nil)
    }
}

/// A frame at a viewing instant: expiry applied, ranked, counted. No history writes, no confirmation.
public struct DisplayFrame: Sendable, Hashable {
    public struct Entry: Sendable, Hashable, Identifiable {
        public var limit: LimitAssessment
        /// nil: outside live ranking, see `reason`.
        public var severity: Severity?
        public var reason: PauseReason?
        public var cause: WatchCause?
        /// The central crossing while the estimate is still valid.
        public var crossing: Date?
        public var id: LimitID { limit.id }
    }

    public enum Headline: Sendable, Hashable {
        /// Something reached or likely.
        case mostAtRisk
        case watch
        /// Ordinary estimates only.
        case closestLimit
        /// Only gaps: unavailable or uncertain.
        case checkReadings
    }

    public var now: Date
    /// Live limits, worst first. Breakdowns appear only when likely or reached.
    public var ranked: [Entry]
    /// Failed, stale or past reset, by identity.
    public var unavailable: [Entry]
    /// Instances whose read failed with nothing cached, counted as unavailable.
    public var unreadInstances: [String]
    /// Optional sources without a reading (`AssessmentFrame.missingSources`), counted as unavailable.
    public var missingSources: [String]

    init(frame: AssessmentFrame, now: Date) {
        self.now = now
        unreadInstances = frame.unreadInstances
        missingSources = frame.missingSources
        var live: [Entry] = [], paused: [Entry] = []
        for limit in frame.limits {
            let entry = Entry(limit, at: now)
            guard let severity = entry.severity else {
                if !limit.isBreakdown { paused.append(entry) }
                continue
            }
            if limit.isBreakdown, severity < .likely { continue }
            live.append(entry)
        }
        ranked = live.sorted(by: Self.outranks)
        unavailable = paused.sorted { $0.id < $1.id }
    }

    /// §4.5 ranking. No clock inside: ties end on the stable identity, unknown dates sort last.
    static func outranks(_ a: Entry, _ b: Entry) -> Bool {
        let sa = a.severity ?? .uncertain, sb = b.severity ?? .uncertain
        if sa != sb { return sa > sb }
        func earlier(_ x: Date?, _ y: Date?) -> Bool? {
            switch (x, y) {
            case let (x?, y?): return x == y ? nil : x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return nil
            }
        }
        switch sa {
        case .likely:
            if let first = earlier(a.crossing, b.crossing) { return first }
            if a.limit.used != b.limit.used { return a.limit.used > b.limit.used }
        case .reached:
            // The longer known wait for reset first; unknown last.
            switch (a.limit.reading.reset, b.limit.reading.reset) {
            case let (x?, y?) where x != y: return x > y
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
        case .watch:
            if let first = earlier(a.crossing, b.crossing) { return first }
        default: break
        }
        if a.limit.used != b.limit.used { return a.limit.used > b.limit.used }
        if let sooner = earlier(a.limit.reading.reset, b.limit.reading.reset) { return sooner }
        return a.id < b.id
    }

    public struct Counts: Sendable, Hashable {
        public var reached = 0, likely = 0, watch = 0, within = 0, uncertain = 0, unavailable = 0
    }

    /// Each distinct limit once: live by severity, the rest as unavailable.
    public var counts: Counts {
        var c = Counts()
        for entry in ranked {
            switch entry.severity {
            case .reached?: c.reached += 1
            case .likely?: c.likely += 1
            case .watch?: c.watch += 1
            case .within?: c.within += 1
            case .uncertain?, nil: c.uncertain += 1
            }
        }
        c.unavailable = unavailable.count + unreadInstances.count + missingSources.count
        return c
    }

    /// iOS badge: reached plus likely.
    public var urgentCount: Int { counts.reached + counts.likely }

    /// Every applicable limit current and within its estimate.
    public var allClear: Bool {
        let c = counts
        return c.within > 0 && c.reached + c.likely + c.watch + c.uncertain + c.unavailable == 0
    }

    public var headline: Headline? {
        guard let top = ranked.first else { return counts.unavailable == 0 ? nil : .checkReadings }
        switch top.severity {
        case .reached?, .likely?: return .mostAtRisk
        case .watch?: return .watch
        case .within?: return .closestLimit
        default: return .checkReadings
        }
    }

    /// "1 reached · 1 at risk · 2 watching · 1 unknown"; "3 within estimate" when that is all.
    public var statusLabel: String {
        let c = counts
        var parts: [String] = []
        if c.reached > 0 { parts.append("\(c.reached) reached") }
        if c.likely > 0 { parts.append("\(c.likely) at risk") }
        if c.watch > 0 { parts.append("\(c.watch) watching") }
        let unknown = c.uncertain + c.unavailable
        if unknown > 0 { parts.append("\(unknown) unknown") }
        if parts.isEmpty { return c.within == 1 ? "1 within estimate" : "\(c.within) within estimate" }
        return parts.joined(separator: " · ")
    }

    /// The first `count` ranked limits and how many more there are; ranked before truncating.
    public func top(_ count: Int) -> (shown: [Entry], overflow: Int) {
        let shown = Array(ranked.prefix(max(0, count)))
        return (shown, ranked.count - shown.count)
    }

    /// The summary for a placement: nil when hidden. Inline warnings and notifications do not depend on it.
    public func summary(placement: RiskSummaryPlacement) -> (headline: Headline, top: Entry?, label: String)? {
        guard placement != .hidden, let headline else { return nil }
        return (headline, ranked.first, statusLabel)
    }

    /// The iOS badge for a placement: hidden removes it.
    public func badge(placement: RiskSummaryPlacement) -> Int? {
        placement == .hidden ? nil : urgentCount
    }
}
