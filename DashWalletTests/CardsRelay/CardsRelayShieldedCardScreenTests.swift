//
//  CardsRelayShieldedCardScreenTests.swift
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
import SwiftDashSDK
import XCTest

/// The card screen of an order paid from the shielded balance.
@MainActor
final class CardsRelayShieldedCardScreenTests: CardsRelayOrderWatchTestCase {
    private let key = GiftCardPurchaseKey.shieldedOrder("shielded-1")
    private let startedAtMs: UInt64 = 1_799_999_000_000
    /// The payment in the history.
    private var row = CardsRelayShieldedPayments.Row(state: .none, item: nil)
    private var changes = PassthroughSubject<Void, Never>()
    private var screenSlept: [TimeInterval] = []
    private var endSleep: (() -> Void)?
    /// Run when a reload has read everything and not shown it yet.
    private var afterReads: (() -> Void)?
    private var opened: [URL] = []
    /// Whether the device opens a link.
    private var opens: () -> Bool = { true }

    override func setUp() async throws {
        try await super.setUp()
        let time = time!
        store = CardsRelayOrderStore(connection: db, now: { time.now }, log: { _ in }, purchaseRowsDeleted: { _ in })
        row = .init(state: .none, item: nil)
        changes = PassthroughSubject()
        screenSlept = []
        endSleep = nil
        afterReads = nil
        opened = []
        opens = { true }
    }

    // MARK: - Helpers

    private func save(_ state: CardsRelayPaymentState?, result: CardsRelaySendResult? = nil,
                      paidAgo: TimeInterval = 0) async throws {
        let result = result ?? (state == .notSent ? .notSent : nil)
        try await store.save(.shieldedFixture(
            state == nil ? .fixture()
                : .fixture(startedAtMs: startedAtMs, sendResult: result, state: state, source: .send),
            paidAt: state == .paid ? time.now.addingTimeInterval(-paidAgo) : nil))
    }

    private func answer(_ status: CardsRelayOrderStatus, _ reason: CardsRelayOrderReason? = nil,
                        cards: [CardsRelayCard]? = nil, refund: CardsRelayRefund? = nil) -> CardsRelayOrder {
        .fixture(id: "shielded-1", status: status, reason: reason, cards: cards, refund: refund)
    }

    private func record(_ order: CardsRelayOrder) async throws {
        try await store.record(order, purchase: key, walletId: wallet, network: .testnet)
    }

    private func item(_ status: ShieldedActivityItem.Status) -> ShieldedActivityItem {
        .paymentFixture(status, recipient: Data(repeating: 9, count: 43), createdAtMs: startedAtMs + 5)
    }

    private func makeScreen() -> CardsRelayCardScreen {
        let time = time!
        return CardsRelayCardScreen(
            key: key, store: store, callContext: context,
            transactionDate: { _ in
                XCTFail("a shielded purchase has no transaction")
                return nil
            },
            paymentRow: { [unowned self] _ in row }, changes: changes.eraseToAnyPublisher(),
            now: { time.now }, email: { "reader@example.com" },
            openURL: { [unowned self] url in
                opened.append(url)
                return opens()
            },
            didReadStore: { [unowned self] in afterReads?() },
            sleep: { [unowned self] seconds in
                screenSlept.append(seconds)
                let (stream, end) = AsyncStream<Void>.makeStream()
                endSleep = { end.finish() }
                for await _ in stream {}
            },
            log: { [weak self] line in MainActor.assumeIsolated { self?.lines.append(line) } },
            makeWatch: { [unowned self] purchase in
                CardsRelayOrderWatch(purchase: purchase, orders: orders, store: store, refundWallet: refundWallet,
                                     wait: wait, callContext: context, now: { time.now },
                                     sleep: { _ in try? await Task.sleep(for: .seconds(3600)) }, log: { _ in })
            })
    }

    private func shows(_ screen: CardsRelayCardScreen, _ what: String, line: UInt = #line,
                       _ condition: (CardsRelayCardState) -> Bool) async throws {
        for _ in 0 ..< 300 where !condition(screen.state) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(screen.state), "\(what): \(screen.state)", line: line)
    }

    private func isRead(_ state: CardsRelayCardState) -> Bool { state.shielded != nil }

    private let checking = "We're checking your payment"
    private let notSent = "Your payment didn't go through"
    private let onItsWay = "Your gift card is on its way"

    // MARK: - What it shows

    func testEachPaymentStateHasItsOwnWords() async throws {
        for (state, title) in [(.paid, onItsWay), (.possiblyPaid, checking),
                               (.notSent, notSent)] as [(CardsRelayPaymentState, String)] {
            try await setUp()
            try await save(state)
            let screen = makeScreen()
            XCTAssertNil(screen.state.message, "nothing is said before the order is read")
            try await shows(screen, title) { $0.message?.title == title }
            let shielded = try XCTUnwrap(screen.state.shielded)
            XCTAssertEqual(shielded.merchantName, "Mock Number")
            XCTAssertEqual(shielded.merchantIconUrl, "https://mock.example/icon.png")
            XCTAssertEqual(shielded.price, 25)
            XCTAssertEqual(shielded.startedAt, Date(timeIntervalSince1970: 1_799_999_000))
            XCTAssertNil(shielded.paymentRow)
            XCTAssertNotNil(screen.state.orderHelpUrl)
        }
        XCTAssertEqual(orders.calls, [])
    }

    func testAPaymentNeverStartedIsNotDescribed() async throws {
        try await save(nil)
        let screen = makeScreen()
        try await shows(screen, "read", isRead)
        XCTAssertNil(screen.state.message)
    }

    func testTheStateIsBroughtUpToDateBeforeItIsShown() async throws {
        try await save(.possiblyPaid)
        row = .init(state: .confirmed, item: item(.confirmed))
        let screen = makeScreen()
        var titles: [String] = []
        let watching = screen.$state.sink { titles += [$0.message?.title].compactMap { $0 } }
        try await shows(screen, "paid") { $0.shielded?.payment == .paid }
        XCTAssertEqual(Set(titles), [onItsWay], "the older state was never shown")
        XCTAssertEqual(screen.state.shielded?.paymentRow, item(.confirmed))
        watching.cancel()
    }

    func testAStoredCardIsShownWithoutARequest() async throws {
        try await save(.possiblyPaid)
        try await record(answer(.fulfilled, cards: [.fixture()]))
        let screen = makeScreen()
        screen.appear()
        try await shows(screen, "card") { $0.cards.map(\.number) == ["1111-2222"] }
        XCTAssertNil(screen.state.message)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(orders.calls, [])
    }

    // MARK: - Changes

    func testAnAnswerARowAndAResultEachChangeTheOpenScreen() async throws {
        try await save(.possiblyPaid)
        let screen = makeScreen()
        try await shows(screen, "checking") { $0.message?.title == checking }

        row = .init(state: .pending, item: item(.pending))
        changes.send()
        try await shows(screen, "the row is offered") { $0.shielded?.paymentRow == item(.pending) }
        XCTAssertEqual(screen.state.message?.title, checking, "a pending row proves nothing")

        row = .init(state: .failed, item: item(.failed))
        changes.send()
        try await shows(screen, "not sent") { $0.message?.title == notSent }

        try await record(answer(.paid))
        try await shows(screen, "CardsRelay received it") { $0.message?.title == onItsWay }

        try await record(answer(.fulfilled, cards: [.fixture()]))
        try await shows(screen, "card") { !$0.cards.isEmpty }
    }

    func testAStateThatCannotBeWrittenIsLoggedAndStaysAsStored() async throws {
        try await save(.possiblyPaid)
        try db.execute("CREATE TRIGGER fail BEFORE UPDATE ON cardsrelay_orders BEGIN SELECT RAISE(ABORT, 'full'); END")
        row = .init(state: .confirmed, item: item(.confirmed))
        let screen = makeScreen()
        try await shows(screen, "read", isRead)
        XCTAssertEqual(screen.state.shielded?.payment, .possiblyPaid)
        XCTAssertTrue(lines.contains(CardsRelayLog.shieldedLine(.storageFailed(order: "shielded-1", .row))), "\(lines)")
    }

    func testAHistoryThatCannotBeReadChangesNothing() async throws {
        try await save(.notSent, result: .notSent)
        row = .init(state: .failed, item: item(.failed))
        let screen = makeScreen()
        try await shows(screen, "row") { $0.shielded?.paymentRow != nil }
        row = .init(state: .unknown, item: nil)
        let read = expectation(description: "read again")
        read.assertForOverFulfill = false
        let watching = NotificationCenter.default.publisher(for: CardsRelayOrderStore.readsDidChange)
            .sink { _ in read.fulfill() }
        try await record(answer(.unpaid))
        await fulfillment(of: [read], timeout: 5)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(screen.state.shielded?.payment, .notSent)
        XCTAssertEqual(screen.state.shielded?.paymentRow, item(.failed))
        watching.cancel()
    }

    func testTheSlowPointIsCountedFromTheMomentTheOrderIsPaid() async throws {
        try await save(.possiblyPaid)
        orders.answers = [.failure(.connectionFailed)]
        let screen = makeScreen()
        screen.appear()
        try await shows(screen, "checking") { $0.message?.title == checking }
        time.now += 600
        XCTAssertEqual(screenSlept, [])
        XCTAssertFalse(screen.state.isTakingLonger)

        try await record(answer(.paid))
        try await shows(screen, "on its way") { $0.message?.title == onItsWay }
        for _ in 0 ..< 300 where screenSlept.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(screenSlept, [30])
        XCTAssertFalse(screen.state.isTakingLonger)
        time.now += 30
        endSleep?()
        try await shows(screen, "taking longer", \.isTakingLonger)
    }

    func testAPaymentFromLongAgoIsTakingLongerAtOnce() async throws {
        try await save(.paid, paidAgo: 31)
        let screen = makeScreen()
        try await shows(screen, "taking longer", \.isTakingLonger)
    }

    // MARK: - What cannot be shown

    func testAnOrderThatCannotBeReadIsTriedAgain() async throws {
        try await save(.paid)
        try db.run("ALTER TABLE cardsrelay_orders RENAME TO hidden_orders")
        let screen = makeScreen()
        try await shows(screen, "unreadable") { $0.message?.title == "This purchase can't be shown right now" }
        XCTAssertNil(screen.state.shielded)
        XCTAssertNotNil(screen.state.orderHelpUrl, "the purchase key names the order")
        XCTAssertTrue(lines.contains("watch order=shielded-1 paymentNetwork=shielded reason=storeNotRead"))

        try db.run("ALTER TABLE hidden_orders RENAME TO cardsrelay_orders")
        for _ in 0 ..< 300 where endSleep == nil { try await Task.sleep(for: .milliseconds(10)) }
        endSleep?()
        try await shows(screen, "read by itself") { $0.message?.title == onItsWay }
    }

    func testAWipeWhileTheScreenIsOpenPutsNothingBack() async throws {
        try await save(.paid)
        orders.answers = [.success(answer(.paid))]
        let screen = makeScreen()
        screen.appear()
        try await shows(screen, "read", isRead)
        try await store.deleteOrders(ofWallet: wallet)
        try await shows(screen, "nothing of the order") { $0.shielded == nil && $0.orderId == nil }
        XCTAssertEqual(screen.state.cards, [])
        let body = try await draft(screen)
        XCTAssertTrue(body.contains("Order id: unknown"))
        let read = try await store.read(purchase: key)
        XCTAssertNil(read)
    }

    func testNothingOfAnotherWalletsOrNetworksOrderIsShownUntilItsOwnIsBack() async throws {
        for other in [CardsRelayCallContext(walletId: Data(repeating: 0xB2, count: 32), network: .testnet),
                      .init(walletId: wallet, network: .mainnet), .init(walletId: nil, network: .testnet)] {
            try await setUp()
            try await save(.paid)
            try await record(answer(.fulfilled, cards: [.fixture()]))
            let own = context.value
            func assertShowsNothing(_ state: CardsRelayCardState, line: UInt = #line) {
                XCTAssertEqual(state, CardsRelayCardState(isUnreadable: true), line: line)
            }

            context.value = other
            let screen = makeScreen()
            var shownCards = 0
            let watching = screen.$state.sink { shownCards += $0.cards.count }
            screen.appear()
            try await shows(screen, "opened under another one", \.isUnreadable)
            assertShowsNothing(screen.state)
            XCTAssertEqual(shownCards, 0, "the card was never shown")

            context.value = own
            changes.send()
            try await shows(screen, "its own is back") { $0.cards.count == 1 && $0.shielded != nil }

            context.value = other
            changes.send()
            try await shows(screen, "switched while open") { $0.cards.isEmpty }
            assertShowsNothing(screen.state)
            XCTAssertEqual(orders.calls, [])
            watching.cancel()
        }
    }

    func testAReadThatFailsAfterASwitchShowsNothingOfTheOrder() async throws {
        try await save(.paid)
        try await record(answer(.fulfilled, cards: [.fixture()]))
        let own = context.value
        let screen = makeScreen()
        try await shows(screen, "card") { $0.cards.count == 1 && $0.shielded != nil }

        try db.run("ALTER TABLE cardsrelay_orders RENAME TO hidden_orders")
        changes.send()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(screen.state.cards.count, 1, "under its own wallet a failed read changes nothing")

        context.value = .init(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        changes.send()
        try await shows(screen, "nothing of the order") { $0 == CardsRelayCardState(isUnreadable: true) }

        try db.run("ALTER TABLE hidden_orders RENAME TO cardsrelay_orders")
        context.value = own
        changes.send()
        try await shows(screen, "its own is back") { $0.cards.count == 1 && $0.shielded != nil }
    }

    func testASwitchDuringTheReadsShowsNothingOfTheOrder() async throws {
        try await save(.paid)
        try await record(answer(.fulfilled, cards: [.fixture()]))
        afterReads = { [context] in
            context?.value = .init(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        }
        let screen = makeScreen()
        var shownCards = 0
        let watching = screen.$state.sink { shownCards += $0.cards.count }
        try await shows(screen, "nothing of the order") { $0 == CardsRelayCardState(isUnreadable: true) }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(shownCards, 0, "the card was never shown")
        watching.cancel()
    }

    func testTheDraftOfAnotherWalletsOrderHasNoOrderState() async throws {
        try await save(.possiblyPaid)
        try await record(answer(.rejected, .cancelled))
        context.value = .init(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        let screen = makeScreen()
        try await shows(screen, "nothing", \.isUnreadable)
        let body = try await draft(screen)
        XCTAssertTrue(body.contains("Order state: unknown"))
        XCTAssertTrue(body.contains("Merchant: unknown"))
        XCTAssertFalse(body.joined().contains("CANCELLED"))

        try db.run("ALTER TABLE cardsrelay_orders RENAME TO hidden_orders")
        let withoutTheOrder = try await draft(screen)
        XCTAssertTrue(withoutTheOrder.contains("Order state: unknown"), "also when the order cannot be read")
        XCTAssertFalse(withoutTheOrder.joined().contains("CANCELLED"))
    }

    /// As for a Core order: a named refund ends the checks, so nobody learns that the account is another one.
    func testARefundNamedEarlierStaysOnTheScreenAlsoForAnotherAccount() async throws {
        let refund = CardsRelayTransactionId.text(of: Data((0 ..< 32).map { UInt8($0) }))
        try await save(.paid)
        try await record(answer(.rejected, .refunded, refund: .fixture(txId: refund, amount: "0.25")))
        orders.answers = [.failure(.orderNotFound)]
        let screen = makeScreen()
        screen.appear()
        try await shows(screen, "refund") { $0.shownRefundTxId == refund }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(screen.state.shownRefundTxId, refund)
        XCTAssertNotNil(screen.state.shownRefundAmount)
        XCTAssertNil(screen.state.notice)
        XCTAssertEqual(orders.calls, [])
    }

    func testAnotherAccountSeesNothingStoredOnceCardsRelayAnswered() async throws {
        try await save(.paid)
        try await record(answer(.rejected, .refunded))
        orders.answers = [.failure(.orderNotFound)]
        let screen = makeScreen()
        try await shows(screen, "what is stored, before the answer") { $0.order == .refunded }
        let returned = try XCTUnwrap(screen.state.message)
        screen.appear()
        try await shows(screen, "other account") { $0.notice == .otherAccount }
        XCTAssertNotEqual(screen.state.message, returned)
        XCTAssertEqual(orders.calls, [.byId("shielded-1")])
    }

    func testAnOrderThatTurnsPaidIsAskedAboutWithoutFinishingTheLongWait() async throws {
        try await save(.possiblyPaid)
        orders.answers = [.success(answer(.unpaid))]
        let screen = makeScreen()
        screen.appear()
        for _ in 0 ..< 300 where orders.calls.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(orders.calls.count, 1, "it waits for the next check")

        try await store.apply(.send(.sent, .none), order: "shielded-1")
        for _ in 0 ..< 300 where orders.calls.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(orders.calls.count, 2, "asked at once, and once")
        screen.disappear()
    }

    // MARK: - The whole way, and after a restart

    func testAPurchaseGoesFromTheSavedOrderToItsCard() async throws {
        let time = time!, context = context!, recipient = Data(repeating: 9, count: 43)
        var history: [ShieldedActivityItem] = []
        let payments = CardsRelayShieldedPayments(context: { context.value }, store: store,
                                                  rows: { _ in await MainActor.run { history } }, log: { _ in })
        let purchase = CardsRelayShieldedOrders(store: store, payments: payments, now: { time.now }, log: { _ in })
        try await purchase.save(
            CardsRelayPayableOrder(
                id: "shielded-1", paymentNetwork: .shielded,
                paymentAddress: XCTUnwrap(Bech32m.shieldedDisplayAddress(raw43: recipient, mainnet: false)),
                amount: 50_000_000, expiresAt: time.now),
            of: .fixture(id: "shielded-1", status: .unpaid),
            card: .init(merchantId: "merchant", amount: .denomination(.init(text: "25")), price: 25,
                        merchantName: "Mock Number", merchantUrl: nil,
                        merchantIconUrl: "https://mock.example/icon.png"),
            refundAddress: CardsRelaySavedOrder.fixtureRefundAddress,
            session: CardsRelaySessionKey(walletId: wallet, network: .testnet))
        try await purchase.start(order: "shielded-1", nullifiers: Array(CardsRelayShieldedPayment.fixtureNullifiers))
        let state = try await purchase.report(.sent, order: "shielded-1")
        XCTAssertEqual(state, .paid)

        let sent = ShieldedActivityItem.paymentFixture(
            .pending, recipient: recipient, createdAtMs: UInt64(time.now.timeIntervalSince1970 * 1000) + 5)
        history = [sent]
        await payments.refresh()
        XCTAssertEqual(payments.purchase(paidBy: sent.match)?.orderId, "shielded-1", "the row in the history")
        let saved = try await store.order(id: "shielded-1")
        row = await payments.row(of: try XCTUnwrap(saved))
        orders.answers = [.success(answer(.fulfilled, cards: [.fixture()]))]

        let screen = makeScreen()
        screen.appear()
        try await shows(screen, "card") { $0.cards.count == 1 && $0.shielded?.paymentRow == sent }
        XCTAssertEqual(orders.calls, [.byId("shielded-1")])
        XCTAssertNil(screen.state.message)
        screen.disappear()
    }

    func testTheCardIsShownAfterTheAppWasClosedWithoutAsking() async throws {
        let file = URL.temporaryDirectory.appending(path: "cardsrelay-card-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        func open() throws {
            db = try CardsRelayTestDatabase.migrated(.uri(file.path))
            store = CardsRelayOrderStore(connection: db, log: { _ in }, purchaseRowsDeleted: { _ in })
        }
        try open()
        try await save(.paid)
        try await record(answer(.fulfilled, cards: [.fixture()]))
        try open()
        orders.answers = [.failure(.connectionFailed)]
        let screen = makeScreen()
        screen.appear()
        try await shows(screen, "card") { $0.cards.count == 1 }
        XCTAssertEqual(orders.calls, [])
    }

    // MARK: - Contact Support

    private func draft(_ screen: CardsRelayCardScreen) async throws -> [String] {
        let isOpened = await screen.contactSupport(merchant: "", amount: 0)
        XCTAssertTrue(isOpened)
        let items = URLComponents(url: try XCTUnwrap(opened.last), resolvingAgainstBaseURL: false)?.queryItems
        return try XCTUnwrap(items?.first { $0.name == "body" }?.value).components(separatedBy: "\n")
    }

    func testTheDraftNamesTheShieldedBalanceAndNothingOfThePayment() async throws {
        for state in [CardsRelayPaymentState.paid, .possiblyPaid, .notSent] {
            try await setUp()
            try await save(state)
            orders.answers = [.success(answer(.unpaid))]
            let screen = makeScreen()
            screen.appear()
            for _ in 0 ..< 300 {
                if try await store.read(purchase: key) != nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let body = try await draft(screen)
            XCTAssertEqual(Array(body.prefix(6)), [
                "Merchant: Mock Number", "Amount: 25 USD", "Order id: shielded-1", "Payment method: shielded balance",
                "Order state: unpaid", "Error code: none",
            ])
            XCTAssertTrue(body.contains("CardsRelay sign-in email: reader@example.com"))
            let text = body.joined()
            let secrets = [CardsRelaySavedOrder.fixtureShieldedAddress, CardsRelaySavedOrder.fixtureRefundAddress]
                + CardsRelayShieldedPayment.fixtureNullifiers.map { $0.hexEncodedString() }
            for secret in secrets { XCTAssertFalse(text.contains(secret)) }
        }
    }

    func testTheDraftOfAnOrderNotReadSaysUnknown() async throws {
        try await save(.paid)
        try db.run("ALTER TABLE cardsrelay_orders RENAME TO hidden_orders")
        let screen = makeScreen()
        try await shows(screen, "unreadable", \.isUnreadable)
        let body = try await draft(screen)
        XCTAssertEqual(Array(body.prefix(4)), ["Merchant: unknown", "Amount: unknown", "Order id: shielded-1",
                                               "Payment method: shielded balance"])
    }

    func testNothingThatNamesTheOrderLeavesUnderAnotherWalletOrNetwork() async throws {
        let unknown = ["Merchant: unknown", "Amount: unknown", "Order id: unknown", "Payment method: shielded balance",
                       "Order state: unknown", "Error code: none"]
        for other in [CardsRelayCallContext(walletId: Data(repeating: 0xB2, count: 32), network: .testnet),
                      .init(walletId: wallet, network: .mainnet), .init(walletId: nil, network: .testnet)] {
            try await setUp()
            try await save(.paid)
            try await record(answer(.rejected, .cancelled))
            let own = context.value
            let screen = makeScreen()
            try await shows(screen, "read", isRead)

            func assertNothingLeaves(_ when: String, line: UInt = #line) async throws {
                let body = try await draft(screen)
                XCTAssertEqual(Array(body.prefix(6)), unknown, when, line: line)
                XCTAssertTrue(body.contains("CardsRelay sign-in email: unknown"), when, line: line)
                let drafts = opened.count
                let unopened = await screen.openOrderHelp()
                XCTAssertNil(unopened, when, line: line)
                XCTAssertEqual(opened.count, drafts, when, line: line)
            }
            context.value = other
            try await assertNothingLeaves("before the switch is read")
            changes.send()
            try await shows(screen, "nothing of the order") { $0.shielded == nil }
            try await assertNothingLeaves("after it")

            context.value = own
            let body = try await draft(screen)
            XCTAssertEqual(Array(body.prefix(3)), ["Merchant: Mock Number", "Amount: 25 USD", "Order id: shielded-1"],
                           "before the way back is read")
        }
    }

    func testAHelpPageThatFailsToOpenIsHandedOutOnlyUnderTheOrdersOwnWallet() async throws {
        try await save(.paid)
        let screen = makeScreen()
        try await shows(screen, "read", isRead)
        opens = { false }
        let own = await screen.openOrderHelp()
        XCTAssertNotNil(own)
        opens = { [context] in
            context?.value = .init(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
            return false
        }
        let other = await screen.openOrderHelp()
        XCTAssertNil(other, "switched while the page was opening")
    }

    func testTheDraftOfAShownOrderKeepsItsFieldsWhenTheStoreFails() async throws {
        try await save(.paid)
        let screen = makeScreen()
        try await shows(screen, "read", isRead)
        try db.run("ALTER TABLE cardsrelay_orders RENAME TO hidden_orders")
        let body = try await draft(screen)
        XCTAssertEqual(Array(body.prefix(3)), ["Merchant: Mock Number", "Amount: 25 USD", "Order id: shielded-1"])
    }

    func testAnOrderNeverReadIsNotNamedAfterASwitch() async throws {
        try await save(.paid)
        try db.run("ALTER TABLE cardsrelay_orders RENAME TO hidden_orders")
        let screen = makeScreen()
        try await shows(screen, "unreadable", \.isUnreadable)
        context.value = .init(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        changes.send()
        try await shows(screen, "no help page") { $0.orderHelpUrl == nil }
        let body = try await draft(screen)
        XCTAssertTrue(body.contains("Order id: unknown"))

        context.value = .init(walletId: wallet, network: .testnet)
        let early = try await draft(screen)
        XCTAssertTrue(early.contains("Order id: shielded-1"), "before the way back is read")
        changes.send()
        try await shows(screen, "its own is back") { $0.orderHelpUrl != nil }
        XCTAssertTrue(screen.state.isUnreadable)
    }

    func testAnotherAccountsDraftHasNoOrderState() async throws {
        try await save(.possiblyPaid)
        try await record(answer(.rejected, .cancelled))
        orders.answers = [.failure(.orderNotFound)]
        let screen = makeScreen()
        screen.appear()
        try await shows(screen, "other account") { $0.notice == .otherAccount }
        let body = try await draft(screen)
        XCTAssertTrue(body.contains("Order state: unknown"))
        XCTAssertTrue(body.contains("Order id: shielded-1"), "support finds the order by it")
        XCTAssertFalse(body.joined().contains("CANCELLED"))
    }
}
