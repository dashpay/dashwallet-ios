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

/// The seam over the coordinator's «send this reviewed plan».
@MainActor
protocol IdentityShieldedPlanSending: AnyObject {
    func sendReviewedPlan(_ review: IdentityShieldedReview) async -> IdentityShieldedSendOutcome
}

extension ShieldedTransferCoordinator: IdentityShieldedPlanSending {}

/// Which way a Shielded <-> Identity Shielded transfer goes.
enum IdentityShieldedDirection: Equatable {
    case shieldedToIdentity
    case identityToShielded
}

/// The review of one Shielded <-> Identity Shielded transfer: every figure is the reviewed SDK plan
/// (ADR-0106). It confirms through the coordinator and maps each outcome to a sheet state or a notice.
@MainActor
final class IdentityShieldedReviewViewModel: ObservableObject, Identifiable {
    var id: ObjectIdentifier { ObjectIdentifier(self) }

    struct StaysRow: Equatable {
        let title: String
        let amountText: String
        let note: String?
    }

    /// What the holder is told once the sheet closes. No case carries Platform's text.
    enum Notice: Equatable {
        case done
        case failed
        case stillConfirming
        case busy

        var message: String {
            switch self {
            case .done:
                return String(localized: "Transfer done", comment: "Payments › Internal transfer: message after the Shielded ↔ Identity Shielded review sheet closes: the transfer is confirmed.")
            case .failed:
                return String(
                    localized: "Transfer failed. Nothing moved.",
                    comment: "Identity Shielded transfer: rejected for certain")
            case .stillConfirming:
                return String(
                    localized: "Still confirming. Don't resend it.",
                    comment: "Identity Shielded transfer: the outcome is not known yet")
            case .busy:
                return String(
                    localized: "Another transfer is in progress. Nothing was sent.",
                    comment: "Identity Shielded transfer: refused while another transfer or confirm runs")
            }
        }
    }

    @Published private(set) var isStale = false
    /// Why the last confirm was refused before anything was sent (a held or unread source); the review stays and can
    /// be confirmed again.
    @Published private(set) var refusalText: String?
    @Published private(set) var isConfirming = false
    @Published private(set) var notice: Notice?
    @Published private var plan: IdentityShieldedSpendPlan
    @Published private var stays: IdentityShieldedStays

    private var review: IdentityShieldedReview
    private var isSpent = false
    private let direction: IdentityShieldedDirection
    private let replan: @MainActor () async -> IdentityShieldedPlanOutcome
    /// What the confirm sends through: `InternalTransferRunner.shared` in the app.
    let sender: IdentityShieldedPlanSending
    /// Credits to the holder's fiat currency.
    private let fiat: (UInt64) -> String

    init(
        plan: IdentityShieldedSpendPlan, stays: IdentityShieldedStays, direction: IdentityShieldedDirection,
        sourceAccount: UInt32, destinationAccount: UInt32, scope: IdentityShieldedScope,
        replan: @escaping @MainActor () async -> IdentityShieldedPlanOutcome, sender: IdentityShieldedPlanSending,
        fiat: @escaping (UInt64) -> String = {
            CurrencyExchanger.shared.fiatAmountString(for: PlatformCreditsFormatter.dashDecimal($0))
        }
    ) {
        self.fiat = fiat
        self.plan = plan
        self.stays = stays
        self.direction = direction
        self.replan = replan
        self.sender = sender
        review = IdentityShieldedReview(
            plan: plan, sourceAccount: sourceAccount, destinationAccount: destinationAccount, scope: scope)
    }

    // MARK: - Display

    /// The plan's own credits at credit precision: the figures the confirm sends, never rounded to duffs.
    var amountText: String { PlatformCreditsFormatter.numberString(plan.amount) }
    /// The amount in the holder's fiat currency, from the plan's credits.
    var fiatText: String { fiat(plan.amount) }
    var feeText: String { PlatformCreditsFormatter.dashString(plan.fee) }
    var totalText: String { PlatformCreditsFormatter.dashString(plan.totalDebited) }
    var feeTitle: String { String(localized: "Transfer fee", comment: "") }
    var totalTitle: String { String(localized: "Total", comment: "") }

    var fromName: String { name(of: direction == .shieldedToIdentity ? .shielded : .identity) }
    var toName: String { name(of: direction == .shieldedToIdentity ? .identity : .shielded) }

    var staleTitle: String {
        String(localized: "The transfer changed", comment: "Identity Shielded review: the reviewed plan is out of date")
    }

    var staleMessage: String {
        String(
            localized: "Nothing was sent. Review the transfer again.",
            comment: "Identity Shielded review: nothing moved, the holder confirms the fresh plan")
    }

    var staysRow: StaysRow? {
        let title = String.localizedStringWithFormat(
            String(localized: "Stays on %@", comment: "Identity Shielded review: the amount left on the source; %@ is the source balance name, Shielded or Identity Shielded"),
            fromName)
        switch stays {
        case .none:
            return nil
        case .movable(let credits):
            return StaysRow(
                title: title, amountText: PlatformCreditsFormatter.dashString(credits), note: nil)
        case .unmovableRemainder(let credits):
            return StaysRow(
                title: title, amountText: PlatformCreditsFormatter.dashString(credits),
                note: String(localized: "cannot be moved", comment: "Identity Shielded review: an unmovable remainder"))
        }
    }

    var isConfirmEnabled: Bool { !isConfirming }
    var isCancelEnabled: Bool { !isConfirming }

    // MARK: - Confirm

    /// Sends the reviewed plan once. Returns whether the sheet closes: `false` while it stays (a
    /// refused check, a changed plan shown again as a fresh review, this review's own confirm still
    /// running, a review already spent). The coordinator's busy answer (another send running) closes
    /// the sheet with the busy notice.
    func confirm() async -> Bool {
        guard !isConfirming, !isSpent else { return false }
        isConfirming = true
        defer { isConfirming = false }
        refusalText = nil

        switch await sender.sendReviewedPlan(review) {
        case .authCancelled:
            return false
        case .confirmed:
            return close(with: .done)
        case .rejected:
            return close(with: .failed)
        case .unknown:
            return close(with: .stillConfirming)
        case .busy:
            return close(with: .busy)
        case .refused(let refusal):
            // Nothing was sent and the review is still valid: it stays, saying why, to be confirmed again.
            refusalText = Self.refusalText(refusal, sourceIsIdentity: direction == .identityToShielded)
            return false
        case .staleScope:
            closedOnStaleScope = true
            // The wallet, network or main identity changed: a plan of the old scope is never shown again.
            // The sheet closes without a notice; the form drops this plan and plans again
            // (`InternalTransferViewModel.identityShieldedReviewEnded`).
            isSpent = true
            return true
        case .planChanged:
            return await showFreshReview()
        }
    }

    /// The refusal names the balance it is about: an Identity Shielded source is never called Shielded. A pending
    /// transfer's text names no balance.
    static func refusalText(_ refusal: ShieldedSpendRefusal, sourceIsIdentity: Bool) -> String? {
        guard sourceIsIdentity else { return refusal.errorDescription }
        switch refusal {
        case .held(.pending):
            return refusal.errorDescription
        case .held(.awaitingScan):
            return String(
                localized: "Nothing was sent: your Identity Shielded balance is updating. Try again in a few minutes.",
                comment: "Identity Shielded review: the source account waits for a sync")
        case .balanceNotRead:
            return String(
                localized: "Your Identity Shielded balance is still loading. Nothing was sent. Try again in a moment.",
                comment: "Identity Shielded review: the source account's hold is not read yet")
        }
    }

    /// The review closed because its scope was no longer the live one: the form makes its plan again.
    private(set) var closedOnStaleScope = false

    private func close(with notice: Notice) -> Bool {
        isSpent = true
        self.notice = notice
        return true
    }

    /// Asks the planner again for the same input. A fit replaces the figures and gets a new review
    /// id; anything else closes the sheet, and the form plans again and shows its own refusal.
    private func showFreshReview() async -> Bool {
        switch await replan() {
        case let .fits(fresh, _, _, _, freshStays):
            plan = fresh
            stays = freshStays
            review = IdentityShieldedReview(
                plan: fresh, sourceAccount: review.sourceAccount,
                destinationAccount: review.destinationAccount, scope: review.scope)
            isStale = true
            return false
        case .refusedMissing, .refusedEmptySource, .refusedAboveOneTransfer, .refusedUnmovableRemainder, .failed:
            isSpent = true
            return true
        }
    }

    private enum Side { case shielded, identity }

    private func name(of side: Side) -> String {
        switch side {
        case .shielded:
            return String(localized: "Shielded", comment: "")
        case .identity:
            return String(localized: "Identity Shielded", comment: "")
        }
    }
}
