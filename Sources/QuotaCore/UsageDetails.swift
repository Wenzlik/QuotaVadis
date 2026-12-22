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
        [promotionBlock(now: now, calendar: calendar, locale: locale)].compactMap { $0 }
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
