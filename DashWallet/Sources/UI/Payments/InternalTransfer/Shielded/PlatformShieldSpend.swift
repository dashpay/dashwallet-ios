//
//  PlatformShieldSpend.swift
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

/// The SDK calls that move Platform credits into a shielded pool, spending
/// from the wallet's classical and post-quantum Platform addresses. The SDK
/// chooses the inputs; a seam, so a test can see which call a move makes.
@MainActor
protocol PlatformShielding {
    func shieldedShieldWithP2pqkh(
        walletId: Data, shieldedAccount: UInt32, paymentAccount: UInt32,
        amount: UInt64, maxFeeCredits: UInt64?, addressSigner: KeychainSigner, storage: WalletStorage) async throws

    func shieldedShieldToRecipientWithP2pqkh(
        walletId: Data, shieldedAccount: UInt32, paymentAccount: UInt32, recipientRaw43: Data,
        amount: UInt64, memo: String?, maxFeeCredits: UInt64?,
        addressSigner: KeychainSigner, storage: WalletStorage) async throws
}

extension PlatformWalletManager: PlatformShielding {}

/// Platform → Shielded, into the wallet's own pool or someone else's.
@MainActor
enum PlatformShieldSpend {
    /// Shields exactly `amountCredits`. `recipientRaw43` nil = the wallet's
    /// own pool; otherwise the raw 43-byte Orchard address the note goes to.
    ///
    /// `maxFeeCredits` is the most the shield may keep for its fee. The SDK
    /// chooses the inputs when the shield runs; one that would keep more throws
    /// `PlatformWalletError.addressFeeAboveLimit` before anything is signed or
    /// sent.
    ///
    /// Pays from account 0, the only Platform payment account a wallet is
    /// created with (`createDefaultAccounts`).
    ///
    /// The SDK reads the mnemonic for post-quantum inputs only when an address
    /// of that type holds proven credits; `signer` may read it for classical
    /// ones on its own. Balances of the spent addresses are not written back:
    /// sync the Platform addresses after it.
    static func run(
        on sdk: PlatformShielding,
        walletId: Data,
        amountCredits: UInt64,
        maxFeeCredits: UInt64,
        recipientRaw43: Data?,
        signer: KeychainSigner
    ) async throws {
        if let recipientRaw43 {
            try await sdk.shieldedShieldToRecipientWithP2pqkh(
                walletId: walletId, shieldedAccount: 0, paymentAccount: 0,
                recipientRaw43: recipientRaw43, amount: amountCredits, memo: nil,
                maxFeeCredits: maxFeeCredits, addressSigner: signer, storage: WalletStorage())
        } else {
            try await sdk.shieldedShieldWithP2pqkh(
                walletId: walletId, shieldedAccount: 0, paymentAccount: 0,
                amount: amountCredits, maxFeeCredits: maxFeeCredits,
                addressSigner: signer, storage: WalletStorage())
        }
    }
}
