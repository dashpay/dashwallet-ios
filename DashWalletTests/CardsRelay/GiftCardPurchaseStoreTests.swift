//
//  GiftCardPurchaseStoreTests.swift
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
import SQLite
import XCTest

private final class RecordedIcons: GiftCardIconUpdating {
    private(set) var urls: [String] = []

    func updateIcon(txId: Data, walletId: Data?, iconUrl: String) { urls.append(iconUrl) }
}

/// The rows a purchase leaves in `gift_cards` and `tx_userinfo`, read back from SQLite.
@MainActor
final class GiftCardPurchaseStoreTests: XCTestCase {
    private let txId = Data(repeating: 0x5A, count: 32)
    private let wallet = Data(repeating: 0xA1, count: 32)
    private var db: Connection!
    private var icons: RecordedIcons!

    override func setUp() async throws {
        try await super.setUp()
        db = try CardsRelayTestDatabase.migrated()
        icons = RecordedIcons()
    }

    private func record(_ provider: GiftCardProvider, note: String?, merchantUrl: String? = "https://mock.example",
                        iconUrl: String = "https://mock.example/icon.png") async throws {
        let db: Connection = self.db
        let icons: RecordedIcons = self.icons
        let store = GiftCardPurchaseStore(txMetadata: { TransactionMetadataDAOImpl(connection: { db }) },
                                          icons: { icons }, giftCards: { GiftCardsDAOImpl(connection: { db }) })
        store.record(GiftCardPurchaseRecord(txidWire: txId, walletId: wallet, provider: provider, merchantName: "Mock Number",
                                            merchantUrl: merchantUrl, merchantIconUrl: iconUrl, price: 25, note: note))
        for _ in 0 ..< 200 where try db.scalar(GiftCard.table.count) == 0 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private func card() throws -> [String?] {
        let row = try XCTUnwrap(try db.pluck(GiftCard.table))
        return [row[GiftCard.txId].hexEncodedString(), row[GiftCard.merchantName], row[GiftCard.merchantUrl],
                row[GiftCard.price], row[GiftCard.number], row[GiftCard.pin], row[GiftCard.barcodeValue],
                row[GiftCard.note], row[GiftCard.provider]]
    }

    private func metadata() throws -> [String?] {
        let row = try XCTUnwrap(try db.pluck(TransactionMetadata.table))
        return ["\(row[TransactionMetadata.txCategoryColumn])", row[TransactionMetadata.service]]
    }

    private var expense: String { "\(TxMetadataTaxCategory.expense.rawValue)" }

    func testACardsRelayPurchaseHasNoNote() async throws {
        try await record(.cardsRelay, note: nil)
        XCTAssertEqual(try card(), [txId.hexEncodedString(), "Mock Number", "https://mock.example", "25", nil, nil, nil,
                                    nil, "CardsRelay"])
        XCTAssertEqual(try db.scalar(GiftCard.table.filter(GiftCard.note == nil).count), 1, "NULL, not an empty text")
        XCTAssertEqual(try metadata(), [expense, "cardsrelay"])
        XCTAssertEqual(icons.urls, ["https://mock.example/icon.png"])
        XCTAssertEqual(try db.pluck(TransactionMetadata.table)?[TransactionMetadata.walletIdColumn], wallet)
    }

    func testAMerchantWithNoLinkAndNoIconIsStillRecorded() async throws {
        try await record(.cardsRelay, note: nil, merchantUrl: nil, iconUrl: "")
        XCTAssertNil(try card()[2])
    }

    /// A read that failed looks like a missing row to the caller: what the wallet user wrote there stays.
    func testCreatingAMissingRowKeepsOneThatIsThere() throws {
        let dao = TransactionMetadataDAOImpl(connection: { [db] in db! })
        var own = TransactionMetadata(txHash: txId, walletId: wallet)
        own.taxCategory = .income
        own.memo = "mine"
        dao.create(dto: own)
        var late = TransactionMetadata(txHash: txId, walletId: wallet)
        late.taxCategory = .expense
        late.service = "cardsrelay"
        dao.createIfMissing(dto: late)
        let row = try XCTUnwrap(try db.pluck(TransactionMetadata.table))
        XCTAssertEqual(row[TransactionMetadata.memo], "mine")
        XCTAssertEqual(row[TransactionMetadata.txCategoryColumn], TxMetadataTaxCategory.income.rawValue)
        XCTAssertNil(row[TransactionMetadata.service])
    }

    /// A row of the wallet's own would hide what the wallet reads in the shared one; another wallet's row hides nothing.
    func testCreatingAMissingRowKeepsTheSharedOneInUse() throws {
        let dao = TransactionMetadataDAOImpl(connection: { [db] in db! })
        dao.create(dto: TransactionMetadata(txHash: txId, walletId: Data(repeating: 0xB2, count: 32), taxCategory: .income))
        dao.createIfMissing(dto: TransactionMetadata(txHash: txId, walletId: wallet, taxCategory: .expense))
        XCTAssertEqual(dao.get(by: txId, walletId: wallet, ignoreCache: true)?.taxCategory, .expense)

        let older = Data(repeating: 0x5B, count: 32)
        dao.create(dto: TransactionMetadata(txHash: older, walletId: nil, taxCategory: .income))
        dao.createIfMissing(dto: TransactionMetadata(txHash: older, walletId: wallet, taxCategory: .expense))
        XCTAssertEqual(dao.get(by: older, walletId: wallet, ignoreCache: true)?.taxCategory, .income)
    }

    func testRecordingTwiceLeavesOneRow() async throws {
        try await record(.cardsRelay, note: nil)
        try await record(.cardsRelay, note: nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(try db.scalar(GiftCard.table.count), 1)
        XCTAssertEqual(try db.scalar(TransactionMetadata.table.count), 1)
    }

    func testCTXAndPiggyCardsWriteWhatTheyWroteBefore() async throws {
        try await record(.ctx, note: "ctx-order")
        XCTAssertEqual(try card(), [txId.hexEncodedString(), "Mock Number", "https://mock.example", "25", nil, nil, nil,
                                    "ctx-order", GiftCardProvider.ctx.displayName])
        XCTAssertEqual(try metadata(), [expense, "ctxspend"])

        db = try CardsRelayTestDatabase.migrated()
        try await record(.piggyCards, note: "piggy-order")
        XCTAssertEqual(try card().suffix(2), ["piggy-order", GiftCardProvider.piggyCards.displayName])
        XCTAssertEqual(try metadata(), [expense, "piggycards"])
    }
}
