//
//  UnfinishedLocksRefusal.swift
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

/// A registration or an identity top-up from Core the SDK refused because
/// earlier asset locks of the wallet for the same purpose are unfinished
/// (`PlatformWalletError.unfinishedAssetLocks`, code 132). The SDK refuses
/// before it builds anything, so this call sent nothing. The earlier payment
/// may still go through.
struct UnfinishedLocksRefusal: Equatable {
    /// What the refused payment was for.
    enum Payment: Equatable {
        case registration
        case topUp(identityId: Data)
    }

    let payment: Payment
    /// The wallet the payment was refused on: it holds the locks.
    let walletId: Data
    /// Every lock that stands against the payment, in the SDK's order.
    let outPoints: [AssetLockBuiltOutPoint]

    /// Whether `error` is that refusal, directly or in a coordinator's
    /// wrapper. Read by the case and never by the class the SDK gives it: a
    /// refused top-up names the earlier lock as held (`.lockHeld`), and that
    /// lock is not this payment's.
    static func isRefusal(_ error: Error) -> Bool {
        guard case PlatformWalletError.unfinishedAssetLocks = AssetLockInputLimit.innermost(error) else { return false }
        return true
    }

    /// The refusal `error` carries for `payment` on `walletId`; nil for any
    /// other error, and when an outpoint it names cannot be read: the locks
    /// are acknowledged all or none.
    static func refusal(in error: Error, payment: Payment, walletId: Data) -> UnfinishedLocksRefusal? {
        guard case PlatformWalletError.unfinishedAssetLocks(let named, _) = AssetLockInputLimit.innermost(error)
        else { return nil }
        let outPoints = named.compactMap(AssetLockBuiltOutPoint.init(outPointHex:))
        guard !named.isEmpty, outPoints.count == named.count else { return nil }
        return UnfinishedLocksRefusal(payment: payment, walletId: walletId, outPoints: outPoints)
    }
}

/// A payment that ended in `refusal`, thrown on where the SDK's error alone
/// would lose what the payment was for.
struct UnfinishedLocksRefused: Error {
    let refusal: UnfinishedLocksRefusal
}
