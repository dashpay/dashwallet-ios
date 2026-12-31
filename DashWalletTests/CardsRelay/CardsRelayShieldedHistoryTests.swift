//
//  CardsRelayShieldedHistoryTests.swift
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

import Combine
@testable import dashpay
import os
import SQLite
import SwiftDashSDK
import SwiftData
import XCTest

/// The history row of a gift card paid from the shielded balance, read from the wallet's store as the home screen does.
@MainActor
final class CardsRelayShieldedHistoryTests: XCTestCase {
    private typealias Item = ShieldedActivityItem

    private let wallet = Data(repeating: 0xA1, count: 32)
    private let recipient = Data(repeating: 9, count: 43)
    private let sent = "Sent"

    private final class World: @unchecked Sendable {
        var context = CardsRelayCallContext(walletId: Data(repeating: 0xA1, count: 32), network: .testnet)
        var reads = 0
    }

    private var world = World()
    private var db: Connection!
    private var store: CardsRelayOrderStore!
    private var payments: CardsRelayShieldedPayments!
    private var container: ModelContainer!

    override func setUp() async throws {
        try await super.setUp()
        db = try CardsRelayTestDatabase.migrated()
        let world = World()
        self.world = world
        store = CardsRelayOrderStore(connection: db, log: { _ in }, purchaseRowsDeleted: { _ in })
        payments = CardsRelayShieldedPayments(context: { world.context }, store: store, rows: { _ in [] },
                                              log: { _ in })
        container = try DashModelContainer.inMemoryWithoutCloudKit()
    }

    // MARK: - Helpers

    private func address() throws -> String {
        try XCTUnwrap(Bech32m.shieldedDisplayAddress(raw43: recipient, mainnet: false))
    }

    private func note(_ byte: Int) -> Data { Data(repeating: UInt8(byte), count: 32) }

    private func save(_ id: String, note: Data, state: CardsRelayPaymentState = .possiblyPaid) async throws {
        try await store.save(.shieldedFixture(
            id: id, .fixture(startedAtMs: 1000, nullifiers: [note], state: state, source: .start),
            address: address()))
    }

    private func insert(entry: Int, note: Data, status: Item.Status = .confirmed, memo: Data = Data(),
                        at createdAtMs: UInt64 = 2000) {
        var id = Data(repeating: 0, count: 30)
        id.append(contentsOf: [UInt8(entry >> 8), UInt8(entry & 0xFF)])
        container.mainContext.insert(PersistentShieldedActivity(
            walletId: wallet, accountIndex: 0, entryId: id, kindTag: Item.Kind.sent.rawValue,
            direction: Item.Direction.outgoing.rawValue, status: status.rawValue, amount: 50_000_000_000, fee: 0,
            hasFee: false, blockHeight: 0, hasBlockHeight: false, createdAtMs: createdAtMs, identityId: Data(),
            counterparty: recipient, memo: memo, noteCmxs: Data(), spentNullifiers: note))
    }

    private func history() throws -> [Item] {
        try container.mainContext.save()
        return SwiftDashSDKWalletSource.fetchShieldedActivity(
            container: container, walletId: wallet, purchase: { [payments] in payments?.purchase(paidBy: $0) })
    }

    // MARK: - The row

    func testAPurchaseRowNamesTheGiftCardInEveryStatus() async throws {
        try await save("order-1", note: note(1))
        await payments.refresh()
        for (status, text) in [(.confirmed, nil), (.pending, "Pending"), (.failed, "Failed"),
                               (.unknown, "Unknown")] as [(Item.Status, String?)] {
            container = try DashModelContainer.inMemoryWithoutCloudKit()
            insert(entry: 1, note: note(1), status: status, memo: Data([1, 0, 0, 0]) + Data("hello".utf8))
            let item = try XCTUnwrap(history().first)
            XCTAssertEqual(item.title, "Gift card · Mock Number")
            XCTAssertEqual(item.detailsText, "Shielded", "neither the memo nor the address")
            XCTAssertEqual(item.trailingStatusText, text)
            XCTAssertEqual(item.giftCardPurchase, .shieldedOrder("order-1"))
            XCTAssertEqual(item.purchase?.merchantIconUrl, "https://mock.example/icon.png")
            XCTAssertEqual(item.signedDashAmount, -50_000_000)
            XCTAssertTrue(item.showsDirectionSign)
            XCTAssertEqual(HomeViewModel.categories(of: item), [.giftCard, .shieldedSent])
        }
    }

    func testAnotherPaymentToTheSameAddressReadsAndOpensAsBefore() async throws {
        try await save("order-1", note: note(1))
        await payments.refresh()
        insert(entry: 1, note: note(2))
        let item = try XCTUnwrap(history().first)
        XCTAssertEqual(item.title, sent)
        XCTAssertEqual(item.detailsText, Item.shortAddress(try XCTUnwrap(item.destinationAddress)))
        XCTAssertNil(item.giftCardPurchase)
        XCTAssertEqual(HomeViewModel.categories(of: item), [.shieldedSent])
    }

    func testTwoOrdersOnOneAddressKeepTheirOwnRows() async throws {
        try await save("order-1", note: note(1))
        try await save("order-2", note: note(2))
        await payments.refresh()
        insert(entry: 1, note: note(1))
        insert(entry: 2, note: note(2))
        XCTAssertEqual(Set(try history().map(\.giftCardPurchase)),
                       [.shieldedOrder("order-1"), .shieldedOrder("order-2")])
    }

    /// A payment that failed frees its notes, and the next one to the same address can spend them again.
    func testALaterPaymentWithTheNotesOfAFailedOneIsNoGiftCard() async throws {
        try await save("order-1", note: note(1))
        await payments.refresh()
        insert(entry: 1, note: note(1), status: .confirmed, at: 3000)
        insert(entry: 2, note: note(1), status: .failed, at: 2000)
        let items = try history()
        XCTAssertEqual(items.first { $0.status == .failed }?.giftCardPurchase, .shieldedOrder("order-1"))
        let later = try XCTUnwrap(items.first { $0.status == .confirmed })
        XCTAssertNil(later.giftCardPurchase)
        XCTAssertEqual(later.title, sent)
    }

    func testNoRowIsAPurchaseBeforeTheOrdersAreReadOrUnderAnotherWalletOrNetwork() async throws {
        try await save("order-1", note: note(1))
        insert(entry: 1, note: note(1))
        XCTAssertEqual(try history().map(\.title), [sent], "not read yet")
        await payments.refresh()
        let own = world.context
        for other in [CardsRelayCallContext(walletId: Data(repeating: 0xB2, count: 32), network: .testnet),
                      .init(walletId: wallet, network: .mainnet)] {
            world.context = other
            XCTAssertEqual(try history().map(\.title), [sent], "before the switch is noticed")
            await payments.refresh()
            XCTAssertEqual(try history().map(\.title), [sent])
        }
        world.context = own
        await payments.refresh()
        XCTAssertEqual(try history().map(\.title), ["Gift card · Mock Number"])
    }

    func testALongHistoryReadsTheSavedOrdersOnce() async throws {
        try await save("order-1", note: note(1), state: .paid)
        for entry in 0 ..< 1000 { insert(entry: entry, note: entry == 500 ? note(1) : note(2)) }
        let world = world
        db.trace { if $0.contains("cardsrelay_orders"), $0.hasPrefix("SELECT") { world.reads += 1 } }
        await payments.refresh()
        XCTAssertEqual(world.reads, 1)
        let items = try history()
        XCTAssertEqual(items.count, 1000)
        XCTAssertEqual(items.compactMap(\.giftCardPurchase), [.shieldedOrder("order-1")])
        XCTAssertEqual(world.reads, 1)
    }

    func testEachSentRowIsComparedWithTheSavedOrdersOnce() async throws {
        try await save("order-1", note: note(1))
        await payments.refresh()
        for entry in 1 ... 5 { insert(entry: entry, note: note(entry)) }
        try container.mainContext.save()
        var compared: [Set<Data>] = []
        let items = SwiftDashSDKWalletSource.fetchShieldedActivity(
            container: container, walletId: wallet, purchase: { [payments] row in
                compared.append(row.nullifiers)
                return payments?.purchase(paidBy: row)
            })
        XCTAssertEqual(items.compactMap(\.purchase?.orderId), ["order-1"])
        XCTAssertEqual(compared.count, 5)
        XCTAssertEqual(Set(compared).count, 5)
    }

    func testOnlyAMerchantWithAnIconHasOneInItsRow() {
        func icon(_ address: String?) -> URL? {
            Item(row: PersistentShieldedActivity(
                walletId: wallet, accountIndex: 0, entryId: note(1), kindTag: Item.Kind.sent.rawValue,
                direction: Item.Direction.outgoing.rawValue, status: 1, amount: 1000, fee: 0, hasFee: false,
                blockHeight: 0, hasBlockHeight: false, createdAtMs: 2000, identityId: Data(), counterparty: recipient,
                memo: Data(), noteCmxs: Data(), spentNullifiers: note(1)),
                purchase: .init(orderId: "order-1", merchantName: "Mock Number", merchantIconUrl: address))
                .merchantIconUrl
        }
        XCTAssertEqual(icon("https://mock.example/icon.png"), URL(string: "https://mock.example/icon.png"))
        XCTAssertNil(icon(""))
        XCTAssertNil(icon(nil))
    }

    func testATapOpensTheCardOfAPurchaseAndNothingElse() async throws {
        try await save("order-1", note: note(1))
        await payments.refresh()
        insert(entry: 1, note: note(1))
        insert(entry: 2, note: note(2))
        let model = HomeViewModel(transactionSource: Source(), shieldedPayments: payments)
        let items = try history()
        let purchase = try XCTUnwrap(items.first { $0.giftCardPurchase != nil })
        let other = try XCTUnwrap(items.first { $0.giftCardPurchase == nil })
        XCTAssertFalse(model.openGiftCard(of: other))
        XCTAssertNil(model.giftCardPurchase)
        XCTAssertTrue(model.openGiftCard(of: purchase))
        XCTAssertEqual(model.giftCardPurchase, .shieldedOrder("order-1"))
    }

    // MARK: - The reload

    private final class Source: TransactionSource {
        private let reads = OSAllocatedUnfairLock(initialState: 0)
        var count: Int { reads.withLock { $0 } }
        let isLiveWalletSource = false
        var allTransactions: [Transaction] {
            reads.withLock { $0 += 1 }
            return []
        }

        /// What every read after the first one asks for.
        func timelineDelta(updatedAfter stamp: Date, notBefore dayStart: UInt64) -> WalletTimelineDelta? {
            reads.withLock { $0 += 1 }
            return nil
        }
    }

    func testTheListIsReadAgainWhenAPurchaseIsKnown() async throws {
        let source = Source()
        let model = HomeViewModel(transactionSource: source, shieldedPayments: payments)
        // Its own first reads end before the purchase is saved.
        try await Task.sleep(for: .seconds(2))
        let before = source.count
        XCTAssertGreaterThan(before, 0)
        try await save("order-1", note: note(1))
        await payments.refresh()
        for _ in 0 ..< 200 where source.count == before { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertGreaterThan(source.count, before)
        withExtendedLifetime(model) {}
    }

    func testTheListIsToldOnlyWhenTheAnswersChange() async throws {
        var told = 0
        let listening = payments.purchasesDidChange.sink { told += 1 }
        try await save("order-1", note: note(1))
        await payments.refresh()
        XCTAssertEqual(told, 1)
        await payments.refresh()
        XCTAssertEqual(told, 1)
        try await save("order-2", note: note(2))
        await payments.refresh()
        XCTAssertEqual(told, 2)
        world.context = .init(walletId: wallet, network: .mainnet)
        await payments.refresh()
        XCTAssertEqual(told, 3)
        listening.cancel()
    }
}
