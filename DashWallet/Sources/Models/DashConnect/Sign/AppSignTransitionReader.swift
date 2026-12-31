import Foundation
import SwiftDashSDK

/// Credits a request takes out of the identity, and where they go.
struct AppSignMove: Equatable {
    enum Destination: Equatable {
        case identity(Data)
        /// A Platform address in its bech32m form.
        case platformAddress(String)
        /// A Core address in its Base58 form.
        case coreAddress(String)
        /// The Core address Platform keeps for the identity: a withdrawal
        /// that names none.
        case registeredPayout
        /// Someone's shielded address. The transition holds it encrypted.
        case shielded
    }

    let destination: Destination
    let credits: UInt64
    /// Of a withdrawal, the most that Core's fee can take out of `credits`.
    var coreFeeDuffs: UInt64 = 0
}

/// The new limits a request gives to a key of the identity. Platform only ever
/// raises them; `nil` leaves one as it is.
struct AppSignKeyLimits: Equatable {
    let keyId: UInt32
    let totalBudget: UInt64?
    /// Milliseconds since 1970.
    let expiresAt: UInt64?
}

/// Reads the credits a transition of an identity sends away, unsigned as the app
/// gave it or signed as the wallet stored it, and the limits it gives to a key.
/// Four of these kinds the SDK hands over only as decoded text: a withdrawal, a
/// transfer to Platform addresses, a shield from the identity and a change of a
/// key's limits. It runs on bytes the SDK has decoded, checked and found
/// canonical, and decides nothing about them: what it cannot read is unknown,
/// never zero.
///
/// TODO(platform-summary-kinds): describe a request without this once the SDK's
/// `ParsedStateTransition` has typed fields for these kinds.
enum AppSignTransitionReader {
    /// The byte in front of a serialized transition.
    enum Variant: UInt8 {
        case creditWithdrawal = 5
        case creditTransfer = 7
        case masternodeVote = 8
        case creditTransferToAddresses = 9
        case shieldFromIdentity = 21
        case keyLimitsUpdate = 23
        case contractUserModeration = 24
        case contractFeeClaim = 25
    }

    static func variant(of transition: Data) -> Variant? {
        transition.first.flatMap(Variant.init(rawValue:))
    }

    /// The credits `transition` moves; `nil` when it is of another kind or
    /// does not read.
    static func moves(in transition: Data, isMainnet: Bool) -> [AppSignMove]? {
        var reader = Reader(transition)
        guard let variant = reader.integer(max: UInt64(UInt8.max)).flatMap({ Variant(rawValue: UInt8($0)) }),
              let version = reader.integer(max: UInt64(UInt8.max)),
              reader.bytes(32) != nil else { return nil }
        switch variant {
        case .creditTransfer:
            guard version == 0, let recipient = reader.bytes(32), let credits = reader.integer(),
                  reader.endsAfterTheTail() else { return nil }
            return [AppSignMove(destination: .identity(recipient), credits: credits)]
        case .creditWithdrawal:
            return withdrawal(&reader, version: version, isMainnet: isMainnet)
        case .creditTransferToAddresses:
            return version == 0 ? transferToAddresses(&reader, isMainnet: isMainnet) : nil
        case .shieldFromIdentity:
            // The rest is a proof and encrypted notes, which say nothing here.
            guard version == 0, let credits = reader.integer() else { return nil }
            return [AppSignMove(destination: .shielded, credits: credits)]
        case .masternodeVote, .keyLimitsUpdate, .contractUserModeration, .contractFeeClaim:
            return nil
        }
    }

    /// The limits `transition` gives to a key; `nil` when it is of another kind
    /// or does not read.
    static func keyLimits(in transition: Data) -> AppSignKeyLimits? {
        var reader = Reader(transition)
        // The number after the identity is the nonce.
        guard reader.integer() == UInt64(Variant.keyLimitsUpdate.rawValue), reader.integer() == 0,
              reader.bytes(32) != nil, reader.integer() != nil, let keyId = reader.integer(max: UInt64(UInt32.max)),
              let totalBudget = reader.optionalInteger(), let expiresAt = reader.optionalInteger(),
              reader.endsAfterTheFee() else { return nil }
        return AppSignKeyLimits(keyId: UInt32(keyId), totalBudget: totalBudget, expiresAt: expiresAt)
    }

    /// How many actions a shield from the identity has, which its fee grows with.
    static func shieldActions(in transition: Data) -> Int? {
        var reader = Reader(transition)
        guard reader.integer() == UInt64(Variant.shieldFromIdentity.rawValue), reader.integer() == 0,
              reader.bytes(32) != nil, reader.integer() != nil else { return nil }
        return reader.integer(max: 1024).map(Int.init)
    }

    private static func withdrawal(_ reader: inout Reader, version: UInt64, isMainnet: Bool) -> [AppSignMove]? {
        guard version <= 1, let credits = reader.integer(),
              let coreFeePerByte = reader.integer(max: UInt64(UInt32.max)), reader.integer(max: 2) != nil else { return nil }
        let destination: AppSignMove.Destination
        // Version 0 always names a script.
        let namesScript = version == 0 ? 1 : reader.integer(max: 1)
        switch namesScript {
        case 0: destination = .registeredPayout
        case 1:
            guard let script = reader.sizedBytes(),
                  let address = ScriptAddressCodec.address(
                      forScript: script, network: isMainnet ? .mainnet : .testnet) else { return nil }
            destination = .coreAddress(address)
        default: return nil
        }
        let coreFeeDuffs = coreFeePerByte * WithdrawalCoreFee.assetUnlockTxBytes
        return reader.endsAfterTheTail()
            ? [AppSignMove(destination: destination, credits: credits, coreFeeDuffs: coreFeeDuffs)] : nil
    }

    private static func transferToAddresses(_ reader: inout Reader, isMainnet: Bool) -> [AppSignMove]? {
        guard let count = reader.integer(max: 1024) else { return nil }
        var moves: [AppSignMove] = []
        for _ in 0 ..< count {
            guard let kind = reader.integer(max: 3), let hash = reader.bytes(kind < 2 ? 20 : 32),
                  let credits = reader.integer(),
                  let address = Bech32m.encode(
                      hrp: Bech32m.platformHrp(mainnet: isMainnet), data: Data([addressTypes[Int(kind)]]) + hash)
            else { return nil }
            moves.append(AppSignMove(destination: .platformAddress(address), credits: credits))
        }
        return reader.endsAfterTheTail() ? moves : nil
    }

    /// The type byte of a Platform address's bech32m form (DIP-18): key hash,
    /// script hash, and their two post-quantum counterparts.
    private static let addressTypes: [UInt8] = [0xB0, 0x80, 0x00, 0xD8]

    /// Platform's serialization: integers with a length marker, big endian.
    private struct Reader {
        private var rest: Data

        init(_ data: Data) { rest = Data(data) }

        mutating func bytes(_ count: Int) -> Data? {
            guard rest.count >= count else { return nil }
            defer { rest = Data(rest.dropFirst(count)) }
            return Data(rest.prefix(count))
        }

        mutating func integer(max: UInt64 = .max) -> UInt64? {
            guard let marker = bytes(1)?.first else { return nil }
            let value: UInt64
            switch marker {
            case 0 ... 250: value = UInt64(marker)
            case 251, 252, 253:
                guard let wide = bytes(1 << (Int(marker) - 250)) else { return nil }
                value = wide.reduce(0) { $0 << 8 | UInt64($1) }
            default: return nil
            }
            return value <= max ? value : nil
        }

        /// An integer that may be left out; `nil` when neither reads.
        mutating func optionalInteger() -> UInt64?? {
            switch integer(max: 1) {
            case 0: return .some(nil)
            case 1: return integer().map(Optional.some)
            default: return nil
            }
        }

        mutating func sizedBytes() -> Data? {
            integer(max: UInt64(rest.count)).flatMap { bytes(Int($0)) }
        }

        /// The nonce, the fee increase, the key id and the signature, empty
        /// before it is signed, that end these transitions.
        mutating func endsAfterTheTail() -> Bool {
            integer() != nil && endsAfterTheFee()
        }

        /// The same without the nonce, for a kind that has it further up.
        mutating func endsAfterTheFee() -> Bool {
            integer(max: UInt64(UInt16.max)) != nil && integer(max: UInt64(UInt32.max)) != nil
                && sizedBytes() != nil && rest.isEmpty
        }
    }
}
