import Foundation
import os

private let claudeLog = Logger(subsystem: "cz.zmrhal.QuotaVadis", category: "claude")

/// `GET https://api.anthropic.com/api/oauth/usage?cedar_ember=1` with the Claude Code OAuth token.
public struct ClaudeUsageFetcher: UsageFetcher {
    public let provider: ProviderID = .claude
    /// Keychain service of the login to read; nil = Claude Code's default item.
    public let keychainService: String?

    public init(keychainService: String? = nil) { self.keychainService = keychainService }

    public var instanceID: String {
        guard let keychainService else { return provider.rawValue }
        return "claude:" + keychainService.replacingOccurrences(of: ClaudeCredentials.keychainService, with: "").trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    public func isAvailable() -> Bool { keychainService == nil ? (ClaudeOwnLogin.isSignedIn || ClaudeCredentials.isAvailable()) : true }

    /// Extra profiles: use our refreshed copy and refresh when expired. Primary: Claude Code's item as-is.
    private func credentials(force: Bool = false) async throws -> ClaudeCredentials {
        guard let keychainService else {
            // QuotaVadis's own sign-in wins when there is one: it is the only Claude path that never reads an
            // item another app owns, so it is the only one that can never raise the Keychain dialog.
            if let own = try await ClaudeOwnLogin.credentials() { return own }
            return try ClaudeCredentials.load(force: force)
        }
        let creds = try ClaudeTokenRefresher.current(service: keychainService)
        if let expiry = creds.expiresAt, expiry < .now.addingTimeInterval(60) {
            return try await ClaudeTokenRefresher.refresh(service: keychainService, using: creds)
        }
        return creds
    }

    public func fetch() async throws -> UsageSnapshot {
        do { return try await fetch(force: false) }
        catch ProviderError.unauthorized where keychainService == nil && !ClaudeOwnLogin.isSignedIn {
            // A 401 is the only proof our cached copy has gone stale before its stated expiry — Claude Code
            // logged out or rotated the login underneath us. Drop it and go back to the source once.
            ClaudeCredentials.invalidate()
            return try await fetch(force: true)
        }
    }

    private func fetch(force: Bool) async throws -> UsageSnapshot {
        let creds = try await credentials(force: force)
        // Usage is required; profile (seat, email) is best-effort.
        async let usageData = fetchRaw(creds)
        async let profileData = try? HTTP.get(URL(string: "https://api.anthropic.com/api/oauth/profile")!, headers: Self.headers(creds))
        let response = try HTTP.decode(ClaudeUsageResponse.self, from: try await usageData)
        let profile = await profileData.flatMap { try? JSONDecoder().decode(ClaudeProfileResponse.self, from: $0) }
        var snapshot = Self.snapshot(from: response, plan: creds.subscriptionType, profile: profile)
        snapshot.instanceID = instanceID
        return try snapshot.validated()
    }

    public func fetchRaw() async throws -> Data { try await fetchRaw(try await credentials()) }

    private static func headers(_ creds: ClaudeCredentials) -> [String: String] {
        ["Authorization": "Bearer \(creds.accessToken)", "anthropic-beta": "oauth-2025-04-20", "User-Agent": "QuotaVadis"]
    }

    /// The server only hands out `cedar_ember` grants to Claude Code's own surface: with our UA it answers
    /// `eligible:false, ineligible_reason:"surface"`. Presenting as Claude Code on this one request (owner's
    /// explicit call) is what makes the usage-limit resets show; every other request stays `QuotaVadis`.
    static let usageUserAgent = "claude-cli/2.1.281 (external, cli)"

    static func usageHeaders(_ creds: ClaudeCredentials) -> [String: String] {
        headers(creds).merging(["User-Agent": usageUserAgent]) { $1 }
    }

    private func fetchRaw(_ creds: ClaudeCredentials) async throws -> Data {
        if let expiry = creds.expiresAt, expiry < .now { throw ProviderError.tokenExpired }
        // `cedar_ember=1` asks for the usage-limit reset grants block on top of the plain payload (what Claude Code's
        // reset offer reads); without it the key is omitted. Claude Code also sends `skip_spend=1`, we keep spend.
        return try await HTTP.get(URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")!, headers: Self.usageHeaders(creds))
    }

    static func snapshot(from r: ClaudeUsageResponse, plan: String?, profile: ClaudeProfileResponse? = nil) -> UsageSnapshot {
        var windows: [UsageWindow] = []
        /// `limitKind`: the same window's entry in the newer `limits` list, for what the window itself does not state.
        func add(_ id: String, _ kind: UsageWindow.Kind, _ title: String, _ w: ClaudeUsageResponse.Window?, windowSeconds: TimeInterval? = nil,
                 limitKind: String? = nil) {
            guard let w, let pct = Self.percent(w.utilization, precise: w.utilizationPrecise) else { return }
            let entry = limitKind.flatMap { kind in r.limits?.first { $0.kind == kind } }
            windows.append(UsageWindow(id: id, kind: kind, title: title, usedPercent: pct, resetsAt: ISO8601DateFormatter.parseAny(w.resetsAt), windowSeconds: windowSeconds,
                                       role: .serviceLimit, durationOrigin: .providerContract,
                                       thresholds: (w.meter ?? entry?.meter ?? r.meter)?.thresholds,
                                       boostMultiplier: Self.boost(w.boost) ?? Self.boost(entry?.boost)))
        }
        add("session", .session, "Session", r.fiveHour, windowSeconds: 18_000, limitKind: "session")
        add("weekly", .weekly, "Weekly", r.sevenDay, windowSeconds: 604_800, limitKind: "weekly_all")
        add("weekly-sonnet", .model, "Sonnet", r.sevenDaySonnet, windowSeconds: 604_800)
        add("weekly-opus", .model, "Opus", r.sevenDayOpus, windowSeconds: 604_800)
        // Newer shape: per-model scoped weekly limits.
        for entry in r.limits ?? [] {
            guard let pct = Self.percent(entry.percent, precise: entry.percentPrecise), let name = entry.scope?.model?.displayName else { continue }
            let id = "weekly-" + name.lowercased().replacingOccurrences(of: " ", with: "-")
            guard !windows.contains(where: { $0.id == id }) else { continue }
            // Scoped model limits are weekly by contract; the entry itself does not state a length.
            windows.append(UsageWindow(id: id, kind: .model, title: name, usedPercent: pct, resetsAt: ISO8601DateFormatter.parseAny(entry.resetsAt), windowSeconds: 604_800,
                                       role: .serviceLimit, durationOrigin: .providerContract,
                                       thresholds: (entry.meter ?? r.meter)?.thresholds, boostMultiplier: Self.boost(entry.boost)))
        }
        var credits: [UsageCredits] = []
        if let spend = r.spend, spend.enabled == true, let used = spend.used?.amount {
            // Newer shape: minor units with an explicit exponent.
            credits.append(UsageCredits(id: "extra", title: "Extra usage", used: used, limit: spend.limit?.amount,
                                        currency: spend.used?.currency ?? "USD", role: LimitRole.spend(cap: spend.limit?.amount),
                                        minorUnit: spend.used?.exponent.map { pow(10, -Double($0)) }))
        } else if let extra = r.extraUsage, extra.isEnabled == true, let used = extra.usedCredits {
            // Older shape: cents.
            credits.append(UsageCredits(id: "extra", title: "Extra usage", used: used / 100,
                                        limit: extra.monthlyLimit.map { $0 / 100 }, currency: extra.currency ?? "USD",
                                        role: LimitRole.spend(cap: extra.monthlyLimit)))
        }
        // Usage-limit resets ("cedar_ember"): Claude's counterpart of Codex's rate limit reset credits.
        var resetsAvailable: Int?
        var resetExpiries: [Date] = []
        var resetGrants: [ResetGrant] = []
        if let program = r.cedarEmber, program.eligible == true || !(program.grants ?? []).isEmpty {
            let grants = (program.grants ?? []).filter { $0.resetsLeft != nil }
            resetsAvailable = grants.reduce(0) { $0 + max(0, $1.resetsLeft ?? 0) }
            resetExpiries = grants.filter { ($0.resetsLeft ?? 0) > 0 }
                .compactMap { ISO8601DateFormatter.parseAny($0.endsAt) }
                .sorted()
            resetGrants = grants.enumerated().compactMap { index, grant in
                guard let left = grant.resetsLeft, left > 0 else { return nil }
                return ResetGrant(id: grant.id ?? "grant-\(index)", title: grant.label ?? "Limit reset", resetsLeft: left,
                                  startsAt: ISO8601DateFormatter.parseAny(grant.startsAt), expiresAt: ISO8601DateFormatter.parseAny(grant.endsAt),
                                  clears: grant.clears, usableNow: grant.usableNow, unavailableReason: grant.unavailableReason)
            }
        }
        let org = profile?.organization
        let planLabel = org?.organizationType.map(Self.planLabel) ?? plan.map(Self.planLabel)
        var snapshot = UsageSnapshot(provider: .claude, account: profile?.account?.email, organization: org?.name, plan: planLabel,
                                     seat: Self.seatLabel(seatTier: org?.seatTier, rateTier: org?.rateLimitTier),
                                     windows: windows, credits: credits,
                                     resetCreditsAvailable: resetsAvailable, resetCreditExpiries: resetExpiries)
        snapshot.promotions = r.promotions.isEmpty ? nil : r.promotions
        snapshot.weeklyBreakdown = r.sevenDayBreakdown?.breakdown
        snapshot.resetGrants = resetGrants.isEmpty ? nil : resetGrants
        snapshot.resetCooldownUntil = ISO8601DateFormatter.parseAny(r.cedarEmber?.cooldownUntil)
        return snapshot
    }

    /// A multiplier worth showing: nil for 1x and nonsense.
    static func boost(_ multiplier: Double?) -> Double? { UsageBoost.label(multiplier) == nil ? nil : multiplier }

    /// The unrounded percentage when the server sends one that agrees with the whole number (within its rounding);
    /// anything else (another unit, a nonsense value) falls back to the whole number.
    static func percent(_ whole: Double?, precise: Double?) -> Double? {
        guard let precise, UsagePace.measurable(precise) else { return whole }
        guard let whole else { return precise }
        return abs(precise - whole) <= 1 ? precise : whole
    }

    /// Accepts both `subscriptionType` ("max") and `organization_type` ("claude_team").
    static func planLabel(_ raw: String) -> String {
        let lower = raw.lowercased().replacingOccurrences(of: "claude_", with: "")
        switch lower {
        case "max": return "Max"
        case "pro": return "Pro"
        case "team": return "Team"
        case "enterprise": return "Enterprise"
        case "free": return "Free"
        default: return lower.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    /// Team seats: `team_standard` = Standard, `team_tier_1` = Premium (the seat that includes Claude Code with
    /// Max-level limits). Unknown values pass through humanized so a new tier is still visible.
    static func seatLabel(seatTier: String?, rateTier: String?) -> String? {
        var parts: [String] = []
        if let seatTier, !seatTier.isEmpty {
            switch seatTier.lowercased() {
            case "team_standard": parts.append("Standard seat")
            case "team_tier_1", "team_premium": parts.append("Premium seat")
            default: parts.append(seatTier.replacingOccurrences(of: "_", with: " ").capitalized)
            }
        }
        if let rateTier {
            let lower = rateTier.lowercased()
            if let range = lower.range(of: "max_") {
                let multiplier = lower[range.upperBound...].uppercased()   // "5X", "20X"
                parts.append("Max \(multiplier.lowercased())")
            } else if lower.contains("pro") { parts.append("Pro") }
            else if lower.contains("enterprise") { parts.append("Enterprise") }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

struct ClaudeProfileResponse: Decodable {
    struct Account: Decodable {
        let email: String?; let displayName: String?
        enum CodingKeys: String, CodingKey { case email; case displayName = "display_name" }
        init(email: String?, displayName: String?) { self.email = email; self.displayName = displayName }
    }
    struct Organization: Decodable {
        let name: String?
        let organizationType: String?
        let rateLimitTier: String?
        let seatTier: String?
        enum CodingKeys: String, CodingKey {
            case name; case organizationType = "organization_type"; case rateLimitTier = "rate_limit_tier"; case seatTier = "seat_tier"
        }
        init(name: String?, organizationType: String?, rateLimitTier: String?, seatTier: String?) {
            self.name = name; self.organizationType = organizationType; self.rateLimitTier = rateLimitTier; self.seatTier = seatTier
        }
    }
    let account: Account?
    let organization: Organization?
    init(account: Account?, organization: Organization?) { self.account = account; self.organization = organization }
}

struct ClaudeUsageResponse: Decodable {
    struct Window: Decodable {
        let utilization: Double?
        let resetsAt: String?
        let utilizationPrecise: Double?
        let meter: Meter?
        let boost: Double?
        enum CodingKeys: String, CodingKey {
            case utilization, meter; case resetsAt = "resets_at"; case utilizationPrecise = "utilization_precise"
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            utilization = try c.decodeIfPresent(Double.self, forKey: .utilization)
            resetsAt = try c.decodeIfPresent(String.self, forKey: .resetsAt)
            // Extras never cost the reading itself.
            utilizationPrecise = try? c.decodeIfPresent(Double.self, forKey: .utilizationPrecise)
            meter = try? c.decodeIfPresent(Meter.self, forKey: .meter)
            boost = AnyKey.boost(in: decoder)
        }
    }
    /// Where Claude's own usage meter turns amber and red.
    struct Meter: Decodable {
        let warning: Double?
        let critical: Double?
        var thresholds: UsageThresholds? {
            guard let warning, let critical else { return nil }
            return UsageThresholds(warning: warning, critical: critical)
        }
    }
    struct LimitScope: Decodable {
        struct Model: Decodable {
            let displayName: String?
            enum CodingKeys: String, CodingKey { case displayName = "display_name" }
        }
        let model: Model?
    }
    struct LimitEntry: Decodable {
        let percent: Double?
        let resetsAt: String?
        let scope: LimitScope?
        /// "session", "weekly_all", "weekly_scoped".
        let kind: String?
        let percentPrecise: Double?
        let meter: Meter?
        let boost: Double?
        enum CodingKeys: String, CodingKey {
            case percent, scope, kind, meter; case resetsAt = "resets_at"; case percentPrecise = "percent_precise"
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            percent = try c.decodeIfPresent(Double.self, forKey: .percent)
            resetsAt = try c.decodeIfPresent(String.self, forKey: .resetsAt)
            scope = try c.decodeIfPresent(LimitScope.self, forKey: .scope)
            kind = try? c.decodeIfPresent(String.self, forKey: .kind)
            percentPrecise = try? c.decodeIfPresent(Double.self, forKey: .percentPrecise)
            meter = try? c.decodeIfPresent(Meter.self, forKey: .meter)
            boost = AnyKey.boost(in: decoder)
        }
    }

    let fiveHour: Window?
    let sevenDay: Window?
    let sevenDaySonnet: Window?
    let sevenDayOpus: Window?
    let limits: [LimitEntry]?
    let extraUsage: ExtraUsage?
    let spend: Spend?
    let cedarEmber: ResetProgram?
    let meter: Meter?
    let sevenDayBreakdown: Breakdown?
    let promotions: [UsagePromotion]
    /// `watchedKeys` that came with a value.
    let liveWatchedKeys: [String]

    /// Keys a promotion may arrive under. The API sends null for all of them today, so their shape is a guess:
    /// `Promo` takes what it recognizes and anything else is only logged.
    static let promotionKeys = ["promotion", "promotions", "holiday_usage", "promo_credits", "omelette_promotional", "tangelo"]
    /// Logged once they stop being null: the promotions and the other code names that are null today.
    static let watchedKeys = promotionKeys + ["iguana_necktie", "cinder_cove", "copper_kite", "brass_thimble", "harbor_lantern",
                                              "wattle_ember", "amber_ladder", "amber_cistern", "juniper_tide", "amber_gauge"]

    /// A key looked up by name, for fields whose exact name is not known yet.
    struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(_ name: String) { stringValue = name }
        init?(stringValue: String) { self.init(stringValue) }
        init?(intValue: Int) { return nil }

        /// The first of `names` that holds a `T`.
        static func first<T: Decodable>(_ type: T.Type, of names: [String], in decoder: Decoder) -> T? {
            guard let c = try? decoder.container(keyedBy: AnyKey.self) else { return nil }
            for name in names {
                if let value = try? c.decodeIfPresent(type, forKey: AnyKey(name)) { return value }
            }
            return nil
        }

        static func boost(in decoder: Decoder) -> Double? { first(Double.self, of: ["boost_multiplier", "multiplier"], in: decoder) }
    }

    /// An array element that never fails its array.
    struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    /// A promotion object of a shape not known yet.
    struct Promo: Decodable {
        let id, title, detail, endsAt: String?
        let multiplier: Double?
        let isActive: Bool
        init(from decoder: Decoder) throws {
            func text(_ names: String...) -> String? { AnyKey.first(String.self, of: names, in: decoder).flatMap { $0.isEmpty ? nil : $0 } }
            id = text("id")
            title = text("title", "label", "display_name", "name")
            detail = text("detail", "description", "subtitle")
            endsAt = text("ends_at", "expires_at")
            multiplier = AnyKey.boost(in: decoder)
            isActive = AnyKey.first(Bool.self, of: ["is_active", "active", "enabled"], in: decoder) ?? true
        }

        /// nil when inactive or when nothing in it can be shown (a plain usage window, bare amounts).
        func promotion(key: String, index: Int) -> UsagePromotion? {
            let boost = ClaudeUsageFetcher.boost(multiplier)
            guard isActive, title != nil || detail != nil || boost != nil else { return nil }
            return UsagePromotion(id: id ?? "\(key)-\(index)", title: title ?? (key == "holiday_usage" ? "Holiday usage" : "Usage boost"),
                                  detail: detail, multiplier: boost, endsAt: ISO8601DateFormatter.parseAny(endsAt))
        }
    }

    /// Usage-limit reset program, only present when the request carries `cedar_ember=1`.
    struct ResetProgram: Decodable {
        struct Grant: Decodable {
            let resetsLeft: Int?
            let endsAt: String?
            let id, label, startsAt, unavailableReason: String?
            let clears: [String]?
            let usableNow: Bool?
            enum CodingKeys: String, CodingKey {
                case id, label, clears; case resetsLeft = "resets_left"; case startsAt = "starts_at"; case endsAt = "ends_at"
                case usableNow = "usable_now"; case unavailableReason = "unavailable_reason"
            }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                resetsLeft = try c.decodeIfPresent(Int.self, forKey: .resetsLeft)
                endsAt = try c.decodeIfPresent(String.self, forKey: .endsAt)
                // Descriptions never cost the count.
                id = try? c.decodeIfPresent(String.self, forKey: .id)
                label = try? c.decodeIfPresent(String.self, forKey: .label)
                startsAt = try? c.decodeIfPresent(String.self, forKey: .startsAt)
                unavailableReason = try? c.decodeIfPresent(String.self, forKey: .unavailableReason)
                clears = try? c.decodeIfPresent([String].self, forKey: .clears)
                usableNow = try? c.decodeIfPresent(Bool.self, forKey: .usableNow)
            }
        }
        let eligible: Bool?
        let grants: [Grant]?
        let cooldownUntil: String?
        enum CodingKeys: String, CodingKey { case eligible, grants; case cooldownUntil = "cooldown_until" }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            eligible = try c.decodeIfPresent(Bool.self, forKey: .eligible)
            grants = try c.decodeIfPresent([Grant].self, forKey: .grants)
            cooldownUntil = try? c.decodeIfPresent(String.self, forKey: .cooldownUntil)
        }
    }

    /// The week's usage by product.
    struct Breakdown: Decodable {
        struct Row: Decodable {
            let key: String
            let displayName: String?
            let percent: Double
            let percentOfLimit: Double?
            enum CodingKeys: String, CodingKey { case key, percent; case displayName = "display_name"; case percentOfLimit = "percent_of_limit" }
        }
        let asOf: String?
        let windowStartedAt: String?
        let rows: [Lossy<Row>]?
        enum CodingKeys: String, CodingKey { case rows; case asOf = "as_of"; case windowStartedAt = "window_started_at" }

        /// nil without a readable row.
        var breakdown: UsageBreakdown? {
            let readable = (rows ?? []).compactMap(\.value).map {
                UsageBreakdown.Row(id: $0.key, title: $0.displayName ?? $0.key.replacingOccurrences(of: "_", with: " ").capitalized,
                                   percent: $0.percent, percentOfLimit: $0.percentOfLimit)
            }
            guard !readable.isEmpty else { return nil }
            return UsageBreakdown(asOf: ISO8601DateFormatter.parseAny(asOf), windowStartedAt: ISO8601DateFormatter.parseAny(windowStartedAt),
                                  rows: readable)
        }
    }

    struct Money: Decodable {
        let amountMinor: Double?
        let exponent: Int?
        let currency: String?
        enum CodingKeys: String, CodingKey { case amountMinor = "amount_minor"; case exponent; case currency }
        var amount: Double? { amountMinor.map { $0 / pow(10, Double(exponent ?? 2)) } }
    }
    struct Spend: Decodable {
        let enabled: Bool?
        let used: Money?
        let limit: Money?
    }

    struct ExtraUsage: Decodable {
        let isEnabled: Bool?
        let monthlyLimit: Double?
        let usedCredits: Double?
        let currency: String?
        enum CodingKeys: String, CodingKey {
            case isEnabled = "is_enabled"; case monthlyLimit = "monthly_limit"; case usedCredits = "used_credits"; case currency
        }
    }

    enum CodingKeys: String, CodingKey {
        case extraUsage = "extra_usage"
        case spend
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
        case sevenDaySonnet = "seven_day_sonnet"
        case sevenDayOpus = "seven_day_opus"
        case limits, meter
        case sevenDayBreakdown = "seven_day_breakdown"
        case cedarEmber = "cedar_ember"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Each field is decoded independently so one unexpected shape cannot blank the others.
        fiveHour = try? c.decodeIfPresent(Window.self, forKey: .fiveHour)
        sevenDay = try? c.decodeIfPresent(Window.self, forKey: .sevenDay)
        sevenDaySonnet = try? c.decodeIfPresent(Window.self, forKey: .sevenDaySonnet)
        sevenDayOpus = try? c.decodeIfPresent(Window.self, forKey: .sevenDayOpus)
        limits = try? c.decodeIfPresent([LimitEntry].self, forKey: .limits)
        extraUsage = try? c.decodeIfPresent(ExtraUsage.self, forKey: .extraUsage)
        spend = try? c.decodeIfPresent(Spend.self, forKey: .spend)
        cedarEmber = try? c.decodeIfPresent(ResetProgram.self, forKey: .cedarEmber)
        meter = try? c.decodeIfPresent(Meter.self, forKey: .meter)
        sevenDayBreakdown = try? c.decodeIfPresent(Breakdown.self, forKey: .sevenDayBreakdown)
        let named = try decoder.container(keyedBy: AnyKey.self)
        promotions = Self.promotionKeys.flatMap { key -> [UsagePromotion] in
            let list = (try? named.decodeIfPresent([Lossy<Promo>].self, forKey: AnyKey(key)))?.map(\.value)
                ?? [try? named.decodeIfPresent(Promo.self, forKey: AnyKey(key))]
            return list.enumerated().compactMap { $0.element?.promotion(key: key, index: $0.offset) }
        }
        let live = Self.watchedKeys.filter { named.contains(AnyKey($0)) && (try? named.decodeNil(forKey: AnyKey($0))) == false }
        liveWatchedKeys = live
        // Names only: a value may describe the account.
        if !live.isEmpty {
            claudeLog.debug("usage keys no longer null: \(live.joined(separator: ", "), privacy: .public)")
        }
    }
}
