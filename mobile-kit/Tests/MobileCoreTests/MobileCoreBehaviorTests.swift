import Foundation
import Testing
@testable import MobileCore

private struct TestConfiguration: ClientConfiguration {
    var apiBaseURL: URL = URL(string: "https://unit.test/base")!
    var httpHosts: Set<String> = []
    func allowsHTTPHost(_ host: String?) -> Bool { host.map(httpHosts.contains) ?? false }
}

private final class ScriptedTransport: Transporting, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)
    private let handler: Handler
    init(_ handler: @escaping Handler) { self.handler = handler }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try handler(request)
    }

    func stream(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        let (data, response) = try handler(request)
        return (response, AsyncThrowingStream { continuation in
            continuation.yield(data)
            continuation.finish()
        })
    }
}

private struct FailingStore: TokenStoring {
    func save(_ token: String) throws { throw ClientFailure.unavailable }
    func load() -> String? { nil }
    func delete() {}
}

private func response(_ status: Int, url: String = "https://unit.test/api") -> HTTPURLResponse {
    HTTPURLResponse(url: URL(string: url)!, statusCode: status, httpVersion: nil, headerFields: nil)!
}

@Suite("MobileCore behavior")
struct MobileCoreBehaviorTests {
    @Test func clientFailureMessagesAndTransportMapping() {
        #expect(ClientFailure.unauthenticated.isAuthenticationLoss)
        #expect(!ClientFailure.forbidden.isAuthenticationLoss)
        #expect(ClientFailure.unauthenticated.userMessage.contains("session"))
        #expect(ClientFailure.forbidden.userMessage.contains("allowed"))
        #expect(ClientFailure.conflict.userMessage.contains("changed"))
        #expect(ClientFailure.unavailable.userMessage.contains("unreachable"))
        #expect(ClientFailure.cancelled.userMessage.contains("cancelled"))
        #expect(ClientFailure.incompleteStream.userMessage.contains("ended early"))
        #expect(!ClientFailure.remote(code: 422, message: "command [python3] failed").userMessage.contains("python"))
        #expect(!ClientFailure.remote(code: 500, message: "private upstream stack").userMessage.contains("upstream"))
        #expect(!ClientFailure.invalidInput("raw decoder message").userMessage.contains("decoder"))

        #expect(ClientFailure.fromTransport(URLError(.cannotConnectToHost)) == .unavailable)
        #expect(ClientFailure.fromTransport(URLError(.cancelled)) == .cancelled)
        #expect(ClientFailure.fromTransport(CancellationError()) == .cancelled)
        #expect(ClientFailure.fromTransport(ClientFailure.conflict) == .conflict)
    }

    @Test func redirectPolicyRequiresTheExactOrigin() {
        #expect(RedirectPolicy.decision(
            for: URL(string: "https://UNIT.test/a")!,
            candidate: URL(string: "https://unit.test:443/b")!
        ) == .follow)
        #expect(RedirectPolicy.decision(
            for: URL(string: "http://unit.test/a")!,
            candidate: URL(string: "http://unit.test:80/b")!
        ) == .follow)
        #expect(RedirectPolicy.decision(
            for: URL(string: "https://unit.test/a")!,
            candidate: URL(string: "http://unit.test/b")!
        ) == .reject)
        #expect(RedirectPolicy.decision(
            for: URL(string: "https://unit.test/a")!,
            candidate: URL(string: "https://other.test/a")!
        ) == .reject)
        #expect(RedirectPolicy.decision(
            for: URL(string: "file:///tmp/a")!,
            candidate: URL(string: "file:///tmp/b")!
        ) == .reject)
        #expect(RedirectPolicy.origin(of: URL(string: "ftp://unit.test/a")!) == nil)
        #expect(RedirectPolicy.origin(of: URL(string: "https:///a")!) == nil)
    }

    @Test func credentialSessionBoundaries() async throws {
        let store = InMemoryTokenStore()
        let session = CredentialSession(store: store)

        #expect(await session.current() == nil)
        #expect(await session.restoreFromStore() == nil)

        try store.save("persisted")
        let restored = await session.restoreFromStore()
        #expect(restored?.token == "persisted")
        #expect(await session.restoreFromStore() == restored)

        let first = try await session.setToken("first")
        #expect(await session.isCurrent(first))
        #expect(try await session.setToken("ignored", ifGenerationIs: first.generation - 1) == nil)
        let second = try await session.setToken("second", ifGenerationIs: first.generation)
        #expect(second?.token == "second")
        #expect(!(await session.isCurrent(first)))

        await session.clearIfCurrent(first)
        #expect(await session.current() == second)
        await session.clearIfCurrent(second!)
        #expect(await session.current() == nil)
        #expect(store.load() == nil)
    }

    @Test func credentialSessionPropagatesStoreFailure() async {
        let session = CredentialSession(store: FailingStore())
        do {
            _ = try await session.setToken("token")
            Issue.record("expected store failure")
        } catch let failure as ClientFailure {
            #expect(failure == .unavailable)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func apiClientBuildsAndExecutesRequests() async throws {
        let transport = ScriptedTransport { request in
            #expect(request.url?.absoluteString.contains("limit=10") == true)
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer token")
            return (Data("ok".utf8), response(200))
        }
        let session = CredentialSession(store: InMemoryTokenStore())
        let credential = try await session.setToken("token")
        let client = APIClient(configuration: TestConfiguration(), transport: transport, session: session)

        let request = try client.makeRequest(
            path: "/students",
            method: "POST",
            query: [URLQueryItem(name: "limit", value: "10")],
            body: Data("{}".utf8)
        )
        #expect(request.url?.absoluteString == "https://unit.test/base/students?limit=10")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(try await client.performAuthorized(
            path: "/students",
            method: "POST",
            query: [URLQueryItem(name: "limit", value: "10")],
            body: Data("{}".utf8)
        ) == Data("ok".utf8))
        #expect(await session.isCurrent(credential))
    }

    @Test func apiClientRejectsInsecureAndUnusableOrigins() async throws {
        let insecure = APIClient(
            configuration: TestConfiguration(apiBaseURL: URL(string: "http://unit.test")!),
            transport: ScriptedTransport { _ in (Data(), response(200)) },
            session: CredentialSession(store: InMemoryTokenStore())
        )
        do {
            _ = try insecure.makeRequest(path: "/x", method: "GET")
            Issue.record("expected insecure origin rejection")
        } catch let failure as ClientFailure {
            #expect(failure == .invalidInput("Refusing non-HTTPS API origin: unit.test"))
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        let local = APIClient(
            configuration: TestConfiguration(
                apiBaseURL: URL(string: "http://localhost:8080")!,
                httpHosts: ["localhost"]
            ),
            transport: ScriptedTransport { _ in (Data(), response(200)) },
            session: CredentialSession(store: InMemoryTokenStore())
        )
        #expect(try local.makeRequest(path: "health", method: "GET").url?.absoluteString == "http://localhost:8080/health")
    }

    @Test func apiClientMapsPublicAndAuthorizedFailures() async throws {
        let session = CredentialSession(store: InMemoryTokenStore())
        let credential = try await session.setToken("token")

        let transport = ScriptedTransport { request in
            if request.url?.path.contains("unauthorized") == true {
                return (Data("{\"detail\":\"expired\"}".utf8), response(401))
            }
            if request.url?.path.contains("conflict") == true {
                return (Data(), response(409))
            }
            return (Data("{\"error\":\"bad\"}".utf8), response(422))
        }
        let client = APIClient(configuration: TestConfiguration(), transport: transport, session: session)

        do {
            _ = try await client.performAuthorized(path: "/unauthorized", method: "GET")
            Issue.record("expected unauthenticated")
        } catch let failure as ClientFailure {
            #expect(failure == .unauthenticated)
        }
        #expect(await session.current() == nil)

        let staleSession = CredentialSession(store: InMemoryTokenStore())
        let old = try await staleSession.setToken("old")
        let current = try await staleSession.setToken("new")
        let staleClient = APIClient(configuration: TestConfiguration(), transport: transport, session: staleSession)
        do {
            try await staleClient.checkStatusForStream(response(401), credential: old)
            Issue.record("expected cancelled")
        } catch let failure as ClientFailure {
            #expect(failure == .cancelled)
        }
        #expect(await staleSession.current() == current)

        do {
            _ = try await client.performPublic(path: "/conflict", method: "POST")
            Issue.record("expected conflict")
        } catch let failure as ClientFailure {
            #expect(failure == .conflict)
        }

        do {
            _ = try await client.performPublic(path: "/invalid", method: "POST")
            Issue.record("expected remote failure")
        } catch let failure as ClientFailure {
            #expect(failure == .remote(code: 422, message: "bad"))
        }
        #expect(await staleSession.current() == current)
        _ = credential
    }

    @Test func apiClientStatusMappingAndServerDetails() throws {
        #expect(APIClient.failure(for: response(204), data: nil) == nil)
        #expect(APIClient.failure(for: response(401), data: nil) == .unauthenticated)
        #expect(APIClient.failure(for: response(401), data: Data("{\"detail\":\"login bad\"}".utf8),
                                  sessionLossOn401: false) == .remote(code: 401, message: "login bad"))
        #expect(APIClient.failure(for: response(403), data: nil) == .forbidden)
        #expect(APIClient.failure(for: response(409), data: nil) == .conflict)
        #expect(APIClient.failure(for: response(500), data: nil) == .remote(code: 500, message: "Request failed (HTTP 500)"))

        // Billing gate (402): the kit surfaces a dedicated case carrying the
        // server's localized message, both envelope shapes.
        let gateEnvelope = Data("{\"detail\":{\"code\":\"insufficient_credits\",\"message\":\"积分不足\"}}".utf8)
        #expect(APIClient.failure(for: response(402), data: gateEnvelope)
            == .insufficientCredits(message: "积分不足"))
        #expect(APIClient.failure(for: response(402), data: nil)
            == .insufficientCredits(message: "Out of credits. Please add credits to continue."))
        if case .insufficientCredits(let message) =
            APIClient.failure(for: response(402), data: gateEnvelope)! {
            #expect(message == "积分不足")
        } else {
            Issue.record("402 did not map to insufficientCredits")
        }

        #expect(APIClient.serverDetail(from: nil) == nil)
        #expect(APIClient.serverDetail(from: Data()) == nil)
        #expect(APIClient.serverDetail(from: Data("{\"error\":\"nested\"}".utf8)) == "nested")
        #expect(APIClient.serverDetail(from: Data("{\"detail\":{\"error\":\"nested detail\"}}".utf8)) == "nested detail")
        #expect(APIClient.serverDetail(from: Data("plain text".utf8)) == "plain text")

        struct Payload: Codable, Equatable { let name: String }
        let session = CredentialSession(store: InMemoryTokenStore())
        let client = APIClient(configuration: TestConfiguration(),
                               transport: ScriptedTransport { _ in (Data(), response(200)) },
                               session: session)
        #expect(try client.encode(Payload(name: "Ada")) == Data("{\"name\":\"Ada\"}".utf8))
        #expect(try client.decode(Payload.self, from: Data("{\"name\":\"Ada\"}".utf8)) == Payload(name: "Ada"))
        do {
            _ = try client.decode(Payload.self, from: Data("{}".utf8))
            Issue.record("expected invalid input")
        } catch let failure as ClientFailure {
            // The coding path lives in the associated value, not the
            // user-facing copy (userMessage is intentionally generic).
            guard case .invalidInput(let detail) = failure else {
                Issue.record("expected invalidInput, got \(failure)")
                return
            }
            #expect(detail.contains("name"))
        }
    }

    @Test func tolerantWireDecoding() throws {
        struct Lists: Decodable {
            let values: [String]?
            enum CodingKeys: String, CodingKey { case values }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                values = try Wire.stringListIfPresent(container, forKey: .values)
            }
        }
        struct Bare: Decodable { let values: [String]; init(from decoder: Decoder) throws { values = try Wire.stringList(from: decoder) } }
        struct IDs: Decodable {
            let required: String
            let optional: String?
            enum CodingKeys: String, CodingKey { case required, optional }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                required = try Wire.identifier(container, forKey: .required)
                optional = try Wire.optionalIdentifier(container, forKey: .optional)
            }
        }
        struct Flexible: Decodable { let value: Int?; init(from decoder: Decoder) throws { value = try Wire.flexibleInt(from: decoder) } }
        struct Dates: Decodable { let date: Date }

        let decoder = JSONDecoder.wire
        #expect(try decoder.decode(Lists.self, from: Data("{}".utf8)).values == nil)
        #expect(try decoder.decode(Lists.self, from: Data("{\"values\":[\"a\",\"b\"]}".utf8)).values == ["a", "b"])
        #expect(try decoder.decode(Lists.self, from: Data("{\"values\":\"[\\\"a\\\"]\"}".utf8)).values == ["a"])
        #expect(try decoder.decode(Lists.self, from: Data("{\"values\":\"a\"}".utf8)).values == ["a"])
        #expect(try decoder.decode(Lists.self, from: Data("{\"values\":\"\"}".utf8)).values == [])
        #expect(try decoder.decode(Bare.self, from: Data("null".utf8)).values == [])
        #expect(try decoder.decode(IDs.self, from: Data("{\"required\":12,\"optional\":null}".utf8)).required == "12")
        #expect(try decoder.decode(IDs.self, from: Data("{\"required\":\"abc\"}".utf8)).optional == nil)
        #expect(try decoder.decode(Flexible.self, from: Data("12".utf8)).value == 12)
        #expect(try decoder.decode(Flexible.self, from: Data("\" 42 \"".utf8)).value == 42)
        #expect(try decoder.decode(Flexible.self, from: Data("null".utf8)).value == nil)
        #expect(try decoder.decode(Dates.self, from: Data("{\"date\":\"2026-10-20T10:11:12.123Z\"}".utf8)).date.timeIntervalSince1970 > 0)
        #expect(try decoder.decode(Dates.self, from: Data("{\"date\":\"2026-10-20T10:11:12Z\"}".utf8)).date.timeIntervalSince1970 > 0)
        #expect(try decoder.decode(Dates.self, from: Data("{\"date\":\"2026-10-20 10:11:12\"}".utf8)).date.timeIntervalSince1970 > 0)
        #expect(try decoder.decode(Dates.self, from: Data("{\"date\":123.5}".utf8)).date.timeIntervalSince1970 == 123.5)
    }

    @Test func apiClientCoversRemainingFailureAndDecodingBranches() async throws {
        let session = CredentialSession(store: InMemoryTokenStore())
        let client = APIClient(
            configuration: TestConfiguration(),
            transport: ScriptedTransport { _ in
                throw URLError(.cannotConnectToHost)
            },
            session: session
        )
        do {
            _ = try await client.performAuthorized(path: "/missing", method: "GET")
            Issue.record("expected unauthenticated")
        } catch let failure as ClientFailure {
            #expect(failure == .unauthenticated)
        }

        let credential = try await session.setToken("token")
        try await client.checkStatusForStream(response(204), credential: credential)
        do {
            try await client.checkStatusForStream(response(403), credential: credential)
            Issue.record("expected forbidden")
        } catch let failure as ClientFailure {
            #expect(failure == .forbidden)
        }
        do {
            _ = try await client.performPublic(path: "/offline", method: "GET")
            Issue.record("expected unavailable")
        } catch let failure as ClientFailure {
            #expect(failure == .unavailable)
        }

        struct Payload: Codable { let value: Double }
        do {
            _ = try client.encode(Payload(value: .nan))
            Issue.record("expected encoding failure")
        } catch let failure as ClientFailure {
            #expect(failure == .invalidInput("Unencodable request"))
        }

        do {
            _ = try client.decode(Payload.self, from: Data("not-json".utf8))
            Issue.record("expected decoding failure")
        } catch let failure as ClientFailure {
            // Diagnostic prefix lives in the associated value; userMessage is
            // the generic human copy.
            guard case .invalidInput(let detail) = failure else {
                Issue.record("expected invalidInput, got \(failure)")
                return
            }
            #expect(detail.contains("Unreadable server response"))
        }
    }

    @Test func wireDecodingRejectsInvalidShapes() throws {
        struct RequiredID: Decodable {
            let id: String
            enum CodingKeys: String, CodingKey { case id }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                id = try Wire.identifier(container, forKey: .id)
            }
        }
        struct Flexible: Decodable { let value: Int?; init(from decoder: Decoder) throws { value = try Wire.flexibleInt(from: decoder) } }
        struct Bare: Decodable { let values: [String]; init(from decoder: Decoder) throws { values = try Wire.stringList(from: decoder) } }
        struct Dates: Decodable { let date: Date }

        let decoder = JSONDecoder.wire
        do {
            _ = try decoder.decode(RequiredID.self, from: Data("{\"id\":true}".utf8))
            Issue.record("expected id type mismatch")
        } catch {
            #expect(error is DecodingError)
        }
        #expect(try decoder.decode(Flexible.self, from: Data("\"not a number\"".utf8)).value == nil)
        #expect(try decoder.decode(Flexible.self, from: Data("true".utf8)).value == nil)
        do {
            _ = try decoder.decode(Bare.self, from: Data("42".utf8))
            Issue.record("expected string list mismatch")
        } catch {
            #expect(error is DecodingError)
        }
        do {
            _ = try decoder.decode(Dates.self, from: Data("{\"date\":\"not a date\"}".utf8))
            Issue.record("expected date failure")
        } catch {
            #expect(error is DecodingError)
        }
    }

    @Test func sseParserHandlesFragmentationCommentsAndLimits() throws {
        var parser = SSEParser<String>(
            maxBufferBytes: 32,
            decodeFrame: { payload in payload == "skip" ? [] : [payload] },
            isDone: { $0 == "done" }
        )
        #expect(try parser.feed(Data(": heartbeat\n\n".utf8)).isEmpty)
        #expect(try parser.feed(Data("data: one\r".utf8)).isEmpty)
        #expect(try parser.feed(Data("\ndata: two\n\n".utf8)) == ["one\ntwo"])
        #expect(try parser.feed(Data("data: done\n".utf8)).isEmpty)
        #expect(try parser.finish() == ["done"])
        #expect(parser.sawDone)
        #expect(try parser.feed(Data("event: ignored\ndata: keep\n\n".utf8)) == ["keep"])
        #expect(try parser.feed(Data("data: skip\n\n".utf8)).isEmpty)

        var limited = SSEParser<String>(maxBufferBytes: 4, decodeFrame: { [$0] })
        do {
            _ = try limited.feed(Data("data: 12345\n\n".utf8))
            Issue.record("expected buffer failure")
        } catch let failure as ClientFailure {
            // Same shape as the decode path: the diagnostic text is the
            // associated value; userMessage stays generic on purpose.
            guard case .invalidInput(let detail) = failure else {
                Issue.record("expected invalidInput, got \(failure)")
                return
            }
            #expect(detail.contains("buffer"))
        }
    }
}
