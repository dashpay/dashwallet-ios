//
//  ProfileShieldedAddress.swift
//  DashWallet
//
//  Value types of the profile's shielded address: what a read of the active
//  identity's DashPay profile found, and how a write of it ended. An unknown state is a case of its own and is never folded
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
        /// The profile names an address that is not Identity Shielded's published one: another wallet's, another
        /// account's, or another address of Identity Shielded's own account than its default (OD-22).
        case other(Data)
    }

    let address: Address
    let profileExists: Bool
    /// Whether the profile holds any field besides the shielded address.
    let hasOtherFields: Bool
    /// Whether an `.other` address still belongs to Identity Shielded's own account (it pays it, but is not its
    /// default address): the section then does not say that payments to it miss this identity.
    var isOwnAccountAddress = false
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

/// Why a profile write of the shielded address stopped before it was signed.
enum ProfileShieldedAddressNotSentReason: Equatable {
    /// The host no longer runs the write's wallet, network or identity.
    case scopeChanged
    /// Another profile write was running.
    case anotherWriteInFlight
    /// The wallet refused the change before it left the device, as the SDK classed the failure (not sent).
    case notDelivered
}

/// How one profile write of the shielded address ended, as the store classifies it.
enum ProfileShieldedAddressOutcome: Equatable {
    /// Written.
    case confirmed
    /// The change may have been applied; its result is not known.
    case unconfirmed
    /// Platform refused it for certain: the identity's credits do not cover it.
    case refusedCredits
    /// Platform refused it for certain for another reason.
    case refused
    /// The app stopped before the write began.
    case notSent(ProfileShieldedAddressNotSentReason)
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
    /// The SDK classed the write's failure as never having left the wallet (no network, for one).
    case notDelivered
    /// The device's auto-publish mark was recorded meanwhile: nothing is published for the scope again.
    case marked
}

/// Whether the app may write the shielded address by itself for a scope now: the one predicate the automatic write
/// asks at its last synchronous point before signing.
enum ProfileShieldedAutomaticAdmission {
    enum Stop: Equatable {
        /// The device's mark: another address or the identity's own was seen on the profile.
        case marked
        /// A change of the scope is being written; its read back may set a mark.
        case writing
    }

    static func stop(isMarked: Bool, storeState: ProfileShieldedAddressScopeState) -> Stop? {
        if isMarked { return .marked }
        switch storeState {
        case .idle: return nil
        case .writing: return .writing
        }
    }

    /// The automatic write's outcome for a stop: nothing was sent.
    static func notSent(_ stop: Stop) -> ProfileShieldedAutomaticNotSentReason {
        switch stop {
        case .marked: return .marked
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
