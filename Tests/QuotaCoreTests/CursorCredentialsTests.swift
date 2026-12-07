import Foundation
import Testing
@testable import QuotaCore

/// Synthetic unsigned JWT; never a real token.
private func fakeJWT(_ claims: [String: Any]) -> String {
    func b64(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    let header = b64(Data(#"{"alg":"none","typ":"JWT"}"#.utf8))
    let payload = b64(try! JSONSerialization.data(withJSONObject: claims))
    return "\(header).\(payload).fakesig"
}

private let testNow = Date(timeIntervalSince1970: 1_800_000_000)
private let opaqueToken = String(repeating: "x", count: 819)
private func valid(_ sub: String, email: String? = nil) -> String {
    var claims: [String: Any] = ["sub": sub, "exp": testNow.timeIntervalSince1970 + 3600]
    if let email { claims["email"] = email }
    return fakeJWT(claims)
}

private func fakeSources(app: String?? = nil, cachedEmail: String? = nil, agent: String?? = nil) -> CursorCredentials.Sources {
    // `app`/`agent`: nil = source absent, .some(nil) = present without a token.
    CursorCredentials.Sources(
        appDBExists: { app != nil },
        appValue: { key in key == "cursorAuth/cachedEmail" ? cachedEmail : app.flatMap { $0 } },
        agentItemExists: { agent != nil },
        agentToken: { agent.flatMap { $0 } },
        now: { testNow })
}

@Suite struct CursorCredentialsTests {
    @Test func opaqueAppTokenFallsBackToAgent() throws {
        let creds = try CursorCredentials.load(sources: fakeSources(app: .some(opaqueToken), agent: .some(valid("auth0|agent"))))
        #expect(creds.source == .agentCLI)
        #expect(creds.userID == "agent")
    }

    @Test func expiredAppTokenFallsBackToAgent() throws {
        let expired = fakeJWT(["sub": "auth0|app", "exp": testNow.timeIntervalSince1970 + 30])
        let creds = try CursorCredentials.load(sources: fakeSources(app: .some(expired), agent: .some(valid("auth0|agent"))))
        #expect(creds.source == .agentCLI)
    }

    @Test func noCursorAppUsesAgent() throws {
        let creds = try CursorCredentials.load(sources: fakeSources(agent: .some(valid("auth0|agent", email: "a@example.com"))))
        #expect(creds.source == .agentCLI)
        #expect(creds.email == "a@example.com")
        #expect(CursorCredentials.isAvailable(sources: fakeSources(agent: .some(nil))))
    }

    @Test func nothingInstalledIsNotInstalled() {
        #expect(!CursorCredentials.isAvailable(sources: fakeSources()))
        #expect(throws: ProviderError.notInstalled) { try CursorCredentials.load(sources: fakeSources()) }
    }

    @Test func unusableSourcesAskToSignIn() {
        let expired = fakeJWT(["sub": "auth0|agent", "exp": testNow.timeIntervalSince1970 - 10])
        #expect(throws: ProviderError.signInRequired(CursorCredentials.signInMessage)) {
            try CursorCredentials.load(sources: fakeSources(app: .some(opaqueToken), agent: .some(expired)))
        }
        #expect(throws: ProviderError.signInRequired(CursorCredentials.signInMessage)) {
            try CursorCredentials.load(sources: fakeSources(app: .some(nil)))
        }
        #expect(!CursorCredentials.signInMessage.contains(opaqueToken))
    }

    @Test func validAppTokenWins() throws {
        let creds = try CursorCredentials.load(sources: fakeSources(app: .some(valid("auth0|app")), cachedEmail: "c@example.com",
                                                                agent: .some(valid("auth0|agent"))))
        #expect(creds.source == .cursorApp)
        #expect(creds.userID == "app")
        #expect(creds.email == "c@example.com")
    }

    @Test func appTokenWithoutSubFallsBack() throws {
        let noSub = fakeJWT(["exp": testNow.timeIntervalSince1970 + 3600])
        let creds = try CursorCredentials.load(sources: fakeSources(app: .some(noSub), agent: .some(valid("auth0|agent"))))
        #expect(creds.source == .agentCLI)
    }

    @Test func agentKeychainDeniedPropagates() {
        var s = fakeSources(app: .some(opaqueToken), agent: .some(nil))
        s.agentToken = { throw ProviderError.keychainDenied }
        #expect(throws: ProviderError.keychainDenied) { try CursorCredentials.load(sources: s) }
    }

    @Test func parseReadsAuth0SubAndEmail() throws {
        let token = valid("auth0|abc", email: "u@example.com")
        let creds = try CursorCredentials.parse(token: token)
        #expect(creds.userID == "abc")
        #expect(creds.email == "u@example.com")
        #expect(creds.cookieHeader == "WorkosCursorSessionToken=abc%3A%3A\(token)")
    }

    @Test func activityProbeSeesCursorAgentChats() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(ActivityProbe.lastCodingActivity(home: home) == nil)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".cursor/chats"), withIntermediateDirectories: true)
        #expect(ActivityProbe.lastCodingActivity(home: home) != nil)
    }
}
