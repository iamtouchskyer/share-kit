import Foundation

/// The failure vocabulary every service call maps onto. The UI only ever has
/// to present these cases; raw NSError/URLError values never escape the engine.
public enum ClientFailure: Error, Equatable, Sendable {
    /// The stored session is gone: the token was rejected with 401.
    case unauthenticated
    /// The account may not do this (403), e.g. a paywall or role gate.
    case forbidden
    /// The account is out of credits (402): the billing gate refused before
    /// the operation started. The message is the server's localized copy.
    case insufficientCredits(message: String)
    /// The server refused because state moved (409).
    case conflict
    /// Transport-level outage or a non-2xx the caller did not classify.
    case unavailable
    /// A request was abandoned because the signed-in identity changed.
    case cancelled
    /// The stream ended before the server signalled completion.
    case incompleteStream
    /// The server answered with a definite error worth showing verbatim.
    case remote(code: Int, message: String)
    /// The client refused to build or decode something.
    case invalidInput(String)
}

extension ClientFailure {
    /// True when the failure means the user must sign in again.
    public var isAuthenticationLoss: Bool {
        if case .unauthenticated = self { return true }
        return false
    }

    /// Human-presentable summary. Remote detail stays diagnostic-only and is
    /// never rendered verbatim: provider stderr and command lines are not UI copy.
    public var userMessage: String {
        switch self {
        case .unauthenticated: return "Your session ended. Please sign in again."
        case .forbidden: return "Your account is not allowed to do this."
        case .insufficientCredits(let message): return message
        case .conflict: return "This changed on the server while you were working."
        case .unavailable: return "The server is unreachable. Check your connection and retry."
        case .cancelled: return "The request was cancelled."
        case .incompleteStream: return "The response stream ended early. Please retry."
        case .remote(let code, _):
            if code == 429 { return "Too many requests. Wait a moment and retry." }
            if code >= 500 { return "The service is temporarily unavailable. Please retry." }
            if code >= 400 { return "The request could not be completed. Check the current state and retry." }
            return "The request could not be completed. Please retry."
        case .invalidInput:
            return "The server returned something this app could not read. Please retry."
        }
    }
}

extension ClientFailure {
    /// Normalizes transport-layer errors: cancellation stays cancellation,
    /// every other URLSession failure is an availability problem.
    public static func fromTransport(_ error: Error) -> ClientFailure {
        switch error {
        case let failure as ClientFailure:
            return failure
        case is CancellationError:
            return .cancelled
        case let urlError as URLError where urlError.code == .cancelled:
            return .cancelled
        default:
            return .unavailable
        }
    }
}
