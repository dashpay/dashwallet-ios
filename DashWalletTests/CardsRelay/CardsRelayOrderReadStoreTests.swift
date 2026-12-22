//
//  CardsRelayOrderReadStoreTests.swift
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

/// What the store keeps of CardsRelay's answers: the write rules of the card and the refund label, and deletion.
final class CardsRelayOrderReadStoreTests: XCTestCase {
    private let wallet = Data(repeating: 0xA1, count: 32)
    private let otherWallet = Data(repeating: 0xB2, count: 32)
    private let payment = Data(repeating: 0x11, count: 32)
    private let otherPayment = Data(repeating: 0x22, count: 32)
    /// Wire order, not a palindrome: CardsRelay writes a txid the other way round.
    private let refundTx = Data((0..<32).map { UInt8($0) })
    private var refundTxText: String { CardsRelayTransactionId.text(of: refundTx) }
    private let now = Date(timeIntervalSince1970: 1_800_000_500)

    private var db: Connection!
    private var store: CardsRelayOrderStore!

    override func setUp() async throws {
        try await super.setUp()
        db = try CardsRelayTestDatabase.migrated()
        store = makeStore(now: now)
    }

    private func makeStore(now: Date) -> CardsRelayOrderStore {
        CardsRelayOrderStore(connection: db, now: { now }, purchaseRowsDeleted: { _ in })
    }

    @discardableResult
    private func record(_ order: CardsRelayOrder, payment: Data? = nil, wallet: Data? = nil) async throws
        -> CardsRelayOrderRead {
        try await store.record(order, payment: payment ?? self.payment, walletId: wallet ?? self.wallet,
                               network: .testnet)
    }

    private func read(_ payment: Data? = nil) async throws -> CardsRelayOrderRead {
        let read = try await store.read(payment: payment ?? self.payment)
        return try XCTUnwrap(read)
    }

    // MARK: - Ids

    func testATransactionIdIsWrittenBackToFront() {
        let text = "1f1e1d1c1b1a191817161514131211100f0e0d0c0b0a09080706050403020100"
        XCTAssertEqual(refundTxText, text)
        XCTAssertEqual(CardsRelayTransactionId.wire(of: text), refundTx)
        XCTAssertEqual(CardsRelayTransactionId.wire(of: text.uppercased()), refundTx)
        for refused in ["", "1f", text + "00", String(repeating: "z", count: 64)] {
            XCTAssertNil(CardsRelayTransactionId.wire(of: refused), refused)
        }
    }

    // MARK: - Answers

    func testTheFirstAnswerIsReadBack() async throws {
        let written = try await record(.fixture(status: .rejected, reason: .underpaid))
        let read = try await read()
        XCTAssertEqual(written, read)
        XCTAssertEqual(read.txId, payment)
        XCTAssertEqual(read.orderId, "order-1")
        XCTAssertEqual(read.walletId, wallet)
        XCTAssertEqual(read.network, .testnet)
        XCTAssertEqual(read.status, "rejected")
        XCTAssertEqual(read.reason, "UNDERPAID")
        XCTAssertEqual(read.stateReadAt, now)
        XCTAssertEqual(read.cards, [])
        XCTAssertNil(read.cardsReceivedAt)
        XCTAssertNil(read.refundLabel)
    }

    func testALaterAnswerUpdatesTheStateAndAnUnknownOneKeepsItsText() async throws {
        try await record(.fixture(status: .rejected, reason: .refundPending))
        try await record(.fixture(status: .unrecognised("on_hold"), reason: nil))
        let read = try await read()
        XCTAssertEqual(read.status, "on_hold")
        XCTAssertNil(read.reason)
        XCTAssertEqual(try db.scalar("SELECT count(*) FROM cardsrelay_order_reads") as? Int64, 1)
    }

    func testEveryCardFieldIsKeptAndTheSamplePictureIsNot() async throws {
        let card = CardsRelayCard.fixture(redeemType: .url, barcodeFormat: .unrecognised("aztec"),
                                          redeemURL: "https://mock.example/r", redeemURLChallenge: "abc")
        try await record(.fixture(status: .fulfilled, cards: [card]))
        let read = try await read()
        XCTAssertEqual(read.cards, [CardsRelayStoredCard(redeemType: "url", number: "1111-2222", pin: "0000",
                                                         barcodeValue: "1111222233334444", barcodeFormat: "aztec",
                                                         redeemUrl: "https://mock.example/r",
                                                         redeemUrlChallenge: "abc")])
        XCTAssertEqual(read.cardsReceivedAt, now)
        let json = try XCTUnwrap(try db.scalar("SELECT cards FROM cardsrelay_order_reads") as? String)
        XCTAssertFalse(json.contains("sample.png"))
    }

    func testAnAnswerWithNoCardsNeverClearsThemAndTheyKeepTheirTime() async throws {
        try await record(.fixture(status: .fulfilled, cards: [.fixture()]))
        store = makeStore(now: now.addingTimeInterval(100))
        for cards in [nil, []] as [[CardsRelayCard]?] {
            try await record(.fixture(status: .paid, cards: cards))
        }
        try await record(.fixture(status: .fulfilled, cards: [.fixture(number: "3333")]))
        let read = try await read()
        XCTAssertEqual(read.cards.map(\.number), ["3333"])
        XCTAssertEqual(read.cardsReceivedAt, now)
    }

    func testAnAnswerWithNoRefundFactsNeverClearsThem() async throws {
        try await record(.fixture(status: .rejected, reason: .refunded, refund: .fixture(txId: "not-hex")))
        try await record(.fixture(status: .rejected, reason: .refunded))
        let read = try await read()
        XCTAssertEqual(read.refundTxId, "not-hex")
        XCTAssertEqual(read.refundAmount, "0.5")
        XCTAssertEqual(read.refundSentAt, Date(timeIntervalSince1970: 1_800_000_600))
    }

    // MARK: - Labels

    private func label(_ tx: Data, _ basis: CardsRelayRefundLabel.Basis, for payment: Data? = nil) async throws
        -> Bool {
        try await store.label(tx, asRefundOf: payment ?? self.payment, basis: basis)
    }

    private func twoRefundedOrders(secondRefundTxId: String? = nil) async throws {
        try await record(.fixture(status: .rejected, reason: .refunded))
        try await record(.fixture(id: "order-2", status: .rejected, reason: .refunded,
                                  refund: secondRefundTxId.map { .fixture(txId: $0) }),
                         payment: otherPayment)
    }

    func testALabelByIdTakesThePaymentFromAnotherOrdersFit() async throws {
        try await twoRefundedOrders()
        let fitted = try await label(refundTx, .fit, for: otherPayment)
        let named = try await label(refundTx, .txid)
        XCTAssertTrue(fitted)
        XCTAssertTrue(named)
        let first = try await read(), second = try await read(otherPayment)
        XCTAssertEqual(first.refundLabel, CardsRelayRefundLabel(txId: refundTx, basis: .txid))
        XCTAssertNil(second.refundLabel)
    }

    func testALabelByIdReplacesTheOrdersOwnFit() async throws {
        try await twoRefundedOrders()
        _ = try await label(payment, .fit)
        _ = try await label(refundTx, .txid)
        let read = try await read()
        XCTAssertEqual(read.refundLabel, CardsRelayRefundLabel(txId: refundTx, basis: .txid))
    }

    func testTheFirstOrderKeepsAPaymentGivenByIdForBoth() async throws {
        try await twoRefundedOrders()
        _ = try await label(refundTx, .txid)
        _ = try await label(Data(repeating: 7, count: 32), .fit, for: otherPayment)
        let named = try await label(refundTx, .txid, for: otherPayment)
        XCTAssertFalse(named)
        let first = try await read(), second = try await read(otherPayment)
        XCTAssertEqual(first.refundLabel?.txId, refundTx)
        XCTAssertNil(second.refundLabel, "its fit is not the payment CardsRelay gave")
        try await record(.fixture(id: "order-2", status: .rejected, reason: .refunded,
                                  refund: .fixture(txId: refundTxText)), payment: otherPayment)
        let facts = try await read(otherPayment)
        XCTAssertEqual(facts.refundTxId, refundTxText)
    }

    func testAFitIsSetOnlyOnAnUnlabelledOrderAndAFreePayment() async throws {
        try await twoRefundedOrders()
        _ = try await label(refundTx, .fit)
        let second = try await label(Data(repeating: 7, count: 32), .fit)
        let taken = try await label(refundTx, .fit, for: otherPayment)
        XCTAssertFalse(second, "the order has a name")
        XCTAssertFalse(taken, "the payment has a name")
    }

    func testAFitNeverTakesThePaymentCardsRelayGaveForAnotherOrder() async throws {
        try await twoRefundedOrders(secondRefundTxId: refundTxText.uppercased())
        let fitted = try await label(refundTx, .fit)
        XCTAssertFalse(fitted)
        let taken = try await store.refundTransactionsTaken(from: payment)
        XCTAssertEqual(taken, [refundTx])
    }

    func testTheOrdersOwnRefundTransactionIsNotTakenFromIt() async throws {
        try await record(.fixture(status: .rejected, reason: .refunded, refund: .fixture(txId: refundTxText)))
        let taken = try await store.refundTransactionsTaken(from: payment)
        XCTAssertEqual(taken, [])
    }

    func testLabelledReadsAreListed() async throws {
        try await twoRefundedOrders()
        _ = try await label(refundTx, .fit, for: otherPayment)
        let labelled = try await store.labelledReads()
        XCTAssertEqual(labelled.map(\.txId), [otherPayment])
    }

    // MARK: - Deletion

    private func count() throws -> Int64 {
        try XCTUnwrap(try db.scalar("SELECT count(*) FROM cardsrelay_order_reads") as? Int64)
    }

    func testAWalletsDeletionRemovesItsReadsAndTheReadsOfItsOrders() async throws {
        try await store.save(.fixture(txId: payment))
        // Read under the other wallet, yet the payment of this wallet's order.
        try await record(.fixture(), wallet: otherWallet)
        try await record(.fixture(id: "order-2"), payment: otherPayment, wallet: wallet)
        try await record(.fixture(id: "order-3"), payment: refundTx, wallet: otherWallet)

        try await store.deleteOrders(ofWallet: wallet)

        XCTAssertEqual(try count(), 1)
        let kept = try await store.read(payment: refundTx)
        XCTAssertNotNil(kept)
    }

    func testTheIdCardsRelayGivesNamesThePaymentInTheSameWrite() async throws {
        try await record(.fixture(status: .rejected, reason: .refunded))
        try await store.label(Data(repeating: 9, count: 32), asRefundOf: payment, basis: .fit)

        let read = try await record(.fixture(status: .rejected, reason: .refunded,
                                             refund: .fixture(txId: refundTxText)))

        XCTAssertEqual(read.refundLabel, .init(txId: refundTx, basis: .txid))
    }

    func testAnIdThatCannotBeReadTakesTheNameByFitAwayInTheSameWrite() async throws {
        try await record(.fixture(status: .rejected, reason: .refunded))
        try await store.label(refundTx, asRefundOf: payment, basis: .fit)

        let read = try await record(.fixture(status: .rejected, reason: .refunded,
                                             refund: .fixture(txId: "not-a-transaction")))

        XCTAssertNil(read.refundLabel)
    }

    func testAnIdGivenWithoutTheRestOfTheRefundIsKeptAndNamed() async throws {
        var order = CardsRelayOrder.fixture(status: .rejected, reason: .refunded)
        order.refundTxId = refundTxText

        let read = try await record(order)

        XCTAssertEqual(read.refundTxId, refundTxText)
        XCTAssertEqual(read.refundLabel, .init(txId: refundTx, basis: .txid))
    }

    func testAnIdIsNotANameWhileTheOrderIsNotRefunded() async throws {
        let read = try await record(.fixture(status: .rejected, reason: .refundPending,
                                             refund: .fixture(txId: refundTxText)))
        XCTAssertNil(read.refundLabel)
    }

    func testAWalletsDeletionAlsoTellsThePaymentsThatWereOnlyRead() async throws {
        var deleted: [[Data]] = []
        store = CardsRelayOrderStore(connection: db, now: { [now] in now }, purchaseRowsDeleted: { deleted.append($0) })
        try await record(.fixture(), wallet: wallet)

        try await store.deleteOrders(ofWallet: wallet)

        XCTAssertEqual(deleted, [[payment]])
    }

    func testAWalletWithOnlyReadsIsListedAndDeleted() async throws {
        try await record(.fixture(), wallet: otherWallet)
        let wallets = try await store.walletsWithOrders()
        XCTAssertEqual(wallets, [otherWallet])
        try await store.deleteOrders(ofWallet: otherWallet)
        XCTAssertEqual(try count(), 0)
    }

    func testAPurchaseOfADeletedOrderLosesItsRead() async throws {
        try await record(.fixture())
        try await store.deletePurchase(txId: payment, ifOrderIsGone: "order-1")
        XCTAssertEqual(try count(), 0)
    }

    func testAPurchaseOfAStandingOrderKeepsItsRead() async throws {
        try await store.save(.fixture(txId: payment))
        try await record(.fixture())
        try await store.deletePurchase(txId: payment, ifOrderIsGone: "order-1")
        XCTAssertEqual(try count(), 1)
    }

    // MARK: - Failures and the change signal

    func testAFailedWriteThrows() async throws {
        try db.run("DROP TABLE cardsrelay_order_reads")
        do {
            try await record(.fixture())
            XCTFail("no error")
        } catch {}
    }

    func testAChangeIsSignalledAndARepeatedAnswerIsNot() async throws {
        let signals = Signals()
        let token = NotificationCenter.default.addObserver(forName: CardsRelayOrderStore.readsDidChange,
                                                           object: nil, queue: nil) { _ in signals.count += 1 }
        defer { NotificationCenter.default.removeObserver(token) }

        try await record(.fixture())
        store = makeStore(now: now.addingTimeInterval(2))
        try await record(.fixture())
        XCTAssertEqual(signals.count, 1)
        try await record(.fixture(status: .rejected, reason: .refunded))
        _ = try await label(refundTx, .txid)
        _ = try await label(refundTx, .txid)
        XCTAssertEqual(signals.count, 3)
        try await store.deletePurchase(txId: payment, ifOrderIsGone: "order-1")
        XCTAssertEqual(signals.count, 4)
    }

    private final class Signals: @unchecked Sendable {
        var count = 0
    }

    func testAReadsDescriptionNamesNoCardSecret() async throws {
        let read = try await record(.fixture(status: .fulfilled, cards: [.fixture()]))
        for text in ["\(read)", String(reflecting: read), "\(read.cards)", dumped(read)] {
            for secret in ["1111-2222", "0000", "1111222233334444"] {
                XCTAssertFalse(text.contains(secret), text)
            }
        }
    }

    private func dumped(_ value: Any) -> String {
        var text = ""
        dump(value, to: &text)
        return text
    }
}
