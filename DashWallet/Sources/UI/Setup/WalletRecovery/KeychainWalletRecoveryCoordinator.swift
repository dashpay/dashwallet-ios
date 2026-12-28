//
//  KeychainWalletRecoveryCoordinator.swift
//  DashWallet
//
//  Post-reinstall "Wallets found on this device" prompt. SDK Keychain entries
//  survive app reinstall, so this coordinator inventories every stored SDK seed
//  before allowing onboarding to keep them or explicitly delete all wallet data.
//

import Foundation
import SwiftDashSDK
import UIKit

@objc(DWWalletDeleteAllConfirmationCoordinator)
final class WalletDeleteAllConfirmationCoordinator: NSObject {
    /// Presents the lock-screen warning before the support-assisted wipe flow.
    /// Copy is intentionally count-free because the destructive operation also
    /// removes legacy DashSync seeds that are not necessarily present in the
    /// SDK inventory. Deletion remains gated by the support acknowledgement.
    @objc(presentFrom:cancelHandler:deleteAllHandler:)
    static func present(
        from host: UIViewController,
        cancelHandler: @escaping () -> Void,
        deleteAllHandler: @escaping () -> Void
    ) {
        let alert = UIAlertController(
            title: String(localized: "Delete All Wallets?", comment: "App launch › wallets found on this device: confirmation alert title before every stored wallet is deleted."),
            message: String(
                localized: "This permanently removes all wallets, private keys, and recovery phrases stored by this app on this device. They can only be restored from backups. This cannot be undone.",
                comment: "App launch › wallets found on this device: message of the 'Delete All Wallets?' confirmation alert."),
            preferredStyle: .alert)
        alert.addAction(
            UIAlertAction(
                title: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."),
                style: .cancel,
                handler: { _ in cancelHandler() }))
        alert.addAction(
            UIAlertAction(
                title: String(localized: "Delete All",
                    comment: "Alert about wallets stored on this device: destructive button, a verb phrase: delete every wallet stored on this device."),
                style: .destructive,
                handler: { _ in deleteAllHandler() }))
        host.present(alert, animated: true)
    }
}

@objc(DWKeychainWalletRecoveryCoordinator)
final class KeychainWalletRecoveryCoordinator: NSObject {
    private static let logger = AppLogger(category: "keychain-wallet-recovery")

    /// `true` = keep the stored wallets (or none exist), `false` = continue to
    /// the support-phrase gate. This coordinator never deletes wallets itself.
    @objc(presentReinstallKeepOrDeleteChoiceFrom:completion:)
    static func presentReinstallKeepOrDeleteChoice(
        from host: UIViewController,
        completion: @escaping (Bool) -> Void
    ) {
        do {
            let entries = try SwiftDashSDKHost.strictlyPersistedMnemonics()
            guard SwiftDashSDKHost.distinctWalletCount(in: entries) > 0 else {
                completion(true)
                return
            }
            let storedNetworks = try SwiftDashSDKHost.persistedSDKWalletNetworks(in: entries)
            presentPrimaryAlert(
                from: host,
                storedNetworks: storedNetworks,
                completion: completion)
        } catch {
            Self.logger.error("Stored wallet inventory read failed: \(error)")
            presentInventoryReadFailure(from: host, completion: completion)
        }
    }

    private static func presentPrimaryAlert(
        from host: UIViewController,
        storedNetworks: Set<Network>,
        completion: @escaping (Bool) -> Void
    ) {
        let alert = UIAlertController(
            title: String(localized: "Wallets found on this device",
                comment: "App launch: alert title after the app was reinstalled and wallet data from the previous installation was found."),
            message: String(
                localized: "Wallet data from a previous installation is still stored on this device. Keep using these wallets, or delete all wallet data and start fresh? Make sure every recovery phrase is backed up before deleting.",
                comment: "App launch: message of the 'Wallets found on this device' alert after the app was reinstalled."),
            preferredStyle: .alert)

        alert.addAction(
            UIAlertAction(
                title: String(localized: "Delete All",
                    comment: "Alert about wallets stored on this device: destructive button, a verb phrase: delete every wallet stored on this device."),
                style: .destructive,
                handler: { _ in
                    WalletDeleteAllConfirmationCoordinator.present(
                        from: host,
                        cancelHandler: {
                            presentPrimaryAlert(
                                from: host,
                                storedNetworks: storedNetworks,
                                completion: completion)
                        },
                        deleteAllHandler: { completion(false) })
                }))

        alert.addAction(
            UIAlertAction(
                title: String(localized: "Keep Wallets",
                    comment: "App launch › wallets found on this device: alert button, a verb phrase: keep the stored wallets and do not delete them."),
                style: .default,
                handler: { _ in
                    keepWallets(
                        storedNetworks: storedNetworks,
                        completion: completion)
                }))

        host.present(alert, animated: true)
    }

    private static func keepWallets(
        storedNetworks: Set<Network>,
        completion: @escaping (Bool) -> Void
    ) {
        guard storedNetworks.count == 1, let network = storedNetworks.first else {
            completion(true)
            return
        }

        Task { @MainActor in
            let kind: WalletEnvironment.NetworkKind
            switch network {
            case .mainnet: kind = .mainnet
            case .testnet: kind = .testnet
            case .devnet: kind = .devnet
            case .regtest:
                // No regtest wallet can be stored; keep the current network.
                completion(true)
                return
            }
            if !WalletEnvironment.switchToNetwork(kind) {
                // Reachable in a shipping build holding devnet-only material:
                // the switch is refused, so "Keep Wallets" keeps the material
                // on the device but lands the user on onboarding rather than
                // that wallet. Nothing here can improve on that — the build has
                // no way to select the network — but the refusal must not be
                // silent when someone reads the logs of that dead end.
                Self.logger.error(
                    "keepWallets: refused switch to \(String(describing: kind), privacy: .public); stored material is not selectable in this build")
            }
            completion(true)
        }
    }

    private static func presentInventoryReadFailure(
        from host: UIViewController,
        completion: @escaping (Bool) -> Void
    ) {
        let alert = UIAlertController(
            title: String(localized: "Couldn’t Read Wallets", comment: "App launch › wallets found on this device: alert title when the stored wallets could not be read."),
            message: String(
                localized: "The wallets stored on this device could not be verified. Nothing was deleted. Please try again.",
                comment: "Delete all wallets: alert message when the stored wallets could not be checked, so nothing was deleted."),
            preferredStyle: .alert)

        alert.addAction(
            UIAlertAction(
                title: String(localized: "Keep Wallets",
                    comment: "App launch › wallets found on this device: alert button, a verb phrase: keep the stored wallets and do not delete them."),
                style: .cancel,
                handler: { _ in completion(true) }))

        alert.addAction(
            UIAlertAction(
                title: String(localized: "Retry", comment: "Button, a verb: try the failed action again."),
                style: .default,
                handler: { _ in
                    presentReinstallKeepOrDeleteChoice(
                        from: host,
                        completion: completion)
                }))

        host.present(alert, animated: true)
    }
}
