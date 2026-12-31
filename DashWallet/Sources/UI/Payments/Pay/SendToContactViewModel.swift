//
//  SendToContactViewModel.swift
//  DashWallet
//
//  View model for the Send tab's "Send to username" contact picker. The
//  amount step that follows it is the standard send flow's (for Core,
//  `ExternalSendAmountScreen` on `SendViewModel`; for Shielded,
//  `SendAmountScreen`) — a username is a destination of that flow, not a flow
//  of its own.
//

#if DASHPAY

import Combine
import Foundation
import SwiftDashSDK

// MARK: - Picker

/// The contact list behind "Send to username".
///
/// Reads the same snapshot the contacts tab lists under "My Contacts":
/// `SwiftDashSDKContactsService.contacts` holds only ESTABLISHED (mutual)
/// pairs, already sorted by display title. Pending incoming/outgoing
/// requests are not in it: their people are found by the search, as anyone
/// who is not a contact, since a DIP-15 payment channel only exists once the
/// friendship is mutual.
@MainActor
final class SendToContactPickerViewModel: ObservableObject {
    /// What the «Other users» group shows under the contacts.
    enum Others: Equatable {
        /// Nothing typed: no group.
        case none
        /// Too short to search everyone.
        case hint
        case searching
        case users([UsernameSearch.Found], hasMore: Bool)
        /// The search found nobody outside the contacts that match.
        case noOthers
        /// Neither a contact nor a user matches.
        case nobody
        /// Never shown as «nobody».
        case failed
    }

    /// The active identity's contacts; empty for a payer known to have no username, who gets the search only (AC-06).
    @Published private(set) var contacts: [ContactItem] = []
    @Published var searchText: String = "" {
        didSet { search.update(text: searchText) }
    }
    @Published private var searchState: UsernameSearch.State = .idle

    private let service = SwiftDashSDKContactsService.shared
    private let search: UsernameSearch
    private let normalize: @MainActor (String) -> String?
    private let log: (String) -> Void

    /// The live contact list, search and Platform normalisation unless a test brings its own.
    init(contacts: AnyPublisher<[ContactItem], Never>? = nil, search: UsernameSearch? = nil,
         normalize: (@MainActor (String) -> String?)? = nil,
         payer: (@MainActor () -> PayerUsername)? = nil,
         identityChanges: AnyPublisher<Void, Never>? = nil,
         log: @escaping (String) -> Void = { DWLogger.log($0) }) {
        self.log = log
        let normalize = normalize ?? { try? SwiftDashSDKHost.shared.sdk?.dpnsNormalizeLabel($0) }
        self.normalize = normalize
        self.search = search ?? UsernameSearch(
            lookup: SwiftDashSDKContactsService.shared,
            ownIdentityId: { DWCurrentUserIdentityInfo.shared.refreshedSnapshot().identityId },
            normalize: normalize)
        // Direct assign is safe: both objects are main-actor and the service
        // publishes on main — same wiring `ContactsViewModel` uses.
        let read = payer ?? { PayerScope.payerUsername() }
        // The first known answer stays for the screen's life: the list and an open search do not rearrange
        // when the payer's username changes later (AC-14).
        var known = PayerUsername.unknown
        (contacts ?? service.$contacts.eraseToAnyPublisher())
            .combineLatest((identityChanges ?? Self.liveIdentityChanges).prepend(()))
            .map { listed, _ in
                MainActor.assumeIsolated {
                    if known == .unknown { known = read() }
                    return known.listsContacts ? listed : []
                }
            }
            .assign(to: &$contacts)
        self.search.$state.assign(to: &$searchState)
    }

    /// Logs the kind of person picked from the list, and nothing about who.
    func logPick(isContact: Bool) {
        log("Send to username: picked \(isContact ? "a contact" : "a person who is not a contact")")
    }

    /// What can answer whether the payer has a username while the list is open.
    private static var liveIdentityChanges: AnyPublisher<Void, Never> {
        let names: [Notification.Name] = [
            Notification.Name("DWDashPayRegistrationStatusUpdatedNotification"),
            DWIdentityRegistrationBridge.stateChangedNotification,
            SwiftDashSDKWalletState.activeWalletDidChangeNotification,
            SwiftDashSDKHost.runtimeDidStartNotification,
            .DWCurrentNetworkDidChange,
        ]
        return Publishers.MergeMany(names.map { NotificationCenter.default.publisher(for: $0) })
            .map { _ in () }
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    var others: Others {
        guard !trimmedSearchText.isEmpty else { return .none }
        switch searchState {
        case .idle: return .hint
        case .searching: return .searching
        case .failed: return .failed
        case .empty: return noOthers
        case let .results(found, hasMore):
            // A contact the search found is among the contacts (`visibleContacts`).
            let listed = Set(contacts.map(\.contactIdentityId))
            let users = found.filter { !listed.contains($0.identityId) }
            return users.isEmpty && !hasMore ? noOthers : .users(users, hasMore: hasMore)
        }
    }

    private var noOthers: Others { visibleContacts.isEmpty ? .nobody : .noOthers }

    func retrySearch() {
        search.retry()
    }

    /// Rebuild the service snapshot from SwiftData. The payments stack never
    /// runs the contacts tab's own refresh, so without this the picker would
    /// show whatever the last visit to that tab left behind.
    func refresh() {
        service.refresh()
    }

    /// No contact to list: the screen is the search alone.
    var hasNoContacts: Bool { contacts.isEmpty }

    var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespaces)
    }

    /// Contacts matching the search text, in the service's display-title order, then the contacts the search found
    /// by a name the list does not hold, so no found user is left out and no listed row moves. Hidden contacts are
    /// included: hiding tidies the contacts tab's list, it does not say the person can no longer be paid.
    var visibleContacts: [PickedContact] {
        let trimmed = trimmedSearchText
        guard !trimmed.isEmpty else { return contacts.map { PickedContact($0) } }
        // Once for all contacts: `normalize` calls into the SDK.
        let name = trimmed.lowercased().hasSuffix(".dash") ? String(trimmed.dropLast(5)) : trimmed
        let folded = normalize(name)
        let matching = contacts.filter { matches($0, typed: trimmed, name: name, folded: folded) }
        guard case .results(let found, _) = searchState else { return matching.map { PickedContact($0) } }
        let names = Dictionary(found.map { ($0.identityId, $0.username) }, uniquingKeysWith: { first, _ in first })
        let unlisted = contacts.filter {
            names[$0.contactIdentityId] != nil && !matches($0, typed: trimmed, name: name, folded: folded)
        }
        // A found contact whose username does not show the typed name takes the one found (AC-01).
        return (matching + unlisted).map { contact in
            guard let found = names[contact.contactIdentityId],
                  !usernameMatches(contact, name: name, folded: folded) else {
                return PickedContact(contact)
            }
            return PickedContact(contact, foundUsername: found)
        }
    }

    private func matches(_ contact: ContactItem, typed: String, name: String, folded: String?) -> Bool {
        contact.displayTitle.localizedCaseInsensitiveContains(typed)
            || usernameMatches(contact, name: name, folded: folded)
    }

    /// `name` is the typed text without «.dash», `folded` its normalized form.
    private func usernameMatches(_ contact: ContactItem, name: String, folded: String?) -> Bool {
        // A username also matches as Platform compares names, look-alike characters included.
        (contact.username?.localizedCaseInsensitiveContains(name) ?? false)
            || contact.username.flatMap { normalize($0.withoutDashSuffix) }
                .map { username in folded.map(username.contains) ?? false } == true
    }
}

#endif
