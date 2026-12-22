import Testing
@testable import QuotaCore

// Synthetic values only.
@Suite struct ClaudeSessionKeyTests {
    @Test func acceptsAndTrimsAKey() throws {
        #expect(try ClaudeWebSession.normalized("  sk-ant-sid01-synthetic_KEY-1\n") == "sk-ant-sid01-synthetic_KEY-1")
        #expect(try ClaudeWebSession.normalized("sk-ant-sid02-x") == "sk-ant-sid02-x")
    }

    @Test(arguments: ["", "   ", "\n"]) func emptyMeansRemove(draft: String) throws {
        #expect(try ClaudeWebSession.normalized(draft) == nil)
    }

    @Test(arguments: ["s", "sk-ant", "sk-ant-", "sessionKey=sk-ant-sid01-x", "sk-ant-sid01-a b", "sk-ant-sid01-a;b=c",
                      "sk-ant-sid01-a,b", "sk-ant-sid01-a\r\nX: y", "sk-ant-sid01-\u{e9}"])
    func rejectsWhatIsNotAKey(draft: String) {
        #expect(throws: ClaudeWebSession.ManualKeyError.notASessionKey) { try ClaudeWebSession.normalized(draft) }
    }
}
