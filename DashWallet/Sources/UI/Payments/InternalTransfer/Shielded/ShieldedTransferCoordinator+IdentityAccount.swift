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

/// How a move of the identity's private balance to the wallet's Shielded balance ended.
enum IdentityShieldedMoveOutcome: Equatable {
    case sent
    /// The user closed the PIN prompt.
    case cancelled
    /// The account's notes are no longer the ones the plan was made for. Nothing was sent.
    case planChanged
    /// It may have gone out: it is not offered again. The text says why.
    case mayHaveBeenSent(String)
    /// Nothing was sent, for the reason in the text.
    case notSent(String, maySendAgain: Bool)
}

/// The move of everything an identity's own shielded account can send to the
/// wallet's Shielded balance (account 0): a transfer inside the pool, whose fee
/// the account pays. The sheet that offers it has no transfer phases, so these
/// take what they need and answer with the outcome.
extension ShieldedTransferCoordinator {
    /// Prices the move of all that `account` can send now. Nothing is reserved or sent.
    static func planIdentityAccountMove(
        account: UInt32, on sdk: ShieldedPoolSpending, walletId: Data
    ) async throws -> ShieldedSpendPlan {
        try await sdk.shieldedPlanSpend(
            walletId: walletId, account: account, kind: .transfer, amount: .sweepAll, coreFeePerByte: nil)
    }

    /// Asks for the PIN and runs exactly `plan` from `account` to `recipientRaw43`.
    ///
    /// An earlier spend of the account that is still confirming (`earlierSpend`)
    /// stops it before the PIN. `timing` is the prover's warm-up begun before
    /// this call. The pool may be small: the network asks for a minimum only of
    /// spends that leave it.
    static func performIdentityAccountMove(
        account: UInt32,
        plan: ShieldedSpendPlan,
        on sdk: ShieldedPoolSpending,
        walletId: Data,
        recipientRaw43: Data,
        earlierSpend: ShieldedSpendWaiting,
        timing: ShieldedProofTiming,
        authorize: () async throws -> Void
    ) async -> IdentityShieldedMoveOutcome {
        switch earlierSpend {
        case .clear:
            break
        case .waiting:
            return .notSent(CoordinatorError.shieldedSweepWaiting(nil).localizedDescription, maySendAgain: true)
        case .unknown:
            return .notSent(CoordinatorError.shieldedPoolFeeUnavailable.localizedDescription, maySendAgain: true)
        }

        do {
            try await authorize()
        } catch DWIdentityAuthorizer.AuthError.cancelled {
            return .cancelled
        } catch {
            return .notSent(CoordinatorError.authFailed.localizedDescription, maySendAgain: true)
        }

        do {
            try await timing.measure {
                try await ShieldedPoolSpend.run(
                    on: sdk, walletId: walletId, account: account, plan: plan,
                    recipient: .shielded(raw43: recipientRaw43))
            }
            return .sent
        } catch {
            return identityAccountMoveOutcome(of: error)
        }
    }

    /// The outcome of a move whose spend call threw `error`.
    static func identityAccountMoveOutcome(of error: Error) -> IdentityShieldedMoveOutcome {
        if case PlatformWalletError.shieldedPlanChanged = error { return .planChanged }
        if let code = PlatformRefusal.codeBehindUnconfirmedSpend(error) {
            return .mayHaveBeenSent(PlatformRefusal.heldSpendMessage(code: code))
        }
        guard failureProvesNothingSent(error, spendCalled: true, lockHeld: false, proven: nil) else {
            return .mayHaveBeenSent(PossibleSendText.message)
        }
        return .notSent(
            failureMessage(for: error, sentNothing: true),
            maySendAgain: failureAllowsSendingAgain(
                error, spendCalled: true, lockHeld: false, proven: nil, retryable: nil))
    }
}
