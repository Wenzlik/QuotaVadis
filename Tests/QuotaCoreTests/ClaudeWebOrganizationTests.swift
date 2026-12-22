import Foundation
import Testing
@testable import QuotaCore

/// claude.ai as a script: the organizations and what each one's usage endpoint answers. `nil` = 200 with limits.
private actor WebAPI {
    var organizations: [String]
    var failures: [String: ProviderError]
    var listFails: ProviderError?
    private(set) var usageRequests: [String] = []

    init(_ organizations: [String], failures: [String: ProviderError] = [:]) {
        self.organizations = organizations; self.failures = failures
    }
    func fail(_ organization: String, _ error: ProviderError?) { failures[organization] = error }
    func failList(_ error: ProviderError?) { listFails = error }

    func get(_ url: URL) throws -> Data {
        let path = url.path()
        if path.hasSuffix("/organizations") {
            if let listFails { throw listFails }
            let list = organizations.map { ["uuid": $0, "name": "Org \($0)", "capabilities": ["chat"]] as [String: Any] }
            return try JSONSerialization.data(withJSONObject: list)
        }
        guard path.hasSuffix("/usage") else { throw ProviderError.http(500) }   // the account call is best effort
        let organization = url.deletingLastPathComponent().lastPathComponent
        usageRequests.append(organization)
        if let error = failures[organization] { throw error }
        return Data(#"{"five_hour":{"utilization":42,"resets_at":null}}"#.utf8)
    }

    nonisolated var fetcher: ClaudeWebUsageFetcher {
        ClaudeWebUsageFetcher(session: { ClaudeWebSession(sessionKey: "sk-ant-synthetic", source: .manual, lastActiveOrg: nil) },
                              get: { url, _ in try await self.get(url) })
    }
}

/// The same web fetcher without Claude's 5-minute replay floor, so consecutive refreshes really fetch.
private struct Unthrottled: UsageFetcher {
    let provider: ProviderID = .codex
    let instanceID = "claude-web"
    let web: ClaudeWebUsageFetcher
    func isAvailable() -> Bool { true }
    func fetch() async throws -> UsageSnapshot { try await web.fetch() }
    func fetchRaw() async throws -> Data { Data() }
    func fetchEach() async throws -> [InstanceResult] { try await web.fetchEach() }
}

private struct ClaudeCodeLogin: UsageFetcher {
    let provider: ProviderID = .claude
    let organization: String
    func isAvailable() -> Bool { true }
    func fetchRaw() async throws -> Data { Data() }
    func fetch() async throws -> UsageSnapshot {
        UsageSnapshot(provider: .claude, account: nil, organization: organization, plan: nil,
                      windows: [UsageWindow(id: "session", kind: .session, title: "Session", usedPercent: 1, resetsAt: nil)])
    }
}

private func isFailed(_ state: ProviderState?) -> Bool {
    if case .failed = state { return true }
    return false
}

@Suite struct ClaudeWebOrganizationTests {
    @Test func oneFailingOrganizationKeepsTheOthers() async throws {
        let api = WebAPI(["a", "b", "c"], failures: ["b": .http(500)])
        let results = try await api.fetcher.fetchEach()
        #expect(results.map(\.instanceID) == ["claude-web:a", "claude-web:b", "claude-web:c"])
        #expect(throws: ProviderError.http(500)) { try results[1].result.get() }
        #expect(try await api.fetcher.fetchAll().map(\.instanceID) == ["claude-web:a", "claude-web:c"])
    }

    @Test func allFailingThrowsFirstError() async {
        let api = WebAPI(["a", "b"], failures: ["a": .http(503), "b": .unauthorized])
        await #expect(throws: ProviderError.http(503)) { try await api.fetcher.fetchEach() }
    }

    @Test func expiredSessionFailsAll() async {
        let api = WebAPI(["a"])
        await api.failList(.unauthorized)
        await #expect(throws: ProviderError.unauthorized) { try await api.fetcher.fetchEach() }
        #expect(await api.usageRequests.isEmpty)
    }

    @Test func failedOrganizationKeepsItsLastSnapshot() async {
        let api = WebAPI(["a", "b"])
        let service = UsageService(fetchers: [Unthrottled(web: api.fetcher)])
        _ = await service.refresh()
        await api.fail("b", .http(500))
        let second = await service.refresh()
        #expect(!isFailed(second["claude-web:a"]) && second["claude-web:a"]?.snapshot != nil)
        #expect(isFailed(second["claude-web:b"]))
        #expect(second["claude-web:b"]?.snapshot?.organization == "Org b")
        // It recovers on its own.
        await api.fail("b", nil)
        let third = await service.refresh()
        #expect(!isFailed(third["claude-web:b"]) && third["claude-web:b"]?.snapshot != nil)
    }

    @Test func neverReadOrganizationIsOmitted() async {
        let api = WebAPI(["a", "b"], failures: ["b": .unauthorized])
        let result = await UsageService(fetchers: [api.fetcher]).refresh()
        #expect(Set(result.keys) == ["claude-web:a"])
    }

    /// Inside the 5-minute floor nothing is fetched; the failed row must not vanish or turn fresh meanwhile.
    @Test func replayKeepsFailedRow() async {
        let api = WebAPI(["a", "b"])
        let service = UsageService(fetchers: [Unthrottled(web: api.fetcher)])
        _ = await service.refresh()
        await api.fail("b", .http(500))
        _ = await service.refresh()
        // Same service state, now read through the throttled fetcher (same instance id, provider Claude).
        await service.setFetchers([api.fetcher])
        let before = await api.usageRequests.count
        let replay = await service.refresh()
        #expect(await api.usageRequests.count == before)
        #expect(!isFailed(replay["claude-web:a"]) && replay["claude-web:a"]?.snapshot != nil)
        #expect(isFailed(replay["claude-web:b"]))
    }

    /// A covered organization is hidden; when the web fetch then fails as a whole, it must stay hidden.
    @Test func coveredOrganizationDoesNotReturnAsGhostAfterFailure() async {
        let api = WebAPI(["a", "b"])
        let service = UsageService(fetchers: [ClaudeCodeLogin(organization: "Org a"), Unthrottled(web: api.fetcher)])
        let first = await service.refresh()
        #expect(Set(first.keys) == ["claude", "claude-web:b"])
        await api.failList(.http(500))
        let second = await service.refresh()
        #expect(Set(second.keys) == ["claude", "claude-web:b"])
        #expect(isFailed(second["claude-web:b"]))
    }

    /// The Claude Code login moves from organization a to b: a comes back through the web at once.
    @Test func webOrganizationReturnsAfterAccountSwitch() async {
        let api = WebAPI(["a", "b"])
        let service = UsageService(fetchers: [ClaudeCodeLogin(organization: "Org a"), api.fetcher])
        let before = await service.refresh()
        #expect(Set(before.keys) == ["claude", "claude-web:b"])
        await service.setFetchers([ClaudeCodeLogin(organization: "Org b"), api.fetcher], invalidating: [.claude])
        let after = await service.refresh()
        #expect(Set(after.keys) == ["claude", "claude-web:a"])
    }
}
