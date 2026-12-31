//
//  CardsRelayShieldedOrderWatchTests.swift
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
import SQLite
import XCTest

/// The checks of an open card screen for an order paid from the shielded balance.
@MainActor
final class CardsRelayShieldedOrderWatchTests: CardsRelayOrderWatchTestCase {
    private let key = GiftCardPurchaseKey.shieldedOrder("shielded-1")

    override func setUp() async throws {
        try await super.setUp()
        let time = time!
        store = CardsRelayOrderStore(connection: db, now: { time.now }, log: { _ in }, purchaseRowsDeleted: { _ in })
    }

    private func save(_ state: CardsRelayPaymentState = .paid, paidAgo: TimeInterval = 0) async throws {
        try await store.save(.shieldedFixture(
            .fixture(startedAtMs: 1, state: state, source: .send),
            paidAt: state == .paid ? time.now.addingTimeInterval(-paidAgo) : nil))
    }

    private func answer(_ status: CardsRelayOrderStatus, _ reason: CardsRelayOrderReason? = nil,
                        cards: [CardsRelayCard]? = nil, refundTxId: String? = nil) -> CardsRelayOrder {
        .fixture(id: "shielded-1", status: status, reason: reason, cards: cards,
                 refund: refundTxId.map { .fixture(txId: $0) })
    }

    private func shieldedWatch() -> CardsRelayOrderWatch { makeWatch(key: key, paidAt: nil) }

    private func read() async throws -> CardsRelayOrderRead? { try await store.read(purchase: key) }

    /// The launch check can ask while this question is under way, and be answered first.
    func testACardThatTheLaunchCheckReceivedEndsTheChecks() async throws {
        try await save()
        orders.during = { [self] in
            _ = try? await store.record(answer(.fulfilled, cards: [.fixture()]), purchase: key, walletId: wallet,
                                        network: .testnet)
        }
        orders.answers = [.success(answer(.paid))]
        let next = await shieldedWatch().checkOnce()
        XCTAssertEqual(next, .stop, "the card is here")
        let read = try await read()
        XCTAssertEqual(read?.status, CardsRelayOrderStatus.fulfilled.wire)
    }

    // MARK: - Pace

    func testAPaidOrderIsCheckedAtThePaceOfACoreOne() async throws {
        try await save(paidAgo: 0)
        orders.answers = [.success(answer(.paid))]
        let watch = shieldedWatch()
        var age: TimeInterval = 0
        while age < 600 {
            let pace: TimeInterval = age < 30 ? 2 : 15
            let next = await watch.checkOnce()
            XCTAssertEqual(next, .after(pace), "\(age) s after the payment")
            time.now += pace
            age += pace
        }
        XCTAssertEqual(orders.calls, Array(repeating: .byId("shielded-1"), count: 15 + 38))
        XCTAssertEqual(Set(orders.expected), [CardsRelaySessionKey(walletId: wallet, network: .testnet)])
    }

    func testAnOrderNotPaidIsCheckedEveryFifteenSeconds() async throws {
        for state in [CardsRelayPaymentState.possiblyPaid, .notSent] {
            try await setUp()
            try await save(state)
            orders.answers = [.success(answer(.unpaid))]
            let watch = shieldedWatch()
            for _ in 0..<40 {
                let next = await watch.checkOnce()
                XCTAssertEqual(next, .after(15))
                time.now += 15
            }
            XCTAssertEqual(orders.calls.count, 40, "10 minutes")
        }
    }

    func testAnOrderThatTurnsPaidGetsThePaceOfAPaidOne() async throws {
        try await save(.possiblyPaid)
        orders.answers = [.success(answer(.unpaid)), .success(answer(.paid))]
        let watch = shieldedWatch()
        _ = await watch.checkOnce()
        time.now += 15
        let byAnswer = await watch.checkOnce()
        XCTAssertEqual(byAnswer, .after(2), "CardsRelay's own word made it paid now")

        try await setUp()
        try await save(.possiblyPaid)
        orders.answers = [.success(answer(.unpaid))]
        let other = shieldedWatch()
        _ = await other.checkOnce()
        try await store.apply(.row(.confirmed), order: "shielded-1")
        let byRow = await other.checkOnce()
        XCTAssertEqual(byRow, .after(2))
    }

    func testAWaitCardsRelayAsksForHolds() async throws {
        try await save()
        orders.answers = [.failure(.rateLimited(retryAfter: 60))]
        let watch = shieldedWatch()
        _ = await watch.checkOnce()
        time.now += 20
        let next = await watch.checkOnce()
        XCTAssertEqual(next, .after(40))
        XCTAssertEqual(orders.calls.count, 1)
    }

    // MARK: - Ends

    func testTheCardIsKeptAndEndsTheChecks() async throws {
        try await save()
        orders.answers = [.success(answer(.paid)), .success(answer(.fulfilled, cards: [.fixture()]))]
        let watch = shieldedWatch()
        watch.start()
        await watch.finished()
        XCTAssertEqual(time.slept, [2])
        let kept = try await read()
        XCTAssertEqual(kept?.cards.count, 1)
        let next = await shieldedWatch().checkOnce()
        XCTAssertEqual(next, .stop)
        XCTAssertEqual(orders.calls.count, 2, "a stored card is not asked about")
    }

    func testARefundIsNamedByItsId() async throws {
        try await save()
        let refund = Data((0..<32).map { UInt8($0) })
        orders.answers = [.success(answer(.rejected, .refunded, refundTxId: CardsRelayTransactionId.text(of: refund)))]
        let next = await shieldedWatch().checkOnce()
        XCTAssertEqual(next, .stop)
        let kept = try await read()
        XCTAssertEqual(kept?.refundLabel, .init(txId: refund, basis: .txid))
        XCTAssertEqual(refundWallet.asked, 0)
    }

    func testARefundWithoutAReadableIdLooksAtNoIncomingPayment() async throws {
        for id in [nil, "not-a-transaction"] {
            try await setUp()
            try await save()
            refundWallet.payments = CardsRelayWalletPayments(paidAmount: 50_000_000, paidAt: time.now, incoming: [])
            orders.answers = [.success(answer(.rejected, .refunded, refundTxId: id))]
            let next = await shieldedWatch().checkOnce()
            XCTAssertEqual(next, .stop)
            XCTAssertEqual(refundWallet.asked, 0)
            let kept = try await read()
            XCTAssertEqual(kept?.reason, "REFUNDED")
            XCTAssertNil(kept?.refundLabel)
        }
    }

    // MARK: - Access

    func testWithoutASessionTheChecksStopAndAskToSignIn() async throws {
        try await save(.possiblyPaid)
        orders.answers = [.failure(.noSession)]
        let watch = shieldedWatch()
        let next = await watch.checkOnce()
        XCTAssertEqual(next, .stop)
        XCTAssertEqual(watch.condition, .signInRequired)
    }

    func testAnotherAccountIsToldSo() async throws {
        try await save()
        orders.answers = [.failure(.orderNotFound)]
        let watch = shieldedWatch()
        let next = await watch.checkOnce()
        XCTAssertEqual(next, .stop)
        XCTAssertEqual(watch.condition, .otherAccount)
    }

    func testNothingIsAskedOrKeptUnderAnotherWalletOrNetwork() async throws {
        try await save()
        let own = context.value
        let watch = shieldedWatch()
        for other in [CardsRelayCallContext(walletId: Data(repeating: 0xB2, count: 32), network: .testnet),
                      .init(walletId: wallet, network: .mainnet)] {
            context.value = other
            _ = await watch.checkOnce()
        }
        XCTAssertEqual(orders.calls, [])

        context.value = own
        orders.answers = [.success(answer(.fulfilled, cards: [.fixture()]))]
        orders.during = { [context] in context?.value = .init(walletId: nil, network: .testnet) }
        _ = await watch.checkOnce()
        XCTAssertEqual(orders.calls.count, 1)
        let kept = try await read()
        XCTAssertNil(kept)
    }

    func testAWipedOrderIsNeitherAskedAboutNorBroughtBack() async throws {
        let gone = shieldedWatch()
        let first = await gone.checkOnce()
        XCTAssertEqual(first, .stop)
        XCTAssertEqual(orders.calls, [])

        try await save()
        orders.answers = [.success(answer(.fulfilled, cards: [.fixture()]))]
        orders.during = { [store, wallet] in try? await store?.deleteOrders(ofWallet: wallet) }
        let watch = shieldedWatch()
        let next = await watch.checkOnce()
        XCTAssertEqual(next, .stop)
        let kept = try await read()
        XCTAssertNil(kept)
    }

    func testAWipeBeforeTheRefundIsNamedIsNotCalledAnIdOfAnotherOrder() async throws {
        try await save()
        let refund = CardsRelayTransactionId.text(of: Data(repeating: 7, count: 32))
        orders.answers = [.success(answer(.rejected, .refunded, refundTxId: refund))]
        let wiping = deleteReadsOnceKept()
        defer { NotificationCenter.default.removeObserver(wiping) }
        let watch = shieldedWatch()
        let next = await watch.checkOnce()
        XCTAssertEqual(next, .stop)
        XCTAssertEqual(lines.last, "watch order=shielded-1 paymentNetwork=shielded reason=walletWiped")
        XCTAssertFalse(lines.contains { $0.contains("refundIdHeld") })
    }

    // MARK: - Lines

    func testTheLinesNameTheOrderAndItsPaymentNetwork() async throws {
        try await save()
        orders.answers = [.success(answer(.paid)), .failure(.orderNotFound)]
        let watch = shieldedWatch()
        _ = await watch.checkOnce()
        _ = await watch.checkOnce()
        XCTAssertEqual(lines, ["watch order=shielded-1 paymentNetwork=shielded state=paid",
                               "watch order=shielded-1 paymentNetwork=shielded reason=otherAccount"])

        lines = []
        orders.answers = [.failure(.connectionFailed)]
        let failing = shieldedWatch()
        _ = await failing.checkOnce()
        XCTAssertEqual(lines, ["watch order=shielded-1 paymentNetwork=shielded reason=notAnswered"])
        XCTAssertEqual(CardsRelayLog.watchLine(.storeNotRead, orderId: nil, purchase: key),
                       "watch order=shielded-1 paymentNetwork=shielded reason=storeNotRead")
    }
}
