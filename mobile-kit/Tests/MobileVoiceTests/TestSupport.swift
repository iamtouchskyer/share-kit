import Foundation
@testable import MobileCore
@testable import MobileVoice

/// Scripted transport for service-level tests. No real network involved.
final class MockTransport: Transporting, @unchecked Sendable {
    private(set) var dataCalls = 0
    let dataHandler: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)
    let streamHandler: @Sendable (URLRequest) async throws
        -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>)

    init(
        dataHandler: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse),
        streamHandler: @escaping @Sendable (URLRequest) async throws
            -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>)
    ) {
        self.dataHandler = dataHandler
        self.streamHandler = streamHandler
    }

    convenience init(status: Int = 200, body: Data) {
        self.init(
            dataHandler: { _ in (body, Self.response(status)) },
            streamHandler: { _ in (Self.response(status), AsyncThrowingStream { $0.finish() }) }
        )
    }

    static func response(_ status: Int, url: String = "https://unit.test/api") -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: url)!, statusCode: status, httpVersion: nil, headerFields: nil)!
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        dataCalls += 1
        return try dataHandler(request)
    }

    func stream(for request: URLRequest) async throws
        -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        try await streamHandler(request)
    }
}

/// The smallest configuration the client accepts: one origin, no plain HTTP.
struct TestConfiguration: ClientConfiguration {
    let apiBaseURL = URL(string: "https://unit.test")!

    func allowsHTTPHost(_ host: String?) -> Bool { false }
}

func makeClient(transport: Transporting, store: TokenStoring = InMemoryTokenStore())
    -> (APIClient, CredentialSession) {
    let session = CredentialSession(store: store)
    return (APIClient(configuration: TestConfiguration(), transport: transport, session: session),
            session)
}

func chunkStream(_ chunks: [Data], gate: (@Sendable (Int) async -> Void)? = nil)
    -> AsyncThrowingStream<Data, Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            for (index, chunk) in chunks.enumerated() {
                await gate?(index)
                continuation.yield(chunk)
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in
            task.cancel()
        }
    }
}
