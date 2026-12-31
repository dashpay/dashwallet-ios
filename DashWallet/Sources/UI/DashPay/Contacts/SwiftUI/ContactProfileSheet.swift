//
//  ContactProfileSheet.swift
//  DashWallet
//
//  Other-user profile sheet (migration Row #18 phase 5) — SDK-side
//  replacement for the DashSync `DWUserProfileViewController`.
//  Visual design mirrors the Android dash-wallet contact profile
//  (contact_request_view.xml + profile_activity_header_row.xml):
//  gray screen, avatar header, full-width Dash-Blue Pay button,
//  green Accept / tertiary Ignore pair for incoming requests,
//  white card sections for contact settings and payment history.
//

import SwiftUI
import DashUIKit
import SwiftDashSDK

struct ContactProfileSheet: View {
    @State private var contact: ContactItem

    @Environment(\.dismiss) private var dismiss
    /// The profile's errors, shown once nothing is over it.
    @State private var errors = ScreenErrors()
    /// The profile's Core payment sheet is requested. Whether anything Pay opened is still over the profile,
    /// through the end of a dismissal, is `payViewModel`'s.
    @State private var showingPaySheet = false
    /// The open Pay sheet sent a payment, so the history reloads when it closes.
    @State private var paidFromPaySheet = false
    @StateObject private var payViewModel: ContactProfilePayViewModel
    /// The profile's own controller, which the pay choice and the Send flow are presented from (pay-contact-from-profile
    /// ADR-0002).
    @State private var presenter = PresentingController()
    /// Set once the profile has asked to close: a contacts change during the
    /// Pay sheet's exit and that sheet's onDismiss can both ask.
    @State private var isClosing = false

    // Owner-private contact meta, editable for established contacts.
    // Seeded once, from the contact the profile opened with (init): the
    // profile appears again under a screen Pay covered it with, and an edit
    // not saved yet stays. Saved through the service (SDK
    // EstablishedContact setters + flushPersist).
    @State private var aliasText = ""
    @State private var noteText = ""
    @State private var isHidden = false
    @State private var payments: [SwiftDashSDKContactsService.ContactPayment] = []
    /// Payment txid (display hex) → the resolved wallet `Transaction`,
    /// for the rows whose on-chain tx exists in this wallet's store.
    /// A payment absent here (H1 loss, or a received tx not yet synced)
    /// renders as a non-tappable row instead of a broken tx-detail push.
    @State private var resolvedByTxid: [String: Transaction] = [:]
    /// Tapped payment's txid (display hex) — swaps the sheet's content to
    /// that payment's tx detail and shows the header's back button; clearing
    /// it returns to the profile.
    @State private var selectedPaymentId: String? = nil
    /// The opened payment's `Transaction`, taken from `resolvedByTxid` on tap and kept apart from the history, so a
    /// refresh that no longer resolves it (a removal deletes it) does not swap the details out under their outcome.
    @State private var selectedTransaction: Transaction?
    /// Tapped shielded row, as it was when tapped: its History details replace the profile in place, as a Core
    /// row's do (SCR-07); a later pass changes the list, not the open details.
    @State private var selectedShielded: ShieldedActivityItem?
    /// Transient confirmation shown at the bottom of the sheet — a saved edit
    /// or a copied identity id. One slot, so a second message replaces the
    /// first instead of stacking.
    @State private var toastMessage: String? = nil
    /// Contact settings (alias / note) are part of what the sheet is for, so
    /// they open with it; tapping the header still folds them away. They were
    /// collapsed by default, which left an alias the user had already written
    /// invisible on the one screen that shows everything about the contact.
    @State private var showContactSettings = true

    /// Read when the profile acts or loads, never at init, so a preview with fixed payments touches no SDK service.
    private var service: SwiftDashSDKContactsService { .shared }
    /// The Core payments a preview shows instead of the service's; nil in the app.
    private let fixedPayments: [SwiftDashSDKContactsService.ContactPayment]?
    private let profiles: ContactProfileRefreshing

    init(contact: ContactItem) {
        self.init(contact: contact, profiles: ContactProfileRefresher(), contactPayments: .shared,
                  fixedPayments: nil)
    }

    /// `profiles`, `contactPayments` and `fixedPayments` are the previews' seams: no profile read, a store they fill
    /// and Core rows they fix.
    init(contact: ContactItem, profiles: ContactProfileRefreshing, contactPayments: ShieldedContactPayments,
         fixedPayments: [SwiftDashSDKContactsService.ContactPayment]?) {
        _contact = State(initialValue: contact)
        _aliasText = State(initialValue: contact.alias ?? "")
        _noteText = State(initialValue: contact.note ?? "")
        _isHidden = State(initialValue: contact.isHidden)
        _payViewModel = StateObject(wrappedValue: ContactProfilePayViewModel(
            contact: contact, profiles: profiles, contactPayments: contactPayments))
        self.fixedPayments = fixedPayments
        self.profiles = profiles
    }

    var body: some View {
        // Untitled on the profile itself; the tx detail gets the
        // "Transaction" title and a back button that returns to the profile.
        DashUIKit.BottomSheet(
            title: isShowingDetails
                ? ContactActivityCard<EmptyView>.detailsTitle : "",
            showBackButton: Binding(
                get: { isShowingDetails },
                set: { _ in }),
            onBackButtonPressed: {
                selectedPaymentId = nil
                selectedShielded = nil
            },
            onClose: { closeProfile() }
        ) {
            // BottomSheet has no navigation container, so the tx detail
            // replaces the profile in place rather than being pushed.
            ZStack {
                Color.dash.primaryBackground.ignoresSafeArea()
                if let item = selectedShielded {
                    ScrollView { ShieldedActivityDetailsView(item: item) }
                        .transition(.move(edge: .trailing))
                } else if selectedPaymentId != nil, let tx = selectedTransaction {
                    // This contact's row leads back to this profile, not to
                    // another one stacked on top.
                    TXDetailVCWrapper(
                        tx: tx,
                        navigateBack: .constant(false),
                        contactReturn: .init(identityId: contact.contactIdentityId,
                                             goBack: { selectedPaymentId = nil }),
                        // The UIKit detail gets VoiceOver's escape before SwiftUI does: back to the profile.
                        onAccessibilityEscape: {
                            selectedPaymentId = nil
                            return true
                        })
                        .transition(.move(edge: .trailing))
                } else {
                    profile
                        .transition(.move(edge: .leading))
                }
            }
            .animation(.easeInOut(duration: 0.3), value: selectedPaymentId)
            .animation(.easeInOut(duration: 0.3), value: selectedShielded?.id)
            .qrScanPresenterAnchor(errors.anchor)
            .background(PresentingControllerAnchor(anchor: presenter))
            .sheet(isPresented: $showingPaySheet, onDismiss: {
                payViewModel.coreDismissed()
                // A contact that vanished while Pay was open (see below) closes
                // the profile now that nothing is in flight on top of it.
                if closeIfContactGone() { return }
                // A payment sent from the sheet belongs in the history now.
                if paidFromPaySheet {
                    paidFromPaySheet = false
                    loadPayments()
                }
            }) {
                PayContactSheet(contact: contact, presetDuffs: payViewModel.corePresetDuffs,
                                onSent: { paidFromPaySheet = true })
            }
            .onAppear {
                errors.mayShow = { [weak payViewModel] in payViewModel?.mayShowError ?? false }
                payViewModel.profileOpened()
                if let fixedPayments {
                    payments = fixedPayments
                } else if contact.relationship == .established {
                    // Pull the Rust-side history into SwiftData first —
                    // the projection is app-driven (no persister push).
                    service.refreshPaymentsProjection()
                    loadPayments()
                }
            }
            .onReceive(NotificationCenter.default.publisher(
                for: SwiftDashSDKContactsService.contactsDidChangeNotification)
            ) { _ in
                applyLatestContact()
            }
            .overlay(alignment: .bottom) {
                if let toastMessage {
                    Text(toastMessage)
                        .font(.system(size: 13, weight: .medium))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.thinMaterial, in: Capsule())
                        .padding(.bottom, 24)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .onChange(of: isShowingDetails) { _, showing in
            payViewModel.isShowingDetails = showing
            // A close that waited under the details happens now.
            if !showing { closeIfContactGone() }
        }
        .onChange(of: payViewModel.isScopeLost) { _, _ in closeIfContactGone() }
        // On the sheet, so it reaches the header's Back and Close too. VoiceOver's escape does what the header does:
        // back from a shielded payment's details to the profile, else Close (pay-contact-from-profile AC-08); a Core
        // payment's UIKit detail answers it above. Nothing while something Pay opened covers the profile, whose Close
        // is out of reach then too (AC-04).
        .accessibilityAction(.escape) {
            guard !payViewModel.isCoveringProfile else { return }
            if isShowingDetails {
                selectedPaymentId = nil
                selectedShielded = nil
            } else {
                closeProfile()
            }
        }
    }


    private var isShowingDetails: Bool { selectedPaymentId != nil || selectedShielded != nil }

    /// The contact's profile: header, identity id, message and actions.
    private var profile: some View {
        ScrollView {
            VStack(spacing: 20) {
                header
                // Sibling of `header` rather than part of it: the
                // header's tap toggles the contact-settings card, and
                // this row's tap copies.
                ContactIdentityIdView(
                    identityId: contact.contactIdentityId,
                    onCopy: { showToast(String(localized: "Copied", comment: "Shown after something is copied to the clipboard. A past participle: it has been copied.")) })
                if let message = contact.publicMessage, !message.isEmpty {
                    Text(message)
                        .font(.system(size: 14))
                        .foregroundColor(.dash.secondaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                actions
                Spacer(minLength: 0)
            }
            .padding(.top, 24)
        }
    }

    private var header: some View {
        VStack(spacing: 8) {
            ContactAvatarView(
                title: contact.displayTitle,
                avatarURL: contact.avatarURL,
                identitySeed: contact.contactIdentityId,
                size: 88)
            Text(contact.displayTitle)
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(.dash.primaryText)
            // Shown even when it matches the title above. The title can be an
            // owner-set alias or a profile display name, and both are free
            // text — so "the name I gave them" and "the name they registered"
            // looking identical is itself information, and hiding the username
            // then left the user unable to tell which one they were reading.
            if let username = contact.username?.withoutDashSuffix, !username.isEmpty {
                Text(username)
                    .font(.system(size: 14))
                    .foregroundColor(.dash.secondaryText)
            }
            if contact.relationship == .established {
                // Disclosure hint: tapping the header toggles the
                // Contact settings card below.
                Image(systemName: "chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.dash.tertiaryText)
                    .rotationEffect(.degrees(showContactSettings ? 180 : 0))
                    .padding(.top, 2)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard contact.relationship == .established else { return }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                showContactSettings.toggle()
            }
        }
    }

    /// Android Button.Primary.Blue: full-width filled pay CTA.
    private var payButton: some View {
        Button {
            openPayChoice()
        } label: {
            Label(
                // swiftlint:disable:next line_length
                String(localized: "Pay", comment: "DashPay › Contact profile and Add contact preview: button, a verb: send Dash to this person."),
                systemImage: "arrow.up.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(Color.dash.whiteText)
                .frame(maxWidth: .infinity)
                .frame(height: 46)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.dash.blue))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 32)
    }

    /// Pay under a request's own actions, for a sender whose username is known (pay-any-username AC-08).
    @ViewBuilder private var requestPayButton: some View {
        // Tinted, so it does not outweigh Accept and Ignore (SCR-10).
        switch ContactProfilePayViewModel.payUnderRequest(contact) {
        case .pay:
            DashButton(
                text: String(localized: "Pay",
                             // swiftlint:disable:next line_length
                             comment: "DashPay › Contact profile and Add contact preview: button, a verb: send Dash to this person."),
                style: .tintedBlue, action: openPayChoice)
                .padding(.horizontal, 32)
                .disabled(payViewModel.isAnswering)
        case .usernameNotKnown:
            Text(ContactPayChoiceViewModel.ShieldedState.usernameNotKnown.reason(to: contact.displayTitle))
                .dashFont(.footnote)
                .foregroundColor(.dash.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        case .none:
            EmptyView()
        }
    }

    /// A request's Activity card: only when History names a payment to this person (pay-any-username AC-15).
    @ViewBuilder private var requestActivity: some View {
        if payViewModel.showsActivity(relationship: contact.relationship) { paymentsSection }
    }

    @ViewBuilder
    private var actions: some View {
        let kind = ContactProfilePayViewModel.actions(for: contact)
        switch kind {
        case .acceptOrIgnore:
            // Android "contact request received" pane: caption title +
            // green Accept / tertiary Ignore pair (120×39, radius 8).
            VStack(spacing: 14) {
                Text(String(localized: "\(contact.displayTitle) has requested to be your contact",
                    comment: "DashPay › Contact profile: text above the Accept button when this user has sent a contact request. %@ = the other user's display name or username."))
                    .font(.system(size: 13))
                    .foregroundColor(.dash.secondaryText)
                    .multilineTextAlignment(.center)
                if payViewModel.isAnswering {
                    SwiftUI.ProgressView()
                } else {
                    HStack(spacing: 10) {
                        Button {
                            run(accepting: true) {
                                try await service.acceptContactRequest(from: contact.contactIdentityId)
                            }
                        } label: {
                            Text(String(localized: "Accept", comment: "DashPay › Contacts: button, a verb: accept the other user's contact request."))
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(Color.dash.whiteText)
                                .frame(width: 120, height: 39)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.dashGreen))
                        }
                        .buttonStyle(.plain)

                        Button {
                            run(accepting: false) { try await service.ignoreSender(contact.contactIdentityId) }
                        } label: {
                            Text(String(localized: "Ignore", comment: "DashPay contacts: button, a verb: ignore (decline) a contact request."))
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.dash.primaryText)
                                .frame(width: 120, height: 39)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(Color.dash.gray300Alpha10))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 32)
            requestPayButton
            requestActivity
        case .requestPending:
            HStack(spacing: 6) {
                Image(systemName: "hourglass")
                    .font(.system(size: 12))
                Text(String(localized: "Contact Request Pending",
                    comment: "DashPay › Contacts, Add contact: status; the user sent a contact request that is not accepted yet."))
                    .font(.system(size: 13, weight: .medium))
            }
            .foregroundColor(.dashGolden)
            requestPayButton
            requestActivity
        case .payShieldedOnly, .pay:
            VStack(spacing: 20) {
                // Contact settings unfold from under the header when
                // the user taps the contact's name/avatar. zIndex(-1)
                // keeps the card BEHIND its siblings while the move
                // transition runs — without it the inserted view is
                // rendered on top and slides over the Pay button.
                if showContactSettings {
                    metaSection
                        .transition(.opacity.combined(with: .move(edge: .top)))
                        .zIndex(-1)
                }

                // Being established means the contact requests are
                // mutual; it does NOT mean Core can pay. A Core payment needs the
                // DIP-15 external account built from the counterparty's
                // encrypted xpub, and when the SDK has permanently
                // failed to build it, only Shielded is left: say so under Pay.
                payButton
                if kind == .payShieldedOnly {
                    paymentChannelBrokenNotice
                }

                paymentsSection

                Button {
                    toggleHidden()
                } label: {
                    Label(
                        isHidden
                            ? String(localized: "Unhide Contact", comment: "DashPay › Contact profile: button, a verb: show this hidden contact in the contact list again.")
                            : String(localized: "Hide Contact",
                                comment: "DashPay › Contact profile: button, a verb: remove this contact from the main contact list without deleting it."),
                        systemImage: isHidden ? "eye" : "eye.slash")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.dash.primaryText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 42)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.dash.gray300Alpha10))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 15)
            }
        }
    }

    // MARK: Owner-private meta (alias / note) — "Contact settings" card

    private var metaSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Contact settings", comment: "DashPay › Contact profile: title of the section with the alias and note the user keeps about this contact."))
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.dash.primaryText)
            Text(String(localized: "Only visible to you", comment: "DashPay › Contact profile: note under 'Contact settings'; the alias and the note are not shared with anyone."))
                .font(.system(size: 12))
                .foregroundColor(.dash.tertiaryText)
            TextField(
                String(localized: "Alias", comment: "DashPay › Contact profile: placeholder of the text field for a private nickname the user gives this contact."),
                text: $aliasText)
                .font(.system(size: 15))
                .padding(.horizontal, 12)
                .frame(height: 44)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.dash.primaryBackground))
                .onSubmit { saveMeta() }
            TextField(
                String(localized: "Note", comment: "DashPay › Contact profile: placeholder of the text field for a private note about this contact. Noun."),
                text: $noteText,
                axis: .vertical)
                .font(.system(size: 15))
                .lineLimit(1...4)
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.dash.primaryBackground))
                .onSubmit { saveMeta() }
            if metaChanged {
                Button {
                    saveMeta()
                } label: {
                    Text(String(localized: "Save", comment: "DashPay › Contact profile: button, a verb: save the edited note about this contact."))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.dash.blue)
                        .frame(height: 30)
                        .padding(.horizontal, 14)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.dash.blue.opacity(0.1)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.dash.secondaryBackground))
        .padding(.horizontal, 15)
    }

    /// Close the profile once, however many paths ask; see `isClosing`.
    private func closeProfile() {
        guard !isClosing else { return }
        isClosing = true
        dismiss()
    }

    /// Show a confirmation and clear it after a beat. `@MainActor` because it
    /// mutates published sheet state from callers on both the main actor and a
    /// view's tap handler.
    @MainActor
    private func showToast(_ message: String) {
        withAnimation { toastMessage = message }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            // A later toast may have replaced this one; only retract our own.
            if toastMessage == message {
                withAnimation { toastMessage = nil }
            }
        }
    }

    private var metaChanged: Bool {
        aliasText != (contact.alias ?? "") || noteText != (contact.note ?? "")
    }

    private func saveMeta() {
        Task { @MainActor in
            do {
                // Combined write — the contactInfo document carries
                // alias + note + hidden together, so every save sends the
                // sheet's full current state.
                try await service.setContactMeta(
                    alias: aliasText.trimmingCharacters(in: .whitespaces),
                    note: noteText.trimmingCharacters(in: .whitespaces),
                    hidden: isHidden,
                    for: contact.contactIdentityId)
                showToast(String(localized: "Saved", comment: "DashPay › Contact profile: short confirmation shown after the alias, note or hidden setting was saved. Adjective."))
            } catch {
                raiseUnlessCancelled(error)
            }
        }
    }

    private func toggleHidden() {
        Task { @MainActor in
            do {
                try await service.setContactMeta(
                    alias: aliasText.trimmingCharacters(in: .whitespaces),
                    note: noteText.trimmingCharacters(in: .whitespaces),
                    hidden: !isHidden,
                    for: contact.contactIdentityId)
                isHidden.toggle()
            } catch {
                raiseUnlessCancelled(error)
            }
        }
    }

    /// A cancelled PIN/biometric prompt is a user action, not an error —
    /// stay silent instead of popping the error alert.
    private func raiseUnlessCancelled(_ error: Error) {
        if case SwiftDashSDKContactsService.ServiceError.authCancelled = error { return }
        errors.raise(error.localizedDescription)
    }

    /// Shown under Pay, which then offers Shielded only, when the contact's
    /// Core payment channel is permanently broken.
    ///
    /// Deliberately actionable rather than an error: the flag only
    /// clears when the CONTACT sends a fresh request, so telling the
    /// user what to ask for is the only thing that can fix it. A
    /// disabled-looking button with no explanation would leave them
    /// tapping and reading a Rust diagnostic instead.
    private var paymentChannelBrokenNotice: some View {
        VStack(spacing: 6) {
            Label(
                String(localized: "Core payments unavailable", comment: "DashPay › Contact profile: title of a warning shown when Core payments to this contact cannot work."),
                systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.dashGolden)
            Text(String(
                localized: "This contact's payment details couldn't be set up. Ask them to send you a new contact request.",
                comment: "DashPay › Contact profile: text of the warning 'Core payments unavailable'."))
                .font(.system(size: 13))
                .foregroundColor(.dash.secondaryText)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 14)
        .padding(.horizontal, 16)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.dash.secondaryBackground))
        .padding(.horizontal, 32)
    }

    // MARK: Payments between us — history card

    private var paymentsSection: some View {
        ContactActivityCard {
            if activityEntries.isEmpty {
                Text(String(localized: "No payments with this contact yet",
                    comment: "DashPay › Contact profile: text in the Activity section when there are no payments with this contact."))
                    .font(.system(size: 14))
                    .foregroundColor(.dash.secondaryText)
                    .padding(.top, 2)
            } else {
                ForEach(activityEntries) { entry in
                    switch entry {
                    case .payment(let payment):
                        paymentRow(payment)
                    case .shielded(let item):
                        ContactActivityShieldedButton(item: item) { selectedShielded = item }
                    case .request(let request):
                        requestRow(request)
                    case .identitySyncing:
                        ContactProfileIdentitySyncingRow()
                    }
                }
            }
        }
    }

    // MARK: - Activity

    /// A moment in the history with this contact. Payments are only part of it:
    /// before the first one there is still the request that opened the channel,
    /// and a profile that showed nothing until money moved read as empty for a
    /// contact the user had just added.
    private enum ActivityEntry: Identifiable {
        case payment(SwiftDashSDKContactsService.ContactPayment)
        /// A shielded payment History names for this contact (pay-contact-from-profile AC-08).
        case shielded(ShieldedActivityItem)
        case request(RequestEvent)
        /// «Identity Shielded · Syncing…», while the identity's payments may be missing from the list.
        case identitySyncing

        /// History's order for the payments, «Date unknown» shielded rows last; a request by its date.
        var historyOrderKey: HistoryOrderKey {
            switch self {
            case .payment(let payment): HistoryOrderKey(date: payment.date, chainOrderKey: nil, id: id)
            case .shielded(let item): HistoryOrderKey(date: item.date, chainOrderKey: item.minNotePosition, id: item.id)
            case .request(let request): HistoryOrderKey(date: request.date, chainOrderKey: nil, id: id)
            // Not sorted with the others (`activityList` puts it first); the newest key, should it ever be.
            case .identitySyncing: HistoryOrderKey(date: .distantFuture, chainOrderKey: nil, id: id)
            }
        }

        var id: String {
            switch self {
            case .payment(let payment): "payment-\(payment.id)"
            case .shielded(let item): "shielded-\(item.id)"
            case .request(let request): "request-\(request.id)"
            case .identitySyncing: "identity-syncing"
            }
        }
    }

    /// A contact-request milestone, derived from the pair's own timestamps
    /// rather than a feed: `incomingCreatedAt` / `outgoingCreatedAt` are the two
    /// halves of a DashPay friendship, so the earlier is the request and — once
    /// established — the later is the reply that completed it.
    private struct RequestEvent: Identifiable {
        enum Kind {
            case theyAsked
            case weAsked
            case theyAccepted
            case weAccepted
        }

        let kind: Kind
        let date: Date
        var id: String { "\(kind)-\(date.timeIntervalSince1970)" }
    }

    private var requestEvents: [RequestEvent] {
        let incoming = contact.incomingCreatedAt
        let outgoing = contact.outgoingCreatedAt

        switch (incoming, outgoing) {
        case let (incoming?, outgoing?):
            // Both halves exist, so this pair is established. The older row is
            // the original ask; the newer one is the acceptance, and which side
            // accepted follows from which row is newer.
            return incoming <= outgoing
                ? [RequestEvent(kind: .theyAsked, date: incoming),
                   RequestEvent(kind: .weAccepted, date: outgoing)]
                : [RequestEvent(kind: .weAsked, date: outgoing),
                   RequestEvent(kind: .theyAccepted, date: incoming)]
        case let (incoming?, nil):
            return [RequestEvent(kind: .theyAsked, date: incoming)]
        case let (nil, outgoing?):
            return [RequestEvent(kind: .weAsked, date: outgoing)]
        case (nil, nil):
            return []
        }
    }

    private var activityEntries: [ActivityEntry] {
        let paymentEntries = payViewModel.paymentRows(core: payments).map { row -> ActivityEntry in
            switch row {
            case .core(let payment): .payment(payment)
            case .shielded(let item): .shielded(item)
            }
        }
        let ordered = ContactProfilePayViewModel.historyOrdered(
            paymentEntries + requestEvents.map { ActivityEntry.request($0) }, key: \.historyOrderKey)
        return payViewModel.activityList(ordered, syncingRow: .identitySyncing, relationship: contact.relationship)
    }

    /// Wording matches the notifications screen key-for-key so the same event
    /// reads the same in both places and shares one translation.
    private func requestText(_ event: RequestEvent) -> String {
        switch event.kind {
        case .theyAsked:
            String(localized: "\(contact.displayTitle) has sent you a contact request",
                comment: "DashPay › Notifications, notification and Contact profile history: text of an event. %@ = the other user's display name or username.")
        case .weAsked:
            String(localized: "You sent a contact request to \(contact.displayTitle)",
                comment: "DashPay › Notifications, notification and Contact profile history: text of an event. %@ = the other user's display name or username.")
        case .theyAccepted:
            String(localized: "\(contact.displayTitle) accepted your contact request",
                comment: "DashPay › Notifications, notification and Contact profile history: text of an event. %@ = the other user's display name or username.")
        case .weAccepted:
            String(localized: "You added \(contact.displayTitle) as a contact",
                comment: "DashPay › Notifications and Contact profile: event text; the user accepted their request. %@ = the other user's name.")
        }
    }

    private func requestRow(_ event: RequestEvent) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "person.crop.circle.badge.plus")
                .foregroundColor(.dash.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text(requestText(event))
                    .font(.system(size: 14))
                    .foregroundColor(.dash.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Text(Self.activityDateFormatter.string(from: event.date))
                    .font(.system(size: 11))
                    .foregroundColor(.dash.secondaryText)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
    }

    private static let activityDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()

    /// One payment row. Tappable → the standard tx-detail screen when
    /// the on-chain transaction resolves in this wallet's store; a plain
    /// row otherwise (H1-lost sends, or a received tx not yet synced).
    @ViewBuilder
    private func paymentRow(_ payment: SwiftDashSDKContactsService.ContactPayment) -> some View {
        let resolvedTx = resolvedByTxid[payment.id]
        HStack(spacing: 10) {
            Image(systemName: payment.direction == .sent
                ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                .foregroundColor(payment.direction == .sent ? .dash.blue : .dashGreen)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(payment.direction == .sent ? "-" : "+")"
                    + "\(Self.dashString(duffs: payment.amountDuffs)) DASH")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.dash.primaryText)
                if let fiat = payment.fiatString {
                    Text(fiat)
                        .font(.system(size: 12))
                        .foregroundColor(.dash.secondaryText)
                }
                if let memo = payment.memo, !memo.isEmpty {
                    Text(memo)
                        .font(.system(size: 12))
                        .foregroundColor(.dash.secondaryText)
                        .lineLimit(1)
                }
            }
            Spacer()
            Text(payment.date.formatted(date: .abbreviated, time: .omitted))
                .font(.system(size: 12))
                .foregroundColor(.dash.tertiaryText)
            if resolvedTx != nil {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.dash.tertiaryText)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture {
            if resolvedTx != nil {
                selectedTransaction = resolvedTx
                selectedPaymentId = payment.id
            }
        }
    }

    // MARK: Pay (pay-contact-from-profile AC-01…AC-05)

    /// The pay choice of Send to username, over the profile. Its Core opens the profile's Core payment, its
    /// Shielded the Send flow over the profile; closing it, or swiping it away, leaves the profile.
    private func openPayChoice() {
        guard let from = presenter.controller, payViewModel.tapPay() else { return }
        let choice = ContactProfilePayViewModel.payChoice(
            for: contact, reader: ContactRecipientReader(), profiles: profiles)
        payViewModel.presenter.open(
            choice, over: from, origin: .presenter,
            // The sheet reads the amount from the view model.
            openCore: { _, _ in showingPaySheet = true },
            mayClose: { payViewModel.mayClose(contactListed: isContactListed) }, close: { closeProfile() })
    }

    /// The contact is still in the active wallet's lists (an established contact or a request).
    private var isContactListed: Bool {
        service.contactItem(for: contact.contactIdentityId) != nil
    }

    /// Closes the profile when its contact is gone from the list and nothing Pay opened is over it any more.
    @discardableResult
    private func closeIfContactGone() -> Bool {
        guard payViewModel.shouldClose(contactListed: isContactListed) else { return false }
        closeProfile()
        return true
    }

    /// Takes the contact as the lists hold them now.
    private func applyLatestContact() {
        guard let latestContact = service.contactItem(
            for: contact.contactIdentityId)
        else {
            // The request was removed (ignored) or the active wallet
            // changed. Do not leave an actionable stale profile open —
            // but not from under Pay: closing the profile would take a
            // payment in flight, and its outcome, with it. What Pay
            // opened refuses the vanished contact itself, and the
            // profile closes once the last of it is gone (AC-04).
            if payViewModel.shouldClose(contactListed: false) { closeProfile() }
            return
        }

        let becameEstablished =
            contact.relationship != .established &&
            latestContact.relationship == .established
        contact = latestContact

        if latestContact.relationship == .established {
            if becameEstablished {
                service.refreshPaymentsProjection()
            }
            loadPayments()
        }
    }

    /// Fetch the payment history and resolve each row's on-chain tx
    /// (main-thread SwiftData reads; a handful of rows, <10ms each).
    private func loadPayments() {
        let rows = service.payments(with: contact.contactIdentityId)
        var resolved: [String: Transaction] = [:]
        for payment in rows {
            if let wire = payment.txidWire,
               let tx = SwiftDashSDKWalletSource.fetch(txid: wire) {
                resolved[payment.id] = tx
            }
        }
        payments = rows
        resolvedByTxid = resolved
    }

    private static func dashString(duffs: UInt64) -> String {
        let dash = Decimal(duffs) / Decimal(100_000_000)
        return "\(dash)"
    }

    private func run(accepting: Bool, _ operation: @escaping () async throws -> Void) {
        guard payViewModel.beginAnswer() else { return }
        Task {
            defer { payViewModel.endAnswer() }
            do {
                try await operation()
                // The lists show the answer already: the profile offers nothing the request no longer has.
                applyLatestContact()
                // Under something Pay opened the profile stays, and closes once that is gone (AC-09).
                let closes = payViewModel.operationFinished(accepted: accepting, contactListed: isContactListed)
                if closes { closeProfile() }
            } catch {
                raiseUnlessCancelled(error)
            }
        }
    }
}

// MARK: - PayContactSheet

/// Pay-to-contact from the contact profile. The amount step is the Send
/// tab's own `ExternalSendAmountScreen` on a `SendViewModel` opened on this
/// contact — the screen "Send to username" ends on — so the amount entry and
/// the review are shared. A sheet of its own had drifted: it took DASH only,
/// while its fiat line looked tappable and did nothing.
///
/// From the shared screen this gets the DASH/fiat switch, the pre-send
/// review, the fee-aware cap, the sync gate and the per-contact lock after a
/// broadcast with an unknown outcome. A sent payment ends on its transaction
/// details, the screen a history row opens.
struct PayContactSheet: View {
    /// The snapshot the sheet opened on. The view model keeps the current one
    /// (`contactRecipient`), and that is the one the sheet shows.
    let contact: ContactItem
    /// Called once a payment from this sheet is broadcast.
    let onSent: () -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var viewModel: SendViewModel
    /// The sent payment's details, once it is broadcast.
    @State private var sentDetails: TxDetailModel?

    #if DEBUG
    /// A preview's sheet on a view model built with `SendViewModel.makeForPreview`.
    init(contact: ContactItem, previewViewModel: SendViewModel) {
        self.contact = contact
        onSent = {}
        _viewModel = StateObject(wrappedValue: previewViewModel)
    }
    #endif

    /// `presetDuffs`: the amount «Pay via Core» carried from Send, shown in DASH; nil opens the amount empty.
    init(contact: ContactItem, presetDuffs: UInt64? = nil, onSent: @escaping () -> Void) {
        self.contact = contact
        self.onSent = onSent
        // Built inside the autoclosure, so a re-render of the profile does not
        // construct (and subscribe) a view model only to drop it.
        _viewModel = StateObject(wrappedValue: {
            let viewModel = SendViewModel()
            viewModel.setContactRecipient(contact, presetDuffs: presetDuffs)
            return viewModel
        }())
    }

    var body: some View {
        Group {
            if let sentDetails {
                DashUIKit.BottomSheet(showBackButton: .constant(false)) {
                    // The contact's profile is right under this sheet, so
                    // its row goes back there rather than stacking another.
                    TXDetailVCWrapper(
                        model: sentDetails,
                        navigateBack: .constant(false),
                        contactReturn: .init(identityId: contact.contactIdentityId,
                                             goBack: { dismiss() }))
                }
            } else {
                ExternalSendAmountScreen(
                    viewModel: viewModel,
                    onBack: { dismiss() },
                    onContinueCore: { _, _ in
                        assertionFailure("A contact payment reached the Core → Core route")
                    },
                    onContinueContact: { send() },
                    onSendCompleted: {
                        assertionFailure("A contact payment reached SendConfirmSheet")
                    })
            }
        }
        // The amount step carries its own keypad, so it needs the full height.
        .presentationDetents([.large])
        // Swiping the sheet away mid-broadcast would hide the outcome — the
        // payment's details, or the "don't send it again" notice of an unknown
        // one.
        .interactiveDismissDisabled(viewModel.isContactPaymentInFlight)
    }

    // MARK: Pay

    /// `sendToContact` asks for the PIN and broadcasts the payment the review
    /// showed (signed before the review opened), projects the new Sent entry to
    /// SwiftData, and keeps any failure on the view model, where the amount
    /// step shows it inline.
    private func send() {
        Task {
            guard let txid = await viewModel.sendToContact() else { return }
            onSent()
            sentDetails = viewModel.sentContactPaymentDetails(txidWire: txid)
        }
    }
}

// MARK: - Previews

#if DEBUG

private func previewProfileContact(
    _ relationship: ContactRelationship, channelBroken: Bool = false, name: String = "Alice Cooper"
) -> ContactItem {
    ContactItem(
        contactIdentityId: Data(repeating: 0xC1, count: 32), relationship: relationship, username: "alice",
        profileDisplayName: name, alias: nil, note: nil, isHidden: false, paymentChannelBroken: channelBroken,
        avatarURL: nil, publicMessage: nil, createdAt: Date(timeIntervalSince1970: 1_780_000_000),
        incomingCreatedAt: nil, outgoingCreatedAt: nil)
}

/// A profile on fixed rows: a store of its own holding the rows given as one pass that read `identity`, and the Core
/// payments given, no SDK service.
@MainActor
private func previewProfile(_ contact: ContactItem, shielded: [ShieldedActivityItem] = [],
                            core: [SwiftDashSDKContactsService.ContactPayment] = [],
                            identity: ShieldedContactPayments.PassIdentity = .noIdentity) -> ContactProfileSheet {
    let store = ShieldedContactPayments()
    store.replace(with: shielded, identity: identity, generation: store.generation)
    return ContactProfileSheet(contact: contact, profiles: PreviewProfiles(), contactPayments: store,
                               fixedPayments: core)
}

/// The previews read no profile.
@MainActor
private struct PreviewProfiles: ContactProfileRefreshing {
    func refresh(contactIdentityId: Data) async {}
}

private func previewCorePayment(_ txid: String, _ direction: DashPayPaymentDirection,
                                at seconds: TimeInterval) -> SwiftDashSDKContactsService.ContactPayment {
    SwiftDashSDKContactsService.ContactPayment(
        txid: txid, amountDuffs: 25_000_000, direction: direction, memo: nil,
        date: Date(timeIntervalSince1970: seconds), fiatString: "$7.02")
}

#Preview("Payable — Pay") { previewProfile(previewProfileContact(.established)) }

#Preview("Activity — Core and shielded, Date unknown last") {
    previewProfile(
        previewProfileContact(.established),
        shielded: [previewShieldedItem(.confirmed, id: 1), previewShieldedItem(.pending, id: 2),
                   previewShieldedItem(.confirmed, knownDate: false, id: 3)],
        core: [previewCorePayment("aa", .sent, at: 1_790_000_000),
               previewCorePayment("bb", .received, at: 1_770_000_000)])
}

#Preview("Identity Shielded syncing — with Shielded rows") {
    previewProfile(
        previewProfileContact(.established),
        shielded: [previewShieldedItem(.confirmed, id: 1), previewShieldedItem(.pending, id: 2)],
        identity: .syncing)
}

#Preview("Identity Shielded syncing — no rows") {
    previewProfile(previewProfileContact(.established), identity: .syncing)
}

#Preview("Identity decided — Shielded and Identity Shielded rows") {
    previewProfile(
        previewProfileContact(.established),
        shielded: [previewShieldedItem(.confirmed, id: 1),
                   previewShieldedItem(.pending, account: IdentityShieldedAccountStore.accountBase, id: 2)],
        identity: .decided(account: IdentityShieldedAccountStore.accountBase))
}

#Preview("Identity Shielded syncing — incoming request, no syncing row") {
    previewProfile(previewProfileContact(.incoming), identity: .syncing)
}

#Preview("No identity — Shielded rows, no syncing row") {
    previewProfile(previewProfileContact(.established), shielded: [previewShieldedItem(.confirmed, id: 1)],
                   identity: .noIdentity)
}

#Preview("Core payments unavailable — Pay, Shielded only") {
    previewProfile(previewProfileContact(.established, channelBroken: true))
}

#Preview("Request pending") { previewProfile(previewProfileContact(.outgoing)) }

#Preview("Long name") {
    previewProfile(previewProfileContact(.established, name: "A contact with a very long display name that wraps"))
}

#Preview("Core payment — amount carried by Pay via Core") {
    let contact = previewProfileContact(.established)
    PayContactSheet(contact: contact, previewViewModel: .makeForPreview(
        amountText: InternalTransferViewModel.formatTyped(Decimal(5) / 10, fractionDigits: 8),
        contactRecipient: contact))
}

#endif

// MARK: - ContactActivityCard

/// The Activity card of a screen about one person: the title, what it leaves out, and the rows given.
struct ContactActivityCard<Rows: View>: View {
    @ViewBuilder let rows: () -> Rows

    /// The title of the sheet while it shows the details of one of the card's payments.
    static var detailsTitle: String {
        String(localized: "Transaction",
               // swiftlint:disable:next line_length
               comment: "DashPay › Contact profile and Add contact › user preview: title of the sheet when it shows the details of one payment to or from this person. A noun.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Activity",
                // swiftlint:disable:next line_length
                comment: "DashPay › Contact profile and Add contact › user preview: title of the section with the payments and contact requests between the user and this person. Noun."))
                .scaledSystemFont(size: 17, weight: .semibold, relativeTo: .headline)
                .foregroundColor(.dash.primaryText)
            // Core payments appear here only when they went through the
            // DashPay contact channel; shielded payments appear when
            // History names them for this person (AC-08, AC-09).
            Text(String(localized: "Core payments made directly to an address aren't shown here.",
                // swiftlint:disable:next line_length
                comment: "DashPay › Contact profile and Add contact › user preview: note under 'Activity'. A regular (Core, non-shielded) payment sent straight to an address instead of through this person as a contact is not listed here; private (shielded) payments to them are listed."))
                .scaledSystemFont(size: 12, relativeTo: .caption)
                .foregroundColor(.dash.tertiaryText)
            rows()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.dash.secondaryBackground))
        .padding(.horizontal, 15)
    }
}

/// A shielded payment of the Activity card: a tap opens its details.
struct ContactActivityShieldedButton: View {
    let item: ShieldedActivityItem
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            ContactProfileShieldedRow(item: item, fiatText: item.fiatAmount)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - ContactProfileShieldedRow

/// A shielded payment in the profile's Activity card (pay-contact-from-profile SCR-01): the Core payment row's shape,
/// with History's amount, date and state for the row, marked «Shielded». Every shielded row opens its details.
struct ContactProfileShieldedRow: View {
    let item: ShieldedActivityItem
    /// The amount in the user's currency, empty when no rate is known.
    let fiatText: String

    private var amountText: String { "-\(item.amountDuffs.formattedDashAmountWithoutCurrencySymbol) DASH" }

    private var dateText: String {
        item.hasKnownDate
            ? item.date.formatted(date: .abbreviated, time: .omitted)
            : Self.dateUnknownText
    }

    private static let dateUnknownText = String(
        localized: "Date unknown",
        comment: "History group header for restored shielded operations whose original date is not recoverable")

    /// What VoiceOver reads for the row: amount, the amount in the user's currency when shown, «Shielded», date,
    /// state.
    var spokenText: String {
        [amountText, fiatText.isEmpty ? nil : fiatText, shieldedText, dateText, item.trailingStatusText]
            .compactMap { $0 }.joined(separator: ", ")
    }

    private var shieldedText: String {
        String(localized: "Shielded", comment: "DashPay › Contact profile › Activity: caption on a payment row saying the payment to this contact was a private (shielded) payment. Adjective.")
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "shield.fill")
                .foregroundColor(.dash.blue)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: amountText)
                    .scaledSystemFont(size: 14, weight: .medium, relativeTo: .subheadline)
                    .foregroundColor(.dash.primaryText)
                if !fiatText.isEmpty {
                    Text(fiatText)
                        .scaledSystemFont(size: 12, relativeTo: .caption)
                        .foregroundColor(.dash.secondaryText)
                }
                Text(shieldedText)
                    .scaledSystemFont(size: 12, relativeTo: .caption)
                    .foregroundColor(.dash.secondaryText)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(dateText)
                    .scaledSystemFont(size: 12, relativeTo: .caption)
                    .foregroundColor(.dash.tertiaryText)
                if let state = item.trailingStatusText {
                    Text(state)
                        .dashFont(.caption1Medium)
                        .foregroundColor(.dash.orange)
                }
            }
            Image(systemName: "chevron.right")
                .scaledSystemFont(size: 12, weight: .semibold, relativeTo: .caption)
                .foregroundColor(.dash.tertiaryText)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenText)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("profile_shielded_row")
    }
}

// MARK: - ContactProfileIdentitySyncingRow

/// «Identity Shielded · Syncing…» in the profile's Activity card, first in the list, while History's last pass read the
/// active identity as not decided: that identity's payments may still be missing from the list, which shows the ones
/// it can name beside this row (owner, 2026-12-30). Not tappable. VoiceOver reads it as one element.
struct ContactProfileIdentitySyncingRow: View {
    private var titleText: String {
        String(localized: "Identity Shielded", comment: "DashPay › Contact profile and Add contact preview › Activity: title of the row that says that some payments made from the identity's own shielded balance may not be listed yet. The name of that balance.")
    }

    private var syncingText: String {
        String(localized: "Syncing…",
               comment: "DashPay › Contact profile and Add contact preview › Activity: status beside «Identity Shielded» on the row that says some payments made from the identity's shielded balance may not be listed yet, while the wallet's active identity is still being read.")
    }

    /// What VoiceOver reads for the row: «Identity Shielded, Syncing…».
    var spokenText: String { [titleText, syncingText].joined(separator: ", ") }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "shield.fill")
                .foregroundColor(.dash.blue)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(titleText)
                    .scaledSystemFont(size: 14, weight: .medium, relativeTo: .subheadline)
                    .foregroundColor(.dash.primaryText)
                Text(syncingText)
                    .scaledSystemFont(size: 12, relativeTo: .caption)
                    .foregroundColor(.dash.secondaryText)
            }
            Spacer()
            SwiftUI.ProgressView()
                .controlSize(.small)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenText)
        .accessibilityIdentifier("profile_identity_shielded_syncing_row")
    }
}

#if DEBUG
#Preview("Identity Shielded syncing row") {
    ContactProfileIdentitySyncingRow()
        .padding(16)
}

#Preview("Identity Shielded syncing row — largest text size") {
    ContactProfileIdentitySyncingRow()
        .padding(16)
        .environment(\.dynamicTypeSize, .accessibility5)
}

private func previewShieldedItem(
    _ status: ShieldedActivityItem.Status, knownDate: Bool = true, account: UInt32 = 0, id: UInt8 = 1
) -> ShieldedActivityItem {
    ShieldedActivityItem(row: PersistentShieldedActivity(
        walletId: Data(repeating: 0x71, count: 32), accountIndex: account, entryId: Data(repeating: id, count: 32),
        kindTag: ShieldedActivityItem.Kind.sent.rawValue, direction: 1, status: status.rawValue,
        amount: 1_000_000_000, fee: 114_140_000, hasFee: true, blockHeight: 2_400_000,
        hasBlockHeight: status == .confirmed, createdAtMs: knownDate ? 1_780_000_000_000 : 0, identityId: Data(),
        counterparty: Data(repeating: 0x17, count: 43), memo: Data(), noteCmxs: Data(repeating: id, count: 32),
        spentNullifiers: Data()),
        contact: ShieldedContactAttribution(contactIdentityId: Data(repeating: 0xC1, count: 32), name: "Alice Cooper"))
}

/// Every state a listed payment can be in: sent, pending, failed, and one with an unknown date.
@MainActor
private func previewPaidPerson() -> [ShieldedActivityItem] {
    [previewShieldedItem(.confirmed, id: 1), previewShieldedItem(.pending, id: 2),
     previewShieldedItem(.failed, id: 3), previewShieldedItem(.confirmed, knownDate: false, id: 4)]
}

#Preview("Request profile, paid before") {
    previewProfile(previewProfileContact(.incoming), shielded: previewPaidPerson())
}

#Preview("Add contact preview, paid before") {
    let store = ShieldedContactPayments()
    store.replace(with: previewPaidPerson(), identity: .noIdentity, generation: store.generation)
    return AddContactPreviewSheet(
        result: ContactCandidate(identityId: Data(repeating: 0xC1, count: 32), fullName: "alice.dash"),
        collision: .none, contact: nil, onSend: {}, onAccept: {}, contactPayments: store)
}

#Preview("Add contact preview, paid before — largest text") {
    let store = ShieldedContactPayments()
    store.replace(with: previewPaidPerson(), identity: .syncing, generation: store.generation)
    return AddContactPreviewSheet(
        result: ContactCandidate(identityId: Data(repeating: 0xC1, count: 32), fullName: "alice.dash"),
        collision: .none, contact: nil, onSend: {}, onAccept: {}, contactPayments: store)
        .dynamicTypeSize(.accessibility5)
}

#Preview("Shielded rows — sent, pending, failed, Date unknown") {
    VStack(spacing: 0) {
        ContactProfileShieldedRow(item: previewShieldedItem(.confirmed, id: 1), fiatText: "$0.31")
        ContactProfileShieldedRow(item: previewShieldedItem(.pending, id: 2), fiatText: "$0.31")
        ContactProfileShieldedRow(item: previewShieldedItem(.failed, id: 3), fiatText: "$0.31")
        ContactProfileShieldedRow(item: previewShieldedItem(.confirmed, knownDate: false, id: 4), fiatText: "$0.31")
    }
    .padding(16)
}

#Preview("Shielded row — largest text size") {
    ContactProfileShieldedRow(item: previewShieldedItem(.pending), fiatText: "$1,234,567.89")
        .padding(16)
        .environment(\.dynamicTypeSize, .accessibility5)
}

#Preview("Shielded row — no exchange rate") {
    ContactProfileShieldedRow(item: previewShieldedItem(.confirmed), fiatText: "")
        .padding(16)
}

#Preview("Shielded details") {
    ScrollView { ShieldedActivityDetailsView(item: previewShieldedItem(.confirmed)) }
}
#endif
