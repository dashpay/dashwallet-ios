//
//  ShieldedHeldAmount.swift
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

/// What the screens that show the Shielded balance say about the credits a
/// payment in progress holds. They are not part of the balance.
enum ShieldedHeldAmount {
    /// nil when nothing is held, or less than one duff.
    static func text(heldCredits: UInt64) -> String? {
        let duffs = heldCredits / PlatformCreditsFormatter.creditsPerDuff
        guard duffs > 0 else { return nil }
        return String(
            localized: "\(duffs.formattedDashAmountWithoutCurrencySymbol) DASH held by a payment in progress",
            comment: "Home, Internal transfer and Sync Info: note under the Shielded balance. The amount is not in the balance and cannot be spent until the payment settles. %@ = the held amount, a number of Dash. Held = kept back, a past participle.")
    }
}
