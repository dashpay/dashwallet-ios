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
        store.refresh()
        await leaveTimeForWork()
        XCTAssertEqual(sdk.listReads, 0, "without an identity there is nothing to read")
    }

    func testFindsThePaymentsOfNotesAndOfAContact() async {
        let fromAlice = [payment(1, paidTo: .ofContact(alice)), payment(4, paidTo: .ofContact(alice))]
        sdk.lists = [.success(.stub(payments: [
            fromAlice[0], payment(2, paidTo: .ofUnknownContact), payment(3, paidTo: .other), fromAlice[1],
        ]))]
        store.setScope(.stub())
        await waitForState { self.store.received != nil }
        let received = store.received
        XCTAssertEqual(received?.payments(withNotes: [Data([3]), Data([2]), Data([9])]).map(\.paidTo), [.ofUnknownContact, .other])
        XCTAssertEqual(received?.payments(withNotes: [Data([9])]), [])
        XCTAssertEqual(received?.payments(ofContact: alice), fromAlice)
        XCTAssertEqual(received?.payments(ofContact: Data(repeating: 8, count: 32)), [])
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
        XCTAssertFalse(store.isReadFailed)
        store.refresh()
        await waitForState { self.store.received == nil }
        XCTAssertTrue(store.isReadFailed, "told apart from a list that was not read yet")
        store.setScope(.stub(wallet: 9))
        XCTAssertFalse(store.isReadFailed)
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
