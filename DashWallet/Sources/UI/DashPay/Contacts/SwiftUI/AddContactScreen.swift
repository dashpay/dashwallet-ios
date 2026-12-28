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

import SwiftDashSDK
import SwiftUI
import DashUIKit

/// Identity + DPNS full name pair driving the send-confirmation sheet
/// — built from a tapped search row, or from a scan verified via exact
/// DPNS resolution (the SDK's `DpnsSearchResult` is not constructible
/// app-side, and a capped prefix page must not gate a verified scan).
struct ContactCandidate: Identifiable, Equatable {
    let identityId: Data
    /// How the user knows them: the DPNS name, or what a contact row shows
    /// while that is unknown.
    let fullName: String
    /// Unique per (name, identity) pair — a contested name shares
    /// `fullName` across contenders.
    var id: String { fullName + "|" + identityId.map { String(format: "%02x", $0) }.joined() }
}

extension ContactCandidate {
    init(_ contact: ContactItem) {
        self.init(identityId: contact.contactIdentityId, fullName: contact.username ?? contact.displayTitle)
    }
}

struct AddContactScreen: View {
    @FocusState private var isSearchFocused: Bool

    @State private var query: String
    /// Cleared once verified: `onAppear` runs again whenever this screen's
    /// own scanner cover closes, and must not replay the routed link.
    @State private var scannedLink: DashPayUserLink?
    @State private var pendingRedirect: QRScanResult?
    @State private var presenterAnchor = QRScanPresenterAnchor()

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
        _query = State(initialValue: initialQuery)
        _scannedLink = State(initialValue: scannedLink)
    }

    @State private var results: [DpnsSearchResult] = []
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>? = nil
    @State private var showScanner = false
    @State private var showMyQR = false
    /// A scanned user QR is being verified against Platform (DPNS
    /// lookup + identity id match) — drives the blocking spinner.
    @State private var isVerifyingScan = false
    /// The in-flight verification. Canceled by the next scan and on
    /// screen dismissal so a stale lookup can never overwrite the
    /// newer one's preview, error or spinner state.
    @State private var scanVerifyTask: Task<Void, Never>? = nil

    @StateObject private var viewModel = ContactRequestFlow()
    /// Observed for the relationships the rows show.
    @ObservedObject private var service = SwiftDashSDKContactsService.shared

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
                                        text: $query,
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
            .qrScanPresenterAnchor(presenterAnchor)
            .fullScreenCover(isPresented: $showScanner, onDismiss: routePendingRedirect) {
                QRScannerView(
                    mode: .dashPayUser,
                    onResult: { handleScanResult($0) },
                    onCancel: { showScanner = false })
            }
            .sheet(isPresented: $showMyQR) {
                if let link = myUserLink {
                    MyDashPayUserQRSheet(
                        link: link,
                        displayName: DWCurrentUserIdentityInfo.shared.displayName)
                }
            }
            .onChange(of: query) { _, _ in
                scheduleSearch()
            }
            .onAppear {
                if !trimmedQuery.isEmpty {
                    scheduleSearch()
                }
                if let scannedLink {
                    self.scannedLink = nil
                    verifyScannedLink(scannedLink)
                }
            }
            .onDisappear {
                scanVerifyTask?.cancel()
                scanVerifyTask = nil
                isVerifyingScan = false
            }
            .contactRequestFlow(viewModel, onAction: { isSearchFocused = false })
            .overlay {
                if isVerifyingScan {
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
                } else if let contact = viewModel.payingContact {
                    VStack(spacing: 12) {
                        SwiftUI.ProgressView()
                        Text(String(localized: "Sending your private request to \(contact.displayTitle)…",
                            comment: "DashPay › Add contact: progress message while a private contact request is sent and paid for. %@ = the other user's username."))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.dash.primaryText)
                            .multilineTextAlignment(.center)
                        Text(String(localized: "This takes a minute or two. You can close this screen.",
                            comment: "DashPay › Add contact: second line of the progress message while a private contact request is sent; it goes on without the screen."))
                            .scaledSystemFont(size: 13, relativeTo: .footnote)
                            .foregroundColor(.dash.secondaryText)
                            .multilineTextAlignment(.center)
                    }
                    .padding(28)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.dash.secondaryBackground)
                            .shadow(color: Color.dash.shadow, radius: 24, x: 0, y: 8))
                    .padding(.horizontal, 40)
                } else if let username = viewModel.sentToUsername {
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
            .animation(.default, value: viewModel.sentToUsername)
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
                    showMyQR = true
                }
            }
            qrActionButton(
                String(localized: "Scan QR", comment: "DashPay › Add contact: button, a verb: open the camera to scan another user's contact QR code."),
                systemImage: "qrcode.viewfinder") {
                showScanner = true
            }
        }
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
            if isSearching {
                SwiftUI.ProgressView()
                    .padding(.top, 32)
            } else if results.isEmpty && trimmedQuery.count >= 2 {
                Text(String(localized: "No usernames found",
                    comment: "DashPay › Add contact, Contacts and Username marketplace: message when a username search returns no results."))
                    .font(.system(size: 14))
                    .foregroundColor(.dash.secondaryText)
                    .padding(.top, 32)
            } else if trimmedQuery.count < 2 && !trimmedQuery.isEmpty {
                Text(String(localized: "Type at least 2 characters to search usernames",
                    comment: "DashPay › Add contact and Username marketplace: hint under the search field while fewer than 2 characters are typed."))
                    .font(.system(size: 14))
                    .foregroundColor(.dash.secondaryText)
                    .padding(.top, 32)
            }
            ForEach(results) { result in
                resultRow(result)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.dash.secondaryBackground))
                    .contentShape(Rectangle())
                    .onTapGesture { viewModel.previewTarget = candidate(result) }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .onAppear { viewModel.checkEligibilityIfNeeded(id: result.identityId) }
            }
        }
        .padding(.horizontal, 15)
        .padding(.top, 16)
    }

    // MARK: Rows

    /// The sheet-driving candidate for a tapped search row.
    private func candidate(_ result: DpnsSearchResult) -> ContactCandidate {
        ContactCandidate(identityId: result.identityId, fullName: result.fullName)
    }

    @ViewBuilder
    private func resultRow(_ result: DpnsSearchResult) -> some View {
        let state = viewModel.collision(identityId: result.identityId)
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
                        .foregroundColor(isWaiting(state) ? .dashGolden : .dash.tertiaryText)
                }
            }
            Spacer()
            trailingControl(result, state: state)
                .padding(.trailing, 12)
        }
        .frame(height: 70)
    }

    private func isWaiting(_ state: ContactRequestFlow.Collision) -> Bool {
        switch state {
        case .alreadyRequested, .unsettled: return true
        case .none, .established, .theyAskedUs, .isSelf, .missingDashPayKeys: return false
        }
    }

    private func collisionText(_ state: ContactRequestFlow.Collision) -> String? {
        switch state {
        case .none: return nil
        case .unsettled(let hold): return hold.caption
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
    private func trailingControl(_ result: DpnsSearchResult, state: ContactRequestFlow.Collision) -> some View {
        if viewModel.busyIds.contains(result.identityId) || state == .unsettled(.sending) {
            SwiftUI.ProgressView()
        } else {
            switch state {
            case .none:
                Button {
                    viewModel.previewTarget = candidate(result)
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
                AcceptPillButton { viewModel.accept(candidate(result)) }
            case .established:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.dashGreen)
            case .alreadyRequested, .unsettled:
                Image(systemName: "hourglass")
                    .foregroundColor(.dashGolden)
            case .isSelf:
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

    /// Scanned user link → verify against Platform → the same
    /// send-confirmation sheet a search result tap opens. (Parsing and
    /// wrong-payload rejection happen inside the scanner now.) Verification
    /// is an exact DPNS resolution (`resolveUsername`) that must return
    /// the scanned identity id — not a capped prefix page that could
    /// miss the identity, and never the QR's own unproven claim. The
    /// search field is left untouched so no second (debounced) lookup
    /// races this one.
    ///
    /// Every UI-state write happens on the main actor after a
    /// cancellation check, and a new scan cancels the previous task
    /// first, so a slow stale lookup can neither clear the newer
    /// scan's spinner nor overwrite its result.
    private func handleScanResult(_ result: QRScanResult) {
        showScanner = false
        switch result {
        case .dashPayUser(let link):
            verifyScannedLink(link)
        case .payment, .invitation:
            // Accepted redirect offer: the QR belongs to another flow —
            // leave this sheet for it once the scanner is gone.
            pendingRedirect = result
        case .dashConnect, .text:
            // The contact scanner produces neither: only Home's payment
            // scanner reads DashConnect codes, and only field scanners
            // hand back text.
            break
        }
    }

    private func routePendingRedirect() {
        guard let result = pendingRedirect else { return }
        pendingRedirect = nil
        QRScanResultRouter.route(result, from: presenterAnchor.controller)
    }

    private func verifyScannedLink(_ link: DashPayUserLink) {
        // A new scan replaces the previous one wholesale — cancel its
        // verification first, so an invalid code can't leave a stale
        // lookup spinning behind the error alert and popping the prior
        // QR's preview later.
        scanVerifyTask?.cancel()
        scanVerifyTask = nil
        isVerifyingScan = true
        scanVerifyTask = Task {
            defer {
                // A canceled task's replacement owns the spinner now.
                if !Task.isCancelled {
                    isVerifyingScan = false
                }
            }
            do {
                let ownerId = try await service.resolveUsername(link.username)
                guard !Task.isCancelled else { return }
                guard ownerId == link.identityId else {
                    viewModel.errorMessage = String(localized: "\(link.username) couldn't be verified on the Dash network. The QR code may be outdated.",
                        comment: "DashPay › Add contact: error after scanning a user's QR code whose username does not match its account. %@ = the scanned username.")
                    return
                }
                viewModel.checkEligibilityIfNeeded(id: link.identityId)
                viewModel.previewTarget = ContactCandidate(
                    identityId: link.identityId,
                    // Search rows carry the ".dash"-suffixed full name;
                    // keep the scan-sourced candidate consistent.
                    fullName: link.username + ".dash")
            } catch {
                guard !Task.isCancelled else { return }
                viewModel.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: Search

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespaces)
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        let prefix = trimmedQuery
        guard prefix.count >= 2 else {
            results = []
            isSearching = false
            return
        }
        searchTask = Task {
            // Debounce keystrokes; canceled by the next onChange.
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            isSearching = true
            defer { isSearching = false }
            do {
                // limit 0 → the SDK's default cap (100), matching the
                // legacy global search's page size. Eligibility is
                // resolved lazily per visible row (below) so a large
                // result set doesn't fan out a key query for every hit.
                let found = try await service.searchUsernames(prefix: prefix)
                guard !Task.isCancelled else { return }
                results = found
            } catch {
                guard !Task.isCancelled else { return }
                results = []
                viewModel.errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - Contact request sheet and messages

extension View {
    /// Shows what `flow` asks and tells the user: the sheet about a request to
    /// someone or the answer to theirs, and how one ended. `isCovered` is true
    /// while the screen has another sheet open, which then shows the messages.
    /// `onAction` runs when the user takes the sheet's action, before it closes.
    func contactRequestFlow(
        _ flow: ContactRequestFlow, isCovered: Bool = false, onAction: @escaping () -> Void = {}
    ) -> some View {
        modifier(ContactRequestFlowModifier(flow: flow, isCovered: isCovered, onAction: onAction))
    }
}

private struct ContactRequestFlowModifier: ViewModifier {
    @ObservedObject var flow: ContactRequestFlow
    let isCovered: Bool
    let onAction: () -> Void
    /// Observed for the relationship the sheet shows, and for missed results.
    @ObservedObject private var service = SwiftDashSDKContactsService.shared

    func body(content: Content) -> some View {
        content
            .onAppear { if !isCovered { flow.screenAppeared() } }
            .onDisappear { flow.screenDisappeared() }
            .onChange(of: isCovered) { isCovered ? flow.screenDisappeared() : flow.screenAppeared() }
            .onChange(of: service.missedNotice) { flow.showMissedNotice() }
            .alert(
                String(localized: "Error", comment: "Title of an error alert. Noun."),
                isPresented: Binding(
                    get: { flow.errorMessage != nil },
                    set: { if !$0 { flow.errorMessage = nil } })
            ) {
                Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), role: .cancel) {}
            } message: {
                Text(flow.errorMessage ?? "")
            }
            .alert(
                flow.notice?.title ?? "",
                isPresented: Binding(
                    get: { flow.notice != nil },
                    set: { if !$0 { flow.notice = nil } })
            ) {
                if flow.noticeOffersRetry {
                    Button(String(localized: "Try Again", comment: "DashPay › Add contact: button, a verb: start over with a contact request that was not sent.")) {
                        flow.retryAfterNotice()
                    }
                    Button(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), role: .cancel) {}
                } else {
                    Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), role: .cancel) {}
                }
            } message: {
                Text(flow.notice?.message ?? "")
            }
            .sheet(
                item: $flow.previewTarget,
                onDismiss: flow.performQueuedAction
            ) { target in
                AddContactPreviewSheet(
                    result: target,
                    collision: flow.collision(identityId: target.identityId),
                    contact: service.contactItem(for: target.identityId),
                    preview: flow.preview,
                    onReload: { Task { await flow.reloadPreview(for: target) } },
                    onAction: { action in
                        onAction()
                        flow.choose(action)
                    })
                    .task { await flow.loadPreview(for: target) }
            }
    }
}

// MARK: - AddContactPreviewSheet

/// Preview shown when a search result is tapped — the SDK-side stand-in
/// for the legacy `DWUserProfileViewController` a user reached before
/// sending a request. It confirms who you're adding (avatar, name,
/// username, and — when we already hold it — the contact's profile
/// message) and carries the single send/accept CTA.
///
/// Honest limitation: the SDK exposes no on-chain profile fetch for an
/// arbitrary identity (`getDashPayProfile`/`getContactProfile` read the
/// local cache only), so for a true stranger this shows the DPNS
/// username + placeholder avatar, not a fetched bio. Real profile
/// fields appear once the identity is one of our contacts/requesters
/// (`contact` non-nil). Nothing is fabricated when the data is absent.
struct AddContactPreviewSheet: View {
    let result: ContactCandidate
    let collision: ContactRequestFlow.Collision
    /// The already-materialized contact row when this identity is known
    /// (established / incoming / outgoing); nil for a true stranger.
    let contact: ContactItem?
    /// What a request takes; read only for someone the user can ask.
    let preview: ContactRequestFlow.PreviewState
    let onReload: () -> Void
    let onAction: (ContactRequestFlow.PreviewAction) -> Void

    /// Tall enough for the explanation above the button; half of the screen is not.
    private static let compactDetent = PresentationDetent.fraction(0.67)
    @State private var detent = Self.compactDetent

    private var username: String { result.fullName.withoutDashSuffix }
    private var title: String { contact?.displayTitle ?? username }

    /// The collision as the sheet shows it: what the preview found out beside
    /// what the lists know.
    private var shownCollision: ContactRequestFlow.Collision {
        guard isOpen(collision), case .ready(let ready) = preview else { return collision }
        if let hold = ready.hold { return .unsettled(hold) }
        if case .notAvailable = ready.step { return .missingDashPayKeys }
        return collision
    }

    /// Whether the user can act: send a request, or answer theirs.
    private func isOpen(_ collision: ContactRequestFlow.Collision) -> Bool {
        collision == .none || collision == .theyAskedUs
    }

    var body: some View {
        DashUIKit.BottomSheet(showBackButton: .constant(false)) {
            // Scrollable, so everything stays reachable on a small screen and at
            // large text sizes. What the button costs, and why it cannot be
            // done, stay on screen beside it.
            ScrollView {
                VStack(spacing: 12) {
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
                    Text(rationale)
                        .font(.system(size: 14))
                        .foregroundColor(.dash.secondaryText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 28)
                        .padding(.top, 4)
                }
                .frame(maxWidth: .infinity)
                .padding(.bottom, 16)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 12) {
                    if let fee {
                        feeRow(fee.text, source: fee.source)
                    }
                    if let refusal {
                        Text(refusal)
                            .scaledSystemFont(size: 14, weight: .medium, relativeTo: .subheadline)
                            .foregroundColor(.dash.red)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    cta
                }
                .padding(.horizontal, 24)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .background(Color.dash.primaryBackground)
            }
            .background(Color.dash.primaryBackground)
        }
        .presentationDetents([Self.compactDetent, .large], selection: $detent)
        // The full height, so the explanation shows without scrolling. Also when
        // the sheet opens with the cost known already, as it does for an answer.
        .onChange(of: asksForMore, initial: true) { _, asksForMore in
            if asksForMore { detent = .large }
        }
        .presentationDragIndicator(.hidden)
    }

    /// What the sheet says about the person, or about what a request to them takes.
    private var rationale: String {
        switch shownCollision {
        case .none:
            if case .ready(let ready) = preview {
                switch ready.step {
                case .keyExchange:
                    return String(localized: "This contact request is private: nothing on the blockchain links the two of you. It is paid from your Shielded balance and takes a minute or two to send.",
                        comment: "DashPay › Add contact › user preview sheet: explanation of a private contact request before the user sends it. Shielded = the wallet's private balance.")
                case .enableDashPay:
                    return String(localized: "Your identity needs the DashPay keys before you can send \(username) a contact request. Adding them is a one time event.",
                        comment: "DashPay › Add contact › user preview sheet: explanation when the user's identity (account) first needs keys. %@ = the other user's username.")
                case .addKeyExchangeKeys:
                    return String(localized: "Your identity needs new keys before you can send \(username) a private contact request. Adding them is a one time event.",
                        comment: "DashPay › Add contact › user preview sheet: explanation when the user's identity (account) lacks the keys of private requests. %@ = the other user's username.")
                case .classical, .notAvailable:
                    break
                }
            }
            return addRationale
        case .alreadyRequested:
            return addRationale
        case .unsettled(.sending):
            return String(localized: "Your contact request to \(username) is being sent. This takes a minute or two.",
                comment: "DashPay › Add contact › user preview sheet: explanation while the app sends and pays for the user's request. %@ = the other user's username.")
        case .unsettled:
            return String(localized: "A contact request to \(username) may already be on its way. The app keeps checking and shows the result in your contacts.",
                comment: "DashPay › Add contact › user preview sheet: explanation while an earlier request is not confirmed. %@ = the other user's username.")
        case .theyAskedUs:
            if case .ready(let ready) = preview {
                switch ready.step {
                case .keyExchange:
                    return String(localized: "\(username) wants to connect. Your answer is private too: nothing on the blockchain links the two of you. It is paid from your Shielded balance and takes a minute or two to send.",
                        comment: "DashPay › Contacts › sheet before the user accepts a private contact request. %@ = the other user's username. Shielded = the wallet's private balance.")
                case .enableDashPay:
                    return String(localized: "Your identity needs the DashPay keys before you can accept the request from \(username). Adding them is a one time event.",
                        comment: "DashPay › Contacts › sheet before the user accepts a contact request: the user's identity (account) first needs keys. %@ = the other user's username.")
                case .addKeyExchangeKeys:
                    return String(localized: "Your identity needs new keys before you can accept the private request from \(username). Adding them is a one time event.",
                        comment: "DashPay › Contacts › sheet before the user accepts a private contact request: the user's identity (account) lacks the keys for it. %@ = the other user's username.")
                case .classical, .notAvailable:
                    break
                }
            }
            if contact?.payability == .privateOnly {
                return String(localized: "\(username) wants to connect. Accept to become contacts.",
                    comment: "DashPay › Contacts › sheet before the user accepts a private contact request, while its cost is not known yet. %@ = the other user's username.")
            }
            return String(localized: "\(username) wants to connect. Accept to pay each other directly by username.",
                comment: "DashPay › Add contact › user preview sheet: explanation when this user has sent a contact request. %@ = the other user's username.")
        case .established:
            if contact?.payability == .privateOnly {
                return String(localized: "You're already connected. This contact can only be paid privately. This version of the app can't do that yet.",
                    comment: "DashPay › Add contact › user preview sheet: explanation when the user is already a contact, added with a private contact request. Privately = from the private Shielded balance.")
            }
            return String(localized: "You're already connected — you can pay each other directly by username.",
                comment: "DashPay › Add contact › user preview sheet: explanation when the user is already a contact.")
        case .isSelf:
            return String(localized: "This is your own identity.",
                comment: "DashPay › Add contact › user preview sheet: explanation when the found user is the user themselves. Identity = the user's account on the Dash network.")
        case .missingDashPayKeys:
            return String(localized: "This user hasn't set up the keys needed to receive contact requests yet.",
                comment: "DashPay › Add contact: explanation, and an error after a tap, for a user whose account cannot receive contact requests yet.")
        }
    }

    private var addRationale: String {
        String(localized: "Add \(username) as a contact to pay them directly by username and keep a shared history of your payments.",
            comment: "DashPay › Add contact › user preview sheet: explanation. %@ = the other user's username.")
    }

    /// Whether the sheet asks for more than a request that is simply sent.
    private var asksForMore: Bool { fee != nil || refusal != nil }

    /// The cost of what the button does, and what pays for it.
    private var fee: (text: String, source: String)? {
        guard isOpen(shownCollision), case .ready(let ready) = preview else { return nil }
        switch ready.step {
        case .keyExchange:
            return ready.costText.map {
                ($0, String(localized: "Paid from your Shielded balance.",
                    comment: "DashPay › Add contact › user preview sheet: note under the network fee of a private contact request. Shielded = the wallet's private balance."))
            }
        case .enableDashPay, .addKeyExchangeKeys:
            return (SwiftDashSDKContactsService.identityKeysFeeText,
                    String(localized: "Paid from your identity's credit balance.", comment: "DashPay: fee source note of the Enable DashPay confirmation"))
        case .classical, .notAvailable:
            return nil
        }
    }

    private func feeRow(_ text: String, source: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(String(localized: "Network fee", comment: "DashPay: fee line of the Enable DashPay confirmation"))
                .font(.caption)
                .foregroundColor(.dash.secondaryText)
            Text(text)
                .scaledSystemFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                .foregroundColor(.dash.primaryText)
                .fixedSize(horizontal: false, vertical: true)
            Text(source)
                .scaledSystemFont(size: 12, relativeTo: .caption)
                .foregroundColor(.dash.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.dash.secondaryBackground))
        .accessibilityElement(children: .combine)
    }

    /// Why nothing can be sent now, although the person can be asked.
    private var refusal: String? {
        guard isOpen(shownCollision) else { return nil }
        switch preview {
        case .loading: return nil
        case .failed(let text): return text
        case .ready(let ready): return ready.refusal
        }
    }

    @ViewBuilder
    private var cta: some View {
        switch shownCollision {
        case .none, .theyAskedUs:
            requestButton
        case .alreadyRequested:
            statusLabel(String(localized: "Contact Request Pending",
                comment: "DashPay › Contacts, Add contact: status; the user sent a contact request that is not accepted yet."), systemImage: "hourglass", color: .dashGolden)
        case .unsettled(let hold):
            statusLabel(hold.caption, systemImage: "hourglass", color: .dashGolden)
        case .established:
            statusLabel(String(localized: "Already a contact",
                comment: "DashPay › Add contact: status of a found user who is already the user's contact."), systemImage: "checkmark.circle.fill", color: .dashGreen)
        case .isSelf:
            EmptyView()
        case .missingDashPayKeys:
            statusLabel(String(localized: "Can't receive contact requests",
                comment: "DashPay › Add contact: status of a found user whose account cannot receive contact requests yet."), systemImage: "lock.slash", color: .dash.tertiaryText)
        }
    }

    @ViewBuilder
    private var requestButton: some View {
        switch preview {
        case .loading:
            SwiftUI.ProgressView()
                .frame(maxWidth: .infinity)
                .frame(height: 48)
        case .failed:
            checkAgainButton
        case .ready(let ready) where ready.refusal != nil:
            checkAgainButton
        case .ready(let ready):
            switch ready.step {
            case .enableDashPay:
                primaryButton(String(localized: "Enable DashPay", comment: "DashPay: add the identity keys other users need to send contact requests"), color: .dash.blue) {
                    onAction(.enableDashPay)
                }
            case .addKeyExchangeKeys:
                primaryButton(String(localized: "Add Keys",
                    comment: "DashPay › Add contact › user preview sheet: button, a verb: add the keys the user's identity (account) needs for private contact requests."), color: .dash.blue) {
                    onAction(.addKeyExchangeKeys)
                }
            case .classical, .keyExchange, .notAvailable:
                if collision == .theyAskedUs {
                    primaryButton(String(localized: "Accept", comment: "DashPay › Contacts: button, a verb: accept the other user's contact request."), color: .dashGreen) {
                        onAction(.accept(ready.step))
                    }
                } else {
                    primaryButton(String(localized: "Send Contact Request",
                        comment: "DashPay › Add contact: button, and VoiceOver label of the add icon in a result: send a contact request to this user."), color: .dash.blue) {
                        onAction(.send(ready.step))
                    }
                }
            }
        }
    }

    private var checkAgainButton: some View {
        primaryButton(String(localized: "Check Again",
            comment: "DashPay › Add contact › user preview sheet: button, a verb: ask again whether a contact request can be sent, after the message above said it cannot."), color: .dash.blue) {
            onReload()
        }
    }

    private func primaryButton(_ title: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .scaledSystemFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                .foregroundColor(Color.dash.whiteText)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 48)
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
        .frame(minHeight: 48)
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
