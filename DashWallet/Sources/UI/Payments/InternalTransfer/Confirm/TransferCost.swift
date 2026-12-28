//
//  TransferCost.swift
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

/// The fee row and the Total row of a confirmation: what the transfer costs
/// and what leaves the paying balance. The one place that decides, for the
/// internal transfer and for Send, how a kind of spend is charged and how far
/// its figures can be trusted.
///
/// The amounts passed in are the ones frozen at Continue. A missing figure
/// stays `nil` and is drawn as an em dash.
struct TransferCost: Equatable {
    /// How a figure is marked. Total is never below what is debited without a mark.
    enum Precision: Equatable {
        /// What is charged.
        case exact
        /// The most that is charged, or the reserve held back for a fee
        /// nothing prices: "Up to …".
        case limit
        /// The app's own estimate: "~ …".
        case estimate
        /// The SDK's estimate of a whole-balance drain: "≈ …".
        case drainEstimate
    }

    let feeCredits: UInt64?
    let feePrecision: Precision
    let totalDuffs: Int64?
    let totalPrecision: Precision

    static let unavailable = TransferCost(
        feeCredits: nil, feePrecision: .exact, totalDuffs: nil, totalPrecision: .exact)

    /// A spend from the shielded pool, priced on the notes it spends. The
    /// total is what leaves the pool, rounded up to a whole duff.
    static func shieldedPool(_ quote: ShieldedSpendQuote?) -> TransferCost {
        guard let quote else { return .unavailable }
        return TransferCost(
            feeCredits: quote.feeCredits, feePrecision: .exact,
            totalDuffs: Int64(exactly: PlatformWithdrawalAmountPolicy.minimumDuffs(quote.plan.totalDebited)),
            totalPrecision: .exact)
    }

    /// A spend from Platform addresses: the SDK reports the most it can be
    /// charged, on top of the amount.
    static func platformAddresses(amountDuffs: UInt64, feeCredits: UInt64?) -> TransferCost {
        limitOnTop(amountDuffs: amountDuffs, feeCredits: feeCredits)
    }

    /// A spend whose fee is paid on top of the amount and shown as a limit.
    static func limitOnTop(amountDuffs: UInt64, feeCredits: UInt64?) -> TransferCost {
        onTop(amountDuffs: amountDuffs, feeCredits: feeCredits, precision: .limit)
    }

    /// An asset lock from the Core balance: `feeDuffs` and the lock's miner
    /// fee are paid on top of the amount.
    static func coreLock(lockDuffs: UInt64?, feeDuffs: UInt64?, minerFeeDuffs: UInt64?) -> TransferCost {
        guard let lockDuffs, let feeDuffs, let minerFeeDuffs else {
            return TransferCost(feeCredits: nil, feePrecision: .estimate, totalDuffs: nil, totalPrecision: .exact)
        }
        let fee = feeDuffs.addingReportingOverflow(minerFeeDuffs)
        let credits = fee.partialValue.multipliedReportingOverflow(by: 1000)
        let total = lockDuffs.addingReportingOverflow(minerFeeDuffs)
        return TransferCost(
            feeCredits: fee.overflow || credits.overflow ? nil : credits.partialValue, feePrecision: .estimate,
            totalDuffs: total.overflow ? nil : Int64(exactly: total.partialValue), totalPrecision: .exact)
    }

    /// The whole eligible Core balance leaves; nothing comes back as change.
    /// The SDK settles the exact figure at confirm.
    static func coreDrain(_ drain: CoreShieldedDrainConfirmation?) -> TransferCost {
        TransferCost(
            feeCredits: drain?.totalFeeCredits, feePrecision: .estimate,
            totalDuffs: drain.flatMap { Int64(exactly: $0.candidateBalanceDuffs) }, totalPrecision: .drainEstimate)
    }

    /// A spend the SDK has no fee estimate for, with the app's own estimate
    /// paid on top of the amount.
    static func estimatedOnTop(amountDuffs: UInt64, feeCredits: UInt64?) -> TransferCost {
        onTop(amountDuffs: amountDuffs, feeCredits: feeCredits, precision: .estimate)
    }

    /// A Core-funded top-up: the estimated fee is taken from the amount. The
    /// lock's miner fee comes on top of it, so the total is an estimate too.
    static func estimatedFromAmount(amountDuffs: UInt64, feeCredits: UInt64?) -> TransferCost {
        TransferCost(
            feeCredits: feeCredits, feePrecision: .estimate,
            totalDuffs: Int64(exactly: amountDuffs), totalPrecision: .estimate)
    }

    private static func onTop(amountDuffs: UInt64, feeCredits: UInt64?, precision: Precision) -> TransferCost {
        TransferCost(
            feeCredits: feeCredits, feePrecision: precision,
            totalDuffs: feeCredits
                .flatMap { PlatformWithdrawalAmountPolicy.totalDuffs(amountDuffs: amountDuffs, feeCredits: $0) }
                .flatMap { Int64(exactly: $0) },
            totalPrecision: precision)
    }

    // MARK: - Text

    /// Platform credits per DASH (1e11).
    private static let creditsPerDash: Decimal = 100_000_000_000

    /// The fee in the local currency; `nil` when it is unknown.
    @MainActor var feeText: String? {
        feeCredits.map { Self.fiatText(credits: $0, feePrecision) }
    }

    /// The total in DASH; `nil` when it is unknown.
    var totalText: String? {
        totalDuffs.map { Self.marked($0.formattedDashAmount, totalPrecision) }
    }

    @MainActor static func fiatText(credits: UInt64, _ precision: Precision) -> String {
        marked(CurrencyExchanger.shared.fiatAmountString(for: Decimal(credits) / creditsPerDash), precision)
    }

    /// A fee in DASH with its value in the local currency: "~ 0.001 DASH (≈ $0.03)".
    @MainActor static func dashAndFiatText(duffs: UInt64, _ precision: Precision) -> String {
        let fiat = CurrencyExchanger.shared.fiatAmountString(for: duffs.dashAmount)
        return marked("\(duffs.formattedDashAmountWithoutCurrencySymbol) DASH (≈ \(fiat))", precision)
    }

    static func marked(_ amount: String, _ precision: Precision) -> String {
        switch precision {
        case .exact:
            return amount
        case .limit:
            return String(
                localized: "Up to \(amount)",
                comment: "Confirm sheet of a payment or transfer: the value of the fee or total row, the most the user can be charged. %@ = an amount with its currency.")
        case .estimate:
            return "~ " + amount
        case .drainEstimate:
            return "≈ " + amount
        }
    }
}
