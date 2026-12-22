import Foundation

/// Claude limits through the claude.ai web API with the `sessionKey` cookie of the Claude desktop app, Chrome,
/// or a manually pasted key. For people without Claude Code. One snapshot per organization that has limits.
public struct ClaudeWebUsageFetcher: UsageFetcher {
    public let provider: ProviderID = .claude
    public var instanceID: String { "claude-web" }

    private let session: @Sendable () throws -> ClaudeWebSession?
    private let get: @Sendable (URL, [String: String]) async throws -> Data
    private let available: @Sendable () -> Bool

    public init() {
        self.init(session: { try ClaudeWebSession.load() }, get: { try await HTTP.get($0, headers: $1) },
                  available: { ClaudeWebSession.isAvailable() })
    }

    init(session: @escaping @Sendable () throws -> ClaudeWebSession?, get: @escaping @Sendable (URL, [String: String]) async throws -> Data,
         available: @escaping @Sendable () -> Bool = { true }) {
        self.session = session; self.get = get; self.available = available
    }

    public func isAvailable() -> Bool { available() }

    public func fetch() async throws -> UsageSnapshot {
        guard let first = try await fetchAll().first else { throw ProviderError.notLoggedIn }
        return first
    }

    public func fetchRaw() async throws -> Data {
        guard let session = try self.session() else { throw ProviderError.notLoggedIn }
        return try await get(Self.organizationsURL, Self.headers(sessionKey: session.sessionKey))
    }

    public func fetchAll() async throws -> [UsageSnapshot] {
        try await fetchEach().compactMap { try? $0.result.get() }
    }

    /// Every organization is read, whoever else shows it: `UsageService` drops the ones a Claude Code login covers, from
    /// the results of the same refresh. Failing to list the organizations fails them all (an expired session); a failure
    /// of one is that one's alone.
    public func fetchEach() async throws -> [InstanceResult] {
        guard let session = try self.session() else { throw ProviderError.notLoggedIn }
        let h = Self.headers(sessionKey: session.sessionKey)
        let orgs = try HTTP.decode([Organization].self, from: try await get(Self.organizationsURL, h))
        let account = try? HTTP.decode(Account.self, from: try await get(URL(string: "https://claude.ai/api/account")!, h))
        let candidates = orgs.filter { ($0.capabilities ?? []).contains("chat") }
        // The org the app last used first, so it becomes the primary web instance.
        let ordered = candidates.sorted { ($0.uuid == session.lastActiveOrg ? 0 : 1) < ($1.uuid == session.lastActiveOrg ? 0 : 1) }
        var results: [InstanceResult] = []
        var firstError: ProviderError?
        var anySucceeded = false
        for org in ordered {
            guard let id = org.uuid else { continue }
            try Task.checkCancellation()
            let instanceID = "claude-web:\(id)"
            do {
                guard var snapshot = try await self.snapshot(of: org, id: id, account: account, headers: h) else { continue }
                snapshot.instanceID = instanceID
                results.append(InstanceResult(instanceID: instanceID, result: .success(snapshot)))
                anySucceeded = true
            } catch {
                let failure: ProviderError = (error as? ProviderError) ?? .network(error.localizedDescription)
                if firstError == nil { firstError = failure }
                results.append(InstanceResult(instanceID: instanceID, result: .failure(failure)))
            }
        }
        guard anySucceeded else {
            throw firstError ?? ProviderError.decoding("This claude.ai account has no organization with usage limits")
        }
        return results
    }

    /// One organization's limits; nil without a seat or limits there.
    private func snapshot(of org: Organization, id: String, account: Account?, headers: [String: String]) async throws -> UsageSnapshot? {
        let data = try await get(URL(string: "https://claude.ai/api/organizations/\(id)/usage")!, headers)
        let usage = try HTTP.decode(ClaudeUsageResponse.self, from: data)
        let membership = account?.memberships?.first { $0.organization?.uuid == id }
        let profile = ClaudeProfileResponse(
            account: .init(email: account?.emailAddress, displayName: nil),
            organization: .init(name: org.name, organizationType: org.organizationType ?? Self.inferredType(org),
                                rateLimitTier: org.rateLimitTier, seatTier: membership?.seatTier))
        let snapshot = ClaudeUsageFetcher.snapshot(from: usage, plan: nil, profile: profile)
        return snapshot.windows.isEmpty ? nil : snapshot
    }

    private static let organizationsURL = URL(string: "https://claude.ai/api/organizations")!

    static func inferredType(_ org: Organization) -> String? {
        switch org.billingType {
        case "stripe_subscription": return (org.capabilities ?? []).contains("raven") ? "claude_team" : "claude_pro"
        default: return nil
        }
    }

    static func headers(sessionKey: String) -> [String: String] {
        ["Cookie": "sessionKey=\(sessionKey)",
         "Accept": "application/json",
         "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"]
    }

    struct Organization: Decodable {
        let uuid: String?; let name: String?; let capabilities: [String]?
        let rateLimitTier: String?; let billingType: String?; let organizationType: String?
        enum CodingKeys: String, CodingKey {
            case uuid, name, capabilities
            case rateLimitTier = "rate_limit_tier"; case billingType = "billing_type"; case organizationType = "organization_type"
        }
    }
    struct Account: Decodable {
        struct Membership: Decodable {
            struct Org: Decodable { let uuid: String? }
            let organization: Org?; let seatTier: String?
            enum CodingKeys: String, CodingKey { case organization; case seatTier = "seat_tier" }
        }
        let emailAddress: String?; let memberships: [Membership]?
        enum CodingKeys: String, CodingKey { case emailAddress = "email_address"; case memberships }
    }
}
