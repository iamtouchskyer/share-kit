import Foundation

/// HTTP seam used by every live service. Chunks arrive as they are received,
/// so callers can parse server-sent events without buffering whole responses.
public protocol Transporting: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func stream(for request: URLRequest) async throws
        -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>)
}

/// URLSession-backed transport. Redirects are decided by RedirectPolicy on the
/// delegate: cross-origin redirects are never followed, so a bearer header can
/// not be replayed against another origin.
///
/// Both `data(for:)` and `stream(for:)` share `baseSession` so SSE streams
/// multiplex over the existing HTTP/2 connection instead of opening a fresh
/// TCP/TLS session per message.
///
/// @unchecked Sendable: baseSession is written exactly once during init and
/// read-only afterwards; `activeStreams` is guarded by `streamsLock`.
public final class URLSessionTransport: NSObject, Transporting, @unchecked Sendable {
    private var baseSession: URLSession?
    private let policyCheck: @Sendable (URL, URL) -> RedirectDecision
    private let streamsLock = NSLock()
    private var activeStreams: [Int: StreamBridge] = [:]

    override public convenience init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.init(configuration: config)
    }

    init(configuration: URLSessionConfiguration) {
        self.policyCheck = { original, candidate in
            RedirectPolicy.decision(for: original, candidate: candidate)
        }
        super.init()
        baseSession = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    deinit {
        baseSession?.invalidateAndCancel()
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let session = baseSession else {
            throw ClientFailure.unavailable
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ClientFailure.unavailable
        }
        return (data, http)
    }

    public func stream(for request: URLRequest) async throws
        -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        guard let session = baseSession else {
            throw ClientFailure.unavailable
        }
        let task = session.dataTask(with: request)
        let bridge = StreamBridge(task: task)
        let taskID = task.taskIdentifier

        let stream = AsyncThrowingStream<Data, Error> { continuation in
            bridge.setBodyContinuation(continuation)
            continuation.onTermination = { _ in
                bridge.cancel()
            }
        }

        streamsLock.withLock {
            activeStreams[taskID] = bridge
        }

        let response = try await withTaskCancellationHandler(
            operation: {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<HTTPURLResponse, Error>) in
                    bridge.setResponseContinuation(continuation)
                    task.resume()
                }
            },
            onCancel: { bridge.cancel() }
        )
        return (response, stream)
    }
}

private final class StreamBridge: @unchecked Sendable {
    private let lock = NSLock()
    private let task: URLSessionDataTask
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var bodyContinuation: AsyncThrowingStream<Data, Error>.Continuation?

    init(task: URLSessionDataTask) {
        self.task = task
    }

    func setResponseContinuation(_ continuation: CheckedContinuation<HTTPURLResponse, Error>) {
        lock.withLock {
            self.responseContinuation = continuation
        }
    }

    func setBodyContinuation(_ continuation: AsyncThrowingStream<Data, Error>.Continuation) {
        lock.withLock {
            self.bodyContinuation = continuation
        }
    }

    func cancel() {
        task.cancel()
    }

    func receive(response: URLResponse) -> URLSession.ResponseDisposition {
        let continuation = lock.withLock { () -> CheckedContinuation<HTTPURLResponse, Error>? in
            let pending = self.responseContinuation
            self.responseContinuation = nil
            return pending
        }
        if let http = response as? HTTPURLResponse, let continuation {
            continuation.resume(returning: http)
            return .allow
        }
        continuation?.resume(throwing: ClientFailure.unavailable)
        return .cancel
    }

    func receive(data: Data) {
        let continuation = lock.withLock { self.bodyContinuation }
        continuation?.yield(data)
    }

    func complete(error: Error?) {
        let (body, response) = lock.withLock {
            () -> (AsyncThrowingStream<Data, Error>.Continuation?, CheckedContinuation<HTTPURLResponse, Error>?) in
            let body = self.bodyContinuation
            self.bodyContinuation = nil
            let response = self.responseContinuation
            self.responseContinuation = nil
            return (body, response)
        }
        if let error {
            response?.resume(throwing: error)
            body?.finish(throwing: error)
        } else {
            body?.finish()
        }
    }
}

extension URLSessionTransport: URLSessionDataDelegate {
    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let bridge = streamsLock.withLock { activeStreams[dataTask.taskIdentifier] }
        guard let bridge else {
            completionHandler(.allow)
            return
        }
        completionHandler(bridge.receive(response: response))
    }

    public func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        let bridge = streamsLock.withLock { activeStreams[dataTask.taskIdentifier] }
        bridge?.receive(data: data)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let bridge = streamsLock.withLock { activeStreams.removeValue(forKey: task.taskIdentifier) }
        bridge?.complete(error: error)
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let original = task.originalRequest?.url, let candidate = request.url,
              policyCheck(original, candidate) == .follow else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}
