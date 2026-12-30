//
//  InMemoryWalletStorage.swift
//  DashWalletTests
//

import Foundation
@testable import SwiftDashSDK

/// `WalletStorage` whose mnemonic is held in memory: storing, reading,
/// deleting it and its availability never touch the app's Keychain, so a
/// stopped test leaves no phrase behind. Wallets with a passphrase are not
/// supported: storing one throws, and no passphrase is ever returned. Phrases
/// the host holds (`holdMnemonic`) are ignored. The other members (metadata,
/// stamps, wallet listing) are not overridden and still use the Keychain.
final class InMemoryWalletStorage: WalletStorage {
    struct PassphraseNotSupported: Error {}

    private var mnemonics: [Data: Data] = [:]

    override func storeMnemonic(_ mnemonic: String, for walletId: Data) throws {
        mnemonics[walletId] = Data(mnemonic.utf8)
    }

    override func storeMnemonic(_ mnemonic: String, passphrase: String, for walletId: Data) throws {
        guard passphrase.isEmpty else { throw PassphraseNotSupported() }
        try storeMnemonic(mnemonic, for: walletId)
    }

    override func retrieveMnemonicUTF8Bytes(for walletId: Data) throws -> Data {
        guard let data = mnemonics[walletId], !data.isEmpty else { throw WalletStorageError.mnemonicNotFound }
        return data
    }

    override func deleteMnemonic(for walletId: Data) throws {
        mnemonics[walletId] = nil
    }

    override func retrievePassphraseUTF8Bytes(for walletId: Data) throws -> Data? { nil }

    override func deletePassphrase(for walletId: Data) throws {}

    override func mnemonicAvailability(for walletId: Data) -> MnemonicAvailability {
        mnemonics[walletId] != nil ? .present : .absent
    }
}
