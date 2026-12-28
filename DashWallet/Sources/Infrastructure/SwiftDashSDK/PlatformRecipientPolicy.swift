//
//  PlatformRecipientPolicy.swift
//  DashWallet
//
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
import SwiftDashSDK

/// The protocol version the running network proved, for the screens that judge a Platform recipient by it
/// (docs/adr/0102). Faked in tests.
@MainActor
protocol ProtocolVersionReading {
    /// What the SDK has already proved, read locally; nil until the network has answered.
    var verifiedVersion: UInt32? { get }
    /// Asks the network again and returns once it answered, the query failed, or it took too long. `verifiedVersion`
    /// then holds what is known.
    func refresh() async
}

/// Reads the version from the running SDK and asks the network through `WalletProtocolCompatibilityController`, so a
/// query already running is shared.
struct LiveProtocolVersion: ProtocolVersionReading {
    /// How long `refresh` waits: the holder waits for it on the Address step.
    private static let refreshDeadline: Duration = .seconds(10)

    /// Holds nothing, so it can be a default argument outside the main actor.
    nonisolated init() {}

    var verifiedVersion: UInt32? { (try? SwiftDashSDKHost.shared.sdk?.protocolVersionInfo())?.verifiedVersion }

    func refresh() async {
        let query = SwiftDashSDKHost.shared.protocolCompatibility.refresh()
        // The query is not cancelled at the deadline: other screens share it, and its answer still lands.
        let ends = AsyncStream<Void> { stream in
            let answer = Task { await query.value; stream.finish() }
            let deadline = Task { try? await Task.sleep(for: Self.refreshDeadline); stream.finish() }
            stream.onTermination = { _ in answer.cancel(); deadline.cancel() }
        }
        for await _ in ends {}
    }
}

extension PlatformAddressDestination {
    /// A Platform address in bech32m, of any type, as the storage bytes the SDK takes. Nil when the text is not such an
    /// address, or when its network is not the running one (`onMainnet`).
    init?(bech32mAddress: String, onMainnet: Bool) {
        guard let decoded = DashAddressClassifier.decodeBech32m(bech32mAddress), decoded.isMainnet == onMainnet,
              let storageBytes = decoded.platformStorageBytes else { return nil }
        self.init(storageBytes: storageBytes)
    }
}

/// Which type of Platform address an outside payment may credit on the
/// network the wallet runs on (docs/adr/0102).
///
/// Judged by the protocol version the SDK read from a proved answer
/// (`ProtocolVersionInfo.verifiedVersion`), never by its effective version:
/// that one is a starting value until the network has answered.
enum PlatformRecipientPolicy {
    /// The protocol version that starts to credit post-quantum addresses and
    /// stops crediting classical ones: rs-platform-version's
    /// `POST_QUANTUM_PLATFORM_ADDRESSES_INITIAL_PROTOCOL_VERSION`.
    static let postQuantumProtocolVersion: UInt32 = 16

    enum Refusal: LocalizedError, Equatable {
        /// A post-quantum address on a network below protocol 16.
        case notActiveYet
        /// A classical address on a network at protocol 16 or later.
        case retired
        /// A post-quantum address while the network's version is not known.
        case versionUnknown

        /// The refusal a failed payment to an outside address carries, through the coordinator's wrapper: this rule's
        /// own, raised before the payment, or the network's of a retired type as `outsideRecipientError` reads it. The
        /// wallet's own address with the version unknown (`OwnFundingRefusal`), which a Core payment's remainder needs,
        /// is the version the recipient cannot be judged by either. nil for every other error.
        init?(refusing error: Error) {
            switch AssetLockInputLimit.innermost(error) {
            case let refusal as Refusal: self = refusal
            case OwnFundingRefusal.versionUnknown: self = .versionUnknown
            default: return nil
            }
        }

        var errorDescription: String? { message(isMainnet: WalletEnvironment.isMainnet) }

        func message(isMainnet: Bool) -> String {
            let hrp = Bech32m.platformHrp(mainnet: isMainnet)
            switch self {
            case .notActiveYet:
                let prefix = "\(hrp)1k"
                return String(
                    localized: "The network doesn't support this type of address yet. Ask the recipient for an address that starts with \(prefix).",
                    comment: "Send › Address step: error for a Dash Platform address of a new type that the network does not accept yet. %@ = the first characters of an accepted address (e.g. dash1k).")
            case .retired:
                let prefix = "\(hrp)1q"
                return String(
                    localized: "The network no longer accepts payments to this type of address. Ask the recipient for an address that starts with \(prefix).",
                    comment: "Send › Address step: error for a Dash Platform address of the old type, which the network stopped accepting. %@ = the first characters of an accepted address (e.g. dash1q).")
            case .versionUnknown:
                return String(
                    localized: "We can't check yet whether the network supports this address. Check your connection and try again.",
                    comment: "Send: post-quantum Platform address while the network's protocol version is unknown")
            }
        }
    }

    /// Why a payment to an address of `generation` must not be sent, or `nil`
    /// when it may be.
    ///
    /// While the version is unknown a classical address is let through: every
    /// network before protocol 16 credits it, and a network past it refuses
    /// the transition with consensus code 10830, so no credits move.
    static func refusal(
        for generation: DashAddressClassifier.PlatformGeneration,
        verifiedVersion: UInt32?
    ) -> Refusal? {
        switch (generation, verifiedVersion) {
        case (.postQuantum, nil): return .versionUnknown
        case (.postQuantum, let version?): return version < postQuantumProtocolVersion ? .notActiveYet : nil
        case (.classical, nil): return nil
        case (.classical, let version?): return version < postQuantumProtocolVersion ? nil : .retired
        }
    }

    // MARK: - The wallet's own addresses (docs/adr/0103)

    /// The two types of Platform address the wallet has of its own.
    enum OwnAddressType: Equatable {
        /// P2PKH, `dash1k…`.
        case classical
        /// P2PQKH, `dash1q…`.
        case postQuantum
    }

    /// Why the wallet does not move funds to its own Platform address.
    enum OwnFundingRefusal: LocalizedError, Equatable {
        /// The network's version is not known, so neither is the type of
        /// address it credits.
        case versionUnknown

        var errorDescription: String? {
            String(
                localized: "We can't check yet which type of Platform address the network accepts. Check your connection and try again.",
                comment: "Moving funds to the wallet's own Platform balance while the network's protocol version is unknown")
        }
    }

    /// The type of own address a payment into the Platform balance credits.
    ///
    /// With the version unknown there is none: a network past protocol 16
    /// refuses a classical address and one before it a post-quantum address,
    /// and such a payment may already have locked or spent its source by the
    /// time the network answers.
    static func ownFundingType(verifiedVersion: UInt32?) -> Result<OwnAddressType, OwnFundingRefusal> {
        guard let verifiedVersion else { return .failure(.versionUnknown) }
        return .success(verifiedVersion < postQuantumProtocolVersion ? .classical : .postQuantum)
    }

    /// Whether the network is shown to have stopped crediting the wallet's
    /// classical addresses. False while the version is unknown.
    static func classicalOwnAddressRetired(verifiedVersion: UInt32?) -> Bool {
        ownFundingType(verifiedVersion: verifiedVersion) == .success(.postQuantum)
    }

    /// The wallet's own post-quantum `addresses`, for a screen that lists what
    /// the wallet has: none until the network is shown to credit them. The SDK
    /// derives them on every network, and a payment to one is refused before
    /// protocol 16.
    static func listedPostQuantumAddresses<Address>(_ addresses: [Address], verifiedVersion: UInt32?) -> [Address] {
        classicalOwnAddressRetired(verifiedVersion: verifiedVersion) ? addresses : []
    }

    /// The addresses the Receive screen shows for the Platform balance.
    struct OwnReceiveAddresses: Equatable {
        /// The address to give to a payer; `nil` when there is none to give.
        let current: String?
        /// The classical address a network from protocol 16 no longer
        /// credits, shown below `current`; `nil` before that.
        let retired: String?
    }

    /// Below protocol 16, and while the version is unknown, the classical
    /// address: every network before 16 credits it, and one past it refuses
    /// the payment, so no credits move. From 16 the post-quantum address,
    /// with the classical one below it. A post-quantum address the wallet
    /// does not have yet leaves `current` empty: the classical one would not
    /// be credited.
    static func ownReceiveAddresses(
        verifiedVersion: UInt32?, classical: String?, postQuantum: String?
    ) -> OwnReceiveAddresses {
        classicalOwnAddressRetired(verifiedVersion: verifiedVersion)
            ? OwnReceiveAddresses(current: postQuantum, retired: classical)
            : OwnReceiveAddresses(current: classical, retired: nil)
    }
}
