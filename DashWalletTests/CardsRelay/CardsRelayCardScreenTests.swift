//
//  CardsRelayCardScreenTests.swift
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
import SwiftUI
import XCTest

/// The card screen's CardsRelay branch: what it shows from the store and the watch, and when it checks.
@MainActor
final class CardsRelayCardScreenTests: CardsRelayOrderWatchTestCase {
    private var transactionDate: Date?
    /// Holds the transaction's date back until cancelled.
    private var isDateSlow = false
    private var holdsNextOpen = false
    private var heldOpen: CheckedContinuation<Void, Never>?
    private var holdsNextRead = false
    private var heldRead: CheckedContinuation<Void, Never>?

    override func setUp() async throws {
        try await super.setUp()
        transactionDate = nil
        isDateSlow = false
        holdsNextOpen = false
        heldOpen = nil
        holdsNextRead = false
        heldRead = nil
        opened = []
        canOpen = true
    }

    private func makeScreen() -> CardsRelayCardScreen {
        let time = time!
        let transactionDate = transactionDate
        let isDateSlow = isDateSlow
        return CardsRelayCardScreen(
            payment: payment, store: store, callContext: context,
            transactionDate: { _ in
                if isDateSlow { try? await Task.sleep(for: .seconds(3600)) }
                return transactionDate
            }, now: { time.now },
            email: { "reader@example.com" },
            openURL: { [unowned self] url in
                opened.append(url)
                if holdsNextOpen {
                    holdsNextOpen = false
                    await withCheckedContinuation { heldOpen = $0 }
                }
                return canOpen
            },
            didReadStore: { [unowned self] in
                guard holdsNextRead else { return }
                holdsNextRead = false
                await withCheckedContinuation { heldRead = $0 }
            },
            // Holds until cancelled, so every check counted here was started by the screen.
            sleep: { _ in try? await Task.sleep(for: .seconds(3600)) },
            makeWatch: { [unowned self] purchase in
                CardsRelayOrderWatch(purchase: purchase, orders: orders, store: store, refundWallet: refundWallet,
                                     wait: wait, callContext: context, now: { time.now },
                                     sleep: { _ in try? await Task.sleep(for: .seconds(3600)) }, log: { _ in })
            })
    }

    /// Lets the screen's and the watch's tasks run, on a busy machine for up to 5 s more until `condition` holds.
    private func settle(until condition: () -> Bool = { true }) async throws {
        try await Task.sleep(for: .milliseconds(150))
        for _ in 0 ..< 100 where !condition() { try await Task.sleep(for: .milliseconds(50)) }
    }

    private func record(_ order: CardsRelayOrder) async throws {
        try await store.record(order, payment: payment, walletId: wallet, network: .testnet)
    }

    func testTheStoredStateIsShownBeforeAnyCheck() async throws {
        try await record(.fixture(status: .rejected, reason: .cancelled))
        let screen = makeScreen()
        try await settle()
        XCTAssertEqual(screen.state.order, .cancelled)
        XCTAssertEqual(orders.calls, [])
    }

    func testTheStoredStateDoesNotWaitForTheTransactionsDate() async throws {
        try await record(.fixture(status: .rejected, reason: .cancelled))
        isDateSlow = true
        let screen = makeScreen()
        try await settle()
        XCTAssertEqual(screen.state.order, .cancelled)
    }

    func testSupportIsOfferedInEveryState() {
        let card = CardsRelayStoredCard(.fixture())
        let states = [CardsRelayCardState(), .init(order: .waiting), .init(order: .underpaid), .init(order: .expired),
                      .init(order: .cancelled), .init(order: .refundPending), .init(order: .refunded),
                      .init(order: .rejected), .init(order: .waiting, notice: .signInRequired),
                      .init(order: .waiting, notice: .otherAccount), .init(cards: [card])]
        for state in states {
            var ui = GiftCardDetailsUIState()
            ui.cardsRelay = state
            XCTAssertTrue(ui.showsContactSupport, "\(String(describing: state.order))")
        }
        XCTAssertFalse(GiftCardDetailsUIState().showsContactSupport)
    }

    func testOrderHelpOpensThePageOfTheSavedOrder() async throws {
        try await saveOrder()
        let screen = makeScreen()
        try await settle()
        let id = try await store.order(payment: payment)?.id
        let page = "https://cardsrelay.com/order-help?orderId=\(try XCTUnwrap(id))"
        XCTAssertEqual(screen.state.orderHelpUrl?.absoluteString, page)
        _ = await screen.openOrderHelp()
        XCTAssertEqual(opened.map(\.absoluteString), [page])
    }

    func testAHelpPageThatCannotBeOpenedIsHandedBack() async throws {
        try await saveOrder()
        let details = try await details(provider: "CardsRelay") {}
        details.cardViewAppeared()
        try await settle()
        canOpen = true
        let opened = await details.openCardsRelayOrderHelp()
        XCTAssertNil(opened)

        canOpen = false
        let unopened = await details.openCardsRelayOrderHelp()
        XCTAssertEqual(unopened, try XCTUnwrap(details.uiState.cardsRelay?.orderHelpUrl))

        holdsNextOpen = true
        let late = Task { await details.openCardsRelayOrderHelp() }
        try await settle()
        let asked = self.opened.count
        let second = await details.openCardsRelayOrderHelp()
        XCTAssertNil(second)
        XCTAssertEqual(self.opened.count, asked, "a second tap asks nothing")

        details.cardViewDisappeared()
        details.cardViewAppeared()
        try XCTUnwrap(heldOpen).resume()
        let answer = await late.value
        XCTAssertNil(answer, "the card view was left meanwhile")
        details.stopObserving()
    }

    func testOrderHelpIsNotOfferedWithoutAnOrderId() async throws {
        let screen = makeScreen()
        try await settle()
        XCTAssertNil(screen.state.orderHelpUrl)
        _ = await screen.openOrderHelp()
        XCTAssertEqual(opened, [])
    }

    func testOrderHelpStaysWhenTheStoredReadCannotBeRead() async throws {
        try await saveOrder()
        try db.run("DROP TABLE cardsrelay_order_reads")
        let screen = makeScreen()
        try await settle()
        XCTAssertNotNil(screen.state.orderHelpUrl)
    }

    func testOrderHelpStaysWhenTheSavedOrderCannotBeReadAgain() async throws {
        try await saveOrder()
        let screen = makeScreen()
        try await settle()
        try db.run("ALTER TABLE cardsrelay_orders RENAME TO hidden_orders")

        NotificationCenter.default.post(name: CardsRelayOrderStore.readsDidChange, object: nil)
        try await settle()

        XCTAssertNotNil(screen.state.orderHelpUrl)
    }

    func testOrderHelpOfAnOrderOnlyReadStaysWhenTheReadFailsLater() async throws {
        try await record(.fixture(status: .rejected, reason: .cancelled))
        let screen = makeScreen()
        try await settle()
        XCTAssertNotNil(screen.state.orderHelpUrl)
        try db.run("DROP TABLE cardsrelay_order_reads")

        NotificationCenter.default.post(name: CardsRelayOrderStore.readsDidChange, object: nil)
        try await settle()

        XCTAssertNotNil(screen.state.orderHelpUrl)
    }

    func testOrderHelpGoesWithTheDeletedOrderOfAWipedWallet() async throws {
        try await saveOrder()
        let screen = makeScreen()
        try await settle()
        let wallet = try await store.order(payment: payment)?.walletId

        try await store.deleteOrders(ofWallet: try XCTUnwrap(wallet))
        try await settle()

        XCTAssertNil(screen.state.orderHelpUrl)
    }

    func testAReadStartedBeforeAWipeAndFinishedAfterItShowsNothing() async throws {
        try await saveOrder()
        try await record(.fixture(status: .rejected, reason: .cancelled))
        let screen = makeScreen()
        try await settle()
        let saved = try await store.order(payment: payment)
        holdsNextRead = true
        NotificationCenter.default.post(name: CardsRelayOrderStore.readsDidChange, object: nil)
        try await settle()

        try await store.deleteOrders(ofWallet: try XCTUnwrap(saved?.walletId))
        try await settle()
        try XCTUnwrap(heldRead).resume()
        try await settle()

        XCTAssertNil(screen.state.orderHelpUrl)
        XCTAssertNotEqual(screen.state.order, .cancelled)
    }

    func testOrderHelpAppearsWhenTheOrderIsRead() async throws {
        let screen = makeScreen()
        try await settle()
        XCTAssertNil(screen.state.orderHelpUrl)

        let order = CardsRelayOrder.fixture(status: .rejected, reason: .cancelled)
        try await record(order)
        try await settle()

        _ = await screen.openOrderHelp()
        XCTAssertEqual(opened, [try XCTUnwrap(CardsRelayConstants.orderHelpUrl(orderId: order.id))])
    }

    func testAnEmptyOrderIdHasNoHelpPageAndAPlusStaysAPlus() {
        XCTAssertNil(CardsRelayConstants.orderHelpUrl(orderId: ""))
        XCTAssertEqual(CardsRelayConstants.orderHelpUrl(orderId: "a+b")?.absoluteString,
                       "https://cardsrelay.com/order-help?orderId=a%2Bb")
    }

    func testAnOrderIdCannotChangeTheHelpAddress() {
        XCTAssertEqual(CardsRelayConstants.orderHelpUrl(orderId: "a&b=c#d")?.absoluteString,
                       "https://cardsrelay.com/order-help?orderId=a%26b%3Dc%23d")
    }

    func testWithNothingStoredThePurchaseIsTheWalletsThatOpenedTheScreen() async throws {
        isDateSlow = false
        let screen = makeScreen()
        context.value = CardsRelayCallContext(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        screen.appear()
        try await settle()
        XCTAssertEqual(orders.calls, [], "asked under the wallet switched to")
    }

    func testAStoreThatCannotBeReadDecidesNoOwnerOfThePurchase() async throws {
        try await saveOrder()
        try db.run("ALTER TABLE cardsrelay_orders RENAME TO hidden_orders")
        context.value = CardsRelayCallContext(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        let db = db!
        var made: [CardsRelayOrderWatch.Purchase] = []
        let screen = CardsRelayCardScreen(
            payment: payment, store: store, callContext: context,
            // One retry, after the store can be read again.
            sleep: { _ in
                if (try? db.run("ALTER TABLE hidden_orders RENAME TO cardsrelay_orders")) == nil {
                    try? await Task.sleep(for: .seconds(3600))
                }
            },
            log: { [unowned self] line in MainActor.assumeIsolated { lines.append(line) } },
            makeWatch: { [unowned self] purchase in
                made.append(purchase)
                return CardsRelayOrderWatch(purchase: purchase, orders: orders, store: store,
                                            refundWallet: refundWallet, wait: wait, callContext: context,
                                            log: { _ in })
            })
        screen.appear()
        try await settle()
        XCTAssertEqual(made.map(\.walletId), [wallet], "the saved order's wallet, not the active one")
        XCTAssertEqual(lines.filter { $0.contains("storeNotRead") }.count, 1)
    }

    func testAStoreThatCannotBeReadStillSaysTheCardIsOnItsWay() async throws {
        try db.run("DROP TABLE cardsrelay_order_reads")
        let screen = makeScreen()
        try await settle()
        XCTAssertEqual(screen.state.message?.title, "This purchase can't be shown right now")
        XCTAssertFalse(try XCTUnwrap(screen.state.message).lines.joined().contains("on its way"))
    }

    func testTheCashierIsAskedForWhatTheCardCarries() throws {
        func content(number: String? = nil, pin: String? = nil, barcode: String? = nil) -> CardsRelayCardContent {
            CardsRelayCardContent(CardsRelayStoredCard(redeemType: nil, number: number, pin: pin, barcodeValue: barcode,
                                                       barcodeFormat: "code128", redeemUrl: nil,
                                                       redeemUrlChallenge: nil))
        }
        XCTAssertNil(content(number: "1", pin: "2").cashierInstruction, "the usual text for a number and a PIN")
        let barcodeAndPin = try XCTUnwrap(content(pin: "2", barcode: "123").cashierInstruction)
        XCTAssertTrue(barcodeAndPin.hasSuffix("show the barcode and share the pin."))
        XCTAssertFalse(barcodeAndPin.contains("card number"))
        XCTAssertTrue(try XCTUnwrap(content(number: "1").cashierInstruction).hasSuffix("share the card number."))
        XCTAssertTrue(try XCTUnwrap(content(barcode: "123").cashierInstruction).hasSuffix("show the barcode."))
        XCTAssertFalse(try XCTUnwrap(content(number: "1").cashierInstruction).contains("pin"))
    }

    func testNothingIsSaidBeforeTheStoredReadWasLookedAt() {
        XCTAssertNil(CardsRelayCardState().message)
    }

    func testTheRefundedAmountIsFormattedAndOnlyWhenItIsANumber() {
        var state = CardsRelayCardState(order: .refunded, refundAmount: "0.50000000")
        XCTAssertEqual(state.shownRefundAmount, Decimal(string: "0.5")!.formatted())
        state.refundAmount = "0.00000001"
        XCTAssertEqual(state.shownRefundAmount,
                       Decimal(string: "0.00000001")!.formatted(.number.precision(.fractionLength(8))))
        state.refundAmount = "half a coin"
        XCTAssertNil(state.shownRefundAmount)
    }

    func testAnotherWalletsSignInEmailIsNotInTheDraft() async throws {
        try await saveOrder()
        let screen = makeScreen()
        try await settle()
        context.value = CardsRelayCallContext(walletId: Data(repeating: 0xB2, count: 32), network: .testnet)
        let isOpened = await screen.contactSupport(merchant: "Mock", amount: 25)
        XCTAssertTrue(isOpened)
        XCTAssertFalse(try XCTUnwrap(opened.first?.absoluteString.removingPercentEncoding)
            .contains("reader@example.com"))
    }

    /// The height of the info card with one received card, at the width of a 375 pt phone.
    private func cardHeight(number: String, width: CGFloat = 335) -> CGFloat {
        let card = CardsRelayStoredCard(.fixture(number: number, barcodeValue: nil))
        let view = GiftCardDetailsInfoCard(
            formattedPrice: "$25.00", card: nil, isLoadingCardDetails: false, hasBeenPollingForLongTime: false,
            loadingError: nil, cardsRelay: CardsRelayCardState(cards: [card]), onRedeemLink: { _ in },
            onCopy: { _ in })
        return UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 2000)).height
    }

    func testTwoNumbersThatFitOneLineTakeTheSameHeight() {
        for width: CGFloat in [335, 362] {
            for number in ["TEST-C6C0-60F6-D644", "TEST-B498-79F0-F88B", "TEST-30D4-34FC-4B83"] {
                XCTAssertEqual(cardHeight(number: number, width: width), cardHeight(number: "1234", width: width),
                               "\(number) at \(width)")
            }
        }
    }

    func testAValueReadToACashierIsShownWhole() {
        XCTAssertGreaterThan(cardHeight(number: String(repeating: "1234567890", count: 8)),
                             cardHeight(number: "1234"))
    }

    func testNothingIsCheckedWhileTheScreenIsClosedOrTheAppInTheBackground() async throws {
        try await saveOrder()
        let screen = makeScreen()
        try await settle()
        XCTAssertEqual(orders.calls.count, 0, "not opened")

        screen.appear()
        try await settle(until: { orders.calls.count >= 1 })
        XCTAssertEqual(orders.calls.count, 1, "at once on opening")

        screen.setAppActive(false)
        try await settle()
        screen.setAppActive(true)
        try await settle(until: { orders.calls.count >= 2 })
        XCTAssertEqual(orders.calls.count, 2, "one at once on return")

        screen.disappear()
        screen.setAppActive(false)
        screen.setAppActive(true)
        try await settle()
        XCTAssertEqual(orders.calls.count, 2, "closed")

        screen.appear()
        try await settle(until: { orders.calls.count >= 3 })
        XCTAssertEqual(orders.calls.count, 3, "back from the transaction details")
    }

    func testACardThatArrivesIsShownAndEndsTheWait() async throws {
        try await saveOrder()
        orders.answers = [.success(.fixture(status: .fulfilled, cards: [.fixture()]))]
        let screen = makeScreen()
        screen.appear()
        try await settle()
        XCTAssertEqual(screen.state.cards.map(\.number), ["1111-2222"])
        XCTAssertNil(screen.state.order)
    }

    func testAStoredCardIsShownAndNotAskedAbout() async throws {
        try await record(.fixture(status: .fulfilled, cards: [.fixture()]))
        let screen = makeScreen()
        screen.appear()
        try await settle()
        XCTAssertEqual(screen.state.cards.count, 1)
        XCTAssertEqual(orders.calls, [])
    }

    func testNoSessionIsSaidOverTheLastState() async throws {
        try await record(.fixture(status: .rejected, reason: .refundPending))
        orders.answers = [.failure(.noSession)]
        let screen = makeScreen()
        screen.appear()
        try await settle()
        XCTAssertEqual(screen.state.notice, .signInRequired)
        XCTAssertEqual(screen.state.order, .refundPending)
    }

    func testAnotherAccountIsSaid() async throws {
        try await saveOrder()
        orders.answers = [.failure(.orderNotFound)]
        let screen = makeScreen()
        screen.appear()
        try await settle()
        XCTAssertEqual(screen.state.notice, .otherAccount)
    }

    func testAPaymentFromLongAgoIsTakingLongerAtOnce() async throws {
        try await saveOrder()
        time.now += 3600
        let screen = makeScreen()
        try await settle()
        XCTAssertEqual(screen.state.order, .waiting)
        XCTAssertTrue(screen.state.isTakingLonger)
    }

    func testWithNoSavedOrderTheTransactionsTimeCounts() async throws {
        transactionDate = time.now.addingTimeInterval(-31)
        let screen = makeScreen()
        screen.appear()
        try await settle()
        XCTAssertTrue(screen.state.isTakingLonger)
        XCTAssertEqual(orders.calls, [.byPayment(CardsRelayTransactionId.text(of: payment))])
    }

    func testRefundFactsAreShownForARefundedOrderOnly() async throws {
        let refund = CardsRelayRefund.fixture(txId: "abc", amount: "0.25")
        try await record(.fixture(status: .rejected, reason: .refundPending, refund: refund))
        var screen = makeScreen()
        try await settle()
        XCTAssertNil(screen.state.refundAmount)

        try await record(.fixture(status: .rejected, reason: .refunded))
        screen = makeScreen()
        try await settle()
        XCTAssertEqual(screen.state.refundAmount, "0.25")
        XCTAssertEqual(screen.state.refundTxId, "abc")
    }

    // MARK: - The message block

    private let signIn = "Sign in to CardsRelay on the merchant's screen to see your card."

    private func lines(_ state: CardsRelayCardState) -> [String] {
        state.message.map { [$0.title] + $0.lines } ?? []
    }

    func testTheMessageIsTheOrderStatesTitleAndSecondLine() {
        XCTAssertEqual(lines(.init(order: .waiting)), ["Your gift card is on its way"])
        XCTAssertEqual(lines(.init(order: .waiting, isTakingLonger: true)),
                       ["Your gift card is on its way", "This is taking longer than usual."])
        XCTAssertEqual(lines(.init()), [], "before the stored read was looked at")
        XCTAssertEqual(lines(.init(order: .refunded)),
                       ["Payment returned", "Your payment was returned to this wallet."])
    }

    func testSignInIsAskedUnderTheLastKnownState() {
        XCTAssertEqual(lines(.init(order: .waiting, notice: .signInRequired)),
                       ["Your gift card is on its way", signIn])
        XCTAssertEqual(lines(.init(order: .refundPending, notice: .signInRequired)),
                       ["A refund is on its way", "Your payment is being returned to this wallet.", signIn])
    }

    func testAnotherAccountHidesTheState() {
        XCTAssertEqual(lines(.init(order: .cancelled, notice: .otherAccount)),
                       ["This account doesn't have this purchase", "Sign in with the email you bought it with."])
    }

    func testThereIsNoMessageOnceTheCardIsThere() {
        let card = CardsRelayStoredCard(CardsRelayCard.fixture())
        XCTAssertNil(CardsRelayCardState(cards: [card]).message)
    }

    func testAnotherAccountShowsNoRefundFacts() {
        let state = CardsRelayCardState(order: .refunded, notice: .otherAccount, refundAmount: "1", refundTxId: "ab")
        XCTAssertNil(state.shownRefundAmount)
        XCTAssertNil(state.shownRefundTxId)
        XCTAssertEqual(CardsRelayCardState(order: .refunded, refundAmount: "1").shownRefundAmount, "1")
    }

    // MARK: - A received card

    private func content(number: String? = "1111", pin: String? = "22", barcodeValue: String? = nil,
                         barcodeFormat: String? = nil, redeemUrl: String? = nil, challenge: String? = nil)
        -> CardsRelayCardContent {
        CardsRelayCardContent(CardsRelayStoredCard(redeemType: nil, number: number, pin: pin,
                                                   barcodeValue: barcodeValue, barcodeFormat: barcodeFormat,
                                                   redeemUrl: redeemUrl, redeemUrlChallenge: challenge))
    }

    func testADrawableBarcodeIsAPictureAndAQRCodeIsSquare() {
        guard case .picture(_, let isWide) = content(barcodeValue: "1234", barcodeFormat: "code128").barcode,
              case .picture(_, let isQRWide) = content(barcodeValue: "1234", barcodeFormat: "qr").barcode else {
            return XCTFail("no picture")
        }
        XCTAssertTrue(isWide)
        XCTAssertFalse(isQRWide)
    }

    func testAValueThatCannotBeDrawnIsShownAsText() {
        for format in [nil, "aztec", "ean13"] {
            XCTAssertEqual(content(barcodeValue: "1234", barcodeFormat: format).barcode, .text("1234"),
                           format ?? "-")
        }
    }

    func testWithNoBarcodeValueThereIsNoBarcodePlace() {
        XCTAssertNil(content().barcode)
        XCTAssertNil(content(barcodeValue: "", barcodeFormat: "qr").barcode)
    }

    func testOnlyASecureLinkThatNamesASiteIsOpened() {
        XCTAssertEqual(content(redeemUrl: "https://mock.example/r?a=1").link,
                       URL(string: "https://mock.example/r?a=1").map { .open($0) })
        XCTAssertEqual(content(redeemUrl: "HTTPS://mock.example").link,
                       URL(string: "HTTPS://mock.example").map { .open($0) })
        for unsafe in ["http://mock.example", "https://", "https:mock", "dash://pay", "javascript:alert(1)",
                       "mock.example/r", "file:///etc"] {
            XCTAssertEqual(content(redeemUrl: unsafe).link, .text(unsafe), unsafe)
        }
        XCTAssertNil(content(redeemUrl: "").link)
        XCTAssertNil(content().link)
    }

    func testCashierInstructionsNeedANumberOrABarcodeAndNoLink() {
        XCTAssertTrue(content().showsCashierInstructions)
        XCTAssertTrue(content(number: nil, barcodeValue: "1").showsCashierInstructions)
        XCTAssertFalse(content(number: nil, pin: "1").showsCashierInstructions)
        XCTAssertFalse(content(redeemUrl: "https://mock.example").showsCashierInstructions)
    }

    func testTheRedeemChallengeIsTheReceivedCardsChallenge() {
        func state(_ challenge: String?) -> CardsRelayCardState {
            CardsRelayCardState(cards: [CardsRelayStoredCard(redeemType: nil, number: nil, pin: nil, barcodeValue: nil,
                                                             barcodeFormat: nil, redeemUrl: "https://mock.example",
                                                             redeemUrlChallenge: challenge)])
        }
        XCTAssertEqual(state("abc-123").redeemChallenge, "abc-123")
        XCTAssertNil(state("").redeemChallenge)
        XCTAssertNil(state(nil).redeemChallenge)
        XCTAssertNil(CardsRelayCardState(order: .waiting).redeemChallenge)
    }

    func testEmptyFieldsAreLeftOut() {
        let content = content(number: "", pin: "", challenge: "")
        XCTAssertNil(content.number)
        XCTAssertNil(content.pin)
        XCTAssertNil(content.challenge)
    }

    // MARK: - Contact Support

    private var opened: [URL] = []
    private var canOpen = true

    /// The draft's body as the mail app would get it, after the screen's checks ran.
    private func draftBody() async throws -> String {
        let screen = makeScreen()
        screen.appear()
        try await settle()
        let isOpened = await screen.contactSupport(merchant: "Mock Fail", amount: 25)
        XCTAssertEqual(isOpened, canOpen)
        let url = try XCTUnwrap(opened.last)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        return try XCTUnwrap(items?.first { $0.name == "body" }?.value)
    }

    private func assertHolds(_ body: String, _ lines: [String], line: UInt = #line) {
        for text in lines {
            XCTAssertTrue(body.components(separatedBy: "\n").contains(text), "\(text) in \(body)", line: line)
        }
    }

    func testTheDraftDescribesTheOrderItsStateAndTheAccount() async throws {
        try await saveOrder()
        orders.answers = [.success(.fixture(status: .rejected, reason: .underpaid))]
        assertHolds(try await draftBody(), [
            "Merchant: Mock Fail", "Amount: 25 USD", "Order id: order-1",
            "Payment transaction: \(CardsRelayTransactionId.text(of: payment))", "Order state: rejected",
            "Error code: UNDERPAID", "CardsRelay sign-in email: reader@example.com",
        ])
    }

    func testWithNoRejectionTheCodeIsTheLastFailedChecks() async throws {
        orders.answers = [.failure(.serviceUnavailable)]
        let body = try await draftBody()
        assertHolds(body, ["Order id: unknown", "Order state: unknown",
                           "Error code: \(try XCTUnwrap(CardsRelayError.serviceUnavailable.wireCode))"])
    }

    func testAnotherAccountsDraftNamesTheOrderButNotItsState() async throws {
        try await saveOrder()
        try await record(.fixture(status: .rejected, reason: .cancelled))
        orders.answers = [.failure(.orderNotFound)]
        let body = try await draftBody()
        assertHolds(body, ["Order id: order-1", "Order state: unknown",
                           "Error code: \(try XCTUnwrap(CardsRelayError.orderNotFound.wireCode))"])
        XCTAssertFalse(body.contains("CANCELLED"))
    }

    func testTheDraftOfAReceivedCardHoldsNothingOfIt() async throws {
        try await record(.fixture(status: .fulfilled, cards: [.fixture()]))
        let body = try await draftBody()
        for secret in ["1111-2222", "0000", "1111222233334444", CardsRelaySavedOrder.fixtureRefundAddress] {
            XCTAssertFalse(body.contains(secret), secret)
        }
    }

    func testADeviceThatCannotOpenADraftIsSaid() async throws {
        canOpen = false
        _ = try await draftBody()
    }

    // MARK: - In the gift card details

    private final class Details: GiftCardDetailsViewModel {
        override func fetchCTXGiftCardInfo() async {}
        override func fetchPiggyCardsGiftCardInfo() async {}
    }

    private var isAppActive = true

    private func details(provider: String, made: @escaping () -> Void) async throws -> Details {
        let db = db!
        let dao = GiftCardsDAOImpl(connection: { db })
        await dao.create(dto: GiftCard(txId: payment, merchantName: "Mock", merchantUrl: nil, price: 25,
                                       note: nil, provider: provider))
        let details = Details(txId: payment, shouldLoadTransaction: false, giftCardsDAO: dao,
                              cardsRelayScreen: { [unowned self] _, _ in
                                  made()
                                  return makeScreen()
                              },
                              appIsActive: { [unowned self] in isAppActive })
        details.startObserving()
        try await settle()
        return details
    }

    func testAnInactiveAppStartsNoCheckEvenIfTheBranchIsMadeAfterTheEvent() async throws {
        try await saveOrder()
        isAppActive = false
        let details = try await details(provider: "CardsRelay") {}
        details.cardViewAppeared()
        try await settle()
        XCTAssertEqual(orders.calls, [])
        // The app became active before the view listened for it: appearing again reads the state.
        isAppActive = true
        details.cardViewDisappeared()
        details.cardViewAppeared()
        try await settle(until: { orders.calls.count >= 1 })
        XCTAssertEqual(orders.calls.count, 1)
        details.cardViewDisappeared()
        details.stopObserving()
    }

    func testTheDetailsOfACardsRelayPurchaseShowItsOrderAndCheckWhileTheCardViewIsShown() async throws {
        try await saveOrder()
        orders.answers = [.success(.fixture(status: .rejected, reason: .underpaid))]
        let details = try await details(provider: "CardsRelay") {}
        XCTAssertEqual(details.uiState.cardsRelay?.order, .waiting)
        XCTAssertEqual(orders.calls.count, 0)
        details.cardViewAppeared()
        try await settle()
        XCTAssertEqual(details.uiState.cardsRelay?.order, .underpaid)
        XCTAssertTrue(details.uiState.isOnItsWay)
        details.cardViewDisappeared()
        details.stopObserving()
    }

    func testTheSupportAddressIsShownOnlyWhileTheCardViewIs() async throws {
        try await saveOrder()
        canOpen = false
        let details = try await details(provider: "CardsRelay") {}
        details.cardViewAppeared()
        await details.contactCardsRelaySupport()
        XCTAssertTrue(details.showsSupportAddress)

        details.cardViewDisappeared()
        XCTAssertFalse(details.showsSupportAddress, "left with the card view")

        await details.contactCardsRelaySupport()
        XCTAssertFalse(details.showsSupportAddress, "a late answer shows nothing over another screen")

        details.cardViewAppeared()
        await details.contactCardsRelaySupport()
        XCTAssertTrue(details.showsSupportAddress)
        canOpen = true
        await details.contactCardsRelaySupport()
        XCTAssertTrue(details.showsSupportAddress, "a second tap that opens a draft leaves the dialog")
        details.stopObserving()
    }

    func testACardViewShownBeforeThePurchaseWasReadStillChecks() async throws {
        try await saveOrder()
        let db = db!
        let dao = GiftCardsDAOImpl(connection: { db })
        await dao.create(dto: GiftCard(txId: payment, merchantName: "Mock", merchantUrl: nil, price: 25,
                                       note: nil, provider: "CardsRelay"))
        let details = Details(txId: payment, shouldLoadTransaction: false, giftCardsDAO: dao,
                              cardsRelayScreen: { [unowned self] _, _ in makeScreen() })
        details.cardViewAppeared()
        details.startObserving()
        try await settle(until: { orders.calls.count >= 1 })
        XCTAssertEqual(orders.calls.count, 1)
        details.cardViewDisappeared()
        details.stopObserving()
    }

    func testCTXAndPiggyCardsPurchasesHaveNoCardsRelayBranch() async throws {
        for provider in ["CTX", "PiggyCards"] {
            var made = 0
            let details = try await details(provider: provider) { made += 1 }
            details.cardViewAppeared()
            try await settle()
            XCTAssertNil(details.uiState.cardsRelay)
            XCTAssertEqual(made, 0)
            details.stopObserving()
        }
        XCTAssertEqual(orders.calls, [])
    }
}
