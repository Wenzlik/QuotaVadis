import Foundation

/// What one limit card says at a viewing instant (Docs/redesign-astra-6.3.md §3.1–3.2, §4.2–4.5): the texts and the
/// state of a `DisplayFrame.Entry`, without SwiftUI. Colour follows `tone`, which follows risk only: the percentage,
/// the fill and the pace stay neutral unless the decision is Watch or worse, and the even-pace marker is always
/// neutral. QuotaUI's `LimitCard` renders it; nothing here reads a clock of its own.
public struct LimitPresentation: Sendable, Hashable, Identifiable {
    public enum State: Sendable, Hashable {
        case reached, likely, watch, within, uncertain, unavailable

        public var label: String {
            switch self {
            case .reached: "Reached"
            case .likely: "Likely early"
            case .watch: "Watch"
            case .within: "Within estimate"
            case .uncertain: "Uncertain"
            case .unavailable: "Unavailable"
            }
        }

        /// The shape that carries the state where colour cannot (§3.7, tinted and monochrome widgets): stop for
        /// reached, triangle for likely, diamond for watch, clock for a dated reading; nil for a neutral one.
        public var symbol: String? {
            switch self {
            case .reached: "xmark.octagon.fill"
            case .likely: "exclamationmark.triangle.fill"
            case .watch: "diamond.fill"
            case .unavailable: "clock"
            case .within, .uncertain: nil
            }
        }
    }

    /// Semantic colour role. `danger` and `watch` use `WarningPalette`; `neutral` primary ink; `muted` secondary.
    public enum Tone: Sendable, Hashable { case neutral, muted, watch, danger }

    /// The tone of a spend line ("$85.00 / $100.00"): its budget's assessed state where the card has one (unavailable is
    /// muted, red only for likely or reached); without one the measured headroom alone, reached red and 90% amber
    /// (§4.5). Never the old 80% red. No ratio (no cap, a balance): muted.
    public static func spendTone(_ credits: UsageCredits, entry: DisplayFrame.Entry? = nil) -> Tone {
        guard let percent = credits.usedPercent else { return .muted }
        guard let entry else { return percent >= 100 ? .danger : percent >= 90 ? .watch : .neutral }
        switch entry.severity {
        case .reached?, .likely?: return .danger
        case .watch?: return .watch
        case nil: return .muted
        default: return .neutral
        }
    }

    /// "7-day pace · 31% used / 33% elapsed · Near even".
    public struct Line: Sendable, Hashable {
        public var label: String
        public var value: String
        public var detail: String?
        public init(label: String, value: String, detail: String? = nil) {
            self.label = label; self.value = value; self.detail = detail
        }
    }

    public var id: LimitID
    /// The limit alone ("Grok Bot"), without the provider prefix of `LimitAssessment.title`.
    public var title: String
    /// "2x" beside the title while a promotion makes this limit go further; nil without one or for a dated reading.
    public var boost: String?
    public var state: State
    public var tone: Tone
    /// Raw measured percent; views clip only the track geometry.
    public var usedPercent: Double
    /// "31%"; never "100%" below a measured 100 (§4.4).
    public var percentText: String
    /// "used", or "then" for a dated reading that is no longer current.
    public var usedSuffix: String
    /// "3% left" / "<1% left" beside a warning; with `alwaysLeft` beside every live reading.
    public var leftText: String?
    /// Even pace at the measurement, for the neutral tick.
    public var marker: Double?
    /// "Resets Wed 22:57", "Waiting for a new window", "Reset time unknown".
    public var reset: String?
    /// "in 4d 16h".
    public var resetCountdown: String?
    /// "Wed 22:57 · 4d" for a secondary card.
    public var compactReset: String?
    public var pace: Line?
    /// "7d · 20 pts below", "7d · near even".
    public var compactPace: String?
    /// "Now: day 3 of 7": the clock's place in the window, in the full text and the bar's tooltip. The pace itself stays
    /// frozen at the measurement. nil for a dated reading or an unknown window.
    public var elapsed: String?
    public var estimate: Line?
    /// "~97% · blended", "~50% · 7d avg".
    public var compactEstimate: String?
    /// "If the last 60 min continue · full around 17:57": only when it materially disagrees with the estimate.
    public var scenario: String?
    /// The warning or status line: "Likely full around 01:06", "Limit reached · resets 01:39", "3% left",
    /// "Last measured at 06:23".
    public var status: String?
    /// Lines under `status`: "33 min before reset · blended estimate", "Sustained rise over 60 min", "Estimate paused".
    public var statusNotes: [String] = []
    /// Where a predicted time in `status` comes from: "local estimate", "blended estimate", "window average". nil
    /// without one. For surfaces that show `status` without its notes (widgets, §3.5).
    public var statusSource: String?
    /// The one short warning of a glance card: "Full ~Fri 03:55", "Limit reached", "Almost full". The same state as
    /// `status`, without its notes; nil for a limit that is not at risk and for a dated reading.
    public var warning: String?
    /// When the limit matters next, for a one-line account: "full ~Fri 03:55" or "Limit reached" in the warning tone,
    /// otherwise the reset ("resets in 3d 19h", "Waiting for a new window", "Reset time unknown"), muted.
    public struct When: Sendable, Hashable {
        public var text: String
        public var tone: Tone
        public init(text: String, tone: Tone) { self.text = text; self.tone = tone }
    }
    public var when: When
    /// Help for the pace tick (the pace tooltip, §3.1).
    public var paceHelp: String?
    /// "Cursor · Grok Bot", for VoiceOver.
    var fullTitle: String
    /// One grouped VoiceOver reading (§3.7): percent and points spoken in full.
    public var accessibilityLabel: String

    private var boostSpoken: String? { boost.map { "\($0) usage" } }
    public var usedText: String { "\(percentText) \(usedSuffix)" }
    /// What the full main bar says after the percentage: "used", "used · 46% left", "then".
    public var mainSuffix: String { [usedSuffix, leftText].compactMap { $0 }.joined(separator: " · ") }

    /// `given` is re-evaluated at `now`: only its limit is read, so an entry kept on screen past its estimate's expiry,
    /// its stale deadline or its reset still shows the state that holds now. `alwaysLeft` (`PanelCard.Content.mainLeft`)
    /// says what is left, shown and spoken, whatever the risk; a dated reading still has none.
    public init(_ given: DisplayFrame.Entry, now: Date, calendar: Calendar = .current, locale: Locale = AppLocale.current,
                alwaysLeft: Bool = false) {
        let entry = DisplayFrame.Entry(given.limit, at: now)
        let limit = entry.limit, reading = limit.reading
        func clock(_ date: Date) -> String { date.resetClockLabel(now: now, calendar: calendar, locale: locale) }
        let window = Self.windowName(start: reading.start, reset: reading.reset)

        id = limit.id
        title = limit.title.components(separatedBy: " · ").last ?? limit.title
        fullTitle = limit.title
        usedPercent = reading.used
        percentText = Self.percent(reading.used)
        usedSuffix = "used"
        accessibilityLabel = ""

        // The line's text until the state below has something more urgent to say; a dated reading keeps it.
        var resetText = "Reset time unknown"
        if let reset = reading.reset {
            if reset <= now {
                resetText = "Waiting for a new window"
                self.reset = resetText
            } else {
                let countdown = reset.remainingLabel(now: now)
                resetText = "resets \(countdown)"
                self.reset = "Resets \(clock(reset))"
                resetCountdown = countdown
                compactReset = "\(clock(reset)) · \(reset.compactRemainingLabel(now: now))"
            }
        } else {
            reset = resetText
        }
        when = When(text: resetText, tone: .muted)

        guard let severity = entry.severity else {
            // Outside live ranking: a muted, dated value; no tick, pace or estimate (§3.1 "Failed or stale").
            state = .unavailable
            tone = .muted
            usedSuffix = "then"
            switch entry.reason {
            case .awaitingReset?: status = "Waiting for a new reading"
            case .clockMismatch?: status = "Clock mismatch"
            case .failed?, .stale?:
                status = "Last measured at \(clock(reading.measuredAt))"
                statusNotes = ["Estimate paused"]
            default: status = "Reading unavailable"
            }
            let parts: [String?] = [limit.title, usedText, status]
            accessibilityLabel = Self.spoken(parts + (statusNotes as [String?]) + [reset])
            return
        }

        boost = UsageBoost.label(limit.boostMultiplier, locale: locale)
        switch severity {
        case .reached: state = .reached; tone = .danger
        case .likely: state = .likely; tone = .danger
        // Red at the provider's own critical threshold; the state, counts and alerts stay Watch.
        case .watch: state = .watch; tone = reading.isCritical ? .danger : .watch
        case .within: state = .within; tone = .neutral
        case .uncertain: state = .uncertain; tone = .neutral
        }
        if alwaysLeft || (tone != .neutral && state != .reached) { leftText = Self.left(reading.used) }
        marker = limit.pace?.expectedPercent

        // Pace: the whole window so far (§4.2); "Just reset" for the first five minutes.
        var paceSpoken: String?
        if let pace = limit.pace, let window {
            self.pace = Line(label: "\(window.label) pace", value: "\(percentText) used / \(Self.percent(pace.expectedPercent)) elapsed",
                             detail: pace.evenLabel)
            let gap = pace.status == .onPace ? "near even"
                : "\(Int(abs(pace.deltaPercent).rounded())) pts \(pace.deltaPercent < 0 ? "below" : "above")"
            compactPace = "\(window.compact) · \(gap)"
            let even = Self.percent(pace.expectedPercent)
            paceHelp = "At this reading, \(even) of the \(window.label) window had passed. Using \(even) would put you on an even "
                + "path to 100% at reset. You had used \(percentText): \(pace.evenLabel.lowercased())."
            paceSpoken = "\(even) of the \(window.label) window elapsed. \(pace.evenLabel)"
        } else if let start = reading.start, reading.measuredAt >= start, reading.measuredAt.timeIntervalSince(start) < 300 {
            self.pace = Line(label: "Just reset", value: "\(percentText) used")
            compactPace = "Just reset"
        }

        elapsed = UsagePace.elapsedLabel(start: reading.start, reset: reading.reset, now: now)

        let evidence = limit.evidence
        // Measured up to 2 min ahead of this clock: "approximate time", predictions held until it catches up (§4.1.2).
        let early = now < reading.measuredAt
        let valid = early ? nil : evidence?.estimate.flatMap { now < $0.validUntil ? $0 : nil }
        // Expired by the clock (§4.1.4). `entry.reason` says `.expired` only below 90%: at or above it the measured
        // headroom keeps Watch and the reason is empty, yet the estimate still needs a refresh.
        let expired = !early && (evidence?.estimate.map { now >= $0.validUntil } ?? false)
        let blended = (evidence?.recentWeight ?? 0) > 0
        // The phone's own window average when the Mac's evidence is missing or no longer matches (§5.3).
        let local = evidence?.isLocal == true
        let resetPart = reading.reset.map { " · resets \(clock($0))" } ?? ""

        switch state {
        case .reached:
            let reached = limit.kind == .budget ? "Budget reached" : "Limit reached"
            status = reached + resetPart
            warning = reached
            when = When(text: "Limit reached", tone: tone)
        case .likely, .watch:
            if let crossing = entry.crossing {
                status = state == .likely ? "Likely full around \(clock(crossing))"
                    : "May fill around \(clock(crossing))" + (entry.cause == .checking ? " · checking" : "")
                warning = "\(state == .likely ? "Full" : "May fill") ~\(clock(crossing))"
                when = When(text: "full ~\(clock(crossing))", tone: tone)
                let source = local ? "local estimate" : blended ? "blended estimate" : "window average"
                statusSource = source
                if let reset = reading.reset {
                    statusNotes.append("\(Self.span(reset.timeIntervalSince(crossing))) before reset · " + source)
                }
                // The estimate line, which would say it, gives way to this time: low confidence must still show (§4.3).
                if evidence?.confidence == .low { statusNotes.append(Self.confidenceLabel(.low)) }
                if evidence?.confidence == .strong, let evidence, evidence.recentPerHour != nil {
                    statusNotes.append("Sustained rise over \(Self.span(evidence.recentSpan))")
                }
            } else {
                switch entry.cause {
                case .headroom?: status = Self.left(reading.used)
                case .closeAtReset?: status = "Close at reset"
                case .held?: status = "Easing after a warning"
                default: status = "May fill early"
                }
                // The main bar already says "3% left" beside the percentage.
                warning = entry.cause == .headroom ? (reading.used >= 90 ? "Almost full" : "Nearing limit") : status
            }
        case .within, .uncertain, .unavailable: break
        }

        // The estimate line, unless the status already carries a time or a measured cap replaced it.
        if state != .reached, entry.crossing == nil {
            if let valid {
                let value = valid.projectedPercent >= 99.5 ? "About full at reset" : "~\(Self.percent(valid.projectedPercent)) at reset"
                let range = evidence.flatMap { $0.recentPerHour != nil ? "Last \(Self.span($0.recentSpan))" : nil }
                let parts: [String?] = [local ? "Local estimate" : nil, blended ? "Blended" : "Window avg",
                                        evidence?.confidence.map(Self.confidenceLabel), range]
                let detail = parts
                    .compactMap { $0 }.joined(separator: " · ")
                estimate = Line(label: "Estimate", value: value, detail: detail)
                let short = valid.projectedPercent >= 99.5 ? "Full at reset" : "~\(Self.percent(valid.projectedPercent))"
                compactEstimate = "\(short) · " + (blended ? "blended" : "\(local ? "local " : "")\(window?.compact ?? "window") avg")
            } else if early {
                estimate = Line(label: "Estimate", value: "Held until the clock catches up", detail: "Approximate time")
                compactEstimate = "Estimate held · approximate time"
            } else if expired {
                estimate = Line(label: "Estimate", value: "Needs refresh", detail: "Measured \(clock(reading.measuredAt))")
                compactEstimate = "Estimate needs refresh"
            } else {
                let reason = Self.reasonText(evidence?.reason)
                estimate = Line(label: "Estimate", value: reason, detail: evidence?.confidence.map(Self.confidenceLabel))
                compactEstimate = reason
            }
        }

        // The recent-only scenario on the face only when it changes the decision (§4.4); a confirmed warning or a
        // reached cap keeps it in the detail.
        if !early, state != .likely, state != .reached, let evidence, let scenario = evidence.scenario, let full = scenario.crossing,
           now < scenario.validUntil, evidence.sampleCount >= 3, let reset = reading.reset {
            let margin = max(900, 0.1 * reset.timeIntervalSince(reading.measuredAt))
            let material = valid?.crossing.map { full <= $0.addingTimeInterval(-margin) } ?? true
            if material {
                self.scenario = evidence.risingIntervals < 2 ? "Recent jump · waiting for more readings"
                    : "If the last \(Self.span(evidence.recentSpan)) continue · full around \(clock(full))"
            }
        }

        // A headroom status already says "3% left"; speak it once.
        let head: [String?] = [limit.title, boostSpoken, usedText, leftText, paceSpoken, status == leftText ? nil : status]
        let tail: [String?] = [estimate.map { [$0.value, $0.detail].compactMap { $0 }.joined(separator: ", ") }, self.scenario, reset]
        accessibilityLabel = Self.spoken(head + (statusNotes as [String?]) + tail)
    }

    // MARK: Glance

    /// Everything a glance card says about one limit (the Mac panel with its detail closed). Pace, estimate, notes and
    /// the scenario have no field here: they wait in the detail.
    public struct Glance: Sendable, Hashable {
        /// "54%".
        public var percent: String
        /// Main bar only: "used · 46% left", or "then" for a dated reading.
        public var suffix: String?
        /// "Resets Wed 22:57" on the main bar, "Wed 22:57 · 4d" on a small card.
        public var reset: String?
        /// "in 4d 16h", main bar only.
        public var countdown: String?
        public var warning: String?
        /// One grouped VoiceOver reading. A dated value says so on a small card too, where only its muted ink shows it.
        public var accessibilityLabel: String

        /// "54% used · 46% left" on the main bar, "54%" on a small card.
        public var used: String { suffix.map { "\(percent) \($0)" } ?? percent }
    }

    public func glance(isMain: Bool) -> Glance {
        let isCurrent = state != .unavailable
        // Not `leftText`, which is nil for a limit that is not at risk: the main bar always says what is left.
        let left = isMain && isCurrent ? Self.left(usedPercent) : nil
        return Glance(percent: percentText, suffix: isMain ? [usedSuffix, left].compactMap { $0 }.joined(separator: " · ") : nil,
                      reset: isMain ? reset : compactReset ?? reset, countdown: isMain ? resetCountdown : nil, warning: warning,
                      accessibilityLabel: Self.spoken([fullTitle, boostSpoken, usedText, left, isCurrent ? warning : status, reset]))
    }

    // MARK: Formatting

    /// "31%"; "<1%" for a nonzero sliver; never "100%" below a measured 100. Raw values above 100 stay visible.
    static func percent(_ value: Double) -> String {
        guard value.isFinite else { return "–" }
        if value > 0, value < 1 { return "<1%" }
        return "\(wholePercent(value))%"
    }

    /// A reading as a whole number for every surface (card, menu bar, VoiceOver): rounded, but 99 at most below a
    /// measured 100 (99.6 is not full), and 0 at least. Raw values above 100 stay visible.
    public static func wholePercent(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        let n = Int(min(max(value, 0), 1_000_000).rounded())
        return value < 100 ? min(n, 99) : n
    }

    /// "3% left", "<1% left", "0% left": what the shown used percentage leaves, so the two add up to 100 (96.5 →
    /// "97%" and "3% left"). Above 99 and below 100 it is "<1% left" beside "99%".
    static func left(_ used: Double) -> String {
        guard used < 100 else { return "0% left" }
        if used > 99 { return "<1% left" }
        // "<1%" used leaves 99%.
        return "\(100 - max(wholePercent(used), used > 0 ? 1 : 0))% left"
    }

    /// "<1 min", "23 min", "60 min", "1h 30m", "4d 5h".
    static func span(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 60 else { return "<1 min" }
        let minutes = Int(min(seconds, 1e9) / 60 + 0.5)
        if minutes <= 60 { return "\(minutes) min" }
        if minutes < 1_440 { return minutes % 60 == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(minutes % 60)m" }
        let hours = minutes / 60
        return hours % 24 == 0 ? "\(hours / 24)d" : "\(hours / 24)d \(hours % 24)h"
    }

    static func confidenceLabel(_ confidence: Confidence) -> String {
        switch confidence {
        case .low: "Low confidence"
        case .moderate: "Moderate confidence"
        case .strong: "Strong confidence"
        }
    }

    /// Why there is no estimate, in the card's words (§3.1 "Uncertain").
    static func reasonText(_ reason: PauseReason?) -> String {
        switch reason {
        case .learning?: "Learning since reset"
        case .missingReset?: "Reset time unknown"
        case .missingStart?: "Window start unknown"
        case .sparse?: "Recent data too sparse"
        case .clockMismatch?: "Clock mismatch"
        case .expired?: "Estimate needs refresh"
        default: "Not enough data yet"
        }
    }

    /// "5h", "7-day" or "Cycle" for a window of known length; nil without both boundaries.
    static func windowName(start: Date?, reset: Date?) -> (label: String, compact: String)? {
        guard let start, let reset else { return nil }
        let length = reset.timeIntervalSince(start)
        guard length > 0, length.isFinite else { return nil }
        let days = length / 86_400
        if days >= 27, days <= 32 { return ("Cycle", "Cycle") }
        // Under an hour in minutes: a 15 or 30 min window is no "0h" or "1h".
        if length < 3_600 { let m = max(1, Int((length / 60).rounded())); return ("\(m) min", "\(m)m") }
        if length < 48 * 3_600 { let h = "\(Int((length / 3_600).rounded()))h"; return (h, h) }
        let d = Int(days.rounded())
        return ("\(d)-day", "\(d)d")
    }

    /// VoiceOver text: "Cursor · Grok Bot" → "Cursor, Grok Bot", "%" → " percent", "pts" → "percentage points".
    static func spoken(_ parts: [String?]) -> String {
        parts.compactMap { $0 }.filter { !$0.isEmpty }.map { part in
            part.replacingOccurrences(of: " · ", with: ", ")
                .replacingOccurrences(of: "<1%", with: "less than 1%")
                .replacingOccurrences(of: "~", with: "about ")
                .replacingOccurrences(of: "%", with: " percent")
                .replacingOccurrences(of: " pts ", with: " percentage points ")
        }.joined(separator: ". ") + "."
    }
}

/// The estimate explained (§3.1 "Open the estimate"): why, from what, how confident, over which data.
public struct EstimateExplanation: Sendable, Hashable {
    public struct Row: Sendable, Hashable {
        public var label: String
        public var value: String
        public init(label: String, value: String) { self.label = label; self.value = value }
    }

    public var title: String
    /// When the reading was taken ("06:23", "Sat 06:23").
    public var measured: String
    /// "31% used. 69% left."
    public var summary: String
    /// "7-day limit".
    public var limitName: String?
    public var rows: [Row] = []
    public var notes: [String] = []

    /// Re-evaluates `given` at `now`, as `LimitPresentation` does. Clocks use `locale` (the app's language); rates use
    /// `numberLocale` (the system's, e.g. "0,56" on fr_CA), defaulting to `locale`.
    public init(_ given: DisplayFrame.Entry, now: Date, calendar: Calendar = .current, locale: Locale = AppLocale.current,
                numberLocale: Locale? = nil) {
        let entry = DisplayFrame.Entry(given.limit, at: now)
        let limit = entry.limit, reading = limit.reading
        func clock(_ date: Date) -> String { date.resetClockLabel(now: now, calendar: calendar, locale: locale) }
        let numbers = numberLocale ?? locale
        func rate(_ value: Double) -> String { "\(value.formatted(.number.precision(.fractionLength(2)).locale(numbers))) pts/hour" }
        let window = LimitPresentation.windowName(start: reading.start, reset: reading.reset)
        typealias P = LimitPresentation

        title = limit.title.components(separatedBy: " · ").last ?? limit.title
        measured = clock(reading.measuredAt)
        summary = reading.used >= 100 ? "\(P.percent(reading.used)) used. None left."
            : "\(P.percent(reading.used)) used. \(P.left(reading.used))."
        limitName = window.map { "\($0.label) limit" }

        guard entry.severity != nil else {
            notes = [entry.reason == .awaitingReset ? "The window has reset. Waiting for a new reading."
                     : "Last measured at \(clock(reading.measuredAt)). The estimate is paused until a new reading."]
            return
        }

        if let pace = limit.pace { rows.append(Row(label: "Even use by this reading", value: P.percent(pace.expectedPercent))) }
        let evidence = limit.evidence
        if let b = evidence?.baselinePerHour { rows.append(Row(label: "Window average", value: rate(b))) }
        if let evidence, let r = evidence.recentPerHour {
            rows.append(Row(label: "Last \(P.span(evidence.recentSpan))", value: rate(r)))
            // Today's forecast (switches off) counts no readings: no row rather than "0".
            if evidence.sampleCount > 0 { rows.append(Row(label: "Readings in that span", value: "\(evidence.sampleCount)")) }
        }
        let early = now < reading.measuredAt
        let valid = early ? nil : evidence?.estimate.flatMap { now < $0.validUntil ? $0 : nil }
        let expired = !early && (evidence?.estimate.map { now >= $0.validUntil } ?? false)
        if let valid {
            let value = valid.crossing.map { "Full around \(clock($0))" }
                ?? (valid.projectedPercent >= 99.5 ? "About full" : "~\(P.percent(valid.projectedPercent))")
            rows.append(Row(label: "Estimate by reset", value: value))
        }
        if let confidence = evidence?.confidence {
            rows.append(Row(label: "Confidence", value: P.confidenceLabel(confidence).replacingOccurrences(of: " confidence", with: "")))
        }

        guard let evidence else {
            notes = [P.reasonText(nil) + "."]
            return
        }
        if valid != nil {
            if evidence.recentWeight > 0 {
                notes.append("We give recent activity extra weight for one hour. After that we use the "
                             + "\(window?.label ?? "window") average.")
            } else {
                notes.append("Based on the average since this window started.")
            }
            if evidence.isLocal {
                notes.append("Local estimate: worked out on this device from the Mac's latest reading, without its recent "
                             + "activity. It can ask you to watch a limit, never mark it likely to run out.")
            }
            if let valid, valid.projectedPercent > 100.5 {
                notes.append("Demand equivalent to \(P.percent(valid.projectedPercent)) of allowance.")
            }
        } else if early {
            notes.append("Approximate time: this reading is ahead of this device's clock. The estimate waits until it catches up.")
        } else if expired {
            notes.append("This estimate needs a new reading.")
        } else {
            notes.append(P.reasonText(evidence.reason) + ".")
        }
        if evidence.recentPerHour != nil, evidence.risingIntervals == 1 {
            notes.append("One recent increase · waiting for more readings.")
        }
        // An expired scenario hides its time, as on the card (§4.1.4).
        if !early, let scenario = evidence.scenario, let full = scenario.crossing, now < scenario.validUntil, let reset = reading.reset,
           entry.severity != .reached {
            let phrase = evidence.recentSpan >= 3_570 ? "hour" : P.span(evidence.recentSpan)
            notes.append("If that last \(phrase) repeated until full, you would hit the limit at \(clock(full)), "
                         + "\(P.span(reset.timeIntervalSince(full))) early.")
        }
        switch evidence.confidence {
        case .low?:
            let b = evidence.baselinePerHour, r = evidence.recentPerHour ?? 0
            let ratio = b.map { max($0, r) / max(min($0, r), 0.01) } ?? 0
            let young = reading.start.map { reading.measuredAt.timeIntervalSince($0) < 1_800 } ?? false
            let why = ratio > 3 && r > 0 ? "Recent use changed sharply."
                : young ? "This window started recently."
                : b == nil ? "The window start is unknown." : "The window boundaries are approximate."
            notes.append("Low confidence. \(why)")
        case .moderate?: notes.append("Moderate confidence.")
        case .strong?:
            notes.append(evidence.recentPerHour != nil ? "Strong confidence. Sustained rise over \(P.span(evidence.recentSpan))."
                         : "Strong confidence.")
        case nil: break
        }
    }
}
