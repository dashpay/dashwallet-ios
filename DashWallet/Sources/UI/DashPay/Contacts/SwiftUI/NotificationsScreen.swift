//
//  NotificationsScreen.swift
//  DashWallet
//
//  DashPay notifications (migration Row #18 phase 4) — SwiftUI
//  replacement for `DWNotificationsViewController` +
//  `DWNotificationsProvider`'s Core Data aggregation. Visual design
//  mirrors the Android dash-wallet notifications screen
//  (fragment_notifications.xml /
//  notification_contact_request_received_row.xml): gray background,
//  a search field over the list, one white rounded container holding
//  all rows, "New" / "Earlier" section labels (15pt semibold), request
//  rows with 36pt avatar, 14pt body text, timestamp line
//  ("26 May 2023, 9:45" format), and the light-blue Accept pill +
//  round ignore inline.
//

import SwiftUI
import DashUIKit

struct NotificationsScreen: View {
    /// Debounce before a typed query is applied to the list, matching
    /// the network-search debounce the contacts screens use.
    private static let searchDebounceNanoseconds: UInt64 = 350_000_000

    @StateObject private var viewModel = ContactsViewModel()
    @StateObject private var requestFlow = ContactRequestFlow()
    @State private var selectedContact: ContactItem? = nil

    let onBack: () -> Void

    /// Read-state captured once at screen entry so rows don't jump
    /// between sections while the user is looking at them; it is recorded
    /// on exit (`markViewed`). The keys decide; the date marker only answers
    /// for an install that has not recorded any yet
    /// (`DashPayNotificationsReadState.isUnread`).
    @State private var lastViewedAtEntry: Date?
    @State private var viewedKeysAtEntry: Set<String>?

    /// The search field's live text.
    @State private var searchText = ""
    /// The query the list is filtered by — trails `searchText` by the
    /// debounce so the list doesn't churn on every keystroke.
    @State private var appliedSearchQuery = ""
    @State private var searchDebounceTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.dash.primaryBackground.ignoresSafeArea()

            VStack(spacing: 0) {
                DashUIKit.NavigationBar(
                    leading: {
                        DashUIKit.NavigationBarElement.back.button {
                            markViewed()
                            onBack()
                        }
                    },
                    central: {
                        Text(String(localized: "Notifications", comment: "DashPay › Notifications: screen title; the screen lists contact requests and payments. A noun, plural."))
                            .font(.subheadMedium)
                            .foregroundColor(.dash.primaryText)
                    }
                )

                content
            }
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
        .contactRequestFlow(requestFlow, isCovered: selectedContact != nil)
        .onAppear {
            let options = DWGlobalOptions.sharedInstance()
            lastViewedAtEntry = options.mostRecentViewedNotificationDate
            viewedKeysAtEntry = options.viewedNotificationEventKeys.map(Set.init)
            viewModel.refresh()
        }
        .task { await viewModel.keepRequestsCurrent() }
        .onDisappear {
            markViewed()
        }
        // Backgrounding while this screen is frontmost is an exit too —
        // the app may never come back to run `.onDisappear`.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            markViewed()
        }
    }

    /// Marks everything on screen viewed: advances the read-state marker
    /// and (through the service's injected seam) clears the tray's dashpay
    /// thread and the store's dashpay seen-state. Idempotent — the marker
    /// only moves forward — so firing from every exit path (back button,
    /// `.onDisappear`, backgrounding) is harmless.
    private func markViewed() {
        SwiftDashSDKContactsService.shared.markNotificationsViewed()
    }

    // MARK: Events

    private enum EventKind: Hashable {
        /// Pending incoming request — actionable.
        case incomingRequest
        /// Pending outgoing request we sent — awaiting their acceptance.
        case sentRequest
        /// Established because they reciprocated our request.
        case theyAccepted
        /// Established because we accepted their request.
        case weAccepted
        /// Established, but which side accepted is unknown — one of the two
        /// direction timestamps is missing (`establishedByTheirAccept == nil`).
        case established
    }

    private struct Event: Identifiable {
        struct ID: Hashable {
            let contactIdentityId: Data
            let kind: EventKind
        }

        let item: ContactItem
        let kind: EventKind
        var id: ID {
            ID(
                contactIdentityId: item.contactIdentityId,
                kind: kind)
        }
        var date: Date { item.createdAt }
    }

    private var events: [Event] {
        let requests = viewModel.incomingRequests.map { Event(item: $0, kind: .incomingRequest) }
        let sent = viewModel.outgoingRequests.map { Event(item: $0, kind: .sentRequest) }
        let established = viewModel.contacts.map { item -> Event in
            let kind: EventKind
            switch item.establishedByTheirAccept {
            case true?: kind = .theyAccepted
            case false?: kind = .weAccepted
            case nil: kind = .established
            }
            return Event(item: item, kind: kind)
        }
        return (requests + sent + established).sorted { $0.date > $1.date }
    }

    /// Events surviving the applied search query (`ContactItem
    /// .matches(searchQuery:)` — the same predicate the contacts screen
    /// filters with). An empty query keeps everything.
    private var filteredEvents: [Event] {
        events.filter { $0.item.matches(searchQuery: appliedSearchQuery) }
    }

    private var newEvents: [Event] { filteredEvents.filter(isNew) }
    private var earlierEvents: [Event] { filteredEvents.filter { !isNew($0) } }

    private func isNew(_ event: Event) -> Bool {
        DashPayNotificationsReadState.isUnread(
            event.item, lastViewed: lastViewedAtEntry, viewedKeys: viewedKeysAtEntry)
    }

    // MARK: Body

    @ViewBuilder
    private var content: some View {
        if events.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "bell")
                    .font(.system(size: 44, weight: .light))
                    .foregroundColor(.dash.tertiaryText)
                Text(String(localized: "You have no notifications", comment: "DashPay › Notifications: text of the empty screen."))
                    .font(.system(size: 14))
                    .foregroundColor(.dash.secondaryText)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    // Android parity: the search field shows whenever there
                    // are notifications, filtering by the row's title.
                    ContactsSearchField(
                        placeholder: String(localized: "Search notifications", comment: "DashPay › Notifications: placeholder of the search field."),
                        text: $searchText)
                        .padding(.horizontal, 15)
                        .padding(.top, 12)

                    if !newEvents.isEmpty {
                        sectionHeader(String(localized: "New", comment: "DashPay › Notifications: header of the section with notifications the user has not seen yet. Adjective."))
                        rowsCard(newEvents)
                    }
                    if !earlierEvents.isEmpty {
                        sectionHeader(String(localized: "Earlier", comment: "DashPay › Notifications: header of the section with older notifications already seen. Adverb."))
                        rowsCard(earlierEvents)
                    }
                    if filteredEvents.isEmpty {
                        noSearchResults
                    }
                    Spacer(minLength: 24)
                }
            }
            .refreshable { await viewModel.syncNow() }
            .onChange(of: searchText) { _, newValue in
                scheduleSearch(newValue)
            }
        }
    }

    /// Debounced hand-off from the field text to the applied query.
    /// Clearing applies immediately — the full list must come straight
    /// back when the ✕ empties the field.
    private func scheduleSearch(_ text: String) {
        searchDebounceTask?.cancel()
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else {
            appliedSearchQuery = ""
            return
        }
        searchDebounceTask = Task {
            try? await Task.sleep(nanoseconds: Self.searchDebounceNanoseconds)
            guard !Task.isCancelled else { return }
            appliedSearchQuery = text
        }
    }

    /// Under a query that matched nothing the sections both hide;
    /// say so instead of leaving a blank page.
    private var noSearchResults: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .scaledSystemFont(size: 34, weight: .light, relativeTo: .largeTitle)
                .foregroundColor(.dash.tertiaryText)
            Text(String(localized: "No notifications match your search", comment: "DashPay › Notifications: text shown when the search finds no notification."))
                .font(.system(size: 14))
                .foregroundColor(.dash.secondaryText)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(.dash.primaryText)
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 6)
    }

    /// Android puts the rows in one white rounded container per section.
    private func rowsCard(_ events: [Event]) -> some View {
        VStack(spacing: 0) {
            ForEach(events) { event in
                row(for: event)
                if event.id != events.last?.id {
                    Divider().padding(.leading, 61)
                }
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.dash.secondaryBackground))
        .padding(.horizontal, 15)
    }

    @ViewBuilder
    private func row(for event: Event) -> some View {
        switch event.kind {
        case .incomingRequest:
            notificationRow(
                event,
                text: String(localized: "\(event.item.displayTitle) has sent you a contact request",
                    comment: "DashPay › Notifications, notification and Contact profile history: text of an event. %@ = the other user's display name or username.")
            ) {
                if viewModel.processingIds.contains(event.item.contactIdentityId)
                    || requestFlow.busyIds.contains(event.item.contactIdentityId) {
                    HStack(spacing: 4) {
                        Image(systemName: "hourglass").font(.system(size: 12))
                        Text(String(localized: "Accepting",
                            comment: "DashPay › Contacts and Notifications: status next to an hourglass while a contact request is being accepted. Verb form: in progress."))
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(.dashGolden)
                } else if event.item.hold == nil {
                    AcceptPillButton { requestFlow.accept(ContactCandidate(event.item)) }
                    IgnoreCircleButton { viewModel.ignore(event.item) }
                }
            }
            .onAppear { viewModel.resolveUsernameIfNeeded(event.item) }
        case .sentRequest:
            notificationRow(
                event,
                text: String(localized: "You sent a contact request to \(event.item.displayTitle)",
                    comment: "DashPay › Notifications, notification and Contact profile history: text of an event. %@ = the other user's display name or username.")
            ) {
                HStack(spacing: 4) {
                    Image(systemName: "hourglass").font(.system(size: 12))
                    Text(String(localized: "Pending", comment: "DashPay › Notifications: badge on a contact request that is not answered yet. Adjective."))
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundColor(.dashGolden)
            }
            .onAppear { viewModel.resolveUsernameIfNeeded(event.item) }
        case .theyAccepted:
            notificationRow(
                event,
                text: String(localized: "\(event.item.displayTitle) accepted your contact request",
                    comment: "DashPay › Notifications, notification and Contact profile history: text of an event. %@ = the other user's display name or username.")
            ) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 20))
                    .foregroundColor(.dashGreen)
            }
        case .weAccepted:
            notificationRow(
                event,
                text: String(localized: "You added \(event.item.displayTitle) as a contact",
                    comment: "DashPay › Notifications and Contact profile: event text; the user accepted their request. %@ = the other user's name.")
            ) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 20))
                    .foregroundColor(.dashGreen)
            }
        case .established:
            // Neither "they accepted" nor "you added": the row can't say
            // which side reciprocated, so it only states the outcome.
            notificationRow(
                event,
                text: String(localized: "\(event.item.displayTitle) is now your contact",
                    comment: "DashPay › Notifications: text of an event when two users became contacts. %@ = the other user's display name or username.")
            ) {
                Image(systemName: "checkmark.circle.fill")
                    .scaledSystemFont(size: 20, relativeTo: .title3)
                    .foregroundColor(.dashGreen)
            }
        }
    }

    /// Android notification_contact_request_received_row: avatar 36,
    /// two-line body (14pt), timestamp line, trailing accessory.
    private func notificationRow<Accessory: View>(
        _ event: Event,
        text: String,
        @ViewBuilder accessory: () -> Accessory
    ) -> some View {
        HStack(alignment: .center, spacing: 10) {
            ContactAvatarView(
                title: event.item.displayTitle,
                avatarURL: event.item.avatarURL,
                identitySeed: event.item.contactIdentityId)
                .padding(.leading, 15)
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                    .scaledSystemFont(size: 14, relativeTo: .subheadline)
                    .foregroundColor(.dash.primaryText)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(Self.timestampFormatter.string(from: event.date))
                        .font(.system(size: 11))
                        .foregroundColor(.dash.secondaryText)
                    if event.kind == .incomingRequest, event.item.requestKind == .keyExchange {
                        PrivateRequestBadge()
                    }
                }
                if event.kind == .incomingRequest, let hold = event.item.hold {
                    Text(hold.caption)
                        .font(.system(size: 11))
                        .foregroundColor(.dash.secondaryText)
                }
            }
            Spacer()
            accessory()
                .padding(.trailing, 15)
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture { selectedContact = event.item }
    }

    /// Android format: "26 May 2023, 9:45".
    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "d MMM yyyy, H:mm"
        return formatter
    }()
}
