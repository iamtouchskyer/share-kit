import Foundation

/// Bridges one URLSession data task into an async stream of body chunks. A
/// dedicated session per stream keeps delegate routing trivial and makes
/// invalidation unambiguous.
///
/// @unchecked Sendable: every mutable field is guarded by the lock below.
final class ResponsePump: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let policyCheck: @Sendable (URL, URL) -> RedirectDecision
    private let sessionConfiguration: URLSessionConfiguration
    private let lock = NSLock()
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var bodyContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var task: URLSessionDataTask?

    init(policyCheck: @escaping @Sendable (URL, URL) -> RedirectDecision,
         sessionConfiguration: URLSessionConfiguration = .ephemeral) {
        self.policyCheck = policyCheck
        self.sessionConfiguration = sessionConfiguration
        super.init()
    }

    func start(request: URLRequest) async throws
        -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            lock.withLock {
                self.bodyContinuation = continuation
            }
            continuation.onTermination = { _ in
                self.cancelTask()
            }
        }
        let session = URLSession(configuration: sessionConfiguration, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)
        lock.withLock {
            self.task = task
        }
        let response = try await withTaskCancellationHandler(
            operation: {
                try await withCheckedThrowingContinuation {
                    (continuation: CheckedContinuation<HTTPURLResponse, Error>) in
                    lock.withLock {
                        self.responseContinuation = continuation
                    }
                    task.resume()
                }
            },
            onCancel: { self.cancelTask() }
        )
        return (response, stream)
    }

    private func cancelTask() {
        lock.withLock {
            self.task?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let continuation = lock.withLock { () -> CheckedContinuation<HTTPURLResponse, Error>? in
            let pending = self.responseContinuation
            self.responseContinuation = nil
            return pending
        }
        if let http = response as? HTTPURLResponse, let continuation {
            continuation.resume(returning: http)
            completionHandler(.allow)
        } else {
            continuation?.resume(throwing: ClientFailure.unavailable)
            completionHandler(.cancel)
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        let continuation = lock.withLock { self.bodyContinuation }
        continuation?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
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
        session.finishTasksAndInvalidate()
    }

    func urlSession(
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
