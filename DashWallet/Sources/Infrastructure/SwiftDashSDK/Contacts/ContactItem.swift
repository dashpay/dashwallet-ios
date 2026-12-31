//
//  ContactItem.swift
//  DashWallet
//
//  Value-type read model for the DashPay contacts subsystem (migration
//  Row #18). Materialized by `SwiftDashSDKContactsService` from the
//  SwiftData rows the SDK's DashPay background sync persists
//  (`PersistentDashpayContactRequest` + `PersistentDashpayContactProfile`)
//  — replaces the DashSync-era `DWDP*` object hierarchy that wrapped
//  `DSFriendRequestEntity` / `DSDashpayUserEntity` Core Data entities.
//

import Foundation
import SwiftDashSDK

/// Relationship between the current user's identity and a contact
/// identity, derived from the persisted contact-request rows:
/// a `(owner, contact)` pair with BOTH direction rows is established;
/// a single incoming row is a pending incoming request; a single
/// outgoing row is a pending outgoing request. (Same classification
/// `DSBlockchainIdentity.friendshipStatusForRelationshipWith…` used to
/// answer from Core Data.)
enum ContactRelationship: Equatable {
    /// They sent us a request we haven't accepted yet.
    case incoming
    /// We sent them a request they haven't accepted yet.
    case outgoing
    /// Both direction rows exist — mutual friendship on Platform.
    case established
}

/// One row of the contacts read model: a contact identity plus the
/// display fields joined from the synced DashPay profile cache and
/// the local DPNS-label hint store.
struct ContactItem: Identifiable, Equatable {
    /// 32-byte Platform identity ID of the contact.
    let contactIdentityId: Data

    let relationship: ContactRelationship

    /// DPNS label when known. Sources, in precedence order: the label
    /// captured at add time (username search), or a lazy
    /// `dpnsGetUsername` reverse lookup for incoming senders.
    /// Nil until one of those has run. On the way to a payment `PickedContact` may put the searched name here.
    let username: String?

    /// `dashpay.profile.displayName` from the synced contact-profile
    /// cache. Nil when the contact published no profile (or the cache
    /// hasn't synced it yet).
    let profileDisplayName: String?

    /// Owner-private alias set on the established contact (SDK
    /// `EstablishedContact.setAlias`, persisted on the request row).
    /// Highest display precedence when present.
    let alias: String?

    /// Owner-private note (SDK `EstablishedContact.setNote`).
    let note: String?

    /// Owner-private hidden flag (SDK `EstablishedContact.hide`).
    /// Hidden contacts move to the collapsed Hidden section.
    let isHidden: Bool

    /// The SDK gave up on building this contact's DIP-15 payment
    /// channel for a permanent reason (`EstablishedContact
    /// .payment_channel_broken`): the counterparty's encrypted xpub
    /// cannot be decrypted, or their key shape can never satisfy the
    /// ECDH gate.
    ///
    /// Being `.established` is NOT the same as being payable —
    /// friendship is mutual contact requests, while paying needs the
    /// external contact account those requests are the input to. A
    /// broken channel is unrecoverable from this side: the sweep never
    /// retries it, and only a fresh contact request from the CONTACT
    /// clears the flag. Surfacing it is what stops the UI offering a
    /// Pay button that can only ever fail.
    let paymentChannelBroken: Bool

    /// `dashpay.profile.avatarUrl` from the synced contact-profile cache.
    let avatarURL: String?

    /// `dashpay.profile.publicMessage` from the synced contact-profile cache.
    let publicMessage: String?

    /// The raw 43-byte shielded address the contact's profile publishes, as the synced contact-profile cache last
    /// remembered it; nil when it publishes none. History names a shielded payment to it (not stored anywhere).
    var shieldedAddress: Data?

    /// Creation timestamp of the most recent request row for the pair —
    /// incoming rows carry the sender's document timestamp, so this is
    /// what "requested N days ago" renders from. For established pairs
    /// this is the reciprocation time (when the friendship completed).
    let createdAt: Date

    /// Per-direction row timestamps. For established pairs the newer
    /// of the two tells who reciprocated: incoming newer → they
    /// accepted our request; outgoing newer → we accepted theirs.
    /// Nil when that direction's row doesn't exist (pending states).
    let incomingCreatedAt: Date?
    let outgoingCreatedAt: Date?

    var id: Data { contactIdentityId }

    /// Where `displayTitle` comes from, in precedence order.
    private enum DisplayTitleSource {
        case alias(String)
        case profileName(String)
        case username(String)
        case identityIdPrefix
    }

    private var displayTitleSource: DisplayTitleSource {
        if let alias = alias?.asShownName, !alias.isEmpty {
            return .alias(alias)
        }
        if let profileDisplayName = profileDisplayName?.asShownName, !profileDisplayName.isEmpty {
            return .profileName(profileDisplayName)
        }
        if let username, !username.isEmpty {
            return .username(username)
        }
        return .identityIdPrefix
    }

    /// Title for list rows: owner-set alias first, then profile
    /// display name, then DPNS label, then a truncated identity-id
    /// fallback so a just-synced row with no resolved metadata still
    /// renders something stable.
    var displayTitle: String {
        switch displayTitleSource {
        case let .alias(alias):
            return alias
        case let .profileName(name):
            return name
        case let .username(username):
            return username.withoutDashSuffix
        case .identityIdPrefix:
            return String(contactIdentityId.map { String(format: "%02x", $0) }.joined().prefix(8)) + "…"
        }
    }

    /// True when `displayTitle` is a name a person chose (the alias or the
    /// profile display name), false when it is the DPNS label or the
    /// identity-id fallback. The payment Confirm sheet's To row cuts a name
    /// at its end and anything else in the middle.
    var displayTitleIsName: Bool {
        switch displayTitleSource {
        case .alias, .profileName:
            return true
        case .username, .identityIdPrefix:
            return false
        }
    }

    /// The identity id as users see it elsewhere — Platform explorers, the
    /// wallet's own identity list and the `dashpay://user` QR payload all read
    /// base58, so a contact's id is shown the same way rather than as the hex
    /// `displayTitle`'s fallback happens to use.
    var identityIdBase58: String { contactIdentityId.toBase58String() }

    /// For an established pair: true when the friendship completed because
    /// THEY reciprocated our request — the newer direction row is the
    /// reciprocation, so a strictly newer incoming row means they accepted.
    /// The notifications screen's they-accepted/we-accepted split and the
    /// contacts notification producer both classify with this. Meaningless
    /// for pending relationships (one direction row missing).
    ///
    /// `nil` when the order cannot be read: either direction's timestamp is
    /// unknown, or the two are equal. `SwiftDashSDKContactsService` derives
    /// the two independently from the direction rows, so equality identifies
    /// no accepting side — and calling it either way announces an accept
    /// nobody can vouch for. `ContactProfileSheet` reads equality as
    /// `weAccepted`; neither reading is better, so neither is notified.
    var establishedByTheirAccept: Bool? {
        guard let incomingCreatedAt, let outgoingCreatedAt else { return nil }
        guard incomingCreatedAt != outgoingCreatedAt else { return nil }
        return incomingCreatedAt > outgoingCreatedAt
    }

    /// Local search predicate shared by the contacts and notifications
    /// screens: case-insensitive substring match on the rendered
    /// `displayTitle` or the DPNS username. A query that is empty after
    /// trimming matches everything.
    func matches(searchQuery: String) -> Bool {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return true }
        return displayTitle.localizedCaseInsensitiveContains(trimmed)
            || (username?.localizedCaseInsensitiveContains(trimmed) ?? false)
    }
}

/// A contact the payer picked to pay, carried from Send to username to the payment. The name its search found stays
/// with it: a newer snapshot of the contact list gets in only through `follow`, which keeps that name.
struct PickedContact: Identifiable, Equatable {
    /// The list's snapshot under the picked name: what every step shows, pays and records.
    private(set) var item: ContactItem
    /// The name the search found; nil when the list's own name was picked, which then follows the list.
    let foundUsername: String?

    var id: Data { item.contactIdentityId }

    init(_ listed: ContactItem, foundUsername: String? = nil) {
        self.foundUsername = foundUsername
        item = Self.named(listed, foundUsername)
    }

    mutating func follow(_ listed: ContactItem) {
        item = Self.named(listed, foundUsername)
    }

    private static func named(_ listed: ContactItem, _ name: String?) -> ContactItem {
        guard let name else { return listed }
        return ContactItem(
            contactIdentityId: listed.contactIdentityId, relationship: listed.relationship, username: name,
            profileDisplayName: listed.profileDisplayName, alias: listed.alias, note: listed.note,
            isHidden: listed.isHidden, paymentChannelBroken: listed.paymentChannelBroken,
            avatarURL: listed.avatarURL, publicMessage: listed.publicMessage,
            shieldedAddress: listed.shieldedAddress, createdAt: listed.createdAt,
            incomingCreatedAt: listed.incomingCreatedAt, outgoingCreatedAt: listed.outgoingCreatedAt)
    }
}
