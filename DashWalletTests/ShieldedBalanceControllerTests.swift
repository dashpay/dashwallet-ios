import Foundation
import XCTest
@testable import dashpay

@MainActor
final class ShieldedBalanceControllerTests: XCTestCase {
    private let wallet = ShieldedBalanceController.Scope(walletId: Data([1]), network: "testnet")

    func testRestoresBeforeAnySyncAndKeepsKnownZeroDistinctFromUnknown() async {
        let controller = ShieldedBalanceController()
        let owner = NSObject()
        XCTAssertNil(controller.state.credits)
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) { .restored(150_000) }
        XCTAssertEqual(controller.state, .restored(150_000))
        XCTAssertTrue(controller.isPrepared)
        controller.accept(.refreshed(0))
        XCTAssertEqual(controller.state, .refreshed(0))
        XCTAssertTrue(controller.state.isAvailable)
    }

    func testSameWalletManagerRetryPreservesAmountWhenRestoreFails() async {
        let controller = ShieldedBalanceController()
        let first = NSObject(), replacement = NSObject()
        await controller.restore(scope: wallet, owner: ObjectIdentifier(first)) { .restored(200) }
        controller.accept(.refreshed(175))
        controller.detach()
        XCTAssertEqual(controller.state, .restored(175))
        await controller.restore(scope: wallet, owner: ObjectIdentifier(replacement)) {
            throw NSError(domain: "synthetic", code: 1)
        }
        XCTAssertEqual(controller.state, .restored(175))
        XCTAssertFalse(controller.isPrepared)
        XCTAssertNotNil(controller.lastError)
    }

    func testManagerDetachKeepsRestoreFailureUntilClearOrSuccessfulRead() async {
        let controller = ShieldedBalanceController()
        let owner = NSObject()
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) {
            throw NSError(domain: "restore incomplete", code: 1)
        }
        let failure = controller.lastError
        XCTAssertNotNil(failure)
        controller.detach()
        XCTAssertEqual(controller.lastError, failure)
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) { .restored(0) }
        XCTAssertNil(controller.lastError)
        controller.detach()
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) {
            throw NSError(domain: "restore incomplete", code: 2)
        }
        XCTAssertNotNil(controller.lastError)
        controller.clear()
        XCTAssertNil(controller.lastError)
    }

    func testFailedInitializationCanBeRetriedOnSameManager() async {
        let controller = ShieldedBalanceController()
        let owner = NSObject()
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) {
            throw NSError(domain: "synthetic", code: 1)
        }
        XCTAssertFalse(controller.isPrepared)
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) { .restored(200) }
        XCTAssertEqual(controller.state, .restored(200))
        XCTAssertTrue(controller.isPrepared)
        XCTAssertNil(controller.lastError)
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) {
            XCTFail("A prepared manager must not bind again")
            return .unavailable
        }
    }

    func testNewWalletOrNetworkNeverInheritsOldAmountAfterFailedRead() async {
        let controller = ShieldedBalanceController()
        let owner = NSObject()
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) { .restored(200) }
        for scope in [
            ShieldedBalanceController.Scope(walletId: Data([2]), network: "testnet"),
            ShieldedBalanceController.Scope(walletId: Data([1]), network: "mainnet")
        ] {
            await controller.restore(scope: scope, owner: ObjectIdentifier(owner)) {
                throw NSError(domain: "synthetic", code: 1)
            }
            XCTAssertEqual(controller.state, .unavailable)
        }
    }

    func testNewerSyncWinsOverAnOlderLocalRead() async {
        let controller = ShieldedBalanceController()
        let owner = NSObject()
        let started = expectation(description: "local read started")
        var continuation: CheckedContinuation<ShieldedBalanceReading, Never>?
        let load = Task {
            await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) {
                await withCheckedContinuation {
                    continuation = $0
                    started.fulfill()
                }
            }
        }
        await fulfillment(of: [started], timeout: 2)
        controller.accept(.refreshed(250))
        continuation?.resume(returning: .restored(100))
        await load.value
        XCTAssertEqual(controller.state, .refreshed(250))
    }

    func testClearedWalletCannotBeRepaintedByUncancellableOldRead() async {
        let controller = ShieldedBalanceController()
        let owner = NSObject()
        let started = expectation(description: "old read started")
        var continuation: CheckedContinuation<ShieldedBalanceReading, Never>?
        let load = Task {
            await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) {
                await withCheckedContinuation {
                    continuation = $0
                    started.fulfill()
                }
            }
        }
        await fulfillment(of: [started], timeout: 2)
        controller.clear()
        let destination = ShieldedBalanceController.Scope(walletId: Data([2]), network: "testnet")
        await controller.restore(scope: destination, owner: ObjectIdentifier(owner)) { .restored(30) }
        continuation?.resume(returning: .restored(999))
        await load.value
        XCTAssertEqual(controller.state, .restored(30))
    }

    private enum SnapshotTestError: Error {
        case bindingChanged, storageFailed
    }

    func testLaunchSnapshotRetriesBothBindDeliveries() async throws {
        var reads = 0
        let amount = try await ShieldedBalanceController.readLocalSnapshot(
            load: {
                reads += 1
                if reads <= 2 { throw SnapshotTestError.bindingChanged }
                return UInt64(123)
            },
            isBindingChange: { ($0 as? SnapshotTestError) == .bindingChanged })
        XCTAssertEqual(amount, 123)
        XCTAssertEqual(reads, 3)
    }

    func testSnapshotBindingChurnIsBounded() async {
        var reads = 0
        do {
            let _: UInt64 = try await ShieldedBalanceController.readLocalSnapshot(
                load: { reads += 1; throw SnapshotTestError.bindingChanged },
                isBindingChange: { ($0 as? SnapshotTestError) == .bindingChanged })
            XCTFail("Repeated binding changes must stop retrying")
        } catch {
            XCTAssertEqual(error as? SnapshotTestError, .bindingChanged)
        }
        XCTAssertEqual(reads, 3)
    }

    func testSnapshotStorageFailureAndScopeCancellationDoNotRetry() async {
        for failure: Error in [SnapshotTestError.storageFailed, CancellationError()] {
            var reads = 0
            do {
                let _: UInt64 = try await ShieldedBalanceController.readLocalSnapshot(
                    load: { reads += 1; throw failure },
                    isBindingChange: { ($0 as? SnapshotTestError) == .bindingChanged })
                XCTFail("Non-bind failures must propagate")
            } catch {
                XCTAssertEqual(reads, 1)
                XCTAssertEqual(error is CancellationError, failure is CancellationError)
            }
        }
    }

    func testCancelledSnapshotDoesNotRetryAReportedBindChange() async {
        let started = expectation(description: "snapshot read started")
        var finish: CheckedContinuation<UInt64, Error>?
        var reads = 0
        let task = Task {
            try await ShieldedBalanceController.readLocalSnapshot(
                load: {
                    reads += 1
                    return try await withCheckedThrowingContinuation {
                        finish = $0
                        started.fulfill()
                    }
                },
                isBindingChange: { ($0 as? SnapshotTestError) == .bindingChanged })
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        finish?.resume(throwing: SnapshotTestError.bindingChanged)
        do {
            _ = try await task.value
            XCTFail("Cancellation must win over binding retry")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(reads, 1)
    }

    func testNoHistoryIsPreparedButDoesNotPublishFalseZero() async {
        let controller = ShieldedBalanceController()
        let owner = NSObject()
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) { .unavailable }
        XCTAssertTrue(controller.isPrepared)
        XCTAssertNil(controller.state.credits)
        controller.accept(.refreshed(0))
        controller.markStale()
        XCTAssertEqual(controller.state, .restored(0))
    }
    func testSnapshotFailureAllowsNetworkRepairWithoutRebinding() async {
        let controller = ShieldedBalanceController()
        let owner = NSObject()
        var binds = 0
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner), bind: { binds += 1 }) {
            throw NSError(domain: "local read timed out", code: 1)
        }
        XCTAssertTrue(controller.isBound)
        XCTAssertFalse(controller.isPrepared)
        XCTAssertNil(controller.state.credits)
        controller.accept(.refreshed(42))
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner), bind: { binds += 1 }) {
            .refreshed(42)
        }
        XCTAssertEqual(binds, 1)
        XCTAssertEqual(controller.state.credits, 42)
        XCTAssertNil(controller.lastError)
    }

    func testFailedBindingNeverAdmitsNetworkRepair() async {
        let controller = ShieldedBalanceController()
        let owner = NSObject()
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner), bind: {
            throw NSError(domain: "bind failed", code: 1)
        }) {
            XCTFail("A failed bind must not read the snapshot")
            return .restored(99)
        }
        XCTAssertFalse(controller.isBound)
        XCTAssertFalse(controller.isPrepared)
        XCTAssertNil(controller.state.credits)
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner), bind: {}) { .restored(99) }
        XCTAssertTrue(controller.isBound)
        controller.detach()
        XCTAssertFalse(controller.isBound)
        XCTAssertEqual(controller.state.credits, 99)
    }

    func testMaterialChangeOnlyInvalidatesDifferentSelection() async {
        let controller = ShieldedBalanceController()
        let owner = NSObject()
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) { .restored(99) }
        controller.invalidateUnless(scope: wallet)
        XCTAssertEqual(controller.state.credits, 99)
        controller.invalidateUnless(scope: .init(walletId: Data([2]), network: wallet.network))
        XCTAssertNil(controller.state.credits)
        XCTAssertFalse(controller.isBound)
    }

    func testSuccessfulSyncStartClearsOnlyTheLoopFailure() async {
        let controller = ShieldedBalanceController()
        let owner = NSObject()
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) { .restored(42) }
        controller.recordSyncStartFailure("transient start failure")
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) {
            XCTFail("A prepared snapshot should not be re-read to clear a loop error")
            return .unavailable
        }
        XCTAssertNotNil(controller.syncStartError)
        controller.recordSyncStarted()
        XCTAssertNil(controller.syncStartError)
        XCTAssertTrue(controller.isPrepared)
        XCTAssertEqual(controller.state.credits, 42)

        controller.detach()
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) {
            throw NSError(domain: "snapshot unavailable", code: 1)
        }
        let restoreFailure = controller.lastError
        XCTAssertNotNil(restoreFailure)
        controller.recordSyncStartFailure("loop failure")
        controller.recordSyncStarted()
        XCTAssertNil(controller.syncStartError)
        XCTAssertEqual(controller.lastError, restoreFailure)
        controller.recordSyncStartFailure("outgoing manager failure")
        controller.detach()
        XCTAssertNil(controller.syncStartError)
        XCTAssertEqual(controller.lastError, restoreFailure)
    }

    // MARK: - Held by a payment in progress

    func testHeldCreditsStayBesideTheBalanceAcrossAManagerRetry() async {
        let controller = ShieldedBalanceController()
        let owner = NSObject()
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) { .restored(200, held: 50) }
        XCTAssertEqual(controller.state, .restored(200), "the held credits are not part of the balance")
        XCTAssertEqual(controller.heldCredits, 50)
        controller.detach()
        XCTAssertEqual(controller.heldCredits, 50)
        controller.accept(.refreshed(250))
        XCTAssertEqual(controller.state, .refreshed(250))
        XCTAssertEqual(controller.heldCredits, 0, "a settled payment holds nothing")
    }

    func testClearDropsTheHeldCreditsWithTheBalance() async {
        let controller = ShieldedBalanceController()
        let owner = NSObject()
        await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) { .restored(200, held: 50) }
        controller.clear()
        XCTAssertNil(controller.state.credits)
        XCTAssertEqual(controller.heldCredits, 0)
    }

    func testAnotherWalletOrNetworkNeverInheritsHeldCredits() async {
        for scope in [
            ShieldedBalanceController.Scope(walletId: Data([2]), network: "testnet"),
            ShieldedBalanceController.Scope(walletId: Data([1]), network: "mainnet")
        ] {
            let controller = ShieldedBalanceController()
            let owner = NSObject()
            await controller.restore(scope: wallet, owner: ObjectIdentifier(owner)) { .restored(200, held: 50) }
            await controller.restore(scope: scope, owner: ObjectIdentifier(owner)) {
                throw NSError(domain: "synthetic", code: 1)
            }
            XCTAssertEqual(controller.state, .unavailable)
            XCTAssertEqual(controller.heldCredits, 0)
        }
    }

    func testAPushedReadingWithoutFundsLeavesWhatIsShownToTheSync() {
        let controller = ShieldedBalanceController()
        controller.acceptPushed(.refreshed(0))
        XCTAssertEqual(controller.state, .refreshed(0), "nothing was shown, so nothing can vanish")
        controller.acceptPushed(.refreshed(0, held: 80))
        XCTAssertEqual(controller.state, .refreshed(0))
        XCTAssertEqual(controller.heldCredits, 80, "a payment that takes every note is shown at once")
        controller.acceptPushed(.refreshed(0))
        XCTAssertEqual(controller.heldCredits, 80)
        controller.accept(.refreshed(0))
        XCTAssertEqual(controller.heldCredits, 0)
    }

    func testTheChangeOfASettledPaymentDoesNotVanishBeforeTheSyncFindsIt() {
        let controller = ShieldedBalanceController()
        controller.accept(.refreshed(347))
        controller.acceptPushed(.refreshed(100, held: 247))
        XCTAssertEqual(controller.state, .refreshed(100))
        XCTAssertEqual(controller.heldCredits, 247)
        controller.acceptPushed(.refreshed(100))
        XCTAssertEqual(controller.heldCredits, 247, "the notes are spent, their change is not found yet")
        controller.accept(.refreshed(295))
        XCTAssertEqual(controller.state, .refreshed(295))
        XCTAssertEqual(controller.heldCredits, 0)
    }

    func testNotesGivenBackByARefusedPaymentShowAtOnce() {
        let controller = ShieldedBalanceController()
        controller.accept(.refreshed(100, held: 247))
        controller.acceptPushed(.refreshed(347))
        XCTAssertEqual(controller.state, .refreshed(347))
        XCTAssertEqual(controller.heldCredits, 0)
    }

    func testAfterASyncBothAmountsComeFromOneReading() {
        typealias Reading = ShieldedBalanceReading
        XCTAssertEqual(Reading.afterSync(syncedCredits: 300, pushed: nil), .refreshed(300))
        XCTAssertEqual(Reading.afterSync(syncedCredits: 300, pushed: .refreshed(300, held: 40)), .refreshed(300, held: 40))
        XCTAssertEqual(
            Reading.afterSync(syncedCredits: 300, pushed: .refreshed(200, held: 100)), .refreshed(200, held: 100),
            "a payment took notes after the pass counted them")
        XCTAssertEqual(
            Reading.afterSync(syncedCredits: 300, pushed: .refreshed(0)), .refreshed(300),
            "the reading of the found funds is still on its way")
        XCTAssertEqual(Reading.afterSync(syncedCredits: 0, pushed: .refreshed(0, held: 40)), .refreshed(0, held: 40))
        XCTAssertEqual(
            Reading.afterSync(syncedCredits: 0, pushed: .refreshed(300, held: 40)), .refreshed(0),
            "a reading from before the notes were spent")
    }
}
