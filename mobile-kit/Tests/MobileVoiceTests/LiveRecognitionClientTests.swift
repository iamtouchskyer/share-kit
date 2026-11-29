import Foundation
import Testing
import MobileCore
@testable import MobileVoice

/// Scripted socket: the test decides what the server "sends" and records what
/// the client wrote. URLSessionWebSocketTask cannot be driven by URLProtocol,
/// so the session talks to this instead.
final class ScriptedSocket: WebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var incoming: [String]
    private var dataFrames: [Data] = []
    private var textFrames: [String] = []
    private var isClosed = false
    var receiveError: Error?

    init(_ incoming: [String]) {
        self.incoming = incoming
    }

    var sentData: [Data] { lock.withLock { dataFrames } }
    var sentText: [String] { lock.withLock { textFrames } }
    var closed: Bool { lock.withLock { isClosed } }

    func connect() async {}

    func send(data: Data) async throws {
        lock.withLock { dataFrames.append(data) }
    }

    func send(text: String) async throws {
        lock.withLock { textFrames.append(text) }
    }

    func receive() async throws -> String? {
        if let receiveError { throw receiveError }
        // Keep an idle, open socket open until the test sends a control frame
        // or explicitly closes it. Returning nil immediately models a remote
        // close and raced the finish assertion.
        for _ in 0..<10_000 {
            if let next = lock.withLock({ incoming.isEmpty ? nil : incoming.removeFirst() }) {
                return next
            }
            if closed || !textFrames.isEmpty { return nil }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return nil
    }

    func close() async {
        lock.withLock { isClosed = true }
    }
}

/// Hand the request the service built back to the test across the sendable
/// factory boundary.
final class SocketRequestBox: @unchecked Sendable {
    var request: URLRequest?
}

@Suite("LiveRecognitionClient")
@MainActor
struct LiveRecognitionClientTests {
    private struct Harness {
        let service: LiveRecognitionClient
        let socket: ScriptedSocket
        let box: SocketRequestBox
    }

    private func harness(_ incoming: [String], authenticated: Bool = true,
                         timeout: Duration = .seconds(2),
                         credentialChanged: (@Sendable () async -> Bool)? = nil) async throws -> Harness {
        let socket = ScriptedSocket(incoming)
        let box = SocketRequestBox()
        let (client, session) = makeClient(
            transport: MockTransport(status: 200, body: Data())
        )
        if authenticated {
            _ = try await session.setToken("tok")
        }
        let service = LiveRecognitionClient(
            client: client,
            makeTransport: { request in
                box.request = request
                return socket
            },
            readyTimeout: timeout,
            credentialChanged: credentialChanged
        )
        return Harness(service: service, socket: socket, box: box)
    }

    private func collect(_ stream: AsyncStream<LiveRecognitionEvent>) async
        -> [LiveRecognitionEvent] {
        var events: [LiveRecognitionEvent] = []
        for await event in stream {
            events.append(event)
        }
        return events
    }

    @Test func opensTheSocketRouteWithTheBearerToken() async throws {
        let harness = try await harness(["{\"type\":\"ready\"}"])

        _ = try await harness.service.openSession()

        let request = try #require(harness.box.request)
        #expect(request.url?.absoluteString == "wss://unit.test/api/ws/transcribe")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer tok")
    }

    @Test func aStartupErrorThrowsSoThePressFallsBackToBatch() async throws {
        let harness = try await harness([
            "{\"type\":\"error\",\"code\":\"not_configured\",\"message\":\"no key\"}"
        ])

        do {
            _ = try await harness.service.openSession()
            Issue.record("expected the handshake to fail")
        } catch let failure as ClientFailure {
            #expect(failure == .invalidInput("not_configured: no key"))
        }
    }

    @Test func aSilentSocketTimesOutInsteadOfHangingThePress() async throws {
        let harness = try await harness([], timeout: .milliseconds(50))

        do {
            _ = try await harness.service.openSession()
            Issue.record("expected the handshake to time out")
        } catch let failure as ClientFailure {
            #expect(failure == .unavailable)
        }
        #expect(harness.socket.closed)
    }

    @Test func publishesPartialsThenTheFinalSentence() async throws {
        let harness = try await harness([
            "{\"type\":\"ready\"}",
            "{\"type\":\"partial\",\"text\":\"我想\"}",
            "{\"type\":\"partial\",\"text\":\"我想申请\"}",
            "{\"type\":\"final\",\"text\":\"我想申请计算机科学\"}",
            "{\"type\":\"done\"}",
        ])
        let session = try await harness.service.openSession()

        let events = await collect(session.events)

        #expect(events == [
            .partial("我想"),
            .partial("我想申请"),
            .final("我想申请计算机科学"),
        ])
    }

    @Test func credentialChangeDropsAnInflightFinalAndClosesTheSocket() async throws {
        let harness = try await harness([
            "{\"type\":\"ready\"}",
            "{\"type\":\"final\",\"text\":\"must not leak\"}",
        ], credentialChanged: { true })
        let session = try await harness.service.openSession()
        let events = await collect(session.events)

        #expect(events.isEmpty)
        #expect(harness.socket.closed)
    }

    @Test func audioFramesGoOutUntouchedAndFinishAsksForTheFinal() async throws {
        let harness = try await harness([
            "{\"type\":\"ready\"}",
        ])
        let session = try await harness.service.openSession()
        let frame = Data("pcm-frame".utf8)

        await session.send(audio: frame)
        await session.finish(timeout: .seconds(2))

        #expect(harness.socket.sentData == [frame])
        #expect(harness.socket.sentText == ["{\"type\":\"finish\"}"])
    }

    @Test func cancelClosesWithoutAskingForAFinal() async throws {
        let harness = try await harness(["{\"type\":\"ready\"}"])
        let session = try await harness.service.openSession()

        await session.cancel()

        #expect(harness.socket.closed)
        #expect(harness.socket.sentText.isEmpty,
                "cancellation must never ask the provider to finalize")
    }

    @Test func aSocketThatClosesMidStreamEndsTheEvents() async throws {
        let harness = try await harness([
            "{\"type\":\"ready\"}",
            "{\"type\":\"partial\",\"text\":\"我\"}",
        ])
        let session = try await harness.service.openSession()

        let events = await collect(session.events)

        #expect(events == [.partial("我")])
    }

    @Test func anUnknownMessageKindIsIgnored() async throws {
        let harness = try await harness([
            "{\"type\":\"ready\"}",
            "{\"type\":\"keepalive\"}",
            "{\"type\":\"final\",\"text\":\"好\"}",
            "{\"type\":\"done\"}",
        ])
        let session = try await harness.service.openSession()

        #expect(await collect(session.events) == [.final("好")])
    }

    @Test func unauthenticatedSessionsAreRejectedBeforeAnythingOpens() async throws {
        let harness = try await harness(["{\"type\":\"ready\"}"],
                                       authenticated: false)

        do {
            _ = try await harness.service.openSession()
            Issue.record("expected an unauthenticated failure")
        } catch let failure as ClientFailure {
            #expect(failure == .unauthenticated)
        }
        #expect(harness.box.request == nil)
    }

    @Test func aTranscriptFromASwitchedAccountIsDropped() async throws {
        let socket = ScriptedSocket([
            "{\"type\":\"ready\"}",
            "{\"type\":\"partial\",\"text\":\"我想\"}",
            "{\"type\":\"done\"}",
        ])
        let session = LiveLiveRecognitionSession(
            transport: socket, isCurrent: { false }
        )

        try await session.open(timeout: .seconds(2))
        let events = await collect(session.events)

        #expect(events.isEmpty, "a late transcript may not land in a new account")
    }
}
