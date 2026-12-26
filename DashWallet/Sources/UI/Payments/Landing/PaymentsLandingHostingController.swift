//
//  PaymentsLandingHostingController.swift
//  DashWallet
//

import Combine
import SwiftUI
import UIKit

@objc(DWPaymentsLandingHostingController)
final class PaymentsLandingHostingController: DWBasePayViewController {

    private let viewModel: PaymentsLandingViewModel
    /// The Internal tab's embedded transfer form. Un-pinned (free From/To
    /// pickers) on the full landing; the balance-row receive sheet pins the
    /// destination (`transferReceivePinned`), the send sheet pins the source
    /// (`transferSendFrom`).
    private let embeddedTransferViewModel: InternalTransferViewModel
    private let transferReceivePinned: Bool
    /// The Send tab's form. Pinned to the tapped balance as source for the
    /// balance-row send sheet (`transferSendFrom` then also pins the
    /// Internal tab's From card); un-pinned on the full landing.
    let embeddedSendViewModel: SendViewModel
    private let transferSendFrom: ChainNetwork?
    private lazy var hostingController: UIHostingController<PaymentsLandingScreen> = {
        let screen = PaymentsLandingScreen(
            viewModel: viewModel,
            onClose: { [weak self] in self?.dismiss(animated: true) },
            onDone: { [weak self] in self?.finishReceiving() },
            onCopyAddress: { [weak self] in self?.copyCurrentAddress() },
            onShareAddress: { [weak self] in self?.shareCurrentAddress() },
            onSpecifyAmount: { [weak self] in self?.pushSpecifyAmount() },
            onViewTransaction: { [weak self] txid in self?.showTransaction(txid: txid) },
            onScanQR: { [weak self] in self?.performScanQRCodeAction() },
            embeddedTransferViewModel: embeddedTransferViewModel,
            onTransferCompleted: { [weak self] in
                guard let self else { return }
                // In the Payments tab the landing is a child, not presented:
                // nothing leaves, and the form follows the transfer's outcome.
                if self.isPresentedModally {
                    self.dismiss(animated: true)
                } else {
                    self.embeddedTransferViewModel.keepFormAfterHandOff()
                }
            },
            transferSendFrom: transferSendFrom,
            transferReceivePinned: transferReceivePinned,
            embeddedSendViewModel: embeddedSendViewModel,
            onSendContinue: { [weak self] in
                guard let self else { return }
                self.pushExternalSendSource(
                    viewModel: self.embeddedSendViewModel,
                    onSendCompleted: { [weak self] in self?.finishSendFlow() })
            },
            onSendToAddress: { [weak self] in self?.pushSendToAddress() },
            onSendToUsername: { [weak self] in self?.pushSendToContact() },
            onSwapToCrypto: { [weak self] in self?.presentDashDEXAfterAuthentication() },
            onCloseLanding: { [weak self] in self?.leaveLanding() },
            showsHeader: showsHeader)
        return UIHostingController(rootView: screen)
    }()

    /// False for the balance-row receive sheet (grabber + hero selector
    /// only); the full-screen landing keeps its X + title row.
    private let showsHeader: Bool

    private static let shieldedBalanceTimingShownKey = "DWShieldedBalanceTimingShown"

    private var cancellables = Set<AnyCancellable>()
    /// Set while the receive flow pushes one of its OWN steps.
    ///
    /// Specify Amount is not somewhere else — it is the next screen of the same
    /// receive, and the address it is naming an amount for is the one the
    /// session was armed on. Without this the landing's `viewWillDisappear`
    /// suspends watching the moment that screen is pushed, so nothing is
    /// detected while the user is on the very screen they are handing over.
    private var isPushingReceiveStep = false
    /// Whether this landing is the screen the user is on. Gates the Send
    /// tab's pasteboard reads: unlike the receive session, a pushed step is
    /// not "still here" for the clipboard, so this one tracks plain
    /// appearance and ignores `isPushingReceiveStep`.
    private(set) var isSurfaceOnScreen = false
    /// The specify-amount sheet while it is up, so a receipt can dismiss it.
    private weak var requestAmountController: RequestAmountHostingController?
    /// The destination the Specify-amount step was opened for.
    private var specifyAmountDestination: AmountRequestDestination?
    /// The typed amount was dropped because its destination changed. Shown as
    /// a toast once the landing is back on screen: the toast hides itself on a
    /// timer, which must not run out behind the step being closed.
    private var destinationChangedToastPending = false
    /// Kept apart from `cancellables`: these live exactly as long as that sheet
    /// does, and are dropped with it rather than for the screen's lifetime.
    private var requestAmountObservers = Set<AnyCancellable>()
    /// Live for as long as a receive step is pushed — the sheet is optional
    /// within that, and the return has to happen with or without it.
    private var receiveStepObservers = Set<AnyCancellable>()
    /// The Internal tab was activated before the landing finished appearing
    /// (e.g. it is the initial tab) — present the timing sheet from
    /// `viewDidAppear` instead of against a view that isn't on screen yet.
    private var timingSheetPendingAppearance = false
    /// Whether this appearance already began its Receive session, so a
    /// repeated `viewWillAppear` within one arrival begins only one.
    private var hasBegunSessionForAppearance = false
    /// Set by `didEnterBackground`: only a return from the background is a
    /// gain of focus, not `willResignActive` (Control Center, banners).
    private var wentToBackground = false

    @objc
    init(activeTab: Int) {
        let resolved = PaymentsLandingTab.allCases.first { $0.rawValue == Self.tabRawValue(for: activeTab) }
            ?? .send
        self.viewModel = PaymentsLandingViewModel(activeTab: resolved)
        // The full landing's Internal tab is the transfer form itself,
        // un-pinned: free From and To pickers.
        self.embeddedTransferViewModel = InternalTransferViewModel()
        self.transferReceivePinned = false
        // The full landing's Send tab is the send form itself (un-pinned:
        // full From picker) — same form the balance-row sheet embeds.
        self.embeddedSendViewModel = SendViewModel()
        self.transferSendFrom = nil
        self.showsHeader = true
        super.init(nibName: nil, bundle: nil)
    }

    /// `receiveNetwork` preselects the Receive tab's Core/Platform/Shielded
    /// toggle — the balance-row receive arrows open the landing on the
    /// balance the user tapped. `visibleTabs` narrows the hero selector
    /// (the receive/send sheets show two tabs), and `embedInternalTransfer`
    /// makes the Internal tab the transfer form itself rather than the
    /// action-row list.
    ///
    /// `sendNetwork` builds the balance-row SEND sheet: the Send tab's form
    /// is pinned to that balance as source, and the embedded transfer form
    /// pins it as the From card (destination picked on the To rows). Without
    /// it, the Send tab still embeds the form, just un-pinned (full From
    /// picker).
    ///
    /// `viewModel` replaces the one built from the other arguments; the
    /// controller tests pass a preview model.
    init(activeTab: PaymentsLandingTab,
         receiveNetwork: ChainNetwork = .core,
         visibleTabs: [PaymentsLandingTab] = PaymentsLandingTab.allCases,
         embedInternalTransfer: Bool = false,
         sendNetwork: ChainNetwork? = nil,
         showsHeader: Bool = true,
         allowsTransactionDetails: Bool = true,
         isQuickReceive: Bool = false,
         viewModel: PaymentsLandingViewModel? = nil) {
        self.viewModel = viewModel ?? PaymentsLandingViewModel(
            activeTab: activeTab,
            network: ReceiveOption(receiveNetwork),
            visibleTabs: visibleTabs,
            allowsTransactionDetails: allowsTransactionDetails,
            isQuickReceive: isQuickReceive)
        self.showsHeader = showsHeader
        self.embeddedSendViewModel = SendViewModel(pinnedSource: sendNetwork)
        self.transferSendFrom = sendNetwork
        let transferViewModel = InternalTransferViewModel()
        if let sendNetwork {
            transferViewModel.applySendRoute(from: sendNetwork)
            self.transferReceivePinned = false
        } else if embedInternalTransfer {
            transferViewModel.applyReceiveRoute(into: receiveNetwork)
            self.transferReceivePinned = true
        } else {
            // Free-form landing: no pinned endpoint.
            self.transferReceivePinned = false
        }
        self.embeddedTransferViewModel = transferViewModel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The lock screen's Quick Receive sheet: the landing narrowed to the
    /// Receive tab, whose Transparent/Platform/Shielded toggle works
    /// pre-auth (address derivation needs no unlock — same posture as the
    /// legacy quick-receive screen this replaces). Receive-only on
    /// purpose: no send/transfer surface while locked.
    @objc static func quickReceiveController() -> UIViewController {
        let controller = PaymentsLandingHostingController(
            activeTab: .receive,
            visibleTabs: [.receive],
            showsHeader: false,
            allowsTransactionDetails: false,
            isQuickReceive: true)
        let navigationController = BaseNavigationController(rootViewController: controller)
        navigationController.isNavigationBarHidden = true
        navigationController.isModalInPresentation = false
        if let sheet = navigationController.sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
        }
        return navigationController
    }

    override func viewDidLoad() {
        if payModel == nil {
            payModel = DWPayModel()
        }
        super.viewDidLoad()
        view.backgroundColor = .dw_background()

        // Reads need both halves: this landing on screen (a pushed send step
        // or a dismissal revokes it, and the model is reused by those steps)
        // and the Send tab selected. The tab check alone is not enough — the
        // outgoing form stays alive through its slide-out transition.
        embeddedSendViewModel.isClipboardReadAllowed = { [weak self] in
            guard let self else { return false }
            return self.isSurfaceOnScreen && self.viewModel.activeTab == .send
        }

        addChild(hostingController)
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        hostingController.view.backgroundColor = .clear
        view.addSubview(hostingController.view)
        NSLayoutConstraint.activate([
            hostingController.view.topAnchor.constraint(equalTo: view.topAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        hostingController.didMove(toParent: self)

        observeReturnFromBackground()

        // Receive sheet: keep the pinned transfer route in lockstep with
        // the receive toggle, so the fixed To card and the executed
        // transfer can never disagree. (`$network` republishes the current
        // value on subscription, covering the initial state too.)
        if transferReceivePinned {
            viewModel.$network
                .receive(on: RunLoop.main)
                .sink { [weak self] option in
                    // Identity is not a transfer endpoint: the route stays on the last chain.
                    guard let network = option.chainNetwork else { return }
                    self?.embeddedTransferViewModel.applyReceiveRoute(into: network)
                }
                .store(in: &cancellables)
        }

        // First-time transfer-timing education, free-form landing only —
        // the balance-row sheets never showed it and keep that behavior.
        if transferSendFrom == nil && !transferReceivePinned {
            viewModel.$activeTab
                .receive(on: RunLoop.main)
                .sink { [weak self] tab in
                    guard let self, tab == .internalTransfer else { return }
                    if self.view.window == nil {
                        self.timingSheetPendingAppearance = true
                    } else {
                        self.presentTransferTimingSheetIfNeeded()
                    }
                }
                .store(in: &cancellables)

            // The endpoints move after the tab opens — the form starts on one
            // route and the user picks another — and the sheet is gated on a
            // shielded end. Watching the tab alone would mean anyone who
            // arrived on a transparent route never saw it at all.
            //
            // `objectWillChange` fires before the value lands, so the check is
            // deferred a turn to read the new endpoints. It is cheap and
            // self-limiting: the first thing it does is consult the flag.
            embeddedTransferViewModel.objectWillChange
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    guard let self, self.view.window != nil else { return }
                    self.presentTransferTimingSheetIfNeeded()
                }
                .store(in: &cancellables)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Also on the way back from a pushed step, which restored the bar on
        // its own way out.
        applyTabBarVisibility()
        // Arriving — from another tab, from Home or from the lock screen — is
        // a gain of focus for Receive. Back from a pushed step is one too, but
        // it begins in `viewDidAppear`: until the return is complete the step
        // is still watching the address its amount was typed for, and a swipe
        // back that is cancelled leaves the user on the step.
        if !isPushingReceiveStep {
            beginSessionForAppearance()
        }
    }

    private func beginSessionForAppearance() {
        guard !hasBegunSessionForAppearance else { return }
        hasBegunSessionForAppearance = true
        viewModel.beginReceiveSession()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        hasBegunSessionForAppearance = false
        // Another tab, a pop, a dismissal, or a pushed step of the receive
        // flow; a sheet this screen presents leaves it in place and never
        // gets here. Did-, not will-disappear: a cancelled swipe back or
        // sheet drag never gets here either.
        viewModel.receiveDidDisappear(pushingReceiveStep: isPushingReceiveStep)
    }

    /// A return from the background while Receive is on screen with nothing
    /// over it is a gain of focus. `didBecomeActive` alone is not: Control
    /// Center, the notification shade and system prompts only resign active.
    private func observeReturnFromBackground() {
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.wentToBackground = true }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.wentToBackground else { return }
                self.wentToBackground = false
                guard self.isSurfaceOnScreen, self.presentedViewController == nil else { return }
                self.viewModel.beginReceiveSession()
            }
            .store(in: &cancellables)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Programmatic dismissal does not call
        // `presentationControllerDidDismiss`. Clear the explicit sheet pause
        // here as well so returning from transaction details can resume the
        // same receive session (or start a fresh "Receive another" session).
        viewModel.setReceiptWatchingObscured(false)
        isSurfaceOnScreen = true
        embeddedSendViewModel.refreshClipboardSuggestion()
        isPushingReceiveStep = false
        receiveStepObservers.removeAll()
        beginSessionForAppearance()
        viewModel.setReceiveSurfaceVisible(true)
        if destinationChangedToastPending {
            destinationChangedToastPending = false
            // Says nothing to someone sent to another tab meanwhile.
            viewModel.showsDestinationChangedToast = viewModel.activeTab == .receive
        }
        if timingSheetPendingAppearance {
            timingSheetPendingAppearance = false
            presentTransferTimingSheetIfNeeded()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Set before the receive-step exemption below: for the clipboard,
        // every way of leaving this screen counts, pushed step included.
        isSurfaceOnScreen = false
        // Going off screen cancels the toast's timer, which would leave it up
        // for the next visit.
        viewModel.showsDestinationChangedToast = false
        // Stepping deeper into the receive flow is not leaving it. Everything
        // else — a tab change, a dismissal, a pop — still puts the session to
        // sleep.
        guard !isPushingReceiveStep else { return }
        viewModel.setReceiveSurfaceVisible(false)
        // Leaving for another tab, or being dismissed — either way the bar is
        // not ours to keep hidden. A pushed step hides it for itself.
        if presentingViewController == nil {
            tabBarController?.setTabBarHidden(false, animated: false)
        }
    }

    // MARK: - Actions

    /// Copies only. The "Copied" toast is drawn by the SwiftUI screen — this
    /// controller has no view of its own to hang it on that isn't behind the
    /// tab bar.
    private func copyCurrentAddress() {
        viewModel.copyCurrentAddressToPasteboard()
    }

    private func shareCurrentAddress() {
        guard let address = viewModel.currentAddress else { return }
        // The share control lives in the SwiftUI hierarchy, so there is no
        // sender view to anchor to — the helper's centred default carries the
        // popover anchor iPad requires.
        viewModel.setReceiptWatchingObscured(true)
        dw_presentActivityViewController(
            activityItems: [address],
            dismissal: { [weak self] in
                self?.viewModel.setReceiptWatchingObscured(false)
                // Closing the Share sheet, shared or not, is a gain of focus.
                self?.viewModel.beginReceiveSession()
            })
    }

    func pushSpecifyAmount() {
        specifyAmountDestination = viewModel.amountRequestDestination
        destinationChangedToastPending = false
        let specify = SpecifyAmountViewController.controller()
        specify.delegate = self
        isPushingReceiveStep = true
        observeReceiptWhileOnReceiveStep()
        pushWithoutTabBar(specify)
    }

    /// Bring the user back to the receipt from wherever in the receive flow
    /// they are standing.
    ///
    /// Armed by the push, not by the sheet: the sheet is optional — Specify
    /// Amount can be sat on with nothing over it — and a receipt arriving there
    /// used to leave the user one screen short of the thing they were waiting
    /// for, with no way to know it had happened.
    private func observeReceiptWhileOnReceiveStep() {
        receiveStepObservers.removeAll()

        viewModel.$receipt
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.receiveStepObservers.removeAll()
                self.leaveReceiveStep()
            }
            .store(in: &receiveStepObservers)

        // The step and its request sheet are for the destination captured on
        // the push. When the option or its address changes under them (a
        // wallet, network or identity change, or a Platform address rotation
        // without a session), they leave too: the sheet's QR would still show
        // the old address while the watch follows the new one, so a payment to
        // it could raise no Receipt. The toast says why the amount is gone.
        viewModel.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.specifyAmountDestination != self.viewModel.amountRequestDestination else { return }
                self.receiveStepObservers.removeAll()
                self.destinationChangedToastPending = true
                self.leaveReceiveStep()
            }
            .store(in: &receiveStepObservers)
    }

    /// Close the request sheet or the step's currency list, if one is up, then pop back to the landing.
    ///
    /// A push or presentation still running is waited out first: UIKit drops a
    /// pop or dismissal sent during one, and nothing would send it again.
    private func leaveReceiveStep() {
        // Asked of the step: it finds the list whether the step or a container
        // above it ended up presenting it.
        let stepModal: UIViewController? = requestAmountController
            ?? navigationController?.topViewController?.presentedViewController as? LocalCurrencyModalController
        if let transition = stepModal?.transitionCoordinator ?? navigationController?.transitionCoordinator,
           transition.animate(alongsideTransition: nil, completion: { [weak self] _ in self?.leaveReceiveStep() }) {
            return
        }
        guard let stepModal else {
            returnToLandingFromReceiveStep()
            return
        }
        // The modal first, then the step under it — dismissing and popping in
        // the same turn runs the two animations over each other.
        requestAmountObservers.removeAll()
        requestAmountController = nil
        dismissStepModal(stepModal) { [weak self] in
            self?.returnToLandingFromReceiveStep()
        }
    }

    /// Dismissed from its presenter, not from the modal itself: when the request
    /// sheet has presented Share, `sheet.dismiss` closes only Share and leaves the
    /// request's QR on screen.
    private func dismissStepModal(_ modal: UIViewController, completion: @escaping () -> Void) {
        (modal.presentingViewController ?? modal).dismiss(animated: true, completion: completion)
    }

    /// The base class routes a scanned payment straight into the payment
    /// processor. A scan on the landing fills the send FORM instead, so
    /// destination-type detection and the From picker apply to scanned
    /// addresses exactly like typed/pasted ones.
    ///
    /// Where that form is depends on the mode. The balance-row send sheet
    /// embeds it as its Send tab, and the scan goes straight in. On the picker
    /// landing the Send tab is a card list — "Scan Dash QR" sits next to "Send
    /// to Dash address" — and `embeddedSendViewModel` backs nothing on screen:
    /// filling it left the user on the same three rows with no sign the scan
    /// had been read. There the scan pushes the send form carrying it, which is
    /// where the sibling row goes.
    override func didScanPaymentInput(_ paymentInput: DWPaymentInput) {
        dismiss(animated: true) { [weak self] in
            guard let self else { return }

            if self.transferSendFrom != nil {
                if !self.embeddedSendViewModel.ingestScannedInput(paymentInput) {
                    self.processPaymentInput(paymentInput)
                }
                return
            }

            // A BIP70 request carries a fetched confirmation rather than an
            // address, so there is nothing to open the form with.
            guard SendViewModel.scannedAddress(in: paymentInput) != nil else {
                self.processPaymentInput(paymentInput)
                return
            }

            let controller = SendScreenViewController()
            controller.prefill(scannedInput: paymentInput)
            self.pushScannedSend(controller)
        }
    }

    /// Open a scanned send on the From picker, with the address step behind it.
    ///
    /// The address step asks for the one thing the scan has already answered,
    /// and a QR's BIP21 amount is invisible until the step after that — so a
    /// scan used to land on a screen that looked like it had read neither. The
    /// stack is built in one transition rather than pushed twice, so the
    /// skipped step never appears; back (and the address summary's edit tap)
    /// still returns to it, which is where a misread address is corrected.
    ///
    /// An address that did not decode keeps the address step: it is the screen
    /// that says so.
    private func pushScannedSend(_ controller: SendScreenViewController) {
        guard let navigationController else { return }
        guard controller.hasResolvedDestination else {
            navigationController.pushViewController(controller, animated: true)
            return
        }
        navigationController.setViewControllers(
            navigationController.viewControllers + [controller, controller.makeSourceStep()],
            animated: true)
    }

    /// First-ever visit to the free-form Internal tab: explain transfer
    /// timing before the user composes a transfer. The form is already
    /// embedded underneath; "I got it" (not the X) acknowledges for good.
    /// Puts the landing on `tab` without rebuilding it — the tab-bar entry
    /// points select this controller rather than presenting a copy.
    func select(tab: PaymentsLandingTab) {
        viewModel.activeTab = tab
    }

    #if DASHPAY
    /// "Send to username" → the contact picker, as a step of THIS flow.
    ///
    /// Pushed like the sibling "Send to Dash address" row, so the two read the
    /// same way: pick who, then say how much, then send. Picking a contact
    /// pushes the amount step, which spends through
    /// `WalletSendService.prepareContactPayment` and `broadcastContactPayment`.
    ///
    /// It used to switch to the contacts TAB and stop there, leaving the user
    /// to find the person themselves and pay from their profile sheet — a row
    /// on the Send screen that did not send. That tab, and the profile sheet's
    /// own Pay button, are untouched.
    private func pushSendToContact() {
        pushWithoutTabBar(SendToContactPickerViewController())
    }
    #else
    private func pushSendToContact() {}
    #endif

    /// The tab bar controller this landing belongs to.
    ///
    /// `tabBarController` alone is not enough any more: the landing is
    /// presented as a sheet, and a presented controller is outside the tab
    /// bar's hierarchy, so that property is nil. Walking the presenter chain
    /// finds it whether this was pushed inside a tab or shown over one.
    private var mainTabBarController: MainTabbarController? {
        if let tabBarController = tabBarController as? MainTabbarController {
            return tabBarController
        }
        // Searched down from the window's root, not up the presenter chain:
        // the presenter is whichever screen happened to call `present`, and
        // the window root is a container rather than the tab bar itself.
        return view.window?.rootViewController?.dw_firstTabBarController() as? MainTabbarController
    }

    /// Every route's send ends here once it left as sent (it went out, or
    /// may have). This landing keeps its Send form, so the form must not
    /// stay ready to submit the same payment again.
    /// A payment the form did not hand off (one the payment processor took
    /// straight from a scan, NFC, the pasteboard or a link) leaves its draft
    /// alone.
    override func finishSendFlow() {
        if embeddedSendViewModel.isSendHandedOff { embeddedSendViewModel.clearAfterSend() }
        super.finishSendFlow()
    }

    /// The X above the Internal form. Dismisses where something presented this
    /// landing, and leaves for the history where nothing did — as the payments
    /// tab's root, `dismiss` is a no-op, which is the bug the receive receipt's
    /// Done button had.
    private func leaveLanding() {
        if isPresentedModally {
            dismiss(animated: true)
        } else {
            mainTabBarController?.showHome()
        }
    }

    /// Whether this landing was presented rather than being the payments tab's
    /// own root.
    ///
    /// Asked of the navigation controller as well as of self: every modal
    /// presentation of this screen wraps it in a `BaseNavigationController`, so
    /// the container is what UIKit presented. `presentingViewController` does
    /// resolve through the container, but naming both makes the intent survive
    /// a future re-parenting rather than depending on that inheritance.
    private var isPresentedModally: Bool {
        presentingViewController != nil || navigationController?.presentingViewController != nil
    }

    /// The tab bar goes while the landing is up, and the X above the selector
    /// takes its place as the way out.
    ///
    /// The Internal tab forced the question — it embeds the transfer form now,
    /// and its keypad and Continue button were sharing the bottom of the screen
    /// with the bar, which the payments tab's own rule already forbids: the bar
    /// is gone from the first step that asks for an amount. Hiding it on that
    /// tab alone, though, would flicker the chrome in and out as the user moved
    /// between the three, so it goes for the whole landing.
    ///
    /// Only meaningful on the tab. The balance-row sheets are presented and
    /// have no tab bar to hide.
    private func applyTabBarVisibility() {
        guard let tabBarController, presentingViewController == nil else { return }
        tabBarController.setTabBarHidden(true, animated: true)
    }

    /// Where Done on a receive receipt goes.
    ///
    /// Presented as a sheet there is something to dismiss; as the payments
    /// tab's root there is not — `dismiss` was a no-op, which is why the button
    /// appeared dead. Leaving for the history is what finishing means there,
    /// and it is where the receipt's transaction shows up.
    private func finishReceiving() {
        if isPresentedModally {
            dismiss(animated: true)
        } else {
            mainTabBarController?.showHome()
        }
    }

    /// Mirror the session into the specify-amount sheet, and close that sheet
    /// the moment a payment lands — the receipt is on the surface behind it,
    /// and a QR for an amount just paid would be the stalest thing on screen.
    private func observeReceiptWhileRequestingAmount(_ controller: RequestAmountHostingController) {
        requestAmountObservers.removeAll()

        viewModel.$isWatchingForReceipt
            .receive(on: RunLoop.main)
            .sink { [weak controller] watching in
                controller?.setWatchingForReceipt(watching)
            }
            .store(in: &requestAmountObservers)

    }

    /// Pop back to the landing from a pushed receive step, if that is where we
    /// are. `isPushingReceiveStep` is the flag for exactly that state, and
    /// `viewDidAppear` clears it on arrival.
    ///
    /// The pop targets the STACK MEMBER holding this controller, not this
    /// controller. In the payments tab the landing is a child of
    /// `PaymentsTabRootController`, which is what the navigation stack
    /// actually contains; presented, it is the navigation controller's own
    /// root. Popping to `self` therefore named a controller that is not in the
    /// stack at all, and UIKit had nothing to pop to — the sheet closed and
    /// nothing else moved.
    private func returnToLandingFromReceiveStep() {
        guard isPushingReceiveStep, let navigationController else { return }

        let host = navigationController.viewControllers.first { controller in
            controller === self || controller.children.contains { $0 === self }
        }
        guard let host, navigationController.topViewController !== host else { return }

        navigationController.popToViewController(host, animated: true)
    }

    /// Send card → the address-entry form. Pushed rather than embedded: the
    /// landing's Send tab is now the destination picker, not the form.
    private func pushSendToAddress() {
        pushWithoutTabBar(SendScreenViewController())
    }

    /// Everything the landing pushes is a step in a flow and takes the whole
    /// screen. Every landing sits in a `BaseNavigationController`, which hides
    /// the tab bar on each push above the root.
    private func pushWithoutTabBar(_ controller: UIViewController) {
        navigationController?.pushViewController(controller, animated: true)
    }

    /// Whether a shielded balance is one of the transfer's two ends.
    ///
    /// The sheet explains why a shielded transfer takes longer, so it has
    /// nothing to say about a route that does not touch one.
    private var transferTouchesShieldedBalance: Bool {
        embeddedTransferViewModel.source == .shielded
            || embeddedTransferViewModel.destination == .balance(.shielded)
    }

    private func presentTransferTimingSheetIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: Self.shieldedBalanceTimingShownKey),
              viewModel.activeTab == .internalTransfer,
              transferTouchesShieldedBalance,
              presentedViewController == nil
        else { return }
        // Written on presentation, not on the confirm button. The sheet is a
        // `pageSheet` and can be swiped away; recording it only when the button
        // is tapped meant anyone who dismisses that way was told again, and
        // again, every time they opened the tab. "Shown once" is the rule, and
        // showing it is what satisfies it.
        UserDefaults.standard.set(true, forKey: Self.shieldedBalanceTimingShownKey)
        viewModel.setReceiptWatchingObscured(true)
        let host = UIHostingController(
            rootView: TransferTimingSheet(onConfirm: { [weak self] in
                self?.dismiss(animated: true) {
                    self?.viewModel.setReceiptWatchingObscured(false)
                }
            }))
        host.modalPresentationStyle = .pageSheet
        // Fill the whole sheet, including the bottom safe-area strip, with the
        // sheet background — the detent paints that strip itself.
        host.view.backgroundColor = UIColor(Color.dash.primaryBackground)

        if let sheet = host.sheetPresentationController {
            // `BottomSheet` draws its own grabber.
            sheet.prefersGrabberVisible = false
            if #unavailable(iOS 26.0) {
                sheet.preferredCornerRadius = 24
            }
            // SwiftUI's `.presentationDetents` does not bridge to a
            // `UIHostingController` presented with `present()` — UIKit falls
            // back to `.large` — so the content is measured here and given a
            // matching detent. Mirrors `HomeViewController`'s reminder sheet.
            if #available(iOS 16.0, *) {
                let width = view.bounds.width
                let bottomInset = view.window?.safeAreaInsets.bottom ?? 0
                let contentHeight = host
                    .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
                    .height
                sheet.detents = [.custom { context in
                    min(contentHeight + bottomInset, context.maximumDetentValue)
                }]
            } else {
                sheet.detents = [.medium()]
            }
        }
        present(host, animated: true) { [weak self, weak host] in
            host?.presentationController?.delegate = self
        }
    }

    private func showTransaction(txid: Data) {
        guard viewModel.allowsTransactionDetails,
              let transaction = SwiftDashSDKWalletSource
                  .fetch(txids: Set([txid]))?.transactions.first
        else { return }
        viewModel.setReceiptWatchingObscured(true)
        let controller = ReceiptTransactionDetailViewController(model: TxDetailModel(transaction: transaction))
        controller.onDismiss = { [weak self] in
            self?.viewModel.setReceiptWatchingObscured(false)
        }
        let navigationController = BaseNavigationController(rootViewController: controller)
        present(navigationController, animated: true) { [weak self, weak navigationController] in
            navigationController?.presentationController?.delegate = self
        }
    }

    private static func tabRawValue(for objcCase: Int) -> String {
        switch objcCase {
        case 0: return PaymentsLandingTab.receive.rawValue
        case 1: return PaymentsLandingTab.internalTransfer.rawValue
        case 2: return PaymentsLandingTab.send.rawValue
        default: return PaymentsLandingTab.send.rawValue
        }
    }
}

// MARK: NavigationBarDisplayable

// Without this, BaseNavigationController's willShow pass re-shows the
// (transparent) navigation bar — its safe-area inset was pushing the
// whole landing content ~50pt down in both the sheet and full-screen
// presentations. The landing draws its own chrome; no bar, no back button.
extension PaymentsLandingHostingController: NavigationBarDisplayable {
    var isBackButtonHidden: Bool { true }
    var isNavigationBarHidden: Bool { true }
}

// MARK: SpecifyAmountViewControllerDelegate

extension PaymentsLandingHostingController: SpecifyAmountViewControllerDelegate {
    func specifyAmountViewController(_ vc: SpecifyAmountViewController, didInput amount: UInt64) {
        // A SwiftUI sheet that sizes its own detent.
        //
        // The session keeps running behind THIS sheet, unlike every other one
        // the landing presents.
        //
        // #1041 suspends watching whenever something covers the receive UI, and
        // for the share sheet or transaction details that is right — the user
        // is not presenting anything. This sheet is the opposite: a QR with the
        // amount already in it, held up for someone to pay. Pausing detection
        // on the handoff surface would pause it exactly where the feature is
        // for. Nothing is lost either way — the session's baseline survives a
        // suspend — but the sheet could not say it was watching, and could not
        // get out of the way when the payment landed.
        //
        // Core's request follows the next unused address and carries fiat and
        // username; the other options put the amount on the address or ID the
        // card shows.
        //
        // The request goes only to the destination the amount was typed for.
        // If the option or its address changed while the step was open, the
        // user is taken back to the card, which shows the current one, and a
        // toast says why the typed amount is gone.
        guard let destination = specifyAmountDestination,
              destination == viewModel.amountRequestDestination else {
            destinationChangedToastPending = true
            leaveReceiveStep()
            return
        }
        let (model, addressCaption, showsShieldedFallbackWarning) = amountRequest(to: destination, amount: amount)
        let requestController = RequestAmountHostingController.present(
            from: self,
            model: model,
            addressCaption: addressCaption,
            showsShieldedFallbackWarning: showsShieldedFallbackWarning,
            delegate: self)
        requestAmountController = requestController
        requestController.setWatchingForReceipt(viewModel.isWatchingForReceipt)
        observeReceiptWhileRequestingAmount(requestController)
    }

    /// The model behind the request sheet, its address caption when it is not
    /// Core's, and whether the sheet warns about a fallback address. Quick Receive runs before unlock, so its Core request
    /// carries no username.
    func amountRequest(
        to destination: AmountRequestDestination,
        amount: UInt64
    ) -> (model: DWReceiveModelProtocol, addressCaption: String?, showsShieldedFallbackWarning: Bool) {
        switch destination {
        case .core:
            return (DWReceiveModel(amount: amount, showsUsername: !viewModel.isQuickReceive), nil, false)
        case let .option(option, address, isShieldedFallback):
            let request = OptionAmountRequestModel(address: address, amount: amount, option: option)
            return (request, request.addressCaption, isShieldedFallback)
        }
    }
}

// MARK: RequestAmountHostingControllerDelegate

extension PaymentsLandingHostingController: RequestAmountHostingControllerDelegate {
    /// The requested amount arrived, which this sheet notices through its own
    /// balance-change observer. Getting out of the way is all that is left to
    /// do: the attended receipt on the surface behind already says what landed,
    /// with the rail, the status and the transaction.
    ///
    /// It used to pop the navigation stack and raise an info HUD as well. Both
    /// were written for a landing that had been PUSHED — as the payments tab's
    /// root there is nothing to pop, and that HUD went onto the navigation
    /// controller's view, where it drew underneath the tab bar as an
    /// unidentifiable smudge.
    func requestAmountHostingController(
        _ controller: RequestAmountHostingController,
        didReceiveAmountWithInfo info: String
    ) {
        dismissStepModal(controller) {
            // No un-obscuring: this sheet never suspended the session. What
            // does end here is the sheet's own mirroring of it.
            self.requestAmountObservers.removeAll()
            self.requestAmountController = nil
        }
    }
}

// MARK: UIAdaptivePresentationControllerDelegate

extension PaymentsLandingHostingController: UIAdaptivePresentationControllerDelegate {
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        viewModel.setReceiptWatchingObscured(false)
    }
}

/// `UIAdaptivePresentationControllerDelegate` is only notified for interactive
/// dismissals. Transaction details close themselves programmatically, so carry
/// that completion back to the attended receive session explicitly.
private final class ReceiptTransactionDetailViewController: TXDetailViewController {
    var onDismiss: (() -> Void)?

    override func closeAction() {
        let onDismiss = onDismiss
        dismiss(animated: true, completion: onDismiss)
    }
}
