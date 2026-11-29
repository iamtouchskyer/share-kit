import Foundation
import MobileCore

@MainActor
final class DirectVoiceCredential {
    private struct Response: Decodable {
        let token: String
        let expiresAt: Int

        enum CodingKeys: String, CodingKey {
            case token
            case expiresAt = "expires_at"
        }
    }

    private let client: APIClient
    private var active: (credential: SessionCredential, token: String, expiresAt: TimeInterval)?

    init(client: APIClient) {
        self.client = client
    }

    func issue() async throws -> (String, @Sendable () async -> Bool) {
        guard let credential = await client.session.current() else {
            active = nil
            throw ClientFailure.unauthenticated
        }
        if let active,
           active.expiresAt > Date().timeIntervalSince1970 + 30,
           await client.session.isCurrent(active.credential) {
            return (active.token, { [session = client.session] in
                await session.isCurrent(active.credential)
            })
        }
        active = nil
        let data = try await client.performAuthorized(path: "/api/voice/token", method: "POST")
        guard let response = try? JSONDecoder().decode(Response.self, from: data),
              !response.token.isEmpty,
              TimeInterval(response.expiresAt) > Date().timeIntervalSince1970 + 30 else {
            throw ClientFailure.invalidInput("Unreadable voice credential")
        }
        guard await client.session.isCurrent(credential) else {
            throw ClientFailure.cancelled
        }
        active = (credential, response.token, TimeInterval(response.expiresAt))
        return (response.token, { [session = client.session] in
            await session.isCurrent(credential)
        })
    }

    func changed() async -> Bool {
        guard let active else { return false }
        if active.expiresAt <= Date().timeIntervalSince1970 + 30 {
            self.active = nil
            return true
        }
        let changed = !(await client.session.isCurrent(active.credential))
        if changed { self.active = nil }
        return changed
    }
}
