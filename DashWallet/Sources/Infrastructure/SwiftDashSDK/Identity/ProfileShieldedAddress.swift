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
    /// The wallet refused the change before it left the device, as the SDK classed the failure (not sent).
    case notDelivered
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
