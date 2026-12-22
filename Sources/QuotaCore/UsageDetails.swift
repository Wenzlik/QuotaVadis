import Foundation

// Optional extras of a snapshot that only a card's open detail shows. Wire compatibility: older payloads lack the keys
// and decode with nil, older readers ignore them, and `UsageSnapshot` drops one it cannot read instead of failing.

/// Usage the provider covers on top of the plan (a holiday promotion, a 2x week).
public struct UsagePromotion: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var title: String
    public var detail: String?
    /// 2 = usage goes twice as far.
    public var multiplier: Double?
    public var endsAt: Date?

    public init(id: String, title: String, detail: String? = nil, multiplier: Double? = nil, endsAt: Date? = nil) {
        self.id = id; self.title = title; self.detail = detail; self.multiplier = multiplier; self.endsAt = endsAt
    }
}

/// What the week's usage went to (Claude's `seven_day_breakdown`).
public struct UsageBreakdown: Codable, Sendable, Hashable {
    public struct Row: Codable, Sendable, Hashable, Identifiable {
        /// "claude_code".
        public var id: String
        public var title: String
        /// Share of the usage so far.
        public var percent: Double
        /// Points of the weekly limit it took.
        public var percentOfLimit: Double?

        public init(id: String, title: String, percent: Double, percentOfLimit: Double? = nil) {
            self.id = id; self.title = title; self.percent = percent; self.percentOfLimit = percentOfLimit
        }
    }

    public var asOf: Date?
    public var windowStartedAt: Date?
    public var rows: [Row]

    public init(asOf: Date? = nil, windowStartedAt: Date? = nil, rows: [Row]) {
        self.asOf = asOf; self.windowStartedAt = windowStartedAt; self.rows = rows
    }
}

/// A limit reset the user can still redeem (Claude's `cedar_ember` grants).
public struct ResetGrant: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var title: String
    public var resetsLeft: Int
    public var startsAt: Date?
    public var expiresAt: Date?
    /// Source names of the windows it resets: "five_hour", "seven_day", ...
    public var clears: [String]?
    public var usableNow: Bool?
    /// The provider's code for why not ("not_at_limit").
    public var unavailableReason: String?

    public init(id: String, title: String, resetsLeft: Int, startsAt: Date? = nil, expiresAt: Date? = nil, clears: [String]? = nil,
                usableNow: Bool? = nil, unavailableReason: String? = nil) {
        self.id = id; self.title = title; self.resetsLeft = resetsLeft; self.startsAt = startsAt; self.expiresAt = expiresAt
        self.clears = clears; self.usableNow = usableNow; self.unavailableReason = unavailableReason
    }

    /// "Session & Weekly"; nil when it names neither.
    public var scopeLabel: String? {
        let sources = clears ?? []
        var names: [String] = []
        if sources.contains("five_hour") { names.append("Session") }
        if sources.contains(where: { $0.hasPrefix("seven_day") }) { names.append("Weekly") }
        return names.isEmpty ? nil : names.joined(separator: " & ")
    }

    /// "Ready to use", "Available in 3h 5m", "Not usable now · not at limit"; nil when the provider does not say.
    /// `cooldownUntil` holds back every grant of the account.
    public func availability(now: Date, cooldownUntil: Date?) -> String? {
        if let wait = [startsAt, cooldownUntil].compactMap({ $0 }).max(), wait > now { return "Available \(wait.remainingLabel(now: now))" }
        guard let usableNow else { return nil }
        if usableNow { return "Ready to use" }
        let reason = unavailableReason.map { $0.replacingOccurrences(of: "_", with: " ") } ?? ""
        return reason.isEmpty ? "Not usable now" : "Not usable now · \(reason)"
    }
}

/// "2x", "1.5x".
public enum UsageBoost {
    /// nil for no multiplier, 1x or less, and nonsense.
    public static func label(_ multiplier: Double?, locale: Locale = AppLocale.current) -> String? {
        guard let multiplier, multiplier >= 1.01, multiplier <= 100 else { return nil }
        return multiplier.formatted(.number.precision(.fractionLength(0...2)).locale(locale)) + "x"
    }
}

/// One block of a card's open detail: a heading and its rows.
public struct DetailBlock: Sendable, Hashable, Identifiable {
    public struct Row: Sendable, Hashable {
        public var title: String
        public var value: String?
        public var note: String?
        public init(title: String, value: String? = nil, note: String? = nil) {
            self.title = title; self.value = value; self.note = note
        }
    }

    public var title: String
    public var rows: [Row]
    public var id: String { title }
    public init(title: String, rows: [Row]) { self.title = title; self.rows = rows }
}

public extension UsageSnapshot {
    /// The extras as the open detail lists them at `now`; empty when there is nothing to say.
    func detailBlocks(now: Date, calendar: Calendar = .current, locale: Locale = AppLocale.current) -> [DetailBlock] {
        [promotionBlock(now: now, calendar: calendar, locale: locale), breakdownBlock(now: now),
         grantBlock(now: now, calendar: calendar, locale: locale)].compactMap { $0 }
    }

    /// Only what was used, and only while its week lasts.
    private func breakdownBlock(now: Date) -> DetailBlock? {
        guard let breakdown = weeklyBreakdown, breakdown.windowStartedAt.map({ now < $0.addingTimeInterval(7 * 86_400) }) ?? true else { return nil }
        let rows = breakdown.rows.filter { $0.percent > 0 }.map { row in
            // A zero is a rounded sliver here, so the limit's part is left out rather than shown as "0%".
            let ofLimit = row.percentOfLimit.flatMap { $0 > 0 ? "\(LimitPresentation.percent($0)) of limit" : nil }
            return DetailBlock.Row(title: row.title, value: Self.joined([LimitPresentation.percent(row.percent), ofLimit]))
        }
        return rows.isEmpty ? nil : DetailBlock(title: "This week's usage", rows: rows)
    }

    private func grantBlock(now: Date, calendar: Calendar, locale: Locale) -> DetailBlock? {
        let rows = (resetGrants ?? []).filter { $0.resetsLeft > 0 && ($0.expiresAt.map { $0 > now } ?? true) }.map { grant in
            DetailBlock.Row(title: grant.title, value: grant.scopeLabel, note: Self.joined([
                grant.resetsLeft > 1 ? "\(grant.resetsLeft) left" : nil,
                grant.availability(now: now, cooldownUntil: resetCooldownUntil),
                grant.expiresAt.map { "Expires \($0.dayLabel(calendar: calendar, locale: locale))" },
            ]))
        }
        return rows.isEmpty ? nil : DetailBlock(title: "Limit resets", rows: rows)
    }

    private func promotionBlock(now: Date, calendar: Calendar, locale: Locale) -> DetailBlock? {
        let rows = (promotions ?? []).filter { $0.endsAt.map { $0 > now } ?? true }.map { promotion in
            DetailBlock.Row(title: promotion.title, value: promotion.endsAt.map { "Ends \($0.dayLabel(calendar: calendar, locale: locale))" },
                            note: Self.joined([UsageBoost.label(promotion.multiplier, locale: locale).map { "\($0) as far" }, promotion.detail]))
        }
        return rows.isEmpty ? nil : DetailBlock(title: "Usage we're covering for you", rows: rows)
    }

    private static func joined(_ parts: [String?]) -> String? {
        let parts = parts.compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

extension Date {
    /// "25 Dec".
    func dayLabel(calendar: Calendar, locale: Locale) -> String {
        var style: Date.FormatStyle = .dateTime.day().month(.abbreviated)
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        style.locale = locale
        return formatted(style)
    }
}
