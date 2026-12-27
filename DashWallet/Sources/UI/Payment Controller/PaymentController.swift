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
    /// The payment failed and nothing went out. A failure whose broadcast
    /// outcome is unknown is not reported here: the payment may have been sent.
    func paymentControllerDidFailTransaction(_ controller: PaymentController)
    /// The user confirmed the payment: it is being signed and broadcast.
    @objc
    optional func paymentControllerWillSendTransaction(_ controller: PaymentController)
}

// MARK: - PaymentControllerPresentationContextProviding

@objc
protocol PaymentControllerPresentationContextProviding: AnyObject {
    func presentationAnchorForPaymentController(_ controller: PaymentController) -> PaymentControllerPresentationAnchor
}

// MARK: - AmountProviding

protocol AmountProviding: ActivityIndicatorPreviewing, ErrorPresentable, PaymentControllerPresentationAnchor { }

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
    private weak var provideAmountViewController: AmountProviding?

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
        // Every payment of the old processor (NFC, paste, an address, a Coinbase transfer): like every new Send
        // entry, none starts while a new-flow send runs. Only an input that carries a payment is asked: a cancelled
        // NFC read hands over an empty one, off the main thread. One that carries a payment is asked on the main
        // thread, where the check runs.
        let carriesPayment = input.parsedURI != nil || input.bip70Confirmation != nil
        if carriesPayment, !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.performPayment(with: input) }
            return
        }
        if carriesPayment, MainActor.assumeIsolated({ ExternalSendFlow.isAnySendRunning }) {
            // Refused with the Toast over the screen that asked; with that screen gone, only logged.
            if let anchor = presentationAnchor {
                _ = MainActor.assumeIsolated {
                    ExternalSendHostController.refusedWhileASendRuns(over: anchor, entry: "an old-processor payment")
                }
            } else {
                DWLogger.log("External send: an old-processor payment was refused, a send is still running")
            }
            return
        }
        paymentProcessor.reset()
        paymentProcessor.processPaymentInput(input)
    }
}

extension PaymentController {
    var presentationAnchor: PaymentControllerPresentationAnchor? {
        provideAmountViewController ?? presentationContextProvider?.presentationAnchorForPaymentController(self)
    }

    private func showAlert(with title: String?, message: String?) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        let okAction = UIAlertAction(title: String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), style: .cancel)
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
        // The output on screen at the tap, not whatever arrives during the dismissal.
        let output = controller.model.dataSource as? DWPaymentOutput
        delegate?.paymentControllerWillSendTransaction?(self)
        controller.dismiss(animated: true) { [weak self] in
            if let output {
                self?.paymentProcessor.confirmPaymentOutput(output)
            }
        }
    }

    func confirmPaymentViewControllerDidCancel(_ controller: ConfirmPaymentViewController) {
        provideAmountViewController?.hideActivityIndicator()
        delegate?.paymentControllerDidCancelTransaction(self)
    }
}

// MARK: DWPaymentProcessorDelegate

extension PaymentController: DWPaymentProcessorDelegate {
    func paymentProcessor(_ processor: DWPaymentProcessor, requestAmountWithDestination sendingDestination: String, amount: UInt64) {
        provideAmountViewController = nil
        let vc = ProvideAmountViewController(address: sendingDestination, amount: amount)
        vc.locksBalance = locksBalance
        vc.delegate = self
        vc.hidesBottomBarWhenPushed = true
        vc.definesPresentationContext = true
        // vc.demoMode = self.demoMode; //TODO: demoMode
        presentationAnchor!.navigationController?.pushViewController(vc, animated: true)
        provideAmountViewController = vc
    }

    func paymentProcessor(_ processor: DWPaymentProcessor, confirmPaymentOutput paymentOutput: DWPaymentOutput) {
        self.paymentOutput = paymentOutput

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
        provideAmountViewController?.hideActivityIndicator()
        delegate?.paymentControllerDidCancelTransaction(self)
        confirmViewController?.isSendingEnabled = true
    }

    func paymentProcessor(_ processor: DWPaymentProcessor, didFailWithError error: Error?, title: String?, message: String?) {
        // Pre-existing behavior kept: nil-error failures (invalid-address rejections)
        // stay silent here. The DashSync DSErrorDomain special-case is gone — live
        // errors carry WalletSendService / SDK / BIP70 domains.
        guard let error else {
            delegate?.paymentControllerDidFailTransaction(self)
            return
        }

        // A broadcast whose outcome is unknown may have sent the payment.
        if Self.shouldReenableSending(after: error as NSError) {
            delegate?.paymentControllerDidFailTransaction(self)
        }

        presentationAnchor?.topController().view.dw_hideProgressHUD()
        provideAmountViewController?.hideActivityIndicator()

        confirmViewController?.isSendingEnabled =
            Self.shouldReenableSending(after: error as NSError)

        showAlert(with: title, message: message)
    }

    func paymentProcessor(_ processor: DWPaymentProcessor, didSendWithTxidWire txidWire: Data) {
        presentationAnchor?.topController().view.dw_hideProgressHUD()

        let finishBlock = {
            // The pop is for the LEGACY amount screen, which the redesigned
            // send flow never pushes: it collects the amount on its own step
            // and hands the processor an address and a value together. Telling
            // the delegate the send finished is not conditional on that screen
            // — it used to sit inside this check, so a flow without one sent
            // successfully and then showed nothing at all.
            if let vc = self.presentationAnchor?.navigationController?.topViewController as? AmountProviding {
                vc.navigationController?.popViewController(animated: true)
            }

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

// MARK: ProvideAmountViewControllerDelegate

extension PaymentController: ProvideAmountViewControllerDelegate {
    func provideAmountViewControllerDidInput(amount: UInt64, selectedCurrency: String) {
        fiatCurrency = selectedCurrency
        paymentProcessor.provideAmount(amount)
    }
}
