import Foundation
import os

/// The origin and policy every request resolves against. Each app's own
/// configuration type conforms; the engine never knows the product.
public protocol ClientConfiguration: Sendable {
    var apiBaseURL: URL { get }
    /// Only local development runs plain HTTP against a loopback host.
    func allowsHTTPHost(_ host: String?) -> Bool
}

/// Shared request plumbing: builds URLs from the configured origin, attaches
/// the bearer of the captured generation, and maps every failure onto the
/// contract's ClientFailure vocabulary. A 401 clears the stored session only
/// while the generation still matches, so a stale answer can never wipe the
/// account that signed in afterwards.
public struct APIClient: Sendable {
    private static let logger = Logger(subsystem: "MobileCore", category: "api")
    public let configuration: any ClientConfiguration
    public let transport: Transporting
    public let session: CredentialSession

    public init(configuration: any ClientConfiguration, transport: Transporting, session: CredentialSession) {
        self.configuration = configuration
        self.transport = transport
        self.session = session
    }

    public func makeRequest(path: String, method: String, query: [URLQueryItem] = [],
                            body: Data? = nil) throws -> URLRequest {
        guard var components = URLComponents(
            url: configuration.apiBaseURL, resolvingAgainstBaseURL: false
        ) else {
            throw ClientFailure.invalidInput("Unusable API base URL")
        }
        components.path = appendPath(base: components.path, path: path)
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else {
            throw ClientFailure.invalidInput("Unusable API path: \(path)")
        }
        guard url.scheme == "https" || configuration.allowsHTTPHost(url.host) else {
            throw ClientFailure.invalidInput("Refusing non-HTTPS API origin: \(url.host ?? "")")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    /// Authenticated call bound to the current credential generation.
    public func performAuthorized(path: String, method: String,
                                  query: [URLQueryItem] = [], body: Data? = nil) async throws -> Data {
        guard let credential = await session.current() else {
            throw ClientFailure.unauthenticated
        }
        guard await session.isCurrent(credential) else {
            throw ClientFailure.cancelled
        }
        var request = try makeRequest(path: path, method: method, query: query, body: body)
        request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await execute(request, credential: credential)
        // A 401 that belongs to a previous account may neither expire the
        // current session nor be reported as the current account's failure.
        try await failIfNotSuccessful(response, data: data, credential: credential,
                                      sessionLossOn401: true)
        return data
    }

    /// Streaming variant of the status check for SSE responses.
    public func checkStatusForStream(_ response: HTTPURLResponse,
                                     credential: SessionCredential) async throws {
        let failure = Self.failure(for: response, data: nil)
        guard await session.isCurrent(credential) else {
            throw ClientFailure.cancelled
        }
        if case .unauthenticated = failure {
            await session.clearIfCurrent(credential)
        }
        if let failure {
            throw failure
        }
    }

    /// Call that carries no credentials (login, providers, native sign-in).
    public func performPublic(path: String, method: String, body: Data? = nil) async throws -> Data {
        let request = try makeRequest(path: path, method: method, body: body)
        let (data, response): (Data, HTTPURLResponse)
        do {
            (data, response) = try await transport.data(for: request)
        } catch {
            throw ClientFailure.fromTransport(error)
        }
        // A 401 here is an application-level answer (bad credentials, rejected
        // identity token), not the loss of a local session, so it surfaces with
        // the server's detail instead of ending the user's session.
        try await failIfNotSuccessful(response, data: data, credential: nil,
                                      sessionLossOn401: false)
        return data
    }

    private func execute(_ request: URLRequest, credential: SessionCredential) async throws
        -> (Data, HTTPURLResponse) {
        do {
            let result = try await transport.data(for: request)
            guard await session.isCurrent(credential) else {
                throw ClientFailure.cancelled
            }
            return result
        } catch {
            guard await session.isCurrent(credential) else {
                throw ClientFailure.cancelled
            }
            throw ClientFailure.fromTransport(error)
        }
    }

    private func failIfNotSuccessful(_ response: HTTPURLResponse, data: Data,
                                     credential: SessionCredential?,
                                     sessionLossOn401: Bool) async throws {
        guard let failure = Self.failure(for: response, data: data,
                                         sessionLossOn401: sessionLossOn401) else { return }
        // The console needs the facts when a turn dies: path, status and the
        // server's own detail, without exposing headers or credentials.
        Self.logger.error("HTTP \(response.statusCode, privacy: .public) \(response.url?.path ?? "-", privacy: .public) \(String(decoding: data.prefix(300), as: UTF8.self), privacy: .public)")
        if case .unauthenticated = failure, let credential {
            // Clear before throwing so the caller observes the cleared session
            // immediately instead of racing a detached task.
            await session.clearIfCurrent(credential)
        }
        throw failure
    }

    /// Pure status mapping. 401 means the session is gone when it comes from
    /// an authenticated call, and an application rejection otherwise; 403 is a
    /// role/paywall gate; 409 a revision conflict; 402 is the billing gate
    /// (billing-kit hosts); anything else carries the server's detail text.
    public static func failure(for response: HTTPURLResponse, data: Data?,
                               sessionLossOn401: Bool = true) -> ClientFailure? {
        let status = response.statusCode
        switch status {
        case 200...299:
            return nil
        case 401:
            if sessionLossOn401 { return .unauthenticated }
            return .remote(
                code: status,
                message: serverDetail(from: data) ?? "Request failed (HTTP \(status))"
            )
        case 402:
            return .insufficientCredits(
                message: serverDetail(from: data) ?? "Out of credits. Please add credits to continue."
            )
        case 403:
            return .forbidden
        case 409:
            return .conflict
        default:
            return .remote(
                code: status,
                message: serverDetail(from: data) ?? "Request failed (HTTP \(status))"
            )
        }
    }

    /// FastAPI errors arrive as {"detail": "..."} or {"detail": {...}} (the
    /// paywall envelope). Prefer a nested error string, then the string form.
    public static func serverDetail(from data: Data?) -> String? {
        guard let data, !data.isEmpty else { return nil }
        if let envelope = try? JSONDecoder().decode(DetailEnvelope.self, from: data) {
            if let message = envelope.error { return message }
            if let detail = envelope.detail { return detail }
        }
        return String(decoding: data.prefix(200), as: UTF8.self)
    }

    private static let sharedEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    public func encode<T: Encodable>(_ value: T) throws -> Data {
        do {
            return try Self.sharedEncoder.encode(value)
        } catch {
            throw ClientFailure.invalidInput("Unencodable request")
        }
    }

    public func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder.wire.decode(type, from: data)
        } catch let error as DecodingError {
            // A bare "unreadable" message hides which key drifted; the coding
            // path is what turns one user report into a fix.
            throw ClientFailure.invalidInput("Unreadable server response: \(Self.decodeContext(error))")
        } catch {
            throw ClientFailure.invalidInput("Unreadable server response")
        }
    }

    /// Compact "path: expectation" summary of a DecodingError, e.g.
    /// "students[0].grade: expected String but found number".
    public static func decodeContext(_ error: DecodingError) -> String {
        let context: DecodingError.Context
        switch error {
        case .typeMismatch(_, let ctx), .valueNotFound(_, let ctx), .dataCorrupted(let ctx):
            context = ctx
        case .keyNotFound(_, let ctx):
            context = ctx
        @unknown default:
            return "unknown shape"
        }
        let path = context.codingPath.map(\.stringValue).joined(separator: ".")
        let detail = context.debugDescription
            .replacingOccurrences(of: "Expected to decode ", with: "expected ")
        return path.isEmpty ? detail : "\(path): \(detail)"
    }

    private func appendPath(base: String, path: String) -> String {
        let trimmedBase = base.hasSuffix("/") ? String(base.dropLast()) : base
        let trimmedPath = path.hasPrefix("/") ? path : "/" + path
        return trimmedBase + trimmedPath
    }
}

private struct DetailEnvelope: Decodable {
    let detail: String?
    let error: String?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let text = try? container.decode(String.self, forKey: .detail) {
            detail = text
        } else if let nested = try? container.decode(NestedDetail.self, forKey: .detail) {
            // billing-kit's gate envelope carries "message"; the paywall
            // envelope carries "error". Prefer either over raw JSON.
            detail = nested.message ?? nested.error
        } else {
            detail = nil
        }
        error = try? container.decode(String.self, forKey: .error)
    }

    enum CodingKeys: String, CodingKey {
        case detail, error
    }

    struct NestedDetail: Decodable {
        let error: String?
        let message: String?
    }
}
