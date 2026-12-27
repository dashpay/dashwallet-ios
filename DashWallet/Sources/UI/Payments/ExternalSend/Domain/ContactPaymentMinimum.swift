//
//  Created by Roman Chornyi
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

/// The minimum of a contact payment (ADR-0006 of pay-contact-shielded): it is always more than its own transfer fee.
/// Both are compared in credits, the unit the fee is charged in, with no rounding of either; the fee is shown
/// rounded up to a whole duff, the smallest amount Send lets the payer enter, so every amount the payer can enter
/// above the fee shown passes.
enum ContactPaymentMinimum {
    private static let creditsPerDuff: UInt64 = 1000

    /// Whether `amountCredits` is more than `feeCredits`.
    static func passes(amountCredits: UInt64, feeCredits: UInt64) -> Bool {
        amountCredits > feeCredits
    }

    /// `feeCredits` in whole duffs, rounded up.
    static func shownFeeDuffs(feeCredits: UInt64) -> UInt64 {
        let (duffs, rest) = feeCredits.quotientAndRemainder(dividingBy: creditsPerDuff)
        return rest == 0 ? duffs : duffs + 1
    }

    /// Send's refusal, before any PIN: the amount is not more than the smallest transfer fee the network charges
    /// now, so no plan could make it pass.
    static func refusalOnSend(smallestFeeCredits: UInt64) -> String {
        let fee = shownFeeDuffs(feeCredits: smallestFeeCredits).formattedDashAmountWithoutCurrencySymbol
        // swiftlint:disable:next line_length
        return String(localized: "A private payment to a contact must be more than its transfer fee, which is at least \(fee) DASH.",
                      comment: "Send › Enter amount of a private payment to a contact: error, the amount is not more than the smallest transfer fee. %@ = that fee, a number of Dash.")
    }

    /// Continue's refusal, after the plan: the amount is not more than the fee the plan names.
    static func refusalAfterPlan(feeCredits: UInt64) -> String {
        let fee = shownFeeDuffs(feeCredits: feeCredits).formattedDashAmountWithoutCurrencySymbol
        return String(localized: "A private payment to a contact must be more than its transfer fee of \(fee) DASH.",
                      comment: "Send › Enter amount of a private payment to a contact: error after Continue, the amount is not more than this payment's transfer fee. %@ = that fee, a number of Dash.")
    }
}
