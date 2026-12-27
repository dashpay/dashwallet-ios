//
//  EvonodeWithdrawalViewModel.swift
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
import UIKit

// MARK: - OwnerWithdrawalRefusal

/// Plain wording for the SDK's refusals of an owner-key withdrawal whose payout
/// it cannot stand behind. All of them happen before anything is sent. The SDK
/// has no typed code for them, so they are told apart by their message.
enum OwnerWithdrawalRefusal {
    enum Reason: String {
        /// Platform would pay another script than the one on record.
        case payoutDiffers
        /// There is no script to compare, or Platform has no usable payout key.
        case payoutUnverifiable
    }

    /// One exportable line for a withdrawal that did not succeed: whether it may
    /// have been sent, the refusal's reason when it is one, and the error's
    /// type, never its text.
    static func log(_ error: Error, screen: String, role: String) {
        let outcome = PlatformRefusal.isUnconfirmedOutcome(error) ? "unconfirmed" : "not completed"
        let refusal = reason(for: error).map { ", refused \($0.rawValue)" } ?? ""
        DWLogger.log("MASTERNODE :: \(screen) withdrawal \(outcome), role \(role)\(refusal), \(AppLogMessage.errorSummary(error))")
    }

    /// The exportable line for an attempt that ended before the SDK was asked.
    static func logNotStarted(_ why: String, screen: String) {
        DWLogger.log("MASTERNODE :: \(screen) withdrawal not started, \(why)")
    }

    // TODO(platform-error-codes): the SDK has no typed code for these refusals.
    /// `nil` when `error` is not one of these refusals.
    static func reason(for error: Error) -> Reason? {
        guard PlatformRefusal.textMayNameRefusal(error) else { return nil }
        let detail = error.localizedDescription
        if detail.contains("Platform would pay a different script than the registered masternode payout") {
            return .payoutDiffers
        }
        let unverifiable = [
            "cannot verify an owner withdrawal without a single registered payout script",
            "Platform has no usable payout key for this masternode",
        ]
        return unverifiable.contains(where: detail.contains) ? .payoutUnverifiable : nil
    }

    static func message(for error: Error) -> String? {
        switch reason(for: error) {
        case .payoutDiffers:
            return String(
                localized: "Withdrawing with the owner key is blocked: the payout address doesn't match the node's registration. Nothing was sent. If the node has a payout key, use it; otherwise wait for an update.",
                comment: "Masternodes › Withdraw: error when the withdrawal was refused before sending: the payout address differs from the node's registration.")
        case .payoutUnverifiable:
            return String(
                localized: "Withdrawing with the owner key is blocked: the payout address couldn't be verified. Nothing was sent. Refreshing the node's details may help; otherwise use the payout key if the node has one, or wait for an update.",
                comment: "Masternodes › Withdraw: error when the withdrawal was refused before anything was sent, because the payout address could not be checked.")
        case nil:
            return nil
        }
    }
}

// MARK: - EvonodeWithdrawalViewModel

/// Claim (withdraw) an evonode's Platform credits to the Core chain.
///
/// Holds the form state for `EvonodeWithdrawalScreen` and runs the claim:
/// auth gate → `PlatformWalletManager.masternodeWithdraw` (the whole
/// orchestration — identity fetch, key selection, resolver-backed signing,
/// broadcast — lives in Rust behind that one call).
///
/// Which key signs, and whether the destination is editable, comes from the
/// SDK preflight (`MasternodeWithdrawalKeys`) the detail screen fetched:
/// - payout (transfer) key in this wallet ⇒ sign with it, any destination;
/// - otherwise the owner key ⇒ Platform pays the registered payout address
///   and no destination can be chosen.
@MainActor
final class EvonodeWithdrawalViewModel: ObservableObject {
    enum Unit { case dash, fiat }

    enum Phase: Equatable {
        case idle
        case authorizing
        case submitting
        /// The claim was accepted; `remainingCredits` is the identity's new
        /// claimable balance as proven by Platform.
        case success(remainingCredits: UInt64)
        /// The claim was broadcast but its result could not be confirmed
        /// (`PlatformWalletError.masternodeWithdrawalUnconfirmed`). It may
        /// have executed and the identity nonce was consumed — never
        /// re-submit from this state; the detail screen re-reads the balance.
        case submittedUnconfirmed(String)
        /// Definitive failure — nothing executed; safe to try again.
        case failed(String)
    }

    /// Credits per duff (1 DASH = 1e8 duffs = 1e11 credits).
    static let creditsPerDuff: UInt64 = 1000

    /// Headroom kept back from a Max withdrawal so the identity can still pay
    /// the transition fee and the withdrawal can carry the Core fee. A
    /// masternode withdrawal is the same IdentityCreditWithdrawal an identity
    /// Max to Core runs, so it holds back the same reserve: the 0.004 DASH
    /// Platform minimum plus a small margin, plus the Core fee.
    static let feeReserveCredits = IdentityWithdrawViewModel.feeReserveCredits(target: .transparent)

    /// The fee figure shown to the user: the Platform minimum and the Core fee.
    static let estimatedFeeCredits = IdentityWithdrawViewModel.estimatedFeeCredits(target: .transparent)

    /// The least the destination may receive: 1000 duffs
    /// (`system_limits.min_withdrawal_amount`). The protocol's minimum is this
    /// plus the Core fee, which `submit()` adds on top.
    static let minWithdrawalCredits: UInt64 = 1_000_000

    private static let logger = AppLogger(category: "swift-sdk-migration.evonode-withdrawal")

    let masternode: PlatformMasternode
    let keys: MasternodeWithdrawalKeys
    let claimableCredits: UInt64
    /// Owner-key index from the masternode list's address join; forwarded
    /// to the SDK, which verifies it by derivation before using it.
    let ownerKeyIndexHint: UInt32?

    /// Raw keypad text in `unit` (locale separator allowed; "0" = empty).
    @Published var amountText: String = "0" {
        didSet { maxAmountCredits = nil }
    }
    /// Typing unit. Change it through `setUnit(_:)`, which re-expresses the
    /// typed amount in the new unit so its meaning is preserved.
    @Published private(set) var unit: Unit = .dash
    /// Destination address. Starts at the registered payout address; only
    /// editable when `canChooseDestination`.
    @Published var destinationText: String
    @Published private(set) var phase: Phase = .idle

    /// Set by `fillMax()` so a Max claim submits the exact credit amount
    /// rather than a re-parsed (display-rounded) figure. Cleared on any edit.
    @Published private(set) var maxAmountCredits: UInt64?

    init(
        masternode: PlatformMasternode,
        keys: MasternodeWithdrawalKeys,
        claimableCredits: UInt64,
        ownerKeyIndexHint: UInt32? = nil
    ) {
        self.masternode = masternode
        self.keys = keys
        self.claimableCredits = claimableCredits
        self.ownerKeyIndexHint = ownerKeyIndexHint
        destinationText = keys.payoutAddress ?? ""
    }

    // MARK: Keys / destination

    /// The payout (transfer) key is in this wallet ⇒ the destination is free.
    var canChooseDestination: Bool { keys.canChooseDestination }

    /// Which wallet key signs. The transfer key when available (it allows any
    /// destination), else the owner key. `nil` when neither is held — the
    /// detail screen doesn't offer Withdraw in that case.
    var signingKey: MasternodeWithdrawalSigningKey? { keys.preferredSigningKey }

    var payoutAddress: String? { keys.payoutAddress }

    var destinationIsPayoutAddress: Bool {
        guard let payout = keys.payoutAddress else { return false }
        return destinationText.trimmingCharacters(in: .whitespacesAndNewlines) == payout
    }

    var destinationIsValid: Bool {
        destinationText.trimmingCharacters(in: .whitespacesAndNewlines)
            .isValidDashAddressForCurrentNetwork
    }

    /// Shown under the address field once the user typed something invalid.
    var destinationErrorMessage: String? {
        let trimmed = destinationText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !destinationIsValid else { return nil }
        return String(localized: "Not a valid Dash address for this network",
            comment: "Masternodes › Withdraw: error under the address field when the text is not a Dash address of the network the wallet uses (mainnet or testnet).")
    }

    func resetDestinationToPayoutAddress() {
        destinationText = keys.payoutAddress ?? ""
    }

    /// Apply a scanned / pasted value. Accepts a bare address or a
    /// `dash:` payment URI (the address part is used).
    func setDestination(_ raw: String) {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.lowercased().hasPrefix("dash:") {
            value = String(value.dropFirst("dash:".count))
            if let query = value.firstIndex(of: "?") {
                value = String(value[..<query])
            }
        }
        destinationText = value
    }

    func pasteDestination() {
        guard let text = UIPasteboard.general.string else { return }
        setDestination(text)
    }

    // MARK: Amount

    /// Maximum the destination can receive after the fee reserve (whole duffs).
    var maxWithdrawableCredits: UInt64 {
        guard claimableCredits > Self.feeReserveCredits else { return 0 }
        let net = claimableCredits - Self.feeReserveCredits
        return net - net % Self.creditsPerDuff
    }

    var claimableDashFormatted: String {
        (claimableCredits / Self.creditsPerDuff).formattedDashAmountWithoutCurrencySymbol
    }

    var maxWithdrawableDashFormatted: String {
        (maxWithdrawableCredits / Self.creditsPerDuff).formattedDashAmountWithoutCurrencySymbol
    }

    var estimatedFeeDashFormatted: String {
        (Self.estimatedFeeCredits / Self.creditsPerDuff).formattedDashAmountWithoutCurrencySymbol
    }

    private var rawTypedDecimal: Decimal {
        let sanitized = amountText.replacingOccurrences(of: ",", with: ".")
        return Decimal(string: sanitized, locale: Locale(identifier: "en_US_POSIX")) ?? 0
    }

    /// The amount in DASH the user means, whichever unit is being typed.
    var parsedDashAmount: Decimal {
        if let maxAmountCredits {
            return (maxAmountCredits / Self.creditsPerDuff).dashAmount
        }
        let raw = rawTypedDecimal
        switch unit {
        case .dash:
            return raw
        case .fiat:
            guard raw > 0 else { return 0 }
            return (try? CurrencyExchanger.shared.convertToDash(amount: raw, currency: App.fiatCurrency)) ?? 0
        }
    }

    var amountDuffs: UInt64 { parsedDashAmount.plainDashAmount }

    /// What the destination receives: whole duffs × 1000 — always a multiple
    /// of 1000 credits, as Platform requires for a withdrawal. `submit()`
    /// withdraws it plus the Core fee, also a multiple of 1000.
    var amountCredits: UInt64 {
        if let maxAmountCredits { return maxAmountCredits }
        return amountDuffs * Self.creditsPerDuff
    }

    var fiatCurrencyCode: String { App.fiatCurrency }

    var fiatAmountString: String {
        CurrencyExchanger.shared.fiatAmountString(for: parsedDashAmount)
    }

    var amountValidationMessage: String? {
        let credits = amountCredits
        guard credits > 0 else { return nil }
        if maxWithdrawableCredits == 0 {
            return String(
                localized: "The claimable balance is too small to cover the Platform withdrawal fee.",
                comment: "Masternodes › Withdraw: error under the amount when the evonode's withdrawable balance is smaller than the Platform withdrawal fee.")
        }
        if credits > maxWithdrawableCredits {
            return String(localized: "You can withdraw up to \(maxWithdrawableDashFormatted) DASH — the rest stays to cover the Platform fee. Tap Max to use it.",
                comment: "Masternodes › Withdraw: error under the amount. %@ = the largest amount, a Dash number without the currency. Max = the button's title.")
        }
        if credits < Self.minWithdrawalCredits {
            return String(localized: "The minimum withdrawal is \((Self.minWithdrawalCredits / Self.creditsPerDuff).formattedDashAmountWithoutCurrencySymbol) DASH.",
                comment: "Masternodes › Withdraw: error under the amount when it is too small. %@ = the minimum, a Dash number without the currency (e.g. 0.001).")
        }
        return nil
    }

    var amountIsValid: Bool {
        let credits = amountCredits
        return credits >= Self.minWithdrawalCredits && credits <= maxWithdrawableCredits
    }

    var canContinue: Bool {
        signingKey != nil && amountIsValid && destinationIsValid && phase == .idle
    }

    /// Switch the typing unit, converting the displayed amount so the DASH
    /// amount the user meant doesn't change (a typed "1" DASH becomes its
    /// fiat figure, not "1" fiat). A pinned Max stays pinned to the exact
    /// credit amount and is only re-rendered in the new unit.
    func setUnit(_ newUnit: Unit) {
        guard newUnit != unit else { return }
        let pinned = maxAmountCredits
        let dash = parsedDashAmount
        unit = newUnit
        if dash > 0 {
            switch newUnit {
            case .dash:
                amountText = Self.formatTyped(dash, fractionDigits: 8)
            case .fiat:
                let fiat = (try? CurrencyExchanger.shared.convertDash(amount: dash, to: App.fiatCurrency)) ?? 0
                amountText = Self.formatTyped(fiat, fractionDigits: 2)
            }
        } else {
            amountText = "0"
        }
        // `amountText.didSet` cleared the pin — restore it: Max means the
        // exact credit figure regardless of how it is displayed.
        maxAmountCredits = pinned
    }

    func fillMax() {
        let credits = maxWithdrawableCredits
        guard credits > 0 else { return }
        let duffs = credits / Self.creditsPerDuff
        switch unit {
        case .dash:
            amountText = duffs.formattedDashAmountWithoutCurrencySymbol
        case .fiat:
            let fiat = (try? CurrencyExchanger.shared.convertDash(amount: duffs.dashAmount, to: App.fiatCurrency)) ?? 0
            amountText = Self.formatTyped(fiat, fractionDigits: 2)
        }
        // `amountText.didSet` cleared it — pin the exact figure afterwards.
        maxAmountCredits = credits
    }

    static func formatTyped(_ value: Decimal, fractionDigits: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = fractionDigits
        formatter.decimalSeparator = "."
        return formatter.string(from: NSDecimalNumber(decimal: value)) ?? "\(value)"
    }

    // MARK: Signing key label

    /// "Owner key (ProviderOwnerKeys #4)" / "Payout address key" for the
    /// confirmation summary.
    var signingKeyLabel: String {
        switch signingKey {
        case .transfer:
            return String(localized: "Payout address key",
                comment: "Masternodes › Withdraw › confirmation: value of the Signed with row: the withdrawal is signed with the key of the evonode's payout address.")
        case .owner:
            let ownership = PersistentMasternode.keyOwnershipLabel(
                inWallet: keys.ownerKeyInWallet,
                accountType: 9,
                index: keys.ownerKeyIndex ?? 0)
            return String(localized: "Owner key (\(ownership))",
                comment: "Masternodes › Withdraw › confirmation: Signed with value: the evonode's owner key. %@ = where the key is (e.g. in this wallet).")
        case nil:
            return String(localized: "Not available",
                comment: "Tools › masternode screens: shown instead of a value (an address or a key) that could not be read. Adjective phrase.")
        }
    }

    // MARK: Submit

    /// Auth gate, then the claim of `amountCredits` plus the Core fee
    /// (`WithdrawalCoreFee`), which Platform takes out of what it withdraws,
    /// so the destination receives `amountCredits`. Never broadcasts without the user passing
    /// the PIN / biometric prompt. On success `phase` carries the remaining
    /// claimable balance Platform proved after the withdrawal. An ambiguous
    /// outcome (broadcast accepted, result unconfirmed) lands in
    /// `.submittedUnconfirmed` — a terminal state here: the nonce was
    /// consumed, so a retry could withdraw twice.
    func submit() async {
        guard canContinue, let signingKey else { return }
        guard let manager = SwiftDashSDKHost.shared.manager,
              let walletId = SwiftDashSDKHost.shared.wallet?.walletId else {
            OwnerWithdrawalRefusal.logNotStarted("wallet not ready", screen: "wallet")
            phase = .failed(String(localized: "Wallet is not ready. Try again in a moment.",
                comment: "Error message when the wallet is still loading and the action cannot start yet (masternode tools, voting keys). The user should retry shortly."))
            return
        }

        let credits = amountCredits
        let destination = signingKey == .transfer
            ? destinationText.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil

        phase = .authorizing
        let outcome = await AuthenticationGate.authenticate(
            biometric: DWGlobalOptions.sharedInstance().biometricAuthEnabled,
            spendAmount: amountDuffs)
        switch outcome {
        case .ok:
            break
        case .cancelled:
            OwnerWithdrawalRefusal.logNotStarted("authentication cancelled", screen: "wallet")
            phase = .idle
            return
        case .failed, .timedOut:
            OwnerWithdrawalRefusal.logNotStarted("authentication \(outcome)", screen: "wallet")
            phase = .failed(String(localized: "Authentication failed",
                comment: "Tools › Masternode withdrawal: error when the PIN or biometric check before the withdrawal failed."))
            return
        }

        phase = .submitting
        Self.logger.info("🏛️ EVONODE :: withdrawing \(credits, privacy: .private) credits with \(String(describing: signingKey), privacy: .public) key to \(destination ?? "payout address", privacy: .private)")
        do {
            let remaining = try await manager.masternodeWithdraw(
                walletId: walletId,
                proTxHash: masternode.proTxHash,
                amountCredits: WithdrawalCoreFee.grossCredits(forRecipientCredits: credits),
                signingKey: signingKey,
                destinationAddress: destination,
                ownerKeyIndexHint: ownerKeyIndexHint)
            Self.logger.info("🏛️ EVONODE :: withdrawal accepted, remaining \(remaining, privacy: .private) credits")
            phase = .success(remainingCredits: remaining)
        } catch PlatformWalletError.masternodeWithdrawalUnconfirmed(let detail, _) {
            Self.logger.error("🏛️ EVONODE :: withdrawal outcome unconfirmed: \(detail)")
            phase = .submittedUnconfirmed(detail)
        } catch {
            Self.logger.error("🏛️ EVONODE :: withdrawal failed: \(error)")
            OwnerWithdrawalRefusal.log(error, screen: "wallet", role: "\(signingKey)")
            phase = .failed(OwnerWithdrawalRefusal.message(for: error) ?? error.localizedDescription)
        }
    }

    /// Back to the editable state after a DEFINITIVE failure (the form keeps
    /// its values). `.submittedUnconfirmed` is deliberately not resettable —
    /// the user must leave and re-read the balance first.
    func resetAfterFailure() {
        if case .failed = phase {
            phase = .idle
        }
    }
}
