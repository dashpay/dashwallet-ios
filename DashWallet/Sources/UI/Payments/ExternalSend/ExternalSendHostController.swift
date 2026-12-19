//
//  Created by Roman Chornyi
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

import DashUIKit
import SwiftUI
import UIKit

/// The UIKit side of `ExternalSendFlow`: the host for `ExternalSendFlowScreen` (a step pushed in the Payments sheet,
/// or full screen when presented), the QR scanner behind the address field's scan button, and what each way the flow
/// finishes does to the screens around it. Every way the host leaves the screen closes the flow.
final class ExternalSendHostController: UIHostingController<ExternalSendFlowScreen> {
    /// Where an end that closes the flow's screens lands (ADR-0002).
    enum Origin: Equatable {
        /// Down to the window's root, so the screens the flow was opened from go too (Home and its Send entries).
        case root
        /// Down to the controller that presented the host, which stays (a contact's profile).
        case presenter
    }

    /// What one end of the flow does to the screens around the host.
    enum Ending: Equatable {
        /// The host only: pops the step or dismisses the presented host.
        case leave
        /// Every screen above `origin`'s controller, then the result's Toast on it.
        case dismiss(to: Origin)
        /// The transaction success screen over the host; its Close ends on the root.
        case transactionDetails
    }

    /// Reports the host's end to its opener in two steps, each once. `ended` when the payer is back on the opener:
    /// the end the host started has dismissed it, or the host left the screen without one (a screen below it
    /// dismissed, reported as nil); the opener may present over what the host returned to. `settled` once the result
    /// that end shows (a Toast) has left the screen too; the opener may close then.
    struct EndReport {
        enum Event: Equatable {
            case ended(ExternalSendFlow.Finish?)
            case settled
        }

        private var finish: ExternalSendFlow.Finish?
        private var hasLeft = false
        private(set) var isEnded = false
        private(set) var isSettled = false

        /// The flow finished and the host started its end: reported when that end has dismissed the host.
        mutating func finished(_ finish: ExternalSendFlow.Finish) {
            guard !hasLeft, !isEnded else { return }
            self.finish = finish
        }

        /// The host left the screen for good; reported here, ended and settled, only when no end of its own is under
        /// way: nothing of the host stays on the screen.
        mutating func left(_ report: (Event) -> Void) {
            guard !hasLeft else { return }
            hasLeft = true
            guard finish == nil else { return }
            end(report)
            settle(report)
        }

        /// The end the host started has dismissed it; the result it shows, if any, is still on the screen.
        mutating func landed(_ report: (Event) -> Void) {
            guard finish != nil else { return }
            end(report)
        }

        /// The end the host started is over, its result included. The transaction details' Close dismisses the host
        /// while it is covered, so the host does not see itself leave and this alone reports both.
        mutating func settled(_ report: (Event) -> Void) {
            guard finish != nil else { return }
            end(report)
            settle(report)
        }

        private mutating func end(_ report: (Event) -> Void) {
            guard !isEnded else { return }
            isEnded = true
            report(.ended(finish))
        }

        private mutating func settle(_ report: (Event) -> Void) {
            guard !isSettled else { return }
            isSettled = true
            report(.settled)
        }
    }

    private let flow: ExternalSendFlow
    let origin: Origin
    private var endReport = EndReport()
    /// Called once, when the payer is back on the opener (`EndReport`), with the finish that ended the flow (nil
    /// without one).
    var onEnd: ((ExternalSendFlow.Finish?) -> Void)?
    /// Called once, after `onEnd`, when the result the end showed (a Toast) has left the screen too.
    var onSettled: (() -> Void)?
    /// Shows a result's Toast on the controller the end landed on and calls the last argument once it left the
    /// screen: the Dash UI Toast, or a held one in a test.
    var presentResult: ResultPresenter = { landed, style, text, gone in
        landed.presentDashUIKitToast(style: style, message: text, onGone: gone)
    }

    typealias ResultPresenter = (UIViewController, ToastStyle, String, @escaping () -> Void) -> Void

    init(flow: ExternalSendFlow, origin: Origin = .root) {
        self.flow = flow
        self.origin = origin
        super.init(rootView: ExternalSendFlowScreen(flow: flow, onScan: {}))
        modalPresentationStyle = .fullScreen
        rootView.onScan = { [weak self] in self?.presentScanner() }
        flow.onFinish = { [weak self] in self?.handle($0) }
        flow.onRequestFailed = { [weak self] in self?.presentRequestFailedAlert($0) }
    }

    /// A swipe, a pop, or a dismissal of the screens below it: the flow ends with the host, so a scan or link
    /// it was opening no longer holds the next one. A finish that caused the dismissal already ended the flow.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isLeavingForGood else { return }
        flow.onFinish = nil
        flow.close()
        endReport.left(report)
    }

    /// On the next main-queue turn: a dismissal from below calls `viewDidDisappear` before its completion runs.
    private func report(_ event: EndReport.Event) {
        switch event {
        case .ended(let finish):
            let onEnd = onEnd
            DispatchQueue.main.async { onEnd?(finish) }
        case .settled:
            let onSettled = onSettled
            DispatchQueue.main.async { onSettled?() }
        }
    }

    /// The end the host started has dismissed it: the payer is on the opener.
    private func land() {
        endReport.landed(report)
    }

    /// The end the host started is over, its result included.
    private func settle() {
        endReport.settled(report)
    }

    /// Popped, or dismissed itself or with a controller below it; not merely covered by a screen it presented.
    private var isLeavingForGood: Bool {
        var current: UIViewController? = self
        while let controller = current {
            if controller.isBeingDismissed || controller.isMovingFromParent { return true }
            current = controller.parent ?? controller.presentingViewController
        }
        return false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The host for a send that starts on the Address screen, with `source` pinned when a balance row opened it.
    static func addressHost(pinned source: SendSource?) -> ExternalSendHostController {
        let flow = ExternalSendFlow()
        if let source { flow.start(pinned: source) } else { flow.start() }
        return ExternalSendHostController(flow: flow)
    }

    /// The flow of the last scan or link; while it is opening, another scan or link opens nothing. It stops opening
    /// once the input reached a screen, its request failed, or the flow ended with its host.
    private static weak var opening: ExternalSendFlow?

    /// Opens Send for a scanned code or a dash: link over `presenter`. The host shows at once, on Address while an
    /// Identity ID is checked or a payment request is fetched. A scan or link that read into no input (nil) presents
    /// nothing and shows the invalid-address alert.
    static func present(_ input: ScanInput?, from presenter: UIViewController) {
        guard opening?.isOpening != true else { return }
        let anchor = presenter.topController()
        // Checked before presenting: a dismiss while the host is still animating in would be dropped.
        guard let input else {
            presentInvalidAddressAlert(on: anchor)
            return
        }
        let flow = ExternalSendFlow()
        let host = ExternalSendHostController(flow: flow)
        flow.open(input)
        opening = flow
        anchor.present(host, animated: true)
    }

    private static func presentInvalidAddressAlert(on presenter: UIViewController) {
        let alert = UIAlertController(
            title: String(localized: "Not a valid Dash address", comment: ""), message: nil, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK", comment: ""), style: .cancel))
        presenter.present(alert, animated: true)
    }

    // MARK: - Finishing

    private func handle(_ finish: ExternalSendFlow.Finish) {
        endReport.finished(finish)
        let ending = Self.ending(for: finish, on: flow.step, origin: origin)
        switch finish {
        case .backToMenu, .closed, .payViaCore:
            end(ending)
        case let .toast(title, message):
            let text = Self.toastText(title: title, message: message)
            end(ending) { self.presentResult($0, .info, text, self.settle) }
        case let .success(view, txidWire, callbackURL):
            if let callbackURL { UIApplication.shared.open(callbackURL) }
            switch view {
            case .transactionDetails:
                if let txidWire { presentTransactionDetails(txidWire: txidWire) }
            case .toast(let message):
                end(ending) { self.presentResult($0, .success, message, self.settle) }
            }
        }
    }

    /// Where `finish`, reported on `step`, takes the host opened from `origin`. A result step (sent, not sent, held)
    /// closes every screen above the origin; an earlier step closes the host only.
    static func ending(for finish: ExternalSendFlow.Finish, on step: ExternalSendFlow.Step?,
                       origin: Origin) -> Ending {
        switch finish {
        case .backToMenu, .payViaCore:
            return .leave
        case .closed:
            switch step {
            case .sent, .sendFailed, .lockHeld: return .dismiss(to: origin)
            case .address, .send, .selectSource, .confirm, nil: return .leave
            }
        case .toast:
            return .dismiss(to: origin)
        case let .success(view, _, _):
            switch view {
            case .transactionDetails: return .transactionDetails
            case .toast: return .dismiss(to: origin)
            }
        }
    }

    /// Starts `ending`; it lands and settles when its dismissal completed, or, with `showResult`, lands then and
    /// settles when the result it shows (a Toast) has left the screen. The closures hold the host: nothing else does
    /// once it is dismissed.
    private func end(_ ending: Ending, showResult: ((UIViewController) -> Void)? = nil) {
        switch ending {
        case .leave:
            leave()
        case .dismiss(let origin):
            dismissAll(to: origin) { landed in
                guard let showResult else { return self.settle() }
                self.land()
                showResult(landed)
            }
        case .transactionDetails:
            break
        }
    }

    /// The Toast has one text line, so the title leads the message; VoiceOver reads the two as one label.
    static func toastText(title: String, message: String) -> String {
        guard !title.isEmpty else { return message }
        let endsSentence = title.last.map { ".!?".contains($0) } ?? false
        return title + (endsSentence ? " " : ". ") + message
    }

    /// Address stays open under the alert to correct the entry.
    private func presentRequestFailedAlert(_ failure: ExternalSendFlow.RequestFailure) {
        let alert = UIAlertController(title: failure.title, message: failure.message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK", comment: ""), style: .cancel))
        // An alert presented while the host is still animating in would be dropped, so it waits for the transition.
        guard let transition = transitionCoordinator else { return present(alert, animated: true) }
        transition.animate(alongsideTransition: nil) { [weak self] _ in self?.present(alert, animated: true) }
    }

    private func presentTransactionDetails(txidWire: Data) {
        let showDetails = { [weak self] in
            guard let self else { return }
            let controller = SuccessTxDetailViewController(model: TxDetailModel(txidWire: txidWire))
            controller.delegate = self
            Self.presentsTransactionDetails(controller)
            self.present(controller, animated: true)
        }
        if let presented = presentedViewController {
            presented.dismiss(animated: true, completion: showDetails)
        } else {
            showDetails()
        }
    }

    /// Full screen, as `MainTabbarController.presentTxDetails` shows them: a sheet could be swiped away without its
    /// Close, which is what ends the flow's screens (`dismissAll`).
    static func presentsTransactionDetails(_ controller: UIViewController) {
        controller.modalPresentationStyle = .fullScreen
    }

    /// Pushed as a step of the Payments sheet, or presented on its own.
    private var isPushed: Bool {
        guard let navigationController else { return false }
        return navigationController.viewControllers.first !== self
    }

    /// Back to where the flow was opened: pops the step, or dismisses the presented host; settles once it is gone.
    private func leave() {
        if isPushed, let navigationController {
            navigationController.popViewController(animated: true)
            guard let transition = navigationController.transitionCoordinator else { return settle() }
            transition.animate(alongsideTransition: nil) { _ in self.settle() }
        } else {
            dismiss(animated: true) { self.settle() }
        }
    }

    /// `.root`: dismisses every modal below this host as well, so the Payments sheet the flow was opened from goes
    /// with it. `.presenter`: dismisses down to the controller that presented the host, which stays.
    /// A host pushed on a navigation stack that stays (the Payments tab) is popped too, and `completion` then gets
    /// that navigation controller rather than the popped host.
    private func dismissAll(to origin: Origin, then completion: ((UIViewController) -> Void)? = nil) {
        var root: UIViewController = self
        switch origin {
        case .root:
            while let presenter = root.presentingViewController { root = presenter }
        case .presenter:
            if let presenter = presentingViewController { root = presenter }
        }
        let pushedOn = isPushed ? navigationController : nil
        let finish = { [weak self] in
            if let pushedOn, let self, let index = pushedOn.viewControllers.firstIndex(of: self) {
                pushedOn.popToViewController(pushedOn.viewControllers[index - 1], animated: false)
            }
            completion?(root === self ? (pushedOn ?? root) : root)
        }
        guard root.presentedViewController != nil else {
            finish()
            return
        }
        root.dismiss(animated: true, completion: finish)
    }

    // MARK: - Scanner

    private func presentScanner() {
        guard !(presentedViewController is DWQRScanViewController) else { return }
        let scanner = DWQRScanViewController()
        scanner.model.delegate = self
        present(scanner, animated: true)
    }
}

extension ExternalSendHostController: DWQRScanModelDelegate {
    func qrScanModel(_ viewModel: DWQRScanModel, didScanPaymentInput paymentInput: DWPaymentInput) {
        guard let input = ScanInput(paymentInput) else {
            dismiss(animated: true) { [weak self] in self.map(Self.presentInvalidAddressAlert) }
            return
        }
        // The scanner closes first, so Address shows its checking state while the scan is resolved.
        dismiss(animated: true) { [weak self] in
            self?.flow.open(input)
        }
    }

    func qrScanModelDidCancel(_ viewModel: DWQRScanModel) {
        dismiss(animated: true)
    }
}

extension ExternalSendHostController: SuccessTxDetailViewControllerDelegate {
    /// Ends on the root whatever the origin: the transaction details show only for a Core txid, and a contact
    /// payment, the one send a profile opens, ends in the «Sent» Toast instead (`SendOutcomeRouter`, ADR-0002).
    func txDetailViewControllerDidFinish(controller: SuccessTxDetailViewController) {
        transactionDetailsClosed()
    }

    func transactionDetailsClosed() {
        dismissAll(to: .root) { _ in self.settle() }
    }
}

/// The entry points the ObjC payment screens call.
@objc(DWExternalSendLauncher)
final class ExternalSendLauncher: NSObject {
    /// A scanned QR code, in the unlocked app. A code scanned on the lock screen is held by the root and opened here
    /// after the lock screen's own unlock.
    @objc @MainActor
    static func presentScanned(_ input: DWPaymentInput, from presenter: UIViewController) {
        ExternalSendHostController.present(ScanInput(input), from: presenter)
    }

    /// A dash: link from another app, in the unlocked app: the root defers a link that arrives while it is locked.
    @objc @MainActor
    static func presentLink(_ url: URL, from presenter: UIViewController) {
        ExternalSendHostController.present(ScanInput(link: url), from: presenter)
    }
}

extension ScanInput {
    /// The scanner's input: the text the code was read from, the request it fetched and whether it cleared the
    /// code's request.
    init?(_ input: DWPaymentInput, network: WalletEnvironment.NetworkKind = WalletEnvironment.networkKind) {
        guard let text = input.parsedURI?.rawString else { return nil }
        self.init(text: text, network: network, prefetched: input.prefetchedRequest,
                  requestCleared: input.requestCleared)
    }

    /// A dash: link another app opened.
    init?(link url: URL, network: WalletEnvironment.NetworkKind = WalletEnvironment.networkKind) {
        self.init(text: url.absoluteString, network: network, openedByApp: true)
    }
}

private extension DWPaymentInput {
    /// The payment request the scanner fetched and verified with the code.
    var prefetchedRequest: PaymentRequestDetails? {
        (bip70Confirmation as? BIP70ConfirmationBox).flatMap(PaymentRequestDetails.init(box:))
    }
}

extension SendSource {
    /// The source a balance row's Send pins.
    init(_ network: ChainNetwork) {
        switch network {
        case .core: self = .core
        case .platform: self = .platform
        case .shielded: self = .shielded
        }
    }
}
