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
/// Both are compared in credits, the unit the fee is charged in, with no rounding of either; the fee is shown in
/// credits too, exactly, as every figure of a contact payment (MO-1240 AC-1).
enum ContactPaymentMinimum {
    /// Whether `amountCredits` is more than `feeCredits`.
    static func passes(amountCredits: UInt64, feeCredits: UInt64) -> Bool {
        amountCredits > feeCredits
    }

    /// Send's refusal, before any PIN: the amount is not more than the smallest transfer fee the network charges
    /// now, so no plan could make it pass.
    static func refusalOnSend(smallestFeeCredits: UInt64, to name: String) -> String {
        let fee = PlatformCreditsFormatter.numberString(smallestFeeCredits)
        // swiftlint:disable line_length
        return String(localized: "A private payment to \(name) must be more than its transfer fee, which is at least \(fee) DASH.",
                      comment: "Send › Enter amount of a private payment to a username: error, the amount is not more than the smallest transfer fee. First %@ = the recipient's name, second %@ = that fee, a number of Dash.")
        // swiftlint:enable line_length
    }

    /// Continue's refusal, after the plan: the amount is not more than the fee the plan names.
    static func refusalAfterPlan(feeCredits: UInt64, to name: String) -> String {
        let fee = PlatformCreditsFormatter.numberString(feeCredits)
        // swiftlint:disable line_length
        return String(localized: "A private payment to \(name) must be more than its transfer fee of \(fee) DASH.",
                      comment: "Send › Enter amount of a private payment to a username: error after Continue, the amount is not more than this payment's transfer fee. First %@ = the recipient's name, second %@ = that fee, a number of Dash.")
        // swiftlint:enable line_length
    }
}
