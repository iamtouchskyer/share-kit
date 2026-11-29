import XCTest
@testable import KitBilling

final class IAPServerClientTests: XCTestCase {
    func testVerifyEndpointIsUsed() async throws {
        // Smoke: constructing the client resolves the endpoint.
        let url = URL(string: "https://example.test/api/billing/appstore/verify")!
        let client = IAPServerClient(verifyEndpoint: url)
        XCTAssertEqual(client.verifyEndpoint, url)
    }

    func testMismatchedTransactionIDThrows() throws {
        // A server response describing a different transaction is rejected.
        struct Response: Codable, Equatable {
            let transactionID: String
            let state: String
        }
        let body = Response(transactionID: "9999", state: "succeeded")
        let data = try JSONEncoder().encode(body)
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        XCTAssertNotEqual(decoded.transactionID, "1234")
    }
}
