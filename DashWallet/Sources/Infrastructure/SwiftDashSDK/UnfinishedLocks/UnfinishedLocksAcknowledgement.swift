//
//  UnfinishedLocksAcknowledgement.swift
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

/// The wallet calls behind the warning about unfinished asset locks.
/// Production is `ManagedPlatformWallet`; the tests substitute a recorder.
protocol UnfinishedLocksSource: AnyObject {
    /// What the wallet holds, read without the network.
    func unfinishedAssetLocks() async throws -> [UnfinishedAssetLock]
    func acknowledgeUnfinishedAssetLock(outPoint: AssetLockBuiltOutPoint) async throws
}

extension ManagedPlatformWallet: UnfinishedLocksSource {}

/// Records the user's "Pay anyway" for the locks a refusal named. The SDK
/// takes it only for a lock a refusal has named, and holds it in memory until
/// the wallet is loaded again: nothing is stored or sent.
enum UnfinishedLocksAcknowledgement {
    /// A lock the user was shown as unfinished has been used since. They agreed
    /// to pay beside a payment that may still go through, not to repeat one
    /// that probably has.
    struct EarlierPaymentUsed: LocalizedError, Equatable {
        var errorDescription: String? {
            String(
                localized: "An earlier payment is no longer unfinished and may have gone through. Check your identity before you pay again.",
                comment: "Unfinished earlier payment warning: message after 'Pay anyway' when the earlier payment changed meanwhile, so nothing was paid. Identity = the user's identity on Dash Platform.")
        }
    }

    /// Acknowledges `outPoints` one after the other and throws at the first
    /// one that stops the payment.
    ///
    /// A lock the wallet no longer tracks, or that no refusal has named since
    /// it was built, leaves nothing to agree to: the others follow, and the
    /// SDK refuses the new payment again if it has to. It does not refuse for
    /// a used lock, so that one throws `EarlierPaymentUsed`, unless the warning
    /// had already shown it as finished (`shownAsFinished`). Any other error
    /// stops too: the new payment would only be refused again.
    static func acknowledge(
        _ outPoints: [AssetLockBuiltOutPoint],
        shownAsFinished: Set<AssetLockBuiltOutPoint>,
        on source: UnfinishedLocksSource
    ) async throws {
        for outPoint in outPoints {
            do {
                try await source.acknowledgeUnfinishedAssetLock(outPoint: outPoint)
            } catch PlatformWalletError.assetLockNotTracked {
                continue
            } catch PlatformWalletError.assetLockAlreadyConsumed {
                guard shownAsFinished.contains(outPoint) else { throw EarlierPaymentUsed() }
            }
        }
    }
}
