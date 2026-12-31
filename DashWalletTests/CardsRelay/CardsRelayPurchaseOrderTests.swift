//
//  CardsRelayPurchaseOrderTests.swift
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

/// From Confirm to an accepted quote: what stops a purchase before the PIN, and how many orders each stop leaves.
@MainActor
final class CardsRelayPurchaseOrderTests: XCTestCase {
    private typealias World = CardsRelayPurchaseWorld

    private func makeWorld() throws -> World { try World() }

    /// Runs one purchase that must end before the PIN with nothing saved and nothing paid.
    private func assertStops(_ world: World, _ expected: CardsRelayPurchase.Result, orders: Int,
                             last: CardsRelayPurchaseLog.Step, file: StaticString = #filePath,
                             line: UInt = #line) async throws {
        let result = await world.buy(world.makePurchase())
        XCTAssertEqual(result, expected, file: file, line: line)
        XCTAssertEqual(world.orders.sent.count, orders, "orders", file: file, line: line)
        XCTAssertEqual(world.debitsAsked, [], "PINs", file: file, line: line)
        XCTAssertEqual(world.broadcasts.count, 0, "payments", file: file, line: line)
        let saved = try await world.savedOrders()
        XCTAssertEqual(saved, [], file: file, line: line)
        XCTAssertEqual(world.steps.first, .confirmTapped, file: file, line: line)
        XCTAssertEqual(world.steps.last, last, file: file, line: line)
    }

    // MARK: - The order

    func testAFixedCardIsOrderedOnceForTheCapturedWallet() async throws {
        let world = try makeWorld()
        await world.buy(world.makePurchase())
        XCTAssertEqual(world.orders.sent, [World.Orders.Sent(
            request: CardsRelayOrderRequest(merchantId: "mock-number-fixed",
                                            amount: .denomination(CardsRelayAmount(text: "25")),
                                            refundAddress: World.refundAddress, attemptKey: "key-1",
                                            paymentNetwork: .core),
            session: CardsRelaySessionKey(walletId: World.wallet, network: .testnet))])
        XCTAssertEqual(world.addressesRead, 1)
    }

    func testARangeCardIsOrderedByItsExactAmount() async throws {
        let world = try makeWorld()
        await world.buy(world.makePurchase(), world.card("52.75", range: true))
        XCTAssertEqual(world.orders.sent.map(\.request.amount), [.range(CardsRelayAmount(text: "52.75"))])
    }

    func testTheLogNamesTheQuoteAgainstThePriceShown() async throws {
        let world = try makeWorld()
        await world.buy(world.makePurchase())
        XCTAssertEqual(world.steps[1], .orderPlaced(order: "order-1", CardsRelayPurchaseLog.Prices(
            quotedFiat: CardsRelayAmount(text: "23.70"), shownFiat: Decimal(string: "23.70") ?? 0,
            quotedDuffs: World.confirmedDuffs, shownDuffs: World.confirmedDuffs)))
    }

    // MARK: - Before the order

    func testOfflineRestoringOrTooLittleDashOrdersNothing() async throws {
        let cases: [(SendAmountError, CardsRelayPurchaseLog.StopReason)] = [
            (.networkUnavailable, .offline), (.syncingChain, .restoring), (.insufficientFunds, .insufficientFunds),
            (.fundsStillConfirming(5, nothingUsableYet: false), .insufficientFunds),
        ]
        for (refusal, reason) in cases {
            let world = try makeWorld()
            world.startRefusal = refusal
            try await assertStops(world, .cannotStart(refusal), orders: 0, last: .stopped(reason, order: nil))
            XCTAssertFalse(world.wait.isRunning, "the order wait is not started")
        }
    }

    /// The wallet's own state and the session are told first; no order wait starts for an order that is not placed.
    func testOnlyARepeatIsOrderedOverDetailsThatWereNotRead() async throws {
        let cases: [(SendAmountError?, Int?, CardsRelayPurchase.Result)] = [
            (.networkUnavailable, 1, .cannotStart(.networkUnavailable)),
            (.syncingChain, 1, .cannotStart(.syncingChain)),
            (.insufficientFunds, 1, .cannotStart(.insufficientFunds)), (nil, nil, .sessionEnded),
            (nil, 1, .detailsNotRead),
        ]
        for (refusal, signIn, expected) in cases {
            let world = try World()
            world.startRefusal = refusal
            world.orders.signIn = signIn
            let result = await world.buy(world.makePurchase(), onlyRepeats: true)
            XCTAssertEqual(result, expected)
            XCTAssertEqual(world.orders.sent.count, 0)
            XCTAssertFalse(world.wait.isRunning)
        }
    }

    func testAnEndedSessionOrdersNothing() async throws {
        let world = try makeWorld()
        world.orders.signIn = nil
        try await assertStops(world, .sessionEnded, orders: 0, last: .stopped(.sessionEnded, order: nil))
        XCTAssertFalse(world.wait.isRunning)
    }

    func testASessionThatCannotBeReadOrdersNothing() async throws {
        let world = try makeWorld()
        world.orders.signInFailure = .sessionStoreFailed
        try await assertStops(world, .failed, orders: 0, last: .stopped(.sessionNotRead, order: nil))
    }

    func testNoUnusedAddressOrdersNothing() async throws {
        let world = try makeWorld()
        world.destination = nil
        try await assertStops(world, .couldNotStart, orders: 0, last: .stopped(.noRefundAddress, order: nil))
        XCTAssertFalse(world.wait.isRunning)
    }

    func testAnAddressOfAnotherWalletOrdersNothing() async throws {
        let world = try makeWorld()
        world.destination = (World.refundAddress, World.otherWallet)
        try await assertStops(world, .failed, orders: 0, last: .stopped(.walletChanged, order: nil))
        XCTAssertFalse(world.wait.isRunning)
    }

    func testNoActiveWalletOrdersNothing() async throws {
        let world = try makeWorld()
        world.context = CardsRelayCallContext(walletId: nil, network: .testnet)
        try await assertStops(world, .failed, orders: 0, last: .stopped(.walletChanged, order: nil))
    }

    func testASwitchWhileTheSignInIsReadOrdersNothing() async throws {
        for signIn in [Int?.some(1), nil] { // the session left behind is still there, or has ended too
            for context in [CardsRelayCallContext(walletId: World.otherWallet, network: .testnet),
                            CardsRelayCallContext(walletId: World.wallet, network: .mainnet)] {
                let world = try makeWorld()
                world.orders.signIn = signIn
                world.orders.whileReadingSignIn = { world.context = context }
                try await assertStops(world, .failed, orders: 0, last: .stopped(.walletChanged, order: nil))
                XCTAssertFalse(world.wait.isRunning)
            }
        }
    }

    // MARK: - CardsRelay's answer

    /// The order came back: nothing is read from the wallet that is active now, and no price is asked.
    func testASwitchWhileAnOrderIsPlacedIsToldBeforeFundsAndPrice() async throws {
        for coversQuote in [true, false] {
            let world = try makeWorld()
            world.coversQuote = coversQuote
            world.orders.answers = [.success(try World.order(duffs: World.confirmedDuffs * 2))]
            world.orders.whilePlacing = {
                world.context = CardsRelayCallContext(walletId: World.otherWallet, network: .testnet)
            }
            try await assertStops(world, .failed, orders: 1, last: .stopped(.walletChanged, order: "order-1"))
            XCTAssertEqual(world.priceQuestions, [])
        }
    }

    func testASessionEndedInTheAnswerEndsThePurchase() async throws {
        for error in [CardsRelayError.authInvalid, .noSession, .renewalAbandoned, .orderMayExist(after: .authInvalid)] {
            let world = try makeWorld()
            world.orders.answers = [.failure(error)]
            try await assertStops(world, .sessionEnded, orders: 1, last: .stopped(.sessionEnded, order: nil))
        }
    }

    /// The client reports a switch as «no session»; the wallet user is told what happened, not to sign in.
    func testASwitchWhileTheOrderIsPlacedIsNotAnEndedSession() async throws {
        let world = try makeWorld()
        world.orders.answers = [.failure(CardsRelayError.noSession)]
        world.orders.whilePlacing = { world.context = CardsRelayCallContext(walletId: World.wallet, network: .mainnet) }
        try await assertStops(world, .failed, orders: 1, last: .stopped(.walletChanged, order: nil))
    }

    func testARefusalCarriesItsMessage() async throws {
        for error in [CardsRelayError.outOfStock(inputs: [], available: 0), .orderRefused, .unpaidOrdersPaused(retryAfter: nil),
                      .rateLimited(retryAfter: 30), .clientUnknown] {
            let world = try makeWorld()
            world.orders.answers = [.failure(error)]
            let message = try XCTUnwrap(CardsRelayRefusalMessage(error))
            try await assertStops(world, .refused(error, message), orders: 1, last: .refused(error))
        }
    }

    func testAFailureThatPlacedNothingIsAFailedPurchase() async throws {
        for error in [CardsRelayError.connectionFailed, .sessionStoreFailed, .notAvailableOnNetwork] {
            let world = try makeWorld()
            world.orders.answers = [.failure(error)]
            try await assertStops(world, .failed, orders: 1, last: .stopped(.orderNotSent, order: nil))
        }
    }

    func testAnOrderThatCannotBePaidSafelyAsksNothing() async throws {
        let world = try makeWorld()
        world.orders.answers = [.success(try World.order(refund: "ySomeoneElse"))]
        try await assertStops(world, .failed, orders: 1,
                              last: .stopped(.notPayable(.otherRefundAddress), order: "order-1"))
        XCTAssertEqual(world.priceQuestions, [])
    }

    func testACorePurchaseAnsweredWithAShieldedOrderPaysNothing() async throws {
        let world = try makeWorld()
        world.orders.answers = [.success(try World.order(network: "shielded"))]
        try await assertStops(world, .failed, orders: 1,
                              last: .stopped(.notPayable(.otherPaymentNetwork), order: "order-1"))
        XCTAssertEqual(world.priceQuestions, [])
        let line = CardsRelayPurchaseLog.line(for: .stopped(.notPayable(.otherPaymentNetwork), order: "order-1"))
        XCTAssertTrue(line.contains("notPayable.otherPaymentNetwork"), line)
    }

    // MARK: - The price

    func testAQuoteTheDashDoesNotCoverIsNotPutToTheWalletUser() async throws {
        let world = try makeWorld()
        world.orders.answers = [.success(try World.order(duffs: World.confirmedDuffs * 2))]
        world.coversQuote = false
        try await assertStops(world, .quoteNotCovered, orders: 1, last: .stopped(.quoteNotCovered, order: "order-1"))
        XCTAssertEqual(world.priceQuestions, [])
    }

    /// The question itself is `confirmQuote`'s; the purchase hands it every quote and logs an answer to a higher one.
    func testOnlyAnAnswerToAHigherQuoteIsLoggedAsAccepted() async throws {
        let half = World.confirmedDuffs / 200 // 0.5%
        for (duffs, isHigher) in [(World.confirmedDuffs - 1, false), (World.confirmedDuffs, false),
                                  (World.confirmedDuffs + half, false), (World.confirmedDuffs + half + 1, true)] {
            let world = try makeWorld()
            world.orders.answers = [.success(try World.order(duffs: duffs))]
            let result = await world.buy(world.makePurchase())
            guard case .paid = result else { return XCTFail("\(result) at \(duffs)") }
            XCTAssertEqual(world.priceQuestions, [duffs])
            XCTAssertEqual(world.steps.contains(.priceAccepted(order: "order-1")), isHigher, "\(duffs)")
            XCTAssertEqual(world.broadcasts.map(\.amount), [duffs])
        }
    }

    func testADeclinedPriceIsSilent() async throws {
        let world = try makeWorld()
        world.priceAnswer = .declined
        try await assertStops(world, .cancelled, orders: 1, last: .priceDeclined(order: "order-1"))
    }

    func testAClosedScreenEndsThePurchaseSilently() async throws {
        let world = try makeWorld()
        world.priceAnswer = .screenClosed
        try await assertStops(world, .cancelled, orders: 1, last: .stopped(.screenClosed, order: "order-1"))
    }

    /// The price was settled, and the screen was left while the order was being saved.
    func testAScreenClosedAfterThePriceEndsThePurchaseBeforeThePIN() async throws {
        let world = try makeWorld()
        world.whilePriceIsAsked = { world.isScreenGone = true }
        let result = await world.buy(world.makePurchase())
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(world.steps.last, .stopped(.screenClosed, order: "order-1"))
        XCTAssertEqual(world.debitsAsked, [])
        XCTAssertTrue(world.broadcasts.isEmpty)
    }

    /// The session was renewed on the way: CardsRelay got the order seconds after the tap.
    func testTheWaitCountsFromTheAnswerToAnOrder() async throws {
        let world = try makeWorld()
        world.orders.whilePlacing = { world.uptime += .seconds(5) }
        await world.buy(world.makePurchase())
        world.uptime += .seconds(9)
        XCTAssertTrue(world.wait.isRunning)
        world.uptime += .seconds(1)
        XCTAssertFalse(world.wait.isRunning)
    }

    func testAPriceAcceptedAfterTheExpiryIsNotPaid() async throws {
        let world = try makeWorld()
        world.whilePriceIsAsked = { world.time.addTimeInterval(1_800) }
        try await assertStops(world, .quoteExpired, orders: 1, last: .stopped(.quoteExpired, order: "order-1"))
    }

    func testAWalletOrNetworkSwitchWhileThePriceIsAskedIsNotPaid() async throws {
        for context in [CardsRelayCallContext(walletId: World.otherWallet, network: .testnet),
                        CardsRelayCallContext(walletId: World.wallet, network: .mainnet)] {
            let world = try makeWorld()
            world.whilePriceIsAsked = { world.context = context }
            try await assertStops(world, .failed, orders: 1, last: .stopped(.walletChanged, order: "order-1"))
        }
    }

    /// The switch wins over the answer: the wallet user learns that the purchase is over.
    func testASwitchWithADeclinedPriceIsToldAsAFailedPurchase() async throws {
        for answer in [CardsRelayPurchase.PriceAnswer.declined, .screenClosed] {
            let world = try makeWorld()
            world.priceAnswer = answer
            world.whilePriceIsAsked = {
                world.context = CardsRelayCallContext(walletId: World.otherWallet, network: .testnet)
            }
            try await assertStops(world, .failed, orders: 1, last: .stopped(.walletChanged, order: "order-1"))
        }
    }
}
