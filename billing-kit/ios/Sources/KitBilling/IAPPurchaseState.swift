import Foundation

/// Eight-state App Store purchase state machine, shared by both apps.
///
/// Pending never renders as failure; user-cancel is distinct from generic
/// error; revoked and refunded are distinct post-success states. The server
/// mirrors this enum in Python (billing_kit.appstore_state), so both sides
/// agree on the same eight values.
public enum IAPPurchaseState: String, CaseIterable, Equatable, Sendable {
    case idle
    case pending
    case verifying
    case succeeded
    case cancelled
    case failed
    case revoked
    case refunded

    /// True once the machine has reached a final state.
    public var isTerminal: Bool {
        switch self {
        case .succeeded, .cancelled, .failed, .revoked, .refunded: return true
        case .idle, .pending, .verifying: return false
        }
    }

    /// Only failed/cancelled count as failures. Pending and verifying are in
    /// flight — rendering them as failure desyncs the UI from StoreKit, which
    /// may still deliver the transaction.
    public var countsAsFailure: Bool {
        switch self {
        case .failed, .cancelled: return true
        case .idle, .pending, .verifying, .succeeded, .revoked, .refunded: return false
        }
    }
}
