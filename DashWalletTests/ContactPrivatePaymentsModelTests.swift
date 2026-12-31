import Combine
import SwiftDashSDK
import XCTest
@testable import dashpay

@MainActor
final class ContactPrivatePaymentsModelTests: XCTestCase {
    private let sdk = FakeIdentityShieldedReader()
    private lazy var store = ReceivedPrivatePayments(sdk: sdk, busyRetryDelay: .milliseconds(1))
    private let requestReads = CurrentValueSubject<KeyExchangeRead?, Never>(.complete)
    private let requestReadFailures = CurrentValueSubject<Bool, Never>(false)
    /// Runs in place of a read of the contact requests that the user asked for.
    private var onReadRequests: () -> Void = {}
    private lazy var model = ContactPrivatePaymentsModel(
        contactId: alice, payments: store, requestReads: requestReads.eraseToAnyPublisher(),
        requestReadFailures: requestReadFailures.eraseToAnyPublisher(), readSent: { [unowned self] in sent },
        readRequests: { [unowned self] in onReadRequests() })
    /// What the wallet's own history says was sent to the contact's address; nil when it cannot be read.
    private var sent: [ContactPrivatePaymentsModel.SentPayment]? = []
    private let alice = Data(repeating: 7, count: 32)
    private let bob = Data(repeating: 8, count: 32)

    func testListsWhatCameToTheContactsAddressNewestFirstAndTheUndatedLast() async {
        await read(.stub(payments: [
            payment(1, .ofContact(alice), seen: nil),
            payment(2, .ofContact(alice), seen: 100),
            payment(3, .ofContact(bob), seen: 300),
            payment(4, .ofUnknownContact, seen: 300),
            payment(5, .other, seen: 300),
            payment(6, .ofContact(alice), seen: 200),
        ]))
        XCTAssertEqual(model.received.map(\.id), [Data([6]), Data([2]), Data([1])])
        XCTAssertEqual(model.received.map(\.date), [200, 100, nil].map { $0.map(Date.init(timeIntervalSince1970:)) })
        XCTAssertEqual(model.received.map(\.amountDuffs), [5, 5, 5])
    }

    func testOnlyAnUnspentPaymentIsSaidToNeedOthers() async {
        await read(.stub(payments: [
            payment(1, .ofContact(alice), seen: 3, needsOthers: true),
            payment(2, .ofContact(alice), seen: 2, needsOthers: true, isSpent: true),
            payment(3, .ofContact(alice), seen: 1),
        ]))
        XCTAssertEqual(model.received.map(\.needsOthersToSpend), [true, false, false])
    }

    // MARK: What the list can be missing

    /// Until nothing can be missing an empty list does not mean that the contact paid nothing.
    func testNothingIsMissingOnlyOnceTheAccountWasReadAndEveryContactIsKnown() async {
        XCTAssertEqual(model.gap, .stillReading, "nothing was read")
        await read(.stub(isEstablished: false))
        XCTAssertEqual(model.gap, .stillReading)
        await read(.stub(isEveryContactKnown: false))
        XCTAssertEqual(model.gap, .contactNotKnown)
        await read(.stub())
        XCTAssertNil(model.gap)
    }

    /// Only a read of the requests to the end shows that none of them tells whose address was paid.
    func testAnUnknownContactIsStillBeingReadUntilTheRequestsWereReadToTheEnd() async {
        await read(.stub(isEveryContactKnown: false))
        for unread: KeyExchangeRead? in [nil, .unsettled(.readAgain), .keyUnavailable] {
            requestReads.send(unread)
            XCTAssertEqual(model.gap, .stillReading, "\(String(describing: unread))")
        }
        for whole: KeyExchangeRead in [.complete, .notActive] {
            requestReads.send(whole)
            XCTAssertEqual(model.gap, .contactNotKnown, "\(whole)")
        }
    }

    func testAFailedReadOfTheRequestsIsSaidUntilOneSucceeds() async {
        await read(.stub())
        requestReadFailures.send(true)
        XCTAssertEqual(model.gap, .readFailed)
        requestReadFailures.send(false)
        XCTAssertNil(model.gap)
    }

    func testReadingAgainAfterAFailureReadsTheListTheRequestsAndTheSentPayments() async {
        _ = model
        sdk.lists = [.failure(PlatformWalletError.walletOperation("")), .success(.stub())]
        sent = nil
        store.setScope(.stub())
        await waitForState { self.model.gap == .readFailed && self.store.isReadFailed }

        var requestsRead = 0
        onReadRequests = { [unowned self] in
            requestsRead += 1
            sent = []
        }
        await model.readAgain()
        await waitForState { self.model.gap == nil }
        XCTAssertEqual(requestsRead, 1)
        XCTAssertFalse(model.isReading)
        XCTAssertEqual(sdk.listReads, 2)
    }

    /// One text for all of them told a user whose read had failed to wait.
    func testEachGapHasItsOwnWords() {
        let gaps: [ContactPrivatePaymentsModel.Gap] = [.stillReading, .readFailed, .contactNotKnown]
        XCTAssertEqual(Set(gaps.map(\.message)).count, gaps.count)
    }

    // MARK: Sent payments

    func testTheSentPaymentsAreReadWithTheListAndAgainWhenAsked() {
        let payment = ContactPrivatePaymentsModel.SentPayment(id: Data([1]), amountDuffs: 5, date: nil, isPending: true)
        XCTAssertEqual(model.sent, [])
        sent = [payment]
        model.reloadSent()
        XCTAssertEqual(model.sent, [payment])
        sent = nil
        model.reloadSent()
        XCTAssertEqual(model.sent, [payment], "a failed read takes nothing away")
    }

    func testAListWhoseSentPaymentsCannotBeReadIsNotComplete() async {
        sent = nil
        XCTAssertEqual(model.gap, .stillReading, "before the wallet is loaded nothing can be read")
        await read(.stub())
        XCTAssertEqual(model.gap, .readFailed)
        sent = []
        model.reloadSent()
        XCTAssertNil(model.gap)
    }

    /// Only the payments to the address the contact gives now: one to an address they replaced is not told apart from
    /// a payment to someone else.
    func testOnlyPaymentsToTheContactsCurrentAddressThatWereNotRefusedAreListed() {
        let address = Data(repeating: 7, count: 43)
        typealias Status = ShieldedActivityItem.Status
        let rows = [
            row(1, to: address, .confirmed, createdAtMs: 2_000), row(2, to: address, .pending, createdAtMs: 3_000),
            row(3, to: address, .failed), row(4, to: Data(repeating: 8, count: 43), .confirmed),
            row(5, to: Data(), .confirmed), row(6, to: address, .unknown, credits: 0),
        ]
        XCTAssertEqual(ContactPrivatePaymentsModel.sentPayments(to: address, in: rows), [
            .init(id: Data([1]), amountDuffs: 5, date: Date(timeIntervalSince1970: 2), isPending: false),
            .init(id: Data([2]), amountDuffs: 5, date: Date(timeIntervalSince1970: 3), isPending: true),
            .init(id: Data([6]), amountDuffs: nil, date: nil, isPending: false),
        ])
    }

    private func row(
        _ id: UInt8, to address: Data, _ status: ShieldedActivityItem.Status, credits: UInt64 = 5_999,
        createdAtMs: UInt64 = 0
    ) -> PersistentShieldedActivity {
        PersistentShieldedActivity(
            walletId: Data([1]), accountIndex: 0, entryId: Data([id]), kindTag: ShieldedActivityItem.Kind.sent.rawValue,
            direction: ShieldedActivityItem.Direction.outgoing.rawValue, status: status.rawValue, amount: credits, fee: 0,
            hasFee: false, blockHeight: 0, hasBlockHeight: false, createdAtMs: createdAtMs, identityId: Data(),
            counterparty: address, memo: Data(), noteCmxs: Data(), spentNullifiers: Data())
    }

    // MARK: The line under a history row

    func testTheHistoryNamesWhoseAddressReceivedAPayment() {
        let received = ReceivedShieldedPayments.stub(payments: [
            payment(1, .ofContact(alice)), payment(2, .ofContact(bob)), payment(3, .ofUnknownContact),
            payment(4, .other), payment(5, .ofContact(alice), needsOthers: true),
        ])
        func lines(_ notes: UInt8...) -> [String] {
            PrivatePaymentOrigin.lines(notes: Set(notes.map { Data([$0]) }), received: received) {
                $0 == alice ? "Alice" : nil
            }
        }
        let ofAlice = String(localized: "At the private address you gave \("Alice")", comment: "")
        let ofAContact = String(localized: "At a private address you gave a contact", comment: "")
        XCTAssertEqual(lines(1), [ofAlice])
        XCTAssertEqual(lines(2), [ofAContact], "a contact without a name")
        XCTAssertEqual(lines(3), [ofAContact])
        XCTAssertEqual(lines(4), [String(localized: "At your identity's private address", comment: "")])
        XCTAssertEqual(lines(5), [ofAlice, PrivatePaymentOrigin.needsOthersText])
        XCTAssertEqual(lines(1, 5), [ofAlice, PrivatePaymentOrigin.needsOthersText], "each line once")
        XCTAssertEqual(lines(9), [], "not in the list")
        XCTAssertEqual(PrivatePaymentOrigin.lines(notes: [Data([1])], received: nil) { _ in "Alice" }, [])
    }

    private func read(_ received: ReceivedShieldedPayments) async {
        _ = model
        sdk.lists = [.success(received)]
        store.setScope(nil)
        store.setScope(.stub())
        await waitForState { self.store.received == received }
    }

    private func payment(
        _ note: UInt8, _ paidTo: PaidShieldedAddress, seen: TimeInterval? = 1, needsOthers: Bool = false, isSpent: Bool = false
    ) -> ReceivedShieldedPayment {
        ReceivedShieldedPayment(
            noteCommitment: Data([note]), paidTo: paidTo, credits: 5_999, seenAtHeight: 1,
            firstSeen: seen.map(Date.init(timeIntervalSince1970:)), isSpent: isSpent, needsOthersToSpend: needsOthers)
    }
}
