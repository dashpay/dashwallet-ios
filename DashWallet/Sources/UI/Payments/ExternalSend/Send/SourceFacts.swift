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

/// What Send knows about the source it pays from. One source operation owns it: a source change replaces it whole,
/// so nothing read for an earlier source lands on a later one, and a value that could not be read stays unknown.
struct SourceFacts: Equatable {
    enum Balance: Equatable {
        case loading
        /// The balance could not be read: it is neither 0 nor too little.
        case unknown
        /// In the source's own unit: credits for an Identity, duffs otherwise.
        case known(UInt64)
    }

    /// The route's fee estimate, in the source's own unit.
    enum Fee: Equatable {
        case pending
        case known(UInt64)
        case failed
        /// No fee for the amount: the route's fee is the SDK preflight's answer for an exact amount
        /// (`SendRoute.isDecidedBySDKPreflight`), and no amount is entered yet or the SDK refused it.
        case noAmount
    }

    /// Whether the route's funding step can pay the amount (`SendMaxPlanning.canFund`).
    enum Funding: Equatable {
        case pending
        case ok
        case refused
        /// Platform to Core: the SDK refused this amount; its reason and range say why, and the refusal may be
        /// temporary (a balance read that failed is reported the same way).
        case refusedBySDK(PlatformWithdrawalAmountCheck)
        /// What the funding step draws on could not be read.
        case unknown
        /// A Shielded amount waits for an earlier spend still confirming: Send says so, and Continue plans again.
        case waitsForEarlierPayment

        init(_ check: SendFundingCheck) {
            switch check {
            case .notChecked, .fundable: self = .ok
            case .notFundable, .aboveShieldedCeiling: self = .refused
            case .withdrawal(let answer): self = answer.canWithdraw ? .ok : .refusedBySDK(answer)
            case .unknown: self = .unknown
            case .earlierPaymentPending: self = .waitsForEarlierPayment
            }
        }
    }

    /// The amount is the route's Max: being planned after a Max tap, being planned again for a new source or balance
    /// (the amount already was a Max), planned, with the Shielded sweep plan's exact credits and its fee for the notes
    /// it spends, or a Max that could not be planned again: the amount on screen is an earlier Max, which is not sent
    /// until a new plan lands or the amount is edited.
    enum Max: Equatable {
        case planning
        case replanning
        case planned(sweepCredits: UInt64?, sweepFeeCredits: UInt64? = nil)
        case unplanned
    }

    let source: SendSource
    /// nil while no source is picked yet.
    let route: SendRoute?
    var balance: Balance = .loading
    var fee: Fee = .pending
    var funding: Funding = .pending
    /// nil while the amount is typed.
    var max: Max?
    /// Confirm refused the typed amount on its binding fee, which can be above Send's estimate. Holds until the
    /// amount or the source changes.
    var confirmRefusedAmount = false
    /// The reason shown under a typed amount Confirm refused: the reason of a refusal other than the balance
    /// (`confirmRefusedAmount` is then false), or, for a Shielded source, any reason the SDK's plan gave, the balance
    /// included; nil when there is none.
    var confirmRefusalReason: String?
    /// The refusal behind `confirmRefusalReason` is an earlier payment still pending: while it shows, a funding check
    /// that cannot be read (the ceiling waits for that payment too) is not the fee failure; Continue plans again.
    var confirmRefusalWaits = false
    /// The funding step refused the amount as above the most one Shielded transition can carry (credits).
    var aboveShieldedCeiling: UInt64?
    /// The Max (`max`, the request's own intent: a first tap or a re-plan) waits for the chain to sync before it is
    /// planned (`SendAmountViewModel.replanMax`), which the sync then plans. A new source read clears it; an edit
    /// leaves it but drops the Max, which the sync then skips (it plans only while `max` is set).
    var awaitsSync = false

    var knownBalance: UInt64? {
        if case .known(let value) = balance { return value }
        return nil
    }

    var knownFee: UInt64? {
        if case .known(let value) = fee { return value }
        return nil
    }
}
