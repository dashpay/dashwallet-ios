//
//  ShieldedPoolSpend.swift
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
import SwiftDashSDK

/// The SDK calls that price a spend from the shielded pool and run it. A
/// seam, so a test can see which plan a spend runs.
@MainActor
protocol ShieldedPoolSpending {
    func shieldedPlanSpend(
        walletId: Data, account: UInt32, kind: ShieldedSpendKind,
        amount: ShieldedSpendAmount, coreFeePerByte: UInt32?) async throws -> ShieldedSpendPlan
    func shieldedPlanWithdrawal(
        walletId: Data, account: UInt32, toCoreAddress: String,
        amount: ShieldedSpendAmount, coreFeePerByte: UInt32) async throws -> ShieldedSpendPlan

    func shieldedTransfer(
        walletId: Data, resolver: MnemonicResolver, account: UInt32, recipientRaw43: Data,
        amount: UInt64, memo: String?, plan: ShieldedSpendPlan) async throws
    func shieldedUnshield(
        walletId: Data, resolver: MnemonicResolver, account: UInt32, toPlatformAddress: String,
        amount: UInt64, plan: ShieldedSpendPlan) async throws
    func shieldedWithdraw(
        walletId: Data, resolver: MnemonicResolver, account: UInt32, toCoreAddress: String,
        amount: UInt64, coreFeePerByte: UInt32, plan: ShieldedSpendPlan) async throws
    func shieldedIdentityTopUpFromPool(
        walletId: Data, resolver: MnemonicResolver, account: UInt32, identityId: Data,
        amount: UInt64, plan: ShieldedSpendPlan) async throws
}

extension PlatformWalletManager: ShieldedPoolSpending {}

/// A spend from the shielded pool priced for a confirmation: the notes the SDK
/// would spend now and their exact fee (`ShieldedSpendPlan`). The confirmation
/// shows these figures and the spend runs this plan, so what leaves the pool
/// is what the user confirmed.
struct ShieldedSpendQuote: Equatable {
    /// What the plan is for. A withdrawal's Core fee depends on the script of
    /// its address, so the address belongs to the plan.
    enum Purpose: Equatable {
        case transfer
        case unshield
        case withdrawal(coreAddress: String)
        case identityTopUp

        var feeKind: PlatformWalletManager.ShieldedFeeKind {
            switch self {
            case .transfer: return .transfer
            case .unshield: return .unshield
            case .withdrawal: return .withdrawal
            case .identityTopUp: return .identityTopUpFromPool
            }
        }
    }

    let walletId: Data
    /// The SDK account that pays: 0 for the Shielded balance.
    let account: UInt32
    let purpose: Purpose
    /// What the user asked the recipient to receive.
    let recipientCredits: UInt64
    let plan: ShieldedSpendPlan

    /// What the spend costs on top of `recipientCredits`: the pool fee and,
    /// for a withdrawal, the Core fee it carries (`WithdrawalCoreFee`).
    var feeCredits: UInt64 {
        plan.totalDebited > recipientCredits ? plan.totalDebited - recipientCredits : 0
    }

    /// Prices the spend that delivers `recipientCredits` from the notes the
    /// wallet holds now. Nothing is reserved or sent.
    @MainActor
    static func make(
        on sdk: ShieldedPoolSpending, walletId: Data, account: UInt32 = 0, purpose: Purpose, recipientCredits: UInt64
    ) async throws -> ShieldedSpendQuote {
        let plan: ShieldedSpendPlan
        switch purpose {
        case .withdrawal(let coreAddress):
            plan = try await sdk.shieldedPlanWithdrawal(
                walletId: walletId, account: account, toCoreAddress: coreAddress,
                amount: .exact(WithdrawalCoreFee.grossCredits(forRecipientCredits: recipientCredits)),
                coreFeePerByte: WithdrawalCoreFee.ratePerByte)
        case .transfer:
            plan = try await planned(.transfer, on: sdk, walletId: walletId, account: account, credits: recipientCredits)
        case .unshield:
            plan = try await planned(.unshield, on: sdk, walletId: walletId, account: account, credits: recipientCredits)
        case .identityTopUp:
            plan = try await planned(.identityTopUp, on: sdk, walletId: walletId, account: account, credits: recipientCredits)
        }
        return ShieldedSpendQuote(
            walletId: walletId, account: account, purpose: purpose, recipientCredits: recipientCredits, plan: plan)
    }

    @MainActor
    private static func planned(
        _ kind: ShieldedSpendKind, on sdk: ShieldedPoolSpending, walletId: Data, account: UInt32, credits: UInt64
    ) async throws -> ShieldedSpendPlan {
        try await sdk.shieldedPlanSpend(
            walletId: walletId, account: account, kind: kind, amount: .exact(credits), coreFeePerByte: nil)
    }

    /// `make` for the active wallet.
    @MainActor
    static func current(purpose: Purpose, recipientCredits: UInt64) async throws -> ShieldedSpendQuote {
        guard let manager = SwiftDashSDKHost.shared.manager,
              let walletId = SwiftDashSDKHost.shared.wallet?.walletId
        else { throw ShieldedTransferCoordinator.CoordinatorError.noManager }
        return try await make(
            on: manager, walletId: walletId, purpose: purpose, recipientCredits: recipientCredits)
    }

    /// The active wallet's own receive address as a withdrawal's purpose; `nil`
    /// when none is available.
    @MainActor
    static func ownWithdrawalPurpose() -> Purpose? {
        guard let address = SwiftDashSDKReceiveAddressReader.receiveAddress(), !address.isEmpty else { return nil }
        return .withdrawal(coreAddress: address)
    }

    /// The same spend priced again, right before it runs: the wallet's notes
    /// can have changed since the confirmation. Other notes for the same total
    /// are what the user confirmed; another total throws `shieldedFeeChanged`
    /// with the new figures.
    @MainActor
    func renewed(on sdk: ShieldedPoolSpending) async throws -> ShieldedSpendQuote {
        let now = try await Self.make(
            on: sdk, walletId: walletId, account: account, purpose: purpose, recipientCredits: recipientCredits)
        guard now.plan.totalDebited == plan.totalDebited else {
            throw ShieldedTransferCoordinator.CoordinatorError.shieldedFeeChanged(now)
        }
        return now
    }

    /// What to report when the SDK refused to run this plan because the notes
    /// changed (`PlatformWalletError.shieldedPlanChanged`): the new figures
    /// where they differ from the confirmed ones.
    @MainActor
    func refusalAfterPlanChange(on sdk: ShieldedPoolSpending) async -> ShieldedTransferCoordinator.CoordinatorError {
        do {
            _ = try await renewed(on: sdk)
        } catch let changed as ShieldedTransferCoordinator.CoordinatorError {
            return changed
        } catch {
            // The notes can no longer pay it at all; the next try says why.
        }
        return .shieldedPlanChanged
    }

    /// The text for a spend that could not be priced: what the wallet's notes
    /// cannot cover, else the SDK's typed refusal where it has a sentence,
    /// else a plain retry.
    @MainActor
    static func pricingFailureText(_ error: Error, purpose: Purpose) -> String {
        typealias Failure = ShieldedTransferCoordinator.CoordinatorError
        switch error {
        case let error as Failure:
            return error.localizedDescription
        case PlatformWalletError.shieldedInsufficientBalance:
            return String(localized: "Not enough shielded funds", comment: "Payment from the Shielded balance › Confirm: error when the shielded (private) balance is smaller than the amount plus its fee.")
        case PlatformWalletError.shieldedBalanceHeld:
            return NotSentReason.earlierPaymentPending.localizedMessage
        case PlatformWalletError.shieldedSpendTooManyNotes:
            if let ceiling = ShieldedTransferCoordinator.spendCeilingCredits(feeKind: purpose.feeKind) {
                return Failure.shieldedAmountExceedsBundle(ceiling).localizedDescription
            }
        default:
            break
        }
        return PlatformRefusal.userMessage(for: error) ?? Failure.shieldedPoolFeeUnavailable.localizedDescription
    }
}

/// Runs a priced spend from the shielded pool.
@MainActor
enum ShieldedPoolSpend {
    enum Recipient: Equatable {
        /// A raw 43-byte Orchard address.
        case shielded(raw43: Data)
        /// A bech32m Platform address.
        case platform(address: String)
        case core(address: String)
        case identity(id: Data)
    }

    /// The confirmed quote, when it is for this wallet, purpose and amount;
    /// throws otherwise. A spend without one has no confirmed fee.
    static func confirmed(
        _ quote: ShieldedSpendQuote?, walletId: Data, recipientCredits: UInt64,
        matches: (ShieldedSpendQuote.Purpose) -> Bool
    ) throws -> ShieldedSpendQuote {
        guard let quote, matches(quote.purpose), quote.recipientCredits == recipientCredits else {
            throw ShieldedTransferCoordinator.CoordinatorError.shieldedPoolFeeUnavailable
        }
        guard quote.walletId == walletId else {
            throw ShieldedTransferCoordinator.CoordinatorError.shieldedPlanChanged
        }
        return quote
    }

    /// `quote.renewed(on:)`, with an SDK error wrapped as a transfer failure:
    /// pricing sends nothing, whatever the error says.
    static func renewed(_ quote: ShieldedSpendQuote, on sdk: ShieldedPoolSpending) async throws -> ShieldedSpendQuote {
        do {
            return try await quote.renewed(on: sdk)
        } catch let error as ShieldedTransferCoordinator.CoordinatorError {
            throw error
        } catch {
            throw ShieldedTransferCoordinator.CoordinatorError.transferFailed(error)
        }
    }

    /// Runs exactly `quote.plan`, or throws
    /// `PlatformWalletError.shieldedPlanChanged` with nothing reserved or sent
    /// when the wallet's notes no longer select it.
    static func run(on sdk: ShieldedPoolSpending, quote: ShieldedSpendQuote, recipient: Recipient) async throws {
        try await run(on: sdk, walletId: quote.walletId, account: quote.account, plan: quote.plan, recipient: recipient)
    }

    /// Runs exactly `plan` from `account` of `walletId`, as `run(on:quote:recipient:)` does.
    static func run(
        on sdk: ShieldedPoolSpending, walletId: Data, account: UInt32 = 0, plan: ShieldedSpendPlan, recipient: Recipient
    ) async throws {
        // Per-operation Orchard spend authority (seedless shielded bind); the
        // SDK holds the resolver alive across the FFI call.
        let resolver = MnemonicResolver()
        switch recipient {
        case .shielded(let raw43):
            try await sdk.shieldedTransfer(
                walletId: walletId, resolver: resolver, account: account,
                recipientRaw43: raw43, amount: plan.amount, memo: nil, plan: plan)
        case .platform(let address):
            try await sdk.shieldedUnshield(
                walletId: walletId, resolver: resolver, account: account,
                toPlatformAddress: address, amount: plan.amount, plan: plan)
        case .core(let address):
            try await sdk.shieldedWithdraw(
                walletId: walletId, resolver: resolver, account: account,
                toCoreAddress: address, amount: plan.amount, coreFeePerByte: plan.coreFeePerByte, plan: plan)
        case .identity(let id):
            try await sdk.shieldedIdentityTopUpFromPool(
                walletId: walletId, resolver: resolver, account: account,
                identityId: id, amount: plan.amount, plan: plan)
        }
    }

    /// Tops up an identity with a priced spend and returns its balance after
    /// it. Throws the new figures, with nothing sent, when the notes changed.
    static func topUpIdentity(
        _ identityId: Data, on manager: PlatformWalletManager, quote: ShieldedSpendQuote,
        wallet: ManagedPlatformWallet, balanceBefore: UInt64
    ) async throws -> UInt64 {
        // A failure can have spent or reserved notes too.
        defer { PlatformAddressSyncCoordinator.shared.refreshShieldedBalanceAfterSpend(using: manager) }
        do {
            try await run(on: manager, quote: quote, recipient: .identity(id: identityId))
        } catch PlatformWalletError.shieldedPlanChanged {
            throw await quote.refusalAfterPlanChange(on: manager)
        }
        // The call returns no balance: the SDK writes the proven one to the
        // identity, and leaves it alone when the proof did not name it. The
        // balance is then read from Platform.
        if let proven = try? wallet.managedIdentity(identityId: identityId).getBalance(), proven != balanceBefore {
            return proven
        }
        if let read = try? await wallet.refreshIdentityBalance(identityId: identityId), read != balanceBefore {
            return read
        }
        // Neither showed it yet, but the top-up did land: the expected
        // balance stands until the next refresh.
        return balanceBefore + quote.recipientCredits
    }
}
