//
//  InMemoryWalletStorage.swift
//  DashWalletTests
//

import Foundation
@testable import SwiftDashSDK

/// In-memory `WalletStorage`, so an SDK resolver given it never touches the
/// app's Keychain and a stopped test leaves no phrase behind.
final class InMemoryWalletStorage: WalletStorage {
    private var mnemonics: [Data: Data] = [:]

    override func storeMnemonic(_ mnemonic: String, for walletId: Data) throws {
        mnemonics[walletId] = Data(mnemonic.utf8)
    }

    override func retrieveMnemonicUTF8Bytes(for walletId: Data) throws -> Data {
        guard let data = mnemonics[walletId], !data.isEmpty else { throw WalletStorageError.mnemonicNotFound }
        return data
    }

    override func deleteMnemonic(for walletId: Data) throws {
        mnemonics[walletId] = nil
    }

    override func retrievePassphraseUTF8Bytes(for walletId: Data) throws -> Data? { nil }

    override func mnemonicAvailability(for walletId: Data) -> MnemonicAvailability {
        mnemonics[walletId] != nil ? .present : .absent
    }
}
