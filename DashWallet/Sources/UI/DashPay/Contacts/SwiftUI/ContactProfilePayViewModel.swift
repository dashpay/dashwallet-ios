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
    /// What Pay has open over the profile.
    enum Presented: Equatable {
        case none
        case payChoice
        /// The profile's Core payment; `presetDuffs` is the amount «Pay via Core» carried (nil: none).
        case corePayment(presetDuffs: UInt64?)
        /// The Send flow, presented over the profile.
        case sendHost
    }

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

    /// One Send host opened from the profile: its reports reach the profile only while they are its own.
    struct SendHost: Hashable {
        fileprivate let number: Int
    }

    @Published private(set) var presented: Presented = .none
    /// The shielded Sent rows History's last pass names for this contact, by its identity only (AC-09, AC-10).
    @Published private(set) var shieldedRows: [ShieldedActivityItem] = []
    /// History's last pass read the active identity as not decided: the profile lists «Identity Shielded ·
    /// Syncing…» in place of that identity's payments (owner, 2026-12-22).
    @Published private(set) var showsIdentitySyncing = false

    /// What the profile does once a Send host it opened has ended (`ExternalSendHostController.onEnd`).
    enum AfterSendEnd: Equatable {
        case nothing
        /// «Pay via Core»: the profile's Core payment opens with the carried amount (`presented`).
        case openCorePayment
    }

    private let contact: ContactItem
    private let contactPayments: ShieldedContactPayments
    private let contacts: EstablishedContactChecking
    private let profiles: ContactProfileRefreshing
    private let log: (String) -> Void
    private var didOpenProfile = false
    private var contactPaymentsCancellable: AnyCancellable?
    private var identitySyncingCancellable: AnyCancellable?
    private var hostsOpened = 0
    /// The Send host open now, until it reports it ended.
    private var openHost: SendHost?
    /// Hosts that ended and whose result (a Toast) may still be on the profile, until each reports it settled.
    private var resultsOnProfile: Set<SendHost> = []

    init(contact: ContactItem, profiles: ContactProfileRefreshing,
         contactPayments: ShieldedContactPayments = .shared,
         contacts: EstablishedContactChecking = LiveEstablishedContacts(),
         log: @escaping (String) -> Void = { DWLogger.log($0) }) {
        self.contact = contact
        self.profiles = profiles
        self.contactPayments = contactPayments
        self.contacts = contacts
        self.log = log
        // Every History pass that changes the rows reaches an open profile at once, with no read of its own (AC-11).
        contactPaymentsCancellable = contactPayments.$rows.sink { [weak self] rows in
            guard let self else { return }
            shieldedRows = rows.filter { $0.contactIdentityId == contact.contactIdentityId }.map(\.item)
        }
        identitySyncingCancellable = contactPayments.$showsIdentitySyncing.sink { [weak self] syncing in
            self?.showsIdentitySyncing = syncing
        }
    }

    /// The profile's opening reads the contact's profile fresh once; the profile shows the cached one until it lands
    /// and follows the contact list in place (MO-1237 AC-3). Every contact, whatever its relationship.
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

    /// The Activity list: `syncingRow` first while the identity is not decided, then `ordered` (History's order).
    /// The syncing row has no date, and the identity's payments it stands for may be the newest, so it leads.
    /// Only an established contact can have been paid privately by the identity: on any other profile there is no
    /// syncing row (AC-09). `relationship` is the profile's current one.
    func activityList<Entry>(_ ordered: [Entry], syncingRow: Entry, relationship: ContactRelationship) -> [Entry] {
        let mayHaveIdentityPayments: Bool
        switch relationship {
        case .established: mayHaveIdentityPayments = true
        case .incoming, .outgoing: mayHaveIdentityPayments = false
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

    var isCoveringProfile: Bool {
        switch presented {
        case .none: return false
        case .payChoice, .corePayment, .sendHost: return true
        }
    }

    /// Opens the pay choice; false while something Pay opened is still up. A result's Toast does not hold it.
    func tapPay() -> Bool {
        guard presented == .none else {
            log("Contact profile: Pay refused, \(Self.coverName(presented)) open")
            return false
        }
        guard isEstablished(step: "Pay") else { return false }
        presented = .payChoice
        log("Contact profile: Pay tapped")
        return true
    }

    /// Opens the profile's Core payment; false when no pay choice is open. A contact gone since the Pay tap is
    /// refused by the Core payment itself, with today's text (AC-02).
    @discardableResult
    func chooseCore() -> Bool {
        guard presented == .payChoice else { return false }
        presented = .corePayment(presetDuffs: nil)
        log("Contact profile: pay choice Core")
        return true
    }

    /// Opens the Send flow; the host it returns is the one whose reports the profile takes (nil: no pay choice is
    /// open). A contact gone since the Pay tap is refused at Continue or Confirm (AC-02, feature 4 AC-10).
    @discardableResult
    func chooseShielded() -> SendHost? {
        guard presented == .payChoice else { return nil }
        hostsOpened += 1
        let host = SendHost(number: hostsOpened)
        openHost = host
        presented = .sendHost
        log("Contact profile: pay choice Shielded")
        return host
    }

    /// The pay choice closed, by its X or a swipe: nothing was sent.
    func closePayChoice() {
        guard presented == .payChoice else { return }
        presented = .none
        log("Contact profile: pay choice closed")
    }

    /// The Core payment is gone from the screen: the payer is back on the profile.
    func coreDismissed() {
        guard case .corePayment = presented else { return }
        presented = .none
        log("Contact profile: back from the Core payment")
    }

    /// The Send flow `host` ended (`ExternalSendHostController.onEnd`, nil without a finish): the payer is back on
    /// the profile, where Pay opens again, or in the profile's Core payment after «Pay via Core». Its result may still
    /// be on the profile until `sendSettled`. Another host's report changes nothing.
    @discardableResult
    func sendEnded(_ finish: ExternalSendFlow.Finish?, host: SendHost) -> AfterSendEnd {
        guard presented == .sendHost, openHost == host else { return .nothing }
        openHost = nil
        resultsOnProfile.insert(host)
        log("Contact profile: Send ended (\(Self.outcomeClass(finish)))")
        switch SendToContactEntry.afterSend(finish, contact: contact) {
        case .nothing:
            presented = .none
            return .nothing
        case .corePayment(let presetDuffs):
            // A contact gone meanwhile is refused by the Core payment, with today's text (AC-06).
            presented = .corePayment(presetDuffs: presetDuffs)
            return .openCorePayment
        }
    }

    /// What the profile offers under its header (AC-02).
    enum Actions: Equatable {
        /// An incoming request: Accept and Ignore.
        case acceptOrIgnore
        /// An outgoing request: «Contact Request Pending».
        case requestPending
        /// An established contact whose Core payment channel cannot be built: the notice that says so.
        case cannotBePaid
        case pay
    }

    /// The profile offers Pay only to an established contact whose Core payment channel works; an incoming or
    /// outgoing request keeps its Accept/Ignore or «Contact Request Pending», a broken channel its notice (AC-02).
    static func actions(for contact: ContactItem) -> Actions {
        switch contact.relationship {
        case .incoming: return .acceptOrIgnore
        case .outgoing: return .requestPending
        case .established: return contact.paymentChannelBroken ? .cannotBePaid : .pay
        }
    }

    /// The result `host`'s end showed has left the profile (`ExternalSendHostController.onSettled`).
    /// Returns whether the profile closes now: its contact gone from the list (`contactListed`), and nothing Pay
    /// opened, and no other Send result, over it.
    func sendSettled(host: SendHost, contactListed: Bool) -> Bool {
        resultsOnProfile.remove(host)
        return shouldClose(contactListed: contactListed)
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

    /// A profile whose contact is no longer listed closes, but only once nothing opened from Pay, and no Send
    /// result, is over it.
    func shouldClose(contactListed: Bool) -> Bool {
        !contactListed && !isCoveringProfile && resultsOnProfile.isEmpty
    }

    private static func coverName(_ presented: Presented) -> String {
        switch presented {
        case .none: return "nothing"
        case .payChoice: return "pay choice"
        case .corePayment: return "Core payment"
        case .sendHost: return "Send flow"
        }
    }

    private static func outcomeClass(_ finish: ExternalSendFlow.Finish?) -> String {
        switch finish {
        case .closed: return "closed"
        case .backToMenu: return "back"
        case .toast: return "in progress"
        case .success: return "sent"
        case .payViaCore: return "Pay via Core"
        case .failedAfterLeaving: return "not sent"
        case .leftHeldLock: return "lock held"
        case nil: return "left"
        }
    }
}
#endif
