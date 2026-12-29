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

    /// The balance held in `source`; nil when its read failed, and for Identity, whose funds are credits that
    /// `SendBalances` does not hold.
    func balance(of source: SendSource) -> UInt64? {
        switch source {
        case .core: return core
        case .shielded: return shielded
        case .platform: return platform
        case .identity: return nil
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
    /// The protocol version the network proved (`ProtocolVersionReading`); nil while it is not known.
    let verifiedProtocolVersion: UInt32?

    init(ownIdentityID: String?, ownIdentityHasUsername: Bool, ownIdentityWalletId: Data? = nil,
         isIdentityKnown: Bool = true, verifiedProtocolVersion: UInt32? = nil) {
        self.ownIdentityID = ownIdentityID
        self.ownIdentityHasUsername = ownIdentityHasUsername
        self.ownIdentityWalletId = ownIdentityWalletId
        self.isIdentityKnown = isIdentityKnown
        self.verifiedProtocolVersion = verifiedProtocolVersion
    }

    /// The facts of one read of the Current identity.
    init(identity: SelectSourceIdentity?, verifiedProtocolVersion: UInt32? = nil) {
        self.init(ownIdentityID: identity?.id, ownIdentityHasUsername: identity?.username?.isEmpty == false,
                  ownIdentityWalletId: identity?.walletId, verifiedProtocolVersion: verifiedProtocolVersion)
    }

    /// `newer` in place of these facts, but a read that knows a fact is never replaced by one that does not: the
    /// Current identity and the protocol version are each kept while `newer` does not know them.
    func adopted(_ newer: SendPairFacts) -> SendPairFacts {
        let identity = newer.isIdentityKnown || !isIdentityKnown ? newer : self
        return SendPairFacts(
            ownIdentityID: identity.ownIdentityID, ownIdentityHasUsername: identity.ownIdentityHasUsername,
            ownIdentityWalletId: identity.ownIdentityWalletId, isIdentityKnown: identity.isIdentityKnown,
            verifiedProtocolVersion: newer.verifiedProtocolVersion ?? verifiedProtocolVersion)
    }

    /// The facts of one read that may not know the Current identity yet.
    init(read: CurrentIdentityRead, verifiedProtocolVersion: UInt32? = nil) {
        switch read {
        case .unknown:
            self.init(ownIdentityID: nil, ownIdentityHasUsername: false, isIdentityKnown: false,
                      verifiedProtocolVersion: verifiedProtocolVersion)
        case .known(let identity):
            self.init(identity: identity, verifiedProtocolVersion: verifiedProtocolVersion)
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
    /// The network does not credit this type of Platform address, whatever the source (ADR-0102).
    case platformRecipient(PlatformRecipientPolicy.Refusal)
    /// A contact paid at the private address their request gave: a payment from another balance would link the two
    /// people in public.
    case onlyShieldedPaysContact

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
        case .platformRecipient(let refusal):
            return refusal.localizedDescription
        case .onlyShieldedPaysContact:
            return String(localized: "Only your Shielded balance can pay this contact.", comment: "Send › Enter amount: caption under the From and To cards when the recipient is a contact who is paid privately; the source cannot be changed. Shielded = the private balance.")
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

    static func decide(source: SendSource, destination: Destination, facts: SendPairFacts) -> SendPairDecision {
        // First, so every other source gives this one reason, an Identity that cannot pay at all included.
        if destination.contact != nil, source != .shielded { return .unavailable(.onlyShieldedPaysContact) }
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
        if let refusal = recipientRefusal(destination, verifiedVersion: facts.verifiedProtocolVersion) {
            return .unavailable(.platformRecipient(refusal))
        }
        switch source {
        case .core: return decideFromCore(destination, facts)
        case .shielded: return .route(shieldedRoute(destination.type))
        case .platform:
            // The Platform transfer takes every output but P2SH (`PlatformAddressSyncCoordinator.outsideRecipient`);
            // the unshield and the identity transfer take P2SH too.
            if destination.type == .platformAddress && destination.isScriptForm
                && destination.platformGeneration != .postQuantum {
                return .unavailable(.platformToScriptFormPlatformAddress)
            }
            return decideFromPlatform(destination)
        case .identity:
            return decideFromIdentity(destination, facts)
        }
    }

    /// Why no source may pay `destination`: the network, at `verifiedVersion`, does not credit its type of Platform
    /// address (`PlatformRecipientPolicy.refusal`). nil for every other destination. The one reading of the rule for the
    /// new Send: the Address step, every pair here, and the checks before and after the PIN.
    static func recipientRefusal(
        _ destination: Destination, verifiedVersion: UInt32?
    ) -> PlatformRecipientPolicy.Refusal? {
        destination.platformGeneration.flatMap {
            PlatformRecipientPolicy.refusal(for: $0, verifiedVersion: verifiedVersion)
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

    private static func shieldedRoute(_ type: Destination.Kind) -> SendRoute {
        switch type {
        case .coreAddress, .paymentRequest: return .shieldedToCore
        case .shieldedAddress: return .shieldedToShielded
        case .platformAddress: return .shieldedToPlatform
        case .identityID: return .shieldedToIdentity
        case .dashPayContact: return .shieldedToContact
        }
    }

    private static func decideFromPlatform(_ destination: Destination) -> SendPairDecision {
        switch destination.type {
        case .coreAddress, .paymentRequest: return .route(.platformToCore)
        case .shieldedAddress: return .route(.platformToShielded)
        case .platformAddress: return .route(.platformToPlatform)
        case .identityID: return .route(.platformToIdentity)
        case .dashPayContact: return .unavailable(.onlyShieldedPaysContact)
        }
    }

    /// The first of Core, Shielded, Platform (never Identity) that can pay and was read to hold more than zero;
    /// when none was, the first that can pay. A balance that could not be read is unknown: never taken for one
    /// that holds funds, and not skipped as an empty one. A pinned source that can pay is kept, and so is one when no
    /// source can pay: there is nothing to change it to.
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
        guard let picked = funded ?? candidates.first else {
            return StartingSource(source: pinned ?? .core, sourceChanged: false)
        }
        return StartingSource(source: picked, sourceChanged: pinned != nil)
    }

    /// The Confirm warnings of a pair. `isMax` is the whole-balance send: Core → Shielded drains the wallet. Platform
    /// → Core has no full-balance variant: Max fills the maximum the SDK's withdrawal planner reports.
    static func warnings(source: SendSource, destination: Destination, isMax: Bool) -> [ConfirmWarning] {
        let toCore = destination.type == .coreAddress
        let isCoreDrain = source == .core && destination.type == .shieldedAddress && isMax
        var list: [ConfirmWarning] = []
        if toCore && source == .shielded { list.append(.shieldedNotInstant) }
        let staysShielded = destination.type == .shieldedAddress || destination.contact != nil
        if source == .shielded && !staysShielded { list.append(.shieldedMadePublic) }
        if toCore && source == .platform { list.append(.processingTime) }
        if isCoreDrain { list.append(.emptyingCoreBalance) }
        if !(toCore && source != .core) && !isCoreDrain { list.append(.wrongAddressReminder) }
        return list
    }

    static func isPaymentRequest(_ destination: Destination) -> Bool {
        destination.type == .paymentRequest || destination.paymentRequestURL != nil
    }

    private static func isOwnIdentity(_ destination: Destination, _ facts: SendPairFacts) -> Bool {
        facts.ownIdentityID == destination.text
    }
}
