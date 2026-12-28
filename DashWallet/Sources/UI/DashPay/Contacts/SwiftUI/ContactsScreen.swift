//
//  ContactsScreen.swift
//  DashWallet
//
//  SwiftUI contacts home (migration Row #18 phase 2) — replaces the
//  DashSync-era `DWContactsViewController` + FRC data-source stack.
//  Visual design mirrors the Android dash-wallet contacts screen
//  (contacts_list_layout.xml / dashpay_contact_row.xml): #f7f7f7
//  screen background, white 8pt-radius card rows (70pt) with 3pt
//  gaps, rounded white search field, "Contact Requests (n)" /
//  "My Contacts" section headers, light-blue Accept pill + round
//  ignore on incoming rows, golden "Contact Request Pending" on
//  outgoing rows.
//

import Combine
import SwiftDashSDK
import SwiftUI
import DashUIKit

// MARK: - ContactsViewModel

@MainActor
final class ContactsViewModel: ObservableObject {
    @Published var contacts: [ContactItem] = []
    @Published var incomingRequests: [ContactItem] = []
    @Published var outgoingRequests: [ContactItem] = []
    /// Requests that are on their way, or may be, and have no stored row yet.
    @Published var unsettledRequests: [ContactItem] = []

    /// Contact ids with an in-flight ignore so their buttons disable
    /// instead of double-submitting. `ContactRequestFlow` accepts.
    @Published var processingIds: Set<Data> = []
    @Published var errorMessage: String? = nil

    /// True while the main identity's persisted key set lacks the DIP-15
    /// ENCRYPTION/DECRYPTION pair. Without it only private requests, which
    /// come through key exchanges, reach this identity.
    @Published var needsDashPayEnable = false
    @Published var isEnablingDashPay = false

    /// Whether the tab is the "Enable DashPay" intro instead of the contacts.
    /// Never over a private request or contact, which need no such keys.
    var showsDashPayIntro: Bool {
        needsDashPayEnable && isEmpty
    }

    /// Whether the list of contacts offers "Enable DashPay" itself.
    var listOffersDashPayEnable: Bool {
        needsDashPayEnable && !isEmpty
    }

    /// Own-identity snapshot for the banner (display name, @username,
    /// avatar, and the id that seeds the initials placeholder), refreshed
    /// with the rest of the tab from `DWCurrentUserIdentityInfo`.
    @Published var ownDisplayName: String?
    @Published var ownUsername: String?
    @Published var ownAvatarURL: String?
    @Published var ownIdentitySeed = Data()

    /// Banner headline: display name → username → honest placeholder.
    var ownDisplayTitle: String {
        if let displayName = ownDisplayName, !displayName.isEmpty {
            return displayName
        }
        return ownUsername
            ?? String(localized: "My identity", comment: "DashPay: banner fallback when the identity has no name yet")
    }

    /// Network (DPNS) matches for the tab's search text — the discovery
    /// teaser under the local sections. Excludes the user's own identity
    /// and everyone already in the local snapshots (they're in the
    /// filtered sections above).
    @Published var networkSearchResults: [DpnsSearchResult] = []
    @Published var isSearchingNetwork = false
    private var networkSearchTask: Task<Void, Never>?

    /// Debounced DPNS prefix search driving `networkSearchResults`.
    /// Mirrors AddContactScreen's 2-character minimum and debounce.
    func updateNetworkSearch(query: String) {
        networkSearchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else {
            networkSearchResults = []
            isSearchingNetwork = false
            return
        }
        // Clear immediately so a previous query's matches can't sit under
        // the new text through the debounce + request.
        networkSearchResults = []
        isSearchingNetwork = true
        networkSearchTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let self, !Task.isCancelled else { return }
            let results = (try? await service.searchUsernames(prefix: trimmed, limit: 12)) ?? []
            guard !Task.isCancelled else { return }
            let known = Set((contacts + incomingRequests + outgoingRequests + unsettledRequests).map(\.contactIdentityId))
            let ownId = DWCurrentUserIdentityInfo.shared.identityId
            networkSearchResults = results.filter {
                !known.contains($0.identityId) && $0.identityId != ownId
            }
            isSearchingNetwork = false
        }
    }

    private let service = SwiftDashSDKContactsService.shared
    private var cancellables = Set<AnyCancellable>()

    /// `ownIdentityId` is injected so tests run without an identity.
    init(ownIdentityId: @escaping @MainActor () -> Data? = { DWCurrentUserIdentityInfo.shared.identityId }) {
        // Republish the service snapshots. Direct assign is safe:
        // both objects are main-actor and the service publishes on main.
        service.$contacts.assign(to: &$contacts)
        service.$incomingRequests.assign(to: &$incomingRequests)
        service.$outgoingRequests.assign(to: &$outgoingRequests)
        service.$unsettledRequests.assign(to: &$unsettledRequests)
        // Another screen can add the pair (Send to a username does) while this
        // tab stays on screen under its sheet.
        service.$platformConfirmedDashPayIdentities
            .sink { [weak self] confirmed in
                guard let self, needsDashPayEnable,
                      let ownId = ownIdentityId(), confirmed.contains(ownId) else { return }
                needsDashPayEnable = false
            }
            .store(in: &cancellables)
    }

    var isEmpty: Bool {
        contacts.isEmpty && incomingRequests.isEmpty && outgoingRequests.isEmpty && unsettledRequests.isEmpty
    }

    func refresh() {
        service.refresh()
        needsDashPayEnable = service.lacksDashPayKeysLocally()
        reconcileDashPayEnableWithPlatform()
        let info = DWCurrentUserIdentityInfo.shared
        ownDisplayName = info.displayName
        ownUsername = info.username?.withoutDashSuffix
        ownAvatarURL = info.avatarURL
        ownIdentitySeed = info.identityId ?? Data()
    }

    /// Guards `reconcileDashPayEnableWithPlatform` against overlapping
    /// checks when `refresh()` fires in bursts.
    private var platformKeyCheckInFlight = false

    /// The local key rows lag an "Enable DashPay" done on another device.
    /// When they claim the DIP-15 pair is missing, confirm against
    /// Platform's authoritative key set and correct the intro — most
    /// importantly clearing it for an identity that is already enabled.
    ///
    /// The result is bound to the identity captured BEFORE the await: a
    /// wallet switch mid-flight discards the stale answer and re-checks
    /// for the newly active identity instead.
    private func reconcileDashPayEnableWithPlatform() {
        guard needsDashPayEnable, !platformKeyCheckInFlight,
              let ownerId = DWCurrentUserIdentityInfo.shared.identityId else { return }
        platformKeyCheckInFlight = true
        Task {
            let lacksKeys = await service.lacksDashPayKeysOnPlatform(identityId: ownerId)
            platformKeyCheckInFlight = false
            guard DWCurrentUserIdentityInfo.shared.identityId == ownerId else {
                reconcileDashPayEnableWithPlatform()
                return
            }
            guard lacksKeys == false else { return }
            needsDashPayEnable = false
        }
    }

    /// The IdentityUpdate fee's limit for the confirm sheet, with its
    /// equivalent in the user's local currency: "Up to 0.002 DASH (≈ THB 2.10)".
    var enableDashPayFeeText: String {
        SwiftDashSDKContactsService.identityKeysFeeText
    }

    /// True right after a successful enable — drives the one-off success
    /// sheet with the "Send your first contact request" CTA.
    @Published var showEnableSuccess = false

    /// PIN-gated IdentityUpdate adding the missing contact-request keys.
    /// On success the intro clears (Platform accepted the broadcast, or
    /// already had the keys) and the success sheet presents.
    func enableDashPay() {
        guard !isEnablingDashPay else { return }
        isEnablingDashPay = true
        Task {
            defer { isEnablingDashPay = false }
            do {
                _ = try await service.enableDashPay()
                needsDashPayEnable = false
                showEnableSuccess = true
            } catch SwiftDashSDKContactsService.ServiceError.authCancelled {
                // User backed out of the PIN prompt — not an error state.
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func syncNow() async {
        await service.syncNow()
    }

    /// Reads requests that come through key exchanges while the screen is shown.
    func keepRequestsCurrent() async {
        await service.keepRequestsCurrent()
    }

    func ignore(_ item: ContactItem) {
        runAction(on: item) { service in
            try await service.ignoreSender(item.contactIdentityId)
        }
    }

    /// Lazy reverse-DPNS naming for rows that synced in with only an
    /// identity id (incoming requests from strangers).
    func resolveUsernameIfNeeded(_ item: ContactItem) {
        guard item.username == nil else { return }
        Task { _ = await service.resolveUsername(for: item.contactIdentityId) }
    }

    private func runAction(
        on item: ContactItem,
        _ operation: @escaping (SwiftDashSDKContactsService) async throws -> Void
    ) {
        guard !processingIds.contains(item.contactIdentityId) else { return }
        processingIds.insert(item.contactIdentityId)
        Task {
            defer { processingIds.remove(item.contactIdentityId) }
            do {
                try await operation(service)
            } catch SwiftDashSDKContactsService.ServiceError.authCancelled {
                // User backed out of the PIN prompt — not an error state.
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

// MARK: - ContactsScreen

/// SwiftUI otherwise reuses a contact row by `ContactItem.id` when the same
/// identity moves between incoming / established / outgoing sections. That
/// can preserve the old row type and its action closures (for example an
/// Accept button rendered inside the Pending section).
private struct ContactListEntry: Identifiable {
    enum Section: Hashable {
        case incoming
        case established
        case outgoing
        case hidden
    }

    struct ID: Hashable {
        let section: Section
        let contactIdentityId: Data
    }

    let item: ContactItem
    let id: ID

    init(item: ContactItem, section: Section) {
        self.item = item
        id = ID(
            section: section,
            contactIdentityId: item.contactIdentityId)
    }
}

struct ContactsScreen: View {
    @StateObject private var viewModel = ContactsViewModel()
    @StateObject private var requestFlow = ContactRequestFlow()
    @State private var filterText = ""
    @State private var showingAddContact = false
    @State private var showingEnableDashPay = false
    /// Set by the confirm sheet's "Enable"; consumed on its dismissal to
    /// start the action.
    @State private var pendingEnableDashPay = false
    /// Set by the success sheet's CTA; consumed on its dismissal to open
    /// the add-contact sheet.
    @State private var pendingFirstContactRequest = false
    @State private var selectedContact: ContactItem? = nil
    /// Banner identity row → read-only profile sheet.
    @State private var showingOwnProfile = false
    /// Prefill for AddContactScreen when opened from a network search
    /// row / "Show more" (empty for the plain add button).
    @State private var addContactInitialQuery = ""

    var body: some View {
        NavigationStack {
            ZStack {
                Color.dash.primaryBackground.ignoresSafeArea()
                content
            }
            // The enabled state draws its own Dash-blue identity banner
            // (title, add-contact, and profile entry live inside it); the
            // pre-enable intro draws the design-system bar itself.
            .toolbar(.hidden, for: .navigationBar)
            .sheet(isPresented: $showingAddContact) {
                AddContactScreen(initialQuery: addContactInitialQuery)
            }
            .sheet(isPresented: $showingOwnProfile) {
                // Read-only profile view. Editing stays on the Home
                // avatar's flow (it owns the RootEditProfileViewController
                // delegate wiring); TODO(dashpay-banner-edit): present the
                // editor from here once that wiring has a shared owner.
                SDKIdentityProfileSheet()
            }
            // Here and not on the intro, which a request that arrives while
            // the sheet is open replaces with the list.
            .sheet(
                isPresented: $showingEnableDashPay,
                onDismiss: {
                    // The action begins with the PIN prompt, which cannot
                    // be presented while this sheet is still leaving.
                    if pendingEnableDashPay {
                        pendingEnableDashPay = false
                        viewModel.enableDashPay()
                    }
                }
            ) {
                DashUIKit.BottomSheet(showBackButton: .constant(false)) {
                    EnableDashPayConfirmSheet(
                        viewModel: viewModel,
                        onEnable: {
                            pendingEnableDashPay = true
                            showingEnableDashPay = false
                        })
                }
                // .medium can clip at large Dynamic Type sizes; the sheet
                // content scrolls and .large stays reachable.
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.hidden)
            }
            .sheet(
                isPresented: $viewModel.showEnableSuccess,
                onDismiss: {
                    // Chain into the add-contact sheet only after this one
                    // is fully gone — presenting both at once drops the
                    // second.
                    if pendingFirstContactRequest {
                        pendingFirstContactRequest = false
                        showingAddContact = true
                    }
                }
            ) {
                DashUIKit.BottomSheet(showBackButton: .constant(false)) {
                    EnableDashPaySuccessSheet(onSendFirstRequest: {
                        pendingFirstContactRequest = true
                        viewModel.showEnableSuccess = false
                    })
                }
                // .medium can clip at large Dynamic Type sizes; the sheet
                // content scrolls and .large stays reachable.
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.hidden)
            }
            .sheet(item: $selectedContact) { contact in
                ContactProfileSheet(contact: contact)
            }
            .alert(
                String(localized: "Error", comment: "Title of an error alert. Noun."),
                isPresented: Binding(
                    get: { viewModel.errorMessage != nil },
                    set: { if !$0 { viewModel.errorMessage = nil } })
            ) {
                Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), role: .cancel) {}
            } message: {
                Text(viewModel.errorMessage ?? "")
            }
            .contactRequestFlow(requestFlow, isCovered: isCovered)
            .onAppear { viewModel.refresh() }
            .task { await viewModel.keepRequestsCurrent() }
        }
    }

    private var isCovered: Bool {
        showingAddContact || showingOwnProfile || showingEnableDashPay || viewModel.showEnableSuccess
            || selectedContact != nil
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.showsDashPayIntro {
            // Until the identity has its contact-key pair, or a private
            // request or contact, the tab is the DashPay pitch: what it is,
            // why enable it, and the one CTA.
            VStack(spacing: 0) {
                DashUIKit.NavigationBar(central: {
                    Text(String(localized: "DashPay", comment: "DashPay tab: title in the navigation bar before DashPay is set up. Product name."))
                        .dashFont(.subheadMedium)
                        .foregroundColor(.dash.primaryText)
                })
                DashPayIntroView(
                    viewModel: viewModel,
                    showingEnableDashPay: $showingEnableDashPay)
            }
        } else {
            VStack(spacing: 0) {
                dashPayBanner
                if viewModel.isEmpty {
                    emptyState
                } else {
                    list
                }
            }
        }
    }

    /// Dash-blue identity banner (design option C): the tab opens with
    /// WHO you are on DashPay — ringed avatar, display name, @username —
    /// before who you know. The whole identity row opens the profile
    /// sheet; add-contact lives on the title line. The gradient runs
    /// under the status bar, and the search field below overlaps the
    /// seam via the banner's negative bottom padding.
    private var dashPayBanner: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(String(localized: "Contacts",
                    comment: "Main tab bar label and the Contacts screen title: the user's DashPay contacts, a noun. Keep it short: a tab bar label."))
                    .font(.system(size: 28, weight: .bold))
                    .foregroundColor(.white)
                Spacer()
                Button {
                    openAddContact(query: "")
                } label: {
                    Image(systemName: "person.badge.plus")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.white.opacity(0.18)))
                }
                .accessibilityLabel(String(localized: "Add a New Contact",
                    comment: "DashPay › Add contact and Contacts: title of the empty state that invites the user to search for people to add."))
            }
            .padding(.bottom, 8)

            Button {
                showingOwnProfile = true
            } label: {
                HStack(spacing: 12) {
                    ContactAvatarView(
                        title: viewModel.ownDisplayTitle,
                        avatarURL: viewModel.ownAvatarURL,
                        identitySeed: viewModel.ownIdentitySeed,
                        size: 52)
                        .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 2.5))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(viewModel.ownDisplayTitle)
                            .font(.system(size: 17, weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        if let username = viewModel.ownUsername {
                            Text("@\(username) · " + String(localized: "View profile", comment: "DashPay: banner identity row subtitle"))
                                .font(.system(size: 12.5))
                                .foregroundColor(.white.opacity(0.82))
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white.opacity(0.7))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, 40)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0 / 255, green: 155 / 255, blue: 241 / 255),
                    Color(red: 0 / 255, green: 116 / 255, blue: 207 / 255),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing)
                .ignoresSafeArea(edges: .top))
        // Pull the content below up over the banner's seam so the search
        // field (or empty state) overlaps it, mockup-style — later
        // siblings draw on top of the banner's bottom edge.
        .padding(.bottom, -28)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ContactsSearchField(
                    placeholder: String(localized: "Search Contacts", comment: "DashPay › Contacts: placeholder of the search field above the contact list."),
                    text: $filterText)
                    .padding(.horizontal, 15)
                    .padding(.top, 12)

                if viewModel.listOffersDashPayEnable && trimmedFilter.isEmpty {
                    enableDashPayRow
                        .padding(.top, 12)
                }

                if !filteredIncoming.isEmpty {
                    sectionHeader(
                        String(format: String(localized: "Contact Requests (%d)",
                            comment: "DashPay › Contacts: header of the section with contact requests the user received. %d = the number of requests."), filteredIncoming.count),
                        size: 15)
                    ForEach(entries(filteredIncoming, section: .incoming)) { entry in
                        let item = entry.item
                        cardRow {
                            IncomingRequestRow(
                                item: item,
                                isProcessing: viewModel.processingIds.contains(item.contactIdentityId)
                                    || requestFlow.busyIds.contains(item.contactIdentityId),
                                onAccept: { requestFlow.accept(ContactCandidate(item)) },
                                onIgnore: { viewModel.ignore(item) })
                        }
                        .onTapGesture { selectedContact = item }
                        .onAppear { viewModel.resolveUsernameIfNeeded(item) }
                    }
                }

                if !filteredContacts.isEmpty {
                    sectionHeader(String(localized: "My Contacts", comment: "DashPay › Contacts: header of the section with the user's accepted contacts."), size: 17)
                    ForEach(entries(filteredContacts, section: .established)) { entry in
                        let item = entry.item
                        cardRow {
                            ContactRow(item: item)
                        }
                        .onTapGesture { selectedContact = item }
                    }
                }

                if !filteredOutgoing.isEmpty {
                    sectionHeader(String(localized: "Pending Requests",
                        comment: "DashPay › Contacts: header of the section with contact requests the user sent that the other person has not accepted yet."), size: 15)
                    ForEach(entries(filteredOutgoing, section: .outgoing)) { entry in
                        let item = entry.item
                        cardRow {
                            ContactRow(item: item, showPendingBadge: item.hold == nil)
                        }
                        .onTapGesture { selectedContact = item }
                        .onAppear { viewModel.resolveUsernameIfNeeded(item) }
                    }
                }

                if !filteredHidden.isEmpty {
                    sectionHeader(String(localized: "Hidden",
                        comment: "DashPay › Contacts: header of the section with contacts the user has hidden from the list. Adjective, plural."), size: 15)
                    ForEach(entries(filteredHidden, section: .hidden)) { entry in
                        let item = entry.item
                        cardRow {
                            ContactRow(item: item)
                        }
                        .opacity(0.55)
                        .onTapGesture { selectedContact = item }
                    }
                }

                networkResultsSection

                Spacer(minLength: 24)
            }
        }
        .refreshable { await viewModel.syncNow() }
        .onChange(of: filterText) { _, newValue in
            viewModel.updateNetworkSearch(query: newValue)
        }
    }

    /// The way to "Enable DashPay" for someone whose private request or
    /// contact took the place of the intro.
    private var enableDashPayRow: some View {
        Button {
            showingEnableDashPay = true
        } label: {
            cardRow {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(String(localized: "Enable DashPay", comment: "DashPay: add the identity keys other users need to send contact requests"))
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.dash.blue)
                        Text(String(localized: "People with an older app can only send you contact requests after you enable DashPay.",
                            comment: "DashPay › Contacts: text under the button 'Enable DashPay' above the list of contacts. Older app = an older version of a Dash wallet app."))
                            .font(.system(size: 13))
                            .foregroundColor(.dash.secondaryText)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.dash.tertiaryText)
                        .accessibilityHidden(true)
                }
                .padding(14)
            }
        }
        .buttonStyle(.plain)
        .disabled(viewModel.isEnablingDashPay)
    }

    /// Discovery teaser under the local sections while the user types:
    /// up to three DPNS matches from the network (people NOT yet in the
    /// lists above), with the full add-contact search one tap away. Rows
    /// and "Show more" both open AddContactScreen prefilled — the send /
    /// accept / eligibility machinery lives there, unduplicated.
    @ViewBuilder
    private var networkResultsSection: some View {
        if trimmedFilter.count >= 2 {
            sectionHeader(String(localized: "On the Dash network", comment: "DashPay Contacts: search results from DPNS, not the local contact list"), size: 15)
            if viewModel.isSearchingNetwork && viewModel.networkSearchResults.isEmpty {
                SwiftUI.ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            } else if viewModel.networkSearchResults.isEmpty {
                Text(String(localized: "No usernames found",
                    comment: "DashPay › Add contact, Contacts and Username marketplace: message when a username search returns no results."))
                    .font(.system(size: 13))
                    .foregroundColor(.dash.secondaryText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            } else {
                ForEach(viewModel.networkSearchResults.prefix(3)) { result in
                    cardRow {
                        HStack(spacing: 10) {
                            ContactAvatarView(
                                title: result.fullName.withoutDashSuffix,
                                avatarURL: nil,
                                identitySeed: result.identityId)
                                .padding(.leading, 17)
                            Text(result.fullName.withoutDashSuffix)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(.dash.primaryText)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "person.badge.plus")
                                .foregroundColor(.dash.blue)
                                .padding(.trailing, 14)
                        }
                        .frame(height: 58)
                    }
                    .onTapGesture { openAddContact(query: result.fullName.withoutDashSuffix) }
                }
                if viewModel.networkSearchResults.count > 3 {
                    Button {
                        openAddContact(query: trimmedFilter)
                    } label: {
                        Text(String(localized: "Show more results", comment: "DashPay Contacts: expands the network search into the full add-contact flow"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.dash.blue)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                }
            }
        }
    }

    private func openAddContact(query: String) {
        addContactInitialQuery = query
        showingAddContact = true
    }

    private func sectionHeader(_ text: String, size: CGFloat) -> some View {
        HStack {
            Text(text)
                .font(.system(size: size, weight: .semibold))
                .foregroundColor(.dash.primaryText)
            Spacer()
        }
        .padding(.horizontal, 15)
        .padding(.top, 18)
        .padding(.bottom, 6)
    }

    private func cardRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.dash.secondaryBackground))
            .padding(.horizontal, 15)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
    }

    /// Android contacts_empty_state_layout: centered add-contact icon,
    /// "Add a New Contact" headline, "Find a User" body, blue CTA.
    private var emptyState: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.system(size: 72, weight: .light))
                .foregroundColor(.dash.blue)
                .padding(.bottom, 12)
            Text(String(localized: "Add a New Contact", comment: "DashPay › Add contact and Contacts: title of the empty state that invites the user to search for people to add."))
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(.dash.primaryText)
            Text(String(localized: "Find a user and add them to your contacts.",
                comment: "DashPay › Contacts: text of the empty state under 'Add a New Contact', shown when the user has no contacts yet."))
                .font(.system(size: 16))
                .foregroundColor(.dash.secondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button {
                showingAddContact = true
            } label: {
                Label(
                    String(localized: "Search for a User", comment: "DashPay › Contacts: button that opens the search for a DashPay user to add as a contact."),
                    systemImage: "magnifyingglass")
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
            .padding(.top, 18)
            Spacer()
            Spacer()
        }
    }

    // MARK: Filtering (local, over the already-materialized snapshots)

    private var trimmedFilter: String { filterText.trimmingCharacters(in: .whitespaces) }

    private func matches(_ item: ContactItem) -> Bool {
        item.matches(searchQuery: filterText)
    }

    private var filteredContacts: [ContactItem] { viewModel.contacts.filter { !$0.isHidden && matches($0) } }
    private var filteredHidden: [ContactItem] { viewModel.contacts.filter { $0.isHidden && matches($0) } }
    private var filteredIncoming: [ContactItem] { viewModel.incomingRequests.filter(matches) }
    private var filteredOutgoing: [ContactItem] {
        (viewModel.unsettledRequests + viewModel.outgoingRequests).filter(matches)
    }

    private func entries(
        _ items: [ContactItem],
        section: ContactListEntry.Section
    ) -> [ContactListEntry] {
        items.map { ContactListEntry(item: $0, section: section) }
    }
}

// MARK: - DashPayIntroView

/// The Contacts tab's pre-enable takeover: pitches DashPay, links the
/// FAQ, and carries the single Enable CTA. Shown while the main identity
/// lacks the DIP-15 contact-key pair and has no private request or contact.
private struct DashPayIntroView: View {
    @ObservedObject var viewModel: ContactsViewModel
    @Binding var showingEnableDashPay: Bool
    @State private var showingFAQ = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    Image(systemName: "person.2.wave.2.fill")
                        .font(.system(size: 40))
                        .foregroundColor(.dash.blue)
                        .frame(width: 96, height: 96)
                        .background(Circle().fill(Color.dash.blue.opacity(0.08)))
                        .padding(.top, 12)

                    Text(String(localized: "Pay people, not addresses", comment: "DashPay › Contacts › DashPay intro: headline of the screen that introduces DashPay."))
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(.dash.primaryText)
                        .multilineTextAlignment(.center)
                        .padding(.top, 16)

                    Text(String(
                        localized: "DashPay replaces long cryptic addresses with usernames. Add friends as contacts, send money to a name, and keep every payment organized by person.",
                        comment: "DashPay › Contacts › DashPay intro: text under the headline 'Pay people, not addresses'."))
                        .font(.system(size: 15))
                        .foregroundColor(.dash.secondaryText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 28)
                        .padding(.top, 8)

                    VStack(spacing: 14) {
                        featureRow(
                            icon: "at",
                            title: String(localized: "Usernames, not addresses", comment: "DashPay › Contacts › DashPay intro: title of a feature in the list."),
                            body: String(localized: "Send to a username you can actually remember and verify.",
                                comment: "DashPay › Contacts › DashPay intro: text under the feature title 'Usernames, not addresses'."))
                        featureRow(
                            icon: "lock.shield.fill",
                            title: String(localized: "Private payments", comment: "DashPay › Contacts › DashPay intro: title of a feature in the list."),
                            body: String(localized: "Private payment addresses are exchanged between you and your contacts. Only you and your contact know the recipient and sender of payments between yourselves.",
                                comment: "DashPay › Contacts › DashPay intro: text under the feature title 'Private payments'."))
                        featureRow(
                            icon: "clock.arrow.circlepath",
                            title: String(localized: "Your history, organized",
                                comment: "DashPay › Contacts › DashPay intro: title of a feature in the list; the payment history grouped by contact."),
                            body: String(localized: "Payments with each contact are grouped in one place, with names and profiles instead of raw transactions.",
                                comment: "DashPay › Contacts › DashPay intro: text under the feature title 'Your history, organized'."))
                        featureRow(
                            icon: "sparkles",
                            title: String(localized: "Coming soon",
                                comment: "DashPay › Contacts › DashPay intro: title of the list item about features that are not available yet."),
                            body: String(localized: "Shielded DashPay, and paying people who aren't contacts yet.",
                                comment: "DashPay › Contacts › DashPay intro: text under 'Coming soon'. Shielded = the app's private balance; Shielded DashPay is a feature name."))
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 20)

                    Button {
                        showingFAQ = true
                    } label: {
                        Text(String(localized: "Learn More", comment: "DashPay intro: opens the FAQ"))
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.dash.blue)
                    }
                    .padding(.top, 16)
                    .padding(.bottom, 12)
                }
            }

            Button {
                showingEnableDashPay = true
            } label: {
                Text(String(localized: "Enable DashPay", comment: "DashPay: add the identity keys other users need to send contact requests"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Color.dash.whiteText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(Color.dash.blue)
                    .cornerRadius(12)
            }
            .disabled(viewModel.isEnablingDashPay)
            .padding(.horizontal, 20)
            .padding(.bottom, 12)
        }
        .sheet(isPresented: $showingFAQ) {
            DashPayFAQSheet()
                .presentationDragIndicator(.hidden)
        }
    }

    private func featureRow(icon: String, title: String, body: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(.dash.blue)
                .frame(width: 36, height: 36)
                .background(Circle().fill(Color.dash.blue.opacity(0.08)))
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                Text(body)
                    .font(.system(size: 13))
                    .foregroundColor(.dash.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.dash.secondaryBackground))
    }
}

// MARK: - DashPayFAQSheet

/// "Learn More" FAQ for the DashPay intro: what DashPay is, why enabling
/// is needed, privacy, cost, and what's coming next.
private struct DashPayFAQSheet: View {
    private struct Item: Identifiable {
        let question: String
        let answer: String

        /// Identity must be stable across body re-evaluations (a fresh
        /// `UUID()` per rebuild makes ForEach discard the rows and their
        /// DisclosureGroups collapse mid-read); the question text is
        /// unique and constant.
        var id: String { question }
    }

    private var items: [Item] {
        [
            Item(
                question: String(localized: "What is DashPay?", comment: "DashPay › About DashPay: question in the FAQ list."),
                answer: String(
                    localized: "DashPay is Dash's social payments experience, built on Dash Platform. You register a username, add other users as contacts, and pay them by name — no more copying addresses.",
                    comment: "DashPay › About DashPay: answer to 'What is DashPay?'. Dash Platform is a product name.")),
            Item(
                question: String(localized: "Why do I need to enable it?", comment: "DashPay › About DashPay: question in the FAQ list; it = DashPay."),
                answer: String(
                    localized: "Your identity needs an encryption and a decryption key so contact requests can be encrypted between you and other users. Enabling adds whichever of them are missing with a single network transaction. This is a one time event.",
                    comment: "DashPay › About DashPay: answer to 'Why do I need to enable it?'. Identity = the user's account on the Dash network.")),
            Item(
                question: String(localized: "How private is DashPay?", comment: "DashPay › About DashPay: question in the FAQ list."),
                answer: String(
                    localized: "Payments are private: the addresses you exchange with a contact travel inside an encrypted payload only the two of you can read, and are never published — so your payments aren't trivially linkable to your username. They are still regular transparent-chain payments, though: sophisticated chain analysis might leak information. Shielded DashPay (coming soon) will close that gap. Contact requests marked Private hide who you connect with. With any other contact request, anyone can see that two identities are connected. Your username and profile are also public on Dash Platform.",
                    comment: "DashPay › About DashPay: answer to 'How private is DashPay?'. Private = the mark on a contact request that was sent privately. Shielded DashPay is a feature name.")),
            Item(
                question: String(localized: "When is a contact request private?", comment: "DashPay › About DashPay: question in the FAQ list."),
                answer: String(
                    localized: "The app sends a request privately when the network supports it and you or the other person use the newer keys for it. It tells you before you confirm, because a private request is paid from your Shielded balance. Any other request is public: anyone can see that two identities are connected, even though the payment details inside it are encrypted.",
                    comment: "DashPay › About DashPay: answer to 'When is a contact request private?'. Shielded = the private balance. Identity = a user's account on Dash Platform.")),
            Item(
                question: String(localized: "How does this compare to Bitcoin in terms of privacy?", comment: "DashPay › About DashPay: question in the FAQ list."),
                answer: String(
                    localized: "On Bitcoin there is no name layer, so people share and reuse addresses out in the open — once an address is known, everything it ever received is linkable to its owner. With DashPay your username is public, but it never points at a payment address: addresses are exchanged privately per contact and rotate, so paying by name doesn't publish where your money goes. Both are transparent chains, so chain analysis still applies to the coins themselves.",
                    comment: "DashPay › About DashPay: answer to 'How does this compare to Bitcoin in terms of privacy?'.")),
            Item(
                question: String(localized: "How does this compare to Ethereum Accounts in terms of privacy?",
                    comment: "DashPay › About DashPay: question in the FAQ list. Ethereum Accounts is a technical term of Ethereum."),
                answer: String(
                    localized: "An Ethereum account is one reusable address: your entire balance and payment history sit publicly under it, and a name (like an ENS domain) typically points straight at that address for anyone to resolve. DashPay is the opposite shape — the name resolves to an identity, not a payment address, and actual payment addresses stay inside encrypted contact exchanges, fresh for each contact.",
                    comment: "DashPay › About DashPay: answer to the question about Ethereum. ENS = Ethereum Name Service.")),
            Item(
                question: String(localized: "What about Unstoppable Domains and similar name services?",
                    comment: "DashPay › About DashPay: question in the FAQ list. Unstoppable Domains is a product name, do not translate."),
                answer: String(
                    localized: "Name services like Unstoppable Domains map a human-readable name to a fixed public address on-chain. Anyone can resolve the name and see every payment ever made to it. A DashPay username never publicly resolves to a payment address — addresses are revealed only inside the encrypted exchange with each contact, so your name and your money stay unlinked to outside observers.",
                    comment: "DashPay › About DashPay: answer to the question about Unstoppable Domains, a product name.")),
            Item(
                question: String(localized: "What does it cost?", comment: "DashPay › About DashPay: question in the FAQ list; it = enabling DashPay."),
                answer: String(
                    localized: "Enabling DashPay costs a small one-time network fee, paid from your identity's credit balance. The exact estimate is shown before you confirm. Sending contact requests and payments costs the usual network fees.",
                    comment: "DashPay › About DashPay: answer to 'What does it cost?'. Credits pay Dash Platform fees.")),
            Item(
                question: String(localized: "What's coming next?", comment: "DashPay › About DashPay: question in the FAQ list."),
                answer: String(
                    localized: "Shielded DashPay — contact payments from your private Shielded balance — and paying users who aren't in your contacts yet are both coming soon.",
                    comment: "DashPay › About DashPay: answer to 'What's coming next?'. Shielded = the private balance.")),
        ]
    }

    var body: some View {
        DashUIKit.BottomSheet(
            title: String(localized: "About DashPay", comment: "DashPay › Contacts › DashPay intro › Learn More: title of the sheet with questions and answers about DashPay."),
            showBackButton: .constant(false)
        ) {
            ScrollView {
                VStack(spacing: 10) {
                    ForEach(items) { item in
                        DisclosureGroup {
                            Text(item.answer)
                                .font(.system(size: 14))
                                .foregroundColor(.dash.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 6)
                        } label: {
                            Text(item.question)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.dash.primaryText)
                                .multilineTextAlignment(.leading)
                        }
                        .padding(14)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.dash.secondaryBackground))
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 24)
            }
            .background(Color.dash.primaryBackground)
        }
    }
}

// MARK: - EnableDashPaySuccessSheet

/// Shown once, right after the enable IdentityUpdate succeeds: confirms
/// the identity can now exchange contact requests and offers the first
/// action. The CTA dismisses this sheet and chains into AddContactScreen
/// via the presenter's onDismiss.
private struct EnableDashPaySuccessSheet: View {
    let onSendFirstRequest: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // Scrollable so every action stays reachable at large Dynamic
        // Type sizes.
        ScrollView {
            successContent
        }
        .background(Color.dash.primaryBackground)
    }

    private var successContent: some View {
        VStack(spacing: 0) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 40))
                .foregroundColor(.dash.green)
                .frame(width: 88, height: 88)
                .background(Circle().fill(Color.dash.green.opacity(0.1)))
                .padding(.top, 28)

            Text(String(localized: "DashPay enabled", comment: "DashPay: title of the enable success sheet"))
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(.dash.primaryText)
                .padding(.top, 16)

            Text(String(
                localized: "You're all set. Other users can now send you contact requests — and you can send yours.",
                comment: "DashPay: body of the enable success sheet"))
                .font(.system(size: 14))
                .foregroundColor(.dash.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 28)
                .padding(.top, 8)

            Button(action: onSendFirstRequest) {
                Text(String(localized: "Send your first contact request", comment: "DashPay: CTA of the enable success sheet"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Color.dash.whiteText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(Color.dash.blue)
                    .cornerRadius(12)
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)

            Button {
                dismiss()
            } label: {
                Text(String(localized: "Not now", comment: "DashPay: dismiss button of the enable success sheet"))
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(.dash.blue)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
        }
    }
}

// MARK: - EnableDashPayConfirmSheet

/// Fee-confirm sheet for the "Enable DashPay" banner: explains that
/// confirming adds the contact-request key pair to the identity via one
/// IdentityUpdate, shows the limit of its fee in DASH and local
/// currency, and hands off to the PIN gate on confirm: the
/// presenter starts it once this sheet is gone. The transition is paid
/// from the identity's credit balance.
private struct EnableDashPayConfirmSheet: View {
    @ObservedObject var viewModel: ContactsViewModel
    let onEnable: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        // Scrollable so every action stays reachable at large Dynamic
        // Type sizes.
        ScrollView {
            confirmContent
        }
        .background(Color.dash.primaryBackground)
    }

    private var confirmContent: some View {
        VStack(spacing: 0) {
            Image(systemName: "person.2.badge.key.fill")
                .font(.system(size: 34))
                .foregroundColor(.dash.blue)
                .frame(width: 72, height: 72)
                .background(Circle().fill(Color.dash.blue.opacity(0.08)))
                .padding(.top, 28)

            Text(String(localized: "Enable DashPay", comment: "DashPay: add the identity keys other users need to send contact requests"))
                .font(.system(size: 20, weight: .bold))
                .foregroundColor(.dash.primaryText)
                .padding(.top, 16)

            Text(String(
                localized: "This adds the missing keys to your identity so other users can send you contact requests, and so you can accept theirs. This is a one time event.",
                comment: "DashPay: body of the Enable DashPay confirmation"))
                .font(.system(size: 14))
                .foregroundColor(.dash.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 28)
                .padding(.top, 8)

            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Network fee", comment: "DashPay: fee line of the Enable DashPay confirmation"))
                    .font(.caption)
                    .foregroundColor(.dash.secondaryText)
                Text(viewModel.enableDashPayFeeText)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.dash.secondaryBackground))
            .padding(.horizontal, 20)
            .padding(.top, 16)

            Text(String(localized: "Paid from your identity's credit balance.", comment: "DashPay: fee source note of the Enable DashPay confirmation"))
                .font(.system(size: 12))
                .foregroundColor(.dash.tertiaryText)
                .padding(.top, 6)

            Button(action: onEnable) {
                Text(String(localized: "Enable", comment: "DashPay: confirm button of the Enable DashPay sheet"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Color.dash.whiteText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(Color.dash.blue)
                    .cornerRadius(12)
            }
            .disabled(viewModel.isEnablingDashPay)
            .padding(.horizontal, 20)
            .padding(.top, 20)

            Button {
                dismiss()
            } label: {
                Text(String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."))
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(.dash.blue)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 10)
        }
    }
}

// MARK: - Rows (Android dashpay_contact_row: 70pt, avatar 36, name 17sb)

struct ContactRow: View {
    let item: ContactItem
    var showPendingBadge: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            ContactAvatarView(
                title: item.displayTitle,
                avatarURL: item.avatarURL,
                identitySeed: item.contactIdentityId)
                .padding(.leading, 17)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                    .lineLimit(1)
                if let secondary = secondaryLine {
                    Text(secondary)
                        .font(.system(size: 12))
                        .foregroundColor(.dash.tertiaryText)
                        .lineLimit(1)
                }
            }
            Spacer()
            if showPendingBadge {
                Text(String(localized: "Contact Request Pending",
                    comment: "DashPay › Contacts, Add contact: status; the user sent a contact request that is not accepted yet."))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.dashGolden)
                    .padding(.trailing, 12)
            }
        }
        .frame(height: 70)
    }

    /// What holds the pair, else the username when the first line is the
    /// profile display name or alias (both known and different).
    private var secondaryLine: String? {
        if let hold = item.hold { return hold.caption }
        guard let username = item.username?.withoutDashSuffix,
              !username.isEmpty,
              username != item.displayTitle else { return nil }
        return username
    }
}

struct IncomingRequestRow: View {
    let item: ContactItem
    let isProcessing: Bool
    let onAccept: () -> Void
    let onIgnore: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            ContactAvatarView(
                title: item.displayTitle,
                avatarURL: item.avatarURL,
                identitySeed: item.contactIdentityId)
                .padding(.leading, 17)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.displayTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.dash.primaryText)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if item.requestKind == .keyExchange {
                        PrivateRequestBadge()
                    }
                    if let secondaryLine {
                        Text(secondaryLine)
                            .font(.system(size: 12))
                            .foregroundColor(.dash.tertiaryText)
                            .lineLimit(item.hold == nil ? 1 : 2)
                    }
                }
            }
            Spacer()
            if isProcessing {
                // Android shows an hourglass + golden "Accepting".
                HStack(spacing: 4) {
                    Image(systemName: "hourglass")
                        .font(.system(size: 12))
                    Text(String(localized: "Accepting",
                        comment: "DashPay › Contacts and Notifications: status next to an hourglass while a contact request is being accepted. Verb form: in progress."))
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundColor(.dashGolden)
                .padding(.trailing, 12)
            } else if item.hold == nil {
                AcceptPillButton(action: onAccept)
                IgnoreCircleButton(action: onIgnore)
                    .padding(.trailing, 12)
            }
        }
        .frame(height: 70)
    }

    private var secondaryLine: String? {
        if let hold = item.hold { return hold.caption }
        guard let username = item.username?.withoutDashSuffix,
              !username.isEmpty, username != item.displayTitle else { return nil }
        return username
    }
}

/// Marks a request that came through a key exchange: nothing on chain links
/// the two people.
struct PrivateRequestBadge: View {
    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "lock.fill")
                .font(.system(size: 9, weight: .semibold))
                .accessibilityHidden(true)
            Text(String(
                localized: "Private (contact request)", defaultValue: "Private",
                comment: "DashPay › Contacts and Notifications: badge on a contact request that nothing on the blockchain links to the two people. Adjective; keep it short."))
                .font(.system(size: 11, weight: .medium))
        }
        .foregroundColor(.dash.blue)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.dash.blue.opacity(0.1)))
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}
