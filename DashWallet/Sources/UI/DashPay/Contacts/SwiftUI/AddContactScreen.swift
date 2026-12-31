//
//  AddContactScreen.swift
//  DashWallet
//
//  Add-contact flow (migration Row #18 phase 3): debounced DPNS
//  prefix search via `searchDpnsNames`, collision detection against
//  the local snapshots, DashPay-key eligibility marking, and the
//  PIN-gated send. Visual design mirrors the Android dash-wallet
//  "Add New Contact" screen (activity_search_dashpay_profile_1.xml):
//  centered icon + "Add a New Contact" headline + "Find a User"
//  subtitle, elevated rounded white search field, white card result
//  rows on the gray background.
//
//  QR entry points ("My QR" / "Scan QR" buttons under the search
//  field): scan another user's `dashpay://user` code — verified
//  against Platform before the send-confirmation sheet opens — and
//  show your own (`MyDashPayUserQRSheet`).
//

import Combine
import SwiftDashSDK
import SwiftUI
import DashUIKit

/// Identity + DPNS full name pair driving the send-confirmation sheet
/// — built from a tapped search row, or from a scan verified via exact
/// DPNS resolution (the SDK's `DpnsSearchResult` is not constructible
/// app-side, and a capped prefix page must not gate a verified scan).
struct ContactCandidate: Identifiable, Equatable {
    let identityId: Data
    let fullName: String
    /// Unique per (name, identity) pair — a contested name shares
    /// `fullName` across contenders.
    var id: String { fullName + "|" + identityId.map { String(format: "%02x", $0) }.joined() }
}

struct AddContactScreen: View {
    @FocusState private var isSearchFocused: Bool

    @StateObject private var model: AddContactViewModel

    private enum Layout {
        static let searchFieldHeight: CGFloat = 52
        static let searchHeaderTopPadding: CGFloat = 12
        static let searchHeaderHeight = searchFieldHeight + searchHeaderTopPadding
    }

    private enum ScrollTarget: Hashable {
        case searchField
    }

    /// `initialQuery` prefills the search (the Contacts tab's network
    /// teaser hands its text over); the search fires on appear so the
    /// results are already loading when the sheet lands. `scannedLink`
    /// enters the same verify-then-preview path as an in-screen scan —
    /// it's how a contact QR scanned elsewhere (the payment scanner)
    /// lands here.
    init(initialQuery: String = "", scannedLink: DashPayUserLink? = nil) {
        _model = StateObject(wrappedValue: AddContactViewModel(initialQuery: initialQuery, scannedLink: scannedLink))
    }

    init(model: @autoclosure @escaping () -> AddContactViewModel) {
        _model = StateObject(wrappedValue: model())
    }

    var body: some View {
        DashUIKit.BottomSheet(showBackButton: .constant(false)) {
            ZStack {
                Color.dash.primaryBackground.ignoresSafeArea()
                GeometryReader { geometry in
                    ScrollViewReader { scrollProxy in
                        ScrollView {
                            LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                                header

                                Section {
                                    LazyVStack(spacing: 0) {
                                        qrButtonsRow
                                            .padding(.horizontal, 24)
                                            .padding(.top, 12)
                                        resultsList
                                    }
                                    // Keep the search anchor reachable even before a
                                    // short/empty result set has enough content to scroll.
                                    .frame(
                                        minHeight: max(0, geometry.size.height - Layout.searchHeaderHeight),
                                        alignment: .top)
                                } header: {
                                    ContactsSearchField(
                                        placeholder: String(localized: "Search by username",
                                            comment: "DashPay › Add contact and Voting › Usernames: placeholder of the search field; the user types a username to find it."),
                                        text: $model.query,
                                        height: Layout.searchFieldHeight,
                                        focus: $isSearchFocused)
                                        .padding(.horizontal, 24)
                                        .padding(.top, Layout.searchHeaderTopPadding)
                                        .frame(maxWidth: .infinity)
                                        .background(Color.dash.primaryBackground)
                                        .id(ScrollTarget.searchField)
                                        .zIndex(1)
                                }
                            }
                        }
                        .onChange(of: isSearchFocused) { _, focused in
                            guard focused else { return }
                            Task { @MainActor in
                                await Task.yield()
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    scrollProxy.scrollTo(ScrollTarget.searchField, anchor: .top)
                                }
                            }
                        }
                    }
                }
            }
            .qrScanPresenterAnchor(model.anchor)
            .fullScreenCover(isPresented: presented(.scanner), onDismiss: {
                model.coverDismissed()
                if let result = model.takeRedirect() {
                    QRScanResultRouter.route(result, from: model.anchor.controller)
                }
            }, content: {
                QRScannerView(
                    mode: .dashPayUser,
                    onResult: { model.scanned($0) },
                    onCancel: { model.closeCover() })
            })
            .sheet(isPresented: presented(.myQR), onDismiss: { model.coverDismissed() }, content: {
                if let link = myUserLink {
                    MyDashPayUserQRSheet(
                        link: link,
                        displayName: DWCurrentUserIdentityInfo.shared.displayName)
                }
            })
            .onAppear { model.appeared() }
            .sheet(item: previewTarget, onDismiss: { model.coverDismissed() }, content: { target in
                AddContactPreviewSheet(
                    result: target,
                    collision: model.collision(identityId: target.identityId),
                    contact: model.contactItem(for: target.identityId),
                    isSending: model.isBusy(target.identityId),
                    onSend: { queue(.send(target)) },
                    onAccept: { queue(.accept(target)) })
            })
            .overlay {
                if model.isVerifyingScan {
                    VStack(spacing: 12) {
                        SwiftUI.ProgressView()
                        Text(String(localized: "Verifying user…", comment: "DashPay Contacts: spinner after scanning a user QR code"))
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(.dash.secondaryText)
                    }
                    .padding(24)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.dash.secondaryBackground)
                            .shadow(color: Color.dash.shadow, radius: 24, x: 0, y: 8))
                } else if let username = model.sentToUsername {
                    VStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 44))
                            .foregroundColor(.dashGreen)
                        Text(String(localized: "Contact request sent to \(username)",
                            comment: "DashPay › Add contact: success message after a contact request was sent. %@ = the other user's username."))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.dash.primaryText)
                            .multilineTextAlignment(.center)
                    }
                    .padding(28)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.dash.secondaryBackground)
                            .shadow(color: Color.dash.shadow, radius: 24, x: 0, y: 8))
                    .padding(.horizontal, 40)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
                }
            }
        }
    }

    /// "My QR" + "Scan QR" side by side under the search field. "My
    /// QR" needs an identity with a DPNS name (the QR encodes both),
    /// so before that "Scan QR" spans the full width alone.
    private var qrButtonsRow: some View {
        HStack(spacing: 10) {
            if myUserLink != nil {
                qrActionButton(
                    String(localized: "My QR", comment: "DashPay Contacts: shows the user's own contact QR code"),
                    systemImage: "qrcode") {
                    model.showMyQR()
                }
            }
            qrActionButton(
                String(localized: "Scan QR", comment: "DashPay › Add contact: button, a verb: open the camera to scan another user's contact QR code."),
                systemImage: "qrcode.viewfinder") {
                model.showScanner()
            }
        }
        .disabled(model.isAwaitingPIN)
    }

    private func qrActionButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .medium))
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
            }
            .foregroundColor(.dash.blue)
            .frame(maxWidth: .infinity)
            .frame(height: 46)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.dash.blue.opacity(0.1)))
        }
        .buttonStyle(.plain)
    }

    /// Android search screen header: icon, headline, subtitle.
    private var header: some View {
        VStack(spacing: 6) {
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.system(size: 56, weight: .light))
                .foregroundColor(.dash.blue)
                .padding(.bottom, 14)
            Text(String(localized: "Add a New Contact", comment: "DashPay › Add contact and Contacts: title of the empty state that invites the user to search for people to add."))
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(.dash.primaryText)
            Text(String(localized: "Find a User", comment: "DashPay › Add contact: subtitle of the empty search screen, under 'Add a New Contact'."))
                .font(.system(size: 16))
                .foregroundColor(.dash.secondaryText)
        }
        .padding(.top, 28)
    }

    @ViewBuilder
    private var resultsList: some View {
        LazyVStack(spacing: 6) {
            if model.isSearching {
                SwiftUI.ProgressView()
                    .padding(.top, 32)
            } else if model.results.isEmpty && model.trimmedQuery.count >= 2 {
                Text(String(localized: "No usernames found",
                    comment: "DashPay › Add contact, Contacts and Username marketplace: message when a username search returns no results."))
                    .font(.system(size: 14))
                    .foregroundColor(.dash.secondaryText)
                    .padding(.top, 32)
            } else if model.trimmedQuery.count < 2 && !model.trimmedQuery.isEmpty {
                Text(String(localized: "Type at least 2 characters to search usernames",
                    comment: "DashPay › Add contact and Username marketplace: hint under the search field while fewer than 2 characters are typed."))
                    .font(.system(size: 14))
                    .foregroundColor(.dash.secondaryText)
                    .padding(.top, 32)
            }
            ForEach(model.results) { result in
                resultRow(result)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.dash.secondaryBackground))
                    .contentShape(Rectangle())
                    // a11y-ignore: A11Y012 the row's name is the button, in `resultRow`
                    .onTapGesture { model.open(result) }
                    .onAppear { model.checkEligibility(id: result.identityId) }
                    .disabled(model.isAwaitingPIN)
            }
        }
        .padding(.horizontal, 15)
        .padding(.top, 16)
    }

    // MARK: Rows

    /// Non-private so `AddContactPreviewSheet` can render the
    /// state-appropriate CTA from the same classification.
    enum Collision {
        case none
        case established
        case alreadyRequested
        case theyAskedUs
        case isSelf
        /// Identity lacks the DashPay-contract encryption/decryption
        /// keys a contact request needs (pre-DashPay identities).
        case missingDashPayKeys
        /// The lists cannot be read for now: nothing about the person is said or offered.
        case unknown
    }

    @ViewBuilder
    private func resultRow(_ result: ContactCandidate) -> some View {
        let state = model.collision(identityId: result.identityId)
        HStack(spacing: 10) {
            // VoiceOver opens the preview from the name: a combined row would swallow its own button.
            HStack(spacing: 10) {
                ContactAvatarView(
                    title: result.fullName,
                    avatarURL: nil,
                    identitySeed: result.identityId)
                    .padding(.leading, 15)
                VStack(alignment: .leading, spacing: 2) {
                    Text(result.fullName.withoutDashSuffix)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundColor(.dash.primaryText)
                        .lineLimit(1)
                    if let hint = collisionText(state) {
                        Text(hint)
                            .font(.system(size: 12))
                            .foregroundColor(state == .alreadyRequested ? .dashGolden : .dash.tertiaryText)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.open(result) }
            Spacer()
            trailingControl(result, state: state)
                .padding(.trailing, 12)
        }
        .frame(height: 70)
    }

    private func collisionText(_ state: Collision) -> String? {
        switch state {
        case .none, .unknown: return nil
        case .established: return String(localized: "Already a contact", comment: "DashPay › Add contact: status of a found user who is already the user's contact.")
        case .alreadyRequested: return String(localized: "Contact Request Pending",
            comment: "DashPay › Contacts, Add contact: status; the user sent a contact request that is not accepted yet.")
        case .theyAskedUs: return String(localized: "Sent you a request", comment: "DashPay › Add contact: status under a found user who has sent the user a contact request.")
        case .isSelf: return String(localized: "This is you", comment: "DashPay › Add contact: status under a found user who is the user themselves.")
        case .missingDashPayKeys: return String(localized: "Can't receive contact requests",
            comment: "DashPay › Add contact: status of a found user whose account cannot receive contact requests yet.")
        }
    }

    @ViewBuilder
    private func trailingControl(_ result: ContactCandidate, state: Collision) -> some View {
        if model.isBusy(result.identityId) {
            SwiftUI.ProgressView()
        } else {
            switch state {
            case .none:
                Button {
                    model.open(result)
                } label: {
                    Image(systemName: "person.badge.plus")
                        .foregroundColor(.dash.blue)
                        .frame(width: 30, height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.dash.blue.opacity(0.1)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Send Contact Request",
                    comment: "DashPay › Add contact: button, and VoiceOver label of the add icon in a result: send a contact request to this user."))
            case .theyAskedUs:
                AcceptPillButton { model.queue(.accept(result)) }
            case .established:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.dashGreen)
            case .alreadyRequested:
                Image(systemName: "hourglass")
                    .foregroundColor(.dashGolden)
            case .isSelf, .unknown:
                EmptyView()
            case .missingDashPayKeys:
                Image(systemName: "lock.slash")
                    .foregroundColor(.dash.tertiaryText)
            }
        }
    }

    // MARK: My QR / scanning

    /// The current user's scannable identity payload — nil until the
    /// identity is registered AND owns a DPNS name (the QR encodes
    /// both, so there is nothing honest to show before that).
    private var myUserLink: DashPayUserLink? {
        guard let identityId = DWCurrentUserIdentityInfo.shared.identityId,
              let username = DWCurrentUserIdentityInfo.shared.username
        else { return nil }
        return DashPayUserLink(identityId: identityId, username: username.withoutDashSuffix)
    }

    // MARK: Presentation

    private func presented(_ cover: AddContactViewModel.Cover) -> Binding<Bool> {
        Binding(
            get: { model.cover == cover },
            set: { if !$0, model.cover == cover { model.closeCover() } })
    }

    private var previewTarget: Binding<ContactCandidate?> {
        Binding(
            get: { if case .preview(let target) = model.cover { return target } else { return nil } },
            set: { if $0 == nil, case .preview = model.cover { model.closeCover() } })
    }

    private func queue(_ action: AddContactViewModel.PreviewAction) {
        isSearchFocused = false
        model.queue(action)
    }
}

// MARK: - AddContactPreviewSheet

/// Preview shown when a search result is tapped — the SDK-side stand-in
/// for the legacy `DWUserProfileViewController` a user reached before
/// sending a request. It confirms who you're adding (avatar, name,
/// username, and — when we already hold it — the contact's profile
/// message) and carries the send/accept CTA, with Pay under it for anyone
/// but an established contact, the payer, and anyone while the identity's
/// lists are not known yet.
///
/// Honest limitation: the SDK exposes no on-chain profile fetch for an
/// arbitrary identity (`getDashPayProfile`/`getContactProfile` read the
/// local cache only), so for a true stranger this shows the DPNS
/// username + placeholder avatar, not a fetched bio. Real profile
/// fields appear once the identity is one of our contacts/requesters
/// (`contact` non-nil). Nothing is fabricated when the data is absent.
struct AddContactPreviewSheet: View {
    let result: ContactCandidate
    let collision: AddContactScreen.Collision
    /// The already-materialized contact row when this identity is known
    /// (established / incoming / outgoing); nil for a true stranger.
    let contact: ContactItem?
    /// A Send or Accept for this person is running: its button waits, so a tap is never dropped.
    let isSending: Bool
    let onSend: () -> Void
    let onAccept: () -> Void
    /// The shielded payments History names for this person (AC-15).
    @StateObject private var payments: PersonPaymentsViewModel
    /// The tapped payment, as it was when tapped: its details replace the preview in place.
    @State private var selectedPayment: ShieldedActivityItem?
    @Environment(\.dismiss)
    private var dismiss

    init(result: ContactCandidate, collision: AddContactScreen.Collision, contact: ContactItem?,
         isSending: Bool = false,
         onSend: @escaping () -> Void, onAccept: @escaping () -> Void,
         contactPayments: ShieldedContactPayments = .shared) {
        self.result = result
        self.collision = collision
        self.contact = contact
        self.isSending = isSending
        self.onSend = onSend
        self.onAccept = onAccept
        _payments = StateObject(wrappedValue: PersonPaymentsViewModel(
            identityId: result.identityId, contactPayments: contactPayments))
    }

    /// Whether the preview offers Pay: to anyone found who is not a contact and not the payer (pay-any-username AC-08).
    static func offersPay(_ collision: AddContactScreen.Collision) -> Bool {
        switch collision {
        case .none, .theyAskedUs, .alreadyRequested, .missingDashPayKeys: return true
        case .established, .isSelf, .unknown: return false
        }
    }

    @StateObject private var payPresenter = UsernamePayPresenter(logName: "Add contact")
    /// Pay opens from a full-size controller: its sheet measures itself by that width.
    @State private var presenterAnchor = PresentingController()

    /// No card and no empty text with nothing to list (AC-15).
    static func showsActivity(_ collision: AddContactScreen.Collision, rows: [ShieldedActivityItem]) -> Bool {
        offersPay(collision) && !rows.isEmpty
    }

    private var showsActivity: Bool { Self.showsActivity(collision, rows: payments.rows) }

    private var username: String { result.fullName.withoutDashSuffix }
    private var title: String { contact?.displayTitle ?? username }

    var body: some View {
        DashUIKit.BottomSheet(
            title: selectedPayment == nil ? "" : ContactActivityCard<EmptyView>.detailsTitle,
            showBackButton: Binding(get: { selectedPayment != nil }, set: { _ in }),
            onBackButtonPressed: { selectedPayment = nil },
            content: {
                ZStack {
                    Color.dash.primaryBackground.ignoresSafeArea()
                    if let selectedPayment {
                        ScrollView { ShieldedActivityDetailsView(item: selectedPayment) }
                    }
                    // Stays in the tree under the details, so the presenter Pay opens from is kept.
                    VStack(spacing: 12) {
                        // The description scrolls and the buttons stay below it, at any sheet height and text size.
                        // With payments to list the buttons scroll with it, the list under them.
                        ScrollView {
                            VStack(spacing: 12) {
                                description
                                if showsActivity {
                                    actions
                                    activity
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        if !showsActivity { actions.padding(.bottom, 24) }
                    }
                    .opacity(selectedPayment == nil ? 1 : 0)
                    .allowsHitTesting(selectedPayment == nil)
                    .accessibilityHidden(selectedPayment != nil)
                }
            })
        // VoiceOver's escape does what the header does: back from a payment's details, else close. Nothing while
        // something Pay opened covers the preview, whose header is out of reach then too (AC-09).
        .accessibilityAction(.escape) {
            guard !payPresenter.isCoveringScreen else { return }
            if selectedPayment != nil { selectedPayment = nil } else { dismiss() }
        }
        .onChange(of: payments.scopeMoves) { _, _ in selectedPayment = nil }
        .background(PresentingControllerAnchor(anchor: presenterAnchor))
        // With Pay under the other action the preview does not fit half the screen.
        .presentationDetents(Self.offersPay(collision) ? [.large] : [.medium, .large])
        .presentationDragIndicator(.hidden)
    }

    @ViewBuilder private var description: some View {
        ContactAvatarView(
            title: title,
            avatarURL: contact?.avatarURL,
            identitySeed: result.identityId,
            size: 88)
            .padding(.top, 28)
        Text(title)
            .font(.system(size: 22, weight: .bold))
            .foregroundColor(.dash.primaryText)
        // Kept even when it equals the title: the title may be an
        // alias for an already-known contact, and the registered
        // username is what the request is actually addressed to.
        Text(username)
            .font(.system(size: 14))
            .foregroundColor(.dash.secondaryText)
        // Before accepting a request or sending one, the id is the
        // only field that distinguishes two identities presenting
        // the same DPNS label.
        ContactIdentityIdView(identityId: result.identityId)
            .padding(.top, 2)
        if let message = contact?.publicMessage, !message.isEmpty {
            Text(message)
                .font(.system(size: 14))
                .foregroundColor(.dash.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
                .padding(.top, 2)
        }
        if let rationale {
            Text(rationale)
                .font(.system(size: 14))
                .foregroundColor(.dash.tertiaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 28)
                .padding(.top, 4)
        }
    }

    private var actions: some View {
        VStack(spacing: 8) {
            cta
            if Self.offersPay(collision) { payButton }
        }
        .padding(.horizontal, 24)
    }

    private var activity: some View {
        ContactActivityCard {
            if payments.showsIdentitySyncing { ContactProfileIdentitySyncingRow() }
            ForEach(payments.rows) { item in
                ContactActivityShieldedButton(item: item) { selectedPayment = item }
            }
        }
        .padding(.top, 8)
        .padding(.bottom, 24)
    }

    /// State-appropriate framing copy — the persuasive "pay directly by
    /// username, keep a shared history" line the legacy send-request
    /// cell showed, adapted per collision state.
    private var rationale: String? {
        switch collision {
        case .none, .alreadyRequested:
            return String(localized: "Add \(username) as a contact to keep a shared history of your payments.",
                comment: "DashPay › Add contact › user preview sheet: explanation. %@ = the other user's username.")
        case .theyAskedUs:
            return String(localized: "\(username) wants to connect. Accept to keep a shared history of your payments.",
                comment: "DashPay › Add contact › user preview sheet: explanation when this user has sent a contact request. %@ = the other user's username.")
        case .established:
            return String(localized: "You're already connected — you can pay each other directly by username.",
                comment: "DashPay › Add contact › user preview sheet: explanation when the user is already a contact.")
        case .isSelf:
            return String(localized: "This is your own identity.",
                comment: "DashPay › Add contact › user preview sheet: explanation when the found user is the user themselves. Identity = the user's account on the Dash network.")
        case .missingDashPayKeys:
            return String(localized: "This user hasn't set up the keys needed to receive contact requests yet.",
                comment: "DashPay › Add contact: explanation, and an error after a tap, for a user whose account cannot receive contact requests yet.")
        case .unknown:
            return nil
        }
    }

    @ViewBuilder
    private var cta: some View {
        switch collision {
        case .none:
            primaryButton(String(localized: "Send Contact Request",
                comment: "DashPay › Add contact: button, and VoiceOver label of the add icon in a result: send a contact request to this user."), color: .dash.blue) {
                onSend()
            }
            .disabled(isSending)
        case .theyAskedUs:
            primaryButton(String(localized: "Accept", comment: "DashPay › Contacts: button, a verb: accept the other user's contact request."), color: .dashGreen) {
                onAccept()
            }
            .disabled(isSending)
        case .alreadyRequested:
            statusLabel(String(localized: "Contact Request Pending",
                comment: "DashPay › Contacts, Add contact: status; the user sent a contact request that is not accepted yet."), systemImage: "hourglass", color: .dashGolden)
        case .established:
            statusLabel(String(localized: "Already a contact",
                comment: "DashPay › Add contact: status of a found user who is already the user's contact."), systemImage: "checkmark.circle.fill", color: .dashGreen)
        case .isSelf:
            EmptyView()
        case .missingDashPayKeys:
            statusLabel(String(localized: "Can't receive contact requests",
                comment: "DashPay › Add contact: status of a found user whose account cannot receive contact requests yet."), systemImage: "lock.slash", color: .dash.tertiaryText)
        case .unknown:
            EmptyView()
        }
    }

    private var payButton: some View {
        DashUIKit.DashButton(
            // swiftlint:disable:next line_length
            text: String(localized: "Pay", comment: "DashPay › Contact profile and Add contact preview: button, a verb: send Dash to this person."),
            fillsWidth: true,
            size: .large,
            style: .tintedBlue,
            action: openPayChoice)
    }

    /// The pay choice and the payment run over this sheet, which stays until they are left (AC-08, AC-09).
    private func openPayChoice() {
        guard let from = presenterAnchor.controller, payPresenter.tapPay() else { return }
        let choice = ContactPayChoiceViewModel(
            identityId: result.identityId, username: result.fullName, reader: ContactRecipientReader(),
            profiles: ContactProfileRefresher())
        payPresenter.open(
            choice, over: from, origin: .presenter,
            // No Core way is offered to someone who is not a contact.
            openCore: { _, _ in payPresenter.coreDismissed() },
            mayClose: { false }, close: {})
    }

    private func primaryButton(_ title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Color.dash.whiteText)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(color))
        }
        .buttonStyle(.plain)
    }

    private func statusLabel(_ title: String, systemImage: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
            Text(title).font(.system(size: 14, weight: .medium))
        }
        .foregroundColor(color)
        .frame(maxWidth: .infinity)
        .frame(height: 48)
    }
}

// MARK: - MyDashPayUserQRSheet

/// "My QR" — the counterpart of the scan button: renders the current
/// user's `DashPayUserLink` (identity id + preferred username) as a
/// Dash-branded QR code (`QRCodeGenerator.dashStyledImage`) another
/// Dash Wallet can scan to open the send-request confirmation for
/// this user.
struct MyDashPayUserQRSheet: View {
    let link: DashPayUserLink
    let displayName: String?

    @State private var qrImage: UIImage?

    var body: some View {
        DashUIKit.BottomSheet(showBackButton: .constant(false)) {
            ZStack {
                Color.dash.primaryBackground.ignoresSafeArea()
                VStack(spacing: 6) {
                    Text(displayName ?? link.username)
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(.dash.primaryText)
                        .padding(.top, 20)
                    if displayName != nil {
                        Text(link.username)
                            .font(.system(size: 14))
                            .foregroundColor(.dash.secondaryText)
                    }
                    Group {
                        if let qrImage {
                            Image(uiImage: qrImage)
                                .resizable()
                                .scaledToFit()
                        } else {
                            SwiftUI.ProgressView()
                        }
                    }
                    .frame(width: 240, height: 240)
                    .padding(20)
                    // The branded QR draws Dash-blue modules on a
                    // transparent background — keep the card white in
                    // dark mode so camera scanners keep their contrast.
                    .background(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color.white)
                            .shadow(color: Color.dash.shadow, radius: 16, x: 0, y: 4))
                    .padding(.top, 14)
                    Text(String(localized: "Let another Dash Wallet user scan this code to add you as a contact.", comment: "DashPay Contacts: caption under the user's own QR code"))
                        .font(.system(size: 14))
                        .foregroundColor(.dash.tertiaryText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 32)
                        .padding(.top, 14)
                    Spacer()
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.hidden)
        .onAppear {
            if qrImage == nil {
                qrImage = QRCodeGenerator.dashStyledImage(for: link.uriString, size: 240)
            }
        }
    }
}

#if DEBUG
#if DASHPAY
/// Fixed answers for the previews.
@MainActor
private final class PreviewAddContactService: AddContactService {
    var contacts: [ContactItem] = []
    var incomingRequests: [ContactItem] = []
    var outgoingRequests: [ContactItem] = []
    var listsOwner: Data? = Data([7])
    var changes: AnyPublisher<Void, Never> { Empty().eraseToAnyPublisher() }
    var answeringRequests: AnyPublisher<Set<Data>, Never> { Empty().eraseToAnyPublisher() }

    func findUsernames(prefix: String, limit: UInt32) async throws -> [UsernameSearch.Found] {
        ["alice.dash", "alice_with_a_very_long_username_to_cut.dash"].enumerated().map { index, name in
            UsernameSearch.Found(identityId: Data(repeating: UInt8(index + 1), count: 32), username: name)
        }
    }

    func resolveUsername(_ username: String) async throws -> Data? { nil }
    func contactItem(for identityId: Data) -> ContactItem? { nil }
    func contactRequestEligibility(for identityIds: [Data]) async -> [Data: Bool] { [:] }
    func sendContactRequest(
        to recipientId: Data, usernameHint: String?, authorized: @MainActor () -> Void) async throws {}
    func refresh() {}
    func acceptContactRequest(from senderId: Data, authorized: @MainActor () -> Void) async throws {}
}

#Preview("Add contact, empty") {
    AddContactScreen(model: AddContactViewModel(
        service: PreviewAddContactService(), ownIdentity: { .identity(Data([7])) }, normalize: { $0 }))
}

#Preview("Add contact, results") {
    AddContactScreen(model: AddContactViewModel(
        initialQuery: "al", service: PreviewAddContactService(), ownIdentity: { .identity(Data([7])) },
        normalize: { $0 }))
}
#endif

private func previewPerson(_ collision: AddContactScreen.Collision) -> AddContactPreviewSheet {
    AddContactPreviewSheet(
        result: ContactCandidate(identityId: Data(repeating: 1, count: 32), fullName: "alice.dash"),
        collision: collision, contact: nil, onSend: {}, onAccept: {})
}

#Preview("Add contact preview, cannot receive requests") { previewPerson(.missingDashPayKeys) }
#Preview("Add contact preview, request pending") { previewPerson(.alreadyRequested) }
#Preview("Add contact preview, they asked you") { previewPerson(.theyAskedUs) }
#Preview("Add contact preview, relationship not known") { previewPerson(.unknown) }

#Preview("Add contact preview, largest text") {
    AddContactPreviewSheet(
        result: ContactCandidate(identityId: Data(repeating: 1, count: 32), fullName: "a_long_username_to_wrap.dash"),
        collision: .none, contact: nil, onSend: {}, onAccept: {})
        .dynamicTypeSize(.accessibility5)
}
#endif
