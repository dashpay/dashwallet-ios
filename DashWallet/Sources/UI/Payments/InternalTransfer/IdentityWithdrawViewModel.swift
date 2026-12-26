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
import SwiftDashSDK

/// Business side of moving credits OUT of the DashPay identity — the mirror
/// of `IdentityTopUpViewModel`: one PIN/biometric gate, then the single state
/// transition the chosen target needs.
///
/// - `.transparent`: `withdrawCredits` — an IdentityCreditWithdrawal that
///   pays out to the wallet's own next Core receive address. It withdraws
///   the amount plus the Core fee (`WithdrawalCoreFee`), which Platform takes
///   out of what it withdraws, so the address receives the amount. The L1
///   output arrives asynchronously once the network processes the
///   withdrawal, so this returns before the Dash is spendable.
/// - `.platform`: `transferCreditsToAddresses` — a credit transfer to the
///   wallet's own next Platform receive address. Stays on Platform, so it
///   settles as soon as the transition is accepted.
///
/// Shielded is absent by construction: `IdentityWithdrawalTarget` has no case
/// for it, because no single transition moves identity credits into the
/// Orchard pool.
@MainActor
final class IdentityWithdrawViewModel: ObservableObject {

    @Published var isProcessing = false
    @Published var errorMessage: String?
    /// Whether the last withdrawal's failure proves nothing was sent
    /// (`SpendFailureProof`). False after a success.
    private(set) var failureSentNothing = false
    /// Set just before the withdrawal's SDK spend call.
    private var spendCalled = false

    private let authorizer = DWIdentityAuthorizer()

    enum WithdrawError: LocalizedError {
        case noCoreReceiveAddress
        case noPlatformReceiveAddress

        var errorDescription: String? {
            switch self {
            case .noCoreReceiveAddress:
                return String(
                    localized: "No receive address is available yet — reopen the wallet and try again.",
                    comment: "Identity withdrawal — missing Core payout address")
            case .noPlatformReceiveAddress:
                return String(
                    localized: "No Platform receive address is available yet — wait for the Platform sync to finish and try again.",
                    comment: "Identity top-up sheet — missing unshield destination")
            }
        }
    }

    /// The least a withdrawal's Core recipient may receive, mirroring
    /// `platform_version.system_limits.min_withdrawal_amount` — 1000 duffs
    /// since protocol v12 (raised from 190). The protocol's minimum
    /// withdrawal is this plus the Core fee, which the app adds on top of
    /// the amount the recipient receives (`WithdrawalCoreFee`), so the
    /// screens refuse a smaller amount before Confirm rather than letting
    /// the network do it. The Shielded → Core withdrawals check it too.
    ///
    /// Applies to `.transparent` only: a credit transfer produces no L1
    /// output and carries no equivalent protocol floor.
    static let minimumWithdrawalCredits: UInt64 = 1_000_000

    /// Platform's minimum fee for the transition a withdrawal to `target`
    /// runs, mirroring `STATE_TRANSITION_MIN_FEES_VERSION1`. Consensus checks
    /// the identity balance against amount + this minimum before executing.
    ///
    /// - `.transparent`: IdentityCreditWithdrawal — `credit_withdrawal`,
    ///   400,000,000 credits (0.004 DASH).
    /// - `.platform`: IdentityCreditTransferToAddresses to one address —
    ///   `credit_transfer_to_addresses` (500,000) plus one
    ///   `address_funds_transfer_output_cost` (6,000,000).
    static func minimumFeeCredits(target: IdentityWithdrawalTarget) -> UInt64 {
        switch target {
        case .transparent: return 400_000_000
        case .platform: return 500_000 + 6_000_000
        }
    }

    /// Held back from the identity balance on top of the amount the
    /// recipient receives: the transition's own fee, which is charged to the
    /// identity on top of what it withdraws, and for `.transparent` the Core
    /// fee the withdrawal carries. Must be at least `minimumFeeCredits(target:)`
    /// plus that Core fee, or consensus refuses every Max.
    ///
    /// - `.transparent`: the minimum plus 0.001 DASH of margin, plus the Core
    ///   fee. Masternode withdrawals run the same transition and read their
    ///   reserve from here (`EvonodeWithdrawalViewModel.feeReserveCredits`).
    /// - `.platform`: 0.002 DASH, well above its 0.000065 DASH minimum.
    ///
    /// Owned here rather than borrowed from
    /// `PlatformPaymentIdentityFundingPolicy.feeHeadroomCredits`: that reserve
    /// bounds the opposite direction and must stay small, which is below the
    /// withdrawal minimum.
    ///
    /// TODO(SwiftDashSDK): replace with the SDK's own estimate once one is
    /// exposed for IdentityCreditWithdrawal / identity credit transfer.
    static func feeReserveCredits(target: IdentityWithdrawalTarget) -> UInt64 {
        switch target {
        case .transparent: return minimumFeeCredits(target: .transparent) + 100_000_000 + WithdrawalCoreFee.feeCredits
        case .platform: return 200_000_000
        }
    }

    /// The fee a withdrawal to `target` is shown with: the transition's
    /// minimum fee and, for `.transparent`, the Core fee. Masternode
    /// withdrawals show the `.transparent` figure.
    static func estimatedFeeCredits(target: IdentityWithdrawalTarget) -> UInt64 {
        switch target {
        case .transparent: return minimumFeeCredits(target: .transparent) + WithdrawalCoreFee.feeCredits
        case .platform: return minimumFeeCredits(target: .platform)
        }
    }

    /// The largest amount `balanceCredits` can send to `target`: everything
    /// above that target's fee reserve. Zero when the balance cannot cover the
    /// reserve at all.
    static func spendableCredits(
        balanceCredits: UInt64,
        target: IdentityWithdrawalTarget
    ) -> UInt64 {
        TransferSpendAmountPolicy.spendableCredits(
            balanceCredits: balanceCredits,
            feeReserveCredits: feeReserveCredits(target: target))
    }

    /// True on success. False = cancelled at the PIN prompt (no
    /// `errorMessage`) or failed (`errorMessage` carries the reason) — the
    /// same contract as `IdentityTopUpViewModel.topUp`'s nil.
    func withdraw(
        identityId: Data,
        amountCredits: UInt64,
        target: IdentityWithdrawalTarget
    ) async -> Bool {
        guard !isProcessing else { return false }
        failureSentNothing = false
        spendCalled = false
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let modelContainer = SwiftDashSDKHost.shared.modelContainer else {
            errorMessage = String(localized: "Wallet is not ready",
                comment: "Payments › Internal transfer from Identity: error when the wallet is not loaded yet, so the withdrawal cannot start.")
            failureSentNothing = true
            return false
        }
        isProcessing = true
        defer { isProcessing = false }

        do {
            try await authorizer.authorize()
        } catch {
            // Backing out of the PIN prompt is not an error state.
            return false
        }

        do {
            guard let signer = SwiftDashSDKHost.shared.keychainSigner(over: modelContainer) else {
                errorMessage = String(localized: "Wallet is not ready",
                    comment: "Payments › Internal transfer from Identity: error when the wallet's signing keys are not available yet, so the withdrawal cannot start.")
                failureSentNothing = true
                return false
            }
            switch target {
            case .transparent:
                guard let address = SwiftDashSDKReceiveAddressReader.receiveAddress(),
                      !address.isEmpty else {
                    throw WithdrawError.noCoreReceiveAddress
                }
                spendCalled = true
                try await wallet.withdrawCredits(
                    identityId: identityId,
                    amount: WithdrawalCoreFee.grossCredits(forRecipientCredits: amountCredits),
                    toAddress: address,
                    signer: signer)

            case .platform:
                try await transferToOwnPlatformAddress(
                    identityId: identityId,
                    amountCredits: amountCredits,
                    wallet: wallet,
                    signer: signer)
            }
            return true
        } catch {
            failureSentNothing = SpendFailureProof.sentNothing(error, afterSpendCall: spendCalled)
            DWLogger.log("Identity withdrawal: failed (\(type(of: AssetLockInputLimit.innermost(error)))), "
                + "spend called: \(spendCalled), sent nothing: \(failureSentNothing)")
            errorMessage = PossibleSendText.failure(Self.userFacingMessage(for: error), sentNothing: failureSentNothing)
            return false
        }
    }

    /// Wording for a failed withdrawal: Platform's balance refusal
    /// (`IdentityInsufficientBalanceError`, possible when the balance moved
    /// between Continue and Confirm — the reserve above keeps Max itself clear
    /// of it) as a sentence; everything else keeps the SDK's own description.
    ///
    /// TODO(SwiftDashSDK): the SDK this builds against still reports that
    /// refusal from `withdrawCredits` / `transferCreditsToAddresses` as an
    /// untyped `InvalidIdentityData` carrying the protocol text, so the
    /// `.insufficientIdentityCredits` branch below is not reached yet. It
    /// takes effect once the SDK ships dashpay/platform#5206, which types it.
    static func userFacingMessage(for error: Error) -> String {
        if case .insufficientIdentityCredits? = error as? PlatformWalletError {
            return String(
                localized: "Your Identity balance can't cover this amount plus the network fee. Enter a smaller amount and try again.",
                comment: "Identity withdrawal — Platform refused the amount as more than the balance can cover")
        }
        return error.localizedDescription
    }

    /// Credits → the wallet's own next Platform receive address. The address
    /// is parsed the same way the shielded top-up parses its unshield
    /// destination: 21 storage bytes, the first being the address type.
    private func transferToOwnPlatformAddress(
        identityId: Data,
        amountCredits: UInt64,
        wallet: ManagedPlatformWallet,
        signer: KeychainSigner
    ) async throws {
        guard let destination = PlatformAddressSyncCoordinator.shared
            .derivedAddresses.nextReceiveAddress?.address,
            !destination.isEmpty,
            let storageBytes = AddressTransformer.parseBech32mAddress(destination),
            storageBytes.count == 21 else {
            // Typed so the generic catch surfaces THIS message instead of
            // overwriting it with an unrelated one.
            throw WithdrawError.noPlatformReceiveAddress
        }
        let recipient = PlatformAddressCreditOutput(
            addressType: storageBytes[storageBytes.startIndex],
            hash: Data(storageBytes.dropFirst()),
            credits: amountCredits)
        spendCalled = true
        try await wallet.transferCreditsToAddresses(
            fromIdentityId: identityId,
            recipients: [recipient],
            signer: signer)
        Task { await PlatformAddressSyncCoordinator.shared.syncNow() }
    }
}
