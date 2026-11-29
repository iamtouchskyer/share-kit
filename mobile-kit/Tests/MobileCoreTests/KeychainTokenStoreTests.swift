import Foundation
import Testing
@testable import MobileCore

@Suite("KeychainTokenStore", .serialized)
struct KeychainTokenStoreTests {
    @Test func keychainRoundTripUpdatesAndDeletes() throws {
        let store = KeychainTokenStore(
            service: "dev.mobilekit.tests.\(UUID().uuidString)",
            account: "bearer"
        )
        defer { store.delete() }
        store.delete()
        #expect(store.load() == nil)

        try store.save("first-token")
        #expect(store.load() == "first-token")

        try store.save("second-token")
        #expect(store.load() == "second-token")

        store.delete()
        #expect(store.load() == nil)
    }
}
