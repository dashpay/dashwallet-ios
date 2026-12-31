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

#if DASHPAY
/// The contact profile's Pay (pay-contact-from-profile AC-01…AC-05, AC-07): the pay choice of Send to username, then
/// the profile's Core payment, the Send flow over the profile, or the Core payment «Pay via Core» opens with the
/// amount Send showed. It also knows whether anything opened from Pay is still over the profile: the profile never
/// closes under a payment and its result (AC-04).
@MainActor
final class ContactProfilePayViewModel: ObservableObject {
    typealias Presented = UsernamePayPresenter.Presented

    /// A row of «payments between us»: a Core payment by its txid, as today, or a shielded payment History names
    /// for this contact, by its History item (AC-08).
    enum ProfilePaymentRow: Identifiable {
        case core(SwiftDashSDKContactsService.ContactPayment)
        case shielded(ShieldedActivityItem)

        var id: String {
            switch self {
            case .core(let payment): return "core-\(payment.id)"
            case .shielded(let item): return "shielded-\(item.id)"
            }
        }

        /// Its place in History's order: a shielded row's as History places it, «Date unknown» last.
        var historyOrderKey: HistoryOrderKey {
            switch self {
            case .core(let payment):
                return HistoryOrderKey(date: payment.date, chainOrderKey: nil, id: id)
            case .shielded(let item):
                return HistoryOrderKey(date: item.date, chainOrderKey: item.minNotePosition, id: item.id)
            }
        }
    }

    /// Opens the pay choice, the Core payment and the Send flow over the profile, and holds it open under them.
    let presenter: UsernamePayPresenter
    /// `presenter.presented`, republished for the profile.
    @Published private(set) var presented: Presented = .none
    /// An Accept or Ignore of this request is running, started here or on a list row: its PIN or its error may
    /// still come.
    var isAnswering: Bool { isAnsweringHere || isAnsweringElsewhere }
    @Published private var isAnsweringHere = false
    @Published private var isAnsweringElsewhere = false
    private var answeringCancellable: AnyCancellable?
    /// The wallet or network the screen opened under is gone: nothing keeps the profile then, its details included.
    @Published private(set) var isScopeLost = false
    private var scopeCancellable: AnyCancellable?
    /// The shielded Sent rows History's last pass names for this contact, whichever identity paid (AC-11, AC-15).
    @Published private(set) var shieldedRows: [ShieldedActivityItem] = []
    /// History's last pass read the active identity as not decided: the profile lists «Identity Shielded ·
    /// Syncing…» beside the listed payments, as that identity's may still be missing (owner, 2026-12-22).
    @Published private(set) var showsIdentitySyncing = false

    private let contact: ContactItem
    private let contactPayments: ShieldedContactPayments
    private let contacts: EstablishedContactChecking
    private let profiles: ContactProfileRefreshing
    private let log: (String) -> Void
    /// A payment's details are in place of the profile: it does not close under them (pay-any-username AC-15).
    var isShowingDetails = false
    private var didOpenProfile = false
    private var closeRequested = false
    private var contactPaymentsCancellable: AnyCancellable?
    private var identitySyncingCancellable: AnyCancellable?
    private var presentedCancellable: AnyCancellable?

    init(contact: ContactItem, profiles: ContactProfileRefreshing,
         contactPayments: ShieldedContactPayments = .shared,
         contacts: EstablishedContactChecking = LiveEstablishedContacts(),
         answering: AnyPublisher<Set<Data>, Never> = SwiftDashSDKContactsService.answering.eraseToAnyPublisher(),
         scope: SelectedWalletScopeWatch = .live,
         log: @escaping (String) -> Void = { DWLogger.log($0) }) {
        self.contact = contact
        self.profiles = profiles
        self.contactPayments = contactPayments
        self.contacts = contacts
        self.log = log
        presenter = UsernamePayPresenter(logName: "Contact profile", log: log)
        answeringCancellable = answering.sink { [weak self] senders in
            self?.isAnsweringElsewhere = senders.contains(contact.contactIdentityId)
        }
        presentedCancellable = presenter.$presented.sink { [weak self] presented in self?.presented = presented }
        // Not `ShieldedContactPayments.generation`, which also moves on a stop and start of the same wallet.
        scopeCancellable = scope.moves().sink { [weak self] in self?.isScopeLost = true }
        // Every History pass that changes the rows reaches an open profile at once, with no read of its own (AC-11).
        contactPaymentsCancellable = contactPayments.$rows.sink { [weak self] rows in
            guard let self else { return }
            shieldedRows = rows.filter { $0.contactIdentityId == contact.contactIdentityId }.map(\.item)
        }
        identitySyncingCancellable = contactPayments.$showsIdentitySyncing.sink { [weak self] syncing in
            self?.showsIdentitySyncing = syncing
        }
    }

    /// The profile's opening asks once for the contact's profile to be refreshed; the profile shows the stored one
    /// until the SDK stores a change, and follows the contact list in place (MO-1237 AC-3).
    func profileOpened() {
        guard !didOpenProfile else { return }
        didOpenProfile = true
        let contactIdentityId = contact.contactIdentityId
        Task { [profiles] in await profiles.refresh(contactIdentityId: contactIdentityId) }
    }

    /// The profile's Core payments with this contact's shielded rows in History's order, «Date unknown» last (AC-08).
    func paymentRows(core: [SwiftDashSDKContactsService.ContactPayment]) -> [ProfilePaymentRow] {
        Self.historyOrdered(core.map(ProfilePaymentRow.core) + shieldedRows.map(ProfilePaymentRow.shielded),
                            key: \.historyOrderKey)
    }

    /// Whether the profile has its Activity card: always for an established contact, and for a request only when
    /// History names a payment to this person (pay-any-username AC-15). `relationship` is the profile's current one.
    func showsActivity(relationship: ContactRelationship) -> Bool {
        switch relationship {
        case .established: return true
        case .incoming, .outgoing: return !shieldedRows.isEmpty
        }
    }

    /// The Activity list: `syncingRow` first while the identity is not decided, then `ordered` (History's order).
    /// The syncing row has no date, and the identity's payments it warns about may be the newest, so it leads.
    /// A request's profile has the row only beside the payments already named for this person: with none it has no
    /// Activity card (pay-any-username AC-15). `relationship` is the profile's current one.
    func activityList<Entry>(_ ordered: [Entry], syncingRow: Entry, relationship: ContactRelationship) -> [Entry] {
        let mayHaveIdentityPayments: Bool
        switch relationship {
        case .established: mayHaveIdentityPayments = true
        case .incoming, .outgoing: mayHaveIdentityPayments = !shieldedRows.isEmpty
        }
        return showsIdentitySyncing && mayHaveIdentityPayments ? [syncingRow] + ordered : ordered
    }

    /// `entries` in History's order (`HistoryOrderKey`).
    static func historyOrdered<Entry>(_ entries: [Entry], key: (Entry) -> HistoryOrderKey) -> [Entry] {
        entries.sorted { HistoryOrderKey.precedes(key($0), key($1)) }
    }

    /// The amount the profile's Core payment opens with: the one «Pay via Core» carried, else none.
    var corePresetDuffs: UInt64? {
        if case .corePayment(let presetDuffs) = presented { return presetDuffs }
        return nil
    }

    var isCoveringProfile: Bool { presenter.isCoveringScreen }

    /// Opens the pay choice; false while something Pay opened is still up, or for a contact gone meanwhile. A request
    /// is paid as anyone who is not a contact, so it needs no established contact (pay-any-username AC-08).
    func tapPay() -> Bool {
        guard !isAnswering else {
            log("Contact profile: Pay refused, a request is being answered")
            return false
        }
        if presented == .none, contact.relationship == .established, !isEstablished(step: "Pay") { return false }
        return presenter.tapPay()
    }

    func coreDismissed() { presenter.coreDismissed() }

    /// What the profile offers under its header (AC-02).
    enum Actions: Equatable {
        /// An incoming request: Accept and Ignore.
        case acceptOrIgnore
        /// An outgoing request: «Contact Request Pending».
        case requestPending
        /// An established contact whose Core payment channel cannot be built: Pay, which offers Shielded only, and
        /// the notice that says Core payments are not possible (pay-any-username AC-10).
        case payShieldedOnly
        case pay
    }

    /// What an established contact's profile offers: Pay, with a notice when its Core channel is broken. An incoming
    /// or outgoing request keeps its Accept/Ignore or «Contact Request Pending».
    static func actions(for contact: ContactItem) -> Actions {
        switch contact.relationship {
        case .incoming: return .acceptOrIgnore
        case .outgoing: return .requestPending
        case .established: return contact.paymentChannelBroken ? .payShieldedOnly : .pay
        }
    }

    /// What a request's profile, received or sent, shows under its own actions (pay-any-username AC-08).
    enum PayUnderRequest: Equatable {
        case pay
        /// A payment is read and sent by the username, so there is no Pay until it is known.
        case usernameNotKnown
        /// Not a request: an established contact's Pay is in `actions(for:)`.
        case none
    }

    static func payUnderRequest(_ contact: ContactItem) -> PayUnderRequest {
        switch contact.relationship {
        case .incoming, .outgoing: return contact.username?.isEmpty == false ? .pay : .usernameNotKnown
        case .established: return .none
        }
    }

    static func offersPayUnderRequest(_ contact: ContactItem) -> Bool {
        payUnderRequest(contact) == .pay
    }

    /// The pay choice a profile opens. A request's sender is not a contact: they are paid as anyone else.
    static func payChoice(for contact: ContactItem, reader: ContactRecipientReading,
                          profiles: ContactProfileRefreshing) -> ContactPayChoiceViewModel {
        if offersPayUnderRequest(contact), let username = contact.username {
            return ContactPayChoiceViewModel(
                identityId: contact.contactIdentityId, username: username, reader: reader, profiles: profiles)
        }
        return ContactPayChoiceViewModel(contact: contact, reader: reader, profiles: profiles)
    }

    /// Takes the one Accept or Ignore the profile runs at a time; false while one is running.
    func beginAnswer() -> Bool {
        guard !isAnswering else { return false }
        isAnsweringHere = true
        return true
    }

    func endAnswer() { isAnsweringHere = false }

    /// Whether the profile may raise an error now: its alert would close what Pay opened, so it waits (AC-09).
    var mayShowError: Bool { !isCoveringProfile && !isScopeLost }

    /// An Accept or Ignore finished, so the profile is to close. Returns whether it closes now; otherwise it does
    /// once nothing it opened is over it (pay-any-username AC-09). An Accept that finishes while the payer reads a
    /// payment's details leaves the profile open, now the contact's (AC-15).
    func operationFinished(accepted: Bool, contactListed: Bool) -> Bool {
        if accepted && isShowingDetails { return false }
        closeRequested = true
        return shouldClose(contactListed: contactListed)
    }

    /// Whether the profile is to close at all: its wallet or network gone; or, unless a payment's details are up,
    /// its contact gone from the list or its request answered.
    func mayClose(contactListed: Bool) -> Bool {
        isScopeLost || (!isShowingDetails && (closeRequested || !contactListed))
    }

    /// The Pay tap starts only while the contact is still an established contact of the active identity; otherwise
    /// it is refused and logged (`step` names it, no contact data). The steps Pay opens refuse a contact gone after
    /// the tap themselves (AC-02, AC-06).
    private func isEstablished(step: String) -> Bool {
        guard contacts.isEstablished(contactIdentityId: contact.contactIdentityId) else {
            log("Contact profile: refused, contact not established (\(step))")
            return false
        }
        return true
    }

    /// A profile whose contact is no longer listed closes, but only once nothing is over it.
    func shouldClose(contactListed: Bool) -> Bool {
        presenter.shouldClose(mayClose: mayClose(contactListed: contactListed))
    }
}
#endif

// MARK: - PersonPaymentsViewModel

/// The shielded payments History names for one person, for a screen about someone who is not a contact
/// (pay-any-username AC-15): History's order, «Date unknown» last, changing as History's passes do.
@MainActor
final class PersonPaymentsViewModel: ObservableObject {
    @Published private(set) var rows: [ShieldedActivityItem] = []
    /// How many times the wallet or network changed under the screen: open details close on each.
    @Published private(set) var scopeMoves = 0
    private var scopeCancellable: AnyCancellable?
    /// History's last pass read the active identity as not decided, so `rows` may be short of its payments.
    @Published private(set) var showsIdentitySyncing = false
    private var cancellable: AnyCancellable?
    private var identitySyncingCancellable: AnyCancellable?

    init(identityId: Data, contactPayments: ShieldedContactPayments = .shared,
         scope: SelectedWalletScopeWatch = .live) {
        scopeCancellable = scope.moves().sink { [weak self] in self?.scopeMoves += 1 }
        cancellable = contactPayments.$rows.sink { [weak self] all in
            self?.rows = ContactProfilePayViewModel.historyOrdered(
                all.filter { $0.contactIdentityId == identityId }.map(\.item),
                key: { HistoryOrderKey(date: $0.date, chainOrderKey: $0.minNotePosition, id: $0.id) })
        }
        identitySyncingCancellable = contactPayments.$showsIdentitySyncing.sink { [weak self] syncing in
            self?.showsIdentitySyncing = syncing
        }
    }
}
