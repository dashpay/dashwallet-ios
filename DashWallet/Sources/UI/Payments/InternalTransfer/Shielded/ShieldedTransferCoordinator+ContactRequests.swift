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

/// Contact requests that go through a key exchange. They are paid from the
/// Shielded notes as a transfer is, and their screens have no transfer phases:
/// the caller reads the outcome from the result or from the SDK's error
/// (`ContactActionOutcome.of`).
extension ShieldedTransferCoordinator {
    /// Sends a first contact request from `sender`, one of the wallet's
    /// identities, to `recipient`, paid from the notes of Shielded account 0.
    /// The PIN was asked for already. `timing` is the warm-up begun before it.
    ///
    /// Throws `CoordinatorError` for what is refused before the SDK is called,
    /// and the SDK's own error otherwise.
    static func sendKeyExchangeContactRequest(
        on manager: PlatformWalletManager,
        walletId: Data,
        sender: Data,
        recipient: Data,
        poolNoteCount: UInt64?,
        timing: ShieldedProofTiming
    ) async throws -> KeyExchangeRequestOutcome {
        if let refusal = poolSizeRefusal(poolNoteCount: poolNoteCount) { throw refusal }
        // A failure can have spent or reserved notes too.
        defer { PlatformAddressSyncCoordinator.shared.refreshShieldedBalanceAfterSpend(using: manager) }
        return try await timing.measure {
            try await manager.sendKeyExchangeContactRequest(
                walletId: walletId,
                // Per-operation Orchard spend authority; the SDK holds it for the call.
                resolver: MnemonicResolver(),
                secretStore: KeyExchangeSecretStore(),
                account: 0,
                senderIdentityId: sender,
                recipientIdentityId: recipient,
                intent: .first,
                accountLabel: nil)
        }
    }

    /// Accepts `request` with a request back through a key exchange, paid as
    /// `sendKeyExchangeContactRequest` pays for one, and throws as it does.
    ///
    /// An answer the wallet sent before is taken for this one and nothing is
    /// paid. The SDK does not say which of the two it was.
    static func answerThroughKeyExchange(
        _ request: ContactRequest,
        on manager: PlatformWalletManager,
        walletId: Data,
        poolNoteCount: UInt64?,
        timing: ShieldedProofTiming
    ) async throws {
        if let refusal = poolSizeRefusal(poolNoteCount: poolNoteCount) { throw refusal }
        // A failure can have spent or reserved notes too.
        defer { PlatformAddressSyncCoordinator.shared.refreshShieldedBalanceAfterSpend(using: manager) }
        _ = try await timing.measure {
            try await manager.acceptContactRequestThroughKeyExchange(
                walletId: walletId,
                resolver: MnemonicResolver(),
                secretStore: KeyExchangeSecretStore(),
                account: 0,
                request: request)
        }
    }
}
