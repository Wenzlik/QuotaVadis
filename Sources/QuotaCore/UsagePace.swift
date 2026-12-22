import Foundation

public extension UsageWindow {
    /// Nominal length of the rolling window: `windowSeconds` when reported, otherwise derived from `kind`.
    func windowLength(calendar: Calendar = .current) -> TimeInterval? {
        if let windowSeconds, windowSeconds > 0 { return windowSeconds }
        switch kind {
        case .session: return 5 * 3600
        case .weekly: return 7 * 86400
        case .monthly:
            guard let resetsAt else { return 30 * 86400 }
            return calendar.date(byAdding: .month, value: -1, to: resetsAt).map { resetsAt.timeIntervalSince($0) } ?? 30 * 86400
        case .model, .credits: return nil
        }
    }

    /// Start of the current window (`resetsAt - windowLength`), nil when either is unknown.
    func windowStart(calendar: Calendar = .current) -> Date? {
        guard let resetsAt, let length = windowLength(calendar: calendar) else { return nil }
        return resetsAt.addingTimeInterval(-length)
    }

    /// Pace vs even consumption over the window. Nil when the window is not active or has no measurable length.
    func pace(now: Date = .now, calendar: Calendar = .current) -> UsagePace? {
        guard UsagePace.measurable(usedPercent), let resetsAt, let start = windowStart(calendar: calendar), now >= start, now < resetsAt else { return nil }
        let length = resetsAt.timeIntervalSince(start)
        guard length > 0 else { return nil }
        let elapsedFraction = min(max((now.timeIntervalSince(start) / length), 0), 1)
        let expectedPercent = elapsedFraction * 100
        let deltaPercent = usedPercent - expectedPercent
        return UsagePace(elapsedFraction: elapsedFraction, expectedPercent: expectedPercent, deltaPercent: deltaPercent)
    }
}

/// Result of `UsageWindow.pace(now:calendar:)`.
public struct UsagePace: Sendable, Hashable {
    public var elapsedFraction: Double
    public var expectedPercent: Double
    public var deltaPercent: Double

    public init(elapsedFraction: Double, expectedPercent: Double, deltaPercent: Double) {
        self.elapsedFraction = elapsedFraction
        self.expectedPercent = expectedPercent
        self.deltaPercent = deltaPercent
    }

    /// A reading pace can describe: finite and within the estimator's range, so every label stays a whole number.
    static func measurable(_ used: Double) -> Bool { used.isFinite && used >= 0 && used <= RateEstimator.maxPercent }

    public enum Status: Sendable, Hashable {
        case onPace, under, over
    }

    public var status: Status {
        if abs(deltaPercent) < 3 { return .onPace }
        return deltaPercent < 0 ? .under : .over
    }

    public var label: String {
        switch status {
        case .onPace: return "on pace"
        case .under: return "\(Int(abs(deltaPercent).rounded()))% under pace"
        case .over: return "\(Int(abs(deltaPercent).rounded()))% over pace"
        }
    }

    /// The proposed wording (§4.2): "Near even" inside the 3-point deadband, otherwise "N pts above/below even" —
    /// percentage points, not a percent. Not shown by the views until phase C.
    public var evenLabel: String {
        guard status != .onPace else { return "Near even" }
        return "\(Int(abs(deltaPercent).rounded())) pts \(deltaPercent < 0 ? "below" : "above") even"
    }

    /// How far into the window `now` is: "Now: 3h 13m of 5h", or "Now: day 1 of 7" from two days up. nil outside the
    /// window or without both boundaries, so any provider with a known window length has one.
    public static func elapsedLabel(start: Date?, reset: Date?, now: Date) -> String? {
        guard let start, let reset, start < reset, now >= start, now < reset else { return nil }
        let length = reset.timeIntervalSince(start), elapsed = now.timeIntervalSince(start)
        if length >= 2 * 86_400 {
            let days = Int((length / 86_400).rounded())
            return "Now: day \(min(Int(elapsed / 86_400) + 1, days)) of \(days)"
        }
        func span(_ minutes: Int) -> String {
            let (h, m) = (minutes / 60, minutes % 60)
            return h == 0 ? "\(m)m" : m == 0 ? "\(h)h" : "\(h)h \(m)m"
        }
        return "Now: \(span(Int(elapsed / 60))) of \(span(max(1, Int((length / 60).rounded()))))"
    }

    /// Tooltip for `label`: "9% over pace: you've used 97%, an even pace would be 88% by now (window elapsed 88%). …".
    /// Each number is the real value rounded on its own (used% as the bar shows it, the even pace where the marker
    /// sits), so used minus even pace may differ by a point from the label's rounded delta.
    public var explanation: String {
        let used = Int((expectedPercent + deltaPercent).rounded())
        let even = min(max(Int(expectedPercent.rounded()), 0), 100)
        let elapsed = min(max(Int((elapsedFraction * 100).rounded()), 0), 100)
        let facts = "you've used \(used)%, an even pace would be \(even)% by now (window elapsed \(elapsed)%)"
        let marker = "The marker on the bar shows the even pace."
        switch status {
        case .onPace: return "On pace: \(facts); within 3 points counts as on pace. \(marker)"
        case .under, .over: return "\(label): \(facts). \(marker)"
        }
    }
}

public extension RateInput {
    /// A window as measured at `measuredAt`. The start comes from the window's length; its provenance from the
    /// mapper's `durationOrigin`, or for older payloads from how the length was found (reported seconds, the
    /// documented 5 h / 7 d contracts, a calendar month back, nothing for model windows).
    init(window: UsageWindow, measuredAt: Date, staleAt: Date? = nil, calendar: Calendar = .current) {
        // A reported length of zero or less (an older Mac's Codex payload) is invalid: the kind's fallback is not the
        // provider's (§4.1.2 "nonpositive length").
        let invalidLength = window.windowSeconds.map { $0 <= 0 } ?? false
        let origin: DurationOrigin = window.durationOrigin.map { $0 == .reported && invalidLength ? .unknown : $0 } ?? {
            if let seconds = window.windowSeconds { if seconds > 0 { return .reported }; return .unknown }
            switch window.kind {
            case .session, .weekly: return .providerContract
            case .monthly: return .calendarEstimate
            case .model, .credits: return .unknown
            }
        }()
        self.init(used: window.usedPercent, measuredAt: measuredAt, start: window.windowStart(calendar: calendar),
                  reset: window.resetsAt, origin: origin, staleAt: staleAt)
    }

    /// A capped amount (§4.7): percent of cap, with one native increment (a cent, or one credit) as the resolution.
    /// Credit lines carry no length, so the cycle start is the caller's.
    init?(credits: UsageCredits, measuredAt: Date, start: Date?, origin: DurationOrigin? = nil, staleAt: Date? = nil) {
        guard let percent = credits.usedPercent, let cap = credits.limit else { return nil }
        let increment = credits.isCredits ? 1 : 0.01
        self.init(used: percent, measuredAt: measuredAt, start: start, reset: credits.resetsAt, origin: origin,
                  resolution: increment / cap * 100, staleAt: staleAt)
    }
}

public extension RateEstimator {
    /// The proposed estimator for one window and the samples a host kept for it (phase B2: in memory only, beside
    /// `UsageForecaster`).
    static func evidence(window: UsageWindow, samples: [UsageSample], measuredAt: Date, staleAt: Date? = nil,
                         calendar: Calendar = .current, policy: ForecastPolicy = .current) -> Evidence? {
        evidence(for: RateInput(window: window, measuredAt: measuredAt, staleAt: staleAt, calendar: calendar),
                 history: samples, policy: policy)
    }
}

/// One measured usage sample.
public struct UsageSample: Codable, Sendable, Hashable {
    public var at: Date
    public var percent: Double
    public init(at: Date, percent: Double) {
        self.at = at
        self.percent = percent
    }
}

/// Forecast of usage at window reset.
public struct UsageForecast: Sendable, Hashable {
    public enum Risk: Int, Sendable, Comparable {
        case safe, watch, atRisk, exhausted
        // Comparable is not synthesized for raw-value enums (SE-0266): order by severity explicitly.
        public static func < (lhs: Risk, rhs: Risk) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public enum Basis: Sendable, Hashable {
        case recent, windowAverage
    }

    /// Projected used% at reset (not clamped above 100, >= current used).
    public var projectedPercent: Double
    /// When 100% is reached before the reset; nil if it fits.
    public var runsOutAt: Date?
    public var resetsAt: Date
    /// Percentage points per hour, >= 0.
    public var ratePerHour: Double
    public var basis: Basis
    public var risk: Risk

    public init(projectedPercent: Double, runsOutAt: Date?, resetsAt: Date, ratePerHour: Double, basis: Basis, risk: Risk) {
        self.projectedPercent = projectedPercent
        self.runsOutAt = runsOutAt
        self.resetsAt = resetsAt
        self.ratePerHour = ratePerHour
        self.basis = basis
        self.risk = risk
    }

    public func label(now: Date = .now, calendar: Calendar = .current, locale: Locale = AppLocale.current) -> String {
        if risk == .exhausted { return "limit reached" }
        if let runsOutAt {
            let gap = Self.shortDuration(resetsAt.timeIntervalSince(runsOutAt))
            return "runs out at \(runsOutAt.resetClockLabel(now: now, calendar: calendar, locale: locale)) · \(gap) before reset"
        }
        return "fits, ends at ~\(Int(min(projectedPercent, 100).rounded()))%"
    }

    /// Shown instead of a projection when `UsageForecaster` returns nil for an active window.
    public static let notEnoughDataLabel = "forecast: not enough data yet"

    /// Card-width variant: "runs out Sun 10:47" without the gap to the reset; `label` goes in the tooltip.
    public func compactLabel(now: Date = .now, calendar: Calendar = .current, locale: Locale = AppLocale.current) -> String {
        guard risk != .exhausted, let runsOutAt else { return label(now: now, calendar: calendar, locale: locale) }
        return "runs out \(runsOutAt.resetClockLabel(now: now, calendar: calendar, locale: locale))"
    }

    private static func shortDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        guard total > 0 else { return "1 min" }
        let days = total / 86400
        let hours = (total % 86400) / 3600
        let minutes = (total % 3600) / 60
        if days > 0 {
            return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
        }
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(max(minutes, 1)) min"
    }
}

public extension UsageForecast.Risk {
    /// The one rule for bar, percentage and headline colour and for "most at risk" ranking: the forecast's
    /// risk when there is one, otherwise the usage level (ok → safe, warning → watch, critical → at risk).
    init(usedPercent: Double, forecast: UsageForecast?, thresholds: UsageThresholds? = nil) {
        if let forecast { self = forecast.risk; return }
        if usedPercent >= 100 { self = .exhausted; return }
        switch UsageLevel(usedPercent, thresholds: thresholds) {
        case .ok: self = .safe
        case .warning: self = .watch
        case .critical: self = .atRisk
        }
    }
}

/// One limit (window or capped spend) as the panel header sees it.
public struct RiskItem: Sendable, Hashable {
    public var title: String
    public var usedPercent: Double
    public var resetsAt: Date?
    public var risk: UsageForecast.Risk
    /// Forecast label for a window, "$1.04 / $1.00" for spend.
    public var detail: String?
    /// A window that should have a forecast but has none (not enough data, stale measurement): its risk is
    /// only the usage level, so it must not count as "on track".
    public var missingForecast: Bool

    public init(title: String, usedPercent: Double, resetsAt: Date?, risk: UsageForecast.Risk, detail: String? = nil,
                missingForecast: Bool = false) {
        self.title = title; self.usedPercent = usedPercent; self.resetsAt = resetsAt; self.risk = risk; self.detail = detail
        self.missingForecast = missingForecast
    }

    /// One provider's limits for the summary: every alert window by its forecast risk (usage level without one),
    /// plus spend already at or past its cap. Spend that mirrors a window (Cursor's included usage) is that window,
    /// not a second limit. `name` prefixes each title ("Codex · Weekly").
    public static func items(for snapshot: UsageSnapshot, name: String, now: Date = .now,
                             forecast: (UsageWindow) -> UsageForecast?) -> [RiskItem] {
        var items: [RiskItem] = []
        let alert = snapshot.alertWindows.isEmpty ? snapshot.windows : snapshot.alertWindows
        for window in snapshot.windows {
            let projection = forecast(window)
            let risk = UsageForecast.Risk(usedPercent: window.usedPercent, forecast: projection, thresholds: window.thresholds)
            // A minor sub-window (Cursor Auto just under the total) still counts once it runs out before its reset.
            guard alert.contains(where: { $0.id == window.id }) || risk >= .atRisk else { continue }
            items.append(RiskItem(title: "\(name) · \(window.title)", usedPercent: window.usedPercent, resetsAt: window.resetsAt,
                                  risk: risk, detail: projection?.label(now: now) ?? UsageForecast.notEnoughDataLabel,
                                  missingForecast: projection == nil))
        }
        // ponytail: only spend already over its cap counts; a "likely over budget" projection needs spend history.
        for credits in snapshot.credits where credits.isOverLimit && !snapshot.windows.contains(where: { $0.id == credits.id }) {
            let percent = credits.usedPercent ?? 100
            items.append(RiskItem(title: "\(name) · \(credits.title)", usedPercent: percent, resetsAt: credits.resetsAt,
                                  risk: UsageForecast.Risk(usedPercent: percent, forecast: nil), detail: credits.valueLabel()))
        }
        return items
    }

    /// Header order: worse risk first, then higher usage, then the sooner reset.
    public func outranks(_ other: RiskItem) -> Bool {
        if risk != other.risk { return risk > other.risk }
        if usedPercent != other.usedPercent { return usedPercent > other.usedPercent }
        return (resetsAt ?? .distantFuture) < (other.resetsAt ?? .distantFuture)
    }
}

/// "N limits at risk" plus the single most threatened limit; nil without any limit.
public struct RiskSummary: Sendable, Hashable {
    public var atRiskCount: Int
    public var limitCount: Int
    /// Limits below "at risk" whose forecast is unknown.
    public var noForecastCount: Int
    public var top: RiskItem

    public init?(items: [RiskItem]) {
        guard var top = items.first else { return nil }
        for item in items.dropFirst() where item.outranks(top) { top = item }
        self.top = top
        limitCount = items.count
        atRiskCount = items.filter { $0.risk >= .atRisk }.count
        noForecastCount = items.filter { $0.risk < .atRisk && $0.missingForecast }.count
    }

    /// True only when every limit has a forecast and none is at risk.
    public var allOnTrack: Bool { atRiskCount == 0 && noForecastCount == 0 }

    /// "2 limits at risk", "All 3 limits on track", or with unknown forecasts "2 on track · 1 without forecast".
    public var statusLabel: String {
        if atRiskCount > 0 { return atRiskCount == 1 ? "1 limit at risk" : "\(atRiskCount) limits at risk" }
        if noForecastCount == 0 { return "All \(limitCount) limits on track" }
        let onTrack = limitCount - noForecastCount
        let unknown = noForecastCount == 1 ? "1 limit without forecast" : "\(noForecastCount) limits without forecast"
        return onTrack == 0 ? unknown : "\(onTrack) on track · \(unknown)"
    }
}

/// Where the panel shows the "Most at risk / Closest limit" summary. Raw values are stored in UserDefaults.
public enum RiskSummaryPlacement: String, CaseIterable, Sendable {
    case bottom, top, hidden

    /// Stored value, or `.bottom` when missing or unknown.
    public init(storedValue: String?) {
        self = storedValue.flatMap(Self.init(rawValue:)) ?? .bottom
    }
}

public enum UsageForecaster {
    /// `measuredAt` is when `window.usedPercent` was measured (the snapshot's `fetchedAt`); nil means `now`.
    /// A measurement older than `staleAfter` (refreshes failing) is not current usage: no projection.
    public static func forecast(window: UsageWindow, samples: [UsageSample], now: Date = .now, measuredAt: Date? = nil,
                                staleAfter: TimeInterval = ProviderSyncStatus.minimumStaleAfter,
                                recentInterval: TimeInterval = 3600, calendar: Calendar = .current) -> UsageForecast? {
        guard let reset = window.resetsAt, reset > now else { return nil }
        let used = window.usedPercent

        // Same boundary as `ProviderSyncStatus.freshness`: at the deadline itself the reading is stale. A stale 100% is
        // "last measured at 100%", not a live "exhausted" (§4.1.4): no forecast either.
        if let measuredAt, now.timeIntervalSince(measuredAt) >= staleAfter { return nil }
        if used >= 100 {
            return UsageForecast(projectedPercent: used, runsOutAt: nil, resetsAt: reset, ratePerHour: 0, basis: .recent, risk: .exhausted)
        }
        // Everything below is "as of the measurement": the window average and the current sample belong to
        // `measuredAt`, not to the clock (a few refresh intervals at most, given the guard above).
        let asOf = min(measuredAt ?? now, now)

        let start = window.windowStart(calendar: calendar)

        // Relevant samples: at <= asOf, at >= start (when known), sorted ascending.
        // Samples from a previous window fall before `start` (resetsAt moved), so this is the primary reset detection.
        var relevant = samples.filter { sample in
            sample.at <= asOf && (start.map { $0 <= sample.at } ?? true)
        }.sorted { $0.at < $1.at }
        // Ensure a sample at `asOf` with the current used percent.
        if let last = relevant.last, last.at > asOf.addingTimeInterval(-1), abs(last.percent - used) < 0.01 {
            // already covered
        } else {
            relevant.append(UsageSample(at: asOf, percent: used))
        }

        // Fallback for windows without a known start: drop everything before the last reset-sized drop.
        var dropIndex = relevant.startIndex
        for i in relevant.indices where i > relevant.startIndex {
            if UsageForecaster.isReset(from: relevant[i - 1].percent, to: relevant[i].percent) {
                dropIndex = i
            }
        }
        relevant = Array(relevant[dropIndex...])

        // Recent rate over the last `recentInterval`.
        let recentCutoff = asOf.addingTimeInterval(-recentInterval)
        let recent = relevant.filter { $0.at >= recentCutoff }
        var rate: Double?
        var basis = UsageForecast.Basis.recent
        // A flat last hour (idle, or an integer provider that has not ticked) says nothing about the rest of the
        // window: projecting rate 0 would show the current value as the projection. Fall back to the window average.
        if recent.count >= 2, let first = recent.first, let last = recent.last, last.at.timeIntervalSince(first.at) >= 600 {
            let recentRate = (last.percent - first.percent) / last.at.timeIntervalSince(first.at)
            if recentRate > 0 { rate = recentRate }
        }
        if rate == nil, let start, asOf.timeIntervalSince(start) >= 300 {
            rate = max(0, used / asOf.timeIntervalSince(start))
            basis = .windowAverage
        }
        // Not enough data: no projection rather than the current value dressed up as one.
        guard let rate else { return nil }

        let remaining = reset.timeIntervalSince(asOf)
        let projected = used + rate * remaining
        var runsOutAt: Date?
        if rate > 0, projected >= 100 {
            let candidate = asOf.addingTimeInterval((100 - used) / rate)
            if candidate < reset { runsOutAt = candidate }
        }

        let risk: UsageForecast.Risk
        if runsOutAt != nil { risk = .atRisk }
        else if projected >= 85 { risk = .watch }
        else { risk = .safe }

        return UsageForecast(projectedPercent: projected, runsOutAt: runsOutAt, resetsAt: reset,
                             ratePerHour: rate * 3600, basis: basis, risk: risk)
    }

    /// A drop that means the window reset rather than rounding jitter: integer providers (Codex) can dip by
    /// one point at the same reset, so require more than 5 points, or a fall to ~0.
    static func isReset(from previous: Double, to current: Double) -> Bool {
        previous - current > 5 || (current < 1 && previous - current > 1)
    }
}

/// Lightweight local sample store persisted to disk.
public struct UsageHistory: Codable, Sendable, Hashable {
    public private(set) var samples: [String: [UsageSample]] = [:]
    /// Newest accepted measurement time per instance, so a replay is recognised even for a snapshot without windows
    /// (credits only). Optional: files written before it existed decode without it.
    private var measuredAt: [String: Date]?
    /// The newest accepted reading per instance, every window in order (`id=percent`). A replay is recognised by the
    /// whole reading, so two windows sharing an id (Codex primary and secondary without a length are both
    /// "session") cannot pass as a new reading. Optional: older files decode without it.
    private var lastReading: [String: [String]]?
    /// The credit lines of that reading (`id=used/limit`), so a balance going 10 → 9 within the stored second is a
    /// new reading, not a replay. Optional: files written before it decode without it, and then the windows decide.
    private var lastCredits: [String: [String]]?
    /// Revised acceptance (§4.3): the cycle each series was last recorded in, so a moved reset, a changed cap or unit
    /// or another login starts a new series instead of mixing two. Optional, written by revised acceptance and for
    /// same-id windows ranked by their reset.
    private var cycles: [String: SeriesCycle]?
    /// Unexplained breaks per series (§4.3, §4.7): a reset-sized drop with unchanged dates, or a cap or unit change
    /// within the cycle. Until the origin is known again (a new cycle) no start-based average is taken.
    private var breaks: [String: Date]?
    public init() {}

    /// What a series was measured against: its reset, for a capped amount its cap and unit, and the login.
    struct SeriesCycle: Codable, Sendable, Hashable {
        var resetsAt: Date?
        var cap: Double?
        var unit: String?
        /// The snapshot's account: another login never inherits a series (§4.3 "login generation").
        var account: String?

        /// The same reset, within two minutes (providers drift a little).
        func sameReset(_ previous: SeriesCycle) -> Bool {
            switch (resetsAt, previous.resetsAt) {
            case (nil, nil): return true
            case let (a?, b?): return abs(a.timeIntervalSince(b)) <= 120
            default: return false
            }
        }

        /// Same cycle: same reset, cap, unit and login.
        func continues(_ previous: SeriesCycle) -> Bool {
            sameReset(previous) && cap == previous.cap && unit == previous.unit && account == previous.account
        }
    }

    private static func reading(_ snapshot: UsageSnapshot) -> [String] {
        snapshot.windows.map { "\($0.id)=\($0.usedPercent)" }
    }

    private static func creditReading(_ snapshot: UsageSnapshot) -> [String] {
        snapshot.credits.map { "\($0.id)=\($0.used)/\($0.limit.map { "\($0)" } ?? "-")" }
    }

    public static func key(instanceID: String, windowID: String) -> String {
        "\(instanceID)/\(windowID)"
    }

    /// History key of each window, in order. A unique window id keeps its plain key (older files match it). An id
    /// repeated within one snapshot (Codex primary and secondary without a length both map to "session") is told apart
    /// by its reset, never by its position (§5.1: order is low trust): with every reset known and more than two minutes
    /// from the next, members are ranked by reset ("session#reset1of2", "session#reset2of2"). Otherwise the group cannot
    /// be told apart: each member gets a distinct key that never keeps history ("session#ambiguous1of2"). The group's
    /// size is part of the key, so a group changing shape starts new series (`record` drops the old ones).
    public static func keys(for snapshot: UsageSnapshot) -> [String] {
        var keys = snapshot.windows.map { key(instanceID: snapshot.instanceID, windowID: $0.id) }
        for (id, members) in Dictionary(grouping: snapshot.windows.indices, by: { snapshot.windows[$0].id }) where members.count > 1 {
            let byReset = members.sorted { (snapshot.windows[$0].resetsAt ?? .distantPast) < (snapshot.windows[$1].resetsAt ?? .distantPast) }
            let resets = byReset.compactMap { snapshot.windows[$0].resetsAt }
            let distinct = resets.count == members.count && zip(resets, resets.dropFirst()).allSatisfy { $1.timeIntervalSince($0) > 120 }
            for (rank, index) in (distinct ? byReset : members).enumerated() {
                keys[index] = key(instanceID: snapshot.instanceID,
                                  windowID: "\(id)#\(distinct ? "reset" : Self.ambiguous)\(rank + 1)of\(members.count)")
            }
        }
        return keys
    }

    /// Marks a key that cannot be matched to one limit: it never keeps samples.
    static let ambiguous = "ambiguous"

    /// History key of one window of `snapshot`. Found by equality: when several windows are equal in every field the
    /// match is ambiguous and the key has no history (no forecast beats a borrowed one). A window the snapshot does not
    /// report gets its plain key.
    public static func key(for window: UsageWindow, in snapshot: UsageSnapshot) -> String {
        let matches = snapshot.windows.indices.filter { snapshot.windows[$0] == window }
        if matches.count == 1 { return keys(for: snapshot)[matches[0]] }
        if matches.isEmpty, snapshot.windows.filter({ $0.id == window.id }).count == 1 {
            return keys(for: snapshot)[snapshot.windows.firstIndex { $0.id == window.id }!]
        }
        return key(instanceID: snapshot.instanceID, windowID: matches.isEmpty ? window.id : "\(window.id)#\(Self.ambiguous)")
    }

    /// Key of a capped credit line's series (revised acceptance records them as percent of cap).
    public static func creditKey(instanceID: String, creditID: String) -> String {
        key(instanceID: instanceID, windowID: "credit:\(creditID)")
    }

    /// Credit lines that are limits of their own: a positive cap, not a balance, not a mirror of a window. A mirror
    /// is known by its role; a matching id proves nothing (Codex's "monthly" budget and a "monthly" window are two
    /// limits) and only decides for older payloads without a role.
    static func creditSeries(of snapshot: UsageSnapshot) -> [(credits: UsageCredits, percent: Double)] {
        snapshot.credits.compactMap { line in
            guard let percent = line.usedPercent, percent.isFinite, line.role != .balance, line.role != .includedMirror,
                  line.role != nil || !snapshot.windows.contains(where: { $0.id == line.id }) else { return nil }
            return (line, percent)
        }
    }

    /// Every series key a snapshot can feed: its windows and its capped credit lines. For pruning.
    public static func seriesKeys(for snapshot: UsageSnapshot) -> [String] {
        keys(for: snapshot) + creditSeries(of: snapshot).map { creditKey(instanceID: snapshot.instanceID, creditID: $0.credits.id) }
    }

    /// `revised` (phase B1, behind `HistoryFeature`): a series also restarts when its reset moves by more than two
    /// minutes or its cap changes, and capped credit lines keep series of their own.
    public mutating func record(_ snapshot: UsageSnapshot, at now: Date = .now, revised: Bool = false) {
        let keys = Self.keys(for: snapshot)
        // A reported id whose group changed shape (1 → 2 → 1 windows, a group that became ambiguous): its earlier
        // series belong to no current limit and are dropped, so none is inherited later.
        let ids = Set(snapshot.windows.map(\.id)), prefix = snapshot.instanceID + "/"
        let orphaned = samples.keys.filter { stored in
            guard stored.hasPrefix(prefix), !keys.contains(stored),
                  let id = stored.dropFirst(prefix.count).split(separator: "#", maxSplits: 1).first else { return false }
            return ids.contains(String(id))
        }
        for stored in orphaned {
            samples[stored] = nil
            cycles?[stored] = nil
            breaks?[stored] = nil
        }
        for (window, key) in zip(snapshot.windows, keys) where !key.contains("#\(Self.ambiguous)") {
            append(window.usedPercent, to: key, at: now, start: window.windowStart(),
                   cycle: SeriesCycle(resetsAt: window.resetsAt, account: snapshot.account), keepSeconds: window.windowLength(),
                   revised: revised)
        }
        guard revised else { return }
        for (line, percent) in Self.creditSeries(of: snapshot) {
            append(percent, to: Self.creditKey(instanceID: snapshot.instanceID, creditID: line.id), at: now, start: nil,
                   cycle: SeriesCycle(resetsAt: line.resetsAt, cap: line.limit, unit: line.currency, account: snapshot.account),
                   keepSeconds: nil, revised: true)
        }
    }

    /// The unexplained break of a series in its current cycle, if any: no start-based average before a new cycle.
    public func unexplainedBreak(for key: String) -> Date? { breaks?[key] }

    private mutating func append(_ percent: Double, to key: String, at now: Date, start: Date?, cycle: SeriesCycle,
                                 keepSeconds: TimeInterval?, revised: Bool) {
        var list = samples[key] ?? []
        // A same-id window ranked by its reset (see `keys(for:)`) tracks its cycle in either mode: when the ranks
        // swap, the key now names the other limit and its series starts anew.
        if revised || key.contains("#reset") {
            // Never combine observations from either side of a reset, a cap or unit change, or a login (§4.3, §4.7).
            if let previous = cycles?[key], !cycle.continues(previous) {
                // A reset date drifting by more than two minutes before the old one has come, same login, cap and
                // unit and no reset-sized drop: no verified rollover, so the start it implies stays uncertain (§4.3).
                let drifted = !cycle.sameReset(previous) && cycle.account == previous.account && cycle.cap == previous.cap
                    && cycle.unit == previous.unit && previous.resetsAt.map { now < $0.addingTimeInterval(-120) } == true
                    && !(list.last.map { UsageForecaster.isReset(from: $0.percent, to: percent) } ?? false)
                list = []
                breaks?[key] = nil
                // Same cycle, same login, new cap or unit: the start no longer explains the reading (§4.7).
                // ponytail: uncertain until the next verified cycle; trust a drifted start earlier if one ever proves stable.
                if cycle.sameReset(previous) ? cycle.account == previous.account : drifted { markBreak(key, at: now) }
            }
            cycles = (cycles ?? [:]).merging([key: cycle]) { $1 }
        }
        if let last = list.last, now.timeIntervalSince(last.at) < 120, abs(last.percent - percent) < 0.01 {
            // skip duplicate
        } else if revised, let last = list.last, last.at == now {
            list[list.count - 1] = UsageSample(at: now, percent: percent)   // one point per instant (see recordMeasurement)
        } else {
            list.append(UsageSample(at: now, percent: percent))
        }
        // Reset detection: samples from before the current window's start (resetsAt moved on),
        // or, without a known start, a reset-sized drop -> keep only the new sample.
        if let start {
            list.removeAll { $0.at < start }
            if let at = breaks?[key], at < start { breaks?[key] = nil }   // a new cycle explains the origin again
        }
        if let newest = list.last, let previous = list.dropLast().last,
           UsageForecaster.isReset(from: previous.percent, to: newest.percent) {
            list = [newest]
            // Both inside the same known window: the dates did not move, so this break is unexplained (§4.3). A series
            // without a start of its own (a capped credit line) reached this point within one cycle (revised acceptance
            // restarts it on a new reset), so its break is unexplained too: the caller's start must not explain it (§4.7).
            if start.map({ previous.at >= $0 }) ?? revised { markBreak(key, at: newest.at) }
        }
        // Prune by window length.
        let cutoff = max(keepSeconds ?? 8 * 86400, 86400)
        let oldest = now.addingTimeInterval(-cutoff)
        list.removeAll { $0.at < oldest }
        // Cap at newest 600.
        if list.count > 600 { list = Array(list.suffix(600)) }
        samples[key] = list
    }

    private mutating func markBreak(_ key: String, at: Date) {
        breaks = (breaks ?? [:]).merging([key: at]) { $1 }
    }

    public mutating func prune(keeping validKeys: Set<String>, now: Date = .now) {
        let cutoff = now.addingTimeInterval(-8 * 86400)
        for key in samples.keys where !validKeys.contains(key) {
            guard let newest = samples[key]?.last?.at, newest < cutoff else { continue }
            samples.removeValue(forKey: key)
        }
        // Keep an instance's last measurement time while it has samples or is recent; drop it with the instance.
        measuredAt = measuredAt?.filter { entry in
            entry.value >= cutoff || samples.keys.contains { $0.hasPrefix(entry.key + "/") }
        }
        lastReading = lastReading?.filter { measuredAt?[$0.key] != nil }
        lastCredits = lastCredits?.filter { measuredAt?[$0.key] != nil }
        cycles = cycles?.filter { samples[$0.key] != nil }
        breaks = breaks?.filter { samples[$0.key] != nil }
    }

    /// Records one measurement at its own time (`fetchedAt`), never at the time it was handed over. A replay — a cached
    /// result inside the polling floor, the same result given to two refreshes, a payload read twice, an older one
    /// arriving late — is not newer than what is stored and adds nothing. Returns whether it was accepted.
    ///
    /// `revised` (phase B1, behind `HistoryFeature`): an older measurement is never taken. Its store keeps exact
    /// instants, so only an equal timestamp can be a replay, and it is one only if windows and credits read the same
    /// (the identity legacy uses within a second): a payload read twice adds nothing, while a credits-only Codex
    /// balance moving 10 → 9 within the transport's whole second is a new reading. A different reading at the same
    /// instant replaces that instant's point instead of adding a second one.
    @discardableResult
    public mutating func recordMeasurement(_ snapshot: UsageSnapshot, revised: Bool = false) -> Bool {
        let keys = Self.keys(for: snapshot)
        let known = keys.compactMap { samples[$0]?.last?.at } + [measuredAt?[snapshot.instanceID]].compactMap { $0 }
        if let newest = known.max() {
            if revised {
                if snapshot.fetchedAt < newest { return false }
                if snapshot.fetchedAt == newest, lastReading?[snapshot.instanceID] == Self.reading(snapshot),
                   lastCredits?[snapshot.instanceID].map({ $0 == Self.creditReading(snapshot) }) ?? true { return false }
            } else {
                // Older than what is stored: a late answer or a repeated older payload.
                if snapshot.fetchedAt < newest { return false }
                // Saved files keep whole seconds (ISO 8601), so a replay read back from disk can look up to 1 s newer.
                // Within that second it is a replay only if it also reads the same; a new reading is kept.
                let sameSecond = snapshot.fetchedAt.timeIntervalSince1970.rounded(.down) == newest.timeIntervalSince1970.rounded(.down)
                let sameWindows = lastReading?[snapshot.instanceID].map { $0 == Self.reading(snapshot) }
                    ?? zip(snapshot.windows, keys).allSatisfy { window, key in   // files written before `lastReading`
                        samples[key]?.last?.percent == window.usedPercent
                    }
                let sameCredits = lastCredits?[snapshot.instanceID].map { $0 == Self.creditReading(snapshot) } ?? true
                if sameSecond, sameWindows, sameCredits { return false }
            }
        }
        record(snapshot, at: snapshot.fetchedAt, revised: revised)
        measuredAt = (measuredAt ?? [:]).merging([snapshot.instanceID: snapshot.fetchedAt]) { max($0, $1) }
        lastReading = (lastReading ?? [:]).merging([snapshot.instanceID: Self.reading(snapshot)]) { $1 }
        lastCredits = (lastCredits ?? [:]).merging([snapshot.instanceID: Self.creditReading(snapshot)]) { $1 }
        return true
    }

    /// The replay marks without any series: what a migration may carry from a store that never recorded the login.
    func replayMarksOnly() -> UsageHistory {
        var marks = UsageHistory()
        marks.measuredAt = measuredAt
        marks.lastReading = lastReading
        marks.lastCredits = lastCredits
        return marks
    }

    public func samples(instanceID: String, windowID: String) -> [UsageSample] {
        samples[Self.key(instanceID: instanceID, windowID: windowID)] ?? []
    }

    /// Samples of one window of `snapshot`, by its own series (see `keys(for:)`).
    public func samples(for window: UsageWindow, in snapshot: UsageSnapshot) -> [UsageSample] {
        samples[Self.key(for: window, in: snapshot)] ?? []
    }

    public func forecast(for window: UsageWindow, instanceID: String, now: Date = .now, measuredAt: Date? = nil,
                         staleAfter: TimeInterval = ProviderSyncStatus.minimumStaleAfter) -> UsageForecast? {
        UsageForecaster.forecast(window: window, samples: samples(instanceID: instanceID, windowID: window.id), now: now,
                                 measuredAt: measuredAt, staleAfter: staleAfter)
    }

    /// Forecast for one window of `snapshot` from that window's own series, measured at the snapshot's `fetchedAt`.
    public func forecast(for window: UsageWindow, in snapshot: UsageSnapshot, now: Date = .now,
                         staleAfter: TimeInterval = ProviderSyncStatus.minimumStaleAfter) -> UsageForecast? {
        UsageForecaster.forecast(window: window, samples: samples(for: window, in: snapshot), now: now,
                                 measuredAt: snapshot.fetchedAt, staleAfter: staleAfter)
    }

    /// History identity of a snapshot received from a Mac (iOS): two Macs reporting the same instance keep apart.
    public static func instanceID(deviceID: String, instanceID: String) -> String { "\(deviceID)/\(instanceID)" }

    /// A Mac's snapshot under its history identity on the phone.
    static func scoped(_ snapshot: UsageSnapshot, in payload: DevicePayload) -> UsageSnapshot {
        var scoped = snapshot
        scoped.instanceID = instanceID(deviceID: payload.deviceID, instanceID: snapshot.instanceID)
        return scoped
    }

    /// iOS: records every received snapshot at its measurement time (`fetchedAt`, not arrival), so a payload read
    /// twice or an older one arriving late adds nothing. Windows no longer reported are pruned as on the Mac.
    /// A measurement more than 2 min ahead of this clock is a clock mismatch (§4.1.2): not recorded, and points a Mac
    /// running ahead left earlier are dropped, so they cannot hold back its correct readings once its clock is fixed.
    public mutating func record(payloads: [DevicePayload], revised: Bool = false, now: Date = .now) {
        var validKeys: Set<String> = []
        let limit = now.addingTimeInterval(120)
        for payload in payloads {
            for snapshot in payload.snapshots {
                let scoped = Self.scoped(snapshot, in: payload)
                let keys = Self.seriesKeys(for: scoped)
                validKeys.formUnion(keys)
                if let last = measuredAt?[scoped.instanceID], last > limit {
                    measuredAt?[scoped.instanceID] = nil; lastReading?[scoped.instanceID] = nil; lastCredits?[scoped.instanceID] = nil
                }
                for key in keys where samples[key]?.last.map({ $0.at > limit }) == true {
                    samples[key]?.removeAll { $0.at > limit }
                }
                guard scoped.fetchedAt <= limit else { continue }
                recordMeasurement(scoped, revised: revised)
            }
        }
        prune(keeping: validKeys)
    }

    /// iOS: forecast for a window of a Mac's snapshot, from the samples `record(payloads:)` kept. Stale after the
    /// Mac's own threshold (two missed refreshes), as its sync status says. A failed read has none at all, however
    /// recent its cached snapshot (§4.1.3, `failedReadHasNoForecast`), and neither has a status past its own deadline
    /// (the same health check as `DevicePayload.evidence`).
    public func forecast(for window: UsageWindow, snapshot: UsageSnapshot, in payload: DevicePayload,
                         now: Date = .now) -> UsageForecast? {
        let status = payload.status(for: snapshot)
        guard status.errorCode == nil, let deadline = status.staleAt, now < deadline else { return nil }
        return forecast(for: window, in: Self.scoped(snapshot, in: payload), now: now, staleAfter: status.staleAfter)
    }

    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuotaVadis", isDirectory: true)
            .appendingPathComponent("usage-history.json")
    }

    public static func load(from url: URL = defaultURL) -> UsageHistory {
        guard let data = try? Data(contentsOf: url) else { return UsageHistory() }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(UsageHistory.self, from: data)) ?? UsageHistory()
    }

    public func save(to url: URL = defaultURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }
}

/// iOS: saves history off the main thread one at a time. Callers number their saves; one older than the last
/// written is skipped, so a late save can never put back an older history over a newer one.
public actor UsageHistoryWriter {
    private let url: URL
    private var writtenRevision = 0

    public init(url: URL = UsageHistory.defaultURL) {
        self.url = url
    }

    public func save(_ history: UsageHistory, revision: Int) throws {
        guard revision > writtenRevision else { return }
        try history.save(to: url)
        writtenRevision = revision
    }
}
