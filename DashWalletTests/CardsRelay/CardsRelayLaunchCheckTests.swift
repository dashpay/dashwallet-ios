//
//  CardsRelayLaunchCheckTests.swift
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

/// The one question about each possibly paid shielded order at the app start.
@MainActor
final class CardsRelayLaunchCheckTests: CardsRelayOrderWatchTestCase {
    private let day: TimeInterval = 24 * 60 * 60

    override func setUp() async throws {
        try await super.setUp()
        let time = time!
        store = CardsRelayOrderStore(connection: db, now: { time.now }, log: { _ in }, purchaseRowsDeleted: { _ in })
    }

    private func makeCheck() -> CardsRelayLaunchCheck {
        let time = time!
        return CardsRelayLaunchCheck(
            context: context, store: store, orders: orders, wait: wait,
            isWalletWiped: { [weak self] _ in self?.isWalletWiped ?? false }, now: { time.now },
            log: { [weak self] line in MainActor.assumeIsolated { self?.lines.append(line) } })
    }

    private func save(_ id: String, startedAgo: TimeInterval = 60, state: CardsRelayPaymentState = .possiblyPaid,
                      walletId: Data? = nil, network: WalletEnvironment.NetworkKind = .testnet) async throws {
        let startedAtMs = UInt64((time.now.timeIntervalSince1970 - startedAgo) * 1000)
        try await store.save(.shieldedFixture(
            id: id, .fixture(startedAtMs: startedAtMs, state: state, source: .send), walletId: walletId ?? wallet,
            network: network, createdAt: time.now.addingTimeInterval(-startedAgo)))
    }

    private func success(_ id: String, _ status: CardsRelayOrderStatus = .unpaid,
                         _ reason: CardsRelayOrderReason? = nil, refund: CardsRelayRefund? = nil)
        -> Swift.Result<CardsRelayOrder, CardsRelayError> {
        .success(.fixture(id: id, status: status, reason: reason, refund: refund))
    }

    private func skipped(_ id: String, _ reason: String) -> String {
        "shielded=checkSkipped order=\(id) paymentNetwork=shielded reason=\(reason)"
    }

    private func noted(_ id: String, _ reason: String) -> String {
        "watch order=\(id) paymentNetwork=shielded reason=\(reason)"
    }

    /// Every line but those about waiting for the history, which stand before each question.
    private var outcomes: [String] { lines.filter { !$0.hasPrefix("shielded=checkWaiting") } }

    private var asked: Set<String> {
        Set(orders.calls.map {
            switch $0 {
            case .byId(let id): return id
            case .byPayment: return "by payment"
            }
        })
    }

    func testEachPossiblyPaidOrderOfAtMostSevenDaysIsAskedAboutOnce() async throws {
        let recent = ["a", "b", "c", "d", "week"], old = (1 ... 5).map { "old-\($0)" }
        for id in recent { try await save(id, startedAgo: id == "week" ? 7 * day : 60) }
        for id in old { try await save(id, startedAgo: 7 * day + 1) }
        try await save("paid", state: .paid)
        try await save("not-sent", state: .notSent)
        try await save("other-wallet", walletId: Data(repeating: 0xB2, count: 32))
        try await save("other-network", network: .mainnet)
        try await store.save(.shieldedFixture(id: "never-started"))
        try await store.save(.fixture(id: "core"))
        orders.answers = [.failure(.connectionFailed)]
        let check = makeCheck()
        await check.run {}
        XCTAssertEqual(asked, Set(recent))
        XCTAssertEqual(orders.calls.count, 5)
        XCTAssertEqual(Set(orders.expected), [CardsRelaySessionKey(walletId: wallet, network: .testnet)])
        XCTAssertEqual(outcomes.sorted(), (old.map { skipped($0, "startedLongAgo") }
                + recent.map { noted($0, "notAnswered") }).sorted())

        await check.run {}
        XCTAssertEqual(orders.calls.count, 5, "a failed question is not repeated in this run")
    }

    func testTheAnswerIsKeptAndDecidesTheState() async throws {
        let refund = Data((0..<32).map { UInt8($0) })
        try await save("a")
        orders.answers = [success("a", .rejected, .refunded,
                                  refund: .fixture(txId: CardsRelayTransactionId.text(of: refund)))]
        await makeCheck().run {}
        let order = try await store.order(id: "a")
        XCTAssertEqual(order?.shielded?.state, .paid)
        let read = try await store.read(purchase: .shieldedOrder("a"))
        XCTAssertEqual(read?.refundLabel?.txId, refund)
    }

    /// The card screen can ask at the same time, through a store of its own: whichever answer arrives first, what is
    /// kept is the same.
    func testACardAndARefundAreFinalInEitherOrder() async throws {
        let refund = Data((0..<32).map { UInt8($0) })
        let paid = CardsRelayOrder.fixture(id: "a", status: .paid)
        let card = CardsRelayOrder.fixture(id: "a", status: .fulfilled, cards: [.fixture()])
        let refunded = CardsRelayOrder.fixture(id: "a", status: .rejected, reason: .refunded,
                                               refund: .fixture(txId: CardsRelayTransactionId.text(of: refund)))
        let onItsWay = CardsRelayOrder.fixture(id: "a", status: .rejected, reason: .refundPending)
        for (older, newer) in [(paid, card), (paid, refunded), (onItsWay, refunded), (card, refunded)] {
            for (first, second) in [(older, newer), (newer, older)] {
                try await setUp()
                try await save("a")
                let screen = CardsRelayOrderStore(connection: db, log: { _ in }, purchaseRowsDeleted: { _ in })
                orders.during = { [wallet] in
                    _ = try? await screen.record(first, purchase: .shieldedOrder("a"), walletId: wallet,
                                                 network: .testnet)
                }
                orders.answers = [.success(second)]
                await makeCheck().run {}
                let read = try await store.read(purchase: .shieldedOrder("a"))
                XCTAssertEqual(read?.status, newer.status.wire)
                XCTAssertEqual(read?.reason, newer.reason?.wire)
                XCTAssertEqual(read?.cards.count, older == card || newer == card ? 1 : 0)
                XCTAssertEqual(read?.refundLabel?.txId, newer == refunded ? refund : nil)
                let state = try await store.order(id: "a")?.shielded?.state
                XCTAssertEqual(state, .paid)
            }
        }
    }

    func testWhetherTheRefundWasNamedIsLogged() async throws {
        let refund = CardsRelayTransactionId.text(of: Data((0..<32).map { UInt8($0) }))
        for (txId, reason) in [(refund, "refundNamedById"), ("not-a-transaction", "refundIdUnreadable"),
                               (nil, "refundNotNamed")] as [(String?, String)] {
            try await setUp()
            try await save("a")
            orders.answers = [success("a", .rejected, .refunded, refund: txId.map { .fixture(txId: $0) })]
            await makeCheck().run {}
            XCTAssertEqual(outcomes, ["watch order=a paymentNetwork=shielded reason=\(reason)"])
        }

        try await setUp()
        try await save("first", state: .paid)
        try await store.record(.fixture(id: "first", status: .rejected, reason: .refunded,
                                        refund: .fixture(txId: refund)),
                               purchase: .shieldedOrder("first"), walletId: wallet, network: .testnet)
        try await save("a")
        orders.answers = [success("a", .rejected, .refunded, refund: .fixture(txId: refund))]
        await makeCheck().run {}
        XCTAssertEqual(outcomes, [noted("a", "refundIdHeld")])

        try await setUp()
        try await save("a")
        try db.execute("""
        CREATE TRIGGER fail BEFORE UPDATE ON cardsrelay_order_reads BEGIN SELECT RAISE(ABORT, 'full'); END
        """)
        orders.answers = [success("a", .rejected, .refunded, refund: .fixture(txId: refund))]
        await makeCheck().run {}
        XCTAssertEqual(outcomes, [noted("a", "storeNotWritten")], "no other order holds the id")
    }

    func testAnOrderThatWaitsForTheHistoryIsNamedBeforeTheWait() async throws {
        try await save("a")
        try await save("old", startedAgo: 8 * day)
        try await save("paid", state: .paid)
        var beforeTheHistory: [String] = []
        await makeCheck().run { beforeTheHistory = lines }
        XCTAssertEqual(Set(beforeTheHistory), Set(["a", "old"].map {
            "shielded=checkWaiting order=\($0) paymentNetwork=shielded"
        }))
    }

    func testAnotherAccountsOrderIsLogged() async throws {
        try await save("a")
        orders.answers = [.failure(.orderNotFound)]
        await makeCheck().run {}
        XCTAssertEqual(outcomes, [noted("a", "otherAccount")])
    }

    /// Through the store's own lines too: a payment cut off by the end of the app, then answered by CardsRelay.
    func testNoLineAboutAnInterruptedOrRefundedPaymentHoldsAnythingPrivate() async throws {
        let time = time!
        let card = CardsRelayCard.fixture(number: "4111-SECRET", pin: "9876", barcodeValue: "BARSECRET",
                                          redeemURL: "https://mock.example/redeem", redeemURLChallenge: "CHAL")
        store = CardsRelayOrderStore(connection: db, now: { time.now }, log: { [weak self] line in
            DispatchQueue.main.sync { self?.lines.append(line) }
        }, purchaseRowsDeleted: { _ in })
        for id in ["interrupted", "refunded"] {
            try await store.save(.shieldedFixture(id: id, createdAt: time.now))
            try await store.start(order: id, nullifiers: Array(CardsRelayShieldedPayment.fixtureNullifiers))
        }
        orders.answers = [
            .success(.fixture(id: "interrupted", status: .fulfilled, cards: [card])),
            success("refunded", .rejected, .refunded,
                    refund: .fixture(txId: CardsRelaySavedOrder.fixtureRefundAddress, amount: "0.4321")),
        ]
        await makeCheck().run {}
        XCTAssertEqual(asked, ["interrupted", "refunded"])
        XCTAssertGreaterThanOrEqual(lines.count, 3)
        let secrets = ["4111-SECRET", "9876", "BARSECRET", "redeem", "CHAL", "0.4321", "50000000",
                       CardsRelaySavedOrder.fixtureShieldedAddress, CardsRelaySavedOrder.fixtureRefundAddress, "@"]
            + CardsRelayShieldedPayment.fixtureNullifiers.map { $0.hexEncodedString() }
        for line in lines {
            for secret in secrets { XCTAssertFalse(line.contains(secret), line) }
        }
    }

    func testStatesAreBroughtUpToDateFirst() async throws {
        try await save("confirmed")
        await makeCheck().run { [store] in _ = try? await store?.apply(.row(.confirmed), order: "confirmed") }
        XCTAssertEqual(orders.calls, [])
        XCTAssertEqual(outcomes, [])
    }

    func testWithoutASessionNoOrderIsAskedAboutAlsoAfterALaterSignIn() async throws {
        try await save("a")
        try await save("b")
        orders.answers = [.failure(.noSession)]
        let check = makeCheck()
        await check.run {}
        XCTAssertEqual(orders.calls.count, 1, "the client refuses the first one, so the second is not tried")
        XCTAssertEqual(Set(outcomes), [skipped("a", "signInRequired"), skipped("b", "signInRequired")])

        orders.answers = [success("a")]
        await check.run {}
        XCTAssertEqual(orders.calls.count, 1)
    }

    func testAWalletThatIsNotActiveIsNotAskedForAlsoAfterASwitch() async throws {
        let own = context.value
        try await save("a")
        let check = makeCheck()
        context.value = CardsRelayCallContext(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        await check.run {}
        context.value = own
        await check.run {}
        XCTAssertEqual(orders.calls, [])
    }

    func testASwitchBeforeTheQuestionSkipsItAndOneDuringItDropsTheAnswer() async throws {
        try await save("a")
        try await save("b")
        let own = context.value
        let switched = CardsRelayCallContext(walletId: wallet, network: .mainnet)
        await makeCheck().run { [context] in context?.value = switched }
        XCTAssertEqual(orders.calls, [])
        XCTAssertEqual(Set(outcomes), [skipped("a", "walletNotActive"), skipped("b", "walletNotActive")])

        context.value = own
        orders.answers = [success("a", .paid), success("b", .paid)]
        orders.during = { [context] in context?.value = switched }
        lines = []
        await makeCheck().run {}
        XCTAssertEqual(orders.calls.count, 1)
        XCTAssertEqual(Set(outcomes), [skipped("a", "walletNotActive"), skipped("b", "walletNotActive")])
        XCTAssertEqual(outcomes.count, 2)
        for id in ["a", "b"] {
            let read = try await store.read(purchase: .shieldedOrder(id))
            XCTAssertNil(read)
        }
    }

    func testASwitchDuringAQuestionThatFailsIsLogged() async throws {
        try await save("a")
        try await save("b")
        let own = context.value
        // The client refuses with `noSession` when it sees the switch before the send.
        for error in [CardsRelayError.noSession, .orderNotFound] {
            context.value = own
            orders.calls = []
            orders.answers = [.failure(error)]
            orders.during = { [context, wallet] in
                context?.value = CardsRelayCallContext(walletId: wallet, network: .mainnet)
            }
            lines = []
            await makeCheck().run {}
            XCTAssertEqual(orders.calls.count, 1)
            XCTAssertEqual(outcomes.sorted(), [skipped("a", "walletNotActive"), skipped("b", "walletNotActive")])
        }
    }

    func testASwitchIsLoggedAlsoWhenTheOrderCannotBeRead() async throws {
        try await save("a")
        try await save("b")
        orders.answers = [success("a", .paid)]
        orders.during = { [context, db, wallet] in
            try? db?.run("ALTER TABLE cardsrelay_orders RENAME TO hidden_orders")
            context?.value = CardsRelayCallContext(walletId: wallet, network: .mainnet)
        }
        await makeCheck().run {}
        XCTAssertEqual(orders.calls.count, 1)
        do {
            _ = try await store.order(id: "a")
            XCTFail("the order can still be read")
        } catch {}
        XCTAssertEqual(outcomes.sorted(), [skipped("a", "walletNotActive"), skipped("b", "walletNotActive")])
    }

    func testAWaitCardsRelayAsksForEndsTheQuestionsAndHoldsForTheCardScreen() async throws {
        try await save("a")
        try await save("b")
        orders.answers = [.failure(.rateLimited(retryAfter: 60))]
        await makeCheck().run {}
        XCTAssertEqual(orders.calls.count, 1)
        XCTAssertEqual(wait.remaining, 60)
        let notAsked = try XCTUnwrap(asked == ["a"] ? "b" : "a")
        XCTAssertEqual(outcomes, [noted(notAsked == "b" ? "a" : "b", "notAnswered"), skipped(notAsked, "askedToWait")])

        lines = []
        await makeCheck().run {}
        XCTAssertEqual(orders.calls.count, 1, "a wait that is running holds from the start")
        XCTAssertEqual(Set(outcomes), [skipped("a", "askedToWait"), skipped("b", "askedToWait")])
    }

    func testAWipeDuringTheQuestionBringsNothingBack() async throws {
        try await save("a")
        orders.answers = [success("a", .paid)]
        orders.during = { [store, wallet] in try? await store?.deleteOrders(ofWallet: wallet) }
        await makeCheck().run {}
        let read = try await store.read(purchase: .shieldedOrder("a"))
        XCTAssertNil(read)
        XCTAssertEqual(outcomes, [])
    }

    func testAWipeUnderWayIsNotCalledASwitch() async throws {
        try await save("a")
        try await save("b")
        await makeCheck().run { [weak self] in self?.isWalletWiped = true }
        XCTAssertEqual(orders.calls, [])
        XCTAssertEqual(outcomes, [])

        for answer in [success("a", .paid), .failure(.orderNotFound)] {
            isWalletWiped = false
            orders.calls = []
            orders.answers = [answer]
            orders.during = { [weak self] in self?.isWalletWiped = true }
            await makeCheck().run {}
            XCTAssertEqual(orders.calls.count, 1)
            XCTAssertEqual(outcomes, [])
        }
    }

    func testAFinishedWipeIsNotCalledASwitch() async throws {
        try await save("a")
        try await save("b")
        orders.answers = [success("a", .paid)]
        orders.during = { [context, store, wallet] in
            try? await store?.deleteOrders(ofWallet: wallet)
            context?.value = CardsRelayCallContext(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        }
        await makeCheck().run {}
        XCTAssertEqual(orders.calls.count, 1)
        XCTAssertEqual(outcomes, [])
    }

    func testAWipeBeforeTheRefundIsNamedIsNotCalledAnIdOfAnotherOrder() async throws {
        try await save("a")
        let refund = CardsRelayTransactionId.text(of: Data(repeating: 7, count: 32))
        orders.answers = [success("a", .rejected, .refunded, refund: .fixture(txId: refund))]
        let wiping = deleteReadsOnceKept()
        defer { NotificationCenter.default.removeObserver(wiping) }
        await makeCheck().run {}
        let read = try await store.read(purchase: .shieldedOrder("a"))
        XCTAssertNil(read)
        XCTAssertEqual(outcomes, [])
    }

    func testAnAnswerAboutAnotherOrderIsNotKeptAndIsLogged() async throws {
        try await save("a")
        orders.answers = [success("other", .paid)]
        await makeCheck().run {}
        let order = try await store.order(id: "a")
        XCTAssertEqual(order?.shielded?.state, .possiblyPaid)
        let read = try await store.read(purchase: .shieldedOrder("a"))
        XCTAssertNil(read)
        XCTAssertEqual(outcomes, [noted("a", "notAnswered")])
    }

    func testAnAnswerThatCannotBeKeptIsLogged() async throws {
        try await save("a")
        orders.answers = [success("a", .paid)]
        try db.execute("""
        CREATE TRIGGER fail BEFORE INSERT ON cardsrelay_order_reads BEGIN SELECT RAISE(ABORT, 'full'); END
        """)
        await makeCheck().run {}
        XCTAssertEqual(outcomes, ["shielded=storageFailed order=a paymentNetwork=shielded action=answer"])
    }

    /// CardsRelay does not answer: the store stays free for everything else.
    func testAnAnswerThatDoesNotComeHoldsUpNobody() async throws {
        try await save("a")
        let (stream, answer) = AsyncStream<Void>.makeStream()
        orders.during = { for await _ in stream {} }
        orders.answers = [success("a")]
        let check = makeCheck()
        let running = Task { await check.run {} }
        for _ in 0..<200 where orders.calls.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(orders.calls.count, 1)

        let time = time!, context = context!, store = store!
        try await store.save(.fixture(id: "core", createdAt: time.now.addingTimeInterval(-2 * day)))
        let reconciler = CardsRelayOrderReconciler(.init(
            context: { context.value }, store: { store }, record: { _ in true }, knowsTransaction: { _, _ in nil },
            repairMetadata: { _ in },
            wipes: CardsRelayWipeRecord(folder: .temporaryDirectory.appending(path: UUID().uuidString)),
            walletsOnDevice: { [] }, newTransactions: { Empty().eraseToAnyPublisher() }, now: { time.now },
            log: { _ in }))
        await reconciler.run(.launch)
        let core = try await store.order(id: "core")
        XCTAssertNil(core, "the reconciler finished its pass")
        answer.finish()
        await running.value
    }
}
