//
//  Created by tkhp
//  Copyright © 2022 Dash Core Group. All rights reserved.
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
import UIKit

typealias PaymentControllerPresentationAnchor = UIViewController

// MARK: - AmountViewController

protocol AmountViewController where Self: BaseAmountViewController { }

// MARK: - PaymentControllerDelegate

@objc
protocol PaymentControllerDelegate: AnyObject {
    /// `txidWire` is the broadcast transaction's wire-order txid
    /// (`Transaction.txHashData` convention) — resolve via `TxDetailModel(txidWire:)`.
    func paymentControllerDidFinishTransaction(_ controller: PaymentController, txidWire: Data)
    func paymentControllerDidCancelTransaction(_ controller: PaymentController)
    func paymentControllerDidFailTransaction(_ controller: PaymentController)
    /// The input named a recipient and the payer still has to settle the
    /// amount — an address or a payment request scanned, pasted, read over
    /// NFC or opened from a `dash:` link. The delegate opens the Send flow
    /// prefilled with `intent.address` and `intent.amount` (0 when the request
    /// named none); this controller's part of the payment ends here.
    ///
    /// The intent also carries the request's label, message and callback
    /// scheme. A Core payment to `intent.address` made from that flow goes
    /// through `performPayment(with:amount:)` so they are kept.
    @objc optional func paymentController(_ controller: PaymentController, needsAmountFor intent: PaymentIntent)
}

// MARK: - PaymentAttempt

/// Where this controller's payments stand, for a screen that can start
/// another one while an earlier one is still open.
struct PaymentAttempt: Equatable {
    /// From the start of a payment until its outcome is known: the build and
    /// PIN, the confirmation, the broadcast.
    private(set) var isInProgress = false
    /// Recipients of payments whose broadcast came back with an unknown
    /// outcome. The payment may still go through, so another one to the same
    /// recipient must not be offered from this flow.
    private(set) var unknownOutcomeAddresses: Set<String> = []

    mutating func start() {
        isInProgress = true
    }

    /// The outcome is known: sent, failed, cancelled, or handed on.
    mutating func finish() {
        isInProgress = false
    }

    mutating func finishWithUnknownOutcome(address: String) {
        isInProgress = false
        unknownOutcomeAddresses.insert(address)
    }

    func hasUnknownOutcome(for address: String) -> Bool {
        unknownOutcomeAddresses.contains(address)
    }
}

// MARK: - PaymentControllerPresentationContextProviding

@objc
protocol PaymentControllerPresentationContextProviding: AnyObject {
    func presentationAnchorForPaymentController(_ controller: PaymentController) -> PaymentControllerPresentationAnchor
}

// MARK: - PaymentController

final class PaymentController: NSObject {
    @objc weak var delegate: PaymentControllerDelegate?
    @objc weak var presentationContextProvider: PaymentControllerPresentationContextProviding?

    /// Set on the lock screen: the balance stays hidden behind a prompt, and no payment counts
    /// the PIN or biometric given this session.
    @objc public var locksBalance = false {
        didSet { paymentProcessor.onLockScreen = locksBalance }
    }

    private(set) var paymentProcessor: DWPaymentProcessor
    private var fiatCurrency: String = App.fiatCurrency
    private weak var paymentOutput: DWPaymentOutput?
    private weak var confirmViewController: ConfirmPaymentViewController?
    /// The recipient of the payment on the confirmation, kept for its outcome:
    /// `paymentOutput` is weak and may be gone by the time the broadcast ends.
    private var confirmingAddress: String?

    /// See `PaymentAttempt`. Changes on the main thread, as the payment does.
    @Published private(set) var attempt = PaymentAttempt()

    static func shouldReenableSending(after error: NSError) -> Bool {
        !WalletSendService.isBroadcastUnknownError(error)
    }

    override init() {
        paymentProcessor = DWPaymentProcessor()

        super.init()

        paymentProcessor.delegate = self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc
    public func performPayment(with input: DWPaymentInput) {
        beginAttempt()
        paymentProcessor.reset()
        paymentProcessor.processPaymentInput(input)
    }

    /// Pay a request that came back through
    /// `paymentController(_:needsAmountFor:)`, with the amount the payer
    /// entered. Keeps the request's label and message on the confirmation and
    /// its callback scheme for a successful broadcast.
    @objc(performPaymentWithIntent:amount:)
    public func performPayment(with intent: PaymentIntent, amount: UInt64) {
        beginAttempt()
        paymentProcessor.processPaymentIntent(intent, amount: amount)
    }

    private func beginAttempt() {
        confirmingAddress = nil
        attempt.start()
    }
}

extension PaymentController {
    var presentationAnchor: PaymentControllerPresentationAnchor? {
        presentationContextProvider?.presentationAnchorForPaymentController(self)
    }

    private func showAlert(with title: String?, message: String?) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        let okAction = UIAlertAction(title: String(localized: "OK", comment: ""), style: .cancel)
        alert.addAction(okAction)
        show(modalController: alert)
    }

    /// A send's outcome can arrive after the screen it ran on is gone (the screen was closed or
    /// the wallet wiped while the send waited for the network). An alert — a refused or failed
    /// payment, which leaves nothing in the history — is then shown on whatever screen is on top.
    private func show(modalController: UIViewController) {
        // An anchor whose stack is no longer in a window cannot present. One covered by a pushed
        // step is still on screen through its navigation stack.
        let anchor = presentationAnchor.flatMap { anchor in
            (anchor.navigationController?.viewIfLoaded?.window ?? anchor.viewIfLoaded?.window) == nil ? nil : anchor
        }
        // From the stack's top: a covered anchor's own top stops under the pushed step.
        guard let presenter = anchor.map({ ($0.navigationController ?? $0).topController() })
            ?? MainActor.assumeIsolated({ PinPromptPresenter.topPresentedController() }) else {
            DWLogger.log("PaymentController: no screen to show \(type(of: modalController)) on (\(modalController.title ?? "untitled")); dropped")
            return
        }
        let fallback = anchor == nil
        presenter.present(modalController, animated: true) {
            if fallback {
                DWLogger.log("PaymentController: the send's screen is gone; \(modalController.title ?? "untitled") shown on the top screen")
            }
        }
    }
}

// MARK: ConfirmPaymentViewControllerDelegate

extension PaymentController: ConfirmPaymentViewControllerDelegate {
    func confirmPaymentViewControllerDidConfirm(_ controller: ConfirmPaymentViewController) {
        controller.dismiss(animated: true) { [weak self] in
            if let output = self?.paymentOutput {
                self?.paymentProcessor.confirmPaymentOutput(output)
            }
        }
    }

    func confirmPaymentViewControllerDidCancel(_ controller: ConfirmPaymentViewController) {
        attempt.finish()
        delegate?.paymentControllerDidCancelTransaction(self)
    }
}

// MARK: DWPaymentProcessorDelegate

extension PaymentController: DWPaymentProcessorDelegate {
    func paymentProcessor(_ processor: DWPaymentProcessor, requestAmountFor intent: PaymentIntent) {
        // The Send flow collects the amount, prefilled with the request's,
        // and pays the intent from there as a new payment.
        processor.reset()
        attempt.finish()

        guard let handler = delegate?.paymentController(_:needsAmountFor:) else {
            // Every host that can receive an input without a settled amount
            // opens the Send flow. Coinbase's transfer always passes an amount.
            assertionFailure("PaymentController delegate can't ask for an amount")
            delegate?.paymentControllerDidFailTransaction(self)
            return
        }
        handler(self, intent)
    }

    func paymentProcessor(_ processor: DWPaymentProcessor, confirmPaymentOutput paymentOutput: DWPaymentOutput) {
        self.paymentOutput = paymentOutput
        confirmingAddress = paymentOutput.address

        if let vc = confirmViewController {
            vc.update(with: paymentOutput)
        } else {
            let vc = ConfirmPaymentViewController(dataSource: paymentOutput, fiatCurrency: fiatCurrency)
            vc.delegate = self

            // TODO: demo mode

            presentationAnchor?.topController().present(vc, animated: true)
            confirmViewController = vc
        }
    }

    func paymentProcessorDidCancelTransactionSigning(_ processor: DWPaymentProcessor) {
        attempt.finish()
        delegate?.paymentControllerDidCancelTransaction(self)
        confirmViewController?.isSendingEnabled = true
    }

    func paymentProcessor(_ processor: DWPaymentProcessor, didFailWithError error: Error?, title: String?, message: String?) {
        // Pre-existing behavior kept: nil-error failures (invalid-address rejections)
        // stay silent here. The DashSync DSErrorDomain special-case is gone — live
        // errors carry WalletSendService / SDK / BIP70 domains.
        guard let error else {
            attempt.finish()
            return
        }

        if WalletSendService.isBroadcastUnknownError(error as NSError), let address = confirmingAddress {
            attempt.finishWithUnknownOutcome(address: address)
        } else {
            attempt.finish()
        }

        presentationAnchor?.topController().view.dw_hideProgressHUD()

        confirmViewController?.isSendingEnabled =
            Self.shouldReenableSending(after: error as NSError)

        showAlert(with: title, message: message)
    }

    func paymentProcessor(_ processor: DWPaymentProcessor, didSendWithTxidWire txidWire: Data) {
        attempt.finish()
        presentationAnchor?.topController().view.dw_hideProgressHUD()

        let finishBlock = {
            DispatchQueue.main.async {
                self.delegate?.paymentControllerDidFinishTransaction(self, txidWire: txidWire)
            }
        }

        guard let vc = confirmViewController else {
            finishBlock()
            return
        }

        vc.dismiss(animated: true) {
            finishBlock()
        }
    }
}
