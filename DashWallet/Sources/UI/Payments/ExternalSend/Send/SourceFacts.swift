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
        /// Held after a transfer: not a balance to spend and not a failure; read again when the hold ends.
        case held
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
    /// until a new plan lands or the amount is edited. For a contact payment `.unplanned` also follows a first Max that
    /// found no plan, and the amount is empty either way: Send gives the reason when there is one (feature 1's, the
    /// not-active reason, a Continue refusal that cannot continue), otherwise the fee failure with Try again
    /// (`SendAmountViewModel.state`).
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
    /// What the last Continue said about the typed amount, kept until the amount or the source changes or the next
    /// Continue (unless it keeps Continue off). An earlier payment the app's own records reported also goes with a
    /// completed funding read that no longer waits; one a code of the SDK's own reported (`blockedByAnotherPayment`)
    /// does not. nil when there is none.
    var confirmRefusal: ConfirmRefusal?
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

/// The last Continue's refusal of a typed amount, as Send keeps it (`SourceFacts.confirmRefusal`).
enum ConfirmRefusal: Equatable {
    /// The SDK's plan of a Shielded source refused it: its reason shows; Continue stays on unless the refusal keeps it
    /// off (`ShieldedRefusal.blocksContinue`).
    case shielded(ShieldedRefusal)
    /// A Shielded source's notes cannot pay it: "Balance not enough" shows; Continue plans again.
    case notEnough
    /// Core to Core: the built transaction's fee, which Send never sees, did not fit; not enough, Continue off.
    case coreMarked
    /// A typed Core lock only coins still confirming would fund: they are still confirming
    /// (`SendAmountError.fundsStillConfirming`); Continue plans again.
    case stillConfirming(UInt64, nothingUsableYet: Bool)

    /// Whether Continue stays off while it holds.
    var blocksContinue: Bool {
        switch self {
        case .shielded(let refusal): return refusal.blocksContinue
        case .notEnough, .stillConfirming: return false
        case .coreMarked: return true
        }
    }

    /// The refusal is an earlier payment still pending, whichever said so.
    var waitsForEarlierPayment: Bool {
        switch self {
        case .shielded(let refusal):
            switch refusal {
            case .earlierPaymentPending, .blockedByAnotherPayment:
                return true
            case .notesShort, .tooManyNotes, .outsideWithdrawalRange, .planChanged, .needsRecovery, .permanent,
                 .recipientShortOfLink, .unreadable:
                return false
            }
        case .notEnough, .coreMarked, .stillConfirming:
            return false
        }
    }

    /// The refusal came from the app's own records of an earlier spend, which a later read of them can clear; a code
    /// of the SDK's own (`blockedByAnotherPayment`) is cleared only by an edit, another source or the next Continue.
    var clearsWithEarlierSpendRecords: Bool {
        switch self {
        case .shielded(let refusal):
            switch refusal {
            case .earlierPaymentPending:
                return true
            case .blockedByAnotherPayment, .notesShort, .tooManyNotes, .outsideWithdrawalRange, .planChanged,
                 .needsRecovery, .permanent, .recipientShortOfLink, .unreadable:
                return false
            }
        case .notEnough, .coreMarked, .stillConfirming:
            return false
        }
    }
}
