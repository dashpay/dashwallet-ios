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
import Foundation

/// The balances of the auto-picked sources as they were read; nil where the read failed, so an unreadable source
/// is unknown, never empty.
struct SendBalances: Equatable {
    let core: UInt64?
    let shielded: UInt64?
    let platform: UInt64?

    /// The balance held in `source`; nil when its read failed, for Identity, whose funds are credits that
    /// `SendBalances` does not hold, and for Identity Shielded, which it does not hold either.
    func balance(of source: SendSource) -> UInt64? {
        switch source {
        case .core: return core
        case .shielded: return shielded
        case .platform: return platform
        case .identity, .identityShielded: return nil
        }
    }
}

struct SendPairFacts: Equatable {
    /// The Current identity's ID; nil when the wallet has none.
    let ownIdentityID: String?
    /// The Current identity has a DPNS username: only then can it pay (Identity is a DashPay source).
    let ownIdentityHasUsername: Bool
    /// The wallet the Current identity was read for; nil without one.
    let ownIdentityWalletId: Data?
    /// Whether the read knew the Current identity (nil `ownIdentityID` is then none). Not known, an Identity ID
    /// destination is no one's on this read: a Core to Identity send names no owner, and Continue refuses it.
    let isIdentityKnown: Bool

    init(ownIdentityID: String?, ownIdentityHasUsername: Bool, ownIdentityWalletId: Data? = nil,
         isIdentityKnown: Bool = true) {
        self.ownIdentityID = ownIdentityID
        self.ownIdentityHasUsername = ownIdentityHasUsername
        self.ownIdentityWalletId = ownIdentityWalletId
        self.isIdentityKnown = isIdentityKnown
    }

    /// The facts of one read of the Current identity.
    init(identity: SelectSourceIdentity?) {
        self.init(ownIdentityID: identity?.id, ownIdentityHasUsername: identity?.username?.isEmpty == false,
                  ownIdentityWalletId: identity?.walletId)
    }

    /// `newer` in place of these facts, unless it does not know the Current identity and these do: a read that knows
    /// it is never replaced by one that does not.
    func adopted(_ newer: SendPairFacts) -> SendPairFacts {
        newer.isIdentityKnown || !isIdentityKnown ? newer : self
    }

    /// The facts of one read that may not know the Current identity yet.
    init(read: CurrentIdentityRead) {
        switch read {
        case .unknown: self.init(ownIdentityID: nil, ownIdentityHasUsername: false, isIdentityKnown: false)
        case .known(let identity): self.init(identity: identity)
        }
    }
}

enum UnavailableReason: Equatable, Hashable {
    case coreToPlatformAddress
    case platformToScriptFormPlatformAddress
    case identityToOwnIdentity
    case noCurrentIdentity
    case notSupportedYet
    case paymentRequestCoreOnly
    /// A link that requires its callback or InstantSend: only a Core payment calls the app back or is locked by it.
    case linkRequirementCoreOnly
    /// A contact is paid privately, from the wallet's or the identity's Shielded account only.
    case onlyShieldedPaysContact
    /// Identity Shielded pays contacts only. Never shown: the source is not listed for another destination.
    case identityShieldedPaysOnlyContacts

    var localizedMessage: String {
        switch self {
        case .coreToPlatformAddress:
            return String(localized: "Core can't pay this kind of Platform address", comment: "Send › Select source: reason a Core balance cannot pay this kind of Platform address.")
        case .platformToScriptFormPlatformAddress:
            return String(localized: "Platform can't pay this kind of Platform address", comment: "Send › Select source: reason a Platform balance cannot pay this kind of Platform address.")
        case .identityToOwnIdentity:
            return String(localized: "Identity can't top up itself", comment: "Send › Select source: reason an identity balance cannot pay the user's own identity.")
        case .noCurrentIdentity:
            return String(localized: "There is no identity to pay from", comment: "Send › Select source: reason the Identity source is unavailable, the user has no identity.")
        case .notSupportedYet:
            return String(localized: "Identity can't pay a Shielded address yet", comment: "Send › Select source: reason an identity balance cannot pay a private Shielded address yet.")
        case .paymentRequestCoreOnly:
            return String(localized: "A payment request can only be paid from Core", comment: "Send › Select source: reason only the Core balance can pay a payment request.")
        case .linkRequirementCoreOnly:
            return String(localized: "This payment link can only be paid from Core",
                          comment: "Send › Select source sheet: why a balance other than Core is unavailable: the scanned or opened payment link requires something only a Core payment gives (InstantSend, or a reply to the app that opened it).")
        case .onlyShieldedPaysContact:
            return String(localized: "Only a Shielded balance can make a shielded payment to a username",
                          comment: "Send › Select source: reason a Core, Platform or Identity balance cannot pay a DashPay contact; only a Shielded balance pays a username privately.")
        case .identityShieldedPaysOnlyContacts:
            return String(localized: "Identity Shielded can only pay a username", comment: "Send › Select source: reason the Identity Shielded balance cannot pay this destination; it pays only DashPay contacts.")
        }
    }
}

enum SendPairDecision: Equatable {
    case route(SendRoute)
    case unavailable(UnavailableReason)
}

struct StartingSource: Equatable {
    let source: SendSource
    /// True when the pinned source could not pay the destination and was replaced.
    let sourceChanged: Bool
}

/// The one rule set for every source and destination pair (ADR-0062, ADR-0041). Pure: no network, no state.
enum SendPairPolicy {
    private static let autoPickOrder: [SendSource] = [.core, .shielded, .platform]

    /// Whether Select source lists `source` for `destination`: a contact only Shielded and Identity Shielded, every
    /// other destination every source but Identity Shielded.
    static func offers(_ source: SendSource, for destination: Destination) -> Bool {
        let contact = isContact(destination)
        switch source {
        case .shielded: return true
        case .identityShielded: return contact
        // `decide` still refuses these for a contact, for its readers that do not ask `offers`.
        case .core, .platform, .identity: return !contact
        }
    }

    static func decide(source: SendSource, destination: Destination, facts: SendPairFacts) -> SendPairDecision {
        if case .dashPayContact = destination.type { return decideForContact(source, facts) }
        // Identity pays only from the Current identity with a username, whatever the destination: without one, every
        // reader of this decision (Select source, which does not list it, the starting source, a pin) sees the same
        // refusal.
        if source == .identity, facts.ownIdentityID == nil || !facts.ownIdentityHasUsername {
            return .unavailable(.noCurrentIdentity)
        }
        // Only Core → Core calls back the app that opened a link (the pay-ack carries a Core txid), and only a Core
        // payment is InstantSend-locked, so a link that requires its callback or InstantSend is paid from Core, as a
        // payment request is.
        if isPaymentRequest(destination) {
            return source == .core ? .route(.coreToCore) : .unavailable(.paymentRequestCoreOnly)
        }
        if destination.isCallbackRequired || destination.isInstantSendRequired {
            return source == .core ? .route(.coreToCore) : .unavailable(.linkRequirementCoreOnly)
        }
        switch source {
        case .core: return decideFromCore(destination, facts)
        case .shielded: return shieldedRoute(destination.type)
        case .platform:
            // The Platform transfer takes only P2PKH outputs; the unshield and the identity transfer take P2SH too.
            if destination.type == .platformAddress && destination.isScriptForm {
                return .unavailable(.platformToScriptFormPlatformAddress)
            }
            return platformRoute(destination.type)
        case .identity:
            return decideFromIdentity(destination, facts)
        case .identityShielded: return .unavailable(.identityShieldedPaysOnlyContacts)
        }
    }

    /// A contact is paid privately, as a tip: from the wallet's Shielded account, or from the Current identity's
    /// own Shielded account.
    private static func decideForContact(_ source: SendSource, _ facts: SendPairFacts) -> SendPairDecision {
        switch source {
        case .shielded: return .route(.shieldedToContact)
        case .identityShielded:
            // An identity whose username is in a vote or was never registered pays from Shielded only (AC-07).
            guard facts.ownIdentityID != nil, facts.ownIdentityHasUsername else {
                return .unavailable(.noCurrentIdentity)
            }
            return .route(.identityShieldedToContact)
        case .core, .platform, .identity: return .unavailable(.onlyShieldedPaysContact)
        }
    }

    private static func decideFromCore(_ destination: Destination, _ facts: SendPairFacts) -> SendPairDecision {
        switch destination.type {
        case .coreAddress, .paymentRequest: return .route(.coreToCore)
        case .shieldedAddress: return .route(.coreToShielded)
        // The lock records the addresses it pays (dashpay/platform#5930), so an interrupted payment resumes only to
        // them. The Core route pays key-form addresses only, as the address decoder reads them.
        case .platformAddress:
            return destination.isScriptForm ? .unavailable(.coreToPlatformAddress) : .route(.coreToPlatform)
        case .identityID:
            // Someone else's identity is paid through a lock that records it (dashpay/platform#5931).
            return .route(.coreToIdentity)
        case .dashPayContact: return .unavailable(.onlyShieldedPaysContact)
        }
    }

    private static func decideFromIdentity(_ destination: Destination, _ facts: SendPairFacts) -> SendPairDecision {
        switch destination.type {
        case .coreAddress, .paymentRequest: return .route(.identityToCore)
        case .shieldedAddress: return .unavailable(.notSupportedYet)
        case .platformAddress: return .route(.identityToPlatform)
        case .identityID:
            let own = isOwnIdentity(destination, facts)
            return own ? .unavailable(.identityToOwnIdentity) : .route(.identityToIdentity)
        case .dashPayContact: return .unavailable(.onlyShieldedPaysContact)
        }
    }

    private static func shieldedRoute(_ type: Destination.Kind) -> SendPairDecision {
        switch type {
        case .coreAddress, .paymentRequest: return .route(.shieldedToCore)
        case .shieldedAddress: return .route(.shieldedToShielded)
        case .platformAddress: return .route(.shieldedToPlatform)
        case .identityID: return .route(.shieldedToIdentity)
        case .dashPayContact: return .route(.shieldedToContact)
        }
    }

    private static func platformRoute(_ type: Destination.Kind) -> SendPairDecision {
        switch type {
        case .coreAddress, .paymentRequest: return .route(.platformToCore)
        case .shieldedAddress: return .route(.platformToShielded)
        case .platformAddress: return .route(.platformToPlatform)
        case .identityID: return .route(.platformToIdentity)
        case .dashPayContact: return .unavailable(.onlyShieldedPaysContact)
        }
    }

    /// The first of Core, Shielded, Platform (never Identity) that can pay and was read to hold more than zero;
    /// when none was, the first that can pay. A balance that could not be read is unknown: never taken for one
    /// that holds funds, and not skipped as an empty one. A pinned source that can pay is kept.
    static func startingSource(destination: Destination, balances: SendBalances, pinned: SendSource?,
                               facts: SendPairFacts) -> StartingSource {
        func canPay(_ source: SendSource) -> Bool {
            if case .route = decide(source: source, destination: destination, facts: facts) { return true }
            return false
        }
        if let pinned, canPay(pinned) {
            return StartingSource(source: pinned, sourceChanged: false)
        }
        let candidates = autoPickOrder.filter(canPay)
        let funded = candidates.first { balances.balance(of: $0).map { $0 > 0 } ?? false }
        let picked = funded ?? candidates.first ?? .core
        return StartingSource(source: picked, sourceChanged: pinned != nil)
    }

    /// The Confirm warnings of a pair. `isMax` is the whole-balance send: Core → Shielded drains the wallet. Platform
    /// → Core has no full-balance variant: Max fills the maximum the SDK's withdrawal planner reports.
    /// A payment to a contact lists only that the contact won't see who sent it: it is a shielded transfer, which
    /// makes nothing public, to a recipient read from the contact's profile rather than a typed address.
    static func warnings(source: SendSource, destination: Destination, isMax: Bool) -> [ConfirmWarning] {
        if isContact(destination) { return [.contactWontSeePayer] }
        let toCore = destination.type == .coreAddress
        let isCoreDrain = source == .core && destination.type == .shieldedAddress && isMax
        var list: [ConfirmWarning] = []
        if toCore && source == .shielded { list.append(.shieldedNotInstant) }
        if source == .shielded && destination.type != .shieldedAddress { list.append(.shieldedMadePublic) }
        if toCore && source == .platform { list.append(.processingTime) }
        if isCoreDrain { list.append(.emptyingCoreBalance) }
        if !(toCore && source != .core) && !isCoreDrain { list.append(.wrongAddressReminder) }
        return list
    }

    static func isPaymentRequest(_ destination: Destination) -> Bool {
        destination.type == .paymentRequest || destination.paymentRequestURL != nil
    }

    private static func isContact(_ destination: Destination) -> Bool {
        if case .dashPayContact = destination.type { return true }
        return false
    }

    private static func isOwnIdentity(_ destination: Destination, _ facts: SendPairFacts) -> Bool {
        facts.ownIdentityID == destination.text
    }
}
