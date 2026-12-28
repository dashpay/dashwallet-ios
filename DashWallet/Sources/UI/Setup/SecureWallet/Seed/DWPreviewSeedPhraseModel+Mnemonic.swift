//
//  DWPreviewSeedPhraseModel+Mnemonic.swift
//  DashWallet
//
//  Co-located Swift extension bridging Obj-C `DWPreviewSeedPhraseModel`
//  to SwiftDashSDK's `Mnemonic.generate(wordCount:)` (fresh-install
//  entropy source) and `WalletStorage.retrieveMnemonic(for:)`
//  (Settings → View Recovery Phrase read path). Replaces the standalone
//  `DWSwiftDashSDKMnemonicGenerator` and `DWSwiftDashSDKMnemonicReader`
//  adapters.
//

import Foundation
import SwiftDashSDK

extension DWPreviewSeedPhraseModel {
    private static let mnemonicLogger = AppLogger(category: "swift-sdk-migration.preview-seed-phrase-model")

    /// Generate a BIP-39 mnemonic of `newWalletWordCount` words (12 or 24,
    /// per the user's pick; anything else falls back to the 12-word default)
    /// via SwiftDashSDK's Rust FFI. Persistence is deferred to the async
    /// `SwiftDashSDKHost.createOrImportWallet` path; see
    /// `getOrCreateNewWallet`'s call site for the surrounding flow.
    @objc(generateAndStoreMnemonic)
    func generateAndStoreMnemonic() -> String? {
        let length = RecoveryPhraseLength(rawValue: Int(newWalletWordCount)) ?? .default
        do {
            let mnemonic = try Mnemonic.generate(wordCount: length.wordCount)
            Self.mnemonicLogger.info("generated \(length.rawValue, privacy: .public)-word mnemonic")
            return mnemonic
        } catch {
            Self.mnemonicLogger.error("generateAndStoreMnemonic failed: \(error)")
            return nil
        }
    }

    /// Read the ACTIVE wallet's mnemonic from SwiftDashSDK's `WalletStorage`,
    /// resolved via the per-network active-wallet registry
    /// (`WalletEnvironment.activeWalletId`, seeded on wallet create/start/
    /// switch). Falls back to the sole stored wallet only when no active wallet
    /// is registered (pre-registry installs). Returns nil if no mnemonic is
    /// stored yet (migration deferred, async creation in flight) — or if the
    /// registered wallet's phrase is not stored, or nothing is registered and
    /// several wallets exist: showing ANOTHER wallet's phrase would have the
    /// user back up the wrong words, so an empty screen is the safer failure.
    @objc(readStoredMnemonic)
    func readStoredMnemonic() -> String? {
        do {
            let storage = WalletStorage()
            guard let walletId = Self.activeWalletId(among: try storage.listWalletIdsWithMnemonic()) else {
                return nil
            }
            return try storage.retrieveMnemonic(for: walletId)
        } catch {
            Self.mnemonicLogger.error("readStoredMnemonic failed: \(error)")
            return nil
        }
    }

    enum ActiveMnemonicError: Error {
        /// No stored phrase belongs to the active wallet.
        case walletNotResolvable
        /// The stored phrase is not a valid BIP-39 phrase.
        case invalidMnemonic
    }

    /// The active wallet's phrase, for backing it up: resolved like
    /// `readStoredMnemonic`, read with the strict host read and checked as a
    /// BIP-39 phrase. Throws rather than return anything the user could
    /// mistake for their phrase.
    static func activeWalletMnemonic() throws -> String {
        guard let walletId = activeWalletId(among: try SwiftDashSDKHost.persistedWalletIds()) else {
            mnemonicLogger.error("activeWalletMnemonic: active wallet not resolvable")
            throw ActiveMnemonicError.walletNotResolvable
        }
        let mnemonic = Mnemonic.normalizePhrase(try SwiftDashSDKHost.strictlyPersistedMnemonic(for: walletId))
        guard Mnemonic.validate(mnemonic) else {
            mnemonicLogger.error("activeWalletMnemonic: stored phrase failed BIP39 validation")
            throw ActiveMnemonicError.invalidMnemonic
        }
        return mnemonic
    }

    /// The active wallet among `walletIds`, resolved via the per-network
    /// active-wallet registry, or the sole one on pre-registry installs. Nil
    /// when the registered wallet's phrase is not stored, or when nothing is
    /// registered and several wallets exist: showing ANOTHER wallet's phrase
    /// would have the user back up the wrong words.
    private static func activeWalletId(among walletIds: [Data]) -> Data? {
        let activeId = WalletEnvironment.activeWalletId(for: WalletEnvironment.networkKind)
        let resolved = resolveActiveWalletId(registered: activeId, among: walletIds)
        if resolved == nil {
            mnemonicLogger.error("active wallet not resolvable among \(walletIds.count, privacy: .public) stored mnemonic(s), registered: \(activeId != nil, privacy: .public)")
        }
        return resolved
    }

    /// A registered active wallet counts only if its own phrase is stored. The
    /// sole stored wallet stands in only when nothing is registered, as on an
    /// install from before the registry: with an id registered, a lone stored
    /// phrase belongs to another wallet (or network), and backing it up would
    /// clear the reminder of a wallet whose words were never shown.
    static func resolveActiveWalletId(registered: Data?, among walletIds: [Data]) -> Data? {
        if let registered {
            return walletIds.contains(registered) ? registered : nil
        }
        return walletIds.count == 1 ? walletIds.first : nil
    }
}
