import XCTest
@testable import KitBilling

final class IAPPurchaseStateTests: XCTestCase {
    func testAllEightStatesExist() {
        XCTAssertEqual(IAPPurchaseState.allCases.count, 8)
        XCTAssertEqual(
            Set(IAPPurchaseState.allCases.map(\.rawValue)),
            ["idle", "pending", "verifying", "succeeded", "cancelled", "failed", "revoked", "refunded"]
        )
    }

    func testPendingIsNotFailure() {
        XCTAssertFalse(IAPPurchaseState.pending.countsAsFailure)
        XCTAssertFalse(IAPPurchaseState.verifying.countsAsFailure)
    }

    func testFailedAndCancelledAreDistinct() {
        XCTAssertNotEqual(IAPPurchaseState.failed, IAPPurchaseState.cancelled)
        XCTAssertTrue(IAPPurchaseState.failed.countsAsFailure)
        XCTAssertTrue(IAPPurchaseState.cancelled.countsAsFailure)
    }

    func testRevokedAndRefundedAreDistinctPostSuccessStates() {
        XCTAssertNotEqual(IAPPurchaseState.revoked, IAPPurchaseState.refunded)
        XCTAssertFalse(IAPPurchaseState.revoked.countsAsFailure)
        XCTAssertFalse(IAPPurchaseState.refunded.countsAsFailure)
    }

    func testTerminalStates() {
        XCTAssertTrue(IAPPurchaseState.succeeded.isTerminal)
        XCTAssertTrue(IAPPurchaseState.cancelled.isTerminal)
        XCTAssertTrue(IAPPurchaseState.failed.isTerminal)
        XCTAssertFalse(IAPPurchaseState.pending.isTerminal)
        XCTAssertFalse(IAPPurchaseState.verifying.isTerminal)
        XCTAssertFalse(IAPPurchaseState.idle.isTerminal)
    }
}
