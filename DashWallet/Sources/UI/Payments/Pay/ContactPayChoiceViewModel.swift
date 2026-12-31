//
//  Created by Roman Chornyi
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Combine
import Foundation
import SwiftDashSDK

#if DASHPAY

/// The pay choice of a username (SCR-02, AC-01, AC-02, AC-03): Core for an established contact with a working Core
/// channel, Shielded once a fresh read shows the recipient can be paid privately. Which ways it lists is decided when
/// it opens. One read per opening, one per Check again, and one per change of a listed contact's username or published
/// shielded address; a new opening reuses nothing. The app never picks the way on its own.
@MainActor
final class ContactPayChoiceViewModel: ObservableObject {
    enum ShieldedState: Equatable {
        case checking
        case payable
        case usernameNotKnown
        case usernameMoved
        case notPublished
        case couldNotBeChecked

        var isSelectable: Bool { self == .payable }
        var offersCheckAgain: Bool { self == .couldNotBeChecked }

        /// The Shielded row's helpText: what a private payment to `name` does, or why it cannot be chosen now.
        func reason(to name: String) -> String {
            switch self {
            case .checking:
                return String(localized: "Checking…", comment: "Send to a contact › Pay choice sheet: text under the Shielded option while the app reads the contact's profile. Present participle.")
            case .payable:
                return String(localized: "Private payment. \(name) won't see who sent it.", comment: "Send to a contact › Pay choice sheet: text under the Shielded option: the payment is private, and the recipient will not see who paid. %@ = the recipient's name.")
            case .usernameNotKnown:
                return String(localized: "This username is not known yet", comment: "Send to a contact › Pay choice sheet: text under the Shielded option while the contact's DashPay username has not loaded, so a private payment cannot be offered.")
            case .usernameMoved:
                return String(localized: "This username now belongs to someone else", comment: "Send to a contact › Pay choice sheet: text under the Shielded option, the contact's username was moved to another DashPay user.")
            case .notPublished:
                return String(localized: "\(name) has not published a shielded address", comment: "Send to a contact › Pay choice sheet: text under the Shielded option, the recipient has no shielded (private) address on their DashPay profile, so they cannot be paid privately. %@ = the recipient's name.")
            case .couldNotBeChecked:
                return String(localized: "Could not be checked", comment: "Send to a contact › Pay choice sheet: text under the Shielded option, the contact's profile could not be read; the Check again button below tries again.")
            }
        }
    }

    /// The contact as the contact list shows it now: a profile the SDK refreshed replaces the earlier one in place.
    /// nil for someone who was not a contact when the sheet opened.
    var contact: ContactItem? { picked?.item }
    @Published private(set) var picked: PickedContact?

    /// Whether Core is one of the ways: fixed for the sheet's life (AC-04, AC-07, AC-10).
    let offersCore: Bool
    private let identityId: Data
    /// The username of someone who is not a contact, and the display name the last read gave for them.
    private let strangerUsername: String
    @Published private var strangerName: String?

    /// The contact list's display name; for someone else the display name the read gave, otherwise the username.
    var name: String {
        if let contact { return contact.displayTitle }
        return strangerTarget.name
    }

    /// The username under the title, for someone who is not a contact.
    var usernameLine: String? { contact == nil ? strangerUsername.withoutDashSuffix : nil }

    private var strangerTarget: ContactTarget {
        ContactTarget(identityId: identityId, username: strangerUsername, displayName: strangerName)
    }
    @Published private(set) var shielded: ShieldedState

    /// The host's next step for each way: Core's existing payment, or Send for a shielded payment. Shielded is handed
    /// the contact its row was checked for, the one a shielded payment pays.
    var onCore: ((PickedContact?) -> Void)?
    var onShielded: ((Destination, PickedContact?) -> Void)?
    var onClose: (() -> Void)?

    private let reader: ContactRecipientReading
    private let profiles: ContactProfileRefreshing
    private let contacts: EstablishedContactChecking
    private var contactsCancellable: AnyCancellable?
    private var didOpen = false
    /// Counts the reads started; only the latest one's answer is shown.
    private var readsStarted = 0

    /// The sheet's title: the contact list's display name, or the username when it holds none (OD-28).
    var title: String { Self.title(of: name) }

    /// The title read from `bundle` (the app's when nil). Its own key: "Pay %@" is DashSpend's button, translated for
    /// an amount, not a person.
    static func title(of contact: ContactItem, bundle: Bundle? = nil) -> String {
        title(of: contact.displayTitle, bundle: bundle)
    }

    private static func title(of name: String, bundle: Bundle? = nil) -> String {
        String(format: String(
            localized: "Pay %@ (contact)", defaultValue: "Pay %@", bundle: bundle,
            comment: "Send to a contact › Pay choice sheet: title of the sheet, a verb: pay the contact (a person). %@ = the contact's name."),
            name)
    }

    convenience init(contact: ContactItem, reader: ContactRecipientReading, profiles: ContactProfileRefreshing,
                     contacts: EstablishedContactChecking = LiveEstablishedContacts(),
                     payer: PayerUsername? = nil, notificationCenter: NotificationCenter = .default) {
        self.init(picked: PickedContact(contact), reader: reader, profiles: profiles, contacts: contacts,
                  payer: payer, notificationCenter: notificationCenter)
    }

    init(picked: PickedContact, reader: ContactRecipientReading, profiles: ContactProfileRefreshing,
         contacts: EstablishedContactChecking = LiveEstablishedContacts(),
         payer: PayerUsername? = nil, notificationCenter: NotificationCenter = .default) {
        self.picked = picked
        let contact = picked.item
        identityId = contact.contactIdentityId
        strangerUsername = ""
        // Read once: whether ways are listed does not change while the sheet is open (AC-03, AC-10).
        if payer == nil { PayerScope.readUsernamesIfUnknown() }
        offersCore = (payer ?? PayerScope.payerUsername()).offersCore && !contact.paymentChannelBroken
        self.reader = reader
        self.profiles = profiles
        self.contacts = contacts
        shielded = Self.hasUsername(contact) ? .checking : .usernameNotKnown
        // The sheet follows the contact list, so a profile refreshed on opening shows in place (MO-1237 AC-3).
        contactsCancellable = notificationCenter
            .publisher(for: SwiftDashSDKContactsService.contactsDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.followContactList() }
            }
    }

    /// Someone who is not a contact, picked from the search.
    init(identityId: Data, username: String, reader: ContactRecipientReading,
         profiles: ContactProfileRefreshing) {
        picked = nil
        self.identityId = identityId
        strangerUsername = username
        offersCore = false
        self.reader = reader
        self.profiles = profiles
        contacts = LiveEstablishedContacts()
        shielded = .checking
    }

    /// The opening's reads: a refresh of the contact's profile, and whether it can be paid privately. A second
    /// appearance of the same sheet reads nothing.
    func open() async {
        guard !didOpen else { return }
        didOpen = true
        if contact != nil {
            Task { [profiles, identityId] in await profiles.refresh(contactIdentityId: identityId) }
        }
        await read()
    }

    /// A contact no longer listed keeps the values the sheet shows; its choices refuse it further on. Everything the
    /// sheet shows follows the listed contact: a changed username or published shielded address is read again (a
    /// missing username is shown as not known), so the Shielded row never answers for an earlier recipient.
    private func followContactList() {
        guard let contact, let latest = contacts.contact(contactIdentityId: contact.contactIdentityId) else { return }
        picked?.follow(latest)
        guard let listed = self.contact else { return }
        let usernameChanged = listed.username != contact.username
        // The recipient read checks the username and the published shielded address: a change of either is read again.
        let recipientChanged = usernameChanged || listed.shieldedAddress != contact.shieldedAddress
        guard recipientChanged, !hasChosen else { return }
        guard didOpen else {
            if usernameChanged { shielded = Self.hasUsername(listed) ? .checking : .usernameNotKnown }
            return
        }
        // Started here, before any tap can be handled: the earlier recipient's state and answer stop counting at once.
        guard let request = beginRead() else { return }
        Task { await finishRead(request) }
    }

    /// One more read, offered only after a read that could not be checked.
    func checkAgain() async {
        guard shielded.offersCheckAgain else { return }
        await read()
    }

    /// One choice per sheet: the sheet closes on it, or on Close, so a tap while it closes opens nothing more.
    private var hasChosen = false

    /// Close ends the sheet's choices too.
    func close() {
        guard !hasChosen else { return }
        hasChosen = true
        onClose?()
    }

    func chooseCore() {
        guard !hasChosen, offersCore else { return }
        hasChosen = true
        onCore?(picked)
    }

    func chooseShielded() {
        guard !hasChosen, shielded.isSelectable, let target = checkedTarget else { return }
        hasChosen = true
        onShielded?(Destination(contact: target), picked)
    }

    /// The recipient as the Shielded row checked them.
    private var checkedTarget: ContactTarget? {
        guard let contact else { return strangerTarget }
        var target = ContactTarget(contact: contact)
        if !offersCore { target?.hasCoreWay = false }
        return target
    }

    private func read() async {
        guard let request = beginRead() else { return }
        await finishRead(request)
    }

    private struct ReadRequest {
        let number: Int
        let username: String
    }

    /// A read's synchronous start: the earlier read's answer stops counting, and the row shows «Checking…», or that
    /// the username is not known (then nothing is read).
    private func beginRead() -> ReadRequest? {
        readsStarted += 1
        guard let username = contact.map(\.username) ?? strangerUsername, !username.isEmpty else {
            shielded = .usernameNotKnown
            return nil
        }
        shielded = .checking
        return ReadRequest(number: readsStarted, username: username)
    }

    private func finishRead(_ request: ReadRequest) async {
        // No source is chosen yet: the wallet's Shielded account is read. The pay choice uses only whether the contact
        // can be paid privately; an earlier payment from the source the send picks is refused at Continue (OD-27).
        let answer = await reader.read(
            username: request.username, contactIdentityId: identityId, source: Self.readSource,
            withName: contact == nil)
        // A later read (a changed username or shielded address) answers for the sheet; this one's answer is dropped.
        guard request.number == readsStarted else { return }
        if case .payable(_, let displayName) = answer, contact == nil { strangerName = displayName }
        shielded = Self.state(for: answer)
    }

    /// The account the pay choice's read names: the wallet's Shielded account, as a Shielded payment pays from.
    static let readSource = ShieldedTipSource.account(0)

    private static func hasUsername(_ contact: ContactItem) -> Bool {
        contact.username.map { !$0.isEmpty } ?? false
    }

    private static func state(for answer: ContactRecipientAnswer) -> ShieldedState {
        switch answer {
        case .payable: return .payable
        case .usernameMoved: return .usernameMoved
        case .notPublished: return .notPublished
        // On the pay choice a name that no longer exists is one more answer that could not be checked (SCR-02).
        case .nameGone, .couldNotBeChecked: return .couldNotBeChecked
        }
    }
}
#endif
