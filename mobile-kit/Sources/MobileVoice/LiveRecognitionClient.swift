import Foundation
import MobileCore

/// Live recognition over the app's WebSocket route.
///
/// The session is opened *before* the person presses: the provider handshake
/// costs close to a second, and paying it on press would delay the first
/// words past the point where the text still feels live. Audio is then fed as
/// ~100 ms PCM frames while they speak, and 'finish' asks for the final
/// sentence — measured at 0.43-0.61 s after the audio ends, against 1.5-3.5 s
/// for the batch route (docs/voice-input.md).
///
/// Failure to open is the caller's fallback signal, not an error to surface:
/// the press goes through the batch route instead.
@MainActor
public final class LiveRecognitionClient: LiveRecognitionService {
    static let path = "/api/ws/transcribe"

    private let client: APIClient
    private let makeTransport: (URLRequest) -> any WebSocketTransport
    private let readyTimeout: Duration
    /// Optional host hook checked for every event. Returning true means the
    /// bearer/account changed while this socket was active and the event must
    /// not land in the new account's draft.
    private let credentialChanged: (@Sendable () async -> Bool)?

    public init(client: APIClient, credentialChanged: (@Sendable () async -> Bool)? = nil) {
        self.client = client
        self.makeTransport = { URLSessionWebSocketTransport(request: $0) }
        self.readyTimeout = .seconds(8)
        self.credentialChanged = credentialChanged
    }

    /// Injectable socket factory, so the session logic is testable without a
    /// network (URLSessionWebSocketTask cannot be driven by URLProtocol).
    init(client: APIClient,
         makeTransport: @escaping (URLRequest) -> any WebSocketTransport,
         readyTimeout: Duration = .seconds(8),
         credentialChanged: (@Sendable () async -> Bool)? = nil) {
        self.client = client
        self.makeTransport = makeTransport
        self.readyTimeout = readyTimeout
        self.credentialChanged = credentialChanged
    }

    public func openSession() async throws -> any LiveRecognitionSession {
        guard let credential = await client.session.current() else {
            throw ClientFailure.unauthenticated
        }
        let request = try socketRequest(token: credential.token)
        let transport = makeTransport(request)
        let isCurrent: @Sendable () async -> Bool = { [session = client.session] in
            await session.isCurrent(credential)
        }
        let session = LiveLiveRecognitionSession(
            transport: transport, isCurrent: isCurrent,
            credentialChanged: credentialChanged
        )
        do {
            try await session.open(timeout: readyTimeout)
        } catch {
            await session.cancel()
            throw error
        }
        return session
    }

    /// The same origin the REST client uses, with a socket scheme. Building it
    /// from makeRequest keeps one definition of the base URL, and therefore
    /// one place where a non-HTTPS origin is refused.
    private func socketRequest(token: String) throws -> URLRequest {
        var request = try client.makeRequest(path: Self.path, method: "GET")
        guard let url = request.url,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else {
            throw ClientFailure.invalidInput("Unusable realtime path")
        }
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        guard let socketURL = components.url else {
            throw ClientFailure.invalidInput("Unusable realtime URL")
        }
        request.url = socketURL
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }
}

/// What the session needs from a socket. The URLSession implementation is the
/// only production conformer; tests inject a scripted one.
protocol WebSocketTransport: AnyObject, Sendable {
    func connect() async
    func send(data: Data) async throws
    func send(text: String) async throws
    /// Next text frame, or nil when the peer closed.
    func receive() async throws -> String?
    func close() async
}

final class URLSessionWebSocketTransport: WebSocketTransport, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(request: URLRequest, urlSession: URLSession = .shared) {
        self.task = urlSession.webSocketTask(with: request)
    }

    func connect() async {
        task.resume()
    }

    func send(data: Data) async throws {
        try await task.send(.data(data))
    }

    func send(text: String) async throws {
        try await task.send(.string(text))
    }

    func receive() async throws -> String? {
        switch try await task.receive() {
        case .string(let text):
            return text
        case .data(let data):
            return String(data: data, encoding: .utf8)
        @unknown default:
            return nil
        }
    }

    func close() async {
        task.cancel(with: .goingAway, reason: nil)
    }
}

/// One live recognition session. Owns the receive pump: frames are read off
/// the socket on one task and republished as either startup handshake results
/// or transcript events, so the caller never races two readers.
@MainActor
final class LiveLiveRecognitionSession: LiveRecognitionSession {
    let events: AsyncStream<LiveRecognitionEvent>
    private let continuation: AsyncStream<LiveRecognitionEvent>.Continuation

    /// How long the finish frame may take before the caller gives up on it.
    private static let defaultFinishTimeout: Duration = LiveRecognitionTiming.finishSendTimeout

    private let transport: any WebSocketTransport
    private let isCurrent: @Sendable () async -> Bool
    private let credentialChanged: (@Sendable () async -> Bool)?
    private var pump: Task<Void, Never>?
    private var startup = StartupGate()
    private var closed = false

    init(transport: any WebSocketTransport,
         isCurrent: @escaping @Sendable () async -> Bool,
         credentialChanged: (@Sendable () async -> Bool)? = nil) {
        self.transport = transport
        self.isCurrent = isCurrent
        self.credentialChanged = credentialChanged
        var continuation: AsyncStream<LiveRecognitionEvent>.Continuation!
        self.events = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    /// Connects and waits for the server's "ready", so opening either yields a
    /// usable session or throws for the caller to fall back to batch.
    func open(timeout: Duration) async throws {
        guard !closed else { throw ClientFailure.unavailable }
        await transport.connect()
        pump = Task { [weak self] in await self?.run() }
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.startup.settle(.timedOut)
        }
        switch await startup.wait() {
        case .ready:
            return
        case .timedOut:
            await close()
            throw ClientFailure.unavailable
        case .failed(let code, let message, let transportLevel):
            await close()
            throw transportLevel
                ? ClientFailure.unavailable
                : ClientFailure.invalidInput("\(code): \(message)")
        }
    }

    func send(audio: Data) async {
        // Frames are forwarded as they arrive; a mid-session failure ends the
        // event stream so the controller can fall back for this press.
        guard !closed else { return }
        do {
            try await transport.send(data: audio)
        } catch {
            await finishStream()
        }
    }

    func finish(timeout: Duration = LiveRecognitionTiming.finishSendTimeout) async {
        // Send exactly once, bounded even if the socket is dead. Leave the
        // receive pump alive after a successful send so the final/done
        // sequence can still arrive.
        guard !closed else { return }
        let sent = await withTaskGroup(of: Bool.self) { group in
            group.addTask { [transport] in
                do {
                    try await transport.send(text: "{\"type\":\"finish\"}")
                    return true
                } catch {
                    return false
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        if !sent {
            await finishStream()
        }
    }

    func cancel() async {
        // Cancellation is local by design: the socket is dropped without a
        // finish frame, so the provider never finalizes a transcript.
        await close()
    }

    private func run() async {
        while !Task.isCancelled {
            let text: String?
            do {
                text = try await transport.receive()
            } catch {
                await startup.settle(.failed(code: "transport", message: "\(error)",
                                             transportLevel: true))
                await finishStream()
                return
            }
            guard let text else {
                await startup.settle(.failed(code: "closed", message: "socket closed",
                                             transportLevel: true))
                await finishStream()
                return
            }
            guard let message = StreamServerMessage(raw: text) else { continue }
            switch message.kind {
            case .ready:
                startup.settle(.ready)
            case .partial:
                await yield(.partial(message.text), ifCurrent: true)
            case .final:
                await yield(.final(message.text), ifCurrent: true)
            case .done:
                await finishStream()
                return
            case .error:
                await startup.settle(.failed(code: message.code, message: message.text,
                                             transportLevel: false))
                await finishStream()
                return
            }
        }
    }

    /// A transcript is dropped when the account changed mid-recognition: the
    /// same staleness rule the REST client and chat stream follow.
    private func yield(_ event: LiveRecognitionEvent, ifCurrent: Bool) async {
        if ifCurrent, !(await isCurrent()) {
            await finishStream()
            return
        }
        if ifCurrent, let credentialChanged, await credentialChanged() {
            await finishStream()
            return
        }
        continuation.yield(event)
    }

    private func finishStream() async {
        guard !closed else { return }
        closed = true
        pump?.cancel()
        pump = nil
        continuation.finish()
        await transport.close()
    }

    private func close() async {
        guard !closed else { return }
        closed = true
        pump?.cancel()
        pump = nil
        continuation.finish()
        await transport.close()
    }
}

/// The startup handshake resolves exactly once, whether the pump or the
/// timeout gets there first.
@MainActor
final class StartupGate {
    enum Outcome {
        case ready
        case timedOut
        case failed(code: String, message: String, transportLevel: Bool)
    }

    private var resume: ((Outcome) -> Void)?
    private var settled: Outcome?

    func settle(_ outcome: Outcome) {
        if let resume {
            self.resume = nil
            resume(outcome)
        } else if settled == nil {
            settled = outcome
        }
    }

    func wait() async -> Outcome {
        if let settled { return settled }
        return await withCheckedContinuation { continuation in
            resume = { continuation.resume(returning: $0) }
        }
    }
}

/// Decodes the server's compact control frames. Unknown kinds are ignored so a
/// newer server can add messages without breaking an older client.
struct StreamServerMessage {
    enum Kind {
        case ready
        case partial
        case final
        case done
        case error
    }

    let kind: Kind
    let text: String
    let code: String

    init?(raw: String) {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let payload = object as? [String: Any],
              let type = payload["type"] as? String
        else {
            return nil
        }
        switch type {
        case "ready": kind = .ready
        case "partial": kind = .partial
        case "final": kind = .final
        case "done": kind = .done
        case "error": kind = .error
        default: return nil
        }
        text = (payload["text"] as? String) ?? (payload["message"] as? String) ?? ""
        code = (payload["code"] as? String) ?? "upstream"
    }
}