import Foundation

// Optional semantics the provider mappers attach to windows, credit lines and snapshots
// (Docs/redesign-astra-6.3.md §2.3, §5.2). Nothing reads them for display or alerts yet.
//
// Wire compatibility: every field using these types is optional. Older payloads decode with nil; older readers
// ignore the keys; a value this build does not know decodes as nil instead of failing the whole snapshot. Never
// rename a raw value — they are stored and synced.

/// What a window or credit line is, for deciding whether it can stop work or costs money.
public enum LimitRole: String, Codable, Sendable {
    /// A usage limit the provider enforces: session, weekly, a model allowance, Cursor's included plan.
    case serviceLimit
    /// Paid spend with a real cap (Claude extra usage, Cursor on-demand, a Codex workspace credit cap).
    case cappedBudget
    /// Paid spend without a cap: grows, never "runs out".
    case paidMeter
    /// Prepaid credits left. No used/limit ratio, no pace, no time to full.
    case balance
    /// A money view of an allowance that already has its own window (Cursor's included dollars = the "plan" window).
    case includedMirror

    /// Capped when the cap is a positive amount, otherwise an uncapped meter.
    static func spend(cap: Double?) -> LimitRole { (cap ?? 0) > 0 ? .cappedBudget : .paidMeter }
}

/// Where a window's length comes from, recorded before a mapper inserts any fallback.
public enum DurationOrigin: String, Codable, Sendable {
    /// The provider reported the length or both boundaries for this window.
    case reported
    /// A documented fixed contract (Claude's 5 h session, 7-day weekly).
    case providerContract
    /// Derived from a calendar cycle (one month back from the billing end): approximate.
    case calendarEstimate
    /// Not known; any length the window carries is a fallback.
    case unknown
}

/// State of one optional source of a snapshot that has no usable reading, keyed by the window or line id it feeds.
public enum SourceAvailability: String, Codable, Sendable {
    /// The read failed or answered unusably; a previously known value may still exist elsewhere.
    case unavailable
    /// A reading arrived but is not a valid quantity (out of range, not finite).
    case invalid
    /// The provider says explicitly that this account has no such allocation.
    case notAllocated
    /// The provider says explicitly that this source has no limit.
    case unlimited
}

extension KeyedDecodingContainer {
    /// Optional semantic field: absent, null or a raw value this build does not know all decode as nil.
    func decodeSemantic<T: Decodable>(_ type: T.Type, forKey key: Key) -> T? {
        try? decodeIfPresent(type, forKey: key)
    }

    /// Source availability map: entries with unknown values are dropped, the rest kept.
    func decodeAvailability(forKey key: Key) -> [String: SourceAvailability]? {
        guard let raw = try? decodeIfPresent([String: String].self, forKey: key) else { return nil }
        return raw.compactMapValues(SourceAvailability.init(rawValue:))
    }
}
