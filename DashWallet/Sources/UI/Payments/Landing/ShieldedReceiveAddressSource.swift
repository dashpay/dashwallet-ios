//
//  ShieldedReceiveAddressSource.swift
//  DashWallet
//

import Foundation
import SwiftDashSDK

/// The outcome of one Receive session's shielded address request.
enum ShieldedReceiveAddress: Equatable {
    /// A fresh address at a random diversifier index, Bech32m-encoded for the
    /// running network.
    case fresh(String)
    /// The default shielded address, used only when a fresh one could not be
    /// derived. Shown only with the linkability warning (AC-07).
    case fallback(String)
    /// The shielded wallet is not ready yet (not bound, or no network
    /// running); Receive shows the «starting» placeholder and Copy and Share
    /// stay disabled. Receive asks again when the shielded wallet is bound or
    /// its sync starts running, and on the next session.
    case notReady
    /// Neither a fresh nor the default address could be produced; Receive
    /// shows a placeholder and Copy and Share stay disabled.
    case unavailable
}

/// Produces the shielded address for one Receive session, on the main actor
/// and at once. Receive takes the answer inside the switch to Shielded, so
/// the card slides in with its QR; there is no derivation in progress to show.
protocol ShieldedReceiveAddressSource {
    @MainActor func receiveAddress(walletId: Data) -> ShieldedReceiveAddress
}

/// The SwiftDashSDK-backed source. The SDK calls and the running network are
/// injected so the mapping is testable without the SDK; the defaults read
/// `SwiftDashSDKHost.shared`. `PlatformWalletManager` is main-actor isolated,
/// so the SDK calls run on the main actor.
struct SDKShieldedReceiveAddressSource: ShieldedReceiveAddressSource {
    typealias AddressCall = @MainActor (Data) throws -> Data?

    let freshAddress: AddressCall
    let defaultAddress: AddressCall
    /// `nil` when no network is running.
    let isMainnet: @MainActor () -> Bool?

    init(
        freshAddress: @escaping AddressCall = { walletId in
            guard let manager = SwiftDashSDKHost.shared.manager else { return nil }
            return try manager.shieldedFreshAddress(walletId: walletId)
        },
        defaultAddress: @escaping AddressCall = { walletId in
            guard let manager = SwiftDashSDKHost.shared.manager else { return nil }
            return try manager.shieldedDefaultAddress(walletId: walletId)
        },
        isMainnet: @escaping @MainActor () -> Bool? = {
            SwiftDashSDKHost.shared.runningNetwork.map { $0 == .mainnet }
        }
    ) {
        self.freshAddress = freshAddress
        self.defaultAddress = defaultAddress
        self.isMainnet = isMainnet
    }

    @MainActor
    func receiveAddress(walletId: Data) -> ShieldedReceiveAddress {
        guard let mainnet = isMainnet() else { return .notReady }
        do {
            guard let raw = try freshAddress(walletId) else { return .notReady }
            return Self.encode(raw: raw, mainnet: mainnet).map(ShieldedReceiveAddress.fresh) ?? .unavailable
        } catch {
            let summary = WalletSendService.logSummary(of: error)
            DWLogger.log("shielded receive: fresh address failed, trying default: \(summary)")
        }
        do {
            guard let raw = try defaultAddress(walletId) else { return .unavailable }
            return Self.encode(raw: raw, mainnet: mainnet).map(ShieldedReceiveAddress.fallback) ?? .unavailable
        } catch {
            DWLogger.log("shielded receive: default address failed: \(WalletSendService.logSummary(of: error))")
            return .unavailable
        }
    }

    /// DIP-0018 display form (`Bech32m.shieldedDisplayAddress`): HRP
    /// `dash`/`tdash`, payload = 0x10 type byte + the 43 raw Orchard address
    /// bytes. `nil` when the bytes are not a 43-byte address.
    static func encode(raw: Data, mainnet: Bool) -> String? {
        Bech32m.shieldedDisplayAddress(raw43: raw, mainnet: mainnet)
    }
}
