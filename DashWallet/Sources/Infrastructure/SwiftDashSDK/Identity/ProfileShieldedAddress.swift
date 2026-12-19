//
//  ProfileShieldedAddress.swift
//  DashWallet
//
//  Value types of the profile's shielded address: what a read of the active
//  identity's DashPay profile found, what the holder decided about, and how a
//  change ended. An unknown state is a case of its own and is never folded
//  into published or not published.
//

import Foundation

/// The shielded-address state of the active identity's DashPay profile, as one proved read found it.
struct ShieldedAddressReading: Equatable {
    enum Address: Equatable {
        /// The profile names no shielded address, or there is no profile.
        case none
        /// The profile names an address of the active identity's Identity Shielded.
        case own
        /// The profile names an address that the ownership check answered is not Identity Shielded's.
        case other(Data)
    }

    let address: Address
    let profileExists: Bool
    /// Whether the profile holds any field besides the shielded address.
    let hasOtherFields: Bool
    /// The shielded-address field holds a value that is not an address of the scope's network: `address` is
    /// `.none`, yet the field is not empty, so an automatic write must not replace it.
    var holdsUnreadableAddress = false
}

/// One read of the profile's shielded-address state.
enum ProfileShieldedAddressReadResult: Equatable {
    case reading(ShieldedAddressReading)
    /// The network's DashPay profiles cannot hold a shielded address.
    case unsupported
    /// Identity Shielded cannot name its default address in this session.
    case notReady
    /// The read or one of its checks failed, or did not finish in time.
    case notKnown

    /// The reading, or nil for every case that is not one.
    var reading: ShieldedAddressReading? {
        switch self {
        case .reading(let reading): reading
        case .unsupported, .notReady, .notKnown: nil
        }
    }
}

enum ProfileShieldedAddressAction: Equatable {
    case publish
    case remove
    case replace
}

/// What the holder confirmed: the action, and the scope and state they decided about.
struct ProfileShieldedAddressIntent: Equatable {
    let action: ProfileShieldedAddressAction
    let scope: IdentityShieldedScope
    let decided: ShieldedAddressReading
}

enum ProfileShieldedAddressNotSentReason: Equatable {
    /// The wallet, network or identity differs from the decided scope.
    case scopeChanged
    /// The fresh read shows another shielded-address state than the decided one.
    case stateChanged
    /// The fresh read or the ownership check failed or did not finish in time.
    case couldNotCheck
    /// Removing the address would leave the profile with no field.
    case onlyField
    /// Another profile write was running.
    case anotherWriteInFlight
}

/// How one confirmed change ended.
enum ProfileShieldedAddressOutcome: Equatable {
    /// The read back shows the state the change aimed at.
    case confirmed
    /// The change may have been applied; its result is not known.
    case unconfirmed
    /// Platform refused it for certain: the identity's credits do not cover it.
    case refusedCredits
    /// Platform refused it for certain for another reason.
    case refused
    /// The app stopped before the write began.
    case notSent(ProfileShieldedAddressNotSentReason)
    /// The PIN or biometric check was cancelled or failed; nothing is reported.
    case cancelled
}

/// Platform's certain refusal of a profile write that carried the shielded address. The holder's write, the
/// automatic write and the first Edit Profile save all sort Platform's errors here.
enum ProfileShieldedAddressRefusal: Equatable {
    /// The identity's credits do not cover the write.
    case credits
    /// Refused for another reason.
    case other

    /// The certain refusal `error` carries, or `nil` when it carries no consensus code: the write may have been
    /// applied (OD-37).
    static func of(_ error: Error) -> ProfileShieldedAddressRefusal? {
        switch PlatformRefusal.of(error) {
        case .some(.identityBalanceTooLow): .credits
        case .some(.assetLockOutPointConsumed), .some(.documentNotFound), .some(.duplicateUniqueIndex),
             .some(.addressBalanceTooLow), .some(.combinedAddressBalanceTooLow), .some(.voterNotFound),
             .some(.votePollNotFound), .some(.votePollNotAvailable), .some(.votedTooManyTimes),
             .some(.voteAlreadyPresent), .some(.incorrectVotingAddress), .some(.incorrectVoterIdentityId),
             .some(.other):
            .other
        case .none: nil
        }
    }
}

/// Who a profile write of the shielded address is for: the holder's confirmed action, or the app's automatic
/// publish.
enum ProfileShieldedAddressWriteKind: Equatable {
    case holder(ProfileShieldedAddressAction)
    case automatic
}

/// Why an automatic write signed nothing.
enum ProfileShieldedAutomaticNotSentReason: Equatable {
    /// The store holds a change being written.
    case writing
    /// The wallet, network or identity is not the session's, or changed before the write.
    case scopeChanged
    /// The fresh read failed or did not finish in time.
    case readFailed
    /// The network's profiles cannot hold a shielded address.
    case unsupported
    /// Identity Shielded cannot name its default address in this session.
    case notReady
    /// Another profile write took the profile coordinator's gate.
    case anotherWriteInFlight
    /// A My Profile section is open: the automatic write waits until it closes.
    case profileOpen
    /// The holder's «sent, not confirmed» mark stands: the automatic write waits until a read ends it.
    case unconfirmedMark
    /// The device's auto-publish mark was recorded meanwhile: nothing is published for the scope again.
    case marked
}

/// Whether the app may write the shielded address by itself for a scope now: the one predicate the automatic write
/// and the first save's carry both ask at their last synchronous point before signing.
enum ProfileShieldedAutomaticAdmission {
    enum Stop: Equatable {
        /// The device's mark: the identity's address was seen, removed or refused for credits.
        case marked
        /// The holder's «sent, not confirmed» mark.
        case unconfirmedMark
        /// A change of the scope is being written; its read back may set a mark.
        case writing
    }

    static func stop(isMarked: Bool, storeState: ProfileShieldedAddressScopeState) -> Stop? {
        if isMarked { return .marked }
        switch storeState {
        case .idle: return nil
        case .writing: return .writing
        case .unconfirmed: return .unconfirmedMark
        }
    }

    /// The automatic write's outcome for a stop: nothing was sent.
    static func notSent(_ stop: Stop) -> ProfileShieldedAutomaticNotSentReason {
        switch stop {
        case .marked: return .marked
        case .unconfirmedMark: return .unconfirmedMark
        case .writing: return .writing
        }
    }
}

/// How one automatic write ended. The first three cases signed nothing; the others are a signed write.
enum ProfileShieldedAddressAutomaticOutcome: Equatable {
    /// The fresh read shows the identity's own address; nothing written.
    case alreadyPublished
    /// The fresh read shows another address; nothing written.
    case anotherAddress
    case notSent(ProfileShieldedAutomaticNotSentReason)
    /// Written, and the read back shows the own address.
    case published
    /// Platform refused it for certain: the identity's credits do not cover it.
    case refusedCredits
    /// Platform refused it for certain for another reason.
    case refused
    /// It may have been applied: an error that is not a certain refusal, or a read back without the address.
    case notConfirmed
}

enum ProfileShieldedAddress {
    /// The short form of `address`: its prefix up to and including the «1», the next 6 characters, «…» and
    /// the last 6. Nil when the address has no «1» or is too short to have one.
    static func shortForm(_ address: String) -> String? {
        // The bech32 data part never holds a «1», so the last one is the separator.
        guard let separator = address.lastIndex(of: "1") else { return nil }
        let prefix = address[...separator]
        let data = address[address.index(after: separator)...]
        guard data.count >= 2 * shortFormSideLength else { return nil }
        return "\(prefix)\(data.prefix(shortFormSideLength))…\(data.suffix(shortFormSideLength))"
    }

    private static let shortFormSideLength = 6
}
