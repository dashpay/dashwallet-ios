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
        try await store.record(order, purchase: .transaction(payment ?? self.payment),
                               walletId: wallet ?? self.wallet, network: .testnet)
    }

    private func read(_ payment: Data? = nil) async throws -> CardsRelayOrderRead {
        let read = try await store.read(purchase: .transaction(payment ?? self.payment))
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

    @discardableResult
    private func label(_ tx: Data, _ basis: CardsRelayRefundLabel.Basis, for payment: Data? = nil) async throws
        -> Bool {
        try await store.label(tx, asRefundOf: .transaction(payment ?? self.payment), basis: basis)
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
        let taken = try await store.refundTransactionsTaken(from: .transaction(payment))
        XCTAssertEqual(taken, [refundTx])
    }

    func testTheOrdersOwnRefundTransactionIsNotTakenFromIt() async throws {
        try await record(.fixture(status: .rejected, reason: .refunded, refund: .fixture(txId: refundTxText)))
        let taken = try await store.refundTransactionsTaken(from: .transaction(payment))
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
        let kept = try await store.read(purchase: .transaction(refundTx))
        XCTAssertNotNil(kept)
    }

    func testTheIdCardsRelayGivesNamesThePaymentInTheSameWrite() async throws {
        try await record(.fixture(status: .rejected, reason: .refunded))
        try await store.label(Data(repeating: 9, count: 32), asRefundOf: .transaction(payment), basis: .fit)

        let read = try await record(.fixture(status: .rejected, reason: .refunded,
                                             refund: .fixture(txId: refundTxText)))

        XCTAssertEqual(read.refundLabel, .init(txId: refundTx, basis: .txid))
    }

    func testAnIdThatCannotBeReadTakesTheNameByFitAwayInTheSameWrite() async throws {
        try await record(.fixture(status: .rejected, reason: .refunded))
        try await store.label(refundTx, asRefundOf: .transaction(payment), basis: .fit)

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

    // MARK: - Shielded orders

    private let shielded = GiftCardPurchaseKey.shieldedOrder("shielded-1")

    private func saveStarted(_ id: String = "shielded-1") async throws {
        try await store.save(.shieldedFixture(id: id, .fixture(startedAtMs: 1, state: .possiblyPaid, source: .start)))
    }

    @discardableResult
    private func recordShielded(_ status: CardsRelayOrderStatus, _ reason: CardsRelayOrderReason? = nil,
                                id: String = "shielded-1", cards: [CardsRelayCard]? = nil,
                                refundTxId: String? = nil) async throws -> CardsRelayOrderRead {
        try await store.record(.fixture(id: id, status: status, reason: reason, cards: cards,
                                        refund: refundTxId.map { .fixture(txId: $0) }),
                               purchase: .shieldedOrder(id), walletId: wallet, network: .testnet)
    }

    private func state(_ id: String = "shielded-1") async throws -> CardsRelayPaymentState? {
        try await store.order(id: id)?.shielded?.state
    }

    func testAShieldedAnswerIsKeptOncePerOrder() async throws {
        try await saveStarted()
        try await saveStarted("shielded-2")
        try await record(.fixture())
        try await recordShielded(.unpaid)
        let written = try await recordShielded(.fulfilled, cards: [.fixture()])
        try await recordShielded(.unpaid, id: "shielded-2")
        let first = try await store.read(purchase: shielded)
        let second = try await store.read(purchase: .shieldedOrder("shielded-2"))
        let core = try await read()
        XCTAssertEqual(first, written)
        XCTAssertNil(first?.txId)
        XCTAssertEqual(first?.purchase, shielded)
        XCTAssertEqual(first?.cards.count, 1)
        XCTAssertEqual(second?.status, "unpaid")
        XCTAssertEqual(core.purchase, .transaction(payment))
        XCTAssertEqual(try count(), 3)
    }

    func testAShieldedCardOutlivesAnAnswerWithoutOne() async throws {
        try await saveStarted()
        try await recordShielded(.fulfilled, cards: [.fixture()])
        try await recordShielded(.paid)
        let read = try await store.read(purchase: shielded)
        XCTAssertEqual(read?.cards.map(\.number), ["1111-2222"])
        XCTAssertEqual(read?.status, "fulfilled", "the card is final")
    }

    /// A Core answer about an order with the same id is another purchase.
    func testAnAnswerIsFoundOnlyByItsOwnKindOfKey() async throws {
        try await record(.fixture(id: "shielded-1"))
        let read = try await store.read(purchase: shielded)
        XCTAssertNil(read)
    }

    func testAnAnswerDecidesThePaymentInTheSameWrite() async throws {
        try await saveStarted()
        try await recordShielded(.unpaid)
        let before = try await state()
        XCTAssertEqual(before, .possiblyPaid)
        try await recordShielded(.rejected, .refundPending)
        let order = try await store.order(id: "shielded-1")
        XCTAssertEqual(order?.shielded?.state, .paid)
        XCTAssertEqual(order?.shielded?.stateSource, .cardsRelay)
        XCTAssertEqual(order?.paidAt, now)
    }

    func testNeitherTheAnswerNorTheStateIsKeptAlone() async throws {
        try await saveStarted()
        for (event, table) in [("INSERT", "cardsrelay_order_reads"), ("UPDATE", "cardsrelay_orders")] {
            try db.execute("CREATE TRIGGER fail BEFORE \(event) ON \(table) BEGIN SELECT RAISE(ABORT, 'full'); END")
            do {
                try await recordShielded(.paid)
                XCTFail("no error")
            } catch {}
            try db.execute("DROP TRIGGER fail")
            let state = try await state()
            XCTAssertEqual(state, .possiblyPaid)
            XCTAssertEqual(try count(), 0)
        }
    }

    func testALateAnswerForAWipedOrderIsRefused() async throws {
        try await saveStarted()
        try await store.deleteOrders(ofWallet: wallet)
        do {
            try await recordShielded(.fulfilled, cards: [.fixture()])
            XCTFail("no error")
        } catch {
            XCTAssertEqual(error as? CardsRelayOrderStore.StoreError, .orderNotInExpectedState)
        }
        XCTAssertEqual(try count(), 0)
    }

    func testAWipeTakesTheShieldedAnswersToo() async throws {
        try await saveStarted()
        try await recordShielded(.fulfilled, cards: [.fixture()])
        try await store.deleteOrders(ofWallet: wallet)
        XCTAssertEqual(try count(), 0)
        let wallets = try await store.walletsWithOrders()
        XCTAssertEqual(wallets, [])
    }

    func testAShieldedRefundIsNamedByItsIdAndTakesItFromACoreFit() async throws {
        try await record(.fixture(status: .rejected, reason: .refunded))
        try await label(refundTx, .fit)
        try await saveStarted()
        let read = try await recordShielded(.rejected, .refunded, refundTxId: refundTxText)
        XCTAssertEqual(read.refundLabel, .init(txId: refundTx, basis: .txid))
        let core = try await self.read()
        XCTAssertNil(core.refundLabel)
        let labelled = try await store.labelledReads()
        XCTAssertEqual(labelled.map(\.purchase), [shielded])
    }

    func testAnIdHeldByAnotherOrderNamesNoShieldedRefund() async throws {
        try await record(.fixture(status: .rejected, reason: .refunded, refund: .fixture(txId: refundTxText)))
        try await saveStarted()
        let read = try await recordShielded(.rejected, .refunded, refundTxId: refundTxText)
        XCTAssertNil(read.refundLabel)
        XCTAssertEqual(read.refundTxId, refundTxText)
        let core = try await self.read()
        XCTAssertEqual(core.refundLabel?.txId, refundTx)
    }

    func testAShieldedRefundIsNeverNamedByFit() async throws {
        try await saveStarted()
        for id in [nil, "not-a-transaction"] {
            let read = try await recordShielded(.rejected, .refunded, refundTxId: id)
            XCTAssertNil(read.refundLabel)
        }
        let isNamed = try await store.label(refundTx, asRefundOf: shielded, basis: .fit)
        XCTAssertFalse(isNamed)
        let read = try await store.read(purchase: shielded)
        XCTAssertNil(read?.refundLabel)
    }

    func testNamingByCardsRelaysIdSaysWhatCameOfIt() async throws {
        let gone = try await store.nameRefund(by: refundTxText, of: shielded)
        XCTAssertEqual(gone, .answerGone)
        try await saveStarted()
        _ = try await recordShielded(.rejected, .refunded, refundTxId: nil)
        let unreadable = try await store.nameRefund(by: "not-a-transaction", of: shielded)
        XCTAssertEqual(unreadable, .idUnreadable)
        for _ in 0 ..< 2 {
            let named = try await store.nameRefund(by: refundTxText, of: shielded)
            XCTAssertEqual(named, .named)
        }
        try await record(.fixture(status: .rejected, reason: .refunded))
        let held = try await store.nameRefund(by: refundTxText, of: .transaction(payment))
        XCTAssertEqual(held, .heldByAnotherOrder)
    }

    /// The answer of a shielded order has no transaction id, which SQL's `!=` would leave out.
    func testACoreFitNeverTakesTheRefundOfAShieldedOrder() async throws {
        try await record(.fixture(status: .rejected, reason: .refunded))
        try await saveStarted()
        try await recordShielded(.rejected, .refundPending, refundTxId: refundTxText)
        let taken = try await store.refundTransactionsTaken(from: .transaction(payment))
        XCTAssertEqual(taken, [refundTx])
        let isFitted = try await label(refundTx, .fit)
        XCTAssertFalse(isFitted)
        let own = try await store.refundTransactionsTaken(from: shielded)
        XCTAssertEqual(own, [])
    }

    func testAChangeOfAShieldedAnswerIsAnnouncedOnce() async throws {
        let signals = Signals()
        try await saveStarted()
        let token = NotificationCenter.default.addObserver(forName: CardsRelayOrderStore.readsDidChange,
                                                           object: nil, queue: nil) { _ in signals.count += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        try await recordShielded(.paid)
        try await recordShielded(.paid)
        XCTAssertEqual(signals.count, 1)
    }

    private func dumped(_ value: Any) -> String {
        var text = ""
        dump(value, to: &text)
        return text
    }
}
