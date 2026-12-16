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

        var errorDescription: String? { message(isMainnet: WalletEnvironment.isMainnet) }

        func message(isMainnet: Bool) -> String {
            let hrp = Bech32m.platformHrp(mainnet: isMainnet)
            switch self {
            case .notActiveYet:
                let prefix = "\(hrp)1k"
                return String(
                    localized: "The network doesn't support this type of address yet. Ask the recipient for an address that starts with \(prefix).",
                    comment: "Send: post-quantum Platform address before the network accepts it; the placeholder is an address prefix such as dash1k")
            case .retired:
                let prefix = "\(hrp)1q"
                return String(
                    localized: "The network no longer accepts payments to this type of address. Ask the recipient for an address that starts with \(prefix).",
                    comment: "Send: old Platform address the network stopped accepting; the placeholder is an address prefix such as dash1q")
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
}
