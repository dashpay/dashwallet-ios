import SwiftDashSDK
import XCTest
@testable import dashpay

@MainActor
final class ReceivedPrivatePaymentsTests: XCTestCase {
    private let sdk = FakeIdentityShieldedReader()
    private lazy var store = ReceivedPrivatePayments(sdk: sdk, busyRetryDelay: .milliseconds(1))
    private let alice = Data(repeating: 7, count: 32)

    private struct Failure: Error {}

    func testNothingIsKnownBeforeTheListIsRead() async {
        XCTAssertNil(store.received)
        XCTAssertNil(store.origin(forNoteCommitment: Data([1])))
        XCTAssertTrue(store.payments(ofContact: alice).isEmpty)
        store.refresh()
        await leaveTimeForWork()
        XCTAssertEqual(sdk.listReads, 0, "without an identity there is nothing to read")
    }

    func testFindsTheOriginOfANoteAndThePaymentsOfAContact() async {
        let fromAlice = [payment(1, paidTo: .ofContact(alice)), payment(4, paidTo: .ofContact(alice))]
        sdk.lists = [.success(.stub(payments: [
            fromAlice[0], payment(2, paidTo: .ofUnknownContact), payment(3, paidTo: .other), fromAlice[1],
        ]))]
        store.setScope(.stub())
        await waitForState { self.store.received != nil }
        XCTAssertEqual(store.origin(forNoteCommitment: Data([1])), .ofContact(alice))
        XCTAssertEqual(store.origin(forNoteCommitment: Data([2])), .ofUnknownContact)
        XCTAssertEqual(store.origin(forNoteCommitment: Data([3])), .other)
        XCTAssertNil(store.origin(forNoteCommitment: Data([9])))
        XCTAssertEqual(store.payments(ofContact: alice), fromAlice)
        XCTAssertTrue(store.payments(ofContact: Data(repeating: 8, count: 32)).isEmpty)
    }

    func testABusyReadKeepsTheListAndAFailedOneForgetsIt() async {
        let first = ReceivedShieldedPayments.stub(payments: [payment(1, paidTo: .other)])
        let second = ReceivedShieldedPayments.stub(payments: [payment(2, paidTo: .other)])
        sdk.lists = [.success(first), .failure(PlatformWalletError.shieldedBalanceBusy("busy")), .success(second), .failure(Failure())]
        store.setScope(.stub())
        await waitForState { self.store.received == first }
        store.refresh()
        await waitForState { self.store.received == second }
        XCTAssertEqual(sdk.listReads, 3)
        store.refresh()
        await waitForState { self.store.received == nil }
    }

    func testAnotherScopeEmptiesTheList() async {
        sdk.lists = [.success(.stub(payments: [payment(1, paidTo: .other)]))]
        store.setScope(.stub())
        await waitForState { self.store.received != nil }
        store.setScope(.stub(wallet: 9))
        XCTAssertNil(store.received)
        await waitForState { self.store.received != nil }
        store.setScope(nil)
        XCTAssertNil(store.received)
    }

    private func payment(_ commitment: UInt8, paidTo: PaidShieldedAddress) -> ReceivedShieldedPayment {
        ReceivedShieldedPayment(
            noteCommitment: Data([commitment]), paidTo: paidTo, credits: 100, seenAtHeight: 5,
            firstSeen: nil, isSpent: false, needsOthersToSpend: false)
    }
}
