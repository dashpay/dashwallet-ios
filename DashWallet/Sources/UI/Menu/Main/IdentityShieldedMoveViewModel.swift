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

/// "Move to Shielded": shows what moving the identity's private balance brings
/// and costs, then moves it once the user has confirmed both.
@MainActor
final class IdentityShieldedMoveViewModel: ObservableObject, Identifiable {
    /// The calls that price the move and make it. A seam, so tests run without an SDK.
    struct Actions {
        var plan: @MainActor () async throws -> ShieldedSpendPlan
        /// Asks for the PIN first.
        var move: @MainActor (ShieldedSpendPlan) async -> IdentityShieldedMoveOutcome
    }

    enum Phase: Equatable {
        case pricing
        /// `changed`: the amounts are not the ones the user confirmed before.
        case review(IdentityShieldedMoveReview, changed: Bool)
        case moving(IdentityShieldedMoveReview)
        case sent
        /// It may have gone out: the sheet offers nothing but to close it.
        case mayHaveBeenSent(String)
        case notSent(String, offersRetry: Bool)
    }

    @Published private(set) var phase: Phase = .pricing

    private let balanceCredits: @MainActor () -> UInt64?
    private let actions: Actions

    /// `balanceCredits` is the account's balance now, nil while it is not known.
    init(balanceCredits: @escaping @MainActor () -> UInt64?, actions: Actions) {
        self.balanceCredits = balanceCredits
        self.actions = actions
    }

    /// The sheet closes itself only once nothing is under way.
    var isMoving: Bool {
        if case .moving = phase { return true }
        return false
    }

    /// Prices the move. Also what "Try again" runs: an amount shown before is never sent unseen.
    func price() async {
        await price(changed: false)
    }

    /// Moves what the sheet shows. A second tap finds it moving.
    func move() async {
        guard case .review(let review, _) = phase else { return }
        phase = .moving(review)
        switch await actions.move(review.plan) {
        case .sent:
            phase = .sent
        case .cancelled:
            phase = .review(review, changed: false)
        case .planChanged:
            await price(changed: true)
        case .mayHaveBeenSent(let text):
            phase = .mayHaveBeenSent(text)
        case .notSent(let text, let maySendAgain):
            phase = .notSent(text, offersRetry: maySendAgain)
        }
    }

    private func price(changed: Bool) async {
        phase = .pricing
        do {
            let plan = try await actions.plan()
            phase = .review(IdentityShieldedMoveReview(plan: plan, balanceCredits: balanceCredits()), changed: changed)
        } catch {
            // Pricing reserves and sends nothing, whatever the error says.
            phase = .notSent(ShieldedSpendQuote.pricingFailureText(error, purpose: .transfer), offersRetry: true)
        }
    }
}

/// The amounts the user confirms.
struct IdentityShieldedMoveReview: Equatable {
    let plan: ShieldedSpendPlan
    let arrivesDuffs: UInt64
    /// Rounded up, so it never reads as less than what is paid.
    let feeDuffs: UInt64
    /// What the move leaves in the account; nil when that is nothing, or the balance is not known.
    let staysDuffs: UInt64?

    init(plan: ShieldedSpendPlan, balanceCredits: UInt64?) {
        self.plan = plan
        arrivesDuffs = plan.amount / PlatformCreditsFormatter.creditsPerDuff
        feeDuffs = PlatformWithdrawalAmountPolicy.minimumDuffs(plan.fee)
        let left = (balanceCredits ?? 0).subtractingReportingOverflow(plan.totalDebited)
        let duffs = left.overflow ? 0 : left.partialValue / PlatformCreditsFormatter.creditsPerDuff
        staysDuffs = duffs > 0 ? duffs : nil
    }
}

extension IdentityShieldedMoveViewModel {
    /// The move of the active identity's account. nil until the wallet knows the account.
    static func live(store: IdentityShieldedAccountStore) -> IdentityShieldedMoveViewModel? {
        guard let scope = store.scope, let account = store.account else { return nil }
        /// The running manager, while the wallet and identity are the ones the sheet was opened for.
        func manager() throws -> PlatformWalletManager {
            guard store.scope == scope, let manager = SwiftDashSDKHost.shared.manager,
                  ObjectIdentifier(manager) == scope.manager
            else { throw ShieldedTransferCoordinator.CoordinatorError.noManager }
            return manager
        }
        return IdentityShieldedMoveViewModel(balanceCredits: { store.state.credits }, actions: Actions(
            plan: {
                try await ShieldedTransferCoordinator.planIdentityAccountMove(
                    account: account, on: try manager(), walletId: scope.walletId)
            },
            move: { plan in
                let timing = ShieldedProverWarmup.shared.beginProofOperation(.shieldedToShielded)
                let sdk: PlatformWalletManager
                let recipient: Data
                do {
                    sdk = try manager()
                    guard let own = try sdk.shieldedDefaultAddress(walletId: scope.walletId, account: 0), own.count == 43
                    else { throw ShieldedTransferCoordinator.CoordinatorError.noShieldedAddress }
                    recipient = own
                } catch {
                    return .notSent(PlatformRefusal.text(for: error), maySendAgain: true)
                }
                // A failure can have spent or reserved notes too.
                defer { PlatformAddressSyncCoordinator.shared.refreshShieldedBalanceAfterSpend(using: sdk) }
                let outcome = await ShieldedTransferCoordinator.performIdentityAccountMove(
                    account: account, plan: plan, on: sdk, walletId: scope.walletId, recipientRaw43: recipient,
                    earlierSpend: ShieldedTransferCoordinator.spendWaitingForConfirmation(account: account),
                    timing: timing,
                    authorize: { try await DWIdentityAuthorizer().authorize() })
                if outcome == .sent { readArrival(on: sdk) }
                return outcome
            }))
    }

    /// Looks for the moved amount in the Shielded balance. Until a read finds it there, it is in no
    /// balance and the wallet's total is short of it. The read right after the move can come before the
    /// block that holds it, and the next regular one is up to two minutes away.
    private static func readArrival(on sdk: PlatformWalletManager) {
        Task {
            for delay in [5, 15] {
                try? await Task.sleep(for: .seconds(delay))
                guard SwiftDashSDKHost.shared.manager === sdk else { return }
                PlatformAddressSyncCoordinator.shared.refreshShieldedBalanceAfterSpend(using: sdk)
            }
        }
    }
}
