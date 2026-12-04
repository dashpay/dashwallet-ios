//
//  SendRequestHandoffTests.swift
//  DashWalletTests
//
//  A payment request whose amount the payer settles in the Send flow: what the
//  classic payment processor hands over, and how the flow holds Continue while
//  a Core payment from it is open.
//

import Combine
import XCTest
@testable import dashpay

final class SendRequestHandoffTests: XCTestCase {

    private final class Delegate: NSObject, PaymentControllerDelegate {
        var requested: [PaymentIntent] = []

        func paymentController(_ controller: PaymentController, needsAmountFor intent: PaymentIntent) {
            requested.append(intent)
        }

        func paymentControllerDidFinishTransaction(_ controller: PaymentController, txidWire: Data) { }
        func paymentControllerDidCancelTransaction(_ controller: PaymentController) { }
        func paymentControllerDidFailTransaction(_ controller: PaymentController) { }
    }

    private func currentNetworkAddress() throws -> String {
        try XCTUnwrap(["yeRZBWYfeNE4yVUHV4ZLs83Ppn9aMRH57A", "XrUv3aniSvZEKx2VoFe5fTqFfYL5JYFkbg"]
            .first { ParsedPaymentURI.parse(paymentString: $0).isAddressValidForCurrentNetwork })
    }

    // MARK: - Handoff

    /// A link another app opened keeps its amount, label, message and callback through the handoff.
    func testALinkHandsOverItsAmountAndRequestDetails() throws {
        let address = try currentNetworkAddress()
        let link = "dash:\(address)?amount=0.001&label=Shop&message=Thanks&sender=ctx"
        let input = DWPaymentInputBuilder().paymentInput(with: try XCTUnwrap(URL(string: link)))
        XCTAssertEqual(input.source, .deepLink)

        let controller = PaymentController()
        let delegate = Delegate()
        controller.delegate = delegate
        controller.performPayment(with: input)

        let intent = try XCTUnwrap(delegate.requested.first)
        XCTAssertEqual(delegate.requested.count, 1)
        XCTAssertEqual(intent.address, address)
        XCTAssertEqual(intent.amount, 100_000)
        XCTAssertEqual(intent.label, "Shop")
        XCTAssertEqual(intent.message, "Thanks")
        XCTAssertEqual(intent.callbackScheme, "ctx")
        XCTAssertFalse(controller.attempt.isInProgress, "the payment moved to the Send flow")
    }

    /// A scanned invoice (Home's scanner) keeps its amount; a scan calls nobody back.
    func testAScannedInvoiceHandsOverItsAmount() throws {
        let address = try currentNetworkAddress()
        var scanned: DWPaymentInput?
        DWPaymentInputBuilder().payFirst(from: ["dash:\(address)?amount=0.25&sender=ctx"], source: .scanQR) {
            scanned = $0
        }

        let controller = PaymentController()
        let delegate = Delegate()
        controller.delegate = delegate
        controller.performPayment(with: try XCTUnwrap(scanned))

        let intent = try XCTUnwrap(delegate.requested.first)
        XCTAssertEqual(intent.address, address)
        XCTAssertEqual(intent.amount, 25_000_000)
        XCTAssertNil(intent.callbackScheme)
    }

    /// An address without an amount is asked for one, starting from zero.
    func testABareLinkAsksForTheAmount() throws {
        let address = try currentNetworkAddress()
        let input = DWPaymentInputBuilder().paymentInput(with: try XCTUnwrap(URL(string: "dash:\(address)")))

        let controller = PaymentController()
        let delegate = Delegate()
        controller.delegate = delegate
        controller.performPayment(with: input)

        XCTAssertEqual(delegate.requested.first?.address, address)
        XCTAssertEqual(delegate.requested.first?.amount, 0)
    }

    // MARK: - PaymentAttempt

    func testAnAttemptIsOpenUntilItsOutcomeIsKnown() {
        var attempt = PaymentAttempt()
        XCTAssertFalse(attempt.isInProgress)

        attempt.start()
        XCTAssertTrue(attempt.isInProgress)

        attempt.finish()
        XCTAssertFalse(attempt.isInProgress)
        XCTAssertFalse(attempt.hasUnknownOutcome(for: "a"))
    }

    func testAnUnknownOutcomeOutlivesLaterPayments() {
        var attempt = PaymentAttempt()
        attempt.start()
        attempt.finishWithUnknownOutcome(address: "a")
        XCTAssertFalse(attempt.isInProgress)
        XCTAssertTrue(attempt.hasUnknownOutcome(for: "a"))

        // A payment to someone else, then its own outcome, does not clear it.
        attempt.start()
        attempt.finish()
        XCTAssertTrue(attempt.hasUnknownOutcome(for: "a"))
        XCTAssertFalse(attempt.hasUnknownOutcome(for: "b"))
    }

    // MARK: - Amount step

    @MainActor
    func testTheAmountStepHoldsContinueWhileACorePaymentIsOpen() throws {
        let address = try currentNetworkAddress()
        let viewModel = SendViewModel()
        viewModel.addressText = address
        viewModel.amountText = "0.001"
        XCTAssertEqual(viewModel.route, .coreToCore)

        let attempts = PassthroughSubject<PaymentAttempt, Never>()
        viewModel.track(coreSendAttempts: attempts.eraseToAnyPublisher())

        var attempt = PaymentAttempt()
        attempt.start()
        attempts.send(attempt)
        XCTAssertTrue(viewModel.isCoreSendInProgress, "read in the same turn the payment started")
        XCTAssertFalse(viewModel.canContinue)

        attempt.finishWithUnknownOutcome(address: address)
        attempts.send(attempt)
        XCTAssertFalse(viewModel.isCoreSendInProgress)
        XCTAssertTrue(viewModel.coreSendOutcomeIsUnknown)
        XCTAssertFalse(viewModel.canContinue)
        XCTAssertEqual(viewModel.amountValidationMessage, SendViewModel.unknownSendOutcomeMessage)

        // Another recipient is a different payment.
        viewModel.addressText = ""
        XCTAssertFalse(viewModel.coreSendOutcomeIsUnknown)
    }
}
