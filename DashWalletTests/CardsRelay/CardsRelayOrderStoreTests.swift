//
//  CardsRelayOrderStoreTests.swift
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

/// The saved orders of CardsRelay purchases on a real SQLite database: every write reports its error, and an order
/// moves only from saved, to having a txid, to paid.
final class CardsRelayOrderStoreTests: XCTestCase {
    private let wallet = Data(repeating: 0xA1, count: 32)
    private let otherWallet = Data(repeating: 0xB2, count: 32)
    private let txId = Data(repeating: 0x11, count: 32)
    private let otherTxId = Data(repeating: 0x22, count: 32)
    private let now = Date(timeIntervalSince1970: 1_800_000_500)

    private final class Deleted: @unchecked Sendable {
        var txIds: [Data] = []
    }

    private var db: Connection!
    private var store: CardsRelayOrderStore!
    private var deleted = Deleted()

    override func setUp() async throws {
        try await super.setUp()
        db = try CardsRelayTestDatabase.migrated()
        deleted = Deleted()
        store = makeStore(db)
    }

    private func makeStore(_ db: Connection, now: Date? = nil) -> CardsRelayOrderStore {
        let deleted = deleted
        let time = now ?? self.now
        return CardsRelayOrderStore(connection: db, now: { time },
                                    purchaseRowsDeleted: { deleted.txIds.append(contentsOf: $0) })
    }

    private func assertThrows(_ message: String = "", file: StaticString = #filePath, line: UInt = #line,
                              _ block: () async throws -> Void) async {
        do {
            try await block()
            XCTFail("no error \(message)", file: file, line: line)
        } catch {}
    }

    private func unlinked() async throws -> [CardsRelayOrderStore.Unlinked] {
        try await store.unlinkedOrders(walletId: wallet, network: .testnet)
    }

    private func addPurchaseRow(_ txId: Data) throws {
        try db.run(GiftCard.table.insert(GiftCard.txId <- txId, GiftCard.merchantName <- "Mock Number",
                                         GiftCard.price <- "25"))
        try db.run(TransactionMetadata.table.insert(TransactionMetadata.txHashColumn <- txId,
                                                    TransactionMetadata.txCategoryColumn <- 1))
    }

    private func rows(_ table: Table) throws -> Int { try db.scalar(table.count) }

    // MARK: - Saving

    func testEveryColumnIsReadBack() async throws {
        let order = CardsRelaySavedOrder.fixture()
        try await store.save(order)
        let read = try await store.order(id: order.id)
        XCTAssertEqual(read, order)
    }

    func testAMerchantWithNoLinkIsSaved() async throws {
        let order = CardsRelaySavedOrder.fixture(merchantUrl: nil)
        try await store.save(order)
        let read = try await store.order(id: order.id)
        XCTAssertEqual(read, order)
    }

    func testASecondSaveOfTheSameOrderThrowsAndKeepsTheFirstRow() async throws {
        try await store.save(.fixture())
        try await store.writeTxId(txId, order: "order-1")
        await assertThrows { try await self.store.save(.fixture(walletId: self.otherWallet)) }
        let read = try await store.order(id: "order-1")
        XCTAssertEqual(read, .fixture(txId: txId))
    }

    // MARK: - The transaction id

    func testTheTxIdIsWrittenOnceAndClearedByItsOwnPayment() async throws {
        try await store.save(.fixture())
        try await store.writeTxId(txId, order: "order-1")
        let written = try await store.order(id: "order-1")
        XCTAssertEqual(written?.txId, txId)

        await assertThrows("a second txid") { try await self.store.writeTxId(self.otherTxId, order: "order-1") }
        await assertThrows("another payment") { try await self.store.clearTxId(self.otherTxId, order: "order-1") }
        let kept = try await store.order(id: "order-1")
        XCTAssertEqual(kept?.txId, txId)

        try await store.clearTxId(txId, order: "order-1")
        let cleared = try await store.order(id: "order-1")
        XCTAssertEqual(cleared, .fixture())
    }

    func testAPaidOrderKeepsItsTxId() async throws {
        try await store.save(.fixture(txId: txId))
        try await store.markPaid(order: "order-1")
        await assertThrows("write") { try await self.store.writeTxId(self.otherTxId, order: "order-1") }
        await assertThrows("clear") { try await self.store.clearTxId(self.txId, order: "order-1") }
        let read = try await store.order(id: "order-1")
        XCTAssertEqual(read, .fixture(txId: txId, paidAt: now))
    }

    // MARK: - Paid

    func testMarkingPaidTwiceKeepsTheFirstTime() async throws {
        try await store.save(.fixture(txId: txId))
        try await store.markPaid(order: "order-1")
        try await makeStore(db, now: now.addingTimeInterval(60)).markPaid(order: "order-1")
        let read = try await store.order(id: "order-1")
        XCTAssertEqual(read?.paidAt, now)
    }

    func testAnOrderWithNoTxIdIsNeverMarkedPaid() async throws {
        try await store.save(.fixture())
        await assertThrows { try await self.store.markPaid(order: "order-1") }
        let read = try await store.order(id: "order-1")
        XCTAssertNil(read?.paidAt)
    }

    func testAChangeOfAnUnknownOrderThrows() async {
        await assertThrows("write") { try await self.store.writeTxId(self.txId, order: "nobody") }
        await assertThrows("clear") { try await self.store.clearTxId(self.txId, order: "nobody") }
        await assertThrows("paid") { try await self.store.markPaid(order: "nobody") }
    }

    // MARK: - Removing

    func testOnlyAnOrderWithNoTxidIsRemoved() async throws {
        try await store.save(.fixture(id: "saved"))
        try await store.save(.fixture(id: "handed-over", txId: otherTxId))
        try await store.save(.fixture(id: "paid", txId: txId))
        try await store.markPaid(order: "paid")
        var removed: [Bool] = []
        for id in ["saved", "handed-over", "paid", "nobody"] {
            removed.append(try await store.removeUnpaid(order: id))
        }
        XCTAssertEqual(removed, [true, false, false, false])
        for id in ["handed-over", "paid"] {
            let kept = try await store.order(id: id)
            XCTAssertNotNil(kept, id)
        }
        XCTAssertEqual(try rows(CardsRelayOrderSchema.table), 2)
    }

    // MARK: - Reads of the reconciler

    private func addMetadata(_ txId: Data, service: String?, icon: Data?) throws {
        try db.run(TransactionMetadata.table.filter(TransactionMetadata.txHashColumn == txId).update(
            TransactionMetadata.service <- service, TransactionMetadata.customIconId <- icon))
    }

    func testUnlinkedOrdersAreThoseNotPaidOrWhosePurchaseLacksSomething() async throws {
        try await store.save(.fixture(id: "saved"))
        try await store.save(.fixture(id: "handed-over", txId: Data([1])))
        try await store.save(.fixture(id: "paid-no-row", txId: Data([2]), paidAt: now))
        try await store.save(.fixture(id: "row-not-paid", txId: Data([3])))
        try addPurchaseRow(Data([3]))
        try await store.save(.fixture(id: "linked", txId: Data([4]), paidAt: now))
        try addPurchaseRow(Data([4]))
        try addMetadata(Data([4]), service: "cardsrelay", icon: Data([1]))
        for (id, txId) in [("no-metadata", Data([5])), ("no-service", Data([6])), ("no-icon", Data([7]))] {
            try await store.save(.fixture(id: id, txId: txId, paidAt: now))
            try addPurchaseRow(txId)
        }
        try addMetadata(Data([6]), service: nil, icon: Data([1]))
        try addMetadata(Data([7]), service: "cardsrelay", icon: nil)
        let found = try await unlinked()
        let incomplete: Set = ["no-metadata", "no-service", "no-icon"]
        XCTAssertEqual(Set(found.map(\.order.id)),
                       incomplete.union(["saved", "handed-over", "paid-no-row", "row-not-paid"]))
        XCTAssertEqual(Set(found.filter(\.hasPurchaseRow).map(\.order.id)), incomplete.union(["row-not-paid"]))
        XCTAssertFalse(found.contains(where: \.hasMetadataAndIcon))
    }

    /// What another wallet on the device keeps about the payment does not describe this wallet's purchase.
    func testOnlyARowTheWalletReadsDescribesItsPurchase() async throws {
        try await store.save(.fixture(txId: txId, paidAt: now))
        try addPurchaseRow(txId)
        try addMetadata(txId, service: "cardsrelay", icon: Data([1]))
        let table = TransactionMetadata.table
        for (reader, isDescribed) in [(otherWallet, false), (Data(), true), (wallet, true)] {
            try db.run(table.update(TransactionMetadata.walletIdColumn <- reader))
            let found = try await unlinked()
            XCTAssertEqual(found.isEmpty, isDescribed, reader.hexEncodedString())
        }
    }

    func testEachWalletAndNetworkSeesItsOwnOrders() async throws {
        try await store.save(.fixture(id: "mine"))
        try await store.save(.fixture(id: "other-wallet", walletId: otherWallet))
        try await store.save(.fixture(id: "other-network", network: .mainnet))
        let found = try await unlinked()
        XCTAssertEqual(found.map(\.order.id), ["mine"])
        let wallets = try await store.walletsWithOrders()
        XCTAssertEqual(wallets, [wallet, otherWallet])
    }

    // MARK: - Deleting a wallet's orders

    func testAWalletsOrdersGoWithTheirPurchaseRowsAndTheOthersStay() async throws {
        try await store.save(.fixture(id: "unpaid"))
        try await store.save(.fixture(id: "paid", network: .mainnet, txId: txId, paidAt: now))
        try addPurchaseRow(txId)
        try db.run(TransactionMetadata.table.insert(TransactionMetadata.txHashColumn <- txId,
                                                    TransactionMetadata.walletIdColumn <- wallet,
                                                    TransactionMetadata.txCategoryColumn <- 1))
        try await store.save(.fixture(id: "other", walletId: otherWallet, txId: otherTxId, paidAt: now))
        try addPurchaseRow(otherTxId)
        try addPurchaseRow(Data([9])) // a purchase of CTX or PiggyCards

        try await store.deleteOrders(ofWallet: wallet)

        let wallets = try await store.walletsWithOrders()
        XCTAssertEqual(wallets, [otherWallet])
        XCTAssertEqual(try rows(GiftCard.table), 2)
        XCTAssertEqual(try rows(GiftCard.table.filter(GiftCard.txId == txId)), 0)
        XCTAssertEqual(try rows(TransactionMetadata.table), 2)
        XCTAssertEqual(deleted.txIds, [txId], "the DAOs are told which rows are gone")
    }

    func testAFailedDeletionKeepsTheOrderAndTellsNobody() async throws {
        try await store.save(.fixture(txId: txId, paidAt: now))
        try addPurchaseRow(txId)
        try db.run("DROP TABLE tx_userinfo")
        await assertThrows { try await self.store.deleteOrders(ofWallet: self.wallet) }
        let wallets = try await store.walletsWithOrders()
        XCTAssertEqual(wallets, [wallet])
        XCTAssertEqual(try rows(GiftCard.table), 1, "the whole deletion is undone")
        XCTAssertEqual(deleted.txIds, [])
    }

    // MARK: - A database with no table

    func testEveryCallThrowsWithNoTable() async throws {
        let broken = makeStore(try Connection(.inMemory))
        await assertThrows("save") { try await broken.save(.fixture()) }
        await assertThrows("write") { try await broken.writeTxId(self.txId, order: "order-1") }
        await assertThrows("clear") { try await broken.clearTxId(self.txId, order: "order-1") }
        await assertThrows("paid") { try await broken.markPaid(order: "order-1") }
        await assertThrows("remove") { _ = try await broken.removeUnpaid(order: "order-1") }
        await assertThrows("delete") { try await broken.deleteOrders(ofWallet: self.wallet) }
        await assertThrows("unlinked") { _ = try await broken.unlinkedOrders(walletId: self.wallet, network: .testnet) }
        await assertThrows("wallets") { _ = try await broken.walletsWithOrders() }
    }

    // MARK: - Privacy

    func testNoDescriptionShowsAnAddress() {
        let order = CardsRelaySavedOrder.fixture()
        var dumped = ""
        dump(order, to: &dumped)
        for text in ["\(order)", String(reflecting: order), dumped] {
            XCTAssertTrue(text.contains("order-1"), text)
            XCTAssertFalse(text.contains(CardsRelaySavedOrder.fixturePaymentAddress), text)
            XCTAssertFalse(text.contains(CardsRelaySavedOrder.fixtureRefundAddress), text)
        }
    }
}
