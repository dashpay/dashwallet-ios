//
//  CardsRelayPurchasePaymentTests.swift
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

/// From the accepted quote to the paid card: the order is saved first, paid at most once, and never from another
/// wallet or after it expired.
@MainActor
final class CardsRelayPurchasePaymentTests: XCTestCase {
    private typealias World = CardsRelayPurchaseWorld

    private let firstTxId = Data(repeating: 1, count: 32)

    private func saved(_ world: World) async throws -> CardsRelaySavedOrder? {
        try await world.store.order(id: "order-1")
    }

    // MARK: - Paid

    func testAConfirmedCardIsSavedPaidOnceAndRecorded() async throws {
        let world = try World()
        var savedAtPIN: CardsRelaySavedOrder?
        let looked = expectation(description: "the order is read while the PIN is open")
        world.whilePINIsOpen = {
            Task {
                savedAtPIN = try await self.saved(world)
                looked.fulfill()
            }
        }

        let result = await world.buy(world.makePurchase())
        await fulfillment(of: [looked], timeout: 2)

        XCTAssertEqual(result, .paid(txId: firstTxId))
        XCTAssertEqual(world.orders.sent.count, 1)
        XCTAssertEqual(world.broadcasts.map(\.address), [World.paymentAddress])
        XCTAssertEqual(world.broadcasts.map(\.amount), [World.confirmedDuffs])
        XCTAssertEqual(world.debitsAsked, [World.confirmedDuffs + World.fee], "the PIN asks for the fee too")
        let expected = CardsRelaySavedOrder(
            id: "order-1", walletId: World.wallet, network: .testnet, paymentAddress: World.paymentAddress,
            refundAddress: World.refundAddress, percentDiscount: "5.2", savingsBasisPoints: 525, merchantName: "Mock Number",
            merchantUrl: "https://mock.example", merchantIconUrl: "https://mock.example/icon.png", price: 25,
            createdAt: world.time, txId: nil, paidAt: nil)
        XCTAssertEqual(savedAtPIN, expected, "saved in full before the PIN")
        let paid = try await saved(world)
        XCTAssertEqual(paid?.txId, firstTxId)
        XCTAssertNotNil(paid?.paidAt)
        XCTAssertEqual(paid?.merchantName, "Mock Number")
        XCTAssertEqual(paid?.createdAt, world.time)
        XCTAssertEqual(world.records, [GiftCardPurchaseRecord(
            txidWire: firstTxId, walletId: World.wallet, provider: .cardsRelay, merchantName: "Mock Number",
            merchantUrl: "https://mock.example", merchantIconUrl: "https://mock.example/icon.png", price: 25,
            note: nil)])
        XCTAssertEqual(world.steps.dropFirst(2), [.saved(order: "order-1"), .pinAsked(order: "order-1"),
                                                  .paid(order: "order-1", txId: firstTxId)])
    }

    /// The screen can close while the transaction is built: the prompt is not shown then.
    func testAScreenClosedBeforeThePromptAsksNoPINAndSendsNothing() async throws {
        let world = try World()
        world.whileTransactionIsBuilt = { world.isScreenGone = true }
        let result = await world.buy(world.makePurchase())
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(world.debitsAsked, [])
        XCTAssertEqual(world.broadcasts.count, 0)
        XCTAssertFalse(world.steps.contains(.pinAsked(order: "order-1")), "no PIN was asked for")
    }

    /// The wallet can be removed while its payment is finishing.
    func testAPaymentThatEndsAfterItsOrderWasDeletedLeavesNoRows() async throws {
        let world = try World()
        var rowsWritten = 0
        let purchase = world.makePurchase(record: { [db = world.db] purchase in
            // The wallet goes first: what is written after it is what the purchase has to delete itself.
            do {
                try await world.store.deleteOrders(ofWallet: World.wallet)
                try db.run(GiftCard.table.insert(GiftCard.txId <- purchase.txidWire,
                                                 GiftCard.merchantName <- purchase.merchantName,
                                                 GiftCard.price <- "25"))
                rowsWritten = try db.scalar(GiftCard.table.count)
            } catch {
                XCTFail("\(error)")
            }
            return true
        })
        let result = await world.buy(purchase)
        XCTAssertEqual(result, .paid(txId: firstTxId))
        XCTAssertEqual(rowsWritten, 1, "there was a row to delete")
        XCTAssertEqual(try world.db.scalar(GiftCard.table.count), 0)
    }

    func testAnUnknownOutcomeIsKeptAsPaid() async throws {
        for broadcast in [World.Broadcast.unknown, .throwsUnclassified] {
            let world = try World()
            world.broadcast = broadcast
            let result = await world.buy(world.makePurchase())
            XCTAssertEqual(result, .paidOutcomeUnknown(txId: firstTxId))
            XCTAssertEqual(world.broadcasts.count, 1)
            let order = try await saved(world)
            XCTAssertEqual(order?.txId, firstTxId)
            XCTAssertNotNil(order?.paidAt)
            XCTAssertEqual(world.records.map(\.txidWire), [firstTxId])
            XCTAssertEqual(world.steps.last, .outcomeUnknown(order: "order-1", txId: firstTxId))
        }
    }

    /// The payment reached the network in time; the expiry passing later changes nothing.
    func testAnExpiryAfterTheHandOverChangesNothing() async throws {
        let world = try World()
        let purchase = world.makePurchase(record: { _ in
            world.time.addTimeInterval(3_600)
            return true
        })
        let result = await world.buy(purchase)
        XCTAssertEqual(result, .paid(txId: firstTxId))
    }

    // MARK: - Not sent

    /// The order is saved, holds no txid and is not paid; nothing is recorded.
    private func assertNotPaid(_ world: World, _ result: CardsRelayPurchase.Result,
                               _ expected: CardsRelayPurchase.Result, broadcasts: Int = 0,
                               last: CardsRelayPurchaseLog.StopReason,
                               file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertEqual(result, expected, file: file, line: line)
        XCTAssertEqual(world.broadcasts.count, broadcasts, file: file, line: line)
        let order = try await saved(world)
        XCTAssertNotNil(order, file: file, line: line)
        XCTAssertNil(order?.txId, file: file, line: line)
        XCTAssertNil(order?.paidAt, file: file, line: line)
        XCTAssertEqual(world.records, [], file: file, line: line)
        XCTAssertEqual(world.steps.last, .stopped(last, order: "order-1"), file: file, line: line)
    }

    func testACancelledPINIsSilentAndTheNextConfirmIsANewOrder() async throws {
        let world = try World()
        world.pin = .cancelled
        let purchase = world.makePurchase()
        let result = await world.buy(purchase)
        try await assertNotPaid(world, result, .cancelled, last: .pinCancelled)

        world.pin = .entered
        world.passOrderWait()
        world.orders.answers = [.success(try World.order(id: "order-2"))]
        let second = await world.buy(purchase)
        XCTAssertEqual(second, .paid(txId: Data(repeating: 2, count: 32)))
        XCTAssertEqual(world.orders.sent.map(\.request.attemptKey), ["key-1", "key-2"])
        XCTAssertEqual(world.broadcasts.count, 1, "the first order is never paid")
        let first = try await saved(world)
        XCTAssertNil(first?.txId)
    }

    func testADeclinedPriceThenAnotherAmountIsANewOrder() async throws {
        let world = try World()
        world.priceAnswer = .declined
        let purchase = world.makePurchase()
        let declined = await world.buy(purchase)
        XCTAssertEqual(declined, .cancelled)
        world.priceAnswer = .goOn
        world.passOrderWait()
        world.orders.answers = [.success(try World.order(id: "order-2"))]
        await world.buy(purchase, world.card("50"))
        XCTAssertEqual(world.orders.sent.map(\.request.attemptKey), ["key-1", "key-2"])
        let second = try await world.store.order(id: "order-2")
        XCTAssertNotNil(second?.paidAt)
        XCTAssertEqual(world.broadcasts.count, 1)
    }

    func testAFailedPINIsAFailedPurchase() async throws {
        let world = try World()
        world.pin = .failed
        let result = await world.buy(world.makePurchase())
        try await assertNotPaid(world, result, .failed, last: .paymentNotSent)
    }

    func testAnOrderThatExpiredWhileThePINWasOpenIsNotPaid() async throws {
        let world = try World()
        world.whilePINIsOpen = { world.time.addTimeInterval(1_800) }
        let result = await world.buy(world.makePurchase())
        try await assertNotPaid(world, result, .quoteExpired, last: .quoteExpired)
    }

    /// Writing the txid takes time too: the expiry is the last thing read before the payment is handed over.
    func testAnOrderThatExpiresWhileItsTxidIsWrittenIsNotPaid() async throws {
        let world = try World()
        let inTime = world.time
        world.whenClockIsRead = {
            let query = "SELECT count(*) FROM cardsrelay_orders WHERE txId IS NOT NULL"
            let written = (try? world.db.scalar(query)) as? Int64
            world.time = written == 1 ? inTime.addingTimeInterval(1_800) : inTime
        }
        let result = await world.buy(world.makePurchase())
        try await assertNotPaid(world, result, .quoteExpired, last: .quoteExpired)
    }

    func testAWalletOrNetworkSwitchDuringThePINIsNotPaid() async throws {
        for context in [CardsRelayCallContext(walletId: World.otherWallet, network: .testnet),
                        CardsRelayCallContext(walletId: World.wallet, network: .mainnet),
                        CardsRelayCallContext(walletId: nil, network: .testnet)] {
            let world = try World()
            world.whilePINIsOpen = { world.context = context }
            let result = await world.buy(world.makePurchase())
            try await assertNotPaid(world, result, .failed, last: .walletChanged)
        }
    }

    /// The clock is read between the first comparison of the wallets and the write of the txid.
    func testASwitchWhileTheTxidIsWrittenIsNotPaid() async throws {
        let world = try World()
        var pinIsOver = false
        world.whilePINIsOpen = { pinIsOver = true }
        world.whenClockIsRead = {
            if pinIsOver { world.context = CardsRelayCallContext(walletId: World.otherWallet, network: .testnet) }
        }
        let result = await world.buy(world.makePurchase())
        try await assertNotPaid(world, result, .failed, last: .walletChanged)
    }

    /// The switch wins over how the PIN ended: the wallet user learns that the purchase is over.
    func testASwitchWithACancelledPINIsToldAsAFailedPurchase() async throws {
        let world = try World()
        world.pin = .cancelled
        let other = CardsRelayCallContext(walletId: World.otherWallet, network: .testnet)
        world.whilePINIsOpen = { world.context = other }
        let result = await world.buy(world.makePurchase())
        try await assertNotPaid(world, result, .failed, last: .walletChanged)
    }

    func testASwitchWhileTheOrderIsSavedAsksForNoPIN() async throws {
        let world = try World()
        let other = CardsRelayCallContext(walletId: World.otherWallet, network: .testnet)
        world.whenLogged = { step in
            if case .saved = step { world.context = other }
        }
        let result = await world.buy(world.makePurchase())
        try await assertNotPaid(world, result, .failed, last: .walletChanged)
        XCTAssertEqual(world.debitsAsked, [])
    }

    func testAPurchaseRowThatWasNotWrittenIsLoggedAndStillPaid() async throws {
        let world = try World()
        let result = await world.buy(world.makePurchase(record: { _ in false }))
        XCTAssertEqual(result, .paid(txId: firstTxId))
        XCTAssertTrue(world.steps.contains(.storageFailed(order: "order-1", .record, .purchase)))
    }

    func testARejectedPaymentLeavesNoTxId() async throws {
        let world = try World()
        world.broadcast = .rejected
        let purchase = world.makePurchase()
        let result = await world.buy(purchase)
        try await assertNotPaid(world, result, .failed, broadcasts: 1, last: .paymentNotSent)
        world.passOrderWait()
        world.orders.answers = [.success(try World.order(id: "order-2"))]
        await world.buy(purchase)
        XCTAssertEqual(world.orders.sent.map(\.request.attemptKey), ["key-1", "key-2"])
    }

    /// Develop's single send slot or a stopping wallet refuses the send after the txid was written: nothing was handed
    /// over, so the txid is taken back (AC-12) and the next Confirm is a new order. The order stays saved, unpaid.
    func testARefusedSlotOrAStoppingWalletAfterTheTxIdLeavesNoTxId() async throws {
        for refusal in [World.Broadcast.slotTaken, .walletStopping] {
            let world = try World()
            world.broadcast = refusal
            let purchase = world.makePurchase()
            let result = await world.buy(purchase)
            try await assertNotPaid(world, result, .failed, broadcasts: 0, last: .paymentNotSent)
            world.passOrderWait()
            world.orders.answers = [.success(try World.order(id: "order-2"))]
            await world.buy(purchase)
            XCTAssertEqual(world.orders.sent.map(\.request.attemptKey), ["key-1", "key-2"])
        }
    }

    // MARK: - The session

    func testASessionThatEndedAfterTheQuoteSavesAndPaysNothing() async throws {
        for signIn in [Int?.none, 2] { // signed out, or signed in again since the order
            let world = try World()
            world.whilePriceIsAsked = { world.orders.signIn = signIn }
            let result = await world.buy(world.makePurchase())
            XCTAssertEqual(result, .sessionEnded)
            XCTAssertEqual(world.debitsAsked, [])
            let order = try await saved(world)
            XCTAssertNil(order)
            XCTAssertEqual(world.steps.last, .stopped(.sessionEnded, order: "order-1"))
        }
    }

    // MARK: - Storage errors

    func testAnOrderThatCannotBeSavedIsNotPaid() async throws {
        let world = try World()
        let broken = CardsRelayOrderStore(connection: try Connection(.inMemory), purchaseRowsDeleted: { _ in })
        let result = await world.buy(world.makePurchase(store: broken))
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(world.debitsAsked, [])
        XCTAssertEqual(world.broadcasts.count, 0)
        XCTAssertEqual(world.steps.last, .stopped(.notSaved, order: "order-1"))
    }

    func testAnOrderIdThatIsSavedAlreadyIsNotPaidAgain() async throws {
        let world = try World()
        let purchase = world.makePurchase()
        await world.buy(purchase)
        world.passOrderWait()
        let result = await world.buy(purchase) // CardsRelay answers the same order to another key
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(world.broadcasts.count, 1)
        let order = try await saved(world)
        XCTAssertEqual(order?.txId, firstTxId, "the paid order is unchanged")
    }

    func testATxIdThatCannotBeWrittenStopsThePayment() async throws {
        let world = try World()
        world.whilePINIsOpen = { try? world.db.run("DROP TABLE cardsrelay_orders") }
        let result = await world.buy(world.makePurchase())
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(world.broadcasts.count, 0)
        XCTAssertEqual(world.steps.last, .stopped(.txIdNotWritten, order: "order-1"))
    }

    /// A trigger stands for a disk that fails from one write on.
    private func failWrites(_ column: String, _ condition: String, in world: World) throws {
        try world.db.run("""
        CREATE TRIGGER fail_\(column) BEFORE UPDATE OF \(column) ON cardsrelay_orders WHEN \(condition)
        BEGIN SELECT RAISE(ABORT, 'disk'); END
        """)
    }

    func testAFailedMarkAfterTheBroadcastIsStillPaid() async throws {
        let world = try World()
        try failWrites("paidAt", "NEW.paidAt IS NOT NULL", in: world)
        let result = await world.buy(world.makePurchase())
        XCTAssertEqual(result, .paid(txId: firstTxId))
        XCTAssertEqual(world.records.count, 1)
        XCTAssertTrue(world.steps.contains(.storageFailed(order: "order-1", .markPaid, .purchase)))
    }

    func testAFailedClearIsLoggedAndTheTxIdStays() async throws {
        let world = try World()
        try failWrites("txId", "NEW.txId IS NULL", in: world)
        world.broadcast = .rejected
        let result = await world.buy(world.makePurchase())
        XCTAssertEqual(result, .failed)
        XCTAssertTrue(world.steps.contains(.storageFailed(order: "order-1", .clearTxId, .purchase)))
        XCTAssertEqual(world.records, [])
    }
}
