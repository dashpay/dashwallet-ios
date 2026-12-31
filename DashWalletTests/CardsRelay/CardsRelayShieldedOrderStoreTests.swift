//
//  CardsRelayShieldedOrderStoreTests.swift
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

/// Shielded orders beside Core ones in one store: each is saved and read whole, and no Core operation touches a
/// shielded order, also on the tables of the previous version.
final class CardsRelayShieldedOrderStoreTests: XCTestCase {
    private let wallet = Data(repeating: 0xA1, count: 32)
    private let otherWallet = Data(repeating: 0xB2, count: 32)
    private let txId = Data(repeating: 0x11, count: 32)
    private let now = Date(timeIntervalSince1970: 1_800_000_500)

    private func makeStore(_ db: Connection) -> CardsRelayOrderStore {
        let now = now
        return CardsRelayOrderStore(connection: db, now: { now }, purchaseRowsDeleted: { _ in })
    }

    private func newTables() throws -> Connection { try CardsRelayTestDatabase.migrated() }

    /// The tables as they stand when the migration for shielded orders failed.
    private func oldTables() throws -> Connection {
        try CardsRelayTestDatabase.migrated(below: AddShieldedCardsRelayOrders().version)
    }

    private func assertThrows(_ message: String = "", file: StaticString = #filePath, line: UInt = #line,
                              _ block: () async throws -> Void) async {
        do {
            try await block()
            XCTFail("no error \(message)", file: file, line: line)
        } catch {}
    }

    private func changes(_ block: () async throws -> Void) async rethrows -> Int {
        let posted = Posted()
        let token = NotificationCenter.default.addObserver(forName: CardsRelayOrderStore.readsDidChange, object: nil,
                                                           queue: nil) { _ in posted.count += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        try await block()
        return posted.count
    }

    private final class Posted: @unchecked Sendable { var count = 0 }

    // MARK: - Saving and reading

    /// The app can be closed right after a start; what is sent is decided from what was written by then.
    func testAStartedOrderIsReadBackAfterTheAppWasClosed() async throws {
        let file = URL.temporaryDirectory.appending(path: "cardsrelay-started-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        let notes = CardsRelayShieldedPayment.fixtureNullifiers
        let before = makeStore(try CardsRelayTestDatabase.migrated(.uri(file.path)))
        try await before.save(.shieldedFixture())
        try await before.start(order: "shielded-1", nullifiers: Array(notes))
        let after = makeStore(try CardsRelayTestDatabase.migrated(.uri(file.path)))
        let payment = try await after.order(id: "shielded-1")?.shielded
        XCTAssertEqual(payment?.startedAtMs, UInt64(now.timeIntervalSince1970 * 1000))
        XCTAssertEqual(payment?.nullifiers, notes)
        XCTAssertEqual(payment?.state, .possiblyPaid)
    }

    func testEveryColumnOfAShieldedOrderIsReadBack() async throws {
        let store = makeStore(try newTables())
        let orders: [CardsRelaySavedOrder] = [
            .shieldedFixture(id: "never-started"),
            .shieldedFixture(id: "started", .fixture(startedAtMs: 1_800_000_000_123, state: .possiblyPaid,
                                                     source: .start)),
            .shieldedFixture(id: "paid", .fixture(startedAtMs: 1_800_000_000_123, sendResult: .sent, state: .paid,
                                                  source: .send), paidAt: now),
            .shieldedFixture(id: "reported-only", .fixture(startedAtMs: 1_800_000_000_123, nullifiers: [],
                                                           sendResult: .unclear, state: .possiblyPaid, source: .send)),
        ]
        for order in orders { try await store.save(order) }
        for order in orders {
            let read = try await store.order(id: order.id)
            XCTAssertEqual(read, order, order.id)
            XCTAssertNil(read?.txId)
        }
    }

    func testACoreOrderReadsAsOne() async throws {
        for db in [try newTables(), try oldTables()] {
            let store = makeStore(db)
            try await store.save(.fixture())
            let read = try await store.order(id: "order-1")
            XCTAssertEqual(read, .fixture())
            XCTAssertNil(read?.shielded)
        }
    }

    func testASecondSaveUnderOneIdKeepsTheFirstOrder() async throws {
        let store = makeStore(try newTables())
        try await store.save(.shieldedFixture())
        await assertThrows { try await store.save(.shieldedFixture(walletId: self.otherWallet)) }
        let read = try await store.order(id: "shielded-1")
        XCTAssertEqual(read, .shieldedFixture())
    }

    func testOnlyAShieldedSaveIsAnnounced() async throws {
        let store = makeStore(try newTables())
        let shielded = try await changes { try await store.save(.shieldedFixture()) }
        let core = try await changes { try await store.save(.fixture()) }
        XCTAssertEqual([shielded, core], [1, 0])
    }

    func testAShieldedOrderCannotBeSavedInTheOldTables() async throws {
        let store = makeStore(try oldTables())
        let posted = await changes {
            await assertThrows { try await store.save(.shieldedFixture()) }
        }
        XCTAssertEqual(posted, 0)
        let read = try await store.order(id: "shielded-1")
        XCTAssertNil(read)
    }

    func testAnUnknownTextMakesTheOrderUnreadable() async throws {
        for column in ["paymentNetwork", "sendResult", "paymentState", "paymentStateSource"] {
            let db = try newTables()
            let store = makeStore(db)
            try await store.save(.shieldedFixture(.fixture(startedAtMs: 1, state: .possiblyPaid, source: .start)))
            try db.run("UPDATE cardsrelay_orders SET \(column) = 'later'")
            await assertThrows(column) { _ = try await store.order(id: "shielded-1") }
        }
    }

    func testNotesThatAreNotWholeMakeTheOrderUnreadable() async throws {
        let db = try newTables()
        let store = makeStore(db)
        try await store.save(.shieldedFixture(.fixture(startedAtMs: 1, state: .possiblyPaid, source: .start)))
        try db.run("UPDATE cardsrelay_orders SET paymentNullifiers = x'0102'")
        await assertThrows { _ = try await store.order(id: "shielded-1") }
    }

    // MARK: - The shielded orders of a wallet

    func testOnlyTheShieldedOrdersOfTheWalletAndNetworkAreRead() async throws {
        let store = makeStore(try newTables())
        try await store.save(.fixture(id: "core"))
        try await store.save(.shieldedFixture(id: "mine"))
        try await store.save(.shieldedFixture(id: "other-wallet", walletId: otherWallet))
        try await store.save(.shieldedFixture(id: "other-network", network: .mainnet))
        let read = try await store.shieldedOrders(walletId: wallet, network: .testnet)
        XCTAssertEqual(read, [.shieldedFixture(id: "mine")])
    }

    func testAnUnreadableShieldedOrderHidesNoOther() async throws {
        let db = try newTables()
        let store = makeStore(db)
        try await store.save(.fixture(id: "core"))
        try await store.save(.shieldedFixture(id: "good"))
        try await store.save(.shieldedFixture(id: "bad"))
        try await store.save(.shieldedFixture(id: "worse"))
        try db.run("UPDATE cardsrelay_orders SET sendResult = 'later' WHERE id = 'bad'")
        try db.run("UPDATE cardsrelay_orders SET paymentNetwork = 'later' WHERE id = 'worse'")
        let core = try await store.unlinkedOrders(walletId: wallet, network: .testnet)
        let shielded = try await store.shieldedOrders(walletId: wallet, network: .testnet)
        XCTAssertEqual(core.map(\.order.id), ["core"])
        XCTAssertEqual(shielded.map(\.id), ["good"])
    }

    func testTheOldTablesHoldNoShieldedOrder() async throws {
        let store = makeStore(try oldTables())
        try await store.save(.fixture())
        let read = try await store.shieldedOrders(walletId: wallet, network: .testnet)
        XCTAssertEqual(read, [])
    }

    // MARK: - Core operations

    func testCoreOrdersArePaidLinkedAndRemovedOnBothFormsOfTheTables() async throws {
        for db in [try newTables(), try oldTables()] {
            let store = makeStore(db)
            try await store.save(.fixture(id: "paid"))
            try await store.save(.fixture(id: "not-sent"))
            try await store.writeTxId(txId, order: "paid")
            try await store.markPaid(order: "paid")
            try await store.writeTxId(Data([2]), order: "not-sent")
            try await store.clearTxId(Data([2]), order: "not-sent")
            let paid = try await store.order(payment: txId)
            XCTAssertEqual(paid, .fixture(id: "paid", txId: txId, paidAt: now))
            let unlinked = try await store.unlinkedOrders(walletId: wallet, network: .testnet)
            XCTAssertEqual(Set(unlinked.map(\.order.id)), ["paid", "not-sent"])
            let isRemoved = try await store.removeUnpaid(order: "not-sent")
            XCTAssertTrue(isRemoved)
            try await store.deleteOrders(ofWallet: wallet)
            let wallets = try await store.walletsWithOrders()
            XCTAssertEqual(wallets, [])
        }
    }

    func testNoCoreOperationTouchesAShieldedOrder() async throws {
        let store = makeStore(try newTables())
        let order = CardsRelaySavedOrder.shieldedFixture(.fixture(startedAtMs: 1, state: .possiblyPaid, source: .start))
        try await store.save(order)
        await assertThrows("write") { try await store.writeTxId(self.txId, order: order.id) }
        await assertThrows("clear") { try await store.clearTxId(self.txId, order: order.id) }
        await assertThrows("paid") { try await store.markPaid(order: order.id) }
        let unlinked = try await store.unlinkedOrders(walletId: wallet, network: .testnet)
        XCTAssertEqual(unlinked, [])
        let read = try await store.order(id: order.id)
        XCTAssertEqual(read, order)
    }

    // MARK: - Removing

    func testOnlyAShieldedOrderNeverStartedIsRemoved() async throws {
        let store = makeStore(try newTables())
        try await store.save(.shieldedFixture(id: "never-started"))
        var started: [String] = []
        for state in [CardsRelayPaymentState.possiblyPaid, .notSent, .paid] {
            for result in [nil, CardsRelaySendResult.sent, .notSent, .unclear] {
                let id = "\(state)-\(result?.rawValue ?? "none")"
                started.append(id)
                try await store.save(.shieldedFixture(
                    id: id, .fixture(startedAtMs: 1, sendResult: result, state: state, source: .send),
                    paidAt: state == .paid ? now : nil))
            }
        }
        let isRemoved = try await store.removeUnpaid(order: "never-started")
        let gone = try await store.order(id: "never-started")
        XCTAssertTrue(isRemoved)
        XCTAssertNil(gone)
        for id in started {
            let isRemoved = try await store.removeUnpaid(order: id)
            let kept = try await store.order(id: id)
            XCTAssertFalse(isRemoved, id)
            XCTAssertNotNil(kept, id)
        }
    }

    func testAnUnreadableOrderIsNotRemoved() async throws {
        let db = try newTables()
        let store = makeStore(db)
        try await store.save(.shieldedFixture())
        try db.run("UPDATE cardsrelay_orders SET paymentNetwork = 'later'")
        await assertThrows { _ = try await store.removeUnpaid(order: "shielded-1") }
        XCTAssertEqual(try db.scalar(CardsRelayOrderSchema.table.count), 1)
    }

    func testARemovedShieldedOrderIsAnnounced() async throws {
        let store = makeStore(try newTables())
        try await store.save(.shieldedFixture())
        try await store.save(.fixture())
        let shielded = try await changes { _ = try await store.removeUnpaid(order: "shielded-1") }
        let core = try await changes { _ = try await store.removeUnpaid(order: "order-1") }
        XCTAssertEqual([shielded, core], [1, 0])
    }

    func testAWipeTakesTheWalletsShieldedOrdersAndIsAnnounced() async throws {
        let store = makeStore(try newTables())
        try await store.save(.shieldedFixture(id: "mine"))
        try await store.save(.shieldedFixture(id: "other", walletId: otherWallet))
        let posted = try await changes { try await store.deleteOrders(ofWallet: wallet) }
        XCTAssertEqual(posted, 1)
        let mine = try await store.order(id: "mine")
        let other = try await store.order(id: "other")
        XCTAssertNil(mine)
        XCTAssertNotNil(other)
    }

    // MARK: - Privacy

    func testNoDescriptionShowsAnAddressAnAmountOrANote() {
        let order = CardsRelaySavedOrder.shieldedFixture(.fixture(startedAtMs: 1, state: .paid, source: .row))
        var dumped = ""
        dump(order, to: &dumped)
        dump(order.shielded, to: &dumped)
        for text in ["\(order)", String(reflecting: order), String(describing: order.shielded), dumped] {
            for secret in [CardsRelaySavedOrder.fixtureShieldedAddress, CardsRelaySavedOrder.fixtureRefundAddress,
                           "50000000", "nullifiers"] {
                XCTAssertFalse(text.contains(secret), text)
            }
        }
    }
}
