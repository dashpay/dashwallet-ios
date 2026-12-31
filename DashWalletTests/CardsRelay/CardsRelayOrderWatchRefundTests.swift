//
//  CardsRelayOrderWatchRefundTests.swift
//  DashWalletTests
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.

@testable import dashpay
import XCTest

/// AC-11, AC-13, AC-14: a refunded answer names the payment CardsRelay gives, else the only one that fits, else none.
final class CardsRelayOrderWatchRefundTests: CardsRelayOrderWatchTestCase {
    private let given = Data(repeating: 7, count: 32)
    private var givenText: String { CardsRelayTransactionId.text(of: given) }

    private func refunded(txId: String? = nil, address: String? = "yRefundAddressFixture") -> CardsRelayOrder {
        .fixture(status: .rejected, reason: .refunded, refundAddress: address,
                 refund: txId.map { .fixture(txId: $0) })
    }

    private func incoming(_ byte: UInt8, at address: String = "yRefundAddressFixture")
        -> CardsRelayRefundFit.IncomingPayment {
        .init(txId: Data(repeating: byte, count: 32), date: time.now.addingTimeInterval(60),
              received: [address: 900])
    }

    private func walletHas(_ payments: [CardsRelayRefundFit.IncomingPayment]) {
        refundWallet.payments = .init(paidAmount: 1000, paidAt: time.now, incoming: payments)
    }

    private func check(_ answer: CardsRelayOrder) async -> CardsRelayOrderWatch.Next {
        orders.answers = [.success(answer)]
        return await makeWatch().checkOnce()
    }

    private func label() async throws -> CardsRelayRefundLabel? { try await stored()?.refundLabel }

    private func logged(_ text: String) -> Bool { lines.contains { $0.contains(text) } }

    func testTheGivenTransactionIsNamedWithoutAskingTheWallet() async throws {
        let next = await check(refunded(txId: givenText))
        XCTAssertEqual(next, .stop)
        let label = try await label()
        XCTAssertEqual(label, .init(txId: given, basis: .txid))
        XCTAssertEqual(refundWallet.asked, 0)
        XCTAssertTrue(logged("order=order-1 reason=refundNamedById"))
    }

    func testTheOnlyFittingPaymentIsNamed() async throws {
        walletHas([incoming(1), incoming(2, at: "yElsewhere")])
        _ = await check(refunded())
        let label = try await label()
        XCTAssertEqual(label, .init(txId: Data(repeating: 1, count: 32), basis: .fit))
        XCTAssertTrue(logged("reason=refundNamedByFit"))
    }

    func testNoneIsNamedWhenNoneOrSeveralFit() async throws {
        for payments in [[], [incoming(1), incoming(2)]] {
            walletHas(payments)
            let next = await check(refunded())
            XCTAssertEqual(next, .stop)
            let label = try await label()
            XCTAssertNil(label)
        }
        XCTAssertTrue(logged("reason=refundNotNamed"))
    }

    func testTheSavedOrdersAddressServesAnAnswerWithNone() async throws {
        try await saveOrder()
        walletHas([incoming(1)])
        _ = await check(refunded(address: nil))
        let label = try await label()
        XCTAssertEqual(label?.basis, .fit)
    }

    func testWithNoAddressNoneIsNamed() async throws {
        walletHas([incoming(1)])
        _ = await check(refunded(address: nil))
        let label = try await label()
        XCTAssertNil(label)
    }

    func testAWalletThatCannotBeReadNamesNone() async throws {
        _ = await check(refunded())
        let label = try await label()
        XCTAssertNil(label)
        XCTAssertTrue(logged("reason=refundWalletNotRead"))
    }

    func testAFittedNameStaysAndTheGivenIdMovesIt() async throws {
        walletHas([incoming(1)])
        _ = await check(refunded())
        walletHas([incoming(1), incoming(2)])
        _ = await check(refunded())
        var label = try await label()
        XCTAssertEqual(label?.txId, Data(repeating: 1, count: 32))

        _ = await check(refunded(txId: givenText))
        label = try await self.label()
        XCTAssertEqual(label, .init(txId: given, basis: .txid))
    }

    func testAPaymentGivenForAnotherOrderIsNotFitted() async throws {
        let other = Data(repeating: 0x22, count: 32)
        let theirs = Data(repeating: 1, count: 32)
        try await store.record(refunded(txId: CardsRelayTransactionId.text(of: theirs)), purchase: .transaction(other),
                               walletId: wallet, network: .testnet)
        walletHas([incoming(1)])
        _ = await check(refunded())
        let label = try await label()
        XCTAssertNil(label)
    }

    func testAnIdThatCannotBeReadNamesNoneAndIsNotFitted() async throws {
        walletHas([incoming(1)])
        _ = await check(refunded(txId: "not-a-transaction"))
        let label = try await label()
        XCTAssertNil(label)
        XCTAssertEqual(refundWallet.asked, 0)
        XCTAssertTrue(logged("reason=refundIdUnreadable"))
    }

    func testAnIdThatCannotBeReadTakesTheFittedNameAway() async throws {
        walletHas([incoming(1)])
        _ = await check(refunded())
        _ = await check(refunded(txId: "not-a-transaction"))
        let label = try await label()
        XCTAssertNil(label)
    }

    func testAfterARefundedAnswerNothingMoreIsAskedInThisOpening() async throws {
        try await saveOrder()
        walletHas([])
        orders.answers = [.success(refunded())]
        let watch = makeWatch()
        _ = await watch.checkOnce()
        let next = await watch.checkOnce()
        XCTAssertEqual(next, .stop)
        XCTAssertEqual(orders.calls.count, 1)
    }

    func testACheckStoppedWhileNamingFinishesTheNameWithoutAskingAgain() async throws {
        try await saveOrder()
        walletHas([incoming(1)])
        orders.answers = [.success(refunded())]
        let watch = makeWatch()
        var check: Task<CardsRelayOrderWatch.Next, Never>?
        refundWallet.during = { check?.cancel() }
        check = Task { await watch.checkOnce() }
        _ = await check?.value
        refundWallet.during = nil

        let next = await watch.checkOnce()

        XCTAssertEqual(next, .stop)
        XCTAssertEqual(orders.calls.count, 1)
        let label = try await label()
        XCTAssertEqual(label?.basis, .fit)
    }

    func testACheckStartedWhileAnEarlierOneIsStillNamingWaitsForIt() async throws {
        try await saveOrder()
        walletHas([incoming(1)])
        orders.answers = [.success(refunded())]
        let watch = makeWatch()
        var check: Task<CardsRelayOrderWatch.Next, Never>?
        var second: Task<CardsRelayOrderWatch.Next, Never>?
        refundWallet.during = { [unowned self] in
            refundWallet.during = nil
            // The screen was covered and shown again while the first check reads the wallet.
            check?.cancel()
            second = Task { await watch.checkOnce() }
        }
        check = Task { await watch.checkOnce() }
        _ = await check?.value
        let next = await second?.value

        XCTAssertEqual(next, .stop)
        XCTAssertEqual(orders.calls.count, 1)
        let label = try await label()
        XCTAssertEqual(label?.basis, .fit)
    }

    func testAWalletThatCouldNotBeReadIsReadAgainOnTheNextStart() async throws {
        try await saveOrder()
        orders.answers = [.success(refunded())]
        let watch = makeWatch()
        _ = await watch.checkOnce()
        walletHas([incoming(1)])

        _ = await watch.checkOnce()

        XCTAssertEqual(orders.calls.count, 1)
        let label = try await label()
        XCTAssertEqual(label?.basis, .fit)
    }

    func testAKeptRefundIdIsNamedWithoutAnAnswer() async throws {
        try await store.record(refunded(txId: givenText), purchase: .transaction(payment),
                               walletId: wallet, network: .testnet)
        try db.run("UPDATE cardsrelay_order_reads SET refundLabelTxId = NULL, refundLabelBasis = NULL")
        orders.answers = [.failure(.noSession)]
        let watch = makeWatch()

        let next = await watch.checkOnce()

        XCTAssertEqual(next, .stop)
        XCTAssertEqual(orders.calls, [], "named from what is kept, with no request")
        XCTAssertNil(watch.condition, "and no sign-in asked for")
        let label = try await label()
        XCTAssertEqual(label, .init(txId: given, basis: .txid))
    }

    /// Runs `body` while the store is still inside a write that changed what is kept.
    private func duringTheNextStoreWrite(_ body: @escaping @MainActor () -> Void) -> NSObjectProtocol {
        var isDone = false
        return NotificationCenter.default.addObserver(forName: CardsRelayOrderStore.readsDidChange, object: nil,
                                                      queue: nil) { _ in
            guard !isDone else { return }
            isDone = true
            Task { @MainActor in body() }
        }
    }

    func testACheckStartedWhileARefundedAnswerIsBeingKeptAsksNoSecondTime() async throws {
        try await saveOrder()
        orders.answers = [.success(refunded())]
        let watch = makeWatch()
        var check: Task<CardsRelayOrderWatch.Next, Never>?
        var second: Task<CardsRelayOrderWatch.Next, Never>?
        let observer = duringTheNextStoreWrite {
            check?.cancel()
            second = Task { await watch.checkOnce() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        check = Task { await watch.checkOnce() }
        _ = await check?.value
        _ = await second?.value

        XCTAssertNotNil(second)
        XCTAssertEqual(orders.calls.count, 1)
    }

    func testACheckStoppedWhileNamingAKeptIdSendsNoRequest() async throws {
        try await store.record(refunded(txId: givenText), purchase: .transaction(payment),
                               walletId: wallet, network: .testnet)
        try db.run("UPDATE cardsrelay_order_reads SET refundLabelTxId = NULL, refundLabelBasis = NULL")
        let watch = makeWatch()
        var check: Task<CardsRelayOrderWatch.Next, Never>?
        let observer = duringTheNextStoreWrite { check?.cancel() }
        defer { NotificationCenter.default.removeObserver(observer) }
        check = Task { await watch.checkOnce() }
        _ = await check?.value

        XCTAssertEqual(orders.calls, [])
    }

    func testANameAlreadyGivenIsNotLoggedAsMissing() async throws {
        try await saveOrder()
        walletHas([incoming(1)])
        orders.answers = [.success(refunded())]
        let watch = makeWatch()
        var check: Task<CardsRelayOrderWatch.Next, Never>?
        var writes = 0
        // The second write is the name by fit: the check is stopped once it has been kept.
        let observer = NotificationCenter.default.addObserver(
            forName: CardsRelayOrderStore.readsDidChange, object: nil, queue: nil) { _ in
            writes += 1
            if writes == 2 { check?.cancel() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        check = Task { await watch.checkOnce() }
        _ = await check?.value
        _ = await watch.checkOnce()

        XCTAssertFalse(logged("reason=refundNotNamed"))
    }

    func testASwitchWhileNamingIsMadeUpForWithoutAskingAgain() async throws {
        try await saveOrder()
        walletHas([incoming(1)])
        orders.answers = [.success(refunded())]
        let own = context.value
        refundWallet.during = { [unowned self] in
            context.value = CardsRelayCallContext(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        }
        let watch = makeWatch()
        var next = await watch.checkOnce()
        XCTAssertEqual(next, .after(2))

        refundWallet.during = nil
        context.value = own
        next = await watch.checkOnce()

        XCTAssertEqual(next, .stop)
        XCTAssertEqual(orders.calls.count, 1)
        let label = try await label()
        XCTAssertEqual(label?.basis, .fit)
    }

    func testACheckStoppedWhileNamingStillGivesTheName() async throws {
        try await saveOrder()
        walletHas([incoming(1)])
        orders.answers = [.success(refunded())]
        let watch = makeWatch()
        var check: Task<CardsRelayOrderWatch.Next, Never>?
        refundWallet.during = { check?.cancel() }
        check = Task { await watch.checkOnce() }
        _ = await check?.value

        let label = try await label()
        XCTAssertEqual(label?.basis, .fit)
    }

    func testACheckStoppedBeforeItsWriteStartsNone() async throws {
        try await store.record(refunded(txId: givenText), purchase: .transaction(payment),
                               walletId: wallet, network: .testnet)
        // The app ended before the name was written (older answers, or a write that was lost).
        try db.run("UPDATE cardsrelay_order_reads SET refundLabelTxId = NULL, refundLabelBasis = NULL")
        let watch = makeWatch()
        var check: Task<CardsRelayOrderWatch.Next, Never>?
        context.onRead = { check?.cancel() }
        check = Task { await watch.checkOnce() }
        _ = await check?.value

        let label = try await label()
        XCTAssertNil(label)
        XCTAssertEqual(orders.calls, [])
    }

    func testAnIdWhoseNameCannotBeWrittenIsKeptAndNamedLaterWithoutAskingAgain() async throws {
        try await saveOrder()
        orders.answers = [.success(refunded(txId: givenText))]
        try db.run("""
            CREATE TRIGGER nolabel BEFORE UPDATE ON cardsrelay_order_reads BEGIN SELECT RAISE(FAIL, 'full'); END
            """)
        let watch = makeWatch()
        var next = await watch.checkOnce()
        XCTAssertEqual(next, .after(2), "the name is tried again")
        let kept = try await stored()
        XCTAssertEqual(kept?.refundTxId, givenText, "the answer is kept")
        XCTAssertNil(kept?.refundLabel)
        try db.run("DROP TRIGGER nolabel")

        next = await watch.checkOnce()

        XCTAssertEqual(next, .stop)
        XCTAssertEqual(orders.calls.count, 1, "named from what is kept")
        let label = try await label()
        XCTAssertEqual(label, .init(txId: given, basis: .txid))
    }

    func testAWipeSeenWhileFinishingTheNameWritesNone() async throws {
        try await saveOrder()
        orders.answers = [.success(refunded())]
        let watch = makeWatch()
        var next = await watch.checkOnce()
        XCTAssertEqual(next, .after(2), "the wallet could not be read")
        walletHas([incoming(1)])
        isWalletWiped = true

        next = await watch.checkOnce()

        XCTAssertEqual(next, .stop)
        let label = try await label()
        XCTAssertNil(label)
        XCTAssertTrue(logged("reason=walletWiped"))
    }

    func testAKeptIdThatCannotBeReadIsNotAskedAboutEither() async throws {
        try await store.record(refunded(txId: "not-a-transaction"), purchase: .transaction(payment), walletId: wallet,
                               network: .testnet)
        orders.answers = [.failure(.noSession)]

        let next = await makeWatch().checkOnce()

        XCTAssertEqual(next, .stop)
        XCTAssertEqual(orders.calls, [])
    }

    func testAnOrderThatIsNotRefundedNamesNone() async throws {
        walletHas([incoming(1)])
        for reason in [CardsRelayOrderReason.refundPending, .cancelled, .underpaid] {
            _ = await check(.fixture(status: .rejected, reason: reason, refund: .fixture(txId: givenText)))
        }
        _ = await check(.fixture(status: .paid))
        let label = try await label()
        XCTAssertNil(label)
        XCTAssertEqual(refundWallet.asked, 0)
    }

    func testAWipeDuringTheWalletReadWritesNoName() async throws {
        try await saveOrder()
        let store = store!, wallet = wallet
        walletHas([incoming(1)])
        refundWallet.during = { try? await store.deleteOrders(ofWallet: wallet) }
        _ = await check(refunded())
        let read = try await stored()
        XCTAssertNil(read)
    }
}
