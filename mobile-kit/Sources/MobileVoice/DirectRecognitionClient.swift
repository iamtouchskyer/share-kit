import Foundation
import MobileCore

/// Direct DashScope real-time ASR. A host may fetch a short-lived credential
/// before opening the socket; audio still travels straight to DashScope.
///
/// Wire protocol (established by scripts/probe_realtime_asr.py):
///
///     on connect   {"header":{"action":"run-task","task_id":...,"streaming":"duplex"},
///                   "payload":{"task_group":"audio","task":"asr","function":"recognition",
///                              "model":"paraformer-realtime-v2",
///                              "parameters":{"format":"pcm","sample_rate":16000,
///                                            "language_hints":["zh","en"]},"input":{}}}
///     audio        binary PCM16 LE frames (16 kHz mono, ~100 ms each)
///     end          {"header":{"action":"finish-task","task_id":...},"payload":{"input":{}}}
///     events       header.event: task-started | result-generated | task-finished | task-failed
///                  result-generated carries payload.output.sentence{text,sentence_end}
@MainActor
public final class DirectDashScopeClient: LiveRecognitionService, LiveRecognitionCredentialRefreshing {
    static let endpoint = URL(string: "wss://dashscope.aliyuncs.com/api-ws/v1/inference")!

    private let apiKey: String?
    private let credentials: DirectVoiceCredential?
    private let makeTransport: (URLRequest) -> any WebSocketTransport
    private let readyTimeout: Duration

    public init(apiKey: String) {
        self.apiKey = apiKey
        self.credentials = nil
        self.makeTransport = { URLSessionWebSocketTransport(request: $0) }
        self.readyTimeout = .seconds(8)
    }

    public init(client: APIClient) {
        self.apiKey = nil
        self.credentials = DirectVoiceCredential(client: client)
        self.makeTransport = { URLSessionWebSocketTransport(request: $0) }
        self.readyTimeout = .seconds(8)
    }

    /// Injectable socket factory, mirroring the relay client's test seam.
    init(apiKey: String,
         makeTransport: @escaping (URLRequest) -> any WebSocketTransport,
         readyTimeout: Duration = .seconds(8)) {
        self.apiKey = apiKey
        self.credentials = nil
        self.makeTransport = makeTransport
        self.readyTimeout = readyTimeout
    }

    init(client: APIClient,
         makeTransport: @escaping (URLRequest) -> any WebSocketTransport,
         readyTimeout: Duration = .seconds(8)) {
        self.apiKey = nil
        self.credentials = DirectVoiceCredential(client: client)
        self.makeTransport = makeTransport
        self.readyTimeout = readyTimeout
    }

    public func openSession() async throws -> any LiveRecognitionSession {
        let issued = try await credentials?.issue()
        guard let key = issued?.0 ?? apiKey else { throw ClientFailure.unavailable }
        var request = URLRequest(url: Self.endpoint)
        request.setValue("bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("enable", forHTTPHeaderField: "X-DashScope-DataInspection")
        let transport = makeTransport(request)
        let session = DirectDashScopeSession(transport: transport, isCurrent: issued?.1)
        try await session.open(timeout: readyTimeout)
        return session
    }

    public func refreshCredential() async -> Bool {
        await credentials?.changed() ?? false
    }
}

/// One direct recognition session. Owns the receive pump: the socket is read on
/// one task and republished as startup results or transcript events.
@MainActor
final class DirectDashScopeSession: LiveRecognitionSession {
    let events: AsyncStream<LiveRecognitionEvent>
    private let continuation: AsyncStream<LiveRecognitionEvent>.Continuation

    private static let defaultFinishTimeout: Duration = LiveRecognitionTiming.finishSendTimeout
    private static let model = "paraformer-realtime-v2"

    private let transport: any WebSocketTransport
    private let isCurrent: (@Sendable () async -> Bool)?
    private let taskID = UUID().uuidString
    private var pump: Task<Void, Never>?
    private var startup = StartupGate()
    private var startupTimer: Task<Void, Never>?

    init(transport: any WebSocketTransport,
         isCurrent: (@Sendable () async -> Bool)? = nil) {
        self.transport = transport
        self.isCurrent = isCurrent
        var continuation: AsyncStream<LiveRecognitionEvent>.Continuation!
        self.events = AsyncStream { continuation = $0 }
        self.continuation = continuation
    }

    /// Connects, sends run-task and waits for task-started, so opening either
    /// yields a usable session or throws for the caller to fall back to batch.
    func open(timeout: Duration) async throws {
        await transport.connect()
        pump = Task { [weak self] in await self?.run() }
        do {
            try await transport.send(text: Self.runTaskMessage(taskID: taskID))
        } catch {
            await close()
            throw ClientFailure.unavailable
        }
        startupTimer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.startup.settle(.timedOut)
        }
        switch await startup.wait() {
        case .ready:
            startupTimer?.cancel()
            startupTimer = nil
            return
        case .timedOut:
            startupTimer?.cancel()
            startupTimer = nil
            await close()
            throw ClientFailure.unavailable
        case .failed(let code, let message, _):
            startupTimer?.cancel()
            startupTimer = nil
            await close()
            throw ClientFailure.invalidInput("\(code): \(message)")
        }
    }

    func send(audio: Data) async {
        guard await credentialValid() else { return }
        do {
            try await transport.send(data: audio)
        } catch {
            await finishStream()
        }
    }

    func finish(timeout: Duration = LiveRecognitionTiming.finishSendTimeout) async {
        let transport = self.transport
        let frame = Self.finishTaskMessage(taskID: taskID)
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                try? await transport.send(text: frame)
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
            }
            _ = await group.next()
            group.cancelAll()
        }
    }

    func cancel() async {
        // Cancellation is local by design: no finish-task, so the provider
        // never finalizes a transcript.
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
                await finishStream()
                return
            }
            guard await credentialValid() else { return }
            if await handle(text) == false { continue }
        }
    }

    private func credentialValid() async -> Bool {
        if let isCurrent, !(await isCurrent()) {
            startup.settle(.failed(code: "session", message: "account changed",
                                   transportLevel: true))
            await finishStream()
            return false
        }
        return true
    }

    /// Returns false when the frame was not a terminal event.
    private func handle(_ raw: String) async -> Bool {
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let payload = object as? [String: Any],
              let header = payload["header"] as? [String: Any],
              let event = header["event"] as? String
        else {
            return false
        }
        switch event {
        case "task-started":
            startup.settle(.ready)
            return false
        case "result-generated":
            if let sentence = (payload["payload"] as? [String: Any])?["output"]
                .flatMap({ $0 as? [String: Any] })?["sentence"] as? [String: Any],
               let text = sentence["text"] as? String {
                let ended = sentence["sentence_end"] as? Bool == true
                VoiceLog.info("asr sentence_end=\(ended) len=\(text.count)")
                if ended {
                    if !text.isEmpty { continuation.yield(.final(text)) }
                } else if !text.isEmpty {
                    continuation.yield(.partial(text))
                }
            }
            return false
        case "task-finished":
            await finishStream()
            return true
        case "task-failed":
            let message = (payload["header"] as? [String: Any])?["error_message"] as? String
                ?? (payload["payload"] as? [String: Any])?["message"] as? String
                ?? "task failed"
            startup.settle(.failed(code: "task-failed", message: message,
                                   transportLevel: false))
            await finishStream()
            return true
        default:
            return false
        }
    }

    private func finishStream() async {
        startupTimer?.cancel()
        startupTimer = nil
        pump?.cancel()
        pump = nil
        continuation.finish()
        await transport.close()
    }

    private func close() async {
        startupTimer?.cancel()
        startupTimer = nil
        pump?.cancel()
        pump = nil
        continuation.finish()
        await transport.close()
    }

    private static func runTaskMessage(taskID: String) -> String {
        let message: [String: Any] = [
            "header": [
                "action": "run-task",
                "task_id": taskID,
                "streaming": "duplex",
            ],
            "payload": [
                "task_group": "audio",
                "task": "asr",
                "function": "recognition",
                "model": model,
                "parameters": [
                    "format": "pcm",
                    "sample_rate": 16000,
                    "language_hints": ["zh", "en"],
                ],
                "input": [:],
            ],
        ]
        let data = try? JSONSerialization.data(withJSONObject: message)
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    private static func finishTaskMessage(taskID: String) -> String {
        let message: [String: Any] = [
            "header": ["action": "finish-task", "task_id": taskID],
            "payload": ["input": [:]],
        ]
        let data = try? JSONSerialization.data(withJSONObject: message)
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
}
