import Testing
@testable import QuotaCore

@Suite struct LoginItemTests {
    private struct Refused: Error {}

    @Test(arguments: [true, false]) func bothCallsFailingStopsAfterOne(wanted: Bool) {
        var calls = 0
        let shown = LoginItem.apply(wanted, current: !wanted, register: { calls += 1; throw Refused() },
                                    unregister: { calls += 1; throw Refused() }, isEnabled: { !wanted })
        #expect(calls == 1)
        #expect(shown == !wanted)   // the system's state, not the wish
    }

    @Test(arguments: [true, false]) func sameValueMakesNoCall(value: Bool) {
        var calls = 0
        let shown = LoginItem.apply(value, current: value, register: { calls += 1 }, unregister: { calls += 1 }, isEnabled: { !value })
        #expect(calls == 0)
        #expect(shown == value)
    }

    @Test func successShowsWantedValue() {
        var registered = false
        let on = LoginItem.apply(true, current: false, register: { registered = true }, unregister: { registered = false }, isEnabled: { false })
        #expect(on && registered)
        let off = LoginItem.apply(false, current: true, register: { registered = true }, unregister: { registered = false }, isEnabled: { true })
        #expect(!off && !registered)
    }
}
