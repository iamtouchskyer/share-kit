import Foundation
import StoreKit

/// Server verify client for StoreKit 2 purchases.
///
/// Sends the transaction id and product id to the per-app server and expects
/// the server to verify with Apple. Fail-closed: the client never adds credits
/// locally. Production 401/404 falls back to sandbox only when the server says
/// so; a server 500 never falls back (that would mask a server outage).
public struct IAPServerClient: Sendable {
    public enum VerifyError: Error, Equatable {
        case jwsInvalid
        case environmentMismatch
        case serverVerifyUnavailable
        case rejected
    }

    public let verifyEndpoint: URL

    public init(verifyEndpoint: URL) {
        self.verifyEndpoint = verifyEndpoint
    }

    /// Ask the server to credit one transaction. Returns the credited state.
    public func verify(
        transactionID: String,
        productID: String
    ) async throws -> IAPPurchaseState {
        var request = URLRequest(url: verifyEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            VerifyBody(transactionID: transactionID, productID: productID)
        )
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw VerifyError.serverVerifyUnavailable
        }
        switch http.statusCode {
        case 200:
            let body = try JSONDecoder().decode(VerifyResponse.self, from: data)
            // The server confirms the transaction id it verified. A mismatch
            // means the response does not describe this transaction — reject.
            guard body.transactionID == transactionID else {
                throw VerifyError.rejected
            }
            return IAPPurchaseState(rawValue: body.state) ?? .failed
        case 401, 403:
            throw VerifyError.jwsInvalid
        case 404:
            // Product not found on the server: never falls back to sandbox.
            throw VerifyError.rejected
        case 409:
            throw VerifyError.environmentMismatch
        default:
            // 500-class: server outage, do not fall back to sandbox.
            throw VerifyError.serverVerifyUnavailable
        }
    }

    private struct VerifyBody: Encodable {
        let transactionID: String
        let productID: String
    }

    private struct VerifyResponse: Decodable {
        let transactionID: String
        let state: String
    }
}
