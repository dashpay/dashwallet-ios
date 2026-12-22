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
        let payChoice = ContactPayChoiceViewModel(contact: contact, reader: ContactRecipientReader())
        payChoice.onCore = { [weak self] in
            self?.dismiss(animated: true) { self?.pushAmountStep(for: contact) }
        }
        payChoice.onShielded = { [weak self] in
            self?.dismiss(animated: true) { self?.openShieldedPayment(to: contact) }
        }
        payChoice.onClose = { [weak self] in self?.dismiss(animated: true) }
        let sheet = ContactPayChoiceSheet(viewModel: payChoice, onClose: payChoice.close)
        let width = view.bounds.width
        let measure: (CGFloat) -> CGFloat = { width in
            UIHostingController(rootView: sheet)
                .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        }
        let host = ContactPayChoiceSheetHost(rootView: AnyView(sheet), initialHeight: measure(width), measure: measure)
        host.view.backgroundColor = UIColor(Color.dash.primaryBackground)
        present(host, animated: true)
    }

    /// #1358's Send flow, opened on Send with the contact as the destination.
    private func openShieldedPayment(to contact: ContactItem) {
        guard let destination = SendToContactEntry.shieldedDestination(for: contact) else { return }
        let flow = ExternalSendFlow()
        let host = ExternalSendHostController(flow: flow)
        present(host, animated: true)
        Task { await flow.start(destination: destination) }
    }

    /// Straight to the amount step: the contact IS the destination, and Core is
    /// the only balance that can fund it, so the address step and the From step
    /// have nothing left to ask. Back from there returns here.
    private func pushAmountStep(for contact: ContactItem) {
        let sendViewModel = SendViewModel()
        sendViewModel.setContactRecipient(contact)
        pushExternalSendAmount(
            viewModel: sendViewModel,
            onSendCompleted: { [weak self] in self?.finishSendFlow() })
    }
}

#endif

/// The pay choice's sheet, sized to its content's natural height (`SelfSizingSheetDetent`), again whenever the content
/// changes (Checking, the read's answer, Check again, the text size). The content scrolls only when that height does
/// not fit the sheet; no bound is derived from the sheet's own size, so the detent catching up never shrinks it.
final class ContactPayChoiceSheetHost: UIHostingController<AnyView> {
    private var detent: SelfSizingSheetDetent?
    /// The content's natural height at a width: measured again at the sheet's own width as it appears (a page sheet on
    /// iPad is narrower than the screen it was measured on).
    private let measure: ((CGFloat) -> CGFloat)?
    var measuredHeight: CGFloat { detent?.measuredHeight ?? 0 }

    init(rootView: AnyView, initialHeight: CGFloat, measure: ((CGFloat) -> CGFloat)? = nil) {
        self.measure = measure
        super.init(rootView: rootView)
        self.rootView = AnyView(
            ScrollView { rootView }
                .scrollBounceBehavior(.basedOnSize)
                .reportsSheetHeight { [weak self] in self?.detent })
        detent = SelfSizingSheetDetent(controller: self, initialHeight: initialHeight)
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        guard let measure, view.bounds.width > 0 else { return }
        detent?.contentHeightDidChange(measure(view.bounds.width), animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
