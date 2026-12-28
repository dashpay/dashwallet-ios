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
/// finishes does to the screens around it. Every way the host leaves the screen closes the flow, except while a send
/// runs: then the flow is detached and its outcome is shown later (`DetachedSendOutcomes`).
final class ExternalSendHostController: UIHostingController<ExternalSendFlowScreen> {
    /// Where an end that closes the flow's screens lands (pay-contact-from-profile ADR-0002).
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
        /// The send's success screen over the host; its Close ends on `origin`'s controller.
        case sendDetails(to: Origin)
    }

    /// Reports the host's end to its opener in two steps, each once. `ended` when the payer is back on the opener:
    /// the end the host started has dismissed it, or the host left the screen without one (a screen below it
    /// dismissed, reported as nil); the opener may present over what the host returned to. `settled` once the result
    /// that end shows (a Toast) has left the screen too; the opener may close then.
    /// The host's own ends report from their completions. Appearance callbacks never reach a covered or intermediate
    /// controller, so whatever is still unreported when the last holder releases the reporter (the host, and a
    /// success screen it presents) is reported then: nothing of the host is on the screen any more.
    /// Every report is posted on the next main-queue turn.
    final class EndReport {
        enum Event: Equatable {
            case ended(ExternalSendFlow.Finish?)
            case settled
        }

        var onEnd: ((ExternalSendFlow.Finish?) -> Void)?
        var onSettled: (() -> Void)?
        private var finish: ExternalSendFlow.Finish?
        private var hasLeft = false
        private(set) var isEnded = false
        private(set) var isSettled = false

        /// The flow finished and the host started its end: reported when that end has dismissed the host.
        func finished(_ finish: ExternalSendFlow.Finish) {
            guard !hasLeft, !isEnded else { return }
            self.finish = finish
        }

        /// The host left the screen for good: a finish after this is not the host's end. Reports nothing; an end
        /// with no completion of its own is reported at the release.
        func left() {
            hasLeft = true
        }

        /// The end the host started has dismissed it; the result it shows, if any, is still on the screen.
        func landed() {
            guard finish != nil else { return }
            end()
        }

        /// The end the host started is over, its result included.
        func settled() {
            guard finish != nil else { return }
            end()
            settle()
        }

        private func end() {
            guard !isEnded else { return }
            isEnded = true
            let (onEnd, finish) = (onEnd, finish)
            DispatchQueue.main.async { onEnd?(finish) }
        }

        private func settle() {
            guard !isSettled else { return }
            isSettled = true
            let onSettled = onSettled
            DispatchQueue.main.async { onSettled?() }
        }

        deinit {
            guard !isEnded || !isSettled else { return }
            DWLogger.log("External send: the host's end is reported at its release (ended: \(isEnded))")
            end()
            settle()
        }
    }

    private let flow: ExternalSendFlow
    /// Set once the send's definite outcome went to `DetachedSendOutcomes`; read by the "in progress" Toast that waits
    /// for the dismissal, which can end after that outcome showed. A box, so the Toast still reads it after this host
    /// is gone.
    private let progressNotice = ProgressNotice()
    let origin: Origin
    private let endReport = EndReport()
    /// Called once, when the payer is back on the opener (`EndReport`), with the finish that ended the flow (nil
    /// without one). An end the host did not start is reported when the host is released, so an opener must not hold
    /// the host strongly, nor capture it in this closure or `onSettled`.
    var onEnd: ((ExternalSendFlow.Finish?) -> Void)? {
        get { endReport.onEnd }
        set { endReport.onEnd = newValue }
    }
    /// Called once, after `onEnd`, when the result the end showed (a Toast) has left the screen too.
    var onSettled: (() -> Void)? {
        get { endReport.onSettled }
        set { endReport.onSettled = newValue }
    }
    /// Shows a result's Toast on the controller the end landed on and calls the last argument once it left the
    /// screen: the Dash UI Toast, or a held one in a test. Returns the Toast's controller, which a superseded "in
    /// progress" Toast is taken off with (nil when a test holds it).
    var presentResult: ResultPresenter = { landed, style, text, gone in
        landed.presentDashUIKitToast(style: style, message: text, onGone: gone)
    }

    typealias ResultPresenter = (UIViewController, ToastStyle, String, @escaping () -> Void) -> DashUIKitToastHost?

    init(flow: ExternalSendFlow, origin: Origin = .root) {
        self.flow = flow
        self.origin = origin
        super.init(rootView: ExternalSendFlowScreen(flow: flow, onScan: {}))
        modalPresentationStyle = .fullScreen
        rootView.onScan = { [weak self] in self?.presentScanner() }
        flow.onFinish = { [weak self] in self?.handle($0) }
        flow.onRequestFailed = { [weak self] in self?.presentRequestFailedAlert($0) }
        flow.onLateFinish = { [progressNotice] finish, walletGeneration in
            progressNotice.supersede()
            Self.reportAfterLeaving(finish, walletGeneration: walletGeneration)
        }
    }

    /// A send that is running is not ended with the host: a link, a scan or DashConnect dismisses every modal, and
    /// the money may already be moving. It is detached as the dismissal starts, so an outcome that lands while the
    /// host animates out is not lost, and is shown later (`reportAfterLeaving`).
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard isLeavingForGood else { return }
        detachRunningSend()
    }

    private func detachRunningSend() {
        guard flow.isSending, !isDetached else { return }
        isDetached = true
        flow.onRequestFailed = nil
        DWLogger.log("External send: the screen was closed while sending; the outcome shows as a Toast")
        let flow = flow
        let progressNotice = progressNotice
        Self.flowsSendingAfterLeaving.append(flow)
        flow.onFinish = { [weak flow] finish in
            let generation = flow?.sendWalletGeneration ?? SwiftDashSDKWalletRuntime.activeWalletGeneration
            if let flow { Self.flowsSendingAfterLeaving.removeAll { $0 === flow } }
            Self.reportAfterLeaving(finish, walletGeneration: generation, progressNotice: progressNotice)
        }
        flow.detach()
    }

    /// A swipe, a pop, or a dismissal of the screens below it: the flow ends with the host, so a scan or link
    /// it was opening no longer holds the next one. A finish that caused the dismissal already ended the flow; a
    /// detached send ends on its own. The end is reported by its own completion or at the host's release.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isLeavingForGood else { return }
        // A send that started after `viewWillDisappear`, or a dismissal that skipped it, is detached here.
        detachRunningSend()
        endReport.left()
        guard !isDetached else { return }
        flow.onRequestFailed = nil
        // A host that left the screen handles no finish (it would dismiss screens that are no longer its own): a
        // held-lock sheet still up ends as `leftHeldLock`, whose notice is posted now that the screens are gone.
        flow.onFinish = nil
        if let ended = flow.close(), case .leftHeldLock = ended { pendingHeldLockNotice = ended }
        postHeldLockNotice()
    }

    /// The end the host started has dismissed it: the payer is on the opener.
    private func land() {
        endReport.landed()
    }

    /// The end the host started is over, its result included.
    private func settle() {
        endReport.settled()
    }

    /// The "in progress" Toast of this host's send, overtaken by the send's definite outcome: not shown once that
    /// outcome came first, and taken off the screen when it comes while the Toast shows.
    final class ProgressNotice {
        private(set) var isSuperseded = false
        /// The Toast once shown.
        weak var shownToast: DashUIKitToastHost?

        func supersede() {
            isSuperseded = true
            shownToast?.removeDashUIKitToast()
        }
    }

    /// Test seam: whether the "in progress" Toast would now be dropped.
    var isProgressNoticeSuperseded: Bool { progressNotice.isSuperseded }

    /// The running send was handed over to `DetachedSendOutcomes` when the host started to leave.
    private var isDetached = false

    /// Flows whose host left while their send ran, kept until the send reports its outcome.
    private static var flowsSendingAfterLeaving: [ExternalSendFlow] = []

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

    /// The host of the last scan or link; while its flow is opening, another scan read on a screen opens nothing.
    /// It stops opening once the input reached a screen, its request failed, or the flow ended with its host.
    private static weak var openingHost: ExternalSendHostController?

    /// A scan or link is still opening; a routed entry never asks, as its clear closes that host first.
    static var isAnotherEntryOpening: Bool { openingHost?.flow.isOpening == true }

    /// Builds the flow a scan or link opens. Test seam: tests open it on fakes.
    static var makeFlow: () -> ExternalSendFlow = { ExternalSendFlow() }

    /// Opens Send for a code a screen's own scanner read, over that screen (`presenter`): the Home or Payments
    /// scanner. An entry that replaces the screen (a link, a held scan, `dashwallet://scanqr`) goes through
    /// `ExternalSendLauncher.route` instead. A code read while such an entry is routed, while another scan opens, or
    /// on a screen that is no longer there opens nothing.
    static func present(_ input: ScanInput?, from presenter: UIViewController) {
        guard !ExternalSendLauncher.isRoutePending else {
            DWLogger.log("External send: a scan was dropped, a scan or link is being routed")
            return
        }
        guard !isAnotherEntryOpening else {
            DWLogger.log("External send: a scan or link was dropped, another one is still opening")
            return
        }
        guard !refusedWhileASendRuns(over: presenter) else { return }
        guard presenter.view.window != nil, presenter.presentedViewController == nil, !presenter.isInDismissal else {
            DWLogger.log("External send: a scan was dropped, its screen was replaced")
            return
        }
        open(input, on: presenter)
    }

    /// Opens what `input` opens on `presenter`, which presents nothing: the host, at once on Address while an
    /// Identity ID is checked or a payment request is fetched, or for no input (nil) the invalid-address alert.
    static func open(_ input: ScanInput?, on presenter: UIViewController) {
        guard let input else {
            DWLogger.log("External send: a scan or link read into no destination")
            presentInvalidAddressAlert(on: presenter)
            return
        }
        DWLogger.log("External send: opening a \(input.destination.type) scan or link")
        let flow = makeFlow()
        let host = ExternalSendHostController(flow: flow)
        flow.open(input)
        openingHost = host
        presenter.present(host, animated: true)
    }

    /// True, with the refusal Toast over `presenter` (`refusalText`), while a send runs: a new scan or link would let the holder
    /// pay the same request again. Asked before an entry point dismisses anything, so the running send keeps its
    /// screen.
    /// `startsAPayment` is false for the scanner itself, which has read no payment yet.
    static func refusedWhileASendRuns(over presenter: UIViewController, entry: String = "a scan or link",
                                      startsAPayment: Bool = true) -> Bool {
        guard ExternalSendFlow.isAnySendRunning else { return false }
        DWLogger.log("External send: \(entry) was refused, a send is still running")
        toastPresenter(from: presenter).presentDashUIKitToast(
            style: .info, message: refusalText(startsAPayment: startsAPayment))
        return true
    }

    /// The refusal of an entry while another send runs: a payment that was not started, or a scanner opened then.
    static func refusalText(startsAPayment: Bool) -> String {
        toastText(title: SendOutcomeText.anotherRunningTitle,
                  message: startsAPayment ? SendOutcomeText.notStartedMessage : SendOutcomeText.tryOnceFinishedMessage)
    }

    /// The controller a Toast goes over: the top of `root`, below an alert or a screen being dismissed (with the
    /// container it sits in), which would take the Toast with them.
    static func toastPresenter(from root: UIViewController) -> UIViewController {
        var top = root.topController()
        while top is UIAlertController || top.isInDismissal, let below = top.presentingViewController {
            top = below
        }
        return top
    }

    private static func presentInvalidAddressAlert(on presenter: UIViewController) {
        let alert = UIAlertController(
            title: String(localized: "Not a valid Dash address", comment: ""), message: nil, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK", comment: ""), style: .cancel))
        presenter.present(alert, animated: true)
    }

    // MARK: - Finishing

    /// A held lock's notice kept until the screens are gone (`postHeldLockNotice`): posted over a screen about to be
    /// dismissed, it would go with it.
    private var pendingHeldLockNotice: ExternalSendFlow.Finish?
    /// Runs once that notice has left the screen, whichever of the two posts it: the host's own end settles then.
    private var heldLockNoticeGone: (() -> Void)?

    /// Posts the held lock's notice once the screens are gone: from the dismissal's completion and from
    /// `viewDidDisappear`, whichever comes first; the other finds nothing.
    /// `heldLockNoticeGone` runs once the notice has left the screen, or at once when there is none to show.
    private func postHeldLockNotice() {
        let onGone = heldLockNoticeGone
        heldLockNoticeGone = nil
        guard let pending = pendingHeldLockNotice, let notice = pending.heldLockNotice else {
            onGone?()
            return
        }
        pendingHeldLockNotice = nil
        var progress: ProgressNotice?
        if case .leftHeldLock(finishing: true) = pending { progress = progressNotice }
        Self.reportAfterLeaving(
            notice, walletGeneration: flow.sendWalletGeneration ?? SwiftDashSDKWalletRuntime.activeWalletGeneration,
            progressNotice: progress, onGone: onGone)
    }

    private func handle(_ finish: ExternalSendFlow.Finish) {
        endReport.finished(finish)
        // The held-lock sheet ended without a Finish result: whatever ended it, its notice shows once the screens are
        // gone, waiting in `DetachedSendOutcomes` when the app is not on screen.
        if case .leftHeldLock = finish {
            pendingHeldLockNotice = finish
            // The payer is on the opener once the screens are gone; the end settles once the notice has left too.
            heldLockNoticeGone = { self.settle() }
            return dismissAll(to: origin) { _ in
                self.land()
                self.postHeldLockNotice()
            }
        }
        // The unlocked app is not active on screen (locked, in the background, or inactive: on the way back the root
        // decides the lock only once the app is active) while the send ran with this host still up: nothing of the outcome (a
        // Toast, the transaction screen, the merchant's callback, which iOS would not open from the background) shows
        // or opens before it is; a Core send's transaction screen then becomes the Sent Toast.
        // The end settles once that outcome has shown and left the screen, or was discarded.
        if DetachedSendOutcomes.mustWait(), finish.isSendOutcome {
            let generation = flow.sendWalletGeneration ?? SwiftDashSDKWalletRuntime.activeWalletGeneration
            Self.reportAfterLeaving(finish, walletGeneration: generation, progressNotice: progressNotice,
                                    onGone: { self.settle() })
            return end(.dismiss(to: origin)) { _ in }
        }
        let ending = Self.ending(for: finish, on: flow.step, origin: origin)
        switch finish {
        case .backToMenu, .closed, .payViaCore:
            end(ending)
        case let .toast(title, message):
            let text = Self.toastText(title: title, message: message)
            end(ending) { [progressNotice] landed in
                // The send ended while the screens animated out, and its outcome already showed: "in progress" would
                // cover it with stale instructions.
                guard !progressNotice.isSuperseded else {
                    DWLogger.log("External send: the in-progress Toast was dropped, the outcome came first")
                    return self.settle()
                }
                progressNotice.shownToast = self.presentResult(landed, .info, text, self.settle)
            }
        case let .success(view, txidWire, callbackURL):
            if let callbackURL { UIApplication.shared.open(callbackURL) }
            switch view {
            case .transactionDetails:
                if let txidWire { presentTransactionDetails(txidWire: txidWire) }
            case .sendDetails(let details):
                presentSendDetails(details)
            case .toast(let message):
                end(ending) { _ = self.presentResult($0, .success, message, self.settle) }
            }
        case .leftHeldLock:
            // Kept for after the dismissal, above (`postHeldLockNotice`).
            break
        case .failedAfterLeaving:
            // Reported only by a detached flow, whose finish goes to `reportAfterLeaving`, never here.
            Self.reportAfterLeaving(
                finish, walletGeneration: flow.sendWalletGeneration ?? SwiftDashSDKWalletRuntime.activeWalletGeneration)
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
            // A held-lock sheet ends as `leftHeldLock`, never `.closed` (`ExternalSendFlow.finish`).
            case .sent, .sendFailed, .lockHeld: return .dismiss(to: origin)
            case .address, .send, .selectSource, .confirm, nil: return .leave
            }
        case .toast, .failedAfterLeaving, .leftHeldLock:
            return .dismiss(to: origin)
        case let .success(view, _, _):
            switch view {
            case .transactionDetails: return .transactionDetails
            case .sendDetails: return .sendDetails(to: origin)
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
        case .transactionDetails, .sendDetails:
            // A success screen over the host: its Close ends the flow's screens.
            break
        }
    }

    /// The outcome of a send whose host is gone, handed to `DetachedSendOutcomes`, which shows it once the wallet the
    /// send was made in is unlocked and on screen: the merchant's callback still opens. A Core send's transaction
    /// screen is not opened over another flow; the Sent Toast says it went. An "in progress" Toast carries the send's
    /// `progressNotice`, so it is not shown once the send's definite outcome overtook it in the queue.
    /// `onGone` runs once the outcome's Toast has left the screen, or at once when nothing is posted; a discarded
    /// outcome runs it as it is dropped.
    static func reportAfterLeaving(_ finish: ExternalSendFlow.Finish, walletGeneration: UInt64,
                                   progressNotice: ProgressNotice? = nil, onGone: (() -> Void)? = nil) {
        let toast: (style: ToastStyle, text: String)?
        switch finish {
        case .closed, .backToMenu, .payViaCore:
            toast = nil
        case let .toast(title, message):
            toast = (.info, toastText(title: title, message: message))
        case let .success(view, _, _):
            switch view {
            case .transactionDetails, .sendDetails:
                guard case .toast(let message) = SendSuccessView.sentToast else { onGone?(); return }
                toast = (.success, message)
            case .toast(let message):
                toast = (.success, message)
            }
        case .failedAfterLeaving(let content):
            toast = (.error, toastText(
                title: content.title, message: SendOutcomeText.joined(title: content.reason, message: content.info)))
        case .leftHeldLock(let finishing):
            // A lock held once the host had left: its notice, the in-progress one tied to the send's progress notice.
            guard let notice = finish.heldLockNotice else { onGone?(); return }
            return reportAfterLeaving(
                notice, walletGeneration: walletGeneration, progressNotice: finishing ? progressNotice : nil,
                onGone: onGone)
        }
        DWLogger.log("External send: outcome after the screen closed: \(finish.logLabel)")
        var callbackURL: URL?
        if case .success(_, _, let url) = finish { callbackURL = url }
        guard toast != nil || callbackURL != nil else { onGone?(); return }
        // Only the in-progress Toast is the one a definite outcome supersedes; a held lock's notice always shows.
        var progress: ProgressNotice?
        if case .toast(let title, _) = finish, title == SendOutcomeText.inProgressTitle { progress = progressNotice }
        DetachedSendOutcomes.post(.init(
            style: toast?.style ?? .success, text: toast?.text, callbackURL: callbackURL,
            walletGeneration: walletGeneration, progress: progress, onGone: onGone))
    }

    /// The Toast has one text line, so the title leads the message; VoiceOver reads the two as one label.
    static func toastText(title: String, message: String) -> String {
        SendOutcomeText.joined(title: title, message: message)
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
        presentSuccess {
            let controller = SuccessTxDetailViewController(model: TxDetailModel(txidWire: txidWire))
            controller.delegate = self
            return controller
        }
    }

    /// The success screen of a send with no Core transaction; its Close ends the flow's screens down to the origin.
    private func presentSendDetails(_ details: SendSuccessDetails) {
        presentSuccess {
            Self.sendDetailsController(details) { [weak self] in
                guard let self else { return }
                self.dismissAll(to: self.origin) { _ in self.settle() }
            }
        }
    }

    /// The success screen of `details`, full screen as the transaction details are, with `onClose` behind its Close.
    static func sendDetailsController(
        _ details: SendSuccessDetails, onClose: @escaping () -> Void
    ) -> UIHostingController<SendSuccessDetailsView> {
        let controller = UIHostingController(rootView: SendSuccessDetailsView(details: details, onClose: onClose))
        presentsTransactionDetails(controller)
        return controller
    }

    /// Presents a success screen full screen over the host, once the flow's own sheet is dismissed.
    private func presentSuccess(_ makeController: @escaping () -> UIViewController) {
        let showDetails = { [weak self] in
            guard let self else { return }
            let controller = makeController()
            Self.presentsTransactionDetails(controller)
            // The success screen holds the end report too: a screen below that dismisses everything (a link, a wallet
            // switch) reports the end once the host and this screen are both released, never while either shows.
            objc_setAssociatedObject(controller, &Self.endReportKey, self.endReport, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            self.present(controller, animated: true)
        }
        if let presented = presentedViewController {
            presented.dismiss(animated: true, completion: showDetails)
        } else {
            showDetails()
        }
    }

    private static var endReportKey: UInt8 = 0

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

    func presentScanner() {
        guard !(presentedViewController is QRScannerController) else { return }
        guard !Self.refusedWhileASendRuns(over: self, entry: "the scanner", startsAPayment: false) else { return }
        let scanner = QRScannerController.paymentScanner()
        scanner.onPaymentInput = { [weak self] paymentInput in self?.didScan(paymentInput) }
        scanner.onCancel = { [weak self] in self?.dismiss(animated: true) }
        present(scanner, animated: true)
    }

    private func didScan(_ paymentInput: DWPaymentInput) {
        guard let input = ScanInput(paymentInput) else {
            dismiss(animated: true) { [weak self] in self.map(Self.presentInvalidAddressAlert) }
            return
        }
        // The scanner closes first, so Address shows its checking state while the scan is resolved.
        dismiss(animated: true) { [weak self] in
            self?.flow.open(input)
        }
    }
}

extension ExternalSendHostController: SuccessTxDetailViewControllerDelegate {
    /// Ends on the root whatever the origin: the transaction details show only for a Core txid, and a contact
    /// payment, the one send a profile opens, ends on the send's success screen instead, whose Close ends on the
    /// origin (`presentSendDetails`, pay-contact-from-profile ADR-0002).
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
    /// A code a screen's own scanner read (Home, Payments), opened over that screen. A code scanned on the lock
    /// screen is held by the root and routed at the unlock (`routeScanned`).
    @objc @MainActor
    static func presentScanned(_ input: DWPaymentInput, from presenter: UIViewController) {
        ExternalSendHostController.present(ScanInput(input), from: presenter)
    }

    /// The entry waiting for the modals to clear; a newer one replaces it (the latest wins).
    private static var pendingRoute: ExternalSendEntry?
    @objc @MainActor
    static var isRoutePending: Bool { pendingRoute != nil }

    /// A dash: link another app opened, in the unlocked app.
    @objc(routeLink:on:isLocked:holdForUnlock:) @MainActor
    static func routeLink(_ url: URL, on screen: MainTabbarController, isLocked: @escaping () -> Bool,
                          holdForUnlock: @escaping () -> Void) {
        route(.link(url), on: screen, isLocked: isLocked, holdForUnlock: holdForUnlock)
    }

    /// A code scanned on the lock screen, at the unlock.
    @objc(routeScanned:on:isLocked:holdForUnlock:) @MainActor
    static func routeScanned(_ input: DWPaymentInput, on screen: MainTabbarController, isLocked: @escaping () -> Bool,
                             holdForUnlock: @escaping () -> Void) {
        route(.scanned(input), on: screen, isLocked: isLocked, holdForUnlock: holdForUnlock)
    }

    /// `dashwallet://scanqr`: Home's scanner.
    @objc(routeScannerOn:isLocked:holdForUnlock:) @MainActor
    static func routeScanner(on screen: MainTabbarController, isLocked: @escaping () -> Bool,
                             holdForUnlock: @escaping () -> Void) {
        route(.scanner, on: screen, isLocked: isLocked, holdForUnlock: holdForUnlock)
    }

    /// The one way an entry that replaces the screen opens: refused while a send runs, with nothing dismissed; then
    /// every modal is cleared, and only once nothing is presented Home shows and the entry opens on `screen`. A
    /// newer entry meanwhile replaces it. Checked again once clear: locked meanwhile, it is held for the unlock; a
    /// send started meanwhile refuses it.
    @MainActor
    static func route(_ entry: ExternalSendEntry, on screen: ExternalSendEntryScreen, isLocked: @escaping () -> Bool,
                      holdForUnlock: @escaping () -> Void) {
        guard !refused(entry, over: screen) else { return }
        let isClearing = pendingRoute != nil
        if isClearing { DWLogger.log("External send: a newer scan or link replaces the one waiting to open") }
        pendingRoute = entry
        pendingHold = holdForUnlock
        guard !isClearing else { return }
        routeID += 1
        let id = routeID
        screen.clearModals {
            // A clear that ends after its route was cancelled (a wipe, a network switch) takes no newer route.
            guard id == routeID, let entry = pendingRoute else { return }
            // A send's outcome waiting for the unlock shows once the entry opened, over it, not under it.
            defer { DetachedSendOutcomes.deliver() }
            let hold = pendingHold
            pendingRoute = nil
            pendingHold = nil
            if isLocked() {
                DWLogger.log("External send: the app locked while a scan or link was routed, held for the unlock")
                hold?()
                return
            }
            guard !refused(entry, over: screen) else { return }
            // No wallet yet (setup) or a key migration: the tab bar is not on screen and nothing may open on it.
            guard screen.view.window != nil else {
                DWLogger.log("External send: a scan or link was dropped, the app shows no wallet")
                return
            }
            screen.showHomeForEntry()
            switch entry {
            case .link(let url): ExternalSendHostController.open(ScanInput(link: url), on: screen)
            case .scanned(let input): ExternalSendHostController.open(ScanInput(input), on: screen)
            case .scanner: screen.openScanner()
            }
        }
    }

    private static var pendingHold: (() -> Void)?
    /// The clear a pending route waits on; a cancelled route's clear ends with no entry.
    private static var routeID = 0

    /// The wallet was wiped or the network switched: an entry still waiting for the modals to clear opens nothing.
    @objc @MainActor
    static func cancelPendingRoute() {
        guard pendingRoute != nil else { return }
        DWLogger.log("External send: a scan or link waiting to open was dropped, the wallet changed")
        routeID += 1
        pendingRoute = nil
        pendingHold = nil
        // Not delivered here: the wallet generation moves only later in the wipe or switch. A send's outcome that
        // waited for the route stays observed, and the next unlock or activation shows it or discards it.
    }

    @MainActor
    private static func refused(_ entry: ExternalSendEntry, over screen: UIViewController) -> Bool {
        switch entry {
        case .link, .scanned:
            ExternalSendHostController.refusedWhileASendRuns(over: screen)
        case .scanner:
            ExternalSendHostController.refusedWhileASendRuns(over: screen, entry: "the scanner", startsAPayment: false)
        }
    }

    /// True when a send runs: the reader (the scanner, NFC) is not opened, and a Toast says to try again once it
    /// finishes.
    @objc(refusesReaderWhileASendRunsOver:) @MainActor
    static func refusesReaderWhileASendRuns(over presenter: UIViewController) -> Bool {
        ExternalSendHostController.refusedWhileASendRuns(over: presenter, entry: "a reader", startsAPayment: false)
    }
}

/// An entry that replaces the screen: a dash: link, a code scanned on the lock screen and held for the unlock, or
/// `dashwallet://scanqr`, which opens Home's scanner.
enum ExternalSendEntry {
    case link(URL)
    case scanned(DWPaymentInput)
    case scanner
}

/// The screen an entry replaces (the tab bar): it clears its modals, shows Home, and opens Home's scanner.
@MainActor
protocol ExternalSendEntryScreen: UIViewController {
    func clearModals(then continuation: @escaping () -> Void)
    func showHomeForEntry()
    func openScanner()
}

/// Dismisses everything presented over `owner`, then runs the continuations once nothing is; a clear under way is
/// joined. UIKit queues a dismissal behind a presentation or a dismissal it is animating; an interactive swipe in
/// progress is waited out on its coordinator first, so its end (finished or cancelled) is read again.
@MainActor
final class ModalClearer {
    private weak var owner: UIViewController?
    private var continuations: [() -> Void] = []

    init(_ owner: UIViewController) {
        self.owner = owner
    }

    func clear(then continuation: @escaping () -> Void) {
        continuations.append(continuation)
        guard continuations.count == 1 else { return }
        clearNext()
    }

    private func clearNext() {
        guard let owner else { return continuations.removeAll() }
        guard owner.presentedViewController != nil else {
            let ready = continuations
            continuations = []
            ready.forEach { $0() }
            return
        }
        // `animate` is false when the coordinator can no longer take a completion: the dismissal goes ahead at once.
        if let coordinator = owner.transitionCoordinator,
           coordinator.animate(alongsideTransition: nil, completion: { [weak self] _ in
               // Read again once the transition fully ended, not from inside its completion.
               DispatchQueue.main.async { self?.clearNext() }
           }) {
            return
        }
        owner.dismiss(animated: false) { [weak self] in self?.clearNext() }
    }
}

extension UIViewController {
    /// Being dismissed, or inside a container that is.
    var isInDismissal: Bool {
        sequence(first: self, next: \.parent).contains { $0.isBeingDismissed }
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

/// The outcomes of sends whose screen closed while they ran, kept until the unlocked app can show them: nothing shows on
/// the lock screen, and nothing waits on a window that is not there. Each one is shown once, over what is on screen
/// then, and only in the wallet it was sent from: a wallet switch, a network switch or a wipe in between discards it.
@MainActor
enum DetachedSendOutcomes {
    struct Notice {
        let style: ToastStyle
        let text: String?
        /// The merchant's callback, opened with the notice.
        let callbackURL: URL?
        /// `SwiftDashSDKWalletRuntime.activeWalletGeneration` the send was prepared under (the active one when the send
        /// recorded none).
        let walletGeneration: UInt64
        /// Set on an "in progress" Toast: it is skipped once its send's definite outcome superseded it.
        var progress: ExternalSendHostController.ProgressNotice?
        /// Runs once the notice has left the screen, or was dropped without showing.
        var onGone: (() -> Void)?
    }

    /// Whether the lock screen is up, or may come up: after the app resigned active, until the root decided the lock
    /// for the next activation (so no main-actor job that runs as the app turns active reads the previous answer).
    /// Replaced in tests.
    static var isLocked: () -> Bool = {
        WalletLifecycleOverlayPresenter.shared.lockScreenVisible
            || WalletLifecycleOverlayPresenter.shared.lockDecisionPending
    }
    /// Whether an on-screen outcome must wait: whenever the unlocked app is not active on screen. On the way back from
    /// the background the app is inactive before the root decides whether the lock comes up, so an inactive app waits
    /// too; Control Center then costs a Core send its transaction screen, shown as the Sent Toast. Replaced in tests.
    static var mustWait: () -> Bool = { !canShow() }
    /// Whether the app is active; replaced in tests.
    static var isAppActive: () -> Bool = { UIApplication.shared.applicationState == .active }
    /// Whether the unlocked app is on screen; replaced in tests.
    static var canShow: () -> Bool = { !isLocked() && isAppActive() }
    /// The controller a notice is shown over: the top of the app's main window (not whichever window is key: the
    /// lock window just stopped being it at the unlock), below an alert or a screen being dismissed, which would take
    /// the Toast with them. nil when there is none. Replaced in tests.
    static var presenter: () -> UIViewController? = {
        guard let window = UIApplication.shared.delegate?.window ?? nil, let root = window.rootViewController else {
            return nil
        }
        return ExternalSendHostController.toastPresenter(from: root)
    }
    static var currentWalletGeneration: () -> UInt64 = { SwiftDashSDKWalletRuntime.activeWalletGeneration }
    static var show: (Notice, UIViewController) -> Void = { notice, presenter in
        if let url = notice.callbackURL { UIApplication.shared.open(url) }
        guard let text = notice.text else {
            notice.onGone?()
            return
        }
        let toast = presenter.presentDashUIKitToast(style: notice.style, message: text, onGone: notice.onGone)
        notice.progress?.shownToast = toast
        // The Toast takes no focus: VoiceOver says it, the only word a failure after the screen closed gets.
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    private(set) static var pending: [Notice] = []
    private static var observers: [NSObjectProtocol] = []
    /// Where the unlock and the root's lock decision are posted; replaced in tests, so the app's own root does not
    /// answer a test's activation.
    static var center: NotificationCenter = .default

    static func post(_ notice: Notice) {
        pending.append(notice)
        deliver()
    }

    /// Shows what is pending when the unlocked app is on screen, otherwise waits for the next unlock, or for the root's
    /// lock decision on the next activation (`DWAppDidCheckLockOnActivationNotification`). Not for didBecomeActive
    /// itself: the lock state it would read can still be the previous activation's.
    static func deliver() {
        guard !pending.isEmpty else { return stopObserving() }
        // A routed entry is about to clear the modals and open over them: the route delivers once it opened.
        guard !ExternalSendLauncher.isRoutePending else {
            DWLogger.log("External send: an outcome waits for a scan or link to open")
            return observe()
        }
        guard canShow(), let presenter = presenter() else {
            DWLogger.log("External send: an outcome waits for the unlocked app")
            return observe()
        }
        let notices = pending
        pending = []
        stopObserving()
        let current = currentWalletGeneration()
        for notice in notices {
            guard notice.walletGeneration == current else {
                DWLogger.log("External send: an outcome was discarded, the wallet changed since its send")
                notice.onGone?()
                continue
            }
            if notice.progress?.isSuperseded == true {
                DWLogger.log("External send: the in-progress Toast was dropped, the outcome came first")
                notice.onGone?()
                continue
            }
            show(notice, presenter)
        }
    }

    private static func observe() {
        guard observers.isEmpty else { return }
        for name in [Notification.Name("DWAppDidUnlockNotification"),
                     Notification.Name("DWAppDidCheckLockOnActivationNotification")] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { deliver() }
            })
        }
    }

    private static func stopObserving() {
        observers.forEach(center.removeObserver)
        observers = []
    }

    #if DEBUG
    static func resetForTests() {
        pending = []
        stopObserving()
    }
    #endif
}
