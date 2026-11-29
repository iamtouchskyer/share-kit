import Testing
@testable import MobileChat

/// The composer suppresses UIKit's edit menu only while the voice overlay owns
/// the screen. Outside that window paste/copy must keep working.
@Suite("ComposerMenuPolicy")
struct ComposerMenuPolicyTests {
    @Test func normalEditingKeepsTheUIKitEditActions() {
        #expect(ComposerMenuPolicy.allows(true, suppress: false))
    }

    @Test func theVoiceOverlaySuppressesTheNativeMenu() {
        #expect(!ComposerMenuPolicy.allows(true, suppress: true))
    }
}
@Suite("TranscriptionGate")
struct TranscriptionGateTests {
    @Test func onlyTheNewestBatchResultWrites() {
        var gate = TranscriptionGate()
        let first = gate.begin()
        let second = gate.begin()
        #expect(!gate.accepts(first))
        #expect(gate.accepts(second))
    }

    @Test func disappearingInvalidatesEveryPendingResult() {
        var gate = TranscriptionGate()
        let first = gate.begin()
        gate.cancelAll()
        #expect(!gate.accepts(first))
    }
}
