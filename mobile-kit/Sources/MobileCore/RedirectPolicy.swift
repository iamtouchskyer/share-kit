import Foundation

public enum RedirectDecision: Equatable, Sendable {
    case follow
    case reject
}

public enum RedirectPolicy {
    /// Authenticated API requests must never leak their credentials across
    /// origins. A redirect is followed only when it stays on the exact origin
    /// (scheme, host, port) of the original request; anything else is rejected
    /// and surfaced as an error response instead of being re-sent.
    public static func decision(for original: URL, candidate: URL) -> RedirectDecision {
        guard let originalOrigin = origin(of: original),
              let candidateOrigin = origin(of: candidate) else { return .reject }
        return originalOrigin == candidateOrigin ? .follow : .reject
    }

    static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), !scheme.isEmpty,
              let host = url.host, !host.isEmpty else { return nil }
        let port: Int
        if let explicit = url.port {
            port = explicit
        } else if scheme == "https" {
            port = 443
        } else if scheme == "http" {
            port = 80
        } else {
            return nil
        }
        return "\(scheme)://\(host.lowercased()):\(port)"
    }
}
