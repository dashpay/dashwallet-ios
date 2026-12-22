//
//  CardsRelayPurchaseRepeatTests.swift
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

/// An order whose placing is unknown is asked for again under the same key, so CardsRelay ends up with one (AC-09);
/// every other new order waits 10 seconds after the last one (AC-08).
@MainActor
final class CardsRelayPurchaseRepeatTests: XCTestCase {
    private typealias World = CardsRelayPurchaseWorld

    private let unknown = CardsRelayError.orderMayExist(after: .connectionFailed)

    /// A world whose first order is left unknown, and its purchase.
    private func afterAnUnknownOrder(_ error: CardsRelayError? = nil) async throws -> (World, CardsRelayPurchase) {
        let world = try World()
        world.orders.answers = [.failure(error ?? unknown)]
        let purchase = world.makePurchase()
        let result = await world.buy(purchase)
        XCTAssertEqual(result, .orderUnknown)
        XCTAssertEqual(world.broadcasts.count, 0)
        XCTAssertEqual(world.steps.last, .orderUnknown(error ?? unknown))
        return (world, purchase)
    }

    private func keys(_ world: World) -> [String] { world.orders.sent.map(\.request.attemptKey) }

    /// The attempt is gone: the next Confirm waits, then has a new key and a new address read.
    private func assertDropped(_ world: World, _ purchase: CardsRelayPurchase, _ card: CardsRelayPurchase.Card? = nil,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        let sentBefore = world.orders.sent.count
        XCTAssertFalse(purchase.mayConfirm(card ?? world.card()), "the order wait applies", file: file, line: line)
        world.passOrderWait()
        XCTAssertTrue(purchase.mayConfirm(card ?? world.card()), file: file, line: line)
        world.orders.answers = [.success(try World.order(id: "order-new"))]
        await world.buy(purchase, card)
        XCTAssertEqual(world.orders.sent.count, sentBefore + 1, file: file, line: line)
        XCTAssertNotEqual(keys(world).last, "key-1", file: file, line: line)
    }

    // MARK: - Repeating

    func testTheSameValueSpelledOtherwiseRepeatsTheOrder() async throws {
        for range in [false, true] {
            let world = try World()
            world.orders.answers = [.failure(unknown)]
            let purchase = world.makePurchase()
            await world.buy(purchase, world.card(range: range))
            XCTAssertTrue(purchase.repeatsUnknownOrder(world.card("25.00", range: range)))
            XCTAssertFalse(purchase.repeatsUnknownOrder(world.card("25.01", range: range)))
            XCTAssertFalse(purchase.repeatsUnknownOrder(world.card(range: !range)))
            world.orders.answers = [.success(try World.order())]
            await world.buy(purchase, world.card("25.00", range: range))
            XCTAssertEqual(world.orders.sent.map(\.request.attemptKey), ["key-1", "key-1"])
            XCTAssertEqual(world.orders.sent[0], world.orders.sent[1], "the first request, as it was spelled")
        }
    }

    func testEveryCauseOfAnUnknownOrderIsRepeatedUnderTheSameKeyAndAddress() async throws {
        let causes: [CardsRelayError] = [
            .connectionFailed, .serviceUnavailable, .unexpectedResponse(httpStatus: 200), .stillProcessing,
            .unrecognised(code: "NEW", httpStatus: 422, inputs: []), .idempotencyConflict, .rateLimited(retryAfter: 5),
        ]
        for cause in causes {
            let (world, purchase) = try await afterAnUnknownOrder(.orderMayExist(after: cause))
            world.destination = ("yNextAddress", World.wallet)
            world.orders.answers = [.success(try World.order())]
            world.uptime += .seconds(2)
            XCTAssertTrue(purchase.mayConfirm(world.card()), "a repeat is never held back")
            let result = await world.buy(purchase)
            guard case .paid = result else { return XCTFail("\(result) after \(cause)") }
            XCTAssertEqual(world.orders.sent.count, 2)
            XCTAssertEqual(world.orders.sent[0], world.orders.sent[1], "the same request, byte for byte")
            XCTAssertEqual(world.addressesRead, 1)
            XCTAssertTrue(world.steps.contains(.repeated))
            XCTAssertEqual(world.broadcasts.count, 1)
        }
    }

    /// The repeat may be what created the order, so the next new one waits from it.
    func testTheNextNewOrderWaitsFromTheRepeat() async throws {
        let (world, purchase) = try await afterAnUnknownOrder()
        world.uptime += .seconds(8)
        await world.buy(purchase)
        world.uptime += .seconds(9)
        XCTAssertTrue(world.wait.isRunning)
        world.uptime += .seconds(1)
        XCTAssertFalse(world.wait.isRunning)
    }

    func testAFailedCheckOnARepeatKeepsTheAttempt() async throws {
        let (world, purchase) = try await afterAnUnknownOrder()
        world.startRefusal = .networkUnavailable
        let result = await world.buy(purchase)
        XCTAssertEqual(result, .cannotStart(.networkUnavailable))
        XCTAssertEqual(world.orders.sent.count, 1)
        world.startRefusal = nil
        await world.buy(purchase)
        XCTAssertEqual(keys(world), ["key-1", "key-1"])
    }

    /// The earlier send is still unknown, whatever this one says of itself.
    func testARepeatThatPlacedNothingLeavesTheOrderUnknown() async throws {
        for error in [CardsRelayError.rateLimited(retryAfter: 5), .connectionFailed, .sessionStoreFailed,
                      .clientUnknown, .orderMayExist(after: .serviceUnavailable)] {
            let (world, purchase) = try await afterAnUnknownOrder()
            world.orders.answers = [.failure(error)]
            let result = await world.buy(purchase)
            XCTAssertEqual(result, .orderUnknown, "\(error)")
            XCTAssertTrue(purchase.mayConfirm(world.card()))
            await world.buy(purchase)
            XCTAssertEqual(keys(world), ["key-1", "key-1", "key-1"], "\(error)")
        }
    }

    // MARK: - Dropping the attempt

    func testARefusalOfTheRepeatedOrderIsShownAsItselfAndDropsIt() async throws {
        let (world, purchase) = try await afterAnUnknownOrder()
        let soldOut = CardsRelayError.outOfStock(inputs: [], available: 0)
        world.orders.answers = [.failure(soldOut)]
        let result = await world.buy(purchase)
        XCTAssertEqual(result, .refused(soldOut, try XCTUnwrap(CardsRelayRefusalMessage(soldOut))))
        try await assertDropped(world, purchase)
    }

    func testARepeatedOrderThatCannotBePaidDropsIt() async throws {
        let (world, purchase) = try await afterAnUnknownOrder()
        world.orders.answers = [.success(try World.order(status: "paid"))]
        let result = await world.buy(purchase)
        XCTAssertEqual(result, .failed)
        try await assertDropped(world, purchase)
    }

    func testASecondKeyConflictDropsIt() async throws {
        let conflict = CardsRelayError.orderMayExist(after: .idempotencyConflict)
        let (world, purchase) = try await afterAnUnknownOrder(conflict)
        let result = await world.buy(purchase)
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(keys(world), ["key-1", "key-1"])
        try await assertDropped(world, purchase)
    }

    func testAConflictAfterAnotherCauseIsTheFirstOne() async throws {
        let (world, purchase) = try await afterAnUnknownOrder()
        world.orders.answers = [.failure(CardsRelayError.orderMayExist(after: .idempotencyConflict))]
        let first = await world.buy(purchase)
        XCTAssertEqual(first, .orderUnknown)
        let second = await world.buy(purchase)
        XCTAssertEqual(second, .failed)
    }

    func testAnotherAmountDropsItForGood() async throws {
        let (world, purchase) = try await afterAnUnknownOrder()
        let other = world.card("50")
        XCTAssertFalse(purchase.mayConfirm(other))
        XCTAssertTrue(purchase.mayConfirm(world.card()), "asking about another amount drops nothing")
        world.passOrderWait()
        await world.buy(purchase, other)
        XCTAssertEqual(keys(world), ["key-1", "key-2"])
        world.passOrderWait()
        await world.buy(purchase)
        XCTAssertEqual(keys(world), ["key-1", "key-2", "key-3"])
    }

    /// Confirming another amount is enough, also when that purchase could not start.
    func testAnotherAmountThatCouldNotStartDropsItToo() async throws {
        let (world, purchase) = try await afterAnUnknownOrder()
        world.passOrderWait()
        world.startRefusal = .networkUnavailable
        await world.buy(purchase, world.card("50"))
        world.startRefusal = nil
        await world.buy(purchase)
        XCTAssertEqual(keys(world), ["key-1", "key-2"])
    }

    func testAnotherAmountOverDetailsThatWereNotReadKeepsIt() async throws {
        let (world, purchase) = try await afterAnUnknownOrder()
        world.passOrderWait()
        let result = await world.buy(purchase, world.card("50"), onlyRepeats: true)
        XCTAssertEqual(result, .detailsNotRead)
        await world.buy(purchase, onlyRepeats: true)
        XCTAssertEqual(keys(world), ["key-1", "key-1"])
    }

    func testThirtyMinutesAfterTheFirstSendItIsDropped() async throws {
        let (world, purchase) = try await afterAnUnknownOrder()
        world.time.addTimeInterval(1_799)
        XCTAssertTrue(purchase.mayConfirm(world.card()))
        world.time.addTimeInterval(1)
        try await assertDropped(world, purchase)
    }

    func testAnotherWalletOrNetworkDropsIt() async throws {
        for context in [CardsRelayCallContext(walletId: World.otherWallet, network: .testnet),
                        CardsRelayCallContext(walletId: World.wallet, network: .mainnet)] {
            let (world, purchase) = try await afterAnUnknownOrder()
            world.context = context
            XCTAssertFalse(purchase.mayConfirm(world.card()))
        }
    }

    func testAnotherScreenHasNoAttemptToRepeat() async throws {
        let (world, _) = try await afterAnUnknownOrder()
        try await assertDropped(world, world.makePurchase())
    }

    // MARK: - The order wait

    func testTheWaitStartsWithEveryNewOrderWhateverItsAnswer() async throws {
        let answers: [Swift.Result<CardsRelayOrder, Error>] = [
            .success(try World.order()), .failure(CardsRelayError.orderRefused), .failure(unknown),
        ]
        for answer in answers {
            let world = try World()
            world.orders.answers = [answer]
            await world.buy(world.makePurchase())
            XCTAssertTrue(world.wait.isRunning)
        }
    }

    func testATapDuringTheWaitOrdersNothing() async throws {
        let world = try World()
        world.pin = .cancelled
        let purchase = world.makePurchase()
        await world.buy(purchase)
        let result = await world.buy(purchase)
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(world.orders.sent.count, 1)
        XCTAssertEqual(world.steps.last, .stopped(.orderWait, order: nil))
    }
}
