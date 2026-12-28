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
    /// The last withdrawal may have been sent and its outcome is not known.
    /// It must not be offered again; `errorMessage` stays `nil`.
    @Published private(set) var submittedUnconfirmed = false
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
    /// - `.platform`: 0.002 DASH, well above its 0.000065 DASH minimum and
    ///   the 0.00031 DASH seen charged at protocol version 16. The confirm
    ///   sheet shows it as the fee's limit; nothing holds the transfer to it.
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

    /// The fee a withdrawal to Core is shown with: the transition's minimum
    /// fee and the Core fee. Masternode withdrawals show the same figure.
    static let estimatedWithdrawalFeeCredits =
        minimumFeeCredits(target: .transparent) + WithdrawalCoreFee.feeCredits

    /// Fee and Total of the confirm sheet for `amountDuffs` to `target`, both
    /// paid by the identity on top of the amount.
    ///
    /// - `.transparent`: the app's estimate (`estimatedWithdrawalFeeCredits`).
    /// - `.platform`: the reserve held back for the fee, shown as a limit. The
    ///   network charges more than the transition's minimum fee: 1.5 times
    ///   on testnet, 4.8 times at protocol version 16.
    static func confirmCost(amountDuffs: UInt64, target: IdentityWithdrawalTarget) -> TransferCost {
        switch target {
        case .transparent:
            return .estimatedOnTop(amountDuffs: amountDuffs, feeCredits: estimatedWithdrawalFeeCredits)
        case .platform:
            return .limitOnTop(amountDuffs: amountDuffs, feeCredits: feeReserveCredits(target: .platform))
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
    /// `errorMessage`), failed (`errorMessage` carries the reason) or sent
    /// with an unknown outcome (`submittedUnconfirmed`) — the same contract as
    /// `IdentityTopUpViewModel.topUp`'s nil.
    func withdraw(
        identityId: Data,
        amountCredits: UInt64,
        target: IdentityWithdrawalTarget
    ) async -> Bool {
        guard !isProcessing else { return false }
        // The runner keeps one instance: an earlier outcome must not answer for this attempt.
        submittedUnconfirmed = false
        errorMessage = nil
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

        let recordedBefore = target == .transparent
            ? Self.recordedOperations(walletId: wallet.walletId).map { Set($0.map(\.id)) } : nil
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
            let record = recordedBefore.flatMap { before in
                Self.newWithdrawal(
                    of: identityId, in: Self.recordedOperations(walletId: wallet.walletId) ?? [], besides: before)
            }
            let proven = SpendFailureProof.sentNothing(error, afterSpendCall: spendCalled)
            switch Self.failure(for: error, target: target, record: record?.status, sentNothing: proven) {
            case .unconfirmed:
                submittedUnconfirmed = true
            case .failed(let message):
                errorMessage = message
                failureSentNothing = proven || record?.status == .cannotLand
            }
            DWLogger.log("Identity withdrawal: failed (\(type(of: AssetLockInputLimit.innermost(error)))), "
                + "spend called: \(spendCalled), sent nothing: \(failureSentNothing), "
                + "result unknown: \(submittedUnconfirmed)")
            return false
        }
    }

    /// How a withdrawal that threw ended.
    enum Failure: Equatable {
        /// It may have been sent, and nothing settled what became of it.
        case unconfirmed
        case failed(message: String)
    }

    /// Reads the SDK's own answer on whether the withdrawal may still
    /// execute: the error's payment class and, because a withdrawal proved to
    /// have failed carries the same class as one still open, `record`, where
    /// the wallet's pending operation of this withdrawal stands. A record not
    /// found or not read leaves the outcome unknown, whatever a node answered.
    /// A credit transfer (`.platform`) keeps no record, so there the network's
    /// verdict the error carries decides. `sentNothing` is the error's own
    /// proof (`SpendFailureProof`); an unclassified error has none and may
    /// have been sent. `nil` reads the proof as after the spend call.
    static func failure(
        for error: Error, target: IdentityWithdrawalTarget, record: PendingOperationStatus?,
        sentNothing: Bool? = nil
    ) -> Failure {
        if sentNothing ?? SpendFailureProof.sentNothing(error, afterSpendCall: true) {
            return .failed(message: userFacingMessage(for: error))
        }
        switch record {
        case .failedPaid(_, let code)?:
            return .failed(message: refusedMessage(code: code))
        case .cannotLand?:
            return .failed(message: String(
                localized: "The withdrawal did not go through. The amount is still in your Identity. Please try again.",
                comment: "Identity withdrawal — proved never to execute"))
        case nil where target == .platform
            && (isBalanceTooLow(error) || PlatformRefusal.consensusError(in: error) != nil):
            return .failed(message: userFacingMessage(for: error))
        default:
            return .unconfirmed
        }
    }

    private static func refusedMessage(code: UInt32) -> String {
        let refused = String(
            localized: "The network refused the withdrawal and charged its fee. The amount is still in your Identity.",
            comment: "Identity withdrawal — failed in a block that charged for it")
        guard PlatformRefusal(code: code) == .identityBalanceTooLow else { return refused }
        return [refused, balanceTooLowMessage].joined(separator: " ")
    }

    /// The wallet's pending operations; `nil` when they could not be read.
    private static func recordedOperations(walletId: Data) -> [PendingOperation]? {
        try? SwiftDashSDKHost.shared.manager?.pendingOperations(walletId: walletId)
    }

    /// The record this withdrawal made: the one of `identityId` that is in
    /// `operations` and was not among the ids recorded before it. `nil` when
    /// there is none, or more than one and nothing tells which is this one's.
    static func newWithdrawal(
        of identityId: Data, in operations: [PendingOperation], besides recordedBefore: Set<Data>
    ) -> PendingOperation? {
        let new = operations.filter {
            $0.kind == .identityCreditWithdrawal(identityId: identityId) && !recordedBefore.contains($0.id)
        }
        return new.count == 1 ? new[0] : nil
    }

    /// Wording for a failed withdrawal: Platform's balance refusal
    /// (`IdentityInsufficientBalanceError`, possible when the balance moved
    /// between Continue and Confirm — the reserve above keeps Max itself clear
    /// of it), an earlier withdrawal the SDK holds this one for, and the
    /// refusals `PlatformRefusal` words; everything else keeps the SDK's own
    /// description.
    ///
    /// TODO(SwiftDashSDK): a node's refusal of a withdrawal to Core still
    /// arrives as untyped text, classed as possibly sent, so it reads as an
    /// unknown outcome.
    static func userFacingMessage(for error: Error) -> String {
        if isBalanceTooLow(error) { return balanceTooLowMessage }
        switch error {
        case PlatformWalletError.pendingOperationInProgress:
            return String(
                localized: "An earlier withdrawal from your Identity is still being confirmed. Nothing was sent now. Wait for it to finish, then try again.",
                comment: "Identity withdrawal — refused while the outcome of an earlier one is unknown")
        case PlatformWalletError.earlierOperationExecuted:
            return String(
                localized: "An earlier withdrawal from your Identity went through, so nothing was sent now. Check your balance before you withdraw again.",
                comment: "Identity withdrawal — an earlier one turned out to have executed")
        default:
            return PlatformRefusal.text(for: error)
        }
    }

    private static var balanceTooLowMessage: String {
        String(
            localized: "Your Identity balance can't cover this amount plus the network fee. Enter a smaller amount and try again.",
            comment: "Identity withdrawal — Platform refused the amount as more than the balance can cover")
    }

    private static func isBalanceTooLow(_ error: Error) -> Bool {
        if case .insufficientIdentityCredits? = error as? PlatformWalletError { return true }
        return PlatformRefusal.of(error) == .identityBalanceTooLow
    }

    /// Credits → the wallet's own Platform address of the type the network
    /// credits at its proved protocol version; nothing is sent while that
    /// version is unknown.
    private func transferToOwnPlatformAddress(
        identityId: Data,
        amountCredits: UInt64,
        wallet: ManagedPlatformWallet,
        signer: KeychainSigner
    ) async throws {
        let coordinator = PlatformAddressSyncCoordinator.shared
        guard let addressesWalletId = coordinator.derivedAddressesWalletId else {
            throw WithdrawError.noPlatformReceiveAddress
        }
        let destination: PlatformAddressSyncCoordinator.OwnFundingAddress
        do {
            destination = try coordinator.ownFundingAddress(verifiedVersion: coordinator.verifiedProtocolVersion)
        } catch let refusal as PlatformRecipientPolicy.OwnFundingRefusal {
            throw refusal
        } catch {
            // Typed so the generic catch surfaces THIS message instead of
            // overwriting it with an unrelated one.
            throw WithdrawError.noPlatformReceiveAddress
        }
        spendCalled = true
        let storageBytes = destination.storageBytes
        switch destination.type {
        case .classical:
            try await IdentityCreditSpend.transfer(
                wallet: wallet, identityId: identityId,
                to: PlatformAddressCreditOutput(
                    addressType: storageBytes[storageBytes.startIndex], hash: Data(storageBytes.dropFirst()),
                    credits: amountCredits),
                platformAddress: destination.bech32m, destinationOwner: .spendingWallet(addressesWalletId),
                signer: signer)
        case .postQuantum:
            try await IdentityCreditSpend.transfer(
                wallet: wallet, identityId: identityId,
                to: PlatformAddressDestinationCredit(
                    destination: PlatformAddressDestination(storageBytes: storageBytes), credits: amountCredits),
                platformAddress: destination.bech32m, destinationOwner: .spendingWallet(addressesWalletId),
                signer: signer)
        }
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

    /// Credits → one typed Platform address (the post-quantum form), `platformAddress` being it in its bech32m form.
    static func transfer(
        wallet: ManagedPlatformWallet, identityId: Data, to destination: PlatformAddressDestinationCredit,
        platformAddress: String, destinationOwner: CreditSendDestinationOwner, signer: KeychainSigner
    ) async throws {
        try await transfer(
            spendingWalletId: wallet.walletId, amountCredits: destination.credits, toPlatformAddress: platformAddress,
            destinationOwner: destinationOwner, ledger: .live
        ) {
            _ = try await wallet.transferCreditsToAddresses(
                fromIdentityId: identityId, destinations: [destination], signer: signer)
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
