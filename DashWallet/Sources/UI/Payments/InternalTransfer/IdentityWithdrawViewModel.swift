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

    /// The least a withdrawal's Core recipient may receive: Platform's `system_limits.min_withdrawal_amount`,
    /// 1_000_000 credits (1000 duffs) since protocol 12 (`rs-platform-version` `system_limits/v3.rs`, `v4.rs`). From
    /// protocol 14 a withdrawal must reserve that plus the Core fee of its asset unlock at the rate it pays
    /// (`rs-dpp` `withdrawal::min_withdrawal_amount_with_core_fee`), and the app adds exactly that Core fee on top of
    /// what the recipient receives (`WithdrawalCoreFee`), so a recipient amount of at least this is a reserve Platform
    /// accepts. The screens refuse a smaller amount before Confirm rather than letting the network do it; the Shielded
    /// and Identity withdrawals to Core check it too.
    ///
    /// Applies to `.transparent` only: a credit transfer produces no L1
    /// output and carries no equivalent protocol floor.
    nonisolated static let minimumWithdrawalCredits: UInt64 = 1_000_000

    /// The most one withdrawal to Core may carry, in credits, inclusive: Platform's
    /// `system_limits.max_withdrawal_amount`, 500 DASH in `system_limits/v1.rs`–`v4.rs` (`rs-platform-version`), the
    /// limit on what a withdrawal reserves, its Core fee included, up to protocol 15
    /// (`rs-dpp` `withdrawal::max_withdrawal_amount_with_core_fee`, `None`). Platform refuses above it both an Identity credit
    /// withdrawal (`rs-drive-abci` `identity_credit_withdrawal/structure/v1`: `amount > max_withdrawal_amount`) and a
    /// Shielded withdrawal (`rs-dpp` `shielded_withdrawal_transition` structure validation, `rs-drive-abci`
    /// `shielded_proof.rs`); the SDK's own withdrawal sweep is capped at it. The SDK does not expose it, so it is
    /// written here. The Shielded spend ceiling (`ShieldedTransferCoordinator.maximumSpendCredits`) and the Identity
    /// withdrawal range (`withdrawalCreditsRange`) apply it, less the Core fee the withdrawal carries.
    nonisolated static let platformMaximumWithdrawalCredits: UInt64 = 50_000_000_000_000

    /// The most the Core recipient of one withdrawal may receive: Platform's maximum less the Core fee the app adds
    /// on top (`WithdrawalCoreFee`).
    nonisolated static var maximumWithdrawalCredits: UInt64 {
        WithdrawalCoreFee.recipientCredits(fromGrossCredits: platformMaximumWithdrawalCredits)
    }

    /// What the Core recipient of one Identity or Shielded withdrawal may receive, in credits: Platform's minimum up to
    /// its maximum less the Core fee. The withdrawal carries the amount plus that fee (`WithdrawalCoreFee`).
    nonisolated static var withdrawalCreditsRange: ClosedRange<UInt64> {
        minimumWithdrawalCredits ... maximumWithdrawalCredits
    }

    /// Why an amount below `minimumWithdrawalCredits` cannot be withdrawn: the consensus floor, not a product choice
    /// (below it the network rejects the transition).
    nonisolated static var minimumWithdrawalMessage: String {
        String.localizedStringWithFormat(
            String(localized: "Enter at least %@ DASH", comment: "Withdraw to Core: error under the amount when it is below the smallest withdrawal the network allows. %@ = the minimum, a number of Dash."),
            (minimumWithdrawalCredits / 1000).dashAmount.formattedDashAmountWithoutCurrencySymbol)
    }

    /// Why an amount above `maximumWithdrawalCredits` cannot be withdrawn.
    nonisolated static var maximumWithdrawalMessage: String {
        let formatted = (maximumWithdrawalCredits / 1000).formattedDashAmountWithoutCurrencySymbol
        return String(localized: "One withdrawal can carry at most \(formatted) DASH. Enter an amount up to that.",
                      comment: "Withdraw to Core: error under the amount when it is above the largest withdrawal Platform allows. %@ = that maximum, a number of Dash.")
    }

    /// Platform's minimum fee for the transition a withdrawal to `target`
    /// runs, mirroring `STATE_TRANSITION_MIN_FEES_VERSION1`. Consensus checks
    /// the identity balance against amount + this minimum before executing.
    ///
    /// - `.transparent`: IdentityCreditWithdrawal — `credit_withdrawal`,
    ///   400,000,000 credits (0.004 DASH).
    /// - `.platform`: IdentityCreditTransferToAddresses to one address —
    ///   `credit_transfer_to_addresses` (500,000) plus one
    ///   `address_funds_transfer_output_cost` (6,000,000).
    nonisolated static func minimumFeeCredits(target: IdentityWithdrawalTarget) -> UInt64 {
        switch target {
        case .transparent: return 400_000_000
        case .platform: return 500_000 + 6_000_000
        }
    }

    /// Platform's minimum fee for an IdentityCreditTransfer to another identity, mirroring
    /// `STATE_TRANSITION_MIN_FEES_VERSION1` `credit_transfer` (100,000 credits).
    static let identityCreditTransferMinimumFeeCredits: UInt64 = 100_000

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
        // A withdrawal to Core within Platform's range (what the recipient receives), refused before signing as the
        // Send dispatch refuses it.
        if target == .transparent, !Self.withdrawalCreditsRange.contains(amountCredits) {
            errorMessage = amountCredits < Self.minimumWithdrawalCredits
                ? NotSentReason.belowMinimum.localizedMessage : Self.maximumWithdrawalMessage
            failureSentNothing = true
            return false
        }
        // A transfer to an own Platform address at least Platform's minimum output (`ExternalSendExecutor.routeMinimum`).
        if target == .platform,
           amountCredits < ExternalSendExecutor.routeMinimum(.identityToPlatform).floorCredits ?? .max {
            errorMessage = NotSentReason.belowMinimum.localizedMessage
            failureSentNothing = true
            return false
        }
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
                guard let own = SwiftDashSDKReceiveAddressReader.receiveDestination(),
                      !own.address.isEmpty else {
                    throw WithdrawError.noCoreReceiveAddress
                }
                // The receive address is own by construction, for the wallet it was read from.
                spendCalled = true
                try await IdentityCreditSpend.withdraw(
                    wallet: wallet, identityId: identityId, amountCredits: amountCredits, toCoreAddress: own.address,
                    destinationOwner: .spendingWallet(own.walletId), signer: signer)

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
        let coordinator = PlatformAddressSyncCoordinator.shared
        guard let destination = coordinator.derivedAddresses.nextReceiveAddress?.address,
            let addressesWalletId = coordinator.derivedAddressesWalletId,
            !destination.isEmpty,
            let recipient = PlatformAddressCreditOutput(
                bech32mAddress: destination, credits: amountCredits, onMainnet: WalletEnvironment.isMainnet) else {
            // Typed so the generic catch surfaces THIS message instead of
            // overwriting it with an unrelated one.
            throw WithdrawError.noPlatformReceiveAddress
        }
        spendCalled = true
        try await IdentityCreditSpend.transfer(
            wallet: wallet, identityId: identityId, to: recipient, platformAddress: destination,
            destinationOwner: .spendingWallet(addressesWalletId), signer: signer)
        Task { await PlatformAddressSyncCoordinator.shared.syncNow() }
    }
}

/// The identity credit transfers and withdrawals: each runs the SDK call and records the send for History
/// (`CreditSendLedger.recordingExternal`) for the wallet that spends, unless it pays one of that wallet's own Platform
/// or Core addresses (dashpay/dashwallet-ios#1688). `destinationOwner` says whether the caller took the destination
/// from that wallet's own addresses or identities. Used by the Internal transfer's withdrawal and by the new Send.
/// Other identity credit spends (name purchases, registration) call the SDK elsewhere and are not recorded.
@MainActor
enum IdentityCreditSpend {
    /// Credits → a Core address: the recipient receives `amountCredits`. The withdrawal carries the Core fee on top
    /// (`WithdrawalCoreFee.grossCredits`), for the Internal transfer and the new Send alike; History records
    /// `amountCredits`, what the recipient receives.
    static func withdraw(
        wallet: ManagedPlatformWallet, identityId: Data, amountCredits: UInt64, toCoreAddress address: String,
        destinationOwner: CreditSendDestinationOwner, signer: KeychainSigner
    ) async throws {
        try await withdraw(
            spendingWalletId: wallet.walletId, amountCredits: amountCredits, toCoreAddress: address,
            destinationOwner: destinationOwner, ledger: .live
        ) {
            try await wallet.withdrawCredits(
                identityId: identityId, amount: WithdrawalCoreFee.grossCredits(forRecipientCredits: amountCredits),
                toAddress: address, signer: signer)
        }
    }

    /// Credits → one Platform address, `platformAddress` being `recipient` in its bech32m form.
    static func transfer(
        wallet: ManagedPlatformWallet, identityId: Data, to recipient: PlatformAddressCreditOutput,
        platformAddress: String, destinationOwner: CreditSendDestinationOwner, signer: KeychainSigner
    ) async throws {
        try await transfer(
            spendingWalletId: wallet.walletId, amountCredits: recipient.credits, toPlatformAddress: platformAddress,
            destinationOwner: destinationOwner, ledger: .live
        ) {
            _ = try await wallet.transferCreditsToAddresses(
                fromIdentityId: identityId, recipients: [recipient], signer: signer)
        }
    }

    /// Credits → another identity.
    static func transfer(
        wallet: ManagedPlatformWallet, identityId: Data, toIdentityId: Data, amountCredits: UInt64,
        destinationOwner: CreditSendDestinationOwner, signer: KeychainSigner
    ) async throws {
        try await transfer(
            spendingWalletId: wallet.walletId, amountCredits: amountCredits, toIdentityId: toIdentityId,
            destinationOwner: destinationOwner, ledger: .live
        ) {
            try await wallet.transferCredits(
                fromIdentityId: identityId, toIdentityId: toIdentityId, amount: amountCredits, signer: signer)
        }
    }

    // The recording of each spend around its SDK call (`spend`).

    static func withdraw(
        spendingWalletId: Data, amountCredits: UInt64, toCoreAddress address: String,
        destinationOwner: CreditSendDestinationOwner, ledger: CreditSendLedger.Context,
        _ spend: () async throws -> Void
    ) async throws {
        try await CreditSendLedger.recordingExternal(
            send(.core, address, amountCredits), spendingWalletId: spendingWalletId,
            destinationOwner: destinationOwner, context: ledger, spend)
    }

    static func transfer(
        spendingWalletId: Data, amountCredits: UInt64, toPlatformAddress address: String,
        destinationOwner: CreditSendDestinationOwner, ledger: CreditSendLedger.Context,
        _ spend: () async throws -> Void
    ) async throws {
        try await CreditSendLedger.recordingExternal(
            send(.platform, address, amountCredits), spendingWalletId: spendingWalletId,
            destinationOwner: destinationOwner, context: ledger, spend)
    }

    static func transfer(
        spendingWalletId: Data, amountCredits: UInt64, toIdentityId: Data,
        destinationOwner: CreditSendDestinationOwner, ledger: CreditSendLedger.Context,
        _ spend: () async throws -> Void
    ) async throws {
        try await CreditSendLedger.recordingExternal(
            send(.identity, toIdentityId.toBase58String(), amountCredits), spendingWalletId: spendingWalletId,
            destinationOwner: destinationOwner, context: ledger, spend)
    }

    private static func send(
        _ kind: CreditSendDestinationKind, _ destination: String, _ credits: UInt64
    ) -> CreditSend {
        CreditSend(source: .identity, destinationKind: kind, destination: destination, amountCredits: credits)
    }
}

extension PlatformAddressCreditOutput {
    /// A Platform address in bech32m as the 21 storage bytes the SDK takes: the first is the address type, the rest the
    /// 20-byte hash. Nil when the text is not such an address, or when its network is not the running one
    /// (`onMainnet`).
    init?(bech32mAddress: String, credits: UInt64, onMainnet: Bool) {
        guard DashAddressClassifier.decodeBech32m(bech32mAddress)?.isMainnet == onMainnet,
              let storageBytes = AddressTransformer.parseBech32mAddress(bech32mAddress),
              storageBytes.count == 21 else { return nil }
        self.init(
            addressType: storageBytes[storageBytes.startIndex],
            hash: Data(storageBytes.dropFirst()),
            credits: credits)
    }
}
