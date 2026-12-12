import Foundation

/// `GET https://chatgpt.com/backend-api/wham/usage` with the Codex CLI OAuth token.
public struct CodexUsageFetcher: UsageFetcher {
    public let provider: ProviderID = .codex
    public init() {}

    public func isAvailable() -> Bool { CodexCredentials.isAvailable() }

    public func fetch() async throws -> UsageSnapshot {
        let loaded = try CodexCredentials.load()
        let creds: CodexCredentials
        if let expiry = loaded.expiresAt, expiry < .now.addingTimeInterval(120) {
            creds = try await Self.refreshViaCLI(previous: loaded)
        } else {
            creds = loaded
        }
        async let usageData = fetchRaw(creds)
        async let resetData = try? HTTP.get(URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits")!, headers: Self.headers(creds))
        let response = try HTTP.decode(CodexUsageResponse.self, from: try await usageData)
        let resets = await resetData.flatMap { try? JSONDecoder().decode(CodexResetCreditsResponse.self, from: $0) }
        var snapshot = Self.snapshot(from: response, account: creds.email, fallbackPlan: creds.plan)
        if let resets {
            snapshot.resetCreditExpiries = resets.credits
                .filter { $0.status == "available" }
                .compactMap { ISO8601DateFormatter.parseAny($0.expiresAt) }
                .sorted()
            snapshot.resetCreditsAvailable = resets.availableCount ?? snapshot.resetCreditsAvailable
        }
        return try snapshot.validated(allowUnlimited: response.credits?.unlimited == true)
    }

    /// Let the Codex CLI refresh `auth.json` (it owns the refresh token), then re-read the file.
    static func refreshViaCLI(previous: CodexCredentials) async throws -> CodexCredentials {
        do {
            guard try await CodexCLI.readRateLimits() != nil else { throw ProviderError.tokenExpired }
        } catch let error as ProviderError {
            throw error == .tokenExpired ? error : ProviderError.tokenExpired
        } catch is TimeoutError {
            // A stalled app-server means the CLI could not refresh the login; same next step for the user.
            throw ProviderError.tokenExpired
        }
        let fresh = try CodexCredentials.load()
        if let expiry = fresh.expiresAt, expiry < .now { throw ProviderError.tokenExpired }
        return fresh
    }

    private static func headers(_ creds: CodexCredentials) -> [String: String] {
        var headers = ["Authorization": "Bearer \(creds.accessToken)", "User-Agent": "QuotaVadis"]
        if let id = creds.accountID { headers["ChatGPT-Account-Id"] = id }
        return headers
    }

    public func fetchRaw() async throws -> Data { try await fetchRaw(try CodexCredentials.load()) }

    private func fetchRaw(_ creds: CodexCredentials) async throws -> Data {
        if let expiry = creds.expiresAt, expiry < .now { throw ProviderError.tokenExpired }
        do {
            return try await HTTP.get(URL(string: "https://chatgpt.com/backend-api/wham/usage")!, headers: Self.headers(creds))
        } catch ProviderError.unauthorized {
            // Token revoked server-side before its expiry: one CLI-driven refresh, then retry once.
            let fresh = try await Self.refreshViaCLI(previous: creds)
            return try await HTTP.get(URL(string: "https://chatgpt.com/backend-api/wham/usage")!, headers: Self.headers(fresh))
        }
    }

    static func snapshot(from r: CodexUsageResponse, account: String?, fallbackPlan: String?) -> UsageSnapshot {
        var windows: [UsageWindow] = []
        // Windows are labelled by their real length: some plans expose only a weekly window as "primary".
        func add(prefix: String?, _ w: CodexUsageResponse.Window?, kindOverride: UsageWindow.Kind? = nil) {
            guard let w else { return }
            let seconds = w.limitWindowSeconds ?? 18_000
            let kind = UsageWindow.kind(forSeconds: seconds)
            let baseTitle = kind == .session ? "Session" : kind == .weekly ? "Weekly" : "Monthly"
            let id = [prefix, kind.rawValue].compactMap { $0 }.joined(separator: "-")
            let title = prefix.map { "\($0) \(baseTitle.lowercased())" } ?? baseTitle
            // A missing or nonpositive length keeps the 5 h fallback for layout, but is recorded as unknown, not as a
            // session contract (§4.1.2 "nonpositive length").
            windows.append(UsageWindow(id: id, kind: kindOverride ?? kind, title: title, usedPercent: Double(w.usedPercent),
                                       resetsAt: Date(timeIntervalSince1970: TimeInterval(w.resetAt)), prominent: kindOverride == nil,
                                       windowSeconds: TimeInterval(seconds), role: .serviceLimit,
                                       durationOrigin: (w.limitWindowSeconds ?? 0) > 0 ? .reported : .unknown))
        }
        add(prefix: nil, r.rateLimit?.primaryWindow)
        add(prefix: nil, r.rateLimit?.secondaryWindow)
        for extra in r.additionalRateLimits ?? [] {
            let name = extra.limitName ?? "Extra"
            add(prefix: name, extra.rateLimit?.primaryWindow, kindOverride: .model)
            add(prefix: name, extra.rateLimit?.secondaryWindow, kindOverride: .model)
        }
        let rawPlan = r.planType ?? fallbackPlan
        let plan = rawPlan.map(Self.planLabel)
        let seat = rawPlan.flatMap(Self.seatLabel)
        var credits: [UsageCredits] = []
        // Codex amounts are ChatGPT credits, not dollars (live payloads say `"unit": "credit"`): no currency sign.
        // Business/Team workspaces: monthly credit pool with a per-user cap.
        if let cap = r.individualLimit ?? r.rateLimit?.individualLimit ?? r.spendControl?.individualLimit, let used = cap.used {
            credits.append(UsageCredits(id: "monthly", title: cap.currency == nil ? "Monthly credits" : "Monthly spend",
                                        used: used, limit: cap.limit, currency: cap.currency ?? UsageCredits.creditUnit,
                                        resetsAt: cap.resetsAt.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                                        approxUSDPerCredit: cap.currency == nil ? approxUSDPerCredit : nil, role: LimitRole.spend(cap: cap.limit)))
        }
        // Personal plans: prepaid credit balance (only a balance, no "used" figure is exposed).
        if let c = r.credits, c.hasCredits, !c.unlimited, let balance = c.balance {
            // `used: 0, limit: balance` keeps the existing display; the role says it is a balance, not 0% of a cap.
            credits.append(UsageCredits(id: "balance", title: "Credit balance", used: 0, limit: balance,
                                        currency: UsageCredits.creditUnit, approxUSDPerCredit: approxUSDPerCredit, role: .balance))
        }
        var snapshot = UsageSnapshot(provider: .codex, account: account, plan: plan, seat: seat, windows: windows, credits: credits,
                                     resetCreditsAvailable: r.rateLimitResetCredits?.availableCount)
        // Explicit unlimited credits have no line to show; record the fact instead of inventing a ratio.
        if r.credits?.unlimited == true { snapshot.sourceAvailability = ["balance": .unlimited] }
        return snapshot
    }
}

extension CodexUsageFetcher {
    /// List price of one ChatGPT credit: OpenAI sells Codex credits to Plus/Pro in packs of 1,000 for $40
    /// (OpenAI Developers, 30 Oct 2025). Business/Enterprise prices depend on the agreement, so the UI only
    /// ever shows this as an approximation next to the credit count.
    static let approxUSDPerCredit = 0.04

    /// Seat inside a workspace plan. Verified on a real Business workspace: `self_serve_business_prolite` is what
    /// ChatGPT shows as a Premium seat. A workspace plan without a suffix is assumed to be the Standard seat
    /// (unverified: no standard-seat account was available). nil for personal plans.
    static func seatLabel(_ raw: String) -> String? {
        let lower = raw.lowercased()
        guard let range = lower.range(of: "business") ?? lower.range(of: "team") ?? lower.range(of: "enterprise") else { return nil }
        let suffix = lower[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
        guard !suffix.isEmpty else { return "Standard seat" }
        switch suffix {
        case "prolite", "premium": return "Premium seat"
        case "standard", "lite": return "Standard seat"
        case "pro": return "Pro seat"
        default: return suffix.replacingOccurrences(of: "_", with: " ").capitalized + " seat"
        }
    }

    /// "self_serve_business_prolite" → "Business", "plus" → "Plus".
    static func planLabel(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("enterprise") { return "Enterprise" }
        if lower.contains("business") { return "Business" }
        if lower.contains("team") { return "Team" }
        if lower.contains("pro") { return "Pro" }
        if lower.contains("plus") { return "Plus" }
        if lower.contains("free") { return "Free" }
        return raw.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

struct CodexUsageResponse: Decodable {
    struct Window: Decodable {
        let usedPercent: Int
        let resetAt: Int
        let limitWindowSeconds: Int?
        enum CodingKeys: String, CodingKey { case usedPercent = "used_percent"; case resetAt = "reset_at"; case limitWindowSeconds = "limit_window_seconds" }
    }
    struct ResetCredits: Decodable {
        let availableCount: Int?
        enum CodingKeys: String, CodingKey { case availableCount = "available_count" }
    }
    struct RateLimit: Decodable {
        let primaryWindow: Window?
        let secondaryWindow: Window?
        let individualLimit: SpendLimit?
        enum CodingKeys: String, CodingKey { case primaryWindow = "primary_window"; case secondaryWindow = "secondary_window"; case individualLimit = "individual_limit" }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            primaryWindow = try? c.decodeIfPresent(Window.self, forKey: .primaryWindow)
            secondaryWindow = try? c.decodeIfPresent(Window.self, forKey: .secondaryWindow)
            individualLimit = try? c.decodeIfPresent(SpendLimit.self, forKey: .individualLimit)
        }
    }
    struct AdditionalRateLimit: Decodable {
        let limitName: String?
        let rateLimit: RateLimit?
        enum CodingKeys: String, CodingKey { case limitName = "limit_name"; case rateLimit = "rate_limit" }
    }

    struct Credits: Decodable {
        let hasCredits: Bool
        let unlimited: Bool
        let balance: Double?
        enum CodingKeys: String, CodingKey { case hasCredits = "has_credits"; case unlimited; case balance }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hasCredits = (try? c.decode(Bool.self, forKey: .hasCredits)) ?? false
            unlimited = (try? c.decode(Bool.self, forKey: .unlimited)) ?? false
            balance = (try? c.decode(Double.self, forKey: .balance)) ?? (try? c.decode(String.self, forKey: .balance)).flatMap(Double.init)
        }
    }
    struct SpendLimit: Decodable {
        let limit: Double?
        let used: Double?
        let resetsAt: Int?
        /// "credit" on live Business payloads (`spend_control.individual_limit.unit`).
        let unit: String?
        enum CodingKeys: String, CodingKey { case limit, used, unit, resetsAt = "resets_at", resetAt = "reset_at" }
        /// Values arrive as numbers or as numeric strings ("1", "0.0").
        private static func number(_ c: KeyedDecodingContainer<CodingKeys>, _ key: CodingKeys) -> Double? {
            (try? c.decodeIfPresent(Double.self, forKey: key)) ?? (try? c.decodeIfPresent(String.self, forKey: key)).flatMap(Double.init)
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            limit = Self.number(c, .limit)
            used = Self.number(c, .used)
            resetsAt = (try? c.decodeIfPresent(Int.self, forKey: .resetsAt)) ?? (try? c.decodeIfPresent(Int.self, forKey: .resetAt))
            unit = try? c.decodeIfPresent(String.self, forKey: .unit)
        }

        /// A currency code only if the payload names one; otherwise (absent or "credit") ChatGPT credits.
        var currency: String? {
            guard let unit, unit.count == 3, unit.allSatisfy(\.isLetter) else { return nil }
            return unit.uppercased()
        }
    }
    struct SpendControl: Decodable {
        let individualLimit: SpendLimit?
        enum CodingKeys: String, CodingKey { case individualLimit = "individual_limit" }
    }

    let planType: String?
    let rateLimit: RateLimit?
    let additionalRateLimits: [AdditionalRateLimit]?
    let credits: Credits?
    let individualLimit: SpendLimit?
    let spendControl: SpendControl?
    let rateLimitResetCredits: ResetCredits?

    enum CodingKeys: String, CodingKey {
        case rateLimitResetCredits = "rate_limit_reset_credits"
        case planType = "plan_type"
        case rateLimit = "rate_limit"
        case additionalRateLimits = "additional_rate_limits"
        case credits
        case individualLimit = "individual_limit"
        case spendControl = "spend_control"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        planType = try? c.decodeIfPresent(String.self, forKey: .planType)
        rateLimit = try? c.decodeIfPresent(RateLimit.self, forKey: .rateLimit)
        additionalRateLimits = try? c.decodeIfPresent([AdditionalRateLimit].self, forKey: .additionalRateLimits)
        credits = try? c.decodeIfPresent(Credits.self, forKey: .credits)
        individualLimit = try? c.decodeIfPresent(SpendLimit.self, forKey: .individualLimit)
        spendControl = try? c.decodeIfPresent(SpendControl.self, forKey: .spendControl)
        rateLimitResetCredits = try? c.decodeIfPresent(ResetCredits.self, forKey: .rateLimitResetCredits)
    }
}

struct CodexResetCreditsResponse: Decodable {
    struct Credit: Decodable {
        let status: String?
        let expiresAt: String?
        enum CodingKeys: String, CodingKey { case status; case expiresAt = "expires_at" }
    }
    let availableCount: Int?
    let credits: [Credit]
    enum CodingKeys: String, CodingKey { case availableCount = "available_count"; case credits }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        availableCount = try? c.decodeIfPresent(Int.self, forKey: .availableCount)
        credits = (try? c.decodeIfPresent([Credit].self, forKey: .credits)) ?? []
    }
}
