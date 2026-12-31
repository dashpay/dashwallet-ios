//
//  CardsRelayOrderWatchTests.swift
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

/// The pace, the wait, the lookups, the writes and the stop rules of the watch.
final class CardsRelayOrderWatchTests: CardsRelayOrderWatchTestCase {
    private var paymentText: String { CardsRelayTransactionId.text(of: payment) }

    func testASavedOrderIsReadByItsId() async throws {
        try await saveOrder(id: "order-7")
        _ = await makeWatch().checkOnce()
        XCTAssertEqual(orders.calls, [.byId("order-7")])
    }

    func testEveryReadNamesThePurchasesWalletAndNetwork() async throws {
        let watch = makeWatch()
        _ = await watch.checkOnce()
        _ = await watch.checkOnce()
        let own = CardsRelaySessionKey(walletId: wallet, network: .testnet)
        XCTAssertEqual(orders.expected, [own, own])
    }

    func testAPurchaseWithNoOrderIsLookedForByItsPayment() async throws {
        let watch = makeWatch()
        _ = await watch.checkOnce()
        _ = await watch.checkOnce()
        // Once an answer named the order, it is read by its id.
        XCTAssertEqual(orders.calls, [.byPayment(paymentText), .byId("order-1")])
    }

    func testAnAnswerForAnotherOrderIsNotKept() async throws {
        try await saveOrder(id: "order-1")
        orders.answers = [.success(.fixture(id: "order-2", status: .fulfilled, cards: [.fixture()]))]
        let watch = makeWatch()
        let next = await watch.checkOnce()
        XCTAssertEqual(next, .after(2))
        XCTAssertEqual(watch.lastFailure, .unexpectedResponse(httpStatus: 200))
        let read = try await stored()
        XCTAssertNil(read)
    }

    func testTheAnswerIsKept() async throws {
        orders.answers = [.success(.fixture(status: .rejected, reason: .underpaid))]
        _ = await makeWatch().checkOnce()
        let read = try await stored()
        XCTAssertEqual(read?.reason, "UNDERPAID")
        XCTAssertEqual(read?.walletId, wallet)
    }

    func testTheCheckIsRepeatedEveryTwoSecondsBeforeTheSlowPointAndEveryFifteenAfterIt() async throws {
        var next = await makeWatch(paidAgo: 29).checkOnce()
        XCTAssertEqual(next, .after(2))
        next = await makeWatch(paidAgo: 30).checkOnce()
        XCTAssertEqual(next, .after(15))
    }

    func testTheCardEndsTheChecks() async throws {
        orders.answers = [.success(.fixture()), .success(.fixture(status: .fulfilled, cards: [.fixture()]))]
        let watch = makeWatch()
        watch.start()
        await watch.finished()
        XCTAssertEqual(orders.calls.count, 2)
        XCTAssertEqual(time.slept, [2])
        let read = try await stored()
        XCTAssertEqual(read?.cards.count, 1)
    }

    func testAStoredCardIsNotAskedAbout() async throws {
        try await store.record(.fixture(status: .fulfilled, cards: [.fixture()]), purchase: .transaction(payment),
                               walletId: wallet, network: .testnet)
        let next = await makeWatch().checkOnce()
        XCTAssertEqual(next, .stop)
        XCTAssertEqual(orders.calls, [])
    }

    func testAFulfilledOrderWithNothingToRedeemAndARejectedOneAreAskedOn() async throws {
        for answer in [CardsRelayOrder.fixture(status: .fulfilled, cards: []),
                       .fixture(status: .rejected, reason: .cancelled)] {
            orders.answers = [.success(answer)]
            let next = await makeWatch().checkOnce()
            XCTAssertEqual(next, .after(2))
        }
    }

    func testACardWithNothingToRedeemIsNotReceived() async throws {
        let empty = CardsRelayCard.fixture(number: nil, pin: "", barcodeValue: nil)
        orders.answers = [.success(.fixture(status: .fulfilled, cards: [empty]))]
        let next = await makeWatch().checkOnce()
        XCTAssertEqual(next, .after(2))
        let read = try await stored()
        XCTAssertEqual(read?.cards, [])
        XCTAssertNil(read?.cardsReceivedAt)
    }

    func testEachFieldAloneMakesACardReceived() {
        func card(number: String? = nil, pin: String? = nil, barcodeValue: String? = nil, redeemURL: String? = nil,
                  challenge: String? = nil) -> CardsRelayStoredCard {
            .init(.fixture(number: number, pin: pin, barcodeValue: barcodeValue, redeemURL: redeemURL,
                           redeemURLChallenge: challenge))
        }
        for received in [card(number: "1"), card(pin: "1"), card(barcodeValue: "1"), card(redeemURL: "u"),
                         card(challenge: "c")] {
            XCTAssertTrue(received.hasSomethingToRedeem, "\(received.redeemType ?? "")")
        }
        XCTAssertFalse(card().hasSomethingToRedeem)
    }

    func testAnAnswerOfACancelledCheckIsNotKept() async throws {
        orders.answers = [.success(.fixture(status: .rejected, reason: .refundPending))]
        let watch = makeWatch()
        var check: Task<CardsRelayOrderWatch.Next, Never>?
        orders.during = { check?.cancel() }
        check = Task { await watch.checkOnce() }
        _ = await check?.value
        let read = try await stored()
        XCTAssertNil(read)
    }

    func testAWaitAskedOfACancelledCheckStillHolds() async throws {
        orders.answers = [.failure(.rateLimited(retryAfter: 60))]
        let watch = makeWatch()
        var check: Task<CardsRelayOrderWatch.Next, Never>?
        orders.during = { check?.cancel() }
        check = Task { await watch.checkOnce() }
        _ = await check?.value
        XCTAssertNil(watch.lastFailure)
        XCTAssertEqual(wait.remaining, 60)
    }

    func testSignInIsNoLongerAskedOnceAnOrderIsLookedForByItsPayment() async throws {
        orders.answers = [.failure(.noSession), .failure(.orderNotFound)]
        let watch = makeWatch()
        _ = await watch.checkOnce()
        XCTAssertEqual(watch.condition, .signInRequired)
        _ = await watch.checkOnce()
        XCTAssertNil(watch.condition)
    }

    func testASessionThatCannotBeReadKeepsAskingToSignIn() async throws {
        orders.answers = [.failure(.noSession), .failure(.sessionStoreFailed)]
        let watch = makeWatch()
        _ = await watch.checkOnce()
        _ = await watch.checkOnce()
        XCTAssertEqual(watch.condition, .signInRequired)
    }

    func testAFailureThatSaysNothingOfTheAccountKeepsTheOtherAccount() async throws {
        try await saveOrder()
        orders.answers = [.failure(.orderNotFound), .failure(.connectionFailed)]
        let watch = makeWatch()
        _ = await watch.checkOnce()
        _ = await watch.checkOnce()
        XCTAssertEqual(watch.condition, .otherAccount)
    }

    func testARefundedAnswerEndsTheChecks() async throws {
        orders.answers = [.success(.fixture(status: .rejected, reason: .refunded))]
        refundWallet.payments = .init(paidAmount: 1000, paidAt: time.now, incoming: [])
        let next = await makeWatch().checkOnce()
        XCTAssertEqual(next, .stop)
    }

    func testARefundNamedByItsIdIsNotAskedAbout() async throws {
        try await store.record(.fixture(status: .rejected, reason: .refunded), purchase: .transaction(payment),
                               walletId: wallet, network: .testnet)
        try await store.label(Data(repeating: 7, count: 32), asRefundOf: .transaction(payment), basis: .txid)
        let next = await makeWatch().checkOnce()
        XCTAssertEqual(next, .stop)
        XCTAssertEqual(orders.calls, [])
    }

    func testAStoredRefundNamedByFitOrNotAtAllIsAskedUntilOneAnswer() async throws {
        try await store.record(.fixture(status: .rejected, reason: .refunded), purchase: .transaction(payment),
                               walletId: wallet, network: .testnet)
        orders.answers = [.failure(.connectionFailed), .success(.fixture(status: .paid))]
        refundWallet.payments = .init(paidAmount: 1000, paidAt: time.now, incoming: [])
        let watch = makeWatch()
        watch.start()
        await watch.finished()
        XCTAssertEqual(orders.calls.count, 2)
        let read = try await stored()
        XCTAssertEqual(read?.reason, "REFUNDED", "a refund is final")
    }

    func testAFailureKeepsTheStoredStateAndThePace() async throws {
        orders.answers = [.success(.fixture(status: .rejected, reason: .refundPending))]
        let watch = makeWatch()
        _ = await watch.checkOnce()
        for failure in [CardsRelayError.connectionFailed, .serviceUnavailable, .unexpectedResponse(httpStatus: 200)] {
            orders.answers = [.failure(failure)]
            let next = await watch.checkOnce()
            XCTAssertEqual(next, .after(2))
            XCTAssertEqual(watch.lastFailure, failure)
            XCTAssertNil(watch.condition)
        }
        let read = try await stored()
        XCTAssertEqual(read?.reason, "REFUND_PENDING")
    }

    func testAnOrderNotFoundByItsPaymentIsStillAwaited() async throws {
        orders.answers = [.failure(.orderNotFound)]
        let watch = makeWatch()
        let next = await watch.checkOnce()
        XCTAssertEqual(next, .after(2))
        XCTAssertNil(watch.condition)
    }

    func testAnAskedWaitHoldsAlsoAfterTheScreenWasClosed() async throws {
        orders.answers = [.failure(.rateLimited(retryAfter: 60))]
        var next = await makeWatch().checkOnce()
        XCTAssertEqual(next, .after(60))

        time.now += 10
        next = await makeWatch().checkOnce()
        XCTAssertEqual(next, .after(50))
        XCTAssertEqual(orders.calls.count, 1)

        time.now += 50
        orders.answers = [.success(.fixture())]
        _ = await makeWatch().checkOnce()
        XCTAssertEqual(orders.calls.count, 2)
    }

    func testAnAskedWaitIsCapped() async throws {
        orders.answers = [.failure(.rateLimited(retryAfter: 2_000_000_000))]
        let next = await makeWatch().checkOnce()
        XCTAssertEqual(next, .after(TimeInterval(CardsRelayCheckWait.longest)))
        let left = try XCTUnwrap(wait.remaining)
        XCTAssertLessThanOrEqual(left, TimeInterval(CardsRelayCheckWait.longest))
    }

    func testACheckStoppedBeforeItsRequestSendsNone() async throws {
        try await saveOrder()
        let watch = makeWatch()
        var check: Task<CardsRelayOrderWatch.Next, Never>?
        context.onRead = { check?.cancel() }
        check = Task { await watch.checkOnce() }
        _ = await check?.value
        XCTAssertEqual(orders.calls, [])
    }

    func testAStoreThatCannotBeReadAtTheStartOfACheckAsksNothingAndSaysSo() async throws {
        try db.run("DROP TABLE cardsrelay_order_reads")
        let next = await makeWatch().checkOnce()
        XCTAssertEqual(next, .after(2))
        XCTAssertEqual(orders.calls, [])
        XCTAssertTrue(lines.contains { $0.contains("reason=storeNotRead") })
    }

    func testAnAskedWaitShorterThanThePaceKeepsThePace() async throws {
        orders.answers = [.failure(.rateLimited(retryAfter: 1))]
        let next = await makeWatch(paidAgo: 60).checkOnce()
        XCTAssertEqual(next, .after(15))
    }

    func testAnAnswerThatCannotBeKeptDoesNotEndTheChecks() async throws {
        try db.run("CREATE TRIGGER full BEFORE INSERT ON cardsrelay_order_reads BEGIN SELECT RAISE(FAIL, 'full'); END")
        orders.answers = [.success(.fixture(status: .fulfilled, cards: [.fixture()]))]
        let next = await makeWatch().checkOnce()
        XCTAssertEqual(next, .after(2))
    }

    func testNothingIsAskedAfterStop() async throws {
        let watch = makeWatch()
        orders.during = { watch.stop() }
        watch.start()
        await watch.finished()
        await Task.yield()
        XCTAssertEqual(orders.calls.count, 1)
        XCTAssertEqual(time.slept, [])
    }

    func testStartingAgainChecksAtOnce() async throws {
        orders.answers = [.success(.fixture(status: .fulfilled, cards: [.fixture()]))]
        let watch = makeWatch()
        watch.stop()
        watch.start()
        watch.start()
        await watch.finished()
        XCTAssertEqual(orders.calls.count, 1)
        XCTAssertEqual(time.slept, [])
    }
}
