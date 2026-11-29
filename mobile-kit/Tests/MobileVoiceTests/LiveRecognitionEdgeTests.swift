import Foundation
import Testing
@testable import MobileCore
@testable import MobileVoice

private final class RelayFailureSocket: WebSocketTransport, @unchecked Sendable {
    enum Mode: Equatable { case sendData, receiveImmediately }
    let mode: Mode
    private(set) var closed = false
    private var readySent = false
    private let closeSignal: AsyncStream<Void>
    private let closeContinuation: AsyncStream<Void>.Continuation
    init(_ mode: Mode) {
        self.mode = mode
        var continuation: AsyncStream<Void>.Continuation!
        closeSignal = AsyncStream { continuation = $0 }
        closeContinuation = continuation
    }
    func connect() async {}
    func send(data: Data) async throws {
        if mode == .sendData { throw ClientFailure.unavailable }
    }
    func send(text: String) async throws {}
    func receive() async throws -> String? {
        if mode == .receiveImmediately { throw ClientFailure.unavailable }
        if mode == .sendData {
            if !readySent {
                readySent = true
                return "{\"type\":\"ready\"}"
            }
            for await _ in closeSignal { break }
            return nil
        }
        return "{\"type\":\"ready\"}"
    }
    func close() async {
        closed = true
        closeContinuation.yield(())
    }
}

@Suite("Relay live recognition edge cases", .serialized)
@MainActor
struct LiveRecognitionEdgeTests {
    @Test func receiveFailureFailsOpenAndClosesSocket() async {
        let socket = RelayFailureSocket(.receiveImmediately)
        let session = LiveLiveRecognitionSession(transport: socket, isCurrent: { true })
        do {
            try await session.open(timeout: .seconds(1))
            Issue.record("expected receive failure")
        } catch let failure as ClientFailure {
            #expect(failure == .unavailable)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(socket.closed)
    }

    @Test func staleAccountDropsTranscriptsAndCloses() async {
        let socket = ScriptedSocket([
            "{\"type\":\"ready\"}",
            "{\"type\":\"partial\",\"text\":\"private\"}",
            "{\"type\":\"done\"}",
        ])
        let session = LiveLiveRecognitionSession(transport: socket, isCurrent: { false })
        do {
            try await session.open(timeout: .seconds(1))
        } catch {
            Issue.record("unexpected open error: \(error)")
            return
        }
        var events: [LiveRecognitionEvent] = []
        for await event in session.events { events.append(event) }
        #expect(events.isEmpty)
        #expect(socket.closed)
    }

    @Test func midStreamSendFailureEndsTheEventStream() async throws {
        let socket = RelayFailureSocket(.sendData)
        let session = LiveLiveRecognitionSession(transport: socket, isCurrent: { true })
        try await session.open(timeout: .seconds(1))
        await session.send(audio: Data([1]))
        var events: [LiveRecognitionEvent] = []
        for await event in session.events { events.append(event) }
        #expect(events.isEmpty)
        #expect(socket.closed)
    }

    @Test func streamMessageParserRejectsUnknownAndMalformedShapes() {
        #expect(StreamServerMessage(raw: "not-json") == nil)
        #expect(StreamServerMessage(raw: "{}") == nil)
        #expect(StreamServerMessage(raw: "{\"type\":\"newer\"}") == nil)
        let message = StreamServerMessage(raw: "{\"type\":\"error\",\"message\":\"bad\"}")
        #expect(message?.kind == .error)
        #expect(message?.text == "bad")
        #expect(message?.code == "upstream")
    }
}
