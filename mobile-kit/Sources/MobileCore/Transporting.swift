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
/// @unchecked Sendable: baseSession is written exactly once during init and
/// read-only afterwards; the only other shared state is the URLSession's own.
public final class URLSessionTransport: NSObject, Transporting, @unchecked Sendable {
    private var baseSession: URLSession?
    private let policyCheck: @Sendable (URL, URL) -> RedirectDecision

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
        let pump = ResponsePump(policyCheck: policyCheck)
        return try await pump.start(request: request)
    }
}

extension URLSessionTransport: URLSessionDataDelegate {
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
