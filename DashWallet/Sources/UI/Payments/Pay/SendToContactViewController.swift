//
//  SendToContactViewController.swift
//  DashWallet
//
//  UIKit host for "Send to username" step one. Step two is the shared
//  `ExternalSendAmountScreen`, pushed by `pushExternalSendAmount` — the same
//  amount step an address send ends on.
//

#if DASHPAY

import DashUIKit
import SwiftUI
import UIKit

/// The established-contact picker.
///
/// A `DWBasePayViewController` because that is where the send-success
/// presentation and the Close handling behind it live: the amount step this
/// pushes is a plain hosting controller, and the pay-to-contact call it runs
/// reports back here.
final class SendToContactPickerViewController: DWBasePayViewController, NavigationBarDisplayable {
    var isBackButtonHidden: Bool { true }
    var isNavigationBarHidden: Bool { true }

    private let viewModel = SendToContactPickerViewModel()
    private let establishedContacts = LiveEstablishedContacts()

    private lazy var hostingController: UIHostingController<SendToContactPickerScreen> = {
        let screen = SendToContactPickerScreen(
            viewModel: viewModel,
            onBack: { [weak self] in self?.navigationController?.popViewController(animated: true) },
            onSelect: { [weak self] contact in self?.select(contact) })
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
    }

    /// An established contact of the active identity gets the pay choice (pay-contact-shielded AC-01); every other
    /// row goes to today's Core payment.
    private func select(_ contact: ContactItem) {
        let hasActiveIdentity = DWCurrentUserIdentityInfo.shared.refreshedSnapshot().identityId != nil
        switch SendToContactEntry.route(
            for: contact, hasActiveIdentity: hasActiveIdentity, contacts: establishedContacts) {
        case .payChoice: presentPayChoice(for: contact)
        case .corePayment: pushAmountStep(for: contact)
        }
    }

    /// SCR-02 as a sheet over the picker: Core continues to today's payment, Shielded opens Send for the contact.
    private func presentPayChoice(for contact: ContactItem) {
        let payChoice = ContactPayChoiceViewModel(
            contact: contact, reader: ContactRecipientReader(), profiles: ContactProfileRefresher())
        // Each way pays the contact as the sheet shows it, with the profile read fresh on opening (MO-1237 AC-3).
        payChoice.onCore = { [weak self, unowned payChoice] _ in
            guard let shown = payChoice.contact else { return }
            self?.dismiss(animated: true) { self?.pushAmountStep(for: shown) }
        }
        payChoice.onShielded = { [weak self, unowned payChoice] _, _ in
            guard let checked = payChoice.contact else { return }
            self?.dismiss(animated: true) { self?.openShieldedPayment(to: checked) }
        }
        ContactPayChoiceSheetHost.present(payChoice, over: self, onClose: { [weak self] in
            self?.dismiss(animated: true)
        })
    }

    /// #1358's Send flow, opened on Send with the contact as the destination.
    private func openShieldedPayment(to contact: ContactItem) {
        guard let destination = SendToContactEntry.shieldedDestination(for: contact) else { return }
        let flow = ExternalSendFlow()
        let host = ExternalSendHostController(flow: flow)
        host.onEnd = { [weak self] finish in
            switch SendToContactEntry.afterSend(finish, contact: contact) {
            case .nothing:
                break
            case .corePayment(let presetDuffs):
                // `onEnd` comes once the host is gone, so the Core payment is pushed on the list as the payer left it.
                self?.pushAmountStep(for: contact, presetDuffs: presetDuffs)
            }
        }
        present(host, animated: true)
        Task { await flow.start(destination: destination) }
    }

    /// Straight to the amount step: the contact IS the destination, and Core is
    /// the only balance that can fund it, so the address step and the From step
    /// have nothing left to ask. Back from there returns here.
    private func pushAmountStep(for contact: ContactItem, presetDuffs: UInt64? = nil) {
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
