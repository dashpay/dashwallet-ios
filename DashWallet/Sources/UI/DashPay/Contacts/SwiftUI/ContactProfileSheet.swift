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

struct ContactProfileSheet: View {
    @State private var contact: ContactItem
    @StateObject private var requestFlow = ContactRequestFlow()

    @Environment(\.dismiss) private var dismiss
    @State private var isProcessing = false
    @State private var errorMessage: String? = nil
    @State private var showingPaySheet = false
    /// The open Pay sheet sent a payment, so the history reloads when it closes.
    @State private var paidFromPaySheet = false
    /// True from Pay's appearance until its onDismiss has run. `showingPaySheet`
    /// turns false as soon as dismissal starts, while Pay is still on screen.
    @State private var isPayPresented = false
    /// Set once the profile has asked to close: a contacts change during the
    /// Pay sheet's exit and that sheet's onDismiss can both ask.
    @State private var isClosing = false

    // Owner-private contact meta, editable for established contacts.
    // Seeded from the immutable snapshot in onAppear; saved through
    // the service (SDK EstablishedContact setters + flushPersist).
    @State private var aliasText = ""
    @State private var noteText = ""
    @State private var isHidden = false
    @State private var payments: [SwiftDashSDKContactsService.ContactPayment] = []
    @StateObject private var privatePayments: ContactPrivatePaymentsModel
    @StateObject private var privatePay: ContactPrivatePayModel
    /// The controller this sheet lives in, which the private payment opens over.
    @State private var paymentAnchor = QRScanPresenterAnchor()
    /// Payment txid (display hex) → the resolved wallet `Transaction`,
    /// for the rows whose on-chain tx exists in this wallet's store.
    /// A payment absent here (H1 loss, or a received tx not yet synced)
    /// renders as a non-tappable row instead of a broken tx-detail push.
    @State private var resolvedByTxid: [String: Transaction] = [:]
    /// Tapped payment's txid (display hex) — swaps the sheet's content to
    /// that payment's tx detail and shows the header's back button; clearing
    /// it returns to the profile.
    @State private var selectedPaymentId: String? = nil
    /// The opened payment's `Transaction`, taken from `resolvedByTxid` on tap.
    /// Kept apart from the history so a refresh that no longer resolves it
    /// (a removal deletes it) does not swap the detail out mid-removal.
    @State private var selectedTransaction: Transaction? = nil
    /// While the opened payment's removal runs, or its outcome is still
    /// unread, the detail must stay up: only it can say what the removal did.
    @State private var detailHoldsScreen = false
    /// Transient confirmation shown at the bottom of the sheet — a saved edit
    /// or a copied identity id. One slot, so a second message replaces the
    /// first instead of stacking.
    @State private var toastMessage: String? = nil
    /// Contact settings (alias / note) are part of what the sheet is for, so
    /// they open with it; tapping the header still folds them away. They were
    /// collapsed by default, which left an alias the user had already written
    /// invisible on the one screen that shows everything about the contact.
    @State private var showContactSettings = true

    private let service = SwiftDashSDKContactsService.shared

    init(contact: ContactItem) {
        _contact = State(initialValue: contact)
        _privatePayments = StateObject(
            wrappedValue: ContactPrivatePaymentsModel(contactId: contact.contactIdentityId))
        _privatePay = StateObject(wrappedValue: ContactPrivatePayModel(contactId: contact.contactIdentityId))
    }

    var body: some View {
        // Untitled on the profile itself; the tx detail gets the
        // "Transaction" title and a back button that returns to the profile.
        DashUIKit.BottomSheet(
            title: selectedPaymentId == nil
                ? "" : String(localized: "Transaction",
                    comment: "DashPay › Contact profile: title of the sheet when it shows the details of one payment to or from this contact. A noun."),
            showBackButton: Binding(
                get: { selectedPaymentId != nil },
                set: { _ in }),
            onBackButtonPressed: {
                guard !detailHoldsScreen else { return }
                selectedPaymentId = nil
            },
            isDismissalEnabled: .constant(!detailHoldsScreen),
            isCloseButtonEnabled: !detailHoldsScreen,
            onClose: { closeProfile() }
        ) {
            // BottomSheet has no navigation container, so the tx detail
            // replaces the profile in place rather than being pushed.
            ZStack {
                Color.dash.primaryBackground.ignoresSafeArea()
                if selectedPaymentId != nil, let tx = selectedTransaction {
                    // This contact's row leads back to this profile, not to
                    // another one stacked on top.
                    TXDetailVCWrapper(
                        tx: tx,
                        navigateBack: .constant(false),
                        contactReturn: .init(identityId: contact.contactIdentityId,
                                             goBack: { selectedPaymentId = nil }))
                        .whenHoldingScreen { detailHoldsScreen = $0 }
                        .transition(.move(edge: .trailing))
                } else {
                    profile
                        .transition(.move(edge: .leading))
                }
            }
            .animation(.easeInOut(duration: 0.3), value: selectedPaymentId)
            .qrScanPresenterAnchor(paymentAnchor)
            .alert(
                String(localized: "Error", comment: "Title of an error alert. Noun."),
                isPresented: Binding(
                    get: { errorMessage != nil },
                    set: { if !$0 { errorMessage = nil } })
            ) {
                Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .contactRequestFlow(requestFlow, isCovered: showingPaySheet || isPayPresented)
            .onChange(of: requestFlow.acceptedId) { _, acceptedId in
                if acceptedId == contact.contactIdentityId { closeProfile() }
            }
            .sheet(isPresented: $showingPaySheet, onDismiss: {
                isPayPresented = false
                // A contact that vanished while Pay was open (see below) closes
                // the profile now that nothing is in flight on top of it.
                if service.contactItem(for: contact.contactIdentityId) == nil {
                    closeProfile()
                    return
                }
                // A payment sent from the sheet belongs in the history now.
                if paidFromPaySheet {
                    paidFromPaySheet = false
                    loadPayments()
                }
            }) {
                PayContactSheet(contact: contact, onSent: { paidFromPaySheet = true })
                    .onAppear { isPayPresented = true }
            }
            .onAppear {
                aliasText = contact.alias ?? ""
                noteText = contact.note ?? ""
                isHidden = contact.isHidden
                if contact.relationship == .established {
                    // Have the SDK store its history again first, so a
                    // missing row is there when the list loads.
                    service.refreshPaymentsProjection()
                    loadPayments()
                }
            }
            .onReceive(NotificationCenter.default.publisher(
                for: SwiftDashSDKContactsService.contactsDidChangeNotification)
            ) { _ in
                guard let latestContact = service.contactItem(
                    for: contact.contactIdentityId)
                else {
                    // The request was removed (ignored) or the active wallet
                    // changed. Do not leave an actionable stale profile open —
                    // but not from under Pay: closing the profile would take a
                    // payment in flight, and its outcome, with it. Pay disables
                    // its own Send for the vanished contact, and its onDismiss
                    // closes the profile once it is gone.
                    if !showingPaySheet && !isPayPresented { closeProfile() }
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
    }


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

    @ViewBuilder
    private var actions: some View {
        switch contact.relationship {
        case .incoming:
            // Android "contact request received" pane: caption title +
            // green Accept / tertiary Ignore pair (120×39, radius 8).
            VStack(spacing: 14) {
                Text(String(localized: "\(contact.displayTitle) has requested to be your contact",
                    comment: "DashPay › Contact profile: text above the Accept button when this user has sent a contact request. %@ = the other user's display name or username."))
                    .font(.system(size: 13))
                    .foregroundColor(.dash.secondaryText)
                    .multilineTextAlignment(.center)
                if let hold = contact.hold {
                    pendingLabel(hold.caption)
                } else if isProcessing || requestFlow.busyIds.contains(contact.contactIdentityId) {
                    SwiftUI.ProgressView()
                } else {
                    HStack(spacing: 10) {
                        Button {
                            requestFlow.accept(ContactCandidate(contact))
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
                            run { try await service.ignoreSender(contact.contactIdentityId) }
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
        case .outgoing:
            pendingLabel(contact.hold?.caption ?? String(localized: "Contact Request Pending",
                comment: "DashPay › Contacts, Add contact: status; the user sent a contact request that is not accepted yet."))
        case .established:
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
                // mutual; it does NOT mean we can pay. Paying needs the
                // DIP-15 external account built from the counterparty's
                // encrypted xpub, and when the SDK has permanently
                // failed to build it, every Pay tap ends in a failure
                // the user can do nothing about. Say so instead. A contact
                // added privately has no such account at all: they are paid
                // from Shielded, at the address their request gave.
                switch contact.payability {
                case .channelBroken:
                    paymentsUnavailableNotice(
                        String(
                            localized: "This contact's payment details couldn't be set up. Ask them to send you a new contact request.",
                            comment: "DashPay › Contact profile: text of the warning 'Payments unavailable'."),
                        systemImage: "exclamationmark.triangle.fill")
                case .privateOnly:
                    privatePaySection
                case .payable:
                    // Android Button.Primary.Blue: full-width filled pay CTA.
                    Button {
                        showingPaySheet = true
                    } label: {
                        Label(
                            String(localized: "Pay", comment: "DashPay › Contact profile: button, a verb: send Dash to this contact."),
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

    // MARK: Paying a contact who was added privately

    /// The button while the wallet knows the contact's current private
    /// address, and otherwise why there is none.
    @ViewBuilder
    private var privatePaySection: some View {
        switch privatePay.offer {
        case .pay:
            DashUIKit.DashButton(
                text: String(localized: "Pay privately",
                    comment: "DashPay › Contact profile: button, a verb: opens Send with this contact as the fixed recipient, paid from the private Shielded balance."),
                isEnabled: !privatePay.isReading,
                isLoading: privatePay.isReading,
                fillsWidth: true,
                size: .large,
                style: .filledBlue,
                action: payPrivately)
                .padding(.horizontal, 32)
        case .notRead, .noAddress:
            VStack(spacing: 12) {
                paymentsUnavailableNotice(privatePay.offer.message ?? "", systemImage: "lock.fill")
                if privatePay.offer == .notRead {
                    DashUIKit.DashButton(
                        text: String(localized: "Try again",
                            comment: "DashPay › Contact profile: button, a verb: read the contact requests again."),
                        isEnabled: !privatePay.isReading,
                        isLoading: privatePay.isReading,
                        size: .small,
                        style: .tintedBlue,
                        action: { Task { await privatePay.readAgain() } })
                        .fixedSize()
                }
            }
        }
    }

    private func payPrivately() {
        Task {
            guard let address = await privatePay.addressToPay() else { return }
            ExternalSendHostController.present(
                contact: ContactTarget(contact), address: address, from: paymentAnchor.controller)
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
        guard !isClosing, !detailHoldsScreen else { return }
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
                errorMessage = errorMessageIfNotCancelled(error)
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
                errorMessage = errorMessageIfNotCancelled(error)
            }
        }
    }

    /// A cancelled PIN/biometric prompt is a user action, not an error —
    /// stay silent instead of popping the error alert.
    private func errorMessageIfNotCancelled(_ error: Error) -> String? {
        if case SwiftDashSDKContactsService.ServiceError.authCancelled = error {
            return nil
        }
        return error.localizedDescription
    }

    private func pendingLabel(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "hourglass")
                .font(.system(size: 12))
            Text(text)
                .font(.system(size: 13, weight: .medium))
        }
        .foregroundColor(.dashGolden)
    }

    /// Shown in place of the Pay CTA when the app cannot pay the contact
    /// (`ContactItem.Payability`).
    ///
    /// Says what the user can do, where they can do anything: a broken
    /// channel only clears when the CONTACT sends a fresh request. A
    /// disabled-looking button with no explanation would leave them
    /// tapping and reading a Rust diagnostic instead.
    private func paymentsUnavailableNotice(_ message: String, systemImage: String) -> some View {
        VStack(spacing: 6) {
            Label(
                String(localized: "Payments unavailable", comment: "DashPay › Contact profile: title of a warning shown when payments to this contact cannot work."),
                systemImage: systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.dashGolden)
            Text(message)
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
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Activity",
                comment: "DashPay › Contact profile: title of the section with the payments and contact requests between the user and this contact. Noun."))
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(.dash.primaryText)
            // Legacy profile's info tooltip, inlined: only payments
            // that flowed through the DashPay contact channel appear
            // here — direct-to-address sends are not retained.
            Text(String(localized: "Payments made directly to an address aren't retained here.",
                comment: "DashPay › Contact profile: note under 'Activity'; only payments sent through the contact appear in this list."))
                .font(.system(size: 12))
                .foregroundColor(.dash.tertiaryText)
            ForEach(activityEntries) { entry in
                switch entry {
                case .payment(let payment):
                    paymentRow(payment)
                case .receivedPrivately(let payment):
                    receivedPrivatelyRow(payment)
                case .sentPrivately(let payment):
                    sentPrivatelyRow(payment)
                case .request(let request):
                    requestRow(request)
                }
            }
            // Said only of a list that has nothing left out: a contact paid privately can always have payments
            // the wallet no longer ties to them (`earlierAddressNote`).
            if activityEntries.isEmpty, privatePayments.gap == nil, !isPaidPrivately {
                Text(String(localized: "No payments with this contact yet",
                    comment: "DashPay › Contact profile: text in the Activity section when there are no payments with this contact."))
                    .font(.system(size: 14))
                    .foregroundColor(.dash.secondaryText)
                    .padding(.top, 2)
            }
            if let gap = privatePayments.gap {
                activityNote(gap.message)
                if gap == .readFailed {
                    DashUIKit.DashButton(
                        text: String(localized: "Try again",
                            comment: "DashPay › Contact profile › Activity: button, a verb: read the private payments again after reading them failed."),
                        isEnabled: !privatePayments.isReading,
                        isLoading: privatePayments.isReading,
                        size: .small,
                        style: .tintedBlue,
                        action: { Task { await privatePayments.readAgain() } })
                        .fixedSize()
                        .accessibilityIdentifier("contact_private_payments_read_again")
                }
            }
            if isPaidPrivately {
                activityNote(earlierAddressNote)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.dash.secondaryBackground))
        .padding(.horizontal, 15)
    }

    private var isPaidPrivately: Bool { contact.payability == .privateOnly }

    /// The wallet keeps only the address the contact gives now, so a payment to an earlier one is not in their list.
    private var earlierAddressNote: String {
        String(localized: "A private payment you sent to an earlier address of this contact is only in History on the home screen.",
            comment: "DashPay › Contact profile › Activity: standing note under the payments of a contact who is paid privately. A contact can replace their private address with a new one. 'History' = the list of transactions on the home screen; use the same word as its title.")
    }

    private func activityNote(_ text: String) -> some View {
        Text(text)
            .scaledSystemFont(size: 12, relativeTo: .caption)
            .foregroundColor(.dash.tertiaryText)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 2)
    }

    // MARK: - Activity

    /// A moment in the history with this contact. Payments are only part of it:
    /// before the first one there is still the request that opened the channel,
    /// and a profile that showed nothing until money moved read as empty for a
    /// contact the user had just added.
    private enum ActivityEntry: Identifiable {
        case payment(SwiftDashSDKContactsService.ContactPayment)
        /// Came to the private address the user gave this contact.
        case receivedPrivately(ContactPrivatePaymentsModel.Payment)
        /// Went to the private address the contact gives now.
        case sentPrivately(ContactPrivatePaymentsModel.SentPayment)
        case request(RequestEvent)

        /// nil when the wallet does not know it.
        var date: Date? {
            switch self {
            case .payment(let payment): payment.date
            case .receivedPrivately(let payment): payment.date
            case .sentPrivately(let payment): payment.date
            case .request(let request): request.date
            }
        }

        var id: String {
            switch self {
            case .payment(let payment): "payment-\(payment.id)"
            case .receivedPrivately(let payment): "private-\(payment.id.hexEncodedString())"
            case .sentPrivately(let payment): "sent-private-\(payment.id.hexEncodedString())"
            case .request(let request): "request-\(request.id)"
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
        let entries = payments.map { ActivityEntry.payment($0) }
            + privatePayments.received.map { ActivityEntry.receivedPrivately($0) }
            + privatePayments.sent.map { ActivityEntry.sentPrivately($0) }
            + requestEvents.map { ActivityEntry.request($0) }
        return entries.sorted { ContactPrivatePaymentsModel.isNewer($0.date, than: $1.date) }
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
                Text(verbatim: payment.signedDashText)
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
            if let resolvedTx {
                selectedTransaction = resolvedTx
                selectedPaymentId = payment.id
            }
        }
    }

    /// A payment that came to the private address the user gave this contact.
    /// It says that, and not that the contact paid: anyone who knows the address can.
    private func receivedPrivatelyRow(_ payment: ContactPrivatePaymentsModel.Payment) -> some View {
        privatePaymentRow(
            systemImage: "arrow.down.circle.fill", tint: .dashGreen,
            amount: "+\(payment.amountDuffs.formattedDashAmountWithoutCurrencySymbol) DASH",
            title: String(localized: "Received privately",
                comment: "DashPay › Contact profile › Activity row title: a payment that came to the private address this contact was given. Past participle."),
            note: payment.needsOthersToSpend ? PrivatePaymentOrigin.needsOthersText : nil, date: payment.date)
    }

    private func sentPrivatelyRow(_ payment: ContactPrivatePaymentsModel.SentPayment) -> some View {
        privatePaymentRow(
            systemImage: "arrow.up.circle.fill", tint: .dash.blue,
            amount: payment.amountDuffs.map { "−\($0.formattedDashAmountWithoutCurrencySymbol) DASH" },
            title: String(localized: "Sent privately",
                comment: "DashPay › Contact profile › Activity row title: a payment the user sent to this contact's private address. Past participle."),
            note: payment.isPending ? String(localized: "Pending", comment: "Home › transaction list / details: status of a transaction or swap that has not finished yet. Adjective.") : nil,
            date: payment.date)
    }

    /// `amount` is nil when the wallet does not know it.
    private func privatePaymentRow(
        systemImage: String, tint: Color, amount: String?, title: String, note: String?, date: Date?
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .foregroundColor(tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let amount {
                    Text(verbatim: amount)
                        .scaledSystemFont(size: 14, weight: .medium, relativeTo: .body)
                        .foregroundColor(.dash.primaryText)
                }
                Text(title)
                    .scaledSystemFont(size: 12, relativeTo: .caption)
                    .foregroundColor(.dash.secondaryText)
                if let note {
                    Text(note)
                        .scaledSystemFont(size: 12, relativeTo: .caption)
                        .foregroundColor(.dash.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            Text(date?.formatted(date: .abbreviated, time: .omitted)
                ?? String(localized: "Date not known",
                    comment: "DashPay › Contact profile › Activity: in place of the date of a private payment found after the wallet was restored."))
                .scaledSystemFont(size: 12, relativeTo: .caption)
                .foregroundColor(.dash.tertiaryText)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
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
        privatePayments.reloadSent()
    }

    private func run(_ operation: @escaping () async throws -> Void) {
        guard !isProcessing else { return }
        isProcessing = true
        Task {
            defer { isProcessing = false }
            do {
                try await operation()
                closeProfile()
            } catch SwiftDashSDKContactsService.ServiceError.authCancelled {
                // User backed out of the PIN prompt.
            } catch {
                errorMessage = error.localizedDescription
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
    /// While the sent payment's removal runs, or its outcome is still unread,
    /// the detail must stay up: only it can say what the removal did.
    @State private var detailHoldsScreen = false

    init(contact: ContactItem, onSent: @escaping () -> Void) {
        self.contact = contact
        self.onSent = onSent
        // Built inside the autoclosure, so a re-render of the profile does not
        // construct (and subscribe) a view model only to drop it.
        _viewModel = StateObject(wrappedValue: {
            let viewModel = SendViewModel()
            viewModel.setContactRecipient(contact)
            return viewModel
        }())
    }

    var body: some View {
        Group {
            if let sentDetails {
                DashUIKit.BottomSheet(showBackButton: .constant(false),
                                      isDismissalEnabled: .constant(!detailHoldsScreen),
                                      isCloseButtonEnabled: !detailHoldsScreen) {
                    // The contact's profile is right under this sheet, so
                    // its row goes back there rather than stacking another.
                    TXDetailVCWrapper(
                        model: sentDetails,
                        navigateBack: .constant(false),
                        contactReturn: .init(identityId: contact.contactIdentityId,
                                             goBack: { dismiss() }))
                        .whenHoldingScreen { detailHoldsScreen = $0 }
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
        .interactiveDismissDisabled(viewModel.isContactPaymentInFlight || detailHoldsScreen)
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
