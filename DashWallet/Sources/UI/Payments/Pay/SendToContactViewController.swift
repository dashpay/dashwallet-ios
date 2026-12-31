//
//  SendToContactViewController.swift
//  DashWallet
//
//  UIKit host for "Send to username" step one. For Core, step two is the shared
//  `ExternalSendAmountScreen`, pushed by `pushExternalSendAmount` — the same
//  amount step an address send ends on. For Shielded, `UsernamePayPresenter`
//  presents the standard send flow, whose amount step is `SendAmountScreen`.
//

#if DASHPAY

import DashUIKit
import SwiftUI
import UIKit

/// The "Send to username" picker.
///
/// A `DWBasePayViewController` because that is where the send-success
/// presentation and the Close handling behind it live: the amount step this
/// pushes is a plain hosting controller, and the pay-to-contact call it runs
/// reports back here.
final class SendToContactPickerViewController: DWBasePayViewController, NavigationBarDisplayable {
    var isBackButtonHidden: Bool { true }
    var isNavigationBarHidden: Bool { true }

    private let viewModel = SendToContactPickerViewModel()
    private let presenter = UsernamePayPresenter(logName: "Send to username")

    private lazy var hostingController: UIHostingController<SendToContactPickerScreen> = {
        let screen = SendToContactPickerScreen(
            viewModel: viewModel,
            onBack: { [weak self] in self?.navigationController?.popViewController(animated: true) },
            onSelect: { [weak self] contact in self?.select(contact) },
            onSelectUser: { [weak self] user in self?.select(user) })
        return UIHostingController(rootView: screen)
    }()

    override func viewDidLoad() {
        // `DWBasePayViewController.viewDidLoad` asserts on a nil pay model; the
        // picker never uses it, but the base class builds its payment
        // controller around one.
        if payModel == nil {
            payModel = DWPayModel()
        }
        super.viewDidLoad()
        view.backgroundColor = .dw_background()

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
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // The contacts tab owns the periodic DashPay sync; this stack never
        // runs it, so rebuild the snapshot from SwiftData on the way in —
        // otherwise the picker shows whatever the last visit to that tab left.
        viewModel.refresh()
        PayerScope.readUsernamesIfUnknown()
    }

    /// Every contact row opens the pay choice, which alone decides whether Core is offered.
    private func select(_ contact: PickedContact) {
        viewModel.logPick(isContact: true)
        presentPayChoice(for: contact)
    }

    private func select(_ user: UsernameSearch.Found) {
        viewModel.logPick(isContact: false)
        presentPayChoice(for: user)
    }

    /// Someone who is not a contact gets the pay choice with Shielded only (pay-any-username AC-01, AC-03).
    private func presentPayChoice(for user: UsernameSearch.Found) {
        present(ContactPayChoiceViewModel(
            identityId: user.identityId, username: user.username, reader: ContactRecipientReader(),
            profiles: ContactProfileRefresher()))
    }

    /// SCR-02 as a sheet over the picker: Core continues to today's payment, Shielded opens Send for the contact.
    private func presentPayChoice(for contact: PickedContact) {
        present(ContactPayChoiceViewModel(
            picked: contact, reader: ContactRecipientReader(), profiles: ContactProfileRefresher()))
    }

    /// A payment from here ends over Home (the Send flow's `.root` origin), so the picker never closes under it.
    private func present(_ choice: ContactPayChoiceViewModel) {
        guard presenter.tapPay() else { return }
        presenter.open(
            choice, over: self, origin: .root,
            openCore: { [weak self] shown, presetDuffs in
                guard let self, let shown else { return }
                // The picker tracks no Core payment: it is a step of this navigation.
                presenter.coreDismissed()
                pushAmountStep(for: shown, presetDuffs: presetDuffs)
            },
            mayClose: { false }, close: {})
    }

    /// Straight to the amount step: the contact IS the destination, and Core is
    /// the only balance that can fund it, so the address step and the From step
    /// have nothing left to ask. Back from there returns here.
    private func pushAmountStep(for contact: PickedContact, presetDuffs: UInt64? = nil) {
        let sendViewModel = SendViewModel()
        sendViewModel.setContactRecipient(contact, presetDuffs: presetDuffs)
        pushExternalSendAmount(
            viewModel: sendViewModel,
            onSendCompleted: { [weak self] in self?.finishSendFlow() })
    }
}

#endif

/// The pay choice's sheet, sized to the height its content publishes (`SelfSizingSheetDetent`): the header plus the
/// rows at their natural height, again whenever they change (Checking, the read's answer, Check again, the text size,
/// the sheet's width). The rows scroll only when the sheet clamps at its maximum.
final class ContactPayChoiceSheetHost: UIHostingController<AnyView> {
    private var detent: SelfSizingSheetDetent?
    var measuredHeight: CGFloat { detent?.measuredHeight ?? 0 }

    init(rootView: AnyView, initialHeight: CGFloat) {
        super.init(rootView: rootView)
        self.rootView = AnyView(rootView.reportsSheetHeight { [weak self] in self?.detent })
        detent = SelfSizingSheetDetent(controller: self, initialHeight: initialHeight)
    }

    /// Called when the sheet has disappeared while being dismissed (`isBeingDismissed`): its X, a choice, or a swipe.
    var onDisappear: (() -> Void)?

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed { onDisappear?() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The pay choice over `presenter`, sized to its content: the one way Send to username and a contact's profile
    /// open it.
    @discardableResult
    static func present(_ payChoice: ContactPayChoiceViewModel, over presenter: UIViewController,
                        onClose: @escaping () -> Void) -> ContactPayChoiceSheetHost {
        payChoice.onClose = onClose
        let sheet = ContactPayChoiceSheet(viewModel: payChoice, onClose: payChoice.close)
        let width = presenter.view.bounds.width
        let host = ContactPayChoiceSheetHost(
            rootView: AnyView(sheet), initialHeight: ContactPayChoiceSheet.naturalHeight(of: payChoice, width: width))
        host.view.backgroundColor = UIColor(Color.dash.primaryBackground)
        presenter.present(host, animated: true)
        return host
    }
}
