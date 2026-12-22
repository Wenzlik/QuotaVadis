import Foundation

/// The four tools QuotaVadis tracks. Raw values are stable identifiers used in sync records.
/// `gemini`'s raw value stays "antigravity" (its data still comes from Antigravity.app's language server;
/// see `AntigravityUsageFetcher`) so no migration is needed for anything already persisted under that key —
/// UserDefaults arrays, CloudKit sync payloads, cost report JSON, widget shared-store files.
/// Usage severity: under 50% ok, under 80% warning, else critical, unless the provider states its own `thresholds`.
/// Every UI colours by this.
public enum UsageLevel: Sendable {
    case ok, warning, critical
    public init(_ percent: Double, thresholds: UsageThresholds? = nil) {
        self = percent < (thresholds?.warning ?? 50) ? .ok : percent < (thresholds?.critical ?? 80) ? .warning : .critical
    }
}

/// Where the provider itself starts to warn (Claude's `meter`), in percent used.
public struct UsageThresholds: Codable, Sendable, Hashable {
    public var warning: Double
    public var critical: Double

    /// nil unless 0 < warning ≤ critical ≤ 100: nonsense falls back to our own thresholds.
    public init?(warning: Double, critical: Double) {
        guard warning > 0, warning <= critical, critical <= 100 else { return nil }
        self.warning = warning
        self.critical = critical
    }
}

public enum ProviderID: String, Codable, CaseIterable, Sendable, Identifiable {
    case claude, codex, cursor
    case gemini = "antigravity"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .gemini: "Gemini"
        }
    }

    /// Short label for tight spaces (widget tabs).
    public var shortName: String {
        switch self {
        case .claude: "Claude"
        case .codex: "Codex"
        case .cursor: "Cursor"
        case .gemini: "Gemini"
        }
    }
}

/// One rate-limit window: "session 5h", "weekly", "monthly plan", ...
public struct UsageWindow: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case session, weekly, monthly, model, credits
    }

    public var id: String
    public var kind: Kind
    public var title: String
    /// 0...100. Values above 100 are clamped by the UI, not here.
    public var usedPercent: Double
    public var resetsAt: Date?
    /// Shown in the collapsed row. False for breakdown sub-windows (Cursor Auto/Other, Codex extra limits).
    public var prominent: Bool

    public init(id: String, kind: Kind, title: String, usedPercent: Double, resetsAt: Date?, prominent: Bool = true, windowSeconds: TimeInterval? = nil,
                role: LimitRole? = nil, durationOrigin: DurationOrigin? = nil, thresholds: UsageThresholds? = nil,
                boostMultiplier: Double? = nil) {
        self.id = id
        self.kind = kind
        self.title = title
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.prominent = prominent
        self.windowSeconds = windowSeconds
        self.role = role
        self.durationOrigin = durationOrigin
        self.thresholds = thresholds
        self.boostMultiplier = boostMultiplier
    }

    /// Nominal length of the rolling window when the provider reports it; nil = derive from `kind`.
    public var windowSeconds: TimeInterval?
    /// What this window is (optional semantics, see `LimitRole`); nil from older payloads.
    public var role: LimitRole?
    /// Where `windowSeconds` (or the kind-based length) comes from; nil from older payloads.
    public var durationOrigin: DurationOrigin?
    /// The provider's own warning thresholds; nil = ours.
    public var thresholds: UsageThresholds?
    /// 2 while a promotion makes usage of this window go twice as far; nil = no boost.
    public var boostMultiplier: Double?

    enum CodingKeys: String, CodingKey {
        case id, kind, title, usedPercent, resetsAt, prominent, windowSeconds, role, durationOrigin, thresholds, boostMultiplier
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(Kind.self, forKey: .kind)
        title = try c.decode(String.self, forKey: .title)
        usedPercent = try c.decode(Double.self, forKey: .usedPercent)
        resetsAt = try c.decodeIfPresent(Date.self, forKey: .resetsAt)
        prominent = try c.decode(Bool.self, forKey: .prominent)
        windowSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .windowSeconds)
        role = c.decodeSemantic(LimitRole.self, forKey: .role)
        durationOrigin = c.decodeSemantic(DurationOrigin.self, forKey: .durationOrigin)
        thresholds = c.decodeSemantic(UsageThresholds.self, forKey: .thresholds)
        boostMultiplier = c.decodeSemantic(Double.self, forKey: .boostMultiplier)
    }

    public var remainingPercent: Double { max(0, 100 - usedPercent) }

    /// Classifies a rolling window by its length: up to 6 hours is a session, around a week is weekly.
    public static func kind(forSeconds seconds: Int) -> Kind {
        switch seconds {
        case ...(6 * 3600): .session
        case ...(8 * 86400): .weekly
        default: .monthly
        }
    }
}

/// Everything the UI needs for one provider at one point in time. This is also the unit of iCloud sync.
public struct UsageSnapshot: Codable, Sendable, Hashable, Identifiable {
    public var provider: ProviderID
    /// Distinguishes several logins of one provider (e.g. two Claude organizations). Defaults to the provider id.
    public var instanceID: String
    public var account: String?
    /// Organization / workspace name when the provider has one (Claude org, Codex workspace).
    public var organization: String?
    public var plan: String?
    /// The seat/tier assigned to this user inside the plan, e.g. "Premium seat · Max 5x".
    public var seat: String?
    public var windows: [UsageWindow]
    public var credits: [UsageCredits]
    /// Codex: number of rate-limit resets the user can still redeem. nil when the provider has no such concept.
    public var resetCreditsAvailable: Int?
    /// Codex: expiry of each available reset credit, soonest first.
    public var resetCreditExpiries: [Date]
    public var fetchedAt: Date
    public var deviceName: String
    /// Optional sources of this snapshot without a usable reading (a failed Grok Bot read, an invalid bucket) or with
    /// an explicit state (unlimited, not allocated), keyed by the window or credit id they feed. nil from older payloads.
    /// A snapshot with an `.unavailable` or `.invalid` entry is partial: its other readings stay valid.
    public var sourceAvailability: [String: SourceAvailability]?
    /// Usage the provider covers on top of the plan; nil when it reports none.
    public var promotions: [UsagePromotion]?
    /// Claude: what the week's usage went to.
    public var weeklyBreakdown: UsageBreakdown?
    /// Claude: the resets behind `resetCreditsAvailable`, one entry per grant with something left.
    public var resetGrants: [ResetGrant]?
    /// Claude: no reset can be redeemed before this.
    public var resetCooldownUntil: Date?

    public var id: String { "\(deviceName)/\(instanceID)" }

    /// Some optional source of this snapshot failed or answered unusably.
    public var isPartial: Bool {
        sourceAvailability?.values.contains { $0 == .unavailable || $0 == .invalid } ?? false
    }

    public init(provider: ProviderID, instanceID: String? = nil, account: String?, organization: String? = nil, plan: String?, seat: String? = nil, windows: [UsageWindow], credits: [UsageCredits] = [], resetCreditsAvailable: Int? = nil, resetCreditExpiries: [Date] = [], fetchedAt: Date = .now, deviceName: String = DeviceInfo.name) {
        self.provider = provider
        self.instanceID = instanceID ?? provider.rawValue
        self.organization = organization
        self.account = account
        self.plan = plan
        self.seat = seat
        self.windows = windows
        self.credits = credits
        self.resetCreditsAvailable = resetCreditsAvailable
        self.resetCreditExpiries = resetCreditExpiries
        self.fetchedAt = fetchedAt
        self.deviceName = deviceName
    }

    enum CodingKeys: String, CodingKey {
        case provider, instanceID, account, organization, plan, seat, windows, credits, resetCreditsAvailable, resetCreditExpiries, fetchedAt, deviceName
        case sourceAvailability, promotions, weeklyBreakdown, resetGrants, resetCooldownUntil
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decode(ProviderID.self, forKey: .provider)
        instanceID = try c.decodeIfPresent(String.self, forKey: .instanceID) ?? provider.rawValue
        account = try c.decodeIfPresent(String.self, forKey: .account)
        organization = try c.decodeIfPresent(String.self, forKey: .organization)
        plan = try c.decodeIfPresent(String.self, forKey: .plan)
        seat = try c.decodeIfPresent(String.self, forKey: .seat)
        windows = try c.decodeIfPresent([UsageWindow].self, forKey: .windows) ?? []
        credits = try c.decodeIfPresent([UsageCredits].self, forKey: .credits) ?? []
        // Before roles, Codex sent its prepaid balance as `used: 0, limit: balance`: a balance, not a capped budget.
        if provider == .codex {
            for i in credits.indices where credits[i].role == nil && credits[i].id == "balance" { credits[i].role = .balance }
        }
        resetCreditsAvailable = try c.decodeIfPresent(Int.self, forKey: .resetCreditsAvailable)
        resetCreditExpiries = try c.decodeIfPresent([Date].self, forKey: .resetCreditExpiries) ?? []
        fetchedAt = try c.decodeIfPresent(Date.self, forKey: .fetchedAt) ?? .distantPast
        deviceName = try c.decodeIfPresent(String.self, forKey: .deviceName) ?? ""
        sourceAvailability = c.decodeAvailability(forKey: .sourceAvailability)
        promotions = c.decodeSemantic([UsagePromotion].self, forKey: .promotions)
        weeklyBreakdown = c.decodeSemantic(UsageBreakdown.self, forKey: .weeklyBreakdown)
        resetGrants = c.decodeSemantic([ResetGrant].self, forKey: .resetGrants)
        resetCooldownUntil = c.decodeSemantic(Date.self, forKey: .resetCooldownUntil)
    }

    /// Header subtitle: organization, plan and seat in one line.
    public var subtitle: String? {
        let parts = [organization, plan, seat].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Alert significance is independent of compact visibility. Codex model limits are real limits.
    public var alertWindows: [UsageWindow] {
        windows.filter { $0.prominent || (provider == .codex && $0.kind == .model) }
    }

    public var worstWindow: UsageWindow? {
        (alertWindows.isEmpty ? windows : alertWindows).max { $0.usedPercent < $1.usedPercent }
    }

    /// Every prominent window plus any sub-window that became the binding constraint. Widgets truncate later.
    public var overviewWindows: [UsageWindow] {
        let normal = windows.filter(\.prominent)
        let highest = normal.map(\.usedPercent).max() ?? 0
        return normal + alertWindows.filter { w in
            !normal.contains(where: { $0.id == w.id }) && (w.usedPercent >= 100 || w.usedPercent > highest)
        }
    }

    /// The collapsed card: one big bar, the rest as small cards. `primaryWindowID` (the user's pick) wins while
    /// the snapshot still has that window, even a sub-window; otherwise the session, else the first overview window.
    /// `promote` adds a window the overview would hide (a non-prominent sub-window whose forecast runs out) as a card.
    public func overviewLayout(primaryWindowID: String? = nil,
                               promote: (UsageWindow) -> Bool = { _ in false }) -> (main: UsageWindow?, cards: [UsageWindow]) {
        let base = overviewWindows
        let overview = base + windows.filter { w in !base.contains { $0.id == w.id } && promote(w) }
        let main = primaryWindowID.flatMap { id in windows.first { $0.id == id } }
            ?? overview.first { $0.kind == .session } ?? overview.first
        return (main, overview.filter { $0.id != main?.id })
    }

    /// A saved big-bar pick as a picker shows it: the pick while this snapshot reports it, nil (Default) otherwise.
    /// The saved value stays as it is, so the pick returns with its window.
    public func reportedWindowID(_ pick: String?) -> String? {
        pick.flatMap { id in windows.contains { $0.id == id } ? id : nil }
    }

    public var compactWindows: [UsageWindow] {
        guard let worstWindow else { return overviewWindows }
        return [worstWindow] + overviewWindows.filter { $0.id != worstWindow.id }
    }

    public var modelLimitNotice: String? {
        guard provider == .codex, let worstWindow, worstWindow.kind == .model else { return nil }
        return "\(worstWindow.title): model-specific limit. Other Codex limits are shown separately."
    }

    /// A successful HTTP response is not sufficient evidence of usable quota data.
    func validated(allowUnlimited: Bool = false) throws -> UsageSnapshot {
        guard !windows.isEmpty || !credits.isEmpty || allowUnlimited else {
            throw ProviderError.decoding("No recognized usage limits or credits")
        }
        guard windows.allSatisfy({ UsagePace.measurable($0.usedPercent) }) else {
            throw ProviderError.decoding("Invalid usage percentage")
        }
        return self
    }
    public var primaryWindow: UsageWindow? { windows.first { $0.kind == .session } ?? windows.first }
    public var secondaryWindow: UsageWindow? { windows.first { $0.kind == .weekly || $0.kind == .monthly } }
}

public enum DeviceInfo {
    public static var name: String {
        #if os(macOS)
        return Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        #else
        return ProcessInfo.processInfo.hostName
        #endif
    }
}

/// Why a provider has no fresh data. Every case has a one-line user-facing explanation.
public enum ProviderError: Error, LocalizedError, Sendable, Hashable {
    case notInstalled
    case notLoggedIn
    case tokenExpired
    case unauthorized
    case rateLimited
    case http(Int)
    case decoding(String)
    case network(String)
    case keychainDenied
    case appNotRunning
    /// A login exists but cannot be used; the text says how to fix it (never contains token data).
    case signInRequired(String)

    public var errorDescription: String? {
        switch self {
        case .notInstalled: "Not installed on this Mac"
        case .notLoggedIn: "Not logged in"
        case .tokenExpired: "Session expired. Open the tool once so it refreshes its login"
        case .unauthorized: "Token rejected, log in again"
        case .rateLimited: "Usage API is rate limited; backing off, last values kept"
        case .http(let code): "HTTP \(code)"
        case .decoding(let why): "Unexpected response: \(why)"
        case .network(let why): "Network: \(why)"
        case .keychainDenied: "Keychain access denied. Click Refresh and choose Always Allow"
        case .appNotRunning: "Open the app once; its quota is only readable while it runs"
        case .signInRequired(let how): how
        }
    }
}

public protocol UsageFetcher: Sendable {
    var provider: ProviderID { get }
    /// Unique per login; equals `provider.rawValue` for the primary instance.
    var instanceID: String { get }
    /// True when the tool's credentials exist on this machine. Cheap; no network.
    func isAvailable() -> Bool
    func fetch() async throws -> UsageSnapshot
    /// Raw API response, for debugging shapes with `quotactl --raw`.
    func fetchRaw() async throws -> Data
    func fetchAll() async throws -> [UsageSnapshot]
    /// `fetchAll` with one outcome per instance, so a login that fails alone does not take its siblings down. Throws only
    /// when there is nothing to show for any of them.
    func fetchEach() async throws -> [InstanceResult]
}

/// How one instance (login or organization) of a fetcher went.
public struct InstanceResult: Sendable {
    public let instanceID: String
    public let result: Result<UsageSnapshot, ProviderError>
    public init(instanceID: String, result: Result<UsageSnapshot, ProviderError>) {
        self.instanceID = instanceID; self.result = result
    }
}

public extension UsageFetcher {
    var instanceID: String { provider.rawValue }
    /// Fetchers that expose several logins/organizations at once override this; default is one snapshot.
    func fetchAll() async throws -> [UsageSnapshot] { [try await fetch()] }
    func fetchEach() async throws -> [InstanceResult] {
        try await fetchAll().map { InstanceResult(instanceID: $0.instanceID, result: .success($0)) }
    }
}

/// Spend against a limit (extra usage, on-demand, credits). Either real money (`currency` is an ISO code)
/// or a provider's own credit unit (`currency == UsageCredits.creditUnit`), which is never shown as money.
public struct UsageCredits: Codable, Sendable, Hashable, Identifiable {
    /// `currency` value for amounts counted in provider credits rather than money.
    public static let creditUnit = "credits"

    public var id: String
    public var title: String
    public var used: Double
    /// nil = no cap (pay as you go / unlimited).
    public var limit: Double?
    public var currency: String
    public var resetsAt: Date?
    /// Approximate USD value of one credit, for the "(~$…)" hint. nil for money or when no rate is known.
    public var approxUSDPerCredit: Double?
    /// Budget, meter, balance or a mirror of a window (optional semantics, see `LimitRole`); nil from older payloads.
    public var role: LimitRole?
    /// The provider's smallest amount (10^-exponent) when it states one; growth alerts compare in it (§3.6).
    public var minorUnit: Double?

    public init(id: String, title: String, used: Double, limit: Double?, currency: String = "USD", resetsAt: Date? = nil,
                approxUSDPerCredit: Double? = nil, role: LimitRole? = nil, minorUnit: Double? = nil) {
        self.id = id
        self.title = title
        self.used = used
        self.limit = limit
        self.currency = currency
        self.resetsAt = resetsAt
        self.approxUSDPerCredit = approxUSDPerCredit
        self.role = role
        self.minorUnit = minorUnit
    }

    enum CodingKeys: String, CodingKey {
        case id, title, used, limit, currency, resetsAt, approxUSDPerCredit, role, minorUnit
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        used = try c.decode(Double.self, forKey: .used)
        limit = try c.decodeIfPresent(Double.self, forKey: .limit)
        currency = try c.decode(String.self, forKey: .currency)
        resetsAt = try c.decodeIfPresent(Date.self, forKey: .resetsAt)
        approxUSDPerCredit = try c.decodeIfPresent(Double.self, forKey: .approxUSDPerCredit)
        role = c.decodeSemantic(LimitRole.self, forKey: .role)
        minorUnit = try? c.decodeIfPresent(Double.self, forKey: .minorUnit)
    }

    public var isCredits: Bool { currency == Self.creditUnit }

    /// One amount in this line's unit: "$15.65" for money, "1,240" for credits (the unit goes on `valueLabel`).
    public func amount(_ value: Double, locale: Locale = .current) -> String {
        if isCredits { return value.formatted(.number.precision(.fractionLength(0...1)).locale(locale)) }
        return value.formatted(.currency(code: currency).precision(.fractionLength(2)).locale(locale))
    }

    /// "$15.65 / $5.00", or "1,240 / 2,500 credits" for credit pools. A prepaid balance says what is left: "500 credits
    /// left", never "0 / 500" (§4.7).
    public func valueLabel(locale: Locale = .current) -> String {
        if role == .balance { return amount(limit ?? used, locale: locale) + (isCredits ? " credits left" : " left") }
        let core = amount(used, locale: locale) + (limit.map { " / " + amount($0, locale: locale) } ?? "")
        return isCredits ? core + " credits" : core
    }

    /// Approximate USD for a credit amount: "~$49.60", "~$100". nil for money or without a rate.
    public func approxUSD(_ value: Double, locale: Locale = .current) -> String? {
        guard isCredits, let rate = approxUSDPerCredit else { return nil }
        let usd = (value * rate * 100).rounded() / 100
        let digits = usd == usd.rounded() ? 0 : 2
        return "~" + usd.formatted(.currency(code: "USD").precision(.fractionLength(digits)).locale(locale))
    }

    /// "~$49.60 / ~$100" next to a credit line; nil when there is nothing to convert.
    public func approxUSDLabel(locale: Locale = .current) -> String? {
        if role == .balance { return approxUSD(limit ?? used, locale: locale) }
        guard let usedUSD = approxUSD(used, locale: locale) else { return nil }
        return usedUSD + (limit.flatMap { approxUSD($0, locale: locale) }.map { " / " + $0 } ?? "")
    }

    /// One amount for prose (alerts): "$1.60", or "40 credits (~$1.60)".
    public func describe(_ value: Double, locale: Locale = .current) -> String {
        guard isCredits else { return amount(value, locale: locale) }
        let base = amount(value, locale: locale) + (value == 1 ? " credit" : " credits")
        return approxUSD(value, locale: locale).map { "\(base) (\($0))" } ?? base
    }

    /// Percent of a cap; none for a prepaid balance, which has no ratio, bar or tick (§4.7).
    public var usedPercent: Double? {
        guard role != .balance, let limit, limit > 0 else { return nil }
        return used / limit * 100
    }

    /// Spend at or past its cap: already a limit hit, not a projection.
    public var isOverLimit: Bool { (usedPercent ?? 0) >= 100 }
}

public extension Date {
    /// Seconds from here to the next whole minute (60 on the minute), so a minute clock ticks with the wall clock.
    var secondsToNextMinute: TimeInterval {
        let into = timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 60)
        return 60 - (into < 0 ? into + 60 : into)
    }

    /// "in 5d 4h" — real time left, floored. Calendar-relative formatting would say "in 6 days" for 5.2 days.
    func remainingLabel(now: Date = .now) -> String {
        guard self > now else { return "passed" }
        let minutes = Int(timeIntervalSince(now) / 60)
        let (d, h, m) = (minutes / 1440, minutes % 1440 / 60, minutes % 60)
        if d > 0 { return h > 0 ? "in \(d)d \(h)h" : "in \(d)d" }
        if h > 0 { return m > 0 ? "in \(h)h \(m)m" : "in \(h)h" }
        return "in \(max(m, 1))m"
    }

    /// "4d", "2h", "35m": the largest unit of the time left, for card-width reset lines.
    func compactRemainingLabel(now: Date = .now) -> String {
        guard self > now else { return "passed" }
        let minutes = Int(timeIntervalSince(now) / 60)
        if minutes >= 1440 { return "\(minutes / 1440)d" }
        if minutes >= 60 { return "\(minutes / 60)h" }
        return "\(max(minutes, 1))m"
    }

    /// "14:35" today, weekday+time within 6 days, day+month+time beyond — formatted with the given
    /// calendar and its time zone, respecting the user's locale and 12/24h setting.
    func resetClockLabel(now: Date = .now, calendar: Calendar = .current, locale: Locale = AppLocale.current) -> String {
        let nowDay = calendar.startOfDay(for: now)
        let selfDay = calendar.startOfDay(for: self)
        let dayDistance = calendar.dateComponents([.day], from: nowDay, to: selfDay).day ?? 0

        if calendar.isDate(self, inSameDayAs: now) {
            var style = Date.FormatStyle(date: .omitted, time: .shortened)
            style.calendar = calendar
            style.timeZone = calendar.timeZone
            style.locale = locale
            return self.formatted(style)
        } else if dayDistance >= 1 && dayDistance <= 6 {
            var style: Date.FormatStyle = .dateTime.weekday(.abbreviated).hour().minute()
            style.calendar = calendar
            style.timeZone = calendar.timeZone
            style.locale = locale
            return self.formatted(style)
        } else {
            var style: Date.FormatStyle = .dateTime.day().month(.abbreviated).hour().minute()
            style.calendar = calendar
            style.timeZone = calendar.timeZone
            style.locale = locale
            return self.formatted(style)
        }
    }

    /// "in 1h 5m · 14:35" — time left plus the exact clock time; adds the weekday when it is not today
    /// (within 6 days), and the date when it is more than a week away.
    func resetLabel(now: Date = .now, calendar: Calendar = .current, locale: Locale = AppLocale.current) -> String {
        "\(remainingLabel(now: now)) · \(resetClockLabel(now: now, calendar: calendar, locale: locale))"
    }
}
