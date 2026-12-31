//
//  SwiftDashSDKWalletCreator.swift
//  DashWallet
//
//  Creates or imports a SwiftDashSDK wallet from explicit inputs
//  (mnemonic + PIN + network). Used during onboarding (fresh-install
//  wallet creation, via `createWallet`) and during the recover-wallet
//  flow (importing an existing wallet from a recovery phrase, via
//  `importWallet`) to make the SwiftDashSDK side exist alongside the
//  DashSync side from day one. Runtime ownership belongs to
//  `SwiftDashSDKHost`, which creates the ManagedPlatformWallet, persists
//  the SwiftData wallet row, and stores the mnemonic in WalletStorage.
//
//  This file is intentionally decoupled from DashSync — it does not import
//  DashSync, does not know DashSync's keychain layout, and does not read
//  any DashSync state. All inputs come from the caller. The upgrade-time
//  migration concern lives separately in SwiftDashSDKKeyMigrator.swift.
//

import Foundation
import SwiftDashSDK

@objc(DWSwiftDashSDKWalletCreator)
final class SwiftDashSDKWalletCreator: NSObject {

    // MARK: - Logging

    private static let logger = AppLogger(category: "swift-sdk-migration.wallet-creator")

    // MARK: - Network

    /// Network tags exposed to Obj-C as plain integers, mirroring the
    /// `Network` cases the migrator uses. Keeps Obj-C call sites from
    /// needing to import SwiftDashSDK. Named `BridgeNetwork` Swift-side to
    /// avoid shadowing `SwiftDashSDK.Network`; ObjC consumers still see
    /// `DWSwiftDashSDKNetwork`.
    @objc(DWSwiftDashSDKNetwork)
    enum BridgeNetwork: Int {
        case mainnet = 0
        case testnet = 1
        case devnet = 2
        case regtest = 3
    }

    // MARK: - Public entry point

    /// Create a fresh SwiftDashSDK wallet from a just-generated mnemonic.
    ///
    /// Dispatched to `DispatchQueue.global(qos: .userInitiated)` and returns
    /// to the caller in microseconds. Validation happens on the background
    /// queue; wallet creation hops to `SwiftDashSDKHost` on the main actor.
    ///
    /// Never throws, never crashes; all errors are swallowed into os.log.
    ///
    /// - Parameters:
    ///   - mnemonic: BIP39 phrase. Caller is responsible for it being valid;
    ///     we re-validate via `Mnemonic.validate` defensively before use.
    ///   - pin: User's plaintext PIN. Retained for Obj-C selector stability;
    ///     SwiftDashSDK key material is now mnemonic-only.
    ///   - network: 0 = mainnet, 1 = testnet, 2 = devnet, 3 = regtest.
    @objc(createWalletWithMnemonic:pin:network:)
    static func createWallet(mnemonic: String, pin: String, network: BridgeNetwork) {
        createWallet(mnemonic: mnemonic, pin: pin, network: network) { _ in }
    }

    /// `createWallet(mnemonic:pin:network:)`, reporting the result: `completion`
    /// runs on the main queue with nil once the wallet and its mnemonic are
    /// stored, or with the error that stopped it.
    @objc(createWalletWithMnemonic:pin:network:completion:)
    static func createWallet(
        mnemonic: String,
        pin: String,
        network: BridgeNetwork,
        completion: @escaping (Error?) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = performCreate(
                mnemonic: mnemonic,
                pin: pin,
                network: network,
                isImported: false,
                label: "Created wallet")
            DispatchQueue.main.async {
                clearBackupFlags(ofWalletsWithIdHex: outcome.backedUpWalletIdHexes)
                completion(outcome.error)
            }
        }
    }

    /// Import a SwiftDashSDK wallet from an existing mnemonic (e.g., from
    /// the recover-wallet flow).
    ///
    /// Same threading and error semantics as `createWallet`: dispatched to a
    /// background queue, idempotent, never throws, never crashes.
    ///
    /// - Parameters:
    ///   - mnemonic: BIP39 phrase from the user-provided recovery phrase.
    ///   - pin: User's plaintext PIN. Retained for Obj-C selector stability;
    ///     SwiftDashSDK key material is now mnemonic-only.
    ///   - network: 0 = mainnet, 1 = testnet, 2 = devnet, 3 = regtest.
    @objc(importWalletWithMnemonic:pin:network:)
    static func importWallet(mnemonic: String, pin: String, network: BridgeNetwork) {
        importWallet(mnemonic: mnemonic, pin: pin, network: network) { _ in }
    }

    /// `importWallet(mnemonic:pin:network:)`, reporting the result: `completion`
    /// runs on the main queue with nil once the wallet and its mnemonic are
    /// stored, or with the error that stopped it.
    @objc(importWalletWithMnemonic:pin:network:completion:)
    static func importWallet(
        mnemonic: String,
        pin: String,
        network: BridgeNetwork,
        completion: @escaping (Error?) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = performCreate(
                mnemonic: mnemonic,
                pin: pin,
                network: network,
                isImported: true,
                label: "Imported wallet")
            DispatchQueue.main.async {
                clearBackupFlags(ofWalletsWithIdHex: outcome.backedUpWalletIdHexes)
                completion(outcome.error)
            }
        }
    }

    // MARK: - Background creation body

    /// The actual creation body. Runs on a background `DispatchQueue` and
    /// performs cheap validation before invoking `SwiftDashSDKHost` on the
    /// main actor. The host is the only code allowed to create the managed
    /// wallet and persist the mnemonic under the returned wallet id.
    ///
    /// Shared between `createWallet` (fresh-install) and `importWallet`
    /// (recover-from-recovery-phrase). The two callers differ only in the
    /// `isImported` and `label` values they pass for logging.
    ///
    /// - Returns: `error` is nil on success, otherwise the error that stopped
    ///   creation. `backedUpWalletIdHexes` lists, as lowercase hex wallet ids
    ///   one per provisioned network, the wallets of an import whose backup flag
    ///   the caller clears, on the main queue and before it reports the result.
    ///   It is empty for a new wallet, on failure, and when the ids cannot be
    ///   derived after a successful import (logged, not an error).
    private static func performCreate(
        mnemonic: String,
        pin: String,
        network: BridgeNetwork,
        isImported: Bool,
        label: String
    ) -> (error: Error?, backedUpWalletIdHexes: [String]) {
        let appNetwork: Network
        switch network {
        case .mainnet: appNetwork = .mainnet
        case .testnet: appNetwork = .testnet
        case .devnet: appNetwork = .devnet
        case .regtest: appNetwork = .regtest
        }

        guard !mnemonic.isEmpty else {
            logger.error("\(label, privacy: .public): empty mnemonic — refusing")
            return (CreateError.emptyMnemonic, [])
        }
        guard !pin.isEmpty else {
            logger.error("\(label, privacy: .public): empty PIN — refusing")
            return (CreateError.emptyPin, [])
        }
        guard Mnemonic.validate(mnemonic) else {
            logger.error("\(label, privacy: .public): mnemonic failed BIP39 validation — refusing")
            return (CreateError.invalidMnemonic, [])
        }

        do {
            let walletId = try createWalletOnHost(
                mnemonic: mnemonic,
                network: appNetwork,
                isImported: isImported)

            let walletPrefix = walletId.prefix(4).map { String(format: "%02x", $0) }.joined()
            logger.info("\(label, privacy: .public) completed on \(appNetwork.rawValue, privacy: .public), wallet=\(walletPrefix, privacy: .public)…")

            // Refresh the app-owned runtime now that wallet material is ready.
            SwiftDashSDKWalletRuntime.handleWalletMaterialChanged()
            return (nil, backedUpWalletIdHexes(isImported: isImported, mnemonic: mnemonic, network: appNetwork))
        } catch {
            logger.error("\(label, privacy: .public) threw: \(error)")
            return (error, [])
        }
    }

    private static func createWalletOnHost(
        mnemonic: String,
        network: Network,
        isImported: Bool
    ) throws -> Data {
        guard !Thread.isMainThread else {
            throw CreateError.hostCreateOnMainThread
        }

        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<Data, Error>?

        Task { @MainActor in
            defer { semaphore.signal() }
            do {
                result = .success(try await SwiftDashSDKHost.shared.createOrImportWallet(
                    mnemonic: mnemonic,
                    network: network,
                    isImported: isImported,
                    provisionAcrossSupportedNetworks: true
                ).walletId)
            } catch {
                result = .failure(error)
            }
        }

        semaphore.wait()
        guard let result else {
            throw CreateError.hostCreateDidNotReturn
        }
        return try result.get()
    }

    /// Lowercase hex ids of the wallets a create or import on `network` makes
    /// from this phrase, one per provisioned network.
    static func provisionedWalletIdHexes(mnemonic: String, network: Network) throws -> [String] {
        let ids = try SwiftDashSDKStoredWalletNetworkResolver.walletIds(for: mnemonic)
        return try SwiftDashSDKHost.provisionedNetworks(startingFrom: network).compactMap { provisioned in
            ids[provisioned]?.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// An imported phrase is already backed up: every wallet the import made
    /// from it says so, not only the one on the active network, or the other
    /// network's wallet asks for a backup of the phrase just entered. A new
    /// wallet has none. Derived off the main thread, applied on it, in the hop
    /// that reports the result.
    static func backedUpWalletIdHexes(isImported: Bool, mnemonic: String, network: Network) -> [String] {
        guard isImported else { return [] }
        do {
            return try provisionedWalletIdHexes(mnemonic: mnemonic, network: network)
        } catch {
            DWLogger.log("💾 WALLET-IMPORT :: backup state of the imported wallets not recorded (\(type(of: error)))")
            return []
        }
    }

    @MainActor
    static func clearBackupFlags(ofWalletsWithIdHex hexes: [String]) {
        for hex in hexes {
            DWGlobalOptions.sharedInstance().setWalletNeedsBackup(false, forWalletIdHex: hex)
        }
    }

    private enum CreateError: LocalizedError {
        case hostCreateDidNotReturn
        case hostCreateOnMainThread
        case emptyMnemonic
        case emptyPin
        case invalidMnemonic
    }
}
