import Foundation
import Testing
@testable import MobileCore
@testable import MobileVoice

private final class FailingDirectSocket: WebSocketTransport, @unchecked Sendable {
    enum Failure: Equatable { case textSend, dataSend, receive }
    var failure: Failure
    private(set) var closed = false
    init(_ failure: Failure) { self.failure = failure }
    func connect() async {}
    func send(data: Data) async throws {
        if failure == .dataSend { throw ClientFailure.unavailable }
    }
    func send(text: String) async throws {
        if failure == .textSend { throw ClientFailure.unavailable }
    }
    func receive() async throws -> String? {
        if failure == .receive { throw ClientFailure.unavailable }
        return "{\"header\":{\"event\":\"task-started\"}}"
    }
    func close() async { closed = true }
}

@Suite("DirectDashScopeClient", .serialized)
@MainActor
struct DirectDashScopeClientTests {
    private func tokenBody(_ token: String = "temporary-key", expiresAt: Int? = nil) -> Data {
        let expiry = expiresAt ?? Int(Date().timeIntervalSince1970) + 600
        return Data("{\"token\":\"\(token)\",\"expires_at\":\(expiry)}".utf8)
    }

    private struct Harness {
        let service: DirectDashScopeClient
        let socket: ScriptedSocket
        let box: SocketRequestBox
    }

    private func harness(_ incoming: [String], timeout: Duration = .seconds(1)) -> Harness {
        let socket = ScriptedSocket(incoming)
        let box = SocketRequestBox()
        let service = DirectDashScopeClient(
            apiKey: "direct-key",
            makeTransport: { request in
                box.request = request
                return socket
            },
            readyTimeout: timeout
        )
        return Harness(service: service, socket: socket, box: box)
    }

    /// Collects the stream until it closes, with a hard cap so a stream that
    /// fails to finish surfaces as a clear assertion instead of a hung test
    /// that the runner kills later (which looked like an unrelated flake).
    private func collect(
        _ stream: AsyncStream<LiveRecognitionEvent>,
        timeout: Duration = .seconds(2)
    ) async -> [LiveRecognitionEvent] {
        await withTaskGroup(of: [LiveRecognitionEvent]?.self) { group in
            group.addTask {
                var events: [LiveRecognitionEvent] = []
                for await event in stream { events.append(event) }
                return events
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            var result: [LiveRecognitionEvent] = []
            for await value in group {
                if let value {
                    result = value
                    group.cancelAll()
                    return result
                }
                group.cancelAll()
                return result
            }
            return result
        }
    }

    @Test func opensDirectEndpointAndSendsRunTask() async throws {
        let harness = harness(["{\"header\":{\"event\":\"task-started\"}}"])
        let session = try await harness.service.openSession()

        let request = try #require(harness.box.request)
        #expect(request.url == DirectDashScopeClient.endpoint)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "bearer direct-key")
        #expect(request.value(forHTTPHeaderField: "X-DashScope-DataInspection") == "enable")
        #expect(harness.socket.sentText.count == 1)
        #expect(harness.socket.sentText[0].contains("\"action\":\"run-task\""))
        #expect(harness.socket.sentText[0].contains("\"sample_rate\":16000"))
        await session.cancel()
        #expect(harness.socket.closed)
    }

    @Test func publishesPartialAndFinalSentencesThenClosesOnTaskFinished() async throws {
        let harness = harness([
            "{\"header\":{\"event\":\"task-started\"}}",
            "not-json",
            "{\"header\":{\"event\":\"ignored\"}}",
            "{\"header\":{\"event\":\"result-generated\"},\"payload\":{\"output\":{\"sentence\":{\"text\":\"hel\",\"sentence_end\":false}}}}",
            "{\"header\":{\"event\":\"result-generated\"},\"payload\":{\"output\":{\"sentence\":{\"text\":\"hello\",\"sentence_end\":true}}}}",
            "{\"header\":{\"event\":\"result-generated\"},\"payload\":{\"output\":{\"sentence\":{\"text\":\"\",\"sentence_end\":true}}}}",
            "{\"header\":{\"event\":\"task-finished\"}}",
        ])
        let session = try await harness.service.openSession()

        let events = await collect(session.events)
        #expect(events == [.partial("hel"), .final("hello")])
        #expect(harness.socket.closed)
    }

    @Test func sendsAudioAndFinishFrame() async throws {
        let harness = harness([
            "{\"header\":{\"event\":\"task-started\"}}",
            "{\"header\":{\"event\":\"task-finished\"}}",
        ])
        let session = try await harness.service.openSession()
        await session.send(audio: Data([1, 2, 3]))
        await session.finish(timeout: .milliseconds(10))

        #expect(harness.socket.sentData == [Data([1, 2, 3])])
        #expect(harness.socket.sentText.contains { $0.contains("\"action\":\"finish-task\"") })
        _ = await collect(session.events)
    }

    @Test func sendFailuresCloseAndSurfaceUnavailable() async throws {
        let textFailure = FailingDirectSocket(.textSend)
        let textService = DirectDashScopeClient(apiKey: "key", makeTransport: { _ in textFailure })
        do {
            _ = try await textService.openSession()
            Issue.record("expected send failure")
        } catch let failure as ClientFailure {
            #expect(failure == .unavailable)
        }
        #expect(textFailure.closed)

        let dataFailure = FailingDirectSocket(.dataSend)
        let dataService = DirectDashScopeClient(apiKey: "key", makeTransport: { _ in dataFailure })
        let session = try await dataService.openSession()
        await session.send(audio: Data([1]))
        _ = await collect(session.events)
        #expect(dataFailure.closed)
    }

    @Test func receiveFailureFailsStartupAndClosesStream() async {
        let socket = FailingDirectSocket(.receive)
        let service = DirectDashScopeClient(apiKey: "key", makeTransport: { _ in socket })
        do {
            _ = try await service.openSession()
            Issue.record("expected receive failure")
        } catch let failure as ClientFailure {
            #expect(failure == .invalidInput("transport: unavailable"))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(socket.closed)
    }

    @Test func taskFailureFailsOpen() async {
        let harness = harness([
            "{\"header\":{\"event\":\"task-failed\",\"error_message\":\"provider down\"}}"
        ])
        do {
            _ = try await harness.service.openSession()
            Issue.record("expected task failure")
        } catch let failure as ClientFailure {
            #expect(failure == .invalidInput("task-failed: provider down"))
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        #expect(harness.socket.closed)
    }

    @Test func fetchesTemporaryKeyBeforeDirectSocket() async throws {
        let body = tokenBody()
        let (client, credentialSession) = makeClient(
            transport: MockTransport(status: 200, body: body)
        )
        _ = try await credentialSession.setToken("app-session")
        let socket = ScriptedSocket(["{\"header\":{\"event\":\"task-started\"}}"])
        let box = SocketRequestBox()
        let service = DirectDashScopeClient(client: client, makeTransport: { request in
            box.request = request
            return socket
        })

        let opened = try await service.openSession()
        let request = try #require(box.request)
        #expect(request.url == DirectDashScopeClient.endpoint)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "bearer temporary-key")
        #expect(await service.refreshCredential() == false)
        await opened.cancel()
    }

    @Test func reusesUnexpiredTokenUntilTheAccountChanges() async throws {
        let transport = MockTransport(status: 200, body: tokenBody())
        let (client, session) = makeClient(transport: transport)
        _ = try await session.setToken("first-account")
        let credentials = DirectVoiceCredential(client: client)

        let first = try await credentials.issue()
        let second = try await credentials.issue()
        #expect(first.0 == second.0)
        #expect(transport.dataCalls == 1)

        _ = try await session.setToken("second-account")
        #expect(await credentials.changed())
        _ = try await credentials.issue()
        #expect(transport.dataCalls == 2)
    }

    @Test func refusesSocketWhenAppSessionIsMissing() async {
        let (client, _) = makeClient(
            transport: MockTransport(status: 200, body: tokenBody())
        )
        let service = DirectDashScopeClient(client: client, makeTransport: { _ in
            Issue.record("must not create a socket")
            return ScriptedSocket([])
        })
        do {
            _ = try await service.openSession()
            Issue.record("expected authentication failure")
        } catch let failure as ClientFailure {
            #expect(failure == .unauthenticated)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test func refusesMalformedOrFailedTokenExchange() async throws {
        let answers = [(200, Data("{}".utf8)),
                       (503, Data("{\"detail\":\"offline\"}".utf8)),
                       (200, tokenBody(expiresAt: 1))]
        for (status, body) in answers {
            let (client, credentialSession) = makeClient(
                transport: MockTransport(status: status, body: body)
            )
            _ = try await credentialSession.setToken("app-session")
            let service = DirectDashScopeClient(client: client, makeTransport: { _ in
                Issue.record("must not create a socket")
                return ScriptedSocket([])
            })
            do {
                _ = try await service.openSession()
                Issue.record("expected token exchange failure")
            } catch let failure as ClientFailure {
                if status == 200 {
                    #expect(failure == .invalidInput("Unreadable voice credential"))
                } else {
                    #expect(failure == .remote(code: 503, message: "offline"))
                }
            }
        }
    }

    @Test func accountChangeClosesPrewarmedDirectSocket() async throws {
        let body = tokenBody()
        let (client, credentialSession) = makeClient(
            transport: MockTransport(status: 200, body: body)
        )
        _ = try await credentialSession.setToken("first-account")
        let socket = ScriptedSocket(["{\"header\":{\"event\":\"task-started\"}}"])
        let service = DirectDashScopeClient(client: client, makeTransport: { _ in socket })
        let opened = try await service.openSession()

        _ = try await credentialSession.setToken("second-account")
        #expect(await service.refreshCredential())
        await opened.send(audio: Data([1, 2, 3]))
        #expect(socket.sentData.isEmpty)
        #expect(socket.closed)
    }

}
