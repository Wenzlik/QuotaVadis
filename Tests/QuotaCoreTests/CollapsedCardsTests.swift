import Foundation
import Testing
@testable import QuotaCore

/// Per-account collapsed cards in the panel: stored by instance id, default expanded, presentation only.
@Suite struct CollapsedCardsTests {
    /// A fresh, empty defaults domain per test, removed afterwards.
    static func withDefaults(_ body: (UserDefaults, String) throws -> Void) rethrows {
        let suite = "qv.tests.collapsed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults, suite)
    }

    @Test func defaultIsExpanded() {
        Self.withDefaults { defaults, _ in
            #expect(CollapsedCards.load(from: defaults).isEmpty)
        }
    }

    @Test func toggleCollapsesAndExpandsAndPersists() {
        Self.withDefaults { defaults, suite in
            var ids = CollapsedCards.load(from: defaults)
            CollapsedCards.toggle("claude:test", in: &ids)
            CollapsedCards.save(ids, to: defaults)
            let collapsed = CollapsedCards.load(from: UserDefaults(suiteName: suite)!)
            #expect(collapsed == ["claude:test"] as Set<String>)
            ids = collapsed
            CollapsedCards.toggle("claude:test", in: &ids)
            CollapsedCards.save(ids, to: defaults)
            #expect(CollapsedCards.load(from: UserDefaults(suiteName: suite)!).isEmpty)
        }
    }

    @Test func storesInstanceIDsNotDisplayNamesAndRoundTrips() {
        Self.withDefaults { defaults, suite in
            CollapsedCards.save(["claude:gooddata-test", "codex"], to: defaults)
            let stored = defaults.stringArray(forKey: "collapsedProviderCards")
            #expect(stored == ["claude:gooddata-test", "codex"] as [String]?)
            #expect(stored?.contains("Claude · GoodData Test") == false)
            // A second handle on the same domain, as after a relaunch.
            let relaunched = UserDefaults(suiteName: suite)!
            #expect(CollapsedCards.load(from: relaunched) == ["claude:gooddata-test", "codex"] as Set<String>)
        }
    }

    @Test func collapsingOneClaudeAccountLeavesTheOtherExpanded() {
        Self.withDefaults { defaults, _ in
            var ids = CollapsedCards.load(from: defaults)
            ids.insert("claude:gooddata-test")
            CollapsedCards.save(ids, to: defaults)
            let loaded = CollapsedCards.load(from: defaults)
            #expect(loaded.contains("claude:gooddata-test"))
            #expect(!loaded.contains("claude"))
        }
    }

    @Test func unknownIDsAreHarmlessAndNeverMatchAVisibleAccount() {
        Self.withDefaults { defaults, _ in
            defaults.set(["removed-account", "claude-web:gone", ""], forKey: CollapsedCards.storageKey)
            let loaded = CollapsedCards.load(from: defaults)
            #expect(loaded == ["removed-account", "claude-web:gone"] as Set<String>)
            let visible = ["claude", "claude:work", "codex", "cursor"]
            let matched = visible.filter { loaded.contains($0) }
            #expect(matched.isEmpty)
        }
    }

    @Test func corruptOrEmptyValueReadsAsAllExpanded() {
        Self.withDefaults { defaults, _ in
            defaults.set("claude", forKey: CollapsedCards.storageKey)
            #expect(CollapsedCards.load(from: defaults).isEmpty)
            defaults.set([1, 2, 3], forKey: CollapsedCards.storageKey)
            #expect(CollapsedCards.load(from: defaults).isEmpty)
            defaults.set([String](), forKey: CollapsedCards.storageKey)
            #expect(CollapsedCards.load(from: defaults).isEmpty)
            defaults.set(["claude", 7] as [Any], forKey: CollapsedCards.storageKey)
            #expect(CollapsedCards.load(from: defaults).isEmpty)
        }
    }

    @Test func statusWithoutAReadingNeverCrashes() {
        #expect(CollapsedCards.status(for: nil, loading: true) == "Reading limits…")
        #expect(CollapsedCards.status(for: nil, loading: false) == "No reading yet")
        #expect(CollapsedCards.status(for: .unavailable, loading: false) == "No reading yet")
        #expect(CollapsedCards.status(for: .failed(.signInRequired("Sign in again"), last: nil), loading: false) == "Sign-in required")
        let snapshot = UsageSnapshot(provider: .codex, account: nil, plan: nil, windows: [])
        #expect(CollapsedCards.status(for: .fresh(snapshot), loading: false) == nil)
        #expect(CollapsedCards.status(for: .failed(.rateLimited, last: snapshot), loading: true) == nil)
    }

    /// Collapsing is a view of the list: the frame (Most at risk, alerts, menu bar, widgets) is built from the
    /// measurements alone, so a collapsed account's reached limit still leads the summary.
    @Test func collapsedAccountStillLeadsMostAtRisk() throws {
        let now = Date()
        let reset = now.addingTimeInterval(3_600)
        func claude(_ id: String, used: Double) -> UsageSnapshot {
            UsageSnapshot(provider: .claude, instanceID: id, account: nil, plan: nil,
                          windows: [UsageWindow(id: "five_hour", kind: .session, title: "Session", usedPercent: used,
                                                resetsAt: reset, windowSeconds: 5 * 3_600)],
                          fetchedAt: now, deviceName: "Test")
        }
        let inputs = [claude("claude", used: 10), claude("claude:gooddata-test", used: 100)].map {
            MeasurementInput(snapshot: $0, name: $0.instanceID, failed: false, staleAt: now.addingTimeInterval(1_800))
        }
        let frame = AssessmentEngine.ingest(inputs, deviceID: "test", history: UsageHistory(), previous: [:])
        let collapsed: Set<String> = ["claude:gooddata-test"]
        let display = frame.display(at: now)
        let top = try #require(display.ranked.first)
        #expect(top.id.instanceID == "claude:gooddata-test")
        #expect(collapsed.contains(top.id.instanceID))
        let assessed = Set(frame.limits.map { $0.id.instanceID })
        #expect(assessed == ["claude", "claude:gooddata-test"] as Set<String>)
    }
}
