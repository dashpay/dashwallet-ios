//
//  SendHandOffAmountMessageTests.swift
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
//

import Combine
import XCTest
@testable import dashpay

/// Once a send of the form has gone out, the form can still be on screen (a
/// sheet over it closing, the success screen not open yet) while that send
/// spends the balance the amount was checked against. The amount is not judged
/// against that balance then, or the form says the balance is short for a
/// payment that is going through. The hand-off ends when the send is known to
/// have sent nothing, when the entry changes, and when the host keeps the form
/// for a new send. Each test starts from an amount the balance does not cover,
/// so the shortfall message is there to be hidden.
@MainActor
final class SendHandOffAmountMessageTests: XCTestCase {

    // MARK: Internal Transfer

    private func transferStep() -> InternalTransferViewModel {
        let model = InternalTransferViewModel.makeForPreview(
            source: .core, target: .platform, amountText: "5", coreDuffs: 100_000_000)
        XCTAssertNotNil(model.amountValidationMessage, "precondition: 5 DASH from 1 DASH is short")
        return model
    }

    func testAHandedOffTransferHidesTheShortfall() {
        let model = transferStep()

        model.transferWasHandedOff()

        XCTAssertNil(model.amountValidationMessage)
    }

    func testANewTransferAmountJudgesTheAmountAgain() {
        let model = transferStep()
        model.transferWasHandedOff()

        model.amountText = "6"

        XCTAssertFalse(model.isTransferHandedOff)
        XCTAssertNotNil(model.amountValidationMessage)
    }

    func testANewTransferRouteJudgesTheAmountAgain() {
        let model = transferStep()
        model.transferWasHandedOff()

        model.selectStandaloneTarget(.shielded)

        XCTAssertFalse(model.isTransferHandedOff)
    }

    private typealias Settlement = InternalTransferRunner.Settlement

    /// The runner's `lastSettlement`, driven by the test.
    private func handOff(_ model: InternalTransferViewModel) -> CurrentValueSubject<Settlement?, Never> {
        let settlement = CurrentValueSubject<Settlement?, Never>(nil)
        model.transferWasHandedOff(settlement: settlement.eraseToAnyPublisher())
        return settlement
    }

    func testAKeptFormClearsTheAmountAtTheHandOffAndEndsItWhenTheTransferMayHaveSent() {
        let model = transferStep()
        let settlement = handOff(model)

        model.keepFormAfterHandOff()
        XCTAssertEqual(model.amountText, "0", "not offered again while the transfer runs")
        XCTAssertTrue(model.isTransferHandedOff)

        settlement.send(.mayHaveSent)

        XCTAssertEqual(model.amountText, "0")
        XCTAssertFalse(model.isTransferHandedOff)
    }

    func testAKeptFormClearsTheAmountOfATransferThatSettledBeforeTheSheetClosed() {
        let model = transferStep()
        let settlement = handOff(model)
        settlement.send(.mayHaveSent)

        model.keepFormAfterHandOff()

        XCTAssertEqual(model.amountText, "0")
        XCTAssertFalse(model.isTransferHandedOff)
    }

    func testAKeptFormGetsTheAmountOfATransferThatSentNothingBack() {
        let model = transferStep()
        let settlement = handOff(model)
        model.keepFormAfterHandOff()

        settlement.send(.sentNothing)

        XCTAssertEqual(model.amountText, "5")
        XCTAssertFalse(model.isTransferHandedOff)
        XCTAssertNotNil(model.amountValidationMessage)
    }

    func testAKeptFormDoesNotGiveBackAMaxAmount() {
        let model = InternalTransferViewModel.makeForPreview(
            source: .platform, target: .core, identitySource: true)
        model.fillMaxFromWallet()
        XCTAssertNotEqual(model.amountText, "0", "precondition: Max filled an amount")
        let settlement = handOff(model)
        model.keepFormAfterHandOff()

        settlement.send(.sentNothing)

        XCTAssertEqual(model.amountText, "0")
        XCTAssertFalse(model.isTransferHandedOff)
    }

    func testAKeptFormDoesNotGiveTheAmountBackInAnotherUnit() {
        let model = transferStep()
        let settlement = handOff(model)
        model.keepFormAfterHandOff()
        model.unit = .fiat

        settlement.send(.sentNothing)

        XCTAssertEqual(model.amountText, "0")
        XCTAssertFalse(model.isTransferHandedOff)
    }

    func testAWalletSwitchDropsTheHandOffOfThePreviousWallet() {
        let model = transferStep()
        model.activeWalletContext = { ActiveWalletContext(walletId: Data([1]), network: .testnet) }
        let settlement = handOff(model)
        model.keepFormAfterHandOff()

        model.activeWalletContext = { ActiveWalletContext(walletId: Data([2]), network: .testnet) }
        model.activeWalletDidChange()
        settlement.send(.sentNothing)

        XCTAssertFalse(model.isTransferHandedOff)
        XCTAssertEqual(model.amountText, "0")
    }

    /// The settlement can land before the form hears of the switch: the
    /// previous wallet's amount is still not given back.
    func testASettlementAfterAWalletSwitchGivesNoAmountBack() {
        let model = transferStep()
        model.activeWalletContext = { ActiveWalletContext(walletId: Data([1]), network: .testnet) }
        let settlement = handOff(model)
        model.keepFormAfterHandOff()

        model.activeWalletContext = { ActiveWalletContext(walletId: Data([1]), network: .mainnet) }
        settlement.send(.sentNothing)

        XCTAssertFalse(model.isTransferHandedOff)
        XCTAssertEqual(model.amountText, "0")
    }

    func testANetworkSwitchOfTheSameWalletDropsTheTransferHandOff() {
        let model = transferStep()
        model.activeWalletContext = { ActiveWalletContext(walletId: Data([1]), network: .testnet) }
        _ = handOff(model)

        model.activeWalletContext = { ActiveWalletContext(walletId: Data([1]), network: .mainnet) }
        model.activeWalletDidChange()

        XCTAssertFalse(model.isTransferHandedOff)
    }

    func testAUsersMaxOverTheClearedAmountIsNotUndoneByTheSettlement() {
        // An empty Core balance: Max fills "0", the cleared form's own text,
        // as a Max filled later does at first.
        let model = InternalTransferViewModel.makeForPreview(
            source: .core, target: .platform, amountText: "5", coreDuffs: 0)
        let settlement = handOff(model)
        model.keepFormAfterHandOff()

        model.fillMaxFromWallet()
        XCTAssertFalse(model.isTransferHandedOff)
        settlement.send(.sentNothing)

        XCTAssertEqual(model.amountText, "0")
    }

    func testTheUsersMaxEndsTheHandOffEvenWhenItWritesTheSameAmount() {
        let model = InternalTransferViewModel.makeForPreview(
            source: .platform, target: .core, identitySource: true)
        model.fillMaxFromWallet()
        _ = handOff(model)

        model.fillMaxFromWallet()

        XCTAssertFalse(model.isTransferHandedOff)
    }

    func testATransferThatSentNothingBeforeTheSheetClosedKeepsItsAmount() {
        let model = transferStep()
        let settlement = handOff(model)
        settlement.send(.sentNothing)

        model.keepFormAfterHandOff()

        XCTAssertEqual(model.amountText, "5")
        XCTAssertFalse(model.isTransferHandedOff)
    }

    func testALeavingFormStaysQuietAfterATransferThatMayHaveSent() {
        let model = transferStep()
        let settlement = handOff(model)

        settlement.send(.mayHaveSent)

        XCTAssertEqual(model.amountText, "5")
        XCTAssertTrue(model.isTransferHandedOff)
        XCTAssertNil(model.amountValidationMessage)
    }

    func testALateOutcomeDoesNotOverwriteANewerEdit() {
        for outcome in [Settlement.sentNothing, .mayHaveSent] {
            let model = transferStep()
            let settlement = handOff(model)
            model.keepFormAfterHandOff()
            model.amountText = "6"
            XCTAssertFalse(model.isTransferHandedOff)

            settlement.send(outcome)

            XCTAssertEqual(model.amountText, "6", "\(outcome)")
        }
    }

    func testAKeptFormKeepsTheAmountOfARefusedTransfer() {
        let model = transferStep()

        model.keepFormAfterHandOff()

        XCTAssertEqual(model.amountText, "5")
    }

    func testTheSameAmountWrittenAgainKeepsTheHandOff() {
        let model = transferStep()
        _ = handOff(model)

        model.amountText = "5"

        XCTAssertTrue(model.isTransferHandedOff)
    }

    func testTheUsersMaxEndsTheHandOffAndALateOutcomeKeepsIt() {
        let model = InternalTransferViewModel.makeForPreview(
            source: .platform, target: .core, identitySource: true, amountText: "0.1")
        let settlement = handOff(model)
        model.keepFormAfterHandOff()

        model.fillMaxFromWallet()
        let max = model.amountText
        XCTAssertNotEqual(max, "0", "precondition: Max filled an amount")
        XCTAssertFalse(model.isTransferHandedOff)

        settlement.send(.mayHaveSent)
        XCTAssertEqual(model.amountText, max)
    }

    func testOnlyARefusalBeforeAnySpendIsATransferThatSentNothing() {
        typealias Runner = InternalTransferRunner
        XCTAssertNil(Runner.settlement(of: .inFlight, refusedBeforeSpending: false))
        XCTAssertEqual(Runner.settlement(of: .idle, refusedBeforeSpending: false), .sentNothing)
        XCTAssertEqual(Runner.settlement(of: .success, refusedBeforeSpending: false), .mayHaveSent)
        XCTAssertEqual(Runner.settlement(of: .submittedUnconfirmed, refusedBeforeSpending: false), .mayHaveSent)
        XCTAssertEqual(Runner.settlement(of: .failed("x"), refusedBeforeSpending: false), .mayHaveSent)
        XCTAssertEqual(Runner.settlement(of: .failed("x"), refusedBeforeSpending: true), .sentNothing)
    }

    func testTheSendSheetClosesAsASendUnlessItsFailureProvedNothingWasSent() {
        typealias Sheet = SendConfirmSheet
        for phase: ShieldedTransferCoordinator.Phase in [.success, .submittedUnconfirmed] {
            XCTAssertTrue(Sheet.leavesAsSent(phase, failureSentNothing: true), "\(phase)")
        }
        XCTAssertTrue(Sheet.leavesAsSent(.failed("x"), failureSentNothing: false))
        XCTAssertFalse(Sheet.leavesAsSent(.failed("x"), failureSentNothing: true))
        for phase: ShieldedTransferCoordinator.Phase in [.idle, .signing, .locking, .proving, .broadcasting] {
            XCTAssertFalse(Sheet.leavesAsSent(phase, failureSentNothing: false), "\(phase)")
        }
    }

    /// A failure that may have sent says so, whatever its own text claims,
    /// also next to a Try again that resumes the payment's own lock.
    func testAFailureThatMayHaveSentSaysSo() {
        let own = "Nothing was sent. Review the transfer and confirm it again."
        XCTAssertEqual(SendConfirmSheet.failureText(own, sentNothing: true), own)
        XCTAssertEqual(SendConfirmSheet.failureText(own, sentNothing: false), PossibleSendText.message)
    }

    /// A host that keeps its Send form: a send that left as sent must not
    /// leave its recipient and amount ready to submit again.
    func testAKeptSendFormIsClearedWhenItsSendLeavesAsSent() {
        let landing = PaymentsLandingHostingController(activeTab: .send)
        let form = landing.embeddedSendViewModel
        form.addressText = "yTestAddress"
        form.amountText = "0.5"
        form.sendWasHandedOff()

        landing.finishSendFlow()

        XCTAssertEqual(form.amountText, "0")
        XCTAssertEqual(form.addressText, "")
        XCTAssertFalse(form.isSendHandedOff)
    }

    /// A payment that was not the form's (a scanned QR, NFC, a link) never
    /// handed the form off: its draft stays.
    func testAPaymentNotFromTheSendFormLeavesItsDraft() {
        let landing = PaymentsLandingHostingController(activeTab: .send)
        let form = landing.embeddedSendViewModel
        form.addressText = "yTestAddress"
        form.amountText = "0.5"

        landing.finishSendFlow()

        XCTAssertEqual(form.amountText, "0.5")
        XCTAssertEqual(form.addressText, "yTestAddress")
    }

    func testTheSendSheetOffersCombiningCoinsOnlyAfterAProvenNoSend() {
        let check = AssetLockInputLimit.Check(amountDuffs: 1_000, inputBudget: 100)
        XCTAssertEqual(SendConfirmSheet.consolidationCheck(check, failureSentNothing: true), check)
        XCTAssertNil(SendConfirmSheet.consolidationCheck(check, failureSentNothing: false),
                     "the combine reopens Confirm for a send that may have gone out")
    }

    func testAnIdentityWithdrawalWithNoWalletProvesNothingWasSent() async throws {
        try XCTSkipIf(SwiftDashSDKHost.shared.wallet != nil, "A loaded wallet would let the withdrawal go on")
        let executor = IdentityWithdrawViewModel()
        let succeeded = await executor.withdraw(identityId: Data([2]), amountCredits: 1_000, target: .platform)
        XCTAssertFalse(succeeded)
        XCTAssertNotNil(executor.errorMessage)
        XCTAssertTrue(executor.failureSentNothing)
    }

    // MARK: Internal Transfer confirm -> hand-off

    func testOnlyAStartedTransferIsHandedOff() {
        typealias Confirm = InternalTransferConfirmViewModel
        XCTAssertEqual(Confirm.result(of: .started), .handedOff)
        XCTAssertEqual(Confirm.result(of: .busy), .refused)
        XCTAssertEqual(Confirm.result(of: .walletReloading), .refused)
        XCTAssertEqual(Confirm.result(of: .notAuthorized), .staysOpen)
    }

    // MARK: L1 payment processor -> the amount step

    private final class DelegateSpy: NSObject, PaymentControllerDelegate {
        var failures = 0

        func paymentControllerDidFinishTransaction(_ controller: PaymentController, txidWire: Data) {}
        func paymentControllerDidCancelTransaction(_ controller: PaymentController) {}
        func paymentControllerDidFailTransaction(_ controller: PaymentController) { failures += 1 }
    }

    private final class AnchorProvider: NSObject, PaymentControllerPresentationContextProviding {
        let anchor = UIViewController()

        func presentationAnchorForPaymentController(
            _ controller: PaymentController
        ) -> PaymentControllerPresentationAnchor {
            anchor
        }
    }

    func testAProcessorRejectionWithNoErrorIsAFailureThatSentNothing() {
        let controller = PaymentController()
        let spy = DelegateSpy()
        controller.delegate = spy

        controller.paymentProcessor(controller.paymentProcessor, didFailWithError: nil, title: nil, message: nil)

        XCTAssertEqual(spy.failures, 1)
    }

    func testABroadcastWithAnUnknownOutcomeIsNotReportedAsSendingNothing() {
        let controller = PaymentController()
        let spy = DelegateSpy()
        let provider = AnchorProvider()
        controller.delegate = spy
        controller.presentationContextProvider = provider
        // The service's domain and code are file-private; the check below pins them.
        let unknown = NSError(domain: "org.dashfoundation.dash.wallet-send-service", code: 10)
        XCTAssertTrue(WalletSendService.isBroadcastUnknownError(unknown), "precondition: a broadcast-unknown error")

        controller.paymentProcessor(controller.paymentProcessor, didFailWithError: unknown, title: nil, message: nil)

        XCTAssertEqual(spy.failures, 0)
    }

    func testAPaymentNotFromTheSendFormDropsTheFormsLink() {
        let host = DWBasePayViewController()
        var states: [Bool] = []
        host.paymentSendingDidChange = { states.append($0) }

        host.performPay(to: URL(string: "dash:")!)

        XCTAssertNil(host.paymentSendingDidChange)
        XCTAssertEqual(states, [], "another payment never marks or ends the form's hand-off")
    }

    func testThePayControllerPassesTheProcessorsSendingStateOn() {
        let host = DWBasePayViewController()
        var states: [Bool] = []
        host.paymentSendingDidChange = { states.append($0) }
        let controller = PaymentController()

        for name in ["paymentControllerWillSendTransaction:",
                     "paymentControllerDidFailTransaction:",
                     "paymentControllerWillSendTransaction:",
                     "paymentControllerDidCancelTransaction:"] {
            _ = host.perform(NSSelectorFromString(name), with: controller)
        }

        // A failure keeps the link for a retry; a cancel ends the send and drops it.
        XCTAssertEqual(states, [true, false, true, false])
        XCTAssertNil(host.paymentSendingDidChange)
    }

    #if DASHPAY
    // MARK: Send (contact route; the test host has no wallet, so any amount is short)

    /// A recipient in a wallet of its own, so an outcome recorded for it
    /// reaches no other test.
    private static func paymentRecipient(idByte: UInt8) -> ContactPaymentRecipient {
        ContactPaymentRecipient(
            identityId: Data(repeating: idByte, count: 32), displayName: "c",
            walletId: Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
            ownerIdentityId: Data(repeating: 2, count: 32), network: .testnet)
    }

    private func contactStep(
        amount: String = "0.5", idByte: UInt8 = 0xaa, recipient: ContactPaymentRecipient? = nil
    ) -> SendViewModel {
        let contact = ContactItem.fixture(
            idByte: idByte, relationship: .established, createdAt: Date(timeIntervalSince1970: 0))
        let model = SendViewModel(contactLookup: { _ in contact })
        model.setContactRecipient(contact, paymentRecipient: recipient ?? Self.paymentRecipient(idByte: idByte))
        model.amountText = amount
        XCTAssertNotNil(model.amountValidationMessage, "precondition: the amount is short")
        return model
    }

    func testAHandedOffSendHidesTheShortfall() {
        let model = contactStep()

        model.sendWasHandedOff()

        XCTAssertTrue(model.isSendHandedOff)
        XCTAssertNil(model.amountValidationMessage)
    }

    func testAHandOffKeepsAMessageThatDoesNotJudgeTheBalance() {
        let model = contactStep(amount: "999999999999999")
        let tooLarge = model.amountValidationMessage

        model.sendWasHandedOff()

        XCTAssertEqual(model.amountValidationMessage, tooLarge)
    }

    func testANewAmountJudgesTheAmountAgain() {
        let model = contactStep()
        model.sendWasHandedOff()

        model.amountText = "0.6"

        XCTAssertFalse(model.isSendHandedOff)
        XCTAssertNotNil(model.amountValidationMessage)
    }

    func testTheSameSendAmountWrittenAgainKeepsTheHandOff() {
        let model = contactStep()
        model.sendWasHandedOff()

        model.amountText = "0.5"

        XCTAssertTrue(model.isSendHandedOff)
    }

    func testAWalletSwitchJudgesTheAmountAgain() {
        let model = contactStep()
        model.activeWalletContext = { ActiveWalletContext(walletId: Data([1]), network: .testnet) }
        model.sendWasHandedOff()

        model.activeWalletContext = { ActiveWalletContext(walletId: Data([1]), network: .testnet) }
        NotificationCenter.default.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(model.isSendHandedOff, "a rebind of the same wallet keeps the hand-off")

        model.activeWalletContext = { ActiveWalletContext(walletId: Data([2]), network: .testnet) }
        NotificationCenter.default.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertFalse(model.isSendHandedOff)
    }

    func testARebindOfTheSameWalletKeepsTheTransferHandOff() {
        let model = transferStep()
        model.activeWalletContext = { ActiveWalletContext(walletId: Data([1]), network: .testnet) }
        _ = handOff(model)

        model.activeWalletDidChange()

        XCTAssertTrue(model.isTransferHandedOff)
    }

    func testANewSourceJudgesTheAmountAgain() {
        let model = contactStep()
        model.sendWasHandedOff()

        model.source = .core

        XCTAssertFalse(model.isSendHandedOff)
        XCTAssertNotNil(model.amountValidationMessage)
    }

    func testAContactSendThatSendsNothingJudgesTheAmountAgain() async {
        let model = contactStep()

        let txid = await model.sendToContact()

        XCTAssertNil(txid)
        XCTAssertFalse(model.isSendHandedOff)
        XCTAssertNotNil(model.amountValidationMessage)
    }

    func testAContactSendWithAnUnknownOutcomeKeepsTheHandOff() async {
        let recipient = Self.paymentRecipient(idByte: 0x5d)
        WalletSendService.shared.unknownContactPaymentOutcomes
            .record(scope: .init(recipient), contactIdentityId: recipient.identityId)
        let model = contactStep(idByte: 0x5d, recipient: recipient)
        // The test host has no wallet to broadcast with: hand off as the
        // broadcast does.
        model.sendWasHandedOff()

        let txid = await model.sendToContact()

        XCTAssertNil(txid)
        XCTAssertTrue(model.isSendHandedOff, "the payment may have gone out")
    }

    func testAContactSendRefusedBeforeTheBroadcastIsNotHandedOff() async {
        // An earlier payment's unknown outcome does not make this one, which
        // never went out, a hand-off.
        let recipient = Self.paymentRecipient(idByte: 0x5e)
        WalletSendService.shared.unknownContactPaymentOutcomes
            .record(scope: .init(recipient), contactIdentityId: recipient.identityId)
        let model = contactStep(idByte: 0x5e, recipient: recipient)

        let txid = await model.sendToContact()

        XCTAssertNil(txid)
        XCTAssertFalse(model.isSendHandedOff)
    }

    func testANewSendOfAKeptFormJudgesTheAmountAgain() {
        let model = contactStep()
        model.sendWasHandedOff()

        model.endSendHandOff()

        XCTAssertNotNil(model.amountValidationMessage)
    }
    #endif
}
