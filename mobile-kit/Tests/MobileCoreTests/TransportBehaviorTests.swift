import Foundation
import Testing
@testable import MobileCore

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, [Data]))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let (response, chunks) = try Self.handler!(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            for chunk in chunks {
                client?.urlProtocol(self, didLoad: chunk)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func response(_ status: Int = 200) -> HTTPURLResponse {
    HTTPURLResponse(url: URL(string: "https://unit.test/api")!,
                    statusCode: status, httpVersion: nil, headerFields: nil)!
}

@Suite("Transport behavior", .serialized)
struct TransportBehaviorTests {
    private func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return config
    }

    @Test func responsePumpBridgesResponseAndBodyChunks() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.url?.path == "/pump")
            return (response(201), [Data("one".utf8), Data("two".utf8)])
        }
        defer { StubURLProtocol.handler = nil }
        let pump = ResponsePump(policyCheck: { _, _ in .follow },
                                sessionConfiguration: configuration())
        let (http, stream) = try await pump.start(
            request: URLRequest(url: URL(string: "https://unit.test/pump")!)
        )
        #expect(http.statusCode == 201)
        var body = Data()
        for try await chunk in stream { body.append(chunk) }
        #expect(body == Data("onetwo".utf8))
    }

    @Test func responsePumpRejectsNonOriginRedirects() {
        let pump = ResponsePump(policyCheck: RedirectPolicy.decision)
        let original = URL(string: "https://unit.test/start")!
        let task = URLSession.shared.dataTask(with: URLRequest(url: original))
        let redirect = response(302)
        var followed: URLRequest?
        pump.urlSession(URLSession.shared, task: task,
                        willPerformHTTPRedirection: redirect,
                        newRequest: URLRequest(url: URL(string: "https://evil.test/steal")!)) {
            followed = $0
        }
        #expect(followed == nil)

        let candidate = URLRequest(url: URL(string: "https://unit.test/next")!)
        pump.urlSession(URLSession.shared, task: task,
                        willPerformHTTPRedirection: redirect,
                        newRequest: candidate) { followed = $0 }
        #expect(followed?.url == candidate.url)
    }


    @Test func urlSessionTransportRedirectUsesThePolicy() {
        let transport = URLSessionTransport(configuration: configuration())
        let task = URLSession.shared.dataTask(
            with: URLRequest(url: URL(string: "https://unit.test/start")!)
        )
        var followed: URLRequest?
        transport.urlSession(
            URLSession.shared,
            task: task,
            willPerformHTTPRedirection: response(302),
            newRequest: URLRequest(url: URL(string: "https://unit.test/next")!)
        ) { followed = $0 }
        #expect(followed?.url?.path == "/next")

        followed = URLRequest(url: URL(string: "https://unit.test/sentinel")!)
        transport.urlSession(
            URLSession.shared,
            task: task,
            willPerformHTTPRedirection: response(302),
            newRequest: URLRequest(url: URL(string: "https://evil.test/next")!)
        ) { followed = $0 }
        #expect(followed == nil)
    }

    @Test func urlSessionTransportStreamReusesBaseSessionAndDeliversChunks() async throws {
        StubURLProtocol.handler = { request in
            #expect(request.url?.path == "/sse")
            return (response(200), [Data("data: a\n\n".utf8), Data("data: b\n\n".utf8)])
        }
        defer { StubURLProtocol.handler = nil }
        let transport = URLSessionTransport(configuration: configuration())
        let (http, stream) = try await transport.stream(
            for: URLRequest(url: URL(string: "https://unit.test/sse")!)
        )
        #expect(http.statusCode == 200)
        var body = Data()
        for try await chunk in stream { body.append(chunk) }
        #expect(body == Data("data: a\n\ndata: b\n\n".utf8))
    }
}
