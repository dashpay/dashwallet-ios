//
//  InMemoryWalletStorage.swift
//  DashWalletTests
//

import Foundation
@testable import SwiftDashSDK

/// `WalletStorage` whose mnemonic and passphrase are held in memory: storing,
/// reading, deleting them and their availability never touch the app's
/// Keychain, so a stopped test leaves no phrase behind. Phrases the host holds
/// (`holdMnemonic`) are ignored. The other members (metadata, stamps, wallet
/// listing) are not overridden and still use the Keychain.
final class InMemoryWalletStorage: WalletStorage {
    private var mnemonics: [Data: Data] = [:]
    private var passphrases: [Data: Data] = [:]

    override func storeMnemonic(_ mnemonic: String, for walletId: Data) throws {
        mnemonics[walletId] = Data(mnemonic.utf8)
    }

    override func storeMnemonic(_ mnemonic: String, passphrase: String, for walletId: Data) throws {
        mnemonics[walletId] = Data(mnemonic.utf8)
        passphrases[walletId] = passphrase.isEmpty ? nil : Data(passphrase.utf8)
    }

    override func retrieveMnemonicUTF8Bytes(for walletId: Data) throws -> Data {
        guard let data = mnemonics[walletId], !data.isEmpty else { throw WalletStorageError.mnemonicNotFound }
        return data
    }

    override func deleteMnemonic(for walletId: Data) throws {
        mnemonics[walletId] = nil
    }

    override func retrievePassphraseUTF8Bytes(for walletId: Data) throws -> Data? { passphrases[walletId] }

    override func deletePassphrase(for walletId: Data) throws {
        passphrases[walletId] = nil
    }

    override func mnemonicAvailability(for walletId: Data) -> MnemonicAvailability {
        mnemonics[walletId] != nil ? .present : .absent
    }
}
