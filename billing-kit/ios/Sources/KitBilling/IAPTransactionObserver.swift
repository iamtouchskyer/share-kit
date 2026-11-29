import Foundation
import StoreKit

/// Shared StoreKit transaction observer for both apps.
///
/// Starts ``Transaction.updates`` at construction time (before any replay) so
/// transactions that arrive while the app is closed are drained. Each
/// transaction is handed to the per-app creditor closure exactly once.
///
/// Deduplication uses one map: ``creditedByTransactionID`` — state-transition
/// idempotency (one transition per transaction id). The transaction's own
/// state separates refunds from renewals: a revocation date means the
/// purchase was refunded/revoked, while a subscription renewal arrives as a
/// NEW transaction id with the SAME original id and flows through the normal
/// credit path (the server dedups per transaction id, so a replay cannot
/// double-credit a renewal).
///
/// ``finish()`` is called only after the server confirms credit. If the app
/// dies before the server responds, StoreKit re-delivers the transaction on
/// the next launch and the replay path finishes it once the ledger entry
/// exists.
public actor IAPTransactionObserver {
    public enum Event: Sendable, Equatable {
        /// A transaction was credited and finished.
        case credited(IAPPurchaseState)
        /// A refund/revocation event arrived for a credited transaction.
        case refunded(IAPPurchaseState)
        /// The transaction was skipped (belongs to another account).
        case skipped
        /// The transaction is still uncredited; StoreKit will re-deliver.
        case uncredited
    }

    private let creditor: @Sendable (Transaction) async -> IAPPurchaseState
    private let accountToken: @Sendable () async -> UUID?

    private var creditedByTransactionID: Set<UInt64> = []
    // Assigned exactly once from the nonisolated init and read by deinit;
    // no other isolation domain touches it.
    nonisolated(unsafe) private var updatesTask: Task<Void, Never>?

    public init(
        accountToken: @escaping @Sendable () async -> UUID?,
        creditor: @escaping @Sendable (Transaction) async -> IAPPurchaseState
    ) {
        self.accountToken = accountToken
        self.creditor = creditor
        let task = Task { [weak self] () -> Void in
            await self?.drainUpdates()
        }
        updatesTask = task
    }

    deinit {
        updatesTask?.cancel()
    }

    /// Stop the login-scoped listener EXPLICITLY. The hosts' ``stopListener``
    /// clears their reference, but deinit only fires when the last reference
    /// drops — the infinite `Transaction.updates` task inside the actor kept
    /// the observer alive until then. ``stop()`` cancels that task so a
    /// logout/account switch really ends the listener, and makes ``stop()``
    /// idempotent (a second call is a no-op).
    public func stop() {
        updatesTask?.cancel()
        updatesTask = nil
        creditedByTransactionID.removeAll()
    }

    /// Drain ``Transaction.updates`` until cancelled.
    private func drainUpdates() async {
        for await result in Transaction.updates {
            await handle(result, fromUpdates: true)
        }
    }

    /// Replay ``Transaction.unfinished`` on launch. Transactions already
    /// credited in this process are skipped; ones the server has credited
    /// from a previous run are finished once the creditor confirms.
    public func replayUnfinished() async {
        for await result in Transaction.unfinished {
            await handle(result, fromUpdates: false)
        }
    }

    private func handle(_ result: VerificationResult<Transaction>, fromUpdates: Bool) async {
        guard case .verified(let transaction) = result else {
            if fromUpdates {
                _ = await state(for: result, fallback: .failed)
            }
            return
        }
        // A transaction bound to another account is never credited here.
        if let token = await accountToken(),
           transaction.appAccountToken != nil,
           transaction.appAccountToken != token {
            _ = await state(for: result, fallback: .cancelled)
            return
        }
        // Revocation first, from the transaction's OWN state: a refund or
        // revocation is never a credit, regardless of any original-id
        // collision. Apple re-delivers revoked transactions with the
        // revocation date set; the refund path is the server notification,
        // and the client never credits a revoked transaction again.
        if transaction.revocationDate != nil {
            _ = await event(.refunded(.revoked))
            return
        }
        // Same transaction id already credited in this process: replay, skip.
        // A subscription renewal arrives as a NEW transaction id with the
        // same original id — it flows through the normal credit path below;
        // the server dedups per transaction id, so a renewal replay cannot
        // double-credit.
        if creditedByTransactionID.contains(transaction.id) {
            _ = await event(.uncredited)
            return
        }
        let newState = await creditor(transaction)
        guard newState == .succeeded else {
            _ = await event(.uncredited)
            return
        }
        creditedByTransactionID.insert(transaction.id)
        // Finish only after the server confirmed credit. If the app dies
        // before this line, StoreKit re-delivers and the replay finishes it.
        await transaction.finish()
        _ = await event(.credited(newState))
    }

    private func state(
        for result: VerificationResult<Transaction>,
        fallback: IAPPurchaseState
    ) async -> IAPPurchaseState {
        switch result {
        case .verified(let transaction):
            if transaction.revocationDate != nil { return .revoked }
            return fallback
        case .unverified:
            return .failed
        }
    }

    private func event(_ value: Event) async -> Event {
        value
    }
}
