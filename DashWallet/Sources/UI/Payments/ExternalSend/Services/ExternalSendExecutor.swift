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
import os
import SwiftDashSDK
import SwiftData

/// Why `prepare` produced nothing. Each case sends the user back to Send (or blocks Confirm) with nothing broadcast.
enum ExternalSendError: Error, Equatable {
    case authenticationCancelled
    case authenticationFailed
    /// The binding fee could not be worked out: Confirm is blocked and Try again prepares anew.
    case feeUnavailable
    /// The binding fee no longer fits the balance; Send recomputes Max.
    case balanceNotEnough
    /// Only coins still waiting for their confirmations (`confirmingDuffs`) would fund the Core lock: Send says they
    /// are still confirming (`SendAmountError.fundsStillConfirming`); a Max is planned again, which says the same.
    case fundsStillConfirming(confirmingDuffs: UInt64, nothingUsableYet: Bool)
    case balanceUnavailable
    /// A restored wallet's first sync is still running, so no Core-funded send starts.
    case initialRestoreSync
    /// A typed Shielded amount was refused at planning (`ShieldedRefusal`); nothing was built. Send shows its reason
    /// under the amount (`typedReason`) and keeps Continue off only where the refusal says so (`blocksContinue`).
    case amountRefused(ShieldedRefusal)
    /// A refusal that needs no PIN (offline, another send in the one send slot, a stopping wallet, another wallet or
    /// network active), found while preparing: nothing was sent. Confirm reports it as the send's outcome, in its own
    /// words. Confirm's Send reports its own refusals as `ConfirmAuthorization.refused`.
    case refused(NotSentReason)
    /// A Core to Identity send whose owner Send named (the Current identity or someone else's) could not be confirmed
    /// at Continue: the identity context was not ready, Send's read and the live one disagree, or Send named none.
    /// Nothing was prepared; Send says so and Try again reads the Current identity again.
    case identityUnverified
}

/// The Core standard send: builds and signs without broadcasting and without a PIN prompt (Confirm's Send asks).
protocol CoreStandardSending {
    func prepareStandardSend(address: String, amount: UInt64) async throws -> PreparedStandardSend
}

/// A payment request built and signed, not yet POSTed or broadcast. `send` POSTs the Payment and broadcasts, once.
/// `release` gives the request's single-use claim back when the send is discarded before it ran, so the same request
/// can be built again.
@MainActor
final class PreparedPaymentRequestSend {
    /// The transaction's wire-order txid, known once it is signed.
    let txidWire: Data
    let fee: UInt64
    private var sendAction: (() async throws -> SendResult)?
    private var release: (() -> Void)?
    /// The send's own refusals that need no PIN (another send in the one send slot, a stopping wallet, offline):
    /// Confirm's Send runs them before its prompt and again after it (`ExternalSendExecutor.preflight`).
    let checkSendable: () throws -> Void

    init(txidWire: Data, fee: UInt64, sendAction: @escaping () async throws -> SendResult,
         release: @escaping () -> Void = {}, checkSendable: @escaping () throws -> Void = {}) {
        self.txidWire = txidWire
        self.fee = fee
        self.sendAction = sendAction
        self.release = release
        self.checkSendable = checkSendable
    }

    /// Runs the POST + broadcast, once: a second call (or one after `discard`) gets nil.
    func send() async throws -> SendResult? {
        guard let action = sendAction else { return nil }
        sendAction = nil
        release = nil
        return try await action()
    }

    /// Drops the send; one that has not run releases the request's claim.
    fileprivate func discard() {
        sendAction = nil
        release?()
        release = nil
    }
}

/// The Core payment-request send (BIP70): builds and signs the verified request without POSTing the Payment or
/// broadcasting, and without a PIN prompt (Confirm's Send asks).
protocol CorePaymentRequestSending {
    @MainActor
    func preparePaymentRequestSend(_ request: BIP70ConfirmationBox) async throws -> PreparedPaymentRequestSend
}

enum CoreTwoStepResult {
    case completed
    /// The asset lock is recorded and the second step is not confirmed yet.
    case unconfirmed
    /// The second step failed for `after` once the coordinator recorded the asset lock it built: the money is held in
    /// the lock.
    case lockHeld(HeldAssetLock, after: Error)
    /// `assetLockRecorded`: the asset lock exists, so the money has left the source.
    case failed(Error, assetLockRecorded: Bool)
}

/// The asset-lock routes from Core (to Shielded, Platform and Identity). `bindingFeeDuffs` is the fee Confirm showed
/// less the lock transaction's L1 miner fee, which the Core transaction pays on top of the lock; `isMax` is the
/// whole-balance send, which the seam resolves per route. `lockMinerFeeDuffs` is the lock transaction's L1 miner fee
/// Confirm showed: the lock is never built paying more (`assetLockFeeRose`). `paysCurrentIdentity`: on Core to
/// Identity, whether the destination is the Current identity on Send's read (`PreparedExternalSend.paysCurrentIdentity`),
/// which picks the seam's branch; false on the other routes.
protocol CoreTwoStepSending {
    func run(
        route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64, lockMinerFeeDuffs: UInt64,
        isMax: Bool, paysCurrentIdentity: Bool
    ) async -> CoreTwoStepResult
    /// The refusal `run` would meet with the same arguments that needs no PIN and builds nothing, read by the reader
    /// `run` uses, as the error `run` would fail with; nil when there is none. Confirm's Send asks it before its
    /// prompt and again after it (`ExternalSendExecutor.preflight`).
    func refusalBeforeSend(
        route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64, lockMinerFeeDuffs: UInt64,
        isMax: Bool
    ) async -> Error?
}

enum CreditsSendResult {
    case completed
    /// The spend was handed over and its result is not confirmed yet.
    case unconfirmed
    /// `handedOver`: the money has left the source, whatever the error says.
    case failed(Error, handedOver: Bool)
    /// The seam refused to start, so nothing was built or spent.
    case notStarted
}

/// A Shielded spend the SDK planned (`PlatformWalletManager.shieldedPlanSpend`), in credits: the notes it selects,
/// named by `digest`, and their exact fee. `amountCredits` is what the spend reserves for the recipient (a withdrawal's
/// reserve for Core), `recipientCredits` what the recipient receives after a withdrawal's Core fee.
struct PlannedShieldedSpend: Equatable, Sendable {
    let amountCredits: UInt64
    let recipientCredits: UInt64
    let feeCredits: UInt64
    /// What leaves the pool: the amount and the fee.
    let totalDebitedCredits: UInt64
    let digest: Data
    /// The plan the spend runs; nil only for a plan a test made, which the live seam refuses to spend.
    let sdkPlan: ShieldedSpendPlan?

    init(amountCredits: UInt64, recipientCredits: UInt64, feeCredits: UInt64, totalDebitedCredits: UInt64,
         digest: Data, sdkPlan: ShieldedSpendPlan? = nil) {
        self.amountCredits = amountCredits
        self.recipientCredits = recipientCredits
        self.feeCredits = feeCredits
        self.totalDebitedCredits = totalDebitedCredits
        self.digest = digest
        self.sdkPlan = sdkPlan
    }

    init(_ plan: ShieldedSpendPlan) {
        self.init(
            amountCredits: plan.amount, recipientCredits: plan.recipientAmount, feeCredits: plan.fee,
            totalDebitedCredits: plan.totalDebited, digest: plan.digest, sdkPlan: plan)
    }
}

/// Whether an earlier outgoing Shielded spend of the active wallet still confirms, as the app's own records and the
/// credits the SDK holds say: none, one confirming (the published Shielded balance), or not known (the records could
/// not be read).
enum ShieldedSpendWaiting: Equatable {
    case clear
    case waiting(UInt64)
    case unknown
}

/// Why the SDK refused a Shielded spend or its plan, as Continue, Send's Max and the Max at spend read it
/// (`read(_:earlierSpendWaiting:)`, the one reading). Every plan failure is not sent. The wallet folds notes that are
/// short, a store or build failure and an unbound account into one code it does not allow running again
/// (`walletOperation`), which the app cannot tell apart (dashpay/platform#6010); with the app's own earlier spend still
/// confirming it is that spend.
enum ShieldedRefusal: Error, Equatable {
    /// An earlier Shielded spend of this wallet still confirms, as the app's own records say, and the SDK refused with
    /// the fold code: the same records clear it once that spend settles.
    case earlierPaymentPending
    /// Another payment blocks it, as a code of the SDK's own says
    /// (`PlatformWalletError.isNamedBlockedByAnotherPayment`, the recovery codes aside). The app's records do not clear it: only an edit, another source or the next Continue.
    case blockedByAnotherPayment
    /// The fold code with no earlier spend confirming: read as notes that cannot pay the amount and its fee.
    case notesShort
    /// Only more notes than one transition spends would cover the amount (code 78).
    case tooManyNotes
    /// A withdrawal amount outside Platform's bounds after its Core fee (code 79).
    case outsideWithdrawalRange
    /// The notes moved since the plan (code 77, at spend).
    case planChanged
    /// The wallet's Shielded recovery cannot run: its durable record is damaged, or it needs the account and its keys.
    case needsRecovery
    /// A refusal the SDK classes that only an app update lifts: the network's protocol unsupported, a parameter the
    /// FFI refuses.
    case permanent
    /// A Core link's amount, paid from Shielded, would reach the recipient short after the Core fee, even with the
    /// reserve grossed up once by the plan's own quote. The app's policy, not an SDK code: `read` never returns it.
    case recipientShortOfLink
    /// Anything else: the wallet allows running it again, an error raised in Swift before the FFI answered (no class:
    /// the SDK not configured or shut down, no wallet open), or not the SDK's. Try again.
    case unreadable

    static func read(_ error: Error, earlierSpendWaiting: ShieldedSpendWaiting) -> ShieldedRefusal {
        guard let error = error as? PlatformWalletError else { return .unreadable }
        switch error {
        case .shieldedRecoveryCorrupted, .shieldedRecoveryKeysRequired:
            return .needsRecovery
        case .walletOperation, .unknown, .shieldedTipPending, .shieldedIdentityDebitPending,
             .privateContactRequestPending, .publicContactRequestUnconfirmed, .nullPointer, .invalidHandle,
             .invalidIdentifier, .invalidNetwork, .identityNotFound, .identityBalanceUnavailable, .contactNotFound,
             .utf8Conversion, .serialization, .deserialization, .memoryAllocation, .arithmeticOverflow,
             .noSelectableInputs, .coreInsufficientFunds, .assetLockNotTracked, .assetLockAlreadyConsumed,
             .assetLockFundingMismatch, .assetLockInsufficientFunds, .assetLockTooManyInputs,
             .assetLockRecipientMismatch, .assetLockNotChainLocked, .invitationKeysAlreadyRegistered,
             .invitationClaimedByThisWallet, .invitationNotReady, .privateContactRequestNeedsPrivateReply,
             .shieldedBuildRequired, .protocolVersionNotActive, .privateContactPaymentsNotRestored,
             .privateContactRecoveryUnsupported, .privateContactStoreNotRead, .sdkPinnedBelowProtocolVersion,
             .identityLookupFailed, .balanceHistoryInconsistentHeights, .shieldedTipRecipientMismatch, .shieldedBalanceBusy, .walletAlreadyExists, .shieldedBroadcastFailed,
             .shieldedBroadcastUnconfirmed, .shieldedIdentityCreateInputsConsumed, .shieldedSpendUnconfirmed,
             .shieldedNoRecordedAnchor, .shieldedMerkleWitnessUnavailable, .withdrawalAmountOutOfRange,
             .shieldedInsufficientBalance, .transactionBroadcastUnconfirmed, .masternodeWithdrawalUnconfirmed,
             .masternodeListUnavailable, .transactionBroadcastRejected, .addressNonceMismatch, .shutdownIncomplete,
             .spvProcessRestartRequired, .signingKeyUnavailable, .staleReservationToken, .reservationTokenConsumed,
             .reservationWalletMismatch, .notForSale, .priceChanged, .insufficientIdentityCredits,
             .contestedNameNotTradable, .assetLockInputConflict, .assetLockInputContested, .persisterLoadTransient,
             .persisterLoadFatal, .persisterStoreTransient, .persisterStoreFatal, .persisterStoreConstraint,
             .persisterRestore, .notFound, .consensusRejection, .shieldedSpendTooManyNotes,
             .shieldedWithdrawalAmountOutOfRange, .shieldedPlanChanged, .networkProtocolVersionUnsupported,
             .invalidParameter, .assetLockFeeAboveCeiling, .pendingOperationInProgress, .earlierOperationExecuted,
             .keyExchangePending,
             .identityFundingBelowMinimum, .pendingOperationStore, .pendingOperationNotAbandoned,
             .newIdentityClassicalDashPayKeys, .identityUpdateKeysAlreadyHeld, .p2pqkhAddressStorageUnsupported,
             .pendingBatchStoreUnavailable, .pendingBatchNotFound, .pendingBatchLookup, .pendingBatchResolution,
             .assetLockRegistrationSlotMismatch, .identityKeysNotDerivedAtSlot, .addressFeeAboveLimit,
             .newIdentityKeysRefused, .documentTypeClosedToNewDocuments, .identityKeysUpdateRefused,
             .keyExchangeNoShieldedFunds, .keyExchangeShieldedBalanceNotKnown, .keyExchangeSigningKeyMissing,
             .keyExchangeRecipientUnavailable, .keyExchangeAlreadyEstablished, .keyExchangeReadNotSettled,
             .keyExchangeSigningTurnedOff, .assetLockRecipientUnknown, .assetLockConsumptionUnknown,
             .assetLockAbandonedBeforeSend, .invitationVoucherTooSmall, .shieldedTipNameNotFound,
             .shieldedTipNoShieldedAddress, .shieldedTipRecipientChanged, .keyExchangeRequestsUsedUp,
             .contactInfoNotFullyReadable, .shieldedBalanceHeld, .publicContactRequestAlreadyDelivered,
             .unfinishedAssetLocks:
            break
        }
        // The wallet's own earlier spend holds the notes: with one in the app's records, they clear it.
        if case .shieldedBalanceHeld = error, case .waiting = earlierSpendWaiting { return .earlierPaymentPending }
        if error.isNamedBlockedByAnotherPayment { return .blockedByAnotherPayment }
        if error.isNotRetryableFold {
            switch earlierSpendWaiting {
            case .waiting: return .earlierPaymentPending
            case .clear: return .notesShort
            // Without the records the fold code cannot be read as notes short: Try again.
            case .unknown: return .unreadable
            }
        }
        if error.isRetryable { return .unreadable }
        switch error {
        case .shieldedSpendTooManyNotes:
            return .tooManyNotes
        case .shieldedWithdrawalAmountOutOfRange:
            return .outsideWithdrawalRange
        case .shieldedPlanChanged:
            return .planChanged
        // Permanent only as the FFI classes it; the same case raised in Swift (no class) is Try again.
        case .networkProtocolVersionUnsupported, .invalidParameter:
            return error.payment == nil ? .unreadable : .permanent
        // Read above: the recovery codes, a blocking code, or a fold code the wallet allows running again.
        case .walletOperation, .unknown, .shieldedTipPending, .shieldedIdentityDebitPending,
             .privateContactRequestPending, .publicContactRequestUnconfirmed, .shieldedRecoveryCorrupted,
             .shieldedRecoveryKeysRequired, .pendingOperationInProgress, .earlierOperationExecuted, .keyExchangePending,
             .shieldedBalanceHeld, .unfinishedAssetLocks:
            return .unreadable
        case .nullPointer, .invalidHandle, .invalidIdentifier, .invalidNetwork, .identityNotFound,
             .identityBalanceUnavailable, .contactNotFound, .utf8Conversion, .serialization, .deserialization,
             .memoryAllocation, .arithmeticOverflow, .noSelectableInputs, .coreInsufficientFunds, .assetLockNotTracked,
             .assetLockAlreadyConsumed, .assetLockFundingMismatch, .assetLockInsufficientFunds, .assetLockTooManyInputs,
             .assetLockRecipientMismatch, .assetLockNotChainLocked, .invitationKeysAlreadyRegistered,
             .invitationClaimedByThisWallet, .invitationNotReady, .privateContactRequestNeedsPrivateReply,
             .shieldedBuildRequired, .protocolVersionNotActive, .privateContactPaymentsNotRestored,
             .privateContactRecoveryUnsupported, .privateContactStoreNotRead, .sdkPinnedBelowProtocolVersion,
             .identityLookupFailed, .balanceHistoryInconsistentHeights, .shieldedTipRecipientMismatch, .shieldedBalanceBusy, .walletAlreadyExists, .shieldedBroadcastFailed,
             .shieldedBroadcastUnconfirmed, .shieldedIdentityCreateInputsConsumed, .shieldedSpendUnconfirmed,
             .shieldedNoRecordedAnchor, .shieldedMerkleWitnessUnavailable, .withdrawalAmountOutOfRange,
             .shieldedInsufficientBalance, .transactionBroadcastUnconfirmed, .masternodeWithdrawalUnconfirmed,
             .masternodeListUnavailable, .transactionBroadcastRejected, .addressNonceMismatch, .shutdownIncomplete,
             .spvProcessRestartRequired, .signingKeyUnavailable, .staleReservationToken, .reservationTokenConsumed,
             .reservationWalletMismatch, .notForSale, .priceChanged, .insufficientIdentityCredits,
             .contestedNameNotTradable, .assetLockInputConflict, .assetLockInputContested, .persisterLoadTransient,
             .persisterLoadFatal, .persisterStoreTransient, .persisterStoreFatal, .persisterStoreConstraint,
             .persisterRestore, .notFound, .consensusRejection, .assetLockFeeAboveCeiling,
             .identityFundingBelowMinimum, .pendingOperationStore, .pendingOperationNotAbandoned,
             .newIdentityClassicalDashPayKeys, .identityUpdateKeysAlreadyHeld, .p2pqkhAddressStorageUnsupported,
             .pendingBatchStoreUnavailable, .pendingBatchNotFound, .pendingBatchLookup, .pendingBatchResolution,
             .assetLockRegistrationSlotMismatch, .identityKeysNotDerivedAtSlot, .addressFeeAboveLimit,
             .newIdentityKeysRefused, .documentTypeClosedToNewDocuments, .identityKeysUpdateRefused,
             .keyExchangeNoShieldedFunds, .keyExchangeShieldedBalanceNotKnown, .keyExchangeSigningKeyMissing,
             .keyExchangeRecipientUnavailable, .keyExchangeAlreadyEstablished, .keyExchangeReadNotSettled,
             .keyExchangeSigningTurnedOff, .assetLockRecipientUnknown, .assetLockConsumptionUnknown,
             .assetLockAbandonedBeforeSend, .invitationVoucherTooSmall, .shieldedTipNameNotFound,
             .shieldedTipNoShieldedAddress, .shieldedTipRecipientChanged, .keyExchangeRequestsUsedUp,
             .contactInfoNotFullyReadable, .publicContactRequestAlreadyDelivered:
            return .unreadable
        }
    }

    /// What Send shows under a typed amount the refusal sends back to it (`ExternalSendExecutor.continueError`): the
    /// reason, with Continue on (it plans again), or with Continue off for a refusal only an app update lifts
    /// (`.permanent`) and for a link amount the recipient cannot be paid in full (`.recipientShortOfLink`). nil where
    /// Send says the balance is not enough in its own words (`.notesShort`), or Confirm is blocked with Try again instead
    /// (`.planChanged`, `.unreadable`).
    var typedReason: String? {
        switch self {
        case .earlierPaymentPending, .blockedByAnotherPayment:
            return NotSentReason.earlierPaymentPending.localizedMessage
        case .tooManyNotes:
            return Self.tooManyNotesText
        case .outsideWithdrawalRange:
            return Self.outsideWithdrawalRangeText
        case .needsRecovery:
            return Self.needsRecoveryText
        case .permanent:
            return Self.permanentText
        case .recipientShortOfLink:
            return Self.recipientShortOfLinkText
        case .notesShort, .planChanged, .unreadable:
            return nil
        }
    }

    /// Whether Send keeps Continue off for this refusal of a typed amount: only an app update lifts it, or the plan
    /// quotes less for the recipient than the amount (a link's or a typed one; an edit of the amount clears it).
    var blocksContinue: Bool {
        switch self {
        case .permanent, .recipientShortOfLink:
            return true
        case .earlierPaymentPending, .blockedByAnotherPayment, .notesShort, .tooManyNotes, .outsideWithdrawalRange,
             .planChanged, .needsRecovery, .unreadable:
            return false
        }
    }

    static let tooManyNotesText = String(
        localized: "This amount needs more notes than one payment can carry. Send less.", comment: "Send › Enter amount: error when a Shielded payment needs more notes than one payment can carry. Notes = private Shielded coins.")
    /// A sweep the SDK refuses for too many notes: Max has no smaller amount to suggest.
    static let maxTooManyNotesText = String(
        localized: "The Shielded balance is spread over more notes than one payment can carry.",
        comment: "Send › Enter amount: error when Max from Shielded needs more notes than one payment can carry. Notes = private Shielded coins.")
    static let outsideWithdrawalRangeText = String(
        localized: "This amount is outside what Platform allows for a withdrawal after the Core fee.",
        comment: "Send › Enter amount: error when the amount is outside what Platform allows for a withdrawal to Core after the Core fee.")
    static var needsRecoveryText: String { NotSentReason.needsRecovery.localizedMessage }
    static var permanentText: String { NotSentReason.shieldedNeedsUpdate.localizedMessage }
    static let recipientShortOfLinkText = String(
        localized: "From Shielded the recipient would get less than requested.", comment: "Send › Enter amount: error when a payment from Shielded would give the recipient less than the payment link requested.")
}

/// Plans a Shielded-source spend with the SDK. Throws what `shieldedPlanSpend` and `shieldedPlanWithdrawal` throw
/// (`ShieldedRefusal.read`). `toCoreAddress` is a withdrawal's destination, which its plan is made for.
protocol ShieldedSpendPlanning {
    func plan(route: SendRoute, amount: ShieldedSpendAmount, toCoreAddress: String?) async throws -> PlannedShieldedSpend
}

/// The SDK planner over the active wallet's account 0, the account the coordinator spends from. A withdrawal is
/// planned for its destination's own Core script (`shieldedPlanWithdrawal`), at `coreFeePerByte(_:)`: the address
/// and the rate the coordinator then withdraws to and at, so a P2SH destination is planned as it is spent.
struct LiveShieldedSpendPlanner: ShieldedSpendPlanning {
    /// No wallet or manager is open, the route spends no notes, or a withdrawal has no destination: nothing was
    /// planned.
    struct PlanUnavailable: Error {}

    func plan(route: SendRoute, amount: ShieldedSpendAmount, toCoreAddress: String?) async throws
        -> PlannedShieldedSpend {
        do {
            return try await planOnMain(route: route, amount: amount, toCoreAddress: toCoreAddress)
        } catch {
            DWLogger.log("External send: no Shielded plan route=\(route) sweep=\(amount == .sweepAll) "
                + "cause=\(SendDecision.errorName(error))")
            throw error
        }
    }

    @MainActor
    private func planOnMain(route: SendRoute, amount: ShieldedSpendAmount, toCoreAddress: String?) async throws
        -> PlannedShieldedSpend {
        guard let kind = Self.kind(of: route),
              let manager = SwiftDashSDKHost.shared.manager,
              let wallet = SwiftDashSDKHost.shared.wallet
        else { throw PlanUnavailable() }
        switch kind {
        case .withdrawal:
            guard let toCoreAddress else { throw PlanUnavailable() }
            return PlannedShieldedSpend(try await manager.shieldedPlanWithdrawal(
                walletId: wallet.walletId, account: 0, toCoreAddress: toCoreAddress, amount: amount,
                coreFeePerByte: ShieldedTransferCoordinator.withdrawalCoreFeePerByte))
        case .transfer, .unshield, .identityTopUp:
            return PlannedShieldedSpend(try await manager.shieldedPlanSpend(
                walletId: wallet.walletId, account: 0, kind: kind, amount: amount, coreFeePerByte: nil))
        }
    }

    /// The destination a plan of `route` to `destination` is made for: the Core address of a withdrawal; nil for the
    /// other routes.
    nonisolated static func coreAddress(route: SendRoute, destination: Destination) -> String? {
        route == .shieldedToCore ? destination.text : nil
    }

    /// The Core fee rate a plan of `kind` is made at: the coordinator's withdrawal rate for a withdrawal, which runs
    /// at the rate its plan carries (`ShieldedSpendPlan.coreFeePerByte`); none for the other kinds.
    nonisolated static func coreFeePerByte(_ kind: ShieldedSpendKind) -> UInt32? {
        switch kind {
        case .withdrawal: return ShieldedTransferCoordinator.withdrawalCoreFeePerByte
        case .transfer, .unshield, .identityTopUp: return nil
        }
    }

    /// The SDK's spend kind of each Shielded-source route; nil for the others.
    nonisolated static func kind(of route: SendRoute) -> ShieldedSpendKind? {
        switch route {
        case .shieldedToCore: return .withdrawal
        case .shieldedToShielded, .shieldedToContact: return .transfer
        case .shieldedToPlatform: return .unshield
        case .shieldedToIdentity: return .identityTopUp
        case .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform, .platformToCore, .platformToShielded,
             .platformToPlatform, .platformToIdentity, .identityToCore, .identityToPlatform, .identityToIdentity:
            return nil
        }
    }
}

/// The Shielded-source routes and the Platform-source routes to Core, Shielded and Platform destinations.
/// `shieldedPlan` is the SDK plan prepared at Continue for a Shielded source, which the spend runs exactly; nil for a
/// Platform source.
protocol ShieldedPlatformSending {
    func run(
        route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64, isMax: Bool,
        shieldedPlan: PlannedShieldedSpend?
    ) async -> CreditsSendResult
    /// The refusal `run` would meet with the same arguments that needs no PIN and spends nothing, read by the reader
    /// `run` uses, as the error `run` would fail with; nil when there is none. Confirm's Send asks it before its
    /// prompt and again after it (`ExternalSendExecutor.preflight`).
    func refusalBeforeSend(
        route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64, isMax: Bool,
        shieldedPlan: PlannedShieldedSpend?
    ) async -> Error?
}

/// The Platform-source route to an Identity ID (a top-up from the Platform addresses' credits). `destinationOwner` is
/// whose the identity is on the read Confirm showed (`PreparedExternalSend.destinationOwner`), for History's row.
protocol IdentityTopUpFromCreditsSending {
    func run(
        route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64,
        destinationOwner: CreditSendDestinationOwner
    ) async -> CreditsSendResult
}

/// The Identity-source routes (the Current identity's credits to Core, a Platform address or an Identity ID). Amounts,
/// the binding fee and the identity balance are credits. `identityId` is the source identity the send was prepared
/// for. `destinationOwner` is whose the destination is on the read Confirm showed, for History's row.
protocol IdentityCreditsSending {
    func run(
        route: SendRoute, destination: Destination, identityId: Data, amountCredits: UInt64, bindingFeeCredits: UInt64,
        isMax: Bool, destinationOwner: CreditSendDestinationOwner
    ) async -> CreditsSendResult
}

/// The funds of a source the send is checked against, in the unit `AmountRules` counts for that source; nil when
/// they cannot be read.
protocol ExternalSendBalanceReading {
    func spendableBalance(of source: SendSource) async -> UInt64?
}

/// The Core wallet drain as it would run now: the coins it sweeps (confirmed or InstantSend-locked, fewer than the
/// sendable balance counts) and what it pays the recipient, nil when it would pay nothing.
struct CoreDrainPreview: Equatable {
    let candidateDuffs: UInt64
    let recipientDuffs: UInt64?
}

/// Reads the Core drain preview; nil when it cannot be read.
protocol CoreDrainPreviewing {
    func drainPreview() async -> CoreDrainPreview?
}

/// An identity's credits as Platform reports them now, not as the wallet last stored them: nil when the read fails.
protocol IdentityNetworkBalanceReading {
    func networkBalanceCredits(identityId: Data) async -> UInt64?
}

/// Whether a route's funding step can pay an amount, on top of the balance less the fee.
enum SendFundingCheck: Equatable {
    /// The route's balance check is the balance less the fee alone.
    case notChecked
    case fundable
    case notFundable
    /// Platform to Core or to a Platform address: the SDK's answer about sending exactly this amount there, accepted or
    /// not, with its fee, reason and range. A refusal can be temporary: the SDK reports a balance read that failed the
    /// same way.
    case withdrawal(PlatformWithdrawalAmountCheck)
    /// Above the most one transition can carry, in credits: a Shielded spend's ceiling (its notes or the maximum
    /// withdrawal), or Identity to Core's maximum withdrawal; refused at send by the coordinator or `LiveIdentityCreditsSend`.
    case aboveShieldedCeiling(UInt64)
    /// What the funding step draws on could not be read.
    case unknown
    /// A Shielded spend waits for an earlier one still confirming: Send says so; Continue plans again.
    case earlierPaymentPending
}

/// What a route's funding step measures an amount against, read once per source: Platform to Shielded's SDK shield
/// capacity, a Shielded source's one-transition ceiling, Identity to Core's maximum withdrawal (as a ceiling).
enum SendFundingLimit: Equatable {
    /// The route has no such limit.
    case none
    /// What the limit is cannot be established now: the shield preflight threw, or a Shielded source's notes cannot
    /// establish a ceiling (an earlier spend still confirming, the pool reconciling, unread or unpriced). A typed amount
    /// is unknown. (A pool whose notes cannot pay their fee is a ceiling of 0, not this.)
    case unread
    case shieldCapacity(PlatformShieldCapacity)
    /// In credits.
    case shieldedCeiling(UInt64)
    /// An earlier Shielded spend still confirms: the notes cannot establish a ceiling until it settles.
    case earlierSpendWaiting
}

/// The Platform-Payment addresses a Platform to Identity top-up draws on; nil when they cannot be read.
protocol PlatformFundingCandidatesReading {
    func fundingCandidates() async -> [PlatformPaymentIdentityFundingPolicy.Candidate]?
}

/// Whether the funding step a Platform route executes can pay an amount. The aggregate balance check of `prepare`
/// cannot tell: the Platform to Core withdrawal and the Platform to Platform transfer are the SDK's to plan (their
/// addresses, their fee), the Platform to Identity top-up needs the amount plus its fee headroom on its input addresses.
protocol PlatformSendFundingChecking {
    /// Platform to Core: the SDK's preflight of a withdrawal of exactly `amountCredits` (its fee comes on top); nil
    /// when the preflight threw instead of answering.
    func withdrawalCheck(amountCredits: UInt64) async -> PlatformWithdrawalAmountCheck?
    /// Platform to Core Max: the SDK's range for a withdrawal from the account it spends, which carries the most one
    /// withdrawal can carry, or why there is none.
    func withdrawalMaxProbe() async -> PlatformWithdrawalMaxProbe
    /// Platform to Platform: the SDK's preflight of a transfer of exactly `amountCredits` to `destination` (its fee
    /// comes on top); nil when the preflight threw instead of answering.
    func transferCheck(destination: String, amountCredits: UInt64) async -> PlatformWithdrawalAmountCheck?
    /// Platform to Platform Max: the most one transfer to `destination` can carry, or why there is none.
    func transferMaxProbe(destination: String) async -> PlatformWithdrawalMaxProbe
    /// Platform to Identity: the top-up's input planning can fund `amountDuffs`.
    func canFundIdentity(amountDuffs: UInt64) async -> SendFundingCheck
    /// Platform to Shielded: the SDK's shield preflight, the capacity `performShield` checks again at send; nil when
    /// the preflight threw.
    func shieldCapacity() async -> PlatformShieldCapacity?
    /// Shielded sources: the most one transition can carry for `feeKind`, in credits
    /// (`ShieldedTransferCoordinator.spendCeilingCredits`): 0 when no note pays its fee; nil while the notes cannot
    /// establish one, when what is spendable now is not known (`SendFundingLimit.unread`).
    func shieldedSpendCeiling(feeKind: PlatformWalletManager.ShieldedFeeKind) async -> UInt64?
    /// Whether an earlier Shielded spend still confirms, as the app's records say.
    func shieldedSpendWaiting() async -> ShieldedSpendWaiting
}

extension PlatformSendFundingChecking {
    /// A route the SDK's preflight decides (`SendRoute.isDecidedBySDKPreflight`): its answer for exactly `amountDuffs`
    /// to `destination`, kept whole (`.withdrawal`), or unknown when it gave none. The other routes are not checked.
    func sdkCheck(route: SendRoute, destination: Destination, amountDuffs: UInt64) async -> SendFundingCheck {
        guard let subject = route.checkedPlatformSpend else { return .notChecked }
        let (credits, overflow) = amountDuffs.multipliedReportingOverflow(
            by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
        guard !overflow else { return .notFundable }
        let check: PlatformWithdrawalAmountCheck?
        switch subject {
        case .withdrawal: check = await withdrawalCheck(amountCredits: credits)
        case .transfer: check = await transferCheck(destination: destination.text, amountCredits: credits)
        }
        return check.map { .withdrawal($0) } ?? .unknown
    }

    /// The SDK's Max lookup of a route its preflight decides; unasked (`.idle`) on the others.
    func maxProbe(route: SendRoute, destination: Destination) async -> PlatformWithdrawalMaxProbe {
        switch route.checkedPlatformSpend {
        case .withdrawal: return await withdrawalMaxProbe()
        case .transfer: return await transferMaxProbe(destination: destination.text)
        case nil: return .idle
        }
    }

    /// The limit `route`'s funding step measures an amount against (`SendFundingLimit`); Identity to Core's is the
    /// maximum withdrawal, as a ceiling.
    func fundingLimit(route: SendRoute) async -> SendFundingLimit {
        if route == .platformToShielded { return await shieldCapacity().map { .shieldCapacity($0) } ?? .unread }
        if route == .identityToCore { return .shieldedCeiling(IdentityWithdrawViewModel.maximumWithdrawalCredits) }
        guard let feeKind = ExternalSendExecutor.shieldedFeeKind(route) else { return .none }
        // The app's records of earlier spends first: one still confirming says so; records it cannot read leave the
        // ceiling unread (Try again), never read as no earlier spend.
        switch await shieldedSpendWaiting() {
        case .clear: break
        case .waiting: return .earlierSpendWaiting
        case .unknown: return .unread
        }
        guard let ceiling = await shieldedSpendCeiling(feeKind: feeKind) else { return .unread }
        return .shieldedCeiling(ceiling)
    }

    /// `amountDuffs` against `limit`: within the SDK's shield capacity (`PlatformShieldAmountPolicy.canSubmit`), within
    /// the ceiling checked again at send (`rejectIfAboveSpendCeiling`, `LiveIdentityCreditsSend`'s range); unknown
    /// when the limit cannot be established now (`.unread`), unchecked without a limit.
    static func check(amountDuffs: UInt64, against limit: SendFundingLimit) -> SendFundingCheck {
        let (credits, overflow) = amountDuffs.multipliedReportingOverflow(
            by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
        switch limit {
        case .none: return .notChecked
        case .unread: return .unknown
        case .shieldCapacity(let capacity):
            return !overflow && PlatformShieldAmountPolicy.canSubmit(requestedCredits: credits, capacity: capacity)
                ? .fundable : .notFundable
        case .shieldedCeiling(let ceiling):
            return overflow || credits > ceiling ? .aboveShieldedCeiling(ceiling) : .notChecked
        case .earlierSpendWaiting:
            return .earlierPaymentPending
        }
    }

    /// The funding step of `route` for `amountDuffs`, the one check both Send and preparation ask: these routes
    /// execute on less than the aggregate balance. Platform to Core and to a Platform address ask the SDK about exactly
    /// that amount, Platform to Identity needs the amount plus the top-up's fee headroom on its input addresses,
    /// Platform to Shielded needs the amount within the SDK's shield capacity, a Shielded source or Identity to Core
    /// within its ceiling. A Max on a route whose seam spends the whole balance is not checked. `limit` is the source's own
    /// read of the route's `fundingLimit` (Send reads it once per source); preparation reads it here.
    func fundingCheck(route: SendRoute, destination: Destination, amountDuffs: UInt64, isMax: Bool,
                      limit: SendFundingLimit? = nil) async -> SendFundingCheck {
        if isMax && ExternalSendExecutor.seamSpendsWholeBalance(route) { return .notChecked }
        switch route {
        case .platformToCore, .platformToPlatform:
            return await sdkCheck(route: route, destination: destination, amountDuffs: amountDuffs)
        case .platformToIdentity: return await canFundIdentity(amountDuffs: amountDuffs)
        case .platformToShielded, .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform,
             .shieldedToIdentity, .identityToCore:
            var known = limit
            if known == nil { known = await fundingLimit(route: route) }
            return Self.check(amountDuffs: amountDuffs, against: known ?? .none)
        case .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform, .identityToPlatform, .identityToIdentity:
            return .notChecked
        }
    }
}

/// The wallet and network a send is prepared under; the send is refused when either differs at dispatch.
/// `generation` counts the runtime's active-wallet changes, so a switch away and back (A → B → A) while the send was
/// prepared also differs, although wallet and network read the same again.
struct ExternalSendContext: Equatable {
    let walletId: Data?
    let network: WalletEnvironment.NetworkKind
    var generation: UInt64 = 0

    /// The active wallet of the running network, resolved through `WalletEnvironment`.
    @MainActor
    static func current() -> ExternalSendContext {
        let network = WalletEnvironment.networkKind
        return ExternalSendContext(
            walletId: WalletEnvironment.activeWalletId(for: network), network: network,
            generation: SwiftDashSDKWalletRuntime.activeWalletGeneration)
    }
}

/// A send built for the exact amount with its binding fee, not yet broadcast. `discard` releases it.
@MainActor
final class PreparedExternalSend {
    enum Plan {
        /// `callbackScheme` is the sender of a dash: link another app opened, told once the transaction was sent.
        case standard(PreparedStandardSend, callbackScheme: String? = nil)
        case paymentRequest(PreparedPaymentRequestSend)
        case routed(destination: Destination)
    }

    let route: SendRoute
    let amount: UInt64
    /// What the recipient receives, in duffs: `amount` (a withdrawal to Core carries its Core fee on top).
    let recipientAmount: UInt64
    /// The amount or fee, in duffs, was rounded from the plan's credits: Confirm shows them as an estimate.
    let isRounded: Bool
    /// The amount itself (a Max's sweep) was rounded down to duffs: Confirm marks the amount as an estimate too.
    let isAmountRounded: Bool
    let fee: UInt64
    /// The part of `fee` a Core asset lock pays the L1 miners; 0 on every other route.
    let assetLockMinerFee: UInt64
    let isMax: Bool
    /// The SDK plan of a Shielded-source spend; nil on every other route.
    let shieldedPlan: PlannedShieldedSpend?
    /// The Core to Core transaction's wire-order txid, read when the send is prepared so it outlives the plan;
    /// nil for the routed sends.
    let txidWire: Data?
    /// The x-callback-url of the app that opened the link (a merchant's, for a payment request), set only once the
    /// Core to Core send succeeded; the flow opens it.
    private(set) var callbackURL: URL?
    /// The wallet and network the executor prepared the send under; nil for a send built outside it.
    fileprivate(set) var context: ExternalSendContext?
    /// The Current identity an Identity-source send was prepared for, read before its balance check; nil on the other
    /// routes, or when there was no Current identity.
    fileprivate(set) var sourceIdentityId: Data?
    /// The Current identity Continue verified a Core to Identity send's owner against (`destinationOwner`); nil on the
    /// other routes, or when there was none. `isStillPreparedFor` refuses the send once it changed.
    fileprivate(set) var topUpCurrentIdentityId: Data?
    /// Whether a Core to Identity send pays the Current identity: Send's read (`destinationOwner`, the one Confirm
    /// shows), which Continue verified. It drives Confirm's fee check (`heldFeesAreWithin`) and the seam's branch
    /// (`LiveCoreTwoStepSend`): the Current identity's own top-up takes no miner fee ceiling, someone else's is held to
    /// the confirmed one. False on the other routes.
    var paysCurrentIdentity: Bool {
        guard route == .coreToIdentity else { return false }
        switch destinationOwner {
        case .spendingWallet: return true
        case .someoneElse, .unknownToSite: return false
        }
    }
    /// Whose the destination is on Send's read, the one Confirm shows (`SendAmountRequest.destinationOwner`).
    fileprivate(set) var destinationOwner: CreditSendDestinationOwner = .unknownToSite
    private var plan: Plan?
    /// Whether a `send` took the plan, as opposed to `discard`.
    private var planTakenBySend = false
    /// Whether the holder passed the PIN / biometric prompt of Confirm's Send (`ExternalSendExecutor.authorize`);
    /// `send` refuses a send without it.
    fileprivate(set) var isAuthorized = false
    /// Whether the send's one outcome line was written (`ExternalSendExecutor.report`): by a refusal before Confirm's
    /// prompt or by `send`. No second line is written for it.
    fileprivate(set) var reported = false

    init(route: SendRoute, amount: UInt64, recipientAmount: UInt64? = nil,
         fee: UInt64, isRounded: Bool = false, isAmountRounded: Bool = false, assetLockMinerFee: UInt64 = 0,
         isMax: Bool, shieldedPlan: PlannedShieldedSpend? = nil, plan: Plan) {
        self.route = route
        self.amount = amount
        self.recipientAmount = recipientAmount ?? amount
        self.isRounded = isRounded
        self.isAmountRounded = isAmountRounded
        self.fee = fee
        self.assetLockMinerFee = assetLockMinerFee
        self.isMax = isMax
        self.shieldedPlan = shieldedPlan
        switch plan {
        case .standard(let transaction, _): txidWire = transaction.txidWire
        case .paymentRequest(let request): txidWire = request.txidWire
        case .routed: txidWire = nil
        }
        self.plan = plan
    }

    /// The plan, once: a second call (or one after `discard`) gets nil.
    fileprivate func takePlan() -> Plan? {
        defer { plan = nil }
        return plan
    }

    /// `takePlan` for a send, which remembers that the plan went to a send.
    fileprivate func takePlanForSend() -> Plan? {
        let taken = takePlan()
        if taken != nil { planTakenBySend = true }
        return taken
    }

    /// Whether a send took the plan, so its result is not known here.
    fileprivate var sendTookPlan: Bool { planTakenBySend }

    /// Whether the plan is still here: neither a send took it nor `discard` dropped it.
    fileprivate var holdsPlan: Bool { plan != nil }

    /// The destination of a routed plan still held; nil for the other plans and once the plan is gone.
    fileprivate var routedDestination: Destination? {
        guard case .routed(let destination)? = plan else { return nil }
        return destination
    }

    /// The plan's own refusals that need no PIN (a Core transaction's or a payment request's `checkSendable`); a routed
    /// send has none of its own. A plan already taken or discarded is refused.
    fileprivate func checkSendable() throws {
        switch plan {
        case let .standard(transaction, _)?: try transaction.checkSendable()
        case .paymentRequest(let request)?: try request.checkSendable()
        case .routed?: break
        case nil: throw ExternalSendError.refused(.failed)
        }
    }

    fileprivate func opens(_ url: URL?) { callbackURL = url }

    /// Called once when a Core asset-lock send is still running `ExternalSendExecutor.slowNetworkDelay` after it
    /// started: the lock is waiting for the network's proof, which can take minutes. Confirm then lets the holder
    /// leave while the send finishes.
    var onSlowNetwork: (() -> Void)?

    fileprivate func reportSlowNetwork() {
        let report = onSlowNetwork
        onSlowNetwork = nil
        report?()
    }
}

/// How Confirm's Send ended before anything was sent (`ExternalSendExecuting.authorize`).
enum ConfirmAuthorization {
    /// The checks that need no PIN passed and the holder passed the prompt: `send` may run.
    case authorized
    /// A check that needs no PIN refused the send before the prompt: nothing was sent, the prepared send is
    /// discarded and its one outcome line is written. The outcome keeps the class its error reads as.
    case refused(SendOutcome)
    /// The prompt was cancelled, failed or timed out: nothing was sent and no outcome line is written.
    case promptRefused
    /// The prepared send was discarded (Cancel, a close of the flow) while the checks or the prompt ran: nothing was
    /// sent, nobody waits for an outcome, and no outcome line is written.
    case abandoned
}

@MainActor
protocol ExternalSendExecuting: AnyObject {
    /// `sweepCredits`: the Shielded sweep plan's exact credits on a Shielded Max (`SendAmountRequest.sweepCredits`).
    /// `destinationOwner`: whose the destination is on Send's read, the one Confirm shows
    /// (`SendAmountRequest.destinationOwner`); History's row of a credit send keeps it.
    func prepare(
        route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool, sweepCredits: UInt64?,
        destinationOwner: CreditSendDestinationOwner
    ) async throws -> PreparedExternalSend
    /// Confirm's Send up to its prompt: the refusals that need no PIN first (`.refused`), then the PIN / biometric
    /// prompt for the whole debit. `promptOpens` is called right before the prompt is asked for, after every check
    /// passed. A prompt the holder did not pass keeps the prepared send (`.promptRefused`).
    func authorize(_ prepared: PreparedExternalSend, promptOpens: @escaping @MainActor () -> Void) async
        -> ConfirmAuthorization
    func send(_ prepared: PreparedExternalSend) async -> SendOutcome
    func discard(_ prepared: PreparedExternalSend)
}

extension ExternalSendExecuting {
    func authorize(_ prepared: PreparedExternalSend) async -> ConfirmAuthorization {
        await authorize(prepared, promptOpens: {})
    }
}

/// Prepares the exact send with its binding fee on Continue, without a prompt; Confirm's Send authenticates for the
/// whole debit (`authorize`, ADR-0093) and only then `send` broadcasts.
/// Every route with a source is wired; Identity to Shielded and Identity to its own identity have no route (ADR-0041).
@MainActor
final class ExternalSendExecutor: ExternalSendExecuting {
    private let standardSend: CoreStandardSending
    private let paymentRequestSend: CorePaymentRequestSending
    private let twoStep: CoreTwoStepSending
    private let creditsSend: ShieldedPlatformSending
    private let identityTopUp: IdentityTopUpFromCreditsSending
    private let identityCredits: IdentityCreditsSending
    private let fees: SendFeeEstimating
    private let balances: ExternalSendBalanceReading
    private let identityNetworkBalance: IdentityNetworkBalanceReading
    private let drainPreview: CoreDrainPreviewing
    private let platformFunding: PlatformSendFundingChecking
    private let shieldedPlans: ShieldedSpendPlanning
    /// Whether an earlier Shielded spend still confirms (`ShieldedTransferCoordinator.spendWaitingForConfirmation`).
    private let shieldedSpendWaiting: @MainActor () -> ShieldedSpendWaiting
    private let isNewDrainOffered: @MainActor () -> Bool
    private let prompt: any SendAuthenticationPrompting
    private let isBlockedByInitialRestoreSync: () -> Bool
    private let currentContext: @MainActor () -> ExternalSendContext
    private let currentIdentityId: @MainActor () -> Data?
    /// The Current identity as far as it is known (`DWCurrentUserIdentityInfo.knownCurrentIdentity`, the predicate
    /// Send's read uses too), which a Core top-up's owner is verified against.
    private let topUpIdentityRead: @MainActor () -> KnownCurrentIdentity
    /// Writes a send's outcome line (`SendDecision.logLine`).
    private let logOutcome: (SendOutcome, String) -> Void
    private let slowNetworkDelay: Duration
    private let paymentNetwork: @MainActor () -> PaymentNetwork?
    /// The miner fee to confirm for a Core asset lock of the given duffs, the ceiling the SDK holds the build to:
    /// `AssetLockFeeQuote`, as the old screens confirm it (it carries a fee the SDK refused). nil when the coins cannot
    /// be read or cannot cover the lock.
    private let lockQuote: @MainActor (UInt64) -> AssetLockFeeQuote.Answer
    /// A Core lock's Max after the given Platform fee (`AssetLockFeeQuote.maxLock` on the pooled coins now).
    private let maxLock: @MainActor (UInt64) -> AssetLockFeeQuote.MaxAnswer
    /// The Core asset-lock routes' own refusals that need no PIN and read nothing over the network
    /// (`LiveCoreTwoStepSend.lockRefusal`): route, amount, the Platform fee the lock carries, Max.
    private let assetLockRefusal: @MainActor (SendRoute, UInt64, UInt64, Bool) -> Error?
    /// The app's offline check (`WalletSendService.ensureOnline`), for the routes whose plan carries none.
    private let ensureOnline: @MainActor () throws -> Void
    /// The protocol version the network proved, nil while unknown: a Platform recipient is judged by it at Continue
    /// and before and after the PIN (`SendPairPolicy.recipientRefusal`).
    private let verifiedProtocolVersion: @MainActor () -> UInt32?
    /// The private address a contact is paid at, read again at Continue and before and after the PIN (`contactRefusal`).
    private let contactAddresses: ContactRequestAddressReading
    /// What the last read of the contact requests left (`SwiftDashSDKContactsService.keyExchangeRead`).
    private let keyExchangeRead: @MainActor () -> KeyExchangeRead?
    /// How long the reads of `preflight` may take before the send is refused (`preflightTimedOut`).
    private let preflightDeadline: Duration

    init(
        standardSend: CoreStandardSending = LiveCoreStandardSend(),
        paymentRequestSend: CorePaymentRequestSending = LiveCorePaymentRequestSend(),
        twoStep: CoreTwoStepSending = LiveCoreTwoStepSend(),
        creditsSend: ShieldedPlatformSending = LiveShieldedPlatformSend(),
        identityTopUp: IdentityTopUpFromCreditsSending = LiveIdentityTopUpFromCredits(),
        identityCredits: IdentityCreditsSending = LiveIdentityCreditsSend(),
        fees: SendFeeEstimating = ExternalSendFeeEstimator(),
        balances: ExternalSendBalanceReading = LiveExternalSendBalances(),
        identityNetworkBalance: IdentityNetworkBalanceReading = LiveIdentityNetworkBalance(),
        drainPreview: CoreDrainPreviewing = LiveCoreDrainPreview(),
        platformFunding: PlatformSendFundingChecking = LivePlatformSendFunding(),
        shieldedPlans: ShieldedSpendPlanning = LiveShieldedSpendPlanner(),
        shieldedSpendWaiting: @escaping @MainActor () -> ShieldedSpendWaiting = {
            ShieldedTransferCoordinator.spendWaitingForConfirmation()
        },
        isNewDrainOffered: @escaping @MainActor () -> Bool = { CoreShieldedDrainService.isNewDrainOfferedNow },
        prompt: any SendAuthenticationPrompting = AuthenticationService.shared,
        isBlockedByInitialRestoreSync: @escaping () -> Bool = {
            WalletSendService.isCoreSpendBlockedByInitialRestoreSync
        },
        currentContext: @escaping @MainActor () -> ExternalSendContext = { ExternalSendContext.current() },
        currentIdentityId: @escaping @MainActor () -> Data? = {
            DWCurrentUserIdentityInfo.shared.refreshedSnapshot().identityId
        },
        topUpIdentityRead: @escaping @MainActor () -> KnownCurrentIdentity = {
            DWCurrentUserIdentityInfo.shared.knownCurrentIdentity()
        },
        logOutcome: @escaping (SendOutcome, String) -> Void = { DWLogger.log($1) },
        slowNetworkDelay: Duration = .seconds(20),
        paymentNetwork: @escaping @MainActor () -> PaymentNetwork? = { try? PaymentNetworkResolver.current() },
        lockQuote: @escaping @MainActor (UInt64) -> AssetLockFeeQuote.Answer = { AssetLockFeeQuote.quote(lockDuffs: $0) },
        maxLock: @escaping @MainActor (UInt64) -> AssetLockFeeQuote.MaxAnswer = {
            AssetLockFeeQuote.maxLock(coins: AssetLockFeeQuote.pooledCoins(), platformFeeDuffs: $0)
        },
        assetLockRefusal: @escaping @MainActor (SendRoute, UInt64, UInt64, Bool) -> Error? = {
            LiveCoreTwoStepSend.lockRefusal(route: $0, amount: $1, platformFeeDuffs: $2, isMax: $3)
        },
        ensureOnline: @escaping @MainActor () throws -> Void = { try WalletSendService.ensureOnline() },
        verifiedProtocolVersion: @escaping @MainActor () -> UInt32? = { LiveProtocolVersion().verifiedVersion },
        contactAddresses: ContactRequestAddressReading = LiveContactRequestAddressReader(),
        keyExchangeRead: @escaping @MainActor () -> KeyExchangeRead? = {
            SwiftDashSDKContactsService.shared.keyExchangeRead
        },
        // As long as the app's other network reads wait (`PaymentProtocolTransport.timeout`).
        preflightDeadline: Duration = .seconds(30)
    ) {
        self.lockQuote = lockQuote
        self.maxLock = maxLock
        self.assetLockRefusal = assetLockRefusal
        self.ensureOnline = ensureOnline
        self.verifiedProtocolVersion = verifiedProtocolVersion
        self.contactAddresses = contactAddresses
        self.keyExchangeRead = keyExchangeRead
        self.preflightDeadline = preflightDeadline
        self.standardSend = standardSend
        self.paymentRequestSend = paymentRequestSend
        self.twoStep = twoStep
        self.creditsSend = creditsSend
        self.identityTopUp = identityTopUp
        self.identityCredits = identityCredits
        self.fees = fees
        self.balances = balances
        self.identityNetworkBalance = identityNetworkBalance
        self.drainPreview = drainPreview
        self.platformFunding = platformFunding
        self.shieldedPlans = shieldedPlans
        self.shieldedSpendWaiting = shieldedSpendWaiting
        self.isNewDrainOffered = isNewDrainOffered
        self.prompt = prompt
        self.isBlockedByInitialRestoreSync = isBlockedByInitialRestoreSync
        self.currentContext = currentContext
        self.currentIdentityId = currentIdentityId
        self.topUpIdentityRead = topUpIdentityRead
        self.logOutcome = logOutcome
        self.slowNetworkDelay = slowNetworkDelay
        self.paymentNetwork = paymentNetwork
    }

    func prepare(
        route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool, sweepCredits: UInt64?,
        destinationOwner: CreditSendDestinationOwner
    ) async throws -> PreparedExternalSend {
        if route.source == .core, isBlockedByInitialRestoreSync() {
            throw ExternalSendError.initialRestoreSync
        }
        let context = currentContext()
        let identityAtPrepare = route.source == .identity ? currentIdentityId() : nil
        let topUpIdentity = route == .coreToIdentity
            ? try verifyTopUpOwner(destinationOwner, of: destination, walletId: context.walletId) : nil
        let prepared = try await prepareRoute(
            route: route, destination: destination, amount: amount, isMax: isMax, sweepCredits: sweepCredits)
        prepared.context = context
        prepared.sourceIdentityId = identityAtPrepare
        prepared.topUpCurrentIdentityId = topUpIdentity
        prepared.destinationOwner = destinationOwner
        return prepared
    }

    /// Send's read of whose a Core top-up's identity is (`owner`) is the send's one decision; Continue only verifies it
    /// against the live Current identity, read once the identity context is ready, and refuses with nothing prepared
    /// (`identityUnverified`) when it cannot: the context is not ready, Send named the Current identity of another
    /// wallet or one that is not the Current identity now, named someone else's identity that is the Current one, or
    /// named no owner. An unknown owner never sends.
    /// Returns the Current identity it verified against (nil: known to have none).
    private func verifyTopUpOwner(
        _ owner: CreditSendDestinationOwner, of destination: Destination, walletId: Data?
    ) throws -> Data? {
        let currentIdentityId: Data?
        switch topUpIdentityRead() {
        case .unknown:
            DWLogger.log("External send refused: the Current identity is not known yet to check a Core top-up's owner")
            throw ExternalSendError.identityUnverified
        case .none:
            currentIdentityId = nil
        case .identity(let identityId):
            currentIdentityId = identityId
        }
        let destinationId = LiveCoreTwoStepSend.identityId(of: destination)
        let isCurrent = destinationId != nil && destinationId == currentIdentityId
        let verified: Bool
        switch owner {
        case .spendingWallet:
            verified = isCurrent && walletId != nil && owner.spendingWalletId == walletId
        case .someoneElse:
            verified = !isCurrent
        case .unknownToSite:
            verified = false
        }
        guard verified else {
            DWLogger.log("External send refused: Send's owner of a Core top-up's identity does not match the live read")
            throw ExternalSendError.identityUnverified
        }
        return currentIdentityId
    }

    /// What Continue verified a Core top-up's owner against still holds: the Current identity is known and is the
    /// one it was then. Checked before the PIN and as the last check before the seam (`syncRefusal`).
    private func isTopUpOwnerStillVerified(_ prepared: PreparedExternalSend) -> Bool {
        let now: Data?
        switch topUpIdentityRead() {
        case .unknown: return false
        case .none: now = nil
        case .identity(let identityId): now = identityId
        }
        return now == prepared.topUpCurrentIdentityId
    }

    /// Whether preparation refuses a typed amount on `route` only by checks Send makes too (the same fee estimate in
    /// `requireFits`, the same funding step in `requireFundable`, the same SDK preflight in `sdkPreflightFee`), so
    /// Send's own re-check decides it. Core to Core
    /// builds and signs the transaction, whose binding fee Send never sees, and a Shielded source is refused by the
    /// SDK's plan of its notes, which Send never asks for a typed amount, and a typed Core asset lock (to Shielded,
    /// Identity or Platform) is priced by its own miner fee quote (`lockQuote`), which Send's estimate does not use:
    /// Send marks such an amount. Read by
    /// `SendAmountViewModel.confirmReportedNotEnough`, which carries only refusals before anything is sent:
    /// preparation's `balanceNotEnough`, Confirm's Identity reserve check, and a Max not confirmed at send
    /// (`.notSent(.balanceChanged)`). A typed amount refused at send is a Send failed outcome and never reaches it.
    nonisolated static func preparationChecksAsSendDoes(_ route: SendRoute) -> Bool {
        switch route {
        case .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform, .shieldedToCore, .shieldedToShielded,
             .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity:
            return false
        case .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity, .identityToCore,
             .identityToPlatform, .identityToIdentity:
            return true
        }
    }

    private func prepareRoute(
        route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool, sweepCredits: UInt64?
    ) async throws -> PreparedExternalSend {
        switch route {
        case .coreToCore:
            if let request = destination.verifiedRequest {
                return try await preparePaymentRequest(request, amount: amount, isMax: isMax)
            }
            return try await prepareStandard(destination: destination, amount: amount, isMax: isMax)
        case .coreToShielded, .coreToIdentity, .coreToPlatform,
             .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity,
             .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity,
             .identityToCore, .identityToPlatform, .identityToIdentity:
            return try await prepareRouted(
                route: route, destination: destination, amount: amount, isMax: isMax, sweepCredits: sweepCredits)
        }
    }

    func send(_ prepared: PreparedExternalSend) async -> SendOutcome {
        let decision: SendDecision
        // A send that already took the plan may have spent: fail closed, never offer a Retry. That send writes the
        // outcome line, with what really happened; this call writes none.
        if prepared.sendTookPlan {
            return .inFlight
        }
        // Nothing leaves the wallet without the prompt of Confirm's Send.
        guard prepared.isAuthorized else {
            discard(prepared)
            return report(SendDecision(.notSent(.failed), cause: "notAuthorized"), of: prepared)
        }
        // The checks of Confirm's Send again: each can change while the prompt is up. The last of them runs in this
        // main-actor turn, with no await before the plan is taken and its seam called.
        let refusal = await preflight(prepared)
        // Another `send` of this plan took it while the reads ran.
        if prepared.sendTookPlan {
            return .inFlight
        }
        if let refusal {
            discard(prepared)
            return report(refusal, of: prepared)
        }
        switch prepared.takePlanForSend() {
        case nil:
            decision = SendDecision(.notSent(.failed), cause: "noPlan")
        case let .standard(transaction, callbackScheme)?:
            decision = await broadcast(transaction)
            if case .sent = decision.outcome {
                prepared.opens(BIP70PaymentService.makeCallbackURL(
                    scheme: callbackScheme, address: transaction.address,
                    txidHexDisplay: transaction.txHash.hexEncodedString()))
            }
        case .paymentRequest(let request)?:
            decision = await sendPaymentRequest(request, into: prepared)
        case .routed(let destination)?:
            decision = await runRouted(prepared, destination: destination)
        }
        return report(decision, of: prepared)
    }

    /// Logs the send's one outcome line, with its route and what decided it; the one writer of that line. A send
    /// whose line was written already (`PreparedExternalSend.reported`) gets no second one.
    private func report(_ decision: SendDecision, of prepared: PreparedExternalSend) -> SendOutcome {
        if !prepared.reported {
            prepared.reported = true
            logOutcome(decision.outcome, decision.logLine(route: prepared.route, isMax: prepared.isMax))
        }
        return decision.outcome
    }

    func discard(_ prepared: PreparedExternalSend) {
        if case .paymentRequest(let request)? = prepared.takePlan() { request.discard() }
    }

    /// Confirm's Send: the refusals that need no PIN first (`preflight`), then the PIN (or biometrics) for what the
    /// send takes from the source: the amount plus the fee, an identity's credits counted in DASH, so the biometric
    /// spending limit counts the fee too (ADR-0093). A refusal discards the prepared send and writes its outcome line.
    /// The prompt is requested right after the last check (`AuthenticationGate` starts it in its own task).
    func authorize(_ prepared: PreparedExternalSend, promptOpens: @escaping @MainActor () -> Void) async
        -> ConfirmAuthorization {
        let (shownDebit, overflow) = prepared.amount.addingReportingOverflow(prepared.fee)
        // A Shielded plan states its whole debit in credits: rounded up once, not as `amount` (a Max's sweep, rounded
        // down) plus `fee` (rounded up).
        let debit = prepared.shieldedPlan.map { ExternalSendFeeEstimator.duffs($0.totalDebitedCredits) } ?? shownDebit
        if overflow, prepared.holdsPlan {
            discard(prepared)
            return .refused(report(SendDecision(.notSent(.failed), cause: "debitOverflow"), of: prepared))
        }
        if let refusal = await preflight(prepared) {
            // Cancel or a close of the flow discarded the send while the checks ran: nobody waits for an outcome.
            guard prepared.holdsPlan else {
                DWLogger.log("External send: Confirm's Send for \(prepared.route) abandoned before its prompt")
                return .abandoned
            }
            discard(prepared)
            return .refused(report(refusal, of: prepared))
        }
        promptOpens()
        let authentication = await AuthenticationGate.authenticate(
            biometric: DWGlobalOptions.sharedInstance().biometricAuthEnabled,
            spendAmount: prepared.route.source == .identity ? ExternalSendFeeEstimator.duffs(debit) : debit,
            prompt: prompt)
        DWLogger.log("External send: Confirm's prompt for \(prepared.route) ended \(authentication)")
        switch authentication {
        case .ok:
            guard prepared.holdsPlan else { return .abandoned }
            prepared.isAuthorized = true
            return .authorized
        case .cancelled, .failed, .timedOut:
            return .promptRefused
        }
    }

    /// The one choke point of the refusals that need no PIN, run by Confirm's Send before its prompt (`authorize`)
    /// and again by `send` after it: the synchronous gate (`syncRefusal`), the reads over the network within
    /// `preflightDeadline` (`readRefusal`), then the synchronous gate again, so nothing those reads awaited is
    /// trusted. nil when the send may go on.
    private func preflight(_ prepared: PreparedExternalSend) async -> SendDecision? {
        if let refusal = syncRefusal(prepared) { return refusal }
        if let refusal = await readRefusalWithinDeadline(prepared) { return refusal }
        return syncRefusal(prepared)
    }

    /// The refusals that need no await: the wallet, network or Current identity changed; the plan is gone; the plan's
    /// own checks (`checkSendable`); a Platform recipient of a type the network does not credit (ADR-0102); a contact
    /// who cannot be paid privately now (`contactRefusal`); a route
    /// minimum that cannot be read (`routeMinimum` is `.unreadable`), on every route; an amount below the minimum; on
    /// the Core asset-lock routes their own refusals (`assetLockRefusal`); and offline on every other routed send.
    private func syncRefusal(_ prepared: PreparedExternalSend) -> SendDecision? {
        guard isStillPreparedFor(prepared) else { return SendDecision(.notSent(.failed), cause: "contextChanged") }
        // A Core top-up whose owner no longer verifies goes back to Send's identity line, a Max too.
        if prepared.route == .coreToIdentity, !isTopUpOwnerStillVerified(prepared) {
            DWLogger.log("External send refused: the Current identity moved or is not known since Continue")
            return SendDecision(.notSent(.identityUnverified), cause: "ownerUnverified")
        }
        guard prepared.holdsPlan else { return SendDecision(.notSent(.failed), cause: "noPlan") }
        do {
            try prepared.checkSendable()
        } catch {
            return Self.refusalBeforeAnythingRan(error)
        }
        if let refusal = recipientRefusal(prepared.routedDestination) {
            return SendDecision(.notSent(.platformRecipient(refusal)), cause: "platformRecipient")
        }
        if let refusal = contactRefusal(prepared.routedDestination) {
            return SendDecision(.notSent(.contact(refusal)), cause: "contact")
        }
        // The route's minimum could not be read, so the amount cannot be checked: nothing is built. A Max is a Max not
        // confirmed (`notConfirmed`), so Send plans it again.
        if Self.routeMinimum(prepared.route) == .unreadable {
            DWLogger.log("External send refused: the minimum of route=\(prepared.route) could not be read")
            return Self.notConfirmed(prepared, cause: "minimumOutputUnreadable")
        }
        if let refusal = Self.minimumAmountRefusal(prepared) {
            // A Max below the minimum now is a Max not confirmed: Send plans it again, against the minimum.
            return prepared.isMax ? Self.notConfirmed(prepared, cause: "maxBelowMinimum") : .decided(by: refusal)
        }
        switch prepared.route {
        case .coreToShielded, .coreToIdentity, .coreToPlatform:
            if let refusal = assetLockRefusal(
                prepared.route, prepared.amount, Self.twoStepBindingFee(prepared), prepared.isMax) {
                // A Max whose lock is now over the input limit is a Max not confirmed: Send plans it again and says why.
                if prepared.isMax, AssetLockInputLimit.isTooManyInputs(refusal) {
                    return Self.notConfirmed(prepared, cause: "maxOverInputLimit")
                }
                return Self.refusalBeforeAnythingRan(refusal)
            }
        // `checkSendable` checked it.
        case .coreToCore:
            break
        case .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity,
             .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity, .identityToCore,
             .identityToPlatform, .identityToIdentity:
            do {
                try ensureOnline()
            } catch {
                return Self.refusalBeforeAnythingRan(error)
            }
        }
        return nil
    }

    /// Why the network does not credit `destination`'s type of Platform address now; nil for every other destination.
    private func recipientRefusal(_ destination: Destination?) -> PlatformRecipientPolicy.Refusal? {
        destination.flatMap { SendPairPolicy.recipientRefusal($0, verifiedVersion: verifiedProtocolVersion()) }
    }

    /// Why `destination`'s contact must not be paid now, from the wallet's own state; nil for every other destination.
    /// The address is compared with the one the payment was opened with, and is current only while the contact requests
    /// are read to the end. An earlier Shielded spend still confirming, or not known, refuses too: the SDK sends a
    /// second payment to the same address while free notes cover it, so the first could be paid twice.
    private func contactRefusal(_ destination: Destination?) -> ContactPaymentRefusal? {
        guard let destination, let contact = destination.contact else { return nil }
        guard keyExchangeRead() == .complete else { return .requestsNotRead }
        switch contactAddresses.privateAddress(of: contact.identityId) {
        case .notKnown:
            return .requestsNotRead
        case .none:
            return .noAddress
        case .address(let held):
            guard ShieldedDestination.raw43(destination.text) == held else { return .addressChanged }
        }
        return shieldedSpendWaiting() == .clear ? nil : .earlierPaymentConfirming
    }

    /// An app check that ran before anything was built or sent refused the send: not sent, in the words of its reason
    /// where it has one (`preparationError`), otherwise a plain failure.
    private static func refusalBeforeAnythingRan(_ error: Error) -> SendDecision {
        let reason: NotSentReason
        if case .refused(let refused) = preparationError(error) { reason = refused } else { reason = .failed }
        return SendDecision(.notSent(reason), cause: SendDecision.errorName(error))
    }

    /// The refusals read over the network: a Max no longer confirmed (one the SDK planned, an Identity source's), the
    /// seam's own (`refusalBeforeSend`), whose error keeps the class it reads as, then the funds Continue checked
    /// (`fundingRefusal`).
    private func readRefusal(_ prepared: PreparedExternalSend) async -> SendDecision? {
        if let outcome = await platformMaxRefusal(prepared) {
            return SendDecision(outcome, cause: "platformMaxNotConfirmed")
        }
        if let outcome = await identityMaxRefusal(prepared) {
            return SendDecision(outcome, cause: "identityMaxNotConfirmed")
        }
        // Past the deadline the send is refused already: no further reads.
        guard !Task.isCancelled else { return nil }
        if let error = await seamRefusal(prepared) { return .decided(by: error) }
        guard !Task.isCancelled else { return nil }
        return await fundingRefusal(prepared)
    }

    /// Continue's pricing of a routed send (`routedQuote`) made again: the funds or a fee may have moved while
    /// Confirm was open. Funds now short, a quote that cannot be read, and a fee or lock miner fee above the confirmed
    /// one (the prompt would not count it) all refuse with nothing sent (`notConfirmed`). A lower one passes. A Core to Identity send is
    /// held to its Platform fee only: its miner fee is the wallet-wide estimate, which any new coin raises and the SDK
    /// is not held to (dashwallet-ios#1856).
    private func fundingRefusal(_ prepared: PreparedExternalSend) async -> SendDecision? {
        guard isQuotedAgain(prepared), let destination = prepared.routedDestination else { return nil }
        do {
            // Platform to Shielded's capacity is the seam's to judge (`seamRefusal`, asked just before).
            let fresh = try await routedQuote(
                route: prepared.route, destination: destination, amount: prepared.amount, isMax: prepared.isMax,
                seamJudgedCapacity: true)
            guard heldFeesAreWithin(fresh, of: prepared) else { return Self.notConfirmed(prepared, cause: "feeRose") }
            return nil
        } catch ExternalSendError.balanceNotEnough {
            return Self.notConfirmed(prepared, cause: "fundsNotEnough")
        } catch ExternalSendError.feeUnavailable {
            return Self.notConfirmed(prepared, cause: "feeUnread")
        } catch ExternalSendError.fundsStillConfirming {
            return Self.notConfirmed(prepared, cause: "fundsConfirming")
        } catch {
            return Self.notConfirmed(prepared, cause: "fundsUnread")
        }
    }

    /// What Confirm's Send could not confirm again, with nothing sent: a Max ends `.balanceChanged`, so Send plans it
    /// again behind Send failed; a typed amount fails.
    private static func notConfirmed(_ prepared: PreparedExternalSend, cause: String) -> SendDecision {
        SendDecision(.notSent(prepared.isMax ? .balanceChanged : .failed), cause: cause)
    }

    /// Whether the fees of `fresh` that Confirm's Send holds the send to are within the confirmed ones.
    private func heldFeesAreWithin(
        _ fresh: (fee: UInt64, assetLockMinerFee: UInt64), of prepared: PreparedExternalSend
    ) -> Bool {
        let platformFee = fresh.fee - min(fresh.fee, fresh.assetLockMinerFee)
        let confirmedPlatformFee = prepared.fee - min(prepared.fee, prepared.assetLockMinerFee)
        guard platformFee <= confirmedPlatformFee else { return false }
        switch prepared.route {
        case .coreToIdentity:
            // Someone else's identity is held to the confirmed miner fee (`toOtherIdentity`); the Current identity's
            // top-up takes no ceiling, and its miner fee is the wallet-wide estimate any new coin raises
            // (dashwallet-ios#1856). Told apart by Send's read, which Continue verified (`paysCurrentIdentity`).
            return prepared.paysCurrentIdentity || fresh.assetLockMinerFee <= prepared.assetLockMinerFee
        case .coreToCore, .coreToShielded, .coreToPlatform, .shieldedToCore, .shieldedToShielded, .shieldedToContact,
             .shieldedToPlatform, .shieldedToIdentity, .platformToCore, .platformToShielded, .platformToPlatform,
             .platformToIdentity, .identityToCore, .identityToPlatform, .identityToIdentity:
            return fresh.assetLockMinerFee <= prepared.assetLockMinerFee
        }
    }

    /// Whether Confirm's Send prices the send again: not a Core to Core send (its built transaction holds its inputs
    /// and fee), not a Shielded source (the SDK's plan of its notes), and not a Core to Shielded Max (the seam matches
    /// the drain's preview exactly).
    private func isQuotedAgain(_ prepared: PreparedExternalSend) -> Bool {
        switch prepared.route {
        case .coreToCore, .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform,
             .shieldedToIdentity:
            return false
        case .coreToShielded:
            return !prepared.isMax
        case .coreToIdentity, .coreToPlatform, .platformToCore, .platformToShielded, .platformToPlatform,
             .platformToIdentity, .identityToCore, .identityToPlatform, .identityToIdentity:
            return true
        }
    }

    /// `readRefusal`, refused as not sent (`preflightTimedOut`) when it has not answered within `preflightDeadline`.
    /// A read still running then is cancelled, and its late answer is dropped.
    private func readRefusalWithinDeadline(_ prepared: PreparedExternalSend) async -> SendDecision? {
        let race = PreflightRace()
        let deadline = preflightDeadline
        return await withCheckedContinuation { continuation in
            race.continuation = continuation
            race.reads = Task { race.finish(await self.readRefusal(prepared)) }
            race.timer = Task {
                try? await Task.sleep(for: deadline)
                guard !Task.isCancelled else { return }
                DWLogger.log("External send: the checks of Confirm's Send for \(prepared.route) did not answer in time")
                race.finish(Self.notConfirmed(prepared, cause: "preflightTimedOut"))
            }
        }
    }

    /// The seam's own refusal of a routed send (`refusalBeforeSend`), asked with the arguments its `run` gets.
    private func seamRefusal(_ prepared: PreparedExternalSend) async -> Error? {
        guard let destination = prepared.routedDestination else { return nil }
        switch prepared.route {
        case .coreToShielded, .coreToIdentity, .coreToPlatform:
            return await twoStep.refusalBeforeSend(
                route: prepared.route, destination: destination, amount: prepared.amount,
                bindingFeeDuffs: Self.twoStepBindingFee(prepared), lockMinerFeeDuffs: prepared.assetLockMinerFee,
                isMax: prepared.isMax)
        case .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity,
             .platformToCore, .platformToShielded, .platformToPlatform:
            return await creditsSend.refusalBeforeSend(
                route: prepared.route, destination: destination, amount: prepared.amount,
                bindingFeeDuffs: prepared.fee, isMax: prepared.isMax, shieldedPlan: prepared.shieldedPlan)
        case .coreToCore, .platformToIdentity, .identityToCore, .identityToPlatform, .identityToIdentity:
            return nil
        }
    }

    // MARK: - Core to Core

    private func prepareStandard(
        destination: Destination, amount: UInt64, isMax: Bool
    ) async throws -> PreparedExternalSend {
        let transaction: PreparedStandardSend
        do {
            transaction = try await standardSend.prepareStandardSend(address: destination.text, amount: amount)
        } catch {
            throw Self.preparationError(error)
        }
        try await requireFits(route: .coreToCore, amount: amount, fee: transaction.fee)
        return PreparedExternalSend(
            route: .coreToCore, amount: amount, fee: transaction.fee, isMax: isMax,
            plan: .standard(transaction, callbackScheme: destination.callbackScheme))
    }

    /// The request is signed for the amount it asks for, so a caller amount that differs from it is refused before
    /// anything is built, and the balance check and the prepared send carry the request's amount.
    private func preparePaymentRequest(
        _ verified: BIP70ConfirmationBox, amount: UInt64, isMax: Bool
    ) async throws -> PreparedExternalSend {
        let requestAmount = verified.confirmation.amount
        guard amount == requestAmount else { throw ExternalSendError.feeUnavailable }
        // A request verified on another network (testnet and devnet share address bytes) is never built here.
        // It cannot become one by trying again: a refusal of the send, not the fee failure.
        guard verified.confirmation.network == paymentNetwork() else { throw ExternalSendError.refused(.failed) }
        let request: PreparedPaymentRequestSend
        do {
            request = try await paymentRequestSend.preparePaymentRequestSend(verified)
        } catch {
            throw Self.preparationError(error)
        }
        do {
            try await requireFits(route: .coreToCore, amount: requestAmount, fee: request.fee)
        } catch {
            request.discard()
            throw error
        }
        return PreparedExternalSend(
            route: .coreToCore, amount: requestAmount, fee: request.fee, isMax: isMax, plan: .paymentRequest(request))
    }

    /// The BIP70 send POSTs the Payment before it broadcasts, so a failure there leaves the signed bytes with the
    /// merchant; `SendOutcome(error:)` keeps whatever is not proven unsent `inFlight`.
    private func sendPaymentRequest(_ request: PreparedPaymentRequestSend, into prepared: PreparedExternalSend) async
        -> SendDecision {
        do {
            guard let result = try await request.send() else {
                return SendDecision(.notSent(.failed), cause: "requestAlreadyRun")
            }
            prepared.opens(result.callbackURL)
            return SendDecision(.sent)
        } catch {
            return .decided(by: error)
        }
    }

    /// `PreparedStandardSend.broadcast` blocks until the network answers, so it runs off the main actor.
    private func broadcast(_ transaction: PreparedStandardSend) async -> SendDecision {
        let result = await Task.detached { Result { try transaction.broadcast() } }.value
        switch result {
        case .success:
            return SendDecision(.sent)
        case .failure(let error):
            return .decided(by: error)
        }
    }

    /// A preparation failure is read for two facts: its words come from the one reading of a failed send
    /// (`SendOutcome(error:)`), and the screen from what it is. Send fixes in place what it can (the fee failure, not
    /// enough, an authentication not completed, a restore sync, a refused amount); a refusal of the send proven to have
    /// sent nothing is the send's outcome in its own words (`refused`). Nothing is broadcast while preparing, so a reading
    /// in doubt (`inFlight`) or without words of its own is the fee failure, which Try again prepares anew.
    private static func preparationError(_ error: Error) -> ExternalSendError {
        if let error = error as? ExternalSendError { return error }
        // Raised before the prompt by the build's signer check: a refusal of the send, which the one reading words
        // only as a plain failure (or in progress), so it is not left to it.
        if case .signerChanged? = error as? SwiftDashSDKTransactionSender.SendError { return .refused(.failed) }
        let nsError = error as NSError
        if nsError.domain == WalletSendService.errorDomain {
            switch WalletSendService.ErrorCode(rawValue: nsError.code) {
            case .authenticationCancelled: return .authenticationCancelled
            case .authenticationFailed: return .authenticationFailed
            case .initialRestoreSync: return .initialRestoreSync
            case .walletStopping: return .refused(.failed)
            case .offline, .sendInFlight, .broadcastRejected, .broadcastUnknown, .alreadyBroadcast,
                 .coinJoinSweepUnavailable, .coinJoinSweepPartial, .dashPayPaymentUnavailable, .invalidSwapMemo, nil:
                break
            }
        }
        switch SendOutcome(error: error) {
        case .notSent(let reason):
            switch reason {
            case .offline, .rejected, .earlierPaymentPending, .earlierPaymentUnfinished, .signingKeyUnavailable, .identityNotFound,
                 .belowMinimum, .amountOutOfRange, .needsRecovery, .shieldedNeedsUpdate, .expired, .balanceChanged,
                 .platformRecipient, .contact:
                return .refused(reason)
            case .identityUnverified:
                return .identityUnverified
            case .failed:
                return .feeUnavailable
            }
        case .sent, .inFlight, .heldRefusal, .lockHeld:
            return .feeUnavailable
        }
    }

    // MARK: - Asset-lock and credit routes

    private func prepareRouted(
        route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool, sweepCredits: UInt64?
    ) async throws -> PreparedExternalSend {
        if let refusal = recipientRefusal(destination) {
            throw ExternalSendError.refused(.platformRecipient(refusal))
        }
        if let refusal = contactRefusal(destination) {
            DWLogger.log("External send: a contact payment refused at Continue (\(refusal))")
            throw ExternalSendError.refused(.contact(refusal))
        }
        // An amount is checked against its route's minimum; one that cannot be read is Try again.
        if Self.routeMinimum(route) == .unreadable {
            throw ExternalSendError.feeUnavailable
        }
        // A withdrawal to Core carries credits within Platform's range; Send re-plans or re-checks an amount outside it
        // (a dispatch refusal stays as the backstop). A Shielded Max is checked on its plan's recipient amount
        // (`prepareShielded`), the one the Max planner checked.
        if !(isMax && route.source == .shielded), let range = Self.withdrawalCreditsRange(route),
           !range.contains(Self.withdrawalCredits(route: route, amount: amount)) {
            throw ExternalSendError.balanceNotEnough
        }
        // A Core to Shielded Max is a new drain: only where the wallet offers one. Send plans it again and says why.
        if isMax, route == .coreToShielded, !isNewDrainOffered() { throw ExternalSendError.balanceNotEnough }
        // A Shielded source is planned by the SDK; Confirm's Send asks for the PIN (`authorize`).
        if route.source == .shielded {
            return try await prepareShielded(
                route: route, destination: destination, amount: amount, isMax: isMax, sweepCredits: sweepCredits)
        }

        let quote = try await routedQuote(route: route, destination: destination, amount: amount, isMax: isMax)
        return PreparedExternalSend(
            route: route, amount: amount, fee: quote.fee, assetLockMinerFee: quote.assetLockMinerFee, isMax: isMax,
            plan: .routed(destination: destination))
    }

    /// The fee of a routed amount from a Core, Platform or Identity source and the checks that it fits: the one
    /// pricing of Continue (`prepareRouted`) and of Confirm's Send (`fundingRefusal`).
    /// `seamJudgedCapacity`: the seam's `refusalBeforeSend` has just judged Platform to Shielded's capacity, so it is
    /// not read a second time.
    private func routedQuote(
        route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool, seamJudgedCapacity: Bool = false
    ) async throws -> (fee: UInt64, assetLockMinerFee: UInt64) {
        let estimate: SendFeeEstimate
        if route.isDecidedBySDKPreflight {
            estimate = .fee(try await sdkPreflightFee(route: route, destination: destination, amountDuffs: amount))
        } else {
            estimate = await fees.estimate(route: route, amount: amount)
        }
        guard case .fee(var fee, var minerFee) = estimate else {
            throw ExternalSendError.feeUnavailable
        }
        if isMax && route == .coreToShielded {
            // The drain spends every coin it sweeps, so what it takes beyond the Max is those coins less the Max;
            // the estimate's pool-sized L1 fee would show a total above them. A preview that no longer pays the Max
            // sends the holder back to Send to plan it again.
            guard let preview = await drainPreview.drainPreview() else {
                throw ExternalSendError.balanceUnavailable
            }
            guard preview.recipientDuffs == amount, preview.candidateDuffs >= amount else {
                throw ExternalSendError.balanceNotEnough
            }
            fee = preview.candidateDuffs - amount
            minerFee = min(minerFee, fee)
        } else if !(isMax && Self.seamSpendsWholeBalance(route)) {
            if Self.quotesItsLockMinerFee(route, isMax: isMax) {
                // The lock's miner fee is the one the SDK holds the build to (`maxFeeDuffs`): priced for this lock and
                // these coins, not the send pool's, which a lock with a burn output and change outgrows.
                // Only coins that cannot fund it are "not enough"; coins still confirming say so, and only an unread
                // quote is a fee that cannot be read.
                let platformFee = fee - min(fee, minerFee)
                let (lockDuffs, overflow) = amount.addingReportingOverflow(platformFee)
                guard !overflow else { throw ExternalSendError.balanceNotEnough }
                switch lockQuote(lockDuffs) {
                case .priced(let quote):
                    fee = platformFee + quote
                    minerFee = quote
                case .cannotCover:
                    throw ExternalSendError.balanceNotEnough
                case .coversOnceFinal(let confirming):
                    throw ExternalSendError.fundsStillConfirming(confirmingDuffs: confirming, nothingUsableYet: false)
                case .unreadable:
                    throw ExternalSendError.feeUnavailable
                }
            } else if isMax && (route == .coreToIdentity || route == .coreToPlatform) {
                // A Core lock's Max, read again from the coins by the model Send planned it with: its fee is the
                // lock's own ceiling, which Confirm shows. Coins that turned non-final are still confirming (Send plans
                // the Max again, which says so); a pool that cannot be read now is a fee that cannot be read.
                let platformFee = fee - min(fee, minerFee)
                switch maxLock(platformFee) {
                case let .max(maxAmount, lockFee):
                    // Only the very Max Send planned goes: a larger or smaller one now is planned again.
                    guard amount == maxAmount else { throw ExternalSendError.balanceNotEnough }
                    minerFee = lockFee
                    fee = platformFee + lockFee
                case let .coversOnceFinal(confirming, nothingUsableYet):
                    throw ExternalSendError.fundsStillConfirming(
                        confirmingDuffs: confirming, nothingUsableYet: nothingUsableYet)
                case .unreadable:
                    throw ExternalSendError.feeUnavailable
                // Coins over the input budget make no Max: Send plans it again and says why (`SendMaxPlanner`).
                case .cannotCover, .tooManyInputs:
                    throw ExternalSendError.balanceNotEnough
                }
            }
            // Platform to Core or to a Platform address, typed or Max, is decided by the SDK's preflight of that amount,
            // exact in credits: in duffs the balance rounds down and the fee up, so the aggregate check would refuse an
            // amount that fits. Its one preflight (`sdkPreflightFee`) already gave the fee and the verdict. Platform to
            // Shielded is left to the SDK's capacity alone for the same reason.
            if !route.isDecidedBySDKPreflight {
                if !route.isFundedByShieldCapacity {
                    try await requireFits(route: route, amount: amount, fee: fee, isMax: isMax)
                }
                if !(seamJudgedCapacity && route.isFundedByShieldCapacity) {
                    try await requireFundable(route: route, destination: destination, amount: amount, isMax: isMax)
                }
            }
        }
        return (fee, minerFee)
    }

    /// The SDK plans the Shielded spend; its fee for the notes it selects is the one the spend pays, and its note
    /// check replaces the balance check. A typed amount is planned for its exact credits. A Max goes only while it is
    /// still the whole sweep: no earlier spend still confirming (or not known), and a fresh sweep plan of exactly the
    /// credits Send planned; otherwise Send plans the Max again. On a withdrawal to Core the amount is what the
    /// recipient receives (`WithdrawalCoreFee`): a typed or link amount is planned carrying the Core fee on top
    /// (`withdrawalPlan`), and a Max is the sweep's recipient amount (`SendMaxPlanner`).
    private func prepareShielded(
        route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool, sweepCredits: UInt64?
    ) async throws -> PreparedExternalSend {
        let (amountCredits, overflow) = amount.multipliedReportingOverflow(
            by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
        guard !overflow else { throw ExternalSendError.balanceNotEnough }
        if isMax {
            switch shieldedSpendWaiting() {
            case .clear:
                break
            case .waiting:
                DWLogger.log("External send: Shielded Max route=\(route) waits for an earlier spend; planned again")
                throw ExternalSendError.balanceNotEnough
            case .unknown:
                DWLogger.log("External send: Shielded Max route=\(route) cannot read earlier spends; Try again")
                throw ExternalSendError.feeUnavailable
            }
        }
        let isWithdrawal = route == .shieldedToCore && !isMax
        let coreAddress = LiveShieldedSpendPlanner.coreAddress(route: route, destination: destination)
        let plan = isWithdrawal
            ? try await withdrawalPlan(amountCredits, route: route, toCoreAddress: coreAddress)
            : try await plannedOrRefused(
                route: route, amount: isMax ? .sweepAll : .exact(amountCredits), toCoreAddress: coreAddress, isMax: isMax)
        if isMax, plan.amountCredits != (sweepCredits ?? amountCredits) {
            DWLogger.log("External send: Shielded Max route=\(route) is no longer the whole sweep; planned again")
            throw ExternalSendError.balanceNotEnough
        }
        // A Shielded withdrawal Max within Platform's range in what its recipient receives: the SDK plan's quote for
        // the destination, which the Max planner checked (`LiveSendMaxPlanner.sweepPlan`).
        if isMax, let range = Self.withdrawalCreditsRange(route), !range.contains(plan.recipientCredits) {
            DWLogger.log("External send: Shielded Max route=\(route) is outside the withdrawal range; planned again")
            throw ExternalSendError.balanceNotEnough
        }
        DWLogger.log("External send: Shielded plan route=\(route) max=\(isMax) withdrawal=\(isWithdrawal) planned")
        let perDuff = PlatformPaymentIdentityFundingPolicy.creditsPerDuff
        // What the recipient receives: the typed amount, or a Max's sweep after a withdrawal's Core fee.
        let recipientCredits = isMax ? plan.recipientCredits : amountCredits
        // Everything that leaves the pool beyond what the recipient receives: the pool fee and, on a withdrawal, the
        // Core fee it carries.
        let feeCredits = plan.totalDebitedCredits - min(plan.totalDebitedCredits, recipientCredits)
        return PreparedExternalSend(
            route: route, amount: recipientCredits / perDuff,
            recipientAmount: recipientCredits / perDuff,
            fee: ExternalSendFeeEstimator.duffs(feeCredits),
            // In duffs the fee rounds up and the amount (a Max's sweep) down: Confirm marks such a figure "about".
            isRounded: feeCredits % perDuff != 0 || recipientCredits % perDuff != 0,
            isAmountRounded: recipientCredits % perDuff != 0,
            isMax: isMax, shieldedPlan: plan, plan: .routed(destination: destination))
    }

    /// The SDK's plan of `amount`, or the refusal Continue reports (`ShieldedRefusal.read`, `continueError`).
    private func plannedOrRefused(
        route: SendRoute, amount: ShieldedSpendAmount, toCoreAddress: String?, isMax: Bool
    ) async throws -> PlannedShieldedSpend {
        do {
            return try await shieldedPlans.plan(route: route, amount: amount, toCoreAddress: toCoreAddress)
        } catch {
            let refusal = ShieldedRefusal.read(error, earlierSpendWaiting: shieldedSpendWaiting())
            DWLogger.log("External send: Shielded plan refused route=\(route) max=\(isMax) refusal=\(refusal)")
            throw Self.continueError(refusal, isMax: isMax)
        }
    }

    /// A withdrawal to Core whose recipient receives `recipientCredits`, typed or a Core link's own amount: planned
    /// carrying the Core fee on top (`WithdrawalCoreFee.grossCredits`, at the rate the plan is made at). The plan's
    /// quote of what the recipient receives must reach the amount: one short (the protocol took more than that fee) is
    /// `recipientShortOfLink` (Continue off). Every refusal of the plan reads as for any typed amount.
    /// TODO(platform#7143): an SDK plan aimed at the recipient's amount would replace the app's Core fee constant.
    private func withdrawalPlan(
        _ recipientCredits: UInt64, route: SendRoute, toCoreAddress: String?
    ) async throws -> PlannedShieldedSpend {
        let gross = WithdrawalCoreFee.grossCredits(forRecipientCredits: recipientCredits)
        let plan = try await plannedOrRefused(route: route, amount: .exact(gross), toCoreAddress: toCoreAddress, isMax: false)
        guard plan.recipientCredits >= recipientCredits else {
            DWLogger.log("External send: Shielded withdrawal route=\(route) quote short of the amount")
            throw ExternalSendError.amountRefused(.recipientShortOfLink)
        }
        return plan
    }

    /// A Max the SDK refuses goes back to Send, which plans it again and says why. A typed amount goes back to Send
    /// with the reason under it, and Continue plans it again; Continue stays off only for a refusal an app update alone
    /// lifts and for a link amount the recipient cannot be paid in full (`ShieldedRefusal.blocksContinue`). A plan the
    /// SDK could not make (or a plan change, which only a spend reports) blocks Confirm with Try again.
    nonisolated static func continueError(_ refusal: ShieldedRefusal, isMax: Bool) -> ExternalSendError {
        switch refusal {
        case .unreadable, .planChanged:
            return .feeUnavailable
        case .notesShort:
            return .balanceNotEnough
        case .earlierPaymentPending, .blockedByAnotherPayment, .tooManyNotes, .outsideWithdrawalRange, .needsRecovery,
             .permanent, .recipientShortOfLink:
            return isMax ? .balanceNotEnough : .amountRefused(refusal)
        }
    }

    /// Platform to Core or to a Platform address: ONE SDK preflight of exactly this send gives its fee, the most it can
    /// be charged, and its verdict. A refusal is the amount refused (`balanceNotEnough`: Send asks the SDK again and
    /// shows its reason or range); no answer is unreadable, and an accepted answer without a fee the fee failure.
    private func sdkPreflightFee(route: SendRoute, destination: Destination, amountDuffs: UInt64) async throws -> UInt64 {
        switch await platformFunding.sdkCheck(route: route, destination: destination, amountDuffs: amountDuffs) {
        case .withdrawal(let check):
            guard check.canWithdraw else { throw ExternalSendError.balanceNotEnough }
            guard check.estimatedFeeCredits > 0 else { throw ExternalSendError.feeUnavailable }
            return ExternalSendFeeEstimator.duffs(check.estimatedFeeCredits)
        // An amount too large to count in credits.
        case .notFundable:
            throw ExternalSendError.balanceNotEnough
        case .unknown, .notChecked, .fundable, .aboveShieldedCeiling, .earlierPaymentPending:
            throw ExternalSendError.balanceUnavailable
        }
    }

    /// The wallet, network and (for an Identity source) Current identity are still the ones the send was prepared for.
    /// `syncRefusal` checks it, so before Confirm's prompt and in `send` as the last check before the seam: a seam
    /// spends from whatever is active when it runs.
    private func isStillPreparedFor(_ prepared: PreparedExternalSend) -> Bool {
        if let preparedContext = prepared.context, preparedContext != currentContext() {
            DWLogger.log("External send refused: the wallet or network changed since it was prepared")
            return false
        }
        if prepared.route.source == .identity,
           prepared.sourceIdentityId == nil || prepared.sourceIdentityId != currentIdentityId() {
            DWLogger.log("External send refused: the Current identity changed since it was prepared")
            return false
        }
        return true
    }

    /// A Platform to Core or Platform to Platform Max is the SDK's maximum: it goes only while the SDK confirms that is
    /// still the amount Confirm showed (the Max Send planned). Anything else is a Max not confirmed (`.balanceChanged`),
    /// as for every Max at send: the maximum moved, the SDK answered without one (a balance gone below what can be sent
    /// and a timeout it reports as a refusal look the same), or the probe threw. Nothing is sent; Send failed says so
    /// and the flow plans the Max again behind it, which asks the SDK once more. The probe is read as Send reads it
    /// (`PlatformWithdrawalMaxProbe.maxDuffs`).
    private func platformMaxRefusal(_ prepared: PreparedExternalSend) async -> SendOutcome? {
        guard prepared.route.isDecidedBySDKPreflight, prepared.isMax, let destination = prepared.routedDestination
        else { return nil }
        let probe = await platformFunding.maxProbe(route: prepared.route, destination: destination)
        // The deadline passed: the send was refused already, so a late answer logs nothing.
        guard !Task.isCancelled else { return nil }
        guard let maximum = probe.maxDuffs, maximum == prepared.amount else {
            switch probe {
            case .answered(let check) where check.maxWithdrawableCredits != nil:
                DWLogger.log("External send refused: the Platform maximum changed since Confirm")
            case .answered:
                DWLogger.log("External send refused: the SDK gave no Platform maximum at send")
            case .failed, .idle, .asking:
                DWLogger.log("External send refused: the Platform Max could not be checked at send")
            }
            return .notSent(.balanceChanged)
        }
        return nil
    }

    /// An Identity Max keeps the DashPay reserve (`requireFits` refuses it at preparation): at dispatch it goes only
    /// while the prepared identity's balance as Platform reports it now still covers the amount, the fee and the
    /// reserve, otherwise nothing is sent (`.balanceChanged`, planned again behind Send failed). The stored balance is
    /// not used: credits spent on another device leave it high, and Platform does not enforce the reserve. A balance
    /// Platform does not report refuses the Max too.
    private func identityMaxRefusal(_ prepared: PreparedExternalSend) async -> SendOutcome? {
        guard prepared.route.source == .identity, prepared.isMax else { return nil }
        let balance: UInt64?
        if let identityId = prepared.sourceIdentityId {
            balance = await identityNetworkBalance.networkBalanceCredits(identityId: identityId)
        } else {
            balance = nil
        }
        // As for the Platform Max: a late answer logs nothing.
        guard !Task.isCancelled else { return nil }
        guard let balance,
              AmountRules.check(amount: prepared.amount, source: .identity, balance: balance, fee: prepared.fee) == .ok
        else {
            DWLogger.log("External send refused: the Identity Max could not be confirmed (balance unread or short)")
            return .notSent(.balanceChanged)
        }
        return nil
    }

    /// The user authenticated on Confirm's Send (`authorize`), so the seam's own prompt is suppressed for the run.
    /// `send` ran `preflight` right before, with no await since.
    private func runRouted(_ prepared: PreparedExternalSend, destination: Destination) async -> SendDecision {
        switch prepared.route {
        case .coreToShielded, .coreToIdentity, .coreToPlatform:
            return await runTwoStep(prepared, destination: destination)
        case .platformToIdentity:
            return await runCredits {
                await identityTopUp.run(
                    route: prepared.route, destination: destination, amount: prepared.amount,
                    bindingFeeDuffs: prepared.fee, destinationOwner: prepared.destinationOwner)
            }
        case .identityToCore, .identityToPlatform, .identityToIdentity:
            // `send` refuses an Identity-source send prepared without a Current identity.
            guard let identityId = prepared.sourceIdentityId else {
                return SendDecision(.notSent(.failed), cause: "noSourceIdentity")
            }
            return await runCredits {
                await identityCredits.run(
                    route: prepared.route, destination: destination, identityId: identityId,
                    amountCredits: prepared.amount, bindingFeeCredits: prepared.fee, isMax: prepared.isMax,
                    destinationOwner: prepared.destinationOwner)
            }
        case .coreToCore, .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform,
             .shieldedToIdentity, .platformToCore, .platformToShielded, .platformToPlatform:
            if prepared.route == .shieldedToIdentity, let walletId = prepared.context?.walletId {
                Self.recordShieldedIdentityPayment(
                    destination: destination, walletId: walletId, destinationOwner: prepared.destinationOwner,
                    modelContainer: SwiftDashSDKHost.shared.modelContainer)
            }
            return await runCredits {
                await creditsSend.run(
                    route: prepared.route, destination: destination, amount: prepared.amount,
                    bindingFeeDuffs: prepared.fee, isMax: prepared.isMax, shieldedPlan: prepared.shieldedPlan)
            }
        }
    }

    /// Whether Confirm prices `route`'s lock with its own miner fee quote (`AssetLockFeeQuote`), the ceiling the SDK
    /// holds the build to: a typed Core lock. A Core to Shielded Max is the drain's own preview; a Core to Identity or
    /// Platform Max is the lock's own ceiling over every final coin (`AssetLockFeeQuote.maxLock`).
    nonisolated static func quotesItsLockMinerFee(_ route: SendRoute, isMax: Bool) -> Bool {
        switch route {
        case .coreToShielded, .coreToIdentity, .coreToPlatform: return !isMax
        case .coreToCore, .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform,
             .shieldedToIdentity, .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity,
             .identityToCore, .identityToPlatform, .identityToIdentity:
            return false
        }
    }

    /// What the Core asset-lock seam is handed as the fee. A Core → Shielded Max checks the drain against the whole
    /// fee Confirm showed (everything the drain takes beyond the Max, miner fee included); the other routes get the
    /// Platform side's fee, the fee less the lock's own miner fee.
    static func twoStepBindingFee(_ prepared: PreparedExternalSend) -> UInt64 {
        if prepared.route == .coreToShielded && prepared.isMax { return prepared.fee }
        return prepared.fee - prepared.assetLockMinerFee
    }

    /// The app's record of a Shielded → identity send, written before it runs, only when the identity is proven
    /// someone else's: the screen named it so (`.someoneElse`), or the wallet's store holds it under another wallet.
    /// An owner that cannot be told writes nothing (`ExternalAssetLockRecords.recordIdentityPayment`). History reads it
    /// for the SDK's Shielded top-up row, which names only the identity.
    @MainActor
    static func recordShieldedIdentityPayment(
        destination: Destination, walletId: Data, destinationOwner: CreditSendDestinationOwner,
        modelContainer: ModelContainer?, records: ExternalAssetLockRecords = .shared
    ) {
        guard let identityId = ScriptAddressCodec.base58Decode(destination.text), identityId.count == 32 else { return }
        let isSomeoneElses: Bool
        switch destinationOwner {
        case .someoneElse:
            isSomeoneElses = true
        case .spendingWallet where destinationOwner.spendingWalletId == walletId:
            isSomeoneElses = false
        case .spendingWallet, .unknownToSite:
            isSomeoneElses = modelContainer.flatMap {
                SwiftDashSDKWalletSource.isIdentity(destination.text, ofWallet: walletId, in: $0.mainContext)
            } == false
        }
        guard isSomeoneElses else { return }
        records.recordIdentityPayment(walletId: walletId, identityId: identityId)
        DWLogger.log("External send: Shielded payment to someone else's identity recorded for History")
    }

    private func runTwoStep(_ prepared: PreparedExternalSend, destination: Destination) async -> SendDecision {
        // The funding call waits for the lock's InstantSend proof, up to minutes when it is late; past the delay
        // the holder may leave Confirm and the send goes on.
        let delay = slowNetworkDelay
        let slowNetwork = Task { @MainActor [weak prepared] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            prepared?.reportSlowNetwork()
        }
        defer { slowNetwork.cancel() }
        let result = await DWIdentityAuthorizer.preauthorized {
            await twoStep.run(
                route: prepared.route, destination: destination, amount: prepared.amount,
                bindingFeeDuffs: Self.twoStepBindingFee(prepared), lockMinerFeeDuffs: prepared.assetLockMinerFee,
                isMax: prepared.isMax, paysCurrentIdentity: prepared.paysCurrentIdentity)
        }
        switch result {
        case .completed:
            return SendDecision(.sent)
        case .unconfirmed:
            return SendDecision(.inFlight, cause: "unconfirmed")
        case let .lockHeld(lock, error):
            return .decided(by: error, after: .lockHeld(lock))
        case let .failed(error, recorded):
            // A Max whose lock now costs more than Confirm showed was refused before anything was built: a Max not
            // confirmed, so Send plans it again from the coins as they are now. When that plan would be the same Max
            // at the same ceiling, it is not offered again: Send failed says the payment was not sent.
            if prepared.isMax, case .assetLockFeeRose? = error as? ShieldedTransferCoordinator.CoordinatorError {
                if prepared.route == .coreToIdentity || prepared.route == .coreToPlatform,
                   maxLock(prepared.fee - prepared.assetLockMinerFee)
                    == .max(amountDuffs: prepared.amount, feeDuffs: prepared.assetLockMinerFee) {
                    DWLogger.log("External send: a Max refused for its fee would be planned the same again")
                    return .decided(by: error, after: nil)
                }
                return .decided(by: MaxNotConfirmedAtSend(underlying: error), after: nil)
            }
            return .decided(by: error, after: recorded ? .assetLockRecorded : nil)
        }
    }

    private func runCredits(_ run: () async -> CreditsSendResult) async -> SendDecision {
        creditsOutcome(await DWIdentityAuthorizer.preauthorized(run))
    }

    private func creditsOutcome(_ result: CreditsSendResult) -> SendDecision {
        switch result {
        case .completed:
            return SendDecision(.sent)
        case .unconfirmed:
            return SendDecision(.inFlight, cause: "unconfirmed")
        case .notStarted:
            return SendDecision(.notSent(.failed), cause: "notStarted")
        case let .failed(error, handedOver):
            return .decided(by: error, after: handedOver ? .handedOver : nil)
        }
    }

    // MARK: - Shared

    /// An amount below its route's minimum (`routeMinimum`) is refused before anything is built: Platform refuses it
    /// after broadcast otherwise, and a Core lock would record that recipient. A Core top-up of an identity is checked
    /// at the Platform fee its lock carries. An Identity source's amount is credits; Identity to Core's withdrawal is
    /// checked again where its credits are spent (`LiveIdentityCreditsSend`). An unreadable minimum is refused before
    /// (`syncRefusal`), so here it checks nothing.
    private static func minimumAmountRefusal(_ prepared: PreparedExternalSend) -> MinimumAmountRefusal? {
        let route = prepared.route
        guard case .credits(let minimum) = routeMinimum(
            route, coreTopUpPlatformFeeDuffs: twoStepBindingFee(prepared)) else { return nil }
        let credits: UInt64
        if route.source == .identity {
            credits = prepared.amount
        } else {
            let (value, overflow) = prepared.amount.multipliedReportingOverflow(
                by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
            guard !overflow else { return nil }
            credits = value
        }
        guard credits < minimum else { return nil }
        return MinimumAmountRefusal(minimumCredits: minimum)
    }

    /// The app's range for a withdrawal to Core, in what the recipient receives, in credits
    /// (`IdentityWithdrawViewModel.withdrawalCreditsRange`): Platform's `min_withdrawal_amount` up to its maximum less
    /// the Core fee the withdrawal carries on top (`WithdrawalCoreFee`), on the Shielded and Identity withdrawals; nil
    /// on the other routes. Platform to Core has none of its
    /// own: the SDK's preflight decides it on Send and at send (a refusal there is not sent).
    nonisolated static func withdrawalCreditsRange(_ route: SendRoute) -> ClosedRange<UInt64>? {
        switch route {
        case .shieldedToCore, .identityToCore:
            return IdentityWithdrawViewModel.withdrawalCreditsRange
        case .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform, .shieldedToShielded, .shieldedToContact,
             .shieldedToPlatform, .shieldedToIdentity, .platformToCore, .platformToShielded, .platformToPlatform,
             .platformToIdentity, .identityToPlatform, .identityToIdentity:
            return nil
        }
    }

    /// What the Core recipient of a typed withdrawal on `route` receives, in credits, the terms of
    /// `withdrawalCreditsRange`: an Identity source's amount, otherwise the amount in duffs as credits (saturating, so
    /// an amount too large to count is outside any range). A Shielded Max's is its plan's quote instead.
    nonisolated static func withdrawalCredits(route: SendRoute, amount: UInt64) -> UInt64 {
        if route.source == .identity { return amount }
        let (credits, overflow) = amount.multipliedReportingOverflow(by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
        return overflow ? .max : credits
    }

    /// The floor of `withdrawalCreditsRange`, the withdrawal row of `routeMinimum`.
    nonisolated static func minimumWithdrawalCredits(_ route: SendRoute) -> UInt64? {
        withdrawalCreditsRange(route)?.lowerBound
    }

    /// The smallest amount a route takes, in what its recipient receives.
    enum RouteMinimum: Equatable {
        /// Any amount above zero.
        case none
        case credits(UInt64)
        /// Platform's minimum cannot be read now: no amount is checked against it, so none goes (Try again).
        case unreadable

        /// The smallest credits the route takes: 0 for any amount, nil while the minimum cannot be read.
        var floorCredits: UInt64? {
            switch self {
            case .none: return 0
            case .credits(let credits): return credits
            case .unreadable: return nil
            }
        }
    }

    /// Platform's `min_identity_credit_transfer_amount`, 100_000 credits in every system-limits table of the pinned
    /// platform (`rs-platform-version` `system_limits/v1.rs`–`v4.rs`; `rs-drive-abci` `identity_credit_transfer`
    /// structure validation). The SDK does not expose it.
    nonisolated static let minimumIdentityCreditTransferCredits: UInt64 = 100_000
    /// Platform's minimum address-funds output (`min_output_amount`), 500_000 credits in
    /// `dpp_state_transition_versions/v1.rs`–`v4.rs`, for a route whose send does not run the Platform address wallet.
    nonisolated static let minimumAddressOutputCredits: UInt64 = 500_000

    /// Platform's `min_identity_funding_amount`, 200_000 credits in every state-transition table of the pinned platform
    /// (`rs-platform-version` `dpp_state_transition_versions/v1.rs`–`v4.rs`): an identity top-up from Platform
    /// addresses must take at least this from its inputs beyond its change output (`rs-dpp`
    /// `identity_topup_from_addresses_transition` structure validation). The SDK does not expose it.
    nonisolated static let minimumIdentityFundingCredits: UInt64 = 200_000

    /// The one table of route minimums, which Send (`SendAmountViewModel.minimumDuffs`), its Max
    /// (`LiveSendMaxPlanner.checkingMinimum`), preparation and the dispatch check (`minimumAmountRefusal`) read:
    /// - a Core output's minimum on Core to Core (the build refuses one below it);
    /// - a Core top-up's floor on Core to Identity, which depends on the Platform fee its lock carries;
    /// - Platform's minimum address-funds output (`min_output_amount`, read from the SDK, 500_000 credits in
    ///   `dpp_state_transition_versions/v1.rs`–`v4.rs`) on every route whose recipient is a Platform address and whose
    ///   transition checks it: Core to Platform (`address_funding_from_asset_lock`), Platform to Platform
    ///   (`address_funds_transfer`) and Identity to Platform (`identity_credit_transfer_to_addresses`). Unreadable
    ///   while the SDK cannot answer;
    /// - `minimumIdentityFundingCredits` on Platform to Identity, `minimumIdentityCreditTransferCredits` on Identity
    ///   to Identity;
    /// - Platform's minimum withdrawal on the Shielded and Identity withdrawals to Core (`withdrawalCreditsRange`).
    /// Platform to Core's minimum is the SDK preflight's, which Send and the dispatch read for the amount itself. The
    /// Shielded spends to Shielded, Platform and an identity, Core to Shielded and Platform to Shielded take any amount
    /// above zero (an unshield's amount is only checked to be non-zero, `rs-dpp` `unshield_transition`).
    static func routeMinimum(
        _ route: SendRoute, coreTopUpPlatformFeeDuffs: UInt64 = ExternalSendFeeEstimator.coreTopUpPlatformFeeDuffs
    ) -> RouteMinimum {
        let perDuff = PlatformPaymentIdentityFundingPolicy.creditsPerDuff
        switch route {
        case .coreToCore:
            return .credits(CoreTxConstants.minOutputAmount * perDuff)
        case .coreToIdentity:
            return .credits(ExternalSendFeeEstimator.minimumCoreTopUpAmountDuffs(
                platformFeeDuffs: coreTopUpPlatformFeeDuffs) * perDuff)
        case .coreToPlatform, .platformToPlatform:
            return ExternalSendFeeEstimator.minOutputCredits().map { .credits($0) } ?? .unreadable
        case .identityToPlatform:
            // The Identity send never uses the Platform address wallet, which a wallet may not run (no Platform
            // Payment account): the SDK's value while it answers, otherwise the protocol's.
            return .credits(ExternalSendFeeEstimator.minOutputCredits() ?? minimumAddressOutputCredits)
        case .platformToIdentity:
            return .credits(minimumIdentityFundingCredits)
        case .identityToIdentity:
            return .credits(minimumIdentityCreditTransferCredits)
        case .shieldedToCore, .identityToCore:
            return minimumWithdrawalCredits(route).map { .credits($0) } ?? .unreadable
        case .platformToCore, .coreToShielded, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform,
             .shieldedToIdentity, .platformToShielded:
            return .none
        }
    }

    /// An Identity Max of `credits` on `route`, capped at the maximum withdrawal on Identity to Core: not a sweep, so a
    /// larger one fills the maximum, at most the balance less the fee and reserve it was planned from.
    nonisolated static func identityMaxCredits(_ credits: UInt64, route: SendRoute?) -> UInt64 {
        min(credits, route.flatMap(withdrawalCreditsRange)?.upperBound ?? credits)
    }

    /// The Shielded fee kind of each Shielded-source route, as its coordinator call prices it; nil for the others.
    nonisolated static func shieldedFeeKind(_ route: SendRoute) -> PlatformWalletManager.ShieldedFeeKind? {
        switch route {
        case .shieldedToCore: return .withdrawal
        case .shieldedToPlatform: return .unshield
        case .shieldedToShielded, .shieldedToContact: return .transfer
        case .shieldedToIdentity: return .identityTopUpFromPool
        case .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform, .platformToCore, .platformToShielded,
             .platformToPlatform, .platformToIdentity, .identityToCore, .identityToPlatform, .identityToIdentity:
            return nil
        }
    }

    /// A Max send on these routes spends the SDK's sweep plan, which Continue plans again for exactly its credits, so
    /// Send's funding step does not re-derive it: in duffs the balance rounds down and the fee rounds up.
    /// The Core wallet drain is handled in `routedQuote`, which also sets the fee it takes.
    nonisolated static func seamSpendsWholeBalance(_ route: SendRoute) -> Bool {
        switch route {
        case .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity:
            return true
        // Platform to Core and to a Platform address send exactly the amount, a Max included: it is the SDK's maximum.
        case .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform, .platformToCore, .platformToShielded,
             .platformToPlatform, .platformToIdentity, .identityToCore, .identityToPlatform, .identityToIdentity:
            return false
        }
    }

    /// The balance check above counts the aggregate and the estimated fee; the funding step checks what the route
    /// executes on (`PlatformSendFundingChecking.fundingCheck`, which Send asks too).
    private func requireFundable(
        route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool
    ) async throws {
        // An Identity source's amount is credits; Send's funding step measures duffs.
        let duffs = route.source == .identity ? AmountRules.dashValue(of: amount) : amount
        switch await platformFunding.fundingCheck(
            route: route, destination: destination, amountDuffs: duffs, isMax: isMax) {
        case .notChecked, .fundable: return
        // Only the routes the SDK decides answer `.withdrawal`, and preparation takes their verdict from its own
        // preflight (`sdkPreflightFee`) without coming here; the arms keep the funding step's meaning whole.
        case .withdrawal(let check) where check.canWithdraw: return
        case .notFundable, .withdrawal, .aboveShieldedCeiling: throw ExternalSendError.balanceNotEnough
        case .unknown: throw ExternalSendError.balanceUnavailable
        // Only a Shielded source's ceiling reads it, and a Shielded source is planned by the SDK instead.
        case .earlierPaymentPending: throw ExternalSendError.amountRefused(.earlierPaymentPending)
        }
    }

    /// A typed amount that dips into the Identity reserve only warns (AC-09); a Max is planned to keep the reserve, so
    /// one that would dip into it now (the credits fell since Send planned it) is refused and Send plans it again.
    private func requireFits(route: SendRoute, amount: UInt64, fee: UInt64, isMax: Bool = false) async throws {
        guard let balance = await balances.spendableBalance(of: route.source) else {
            throw ExternalSendError.balanceUnavailable
        }
        switch AmountRules.check(amount: amount, source: route.source, balance: balance, fee: fee) {
        case .notEnough: throw ExternalSendError.balanceNotEnough
        case .okWithReserveWarning where isMax: throw ExternalSendError.balanceNotEnough
        case .ok, .okWithReserveWarning: return
        }
    }
}

/// The reads of `ExternalSendExecutor.preflight` against their deadline: whichever finishes first resumes the waiting
/// check, once, and cancels the other.
@MainActor
private final class PreflightRace {
    var continuation: CheckedContinuation<SendDecision?, Never>?
    var reads: Task<Void, Never>?
    var timer: Task<Void, Never>?

    func finish(_ decision: SendDecision?) {
        guard let continuation else { return }
        self.continuation = nil
        reads?.cancel()
        timer?.cancel()
        continuation.resume(returning: decision)
    }
}

// MARK: - Live conformances

/// Builds and signs the send without a prompt (`prepareStandardSendForConfirmation` asks for no PIN since #1614):
/// Confirm's Send asks for the amount plus the fee of the transaction built (`ExternalSendExecutor.authorize`,
/// ADR-0093). The send's own refusals that need no PIN (`checkSendable`: the send slot, offline, the signer) refuse it
/// here already, and Confirm's Send runs them again before its prompt. Dropping the build releases its inputs.
struct LiveCoreStandardSend: CoreStandardSending {
    private let prepare: (_ address: String, _ amount: UInt64) async throws -> PreparedStandardSend

    init(prepare: @escaping (_ address: String, _ amount: UInt64) async throws -> PreparedStandardSend = {
             try await WalletSendService.shared.prepareStandardSendForConfirmation(address: $0, amount: $1)
         }) {
        self.prepare = prepare
    }

    func prepareStandardSend(address: String, amount: UInt64) async throws -> PreparedStandardSend {
        let prepared = try await prepare(address, amount)
        // The send's own refusals, as develop's `send` checks them: offline, another send in the one send slot,
        // another wallet or network active.
        try prepared.checkSendable()
        return prepared
    }
}

/// Builds and signs the request fetched when the link was opened, the one Confirm shows, without a prompt: Confirm's
/// Send asks for the request's amount plus the fee of the transaction built (`ExternalSendExecutor.authorize`,
/// ADR-0093). The send's own refusals that need no PIN refuse it here already, and Confirm's Send runs them again
/// before its prompt (`PreparedPaymentRequestSend.checkSendable`). The Payment POST and the broadcast run only in the
/// prepared send's action, holding the one send slot (`SendInFlight`), then the send is recorded as the interactive
/// BIP70 coordinator records it; a send discarded before it ran releases the request.
struct LiveCorePaymentRequestSend: CorePaymentRequestSending {
    private let makeService: @MainActor () -> BIP70PaymentService

    init(makeService: @escaping @MainActor () -> BIP70PaymentService = {
             // The transport rule of the interactive BIP70 path, which fetched this request.
             BIP70PaymentService.makeForCurrentWallet(requiresHTTPS: !BIP70InteractivePolicy.allowsInsecureTransport)
         }) {
        self.makeService = makeService
    }

    /// The send's own refusals that need no PIN, as develop's sends check them: another send in the one send slot, a
    /// stopping wallet, offline. A payment request adds its signer's check and its expiry at Confirm's Send.
    private static func checkSendable() throws {
        try SendInFlight.refuseIfActive()
        try WalletSendService.ensureOnline()
    }

    @MainActor
    func preparePaymentRequestSend(_ request: BIP70ConfirmationBox) async throws -> PreparedPaymentRequestSend {
        let confirmation = request.confirmation
        let service = makeService()
        // A failed claim (`alreadySent`) holds no claim of its own: it releases nothing another send holds.
        let unapproved = try await service.buildForSend(confirmation)
        let built: BuiltSend
        do {
            // Confirm shows and the PIN covers the built fee: that is the fee the send is held to
            // (`postAndBroadcast`'s check), not the request's one-input preview.
            built = BuiltSend(confirmation: try confirmation.confirmingFee(unapproved.prepared.fee),
                              prepared: unapproved.prepared)
            // The send's own refusals that need no PIN, here and again before Confirm's prompt: the send slot, offline,
            // and the wallet and network that signed the build.
            try Self.checkSendable()
            try service.refuseIfSignerChanged(built)
        } catch {
            confirmation.sendGuard.reset()
            throw error
        }
        return PreparedPaymentRequestSend(
            txidWire: Data(built.prepared.txHashDisplay.reversed()), fee: built.prepared.fee,
            sendAction: {
                // The one send slot, as develop's interactive BIP70 send holds it: a runtime stop waits for the POST and
                // the broadcast. A refusal (another send, a stopping wallet) comes before either and gives the
                // request's claim back, so Retry can build it again.
                do {
                    try SendInFlight.begin()
                } catch {
                    confirmation.sendGuard.reset()
                    throw error
                }
                defer { SendInFlight.end() }
                let result = try await service.postAndBroadcast(built)
                WalletSendService.shared.recentSends.record(
                    txidWire: Data(result.txHashDisplay.reversed()), address: result.primaryAddress,
                    amount: result.amount, fee: result.fee)
                return result
            },
            release: { confirmation.sendGuard.reset() },
            checkSendable: {
                try Self.checkSendable()
                try service.refuseIfSignerChanged(built)
                // Confirm may have stayed open past the request's expiry: refused here, it asks for no PIN.
                try service.refuseIfExpired(built)
            })
    }
}

/// The figures the old Send reads: the pooled spendable Core coins, and the Platform and Shielded credits in duffs.
/// The Current identity's credits are the cached ones; the cache holds no zero (`cachedBalanceCredits`: a local zero
/// does not prove Platform was read), so without a cached balance Platform is asked, and its zero is a zero.
struct LiveExternalSendBalances: ExternalSendBalanceReading {
    /// The Current identity's cached credits and its ID.
    var identitySnapshot: @MainActor () -> (credits: UInt64?, id: Data?) = {
        let snapshot = DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
        return (snapshot.balanceCredits, snapshot.identityId)
    }
    var identityNetworkBalance: IdentityNetworkBalanceReading = LiveIdentityNetworkBalance()

    func spendableBalance(of source: SendSource) async -> UInt64? {
        switch source {
        case .core:
            return await MainActor.run {
                let state = SwiftDashSDKWalletState.shared
                return state.balance == nil ? nil : state.sendableDuffs
            }
        case .shielded:
            return await MainActor.run {
                PlatformAddressSyncCoordinator.shared.shieldedBalanceState.credits.map { $0 / 1000 }
            }
        case .platform:
            return await MainActor.run {
                PlatformAddressSyncCoordinator.shared.platformBalanceState.credits.map { $0 / 1000 }
            }
        case .identity:
            let snapshot = await identitySnapshot()
            if let credits = snapshot.credits { return credits }
            guard let id = snapshot.id else { return nil }
            return await identityNetworkBalance.networkBalanceCredits(identityId: id)
        }
    }
}

/// Reads the identity's credits from Platform through the running wallet, which also stores what it read.
struct LiveIdentityNetworkBalance: IdentityNetworkBalanceReading {
    func networkBalanceCredits(identityId: Data) async -> UInt64? {
        guard let wallet = await MainActor.run(body: { SwiftDashSDKHost.shared.wallet }) else { return nil }
        do {
            return try await wallet.refreshIdentityBalance(identityId: identityId)
        } catch {
            DWLogger.log("External send: the identity balance could not be read from Platform (\(type(of: error)))")
            return nil
        }
    }
}

extension PlatformWithdrawalMaxProbe {
    /// The most one withdrawal or transfer can carry, in duffs: the maximum the SDK reported, rounded down. A refusal
    /// without a maximum is 0; an accepted probe without one, or no answer, is unknown (nil).
    var maxDuffs: UInt64? {
        guard case .answered(let check) = self else { return nil }
        guard let maximum = check.maxWithdrawableCredits else { return check.canWithdraw ? nil : 0 }
        return PlatformWithdrawalAmountPolicy.maximumDuffs(maximum)
    }
}

/// The checks `SendAmountViewModel` and the Max planner make, read from the same sources the sends execute on.
struct LivePlatformSendFunding: PlatformSendFundingChecking {
    private let fundingCandidates: PlatformFundingCandidatesReading
    /// The preflight of a withdrawal of the given credits; nil when it threw.
    private let withdrawalPreflight: (UInt64) async -> PlatformWithdrawalAmountCheck?
    /// The preflight of a transfer of the given credits to the given Platform address; nil when it threw.
    private let transferPreflight: (_ destination: String, _ credits: UInt64) async -> PlatformWithdrawalAmountCheck?
    private let readShieldCapacity: () async -> PlatformShieldCapacity?

    init(fundingCandidates: PlatformFundingCandidatesReading = LivePlatformFundingCandidates(),
         withdrawalPreflight: @escaping (UInt64) async -> PlatformWithdrawalAmountCheck? = { recipientCredits in
             try? await PlatformWithdrawalAmountCheck.preflight(recipientCredits: recipientCredits)
         },
         transferPreflight: @escaping (String, UInt64) async -> PlatformWithdrawalAmountCheck? = {
             await Self.liveTransferPreflight(destination: $0, amountCredits: $1)
         },
         shieldCapacity: @escaping () async -> PlatformShieldCapacity? = {
             (try? await PlatformAddressSyncCoordinator.shared.preflightShield()).map(PlatformShieldCapacity.init)
         }) {
        self.fundingCandidates = fundingCandidates
        self.withdrawalPreflight = withdrawalPreflight
        self.transferPreflight = transferPreflight
        self.readShieldCapacity = shieldCapacity
    }

    /// The recipient receives exactly the amount (`WithdrawalCoreFee`: the withdrawal carries the Core fee on top) and
    /// the SDK picks the addresses and adds the transition fee, so only its preflight of that withdrawal can tell.
    func withdrawalCheck(amountCredits: UInt64) async -> PlatformWithdrawalAmountCheck? {
        await withdrawalPreflight(amountCredits)
    }

    /// The SDK picks the addresses, of both types, and reports the most the transfer can be charged; the destination is
    /// part of the question, as an address cannot pay itself.
    func transferCheck(destination: String, amountCredits: UInt64) async -> PlatformWithdrawalAmountCheck? {
        await transferPreflight(destination, amountCredits)
    }

    /// The SDK's transfer preflight. A wallet with no credits on any Platform address has no account to ask it about:
    /// that is an answer, a refusal with the coordinator's own reason, and not a preflight that threw.
    private static func liveTransferPreflight(
        destination: String, amountCredits: UInt64
    ) async -> PlatformWithdrawalAmountCheck? {
        do {
            return try await PlatformWithdrawalAmountCheck.transferPreflight(
                destination: destination, amountCredits: amountCredits)
        } catch PlatformAddressSyncCoordinator.SendError.noFundedAddress {
            return PlatformWithdrawalAmountCheck(
                transferCredits: amountCredits, canTransfer: false, feeReserveCredits: 0,
                reason: PlatformAddressSyncCoordinator.SendError.noFundedAddress.errorDescription,
                maxSendableCredits: nil)
        } catch {
            return nil
        }
    }

    /// Asks the SDK for the most one withdrawal can carry, as the old Send's Max probe does
    /// (`PlatformWithdrawalAmountPolicy.maxProbeCredits`). The cached balance is not read: a deposit the cache has not
    /// recorded yet is on chain, where the SDK reads it. Only a preflight that threw is no answer.
    func withdrawalMaxProbe() async -> PlatformWithdrawalMaxProbe {
        guard let check = await withdrawalPreflight(PlatformWithdrawalAmountPolicy.maxProbeCredits) else { return .failed }
        return .answered(check)
    }

    /// As `withdrawalMaxProbe`, for a transfer to `destination`. It names the smallest amount Platform credits: the
    /// SDK's maximum does not depend on the amount, and where there is none its reason is about an amount one can send.
    func transferMaxProbe(destination: String) async -> PlatformWithdrawalMaxProbe {
        let probe = await MainActor.run { ExternalSendFeeEstimator.minOutputCredits() }
            ?? PlatformWithdrawalAmountPolicy.maxProbeCredits
        guard let check = await transferPreflight(destination, probe) else { return .failed }
        return .answered(check)
    }

    func canFundIdentity(amountDuffs: UInt64) async -> SendFundingCheck {
        guard let candidates = await fundingCandidates.fundingCandidates() else { return .unknown }
        return PlatformPaymentIdentityFundingPolicy.canFund(candidates: candidates, fundingDuffs: amountDuffs)
            ? .fundable : .notFundable
    }

    func shieldCapacity() async -> PlatformShieldCapacity? {
        await readShieldCapacity()
    }

    func shieldedSpendCeiling(feeKind: PlatformWalletManager.ShieldedFeeKind) async -> UInt64? {
        await MainActor.run { ShieldedTransferCoordinator.spendCeilingCredits(feeKind: feeKind) }
    }

    func shieldedSpendWaiting() async -> ShieldedSpendWaiting {
        await MainActor.run { ShieldedTransferCoordinator.spendWaitingForConfirmation() }
    }
}

/// The active wallet's addresses, as the top-up itself reads them
/// (`PlatformPaymentIdentityFundingPolicy.currentCandidates`).
struct LivePlatformFundingCandidates: PlatformFundingCandidatesReading {
    func fundingCandidates() async -> [PlatformPaymentIdentityFundingPolicy.Candidate]? {
        await MainActor.run { try? PlatformPaymentIdentityFundingPolicy.currentCandidates() }
    }
}

/// The same preview the Send screen's Max is planned from (`LiveSendMaxPlanner`) and the drain re-checks.
struct LiveCoreDrainPreview: CoreDrainPreviewing {
    @MainActor
    func drainPreview() async -> CoreDrainPreview? {
        guard let context = try? CoreShieldedDrainService.currentContext(),
              let manager = try? CoreShieldedDrainService().manager(for: context),
              let quote = try? await manager.shieldedWalletDrainPreview(walletId: context.walletId)
        else { return nil }
        let recipientCredits = quote.status == .insufficientFunds ? nil : quote.estimatedRecipientCredits
        return CoreDrainPreview(
            candidateDuffs: quote.candidateBalanceDuffs,
            recipientDuffs: recipientCredits.map { $0 / PlatformPaymentIdentityFundingPolicy.creditsPerDuff })
    }
}

/// The transfer ended in no terminal phase and left no error.
private struct UnfinishedTransfer: Error {}

/// A Shielded destination's raw address, only when its bech32m HRP names the running network (`dash` on mainnet,
/// `tdash` on any other), so no asset lock or SDK call runs for another network's address.
enum ShieldedDestination {
    @MainActor
    static func raw43(_ text: String, onMainnet: Bool = WalletEnvironment.isMainnet) -> Data? {
        guard let decoded = DashAddressClassifier.decodeBech32m(text), decoded.isMainnet == onMainnet,
              case .shielded(let raw43) = decoded.form else { return nil }
        return raw43
    }
}

/// Each route runs the existing asset-lock path of its destination and reads the result off it.
struct LiveCoreTwoStepSend: CoreTwoStepSending {
    private typealias CoordinatorError = ShieldedTransferCoordinator.CoordinatorError

    /// Builds the coordinator the Shielded route runs on.
    var makeCoordinator: @MainActor () -> ShieldedTransferCoordinator = { ShieldedTransferCoordinator() }
    /// The registry the external routes claim their built lock in, and their record of locks paying someone else.
    var inFlight: ShieldedAssetLocksInFlight = .shared
    var externalLocks: ExternalAssetLockRecords = .shared
    /// The Max drain's confirmation from a fresh preview (`drainConfirmation`): the one reader the drain runs at send
    /// and Confirm's Send runs before its prompt (`drainRefusal`).
    var confirmDrain: @MainActor (_ confirmedDuffs: UInt64, _ confirmedFeeDuffs: UInt64) async throws
        -> CoreShieldedDrainConfirmation = { try await Self.drainConfirmation(confirmedDuffs: $0, confirmedFeeDuffs: $1) }

    func run(
        route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64, lockMinerFeeDuffs: UInt64,
        isMax: Bool, paysCurrentIdentity: Bool
    ) async -> CoreTwoStepResult {
        switch route {
        case .coreToShielded:
            return await toShielded(
                destination: destination, amount: amount, feeDuffs: bindingFeeDuffs, lockMinerFeeDuffs: lockMinerFeeDuffs,
                isMax: isMax)
        case .coreToIdentity:
            return await toIdentity(
                destination: destination, amount: amount, platformFeeDuffs: bindingFeeDuffs,
                lockMinerFeeDuffs: lockMinerFeeDuffs, paysCurrentIdentity: paysCurrentIdentity)
        case .coreToPlatform:
            return await toPlatformAddress(
                destination: destination, amount: amount, platformFeeDuffs: bindingFeeDuffs,
                lockMinerFeeDuffs: lockMinerFeeDuffs)
        case .coreToCore, .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform,
             .shieldedToIdentity, .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity,
             .identityToCore, .identityToPlatform, .identityToIdentity:
            preconditionFailure("\(route) is not a Core asset-lock route")
        }
    }

    /// The refusals `run` meets before any lock that read no state of their own: a destination it cannot read, and on
    /// a Max to Shielded the drain no longer confirmed (`drainRefusal`). The send slot, offline, a removal reloading
    /// the wallet and the input limit are `lockRefusal`'s, which the executor runs on its own.
    @MainActor
    func refusalBeforeSend(
        route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64, lockMinerFeeDuffs: UInt64,
        isMax: Bool
    ) async -> Error? {
        switch route {
        case .coreToShielded:
            guard ShieldedDestination.raw43(destination.text) != nil else { return CoordinatorError.noShieldedAddress }
            guard isMax else { return nil }
            return await drainRefusal(amount: amount, fee: bindingFeeDuffs)
        case .coreToIdentity:
            guard Self.identityId(of: destination) != nil else {
                return PlatformAddressSyncCoordinator.SendError.invalidDestination
            }
            return nil
        case .coreToPlatform:
            guard Self.platformRecipient(of: destination) != nil else {
                return PlatformAddressSyncCoordinator.SendError.invalidDestination
            }
            // The lock's remainder goes to an own address of the type the network credits, so without the version
            // nothing is built (`fundExternalFromCore`): refused here, before the PIN.
            guard case .failure(let refusal) = PlatformRecipientPolicy.ownFundingType(
                verifiedVersion: PlatformAddressSyncCoordinator.shared.verifiedProtocolVersion) else { return nil }
            return refusal
        case .coreToCore, .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform,
             .shieldedToIdentity, .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity,
             .identityToCore, .identityToPlatform, .identityToIdentity:
            return nil
        }
    }

    /// Why the Max drain of `amount` with `fee` on top would not start now, read as `run` reads it
    /// (`drainFailure`); nil when the drain still pays exactly that. The confirmation read is dropped: the drain reads
    /// its own when it runs.
    @MainActor
    func drainRefusal(amount: UInt64, fee: UInt64) async -> Error? {
        do {
            _ = try await confirmDrain(amount, fee)
            return nil
        } catch {
            return Self.drainFailure(error)
        }
    }

    /// The drain's confirmation failed before the drain began: read by the one proof as every failure is, so nothing
    /// was built or sent unless Rust classes the preview's failure otherwise.
    static func drainFailure(_ error: Error) -> Error {
        verdictRead(error, sentNothing: SpendFailureProof.sentNothing(error, afterSpendCall: false))
    }

    /// The Core asset-lock routes' own refusals that need no PIN and read nothing over the network, as the send meets
    /// them: another send in the one send slot or a stopping wallet, offline, a removal reloading the wallet
    /// (`walletReloading`), and a lock over the input limit where the send checks it (`lockInputCheck`).
    @MainActor
    static func lockRefusal(route: SendRoute, amount: UInt64, platformFeeDuffs: UInt64, isMax: Bool) -> Error? {
        do {
            try SendInFlight.refuseIfActive()
            try WalletSendService.ensureOnline()
        } catch {
            return error
        }
        if ShieldedAssetLocksInFlight.shared.isRemovalInProgress { return CoordinatorError.walletReloading }
        guard let check = lockInputCheck(route: route, amount: amount, platformFeeDuffs: platformFeeDuffs, isMax: isMax)
        else { return nil }
        do {
            try AssetLockInputLimit.requireFits(check)
            return nil
        } catch {
            return error
        }
    }

    /// The input check of the lock a route builds: a Core top-up's lock (`toIdentity`) and a Core to Platform lock
    /// (`toPlatformAddress`), both under Platform's input budget, a typed Core to Shielded
    /// amount's BIP44 lock (`performAssetLock`). nil for the Max drain, whose lock the SDK builds, and when the lock
    /// cannot be worked out (the send refuses it itself).
    @MainActor
    static func lockInputCheck(
        route: SendRoute, amount: UInt64, platformFeeDuffs: UInt64, isMax: Bool
    ) -> AssetLockInputLimit.Check? {
        switch route {
        case .coreToIdentity, .coreToPlatform:
            return identityTopUpLockDuffs(amountDuffs: amount, platformFeeDuffs: platformFeeDuffs)
                .map(identityTopUpInputCheck(lockDuffs:))
        case .coreToShielded:
            guard !isMax else { return nil }
            return ShieldedTransferCoordinator.bip44LockValueDuffs(recipientAmountDuffs: amount)
                .map(ShieldedTransferCoordinator.shieldInputCheck(lockValueDuffs:))
        case .coreToCore, .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform,
             .shieldedToIdentity, .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity,
             .identityToCore, .identityToPlatform, .identityToIdentity:
            return nil
        }
    }

    /// The input check of a Core top-up's or Core to Platform lock of `lockDuffs`.
    static func identityTopUpInputCheck(lockDuffs: UInt64) -> AssetLockInputLimit.Check {
        AssetLockInputLimit.Check(amountDuffs: lockDuffs, inputBudget: AssetLockInputPolicy.platformInputBudget)
    }

    /// The 32-byte identity ID a Core top-up pays; nil when the destination is not one.
    static func identityId(of destination: Destination) -> Data? {
        guard let identityId = ScriptAddressCodec.base58Decode(destination.text), identityId.count == 32 else {
            return nil
        }
        return identityId
    }

    /// The Platform address a Core to Platform send pays, when it is of a key form (the only ones the SDK's lock takes)
    /// and names the running network; nil otherwise.
    @MainActor
    static func platformRecipient(of destination: Destination) -> PlatformAddressDestination? {
        guard let recipient = PlatformAddressDestination(
            bech32mAddress: destination.text, onMainnet: WalletEnvironment.isMainnet) else { return nil }
        // Storage type bytes: 0x00 P2PKH, 0x02 P2PQKH.
        return recipient.storageBytes.first == 0x00 || recipient.storageBytes.first == 0x02 ? recipient : nil
    }

    /// The coordinator adds the Type-18 pool fee on top of `amount`. Max drains the whole wallet to the recipient;
    /// `feeDuffs` is what Confirm showed it takes beyond the Max.
    @MainActor
    private func toShielded(
        destination: Destination, amount: UInt64, feeDuffs: UInt64, lockMinerFeeDuffs: UInt64, isMax: Bool
    ) async -> CoreTwoStepResult {
        guard let raw43 = ShieldedDestination.raw43(destination.text) else {
            return .failed(CoordinatorError.noShieldedAddress, assetLockRecorded: false)
        }
        let coordinator = makeCoordinator()
        if isMax {
            do {
                let confirmation = try await confirmDrain(amount, feeDuffs)
                await coordinator.performWalletDrain(confirmation, recipient: .external(raw43: raw43))
            } catch {
                return .failed(Self.drainFailure(error), assetLockRecorded: false)
            }
        } else {
            await coordinator.performAssetLock(
                recipientAmountDuffs: amount, recipientRaw43: raw43, maxFeeDuffs: lockMinerFeeDuffs)
        }
        return Self.result(of: coordinator)
    }

    @MainActor
    static func result(of coordinator: ShieldedTransferCoordinator) -> CoreTwoStepResult {
        result(
            phase: coordinator.phase, lastFailure: coordinator.lastFailure,
            keptLock: coordinator.lastAssetLockOutPoint.map {
                HeldAssetLock(
                    fundingTypeRaw: ShieldedTransferCoordinator.shieldedAssetLockFundingType,
                    txidWire: $0.txidWire, vout: $0.vout)
            },
            sentNothing: coordinator.lastFailureSentNothing, spendCalled: coordinator.spendCalled)
    }

    /// What a coordinator's asset-lock call reports once it returned. `keptLock` is the lock this send built and the
    /// coordinator still keeps after the failure (`ShieldedTransferCoordinator.keepsLockForRetry`). The send is
    /// `lockHeld` only when the wallet classes the failure lock held (`PlatformPaymentDelivery.lockHeld`) at that same
    /// outpoint: the money of this send is in it. A kept lock without that class is no proof (the wallet may have
    /// dropped the row, or the Platform step may have been submitted), and a lock the wallet names that this send did
    /// not build is not this send's: both are decided as before (in flight while a lock is kept).
    /// Otherwise the coordinator's verdict decides (`sentNothing`, `ShieldedTransferCoordinator.lastFailureSentNothing`,
    /// from `SpendFailureProof`): a failure it could not prove sent nothing is in progress (`PaymentMayHaveLeft`); one
    /// Rust classes not sent keeps its words; any other proven one failed before the SDK lock call (authorization,
    /// sync, a pending drain, a preview, the environment) and built and sent nothing (`TransferStoppedBeforeLock`).
    /// A call that returned without a failure and before its lock call (`spendCalled` false) started nothing.
    static func result(
        phase: ShieldedTransferCoordinator.Phase, lastFailure: Error?, keptLock: HeldAssetLock?,
        sentNothing: Bool = false, spendCalled: Bool = true
    ) -> CoreTwoStepResult {
        let lockKept = keptLock != nil
        switch phase {
        case .success:
            return .completed
        case .submittedUnconfirmed:
            return .unconfirmed
        // Every phase that is not an outcome: the call returned without one, or failed.
        case .idle, .signing, .locking, .proving, .broadcasting, .failed:
            let failure = lastFailure ?? UnfinishedTransfer()
            if let keptLock, heldLock(classedBy: failure) == keptLock { return .lockHeld(keptLock, after: failure) }
            if lockKept { return .failed(failure, assetLockRecorded: true) }
            let proven = lastFailure == nil ? !spendCalled : sentNothing
            return .failed(verdictRead(failure, sentNothing: proven), assetLockRecorded: false)
        }
    }

    /// The error a failed coordinator call reports, read by the coordinator's verdict (`sentNothing`): one it could not
    /// prove sent nothing is in progress (`PaymentMayHaveLeft`); a proven one keeps its own error when that error says
    /// not sent or Rust classes it not sent (its words, or in progress when another payment may block it), else it is
    /// `TransferStoppedBeforeLock`.
    static func verdictRead(_ failure: Error, sentNothing: Bool) -> Error {
        guard sentNothing else { return PaymentMayHaveLeft(underlying: failure) }
        if case .notSent = SendOutcome(error: failure) { return failure }
        // An SDK refusal the proof accepts on its own (Rust's not-sent class) keeps its words. One another payment may
        // have caused before the spend call reaches here as `shieldedSweepWaiting` (the coordinator's `handleFailure`).
        if AssetLockInputLimit.innermost(failure) is PlatformWalletError,
           SpendFailureProof.sentNothing(failure, afterSpendCall: true) { return failure }
        return TransferStoppedBeforeLock(underlying: failure)
    }

    /// The lock a failure's wallet class says holds the money (`PlatformPaymentDelivery.lockHeld`), as a lock of
    /// `fundingTypeRaw`: the route's own type (Core to Shielded by default). nil for any other class.
    static func heldLock(
        classedBy failure: Error, fundingTypeRaw: Int = ShieldedTransferCoordinator.shieldedAssetLockFundingType
    ) -> HeldAssetLock? {
        guard case .lockHeld(let outPoint)? = SpendFailureProof.rustClass(of: failure)?.delivery else { return nil }
        return HeldAssetLock(fundingTypeRaw: fundingTypeRaw, txidWire: outPoint.txid, vout: outPoint.vout)
    }

    /// A Core payment to someone else that failed after the SDK reported its lock as built (`built`): the send is
    /// `lockHeld` only when the wallet classes the failure lock held at that same outpoint, as for a Core to Shielded
    /// lock (`result(phase:lastFailure:keptLock:)`). nil otherwise: the route reads the failure as any other.
    static func externalLockHeld(
        after failure: Error, built: AssetLockBuiltOutPoint?, fundingTypeRaw: Int
    ) -> CoreTwoStepResult? {
        guard let built,
              let held = heldLock(classedBy: failure, fundingTypeRaw: fundingTypeRaw),
              held.txidWire == built.txid, held.vout == built.vout else { return nil }
        return .lockHeld(held, after: failure)
    }

    /// `PersistentAssetLock.fundingTypeRaw` of the two Core locks that pay someone else: an unbound identity top-up
    /// and a Platform-address funding. Their resume pays the recipients the lock recorded.
    static let unboundIdentityTopUpFundingType = 2
    static let platformAddressFundingType = 4

    /// The Max drain's confirmation, read from a fresh preview. The drain sweeps whatever is eligible when it builds,
    /// so the preview must still pay the recipient exactly the confirmed Max out of exactly the confirmed balance
    /// (Max plus fee). Any change, up or down (`drainBalanceChanged`), and a preview that cannot be read again
    /// (`drainPreviewUnreadable`), is a Max not confirmed before any lock: Send failed says so and the flow plans the
    /// Max again behind it. A
    /// wallet or network that is changing (no context, a removal reloading the runtime, or another manager once the
    /// read returns, whatever it returned) is not a Max to plan again: the send fails before any lock
    /// (`walletReloading`). The read runs as a funding call, as the drain's own does, so no removal reloads under it.
    @MainActor
    private static func drainConfirmation(
        confirmedDuffs: UInt64, confirmedFeeDuffs: UInt64
    ) async throws -> CoreShieldedDrainConfirmation {
        guard ShieldedAssetLocksInFlight.shared.beginFundingCall() else {
            DWLogger.log("External send refused: a removal is reloading the wallet before the Max drain")
            throw CoordinatorError.walletReloading
        }
        defer { ShieldedAssetLocksInFlight.shared.endFundingCall() }
        let context: CoreShieldedDrainContext
        let manager: PlatformWalletManager
        do {
            context = try CoreShieldedDrainService.currentContext()
            manager = try CoreShieldedDrainService().manager(for: context)
        } catch {
            DWLogger.log("External send refused: no Max drain context at send (\(type(of: error)))")
            throw CoordinatorError.walletReloading
        }
        let quote = try await CoreShieldedDrainService.previewAgain(
            begunWith: manager,
            read: { try await manager.shieldedWalletDrainPreview(walletId: context.walletId) },
            currentManager: { try CoreShieldedDrainService().manager(for: context) },
            contextChanged: CoordinatorError.walletReloading,
            logPrefix: "External send refused")
        guard drainQuoteMatches(quote, confirmedDuffs: confirmedDuffs, confirmedFeeDuffs: confirmedFeeDuffs) else {
            throw CoordinatorError.drainBalanceChanged
        }
        return CoreShieldedDrainConfirmation(context: context, quote: quote)
    }

    /// Whether a drain preview pays exactly what Confirm showed: the Max to the recipient and the fee on top of it.
    nonisolated static func drainQuoteMatches(
        _ quote: WalletDrainPreview, confirmedDuffs: UInt64, confirmedFeeDuffs: UInt64
    ) -> Bool {
        guard quote.status != .insufficientFunds, let recipientCredits = quote.estimatedRecipientCredits else {
            return false
        }
        let (confirmedCandidate, overflow) = confirmedDuffs.addingReportingOverflow(confirmedFeeDuffs)
        return !overflow
            && recipientCredits / PlatformPaymentIdentityFundingPolicy.creditsPerDuff == confirmedDuffs
            && quote.candidateBalanceDuffs == confirmedCandidate
    }

    /// Whether an asset lock may have been built when a Core top-up threw `error`: unless the failure proves nothing
    /// was sent (`SpendFailureProof`, after the SDK call: Rust's not-sent class), one may have (ADR-0040: doubt is
    /// `inFlight`). The input limit is never one: the pre-check refuses before the call, and `mappingRefusal` maps only
    /// a refusal Rust classes not sent. Read through the coordinators' wrappers (`AssetLockInputLimit.innermost`).
    static func lockMayExist(after error: Error) -> Bool {
        if AssetLockInputLimit.innermost(error) is AssetLockInputLimit.TooManyInputsError { return false }
        return !SpendFailureProof.sentNothing(error, afterSpendCall: true)
    }

    /// The lock a Core → Identity send builds: the amount plus the top-up's Platform fee, which Platform takes out of
    /// the lock, so the identity receives at least the amount. `nil` when the sum overflows.
    nonisolated static func identityTopUpLockDuffs(amountDuffs: UInt64, platformFeeDuffs: UInt64) -> UInt64? {
        let (lock, overflow) = amountDuffs.addingReportingOverflow(platformFeeDuffs)
        return overflow ? nil : lock
    }

    /// The Current identity is topped up with `topUpIdentityWithFunding`, which reports no asset-lock outpoint, so a
    /// failure is classified by its type. Someone else's identity is topped up through a lock that records it
    /// (`topUpExternalIdentityWithFunding`, dashpay/platform#5931/#6139), which reports its outpoint once built and
    /// is held to the miner fee Confirm showed (`lockMinerFeeDuffs`). Which one is the executor's decision
    /// (`PreparedExternalSend.paysCurrentIdentity`, Send's read verified at Continue), never read again here.
    @MainActor
    private func toIdentity(
        destination: Destination, amount: UInt64, platformFeeDuffs: UInt64, lockMinerFeeDuffs: UInt64,
        paysCurrentIdentity: Bool
    ) async -> CoreTwoStepResult {
        // Held like the coordinator's asset-lock calls, so a removal of unconfirmed transactions cannot reload the
        // runtime under the funding call and lose the just-built lock's local record.
        guard inFlight.beginFundingCall() else {
            return .failed(CoordinatorError.walletReloading, assetLockRecorded: false)
        }
        defer { inFlight.endFundingCall() }
        guard let wallet = SwiftDashSDKHost.shared.wallet, let network = SwiftDashSDKHost.shared.runningNetwork else {
            return .failed(CoordinatorError.noWallet, assetLockRecorded: false)
        }
        guard let identityId = Self.identityId(of: destination) else {
            return .failed(PlatformAddressSyncCoordinator.SendError.invalidDestination, assetLockRecorded: false)
        }
        guard let lockDuffs = Self.identityTopUpLockDuffs(amountDuffs: amount, platformFeeDuffs: platformFeeDuffs)
        else {
            return .failed(PlatformAddressSyncCoordinator.SendError.invalidAmount, assetLockRecorded: false)
        }
        let check = Self.identityTopUpInputCheck(lockDuffs: lockDuffs)
        guard paysCurrentIdentity else {
            return await toOtherIdentity(
                wallet: wallet, identityId: identityId, lockDuffs: lockDuffs, lockMinerFeeDuffs: lockMinerFeeDuffs,
                check: check)
        }
        do {
            try AssetLockInputLimit.requireFits(check)
            // Announced as the wallet's own top-up, so Receive does not show the rise as received (ADR-0034).
            _ = try await IdentityTopUpDidComplete.announcing(
                walletId: wallet.walletId, network: network, identityId: identityId,
                suppliedCredits: lockDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff) {
                try await AssetLockInputLimit.mappingRefusal(check) {
                    try await wallet.topUpIdentityWithFunding(
                        identityId: identityId, amountDuffs: lockDuffs, accountIndex: 0)
                }
            }
            return .completed
        } catch {
            return Self.refusedBesideUnfinishedLocks(after: error, identityId: identityId, walletId: wallet.walletId)
                ?? Self.identityTopUpFailure(after: error)
        }
    }

    /// Someone else's identity: the lock records the identity it pays before it is broadcast, so an interrupted
    /// payment resumes only to it (`resumeTopUpToRecordedRecipient`).
    @MainActor
    private func toOtherIdentity(
        wallet: ManagedPlatformWallet, identityId: Data, lockDuffs: UInt64, lockMinerFeeDuffs: UInt64,
        check: AssetLockInputLimit.Check
    ) async -> CoreTwoStepResult {
        let claim = BuiltLockClaim(walletId: wallet.walletId, registry: inFlight, records: externalLocks)
        var consumed = false
        defer { claim.finish(consumed: consumed) }
        do {
            try AssetLockInputLimit.requireFits(check)
            _ = try await AssetLockInputLimit.mappingRefusal(check) {
                try await wallet.topUpExternalIdentityWithFunding(
                    identityId: identityId, amountDuffs: lockDuffs, accountIndex: 0, maxFeeDuffs: lockMinerFeeDuffs,
                    onAssetLockBuilt: claim.handler)
            }
            consumed = true
            return .completed
        } catch {
            if let refused = Self.feeAboveCeiling(after: error, lockDuffs: lockDuffs) { return refused }
            if let held = Self.externalLockHeld(
                after: error, built: claim.outPoint, fundingTypeRaw: Self.unboundIdentityTopUpFundingType) {
                DWLogger.log("External send: Core top-up of another identity failed with its asset lock held")
                return held
            }
            return Self.refusedBesideUnfinishedLocks(after: error, identityId: identityId, walletId: wallet.walletId)
                ?? Self.identityTopUpFailure(after: error)
        }
    }

    /// Someone else's Platform address: the lock pays `amount` to it and the reserve to this wallet's remainder
    /// address, and records both before it is broadcast (dashpay/platform#5930/#6272). The address must name the
    /// running network, as a Shielded one must (`ShieldedDestination`). The lock is held to the miner fee Confirm
    /// showed (`lockMinerFeeDuffs`).
    @MainActor
    private func toPlatformAddress(
        destination: Destination, amount: UInt64, platformFeeDuffs: UInt64, lockMinerFeeDuffs: UInt64
    ) async -> CoreTwoStepResult {
        guard inFlight.beginFundingCall() else {
            return .failed(CoordinatorError.walletReloading, assetLockRecorded: false)
        }
        defer { inFlight.endFundingCall() }
        guard let walletId = SwiftDashSDKHost.shared.wallet?.walletId else {
            return .failed(CoordinatorError.noWallet, assetLockRecorded: false)
        }
        guard let recipient = Self.platformRecipient(of: destination) else {
            return .failed(PlatformAddressSyncCoordinator.SendError.invalidDestination, assetLockRecorded: false)
        }
        let (lockDuffs, overflow) = amount.addingReportingOverflow(platformFeeDuffs)
        guard !overflow else {
            return .failed(PlatformAddressSyncCoordinator.SendError.invalidAmount, assetLockRecorded: false)
        }
        let check = Self.identityTopUpInputCheck(lockDuffs: lockDuffs)
        let claim = BuiltLockClaim(walletId: walletId, registry: inFlight, records: externalLocks)
        var consumed = false
        defer { claim.finish(consumed: consumed) }
        do {
            try AssetLockInputLimit.requireFits(check)
            _ = try await AssetLockInputLimit.mappingRefusal(check) {
                try await PlatformAddressSyncCoordinator.shared.fundExternalFromCore(
                    recipient: recipient, recipientAmountDuffs: amount, lockValueDuffs: lockDuffs,
                    maxFeeDuffs: lockMinerFeeDuffs, onAssetLockBuilt: claim.handler)
            }
            consumed = true
            return .completed
        } catch {
            if let refused = Self.feeAboveCeiling(after: error, lockDuffs: lockDuffs) { return refused }
            if let held = Self.externalLockHeld(
                after: error, built: claim.outPoint, fundingTypeRaw: Self.platformAddressFundingType) {
                DWLogger.log("External send: Core payment to another Platform address failed with its asset lock held")
                return held
            }
            return .failed(error, assetLockRecorded: Self.lockMayExist(after: error))
        }
    }

    /// The SDK refused the lock because its build would pay a higher miner fee than Confirm showed: nothing was
    /// built or sent. Keeps the reported fee for the next confirmation and fails with it, as the coordinator's Core
    /// routes do (`assetLockFeeRose`). nil for any other error.
    @MainActor
    static func feeAboveCeiling(after error: Error, lockDuffs: UInt64) -> CoreTwoStepResult? {
        guard let feeDuffs = AssetLockFeeQuote.refusedFeeDuffs(AssetLockInputLimit.innermost(error)) else {
            return nil
        }
        DWLogger.log("External send refused: the asset lock's miner fee is above the confirmed one")
        AssetLockFeeQuote.recordRefusal(lockDuffs: lockDuffs, feeDuffs: feeDuffs)
        return .failed(CoordinatorError.assetLockFeeRose(feeDuffs: feeDuffs), assetLockRecorded: false)
    }

    /// The lock a Core payment to someone else builds: the SDK's built-lock callback claims it in
    /// `ShieldedAssetLocksInFlight` before its row is persisted, as the coordinator's fresh builds do
    /// (`beginNewAssetLock`), so no surface offers to finish it and no resume claims it while the send runs; and
    /// records it as a payment to someone else (`ExternalAssetLockRecords`), which every resume reads. The route
    /// ends it once (`finish`): a lock its call consumed is marked consumed in `ShieldedTxLookup` before the claim
    /// goes, as the coordinator ends a successful build (`markInFlightLockConsumed`), so no surface offers to finish
    /// it before the next snapshot; a failed one only drops the claim.
    final class BuiltLockClaim: @unchecked Sendable {
        private let walletId: Data
        private let registry: ShieldedAssetLocksInFlight
        private let records: ExternalAssetLockRecords
        private let lookup: ShieldedTxLookup
        private let built = OSAllocatedUnfairLock<AssetLockBuiltOutPoint?>(initialState: nil)

        init(walletId: Data, registry: ShieldedAssetLocksInFlight, records: ExternalAssetLockRecords,
             lookup: ShieldedTxLookup = .shared) {
            self.walletId = walletId
            self.registry = registry
            self.records = records
            self.lookup = lookup
        }

        /// For the SDK's built-lock callback, on its worker thread.
        var handler: AssetLockBuiltHandler {
            { [self] outPoint in
                records.record(walletId: walletId, txidWire: outPoint.txid, vout: outPoint.vout)
                registry.claimBuiltLock(.init(txidWire: outPoint.txid, vout: outPoint.vout))
                built.withLock { $0 = outPoint }
            }
        }

        /// The lock the SDK reported built, if it did.
        var outPoint: AssetLockBuiltOutPoint? { built.withLock { $0 } }

        @MainActor
        func finish(consumed: Bool) {
            guard let outPoint else { return }
            if consumed { lookup.markConsumed(txidWire: outPoint.txid) }
            registry.release(.init(txidWire: outPoint.txid, vout: outPoint.vout))
        }
    }

    static let coreTopUpMinimumRefusal = MinimumAmountRefusal(
        minimumCredits: DWIdentityRegistrationCoordinator.minimumCoreTopUpDuffs
            * PlatformPaymentIdentityFundingPolicy.creditsPerDuff)

    /// A Core top-up the SDK refused beside earlier unfinished ones of the same identity: no lock of this send exists,
    /// and the refusal keeps the identity for the warning. nil for any other error.
    static func refusedBesideUnfinishedLocks(after error: Error, identityId: Data, walletId: Data) -> CoreTwoStepResult? {
        UnfinishedLocksRefusal.refusal(in: error, payment: .topUp(identityId: identityId), walletId: walletId)
            .map { .failed(UnfinishedLocksRefused(refusal: $0), assetLockRecorded: false) }
    }

    /// What a Core top-up that threw `error` reports. `toIdentity` passes a 32-byte identity id, so the SDK's
    /// invalid-parameter refusal is its minimum-amount check when the wallet classes it not sent (`lockMayExist`).
    static func identityTopUpFailure(after error: Error) -> CoreTwoStepResult {
        if case .invalidParameter? = error as? PlatformWalletError, !lockMayExist(after: error) {
            return .failed(coreTopUpMinimumRefusal, assetLockRecorded: false)
        }
        return .failed(error, assetLockRecorded: lockMayExist(after: error))
    }
}

/// Each route runs the coordinator call the old Send makes and reads the result off the coordinator's phase. A failed
/// run carries its error and `handedOver: false`: `SendOutcome` decides from the error whether anything left.
struct LiveShieldedPlatformSend: ShieldedPlatformSending {
    private typealias CoordinatorError = ShieldedTransferCoordinator.CoordinatorError

    /// The send in the credits the coordinator counts.
    private struct Request {
        let route: SendRoute
        let destination: Destination
        let credits: UInt64
        /// The fee Confirm showed, which a Platform transfer or withdrawal is held to (`platformFeeLimitCredits`).
        let bindingFeeDuffs: UInt64
        let isMax: Bool
        let shieldedPlan: PlannedShieldedSpend?
    }

    /// The reader of a Shielded Max's sweep before its spend; the coordinator's spend runs the same one
    /// (`ShieldedTransferCoordinator.sweepRefusal`).
    var sweepRefusal: @MainActor (ShieldedSpendPlan, _ toCoreAddress: String?) async -> Error? = {
        await Self.liveSweepRefusal($0, toCoreAddress: $1)
    }
    /// The reader of Platform to Shielded's shield capacity for the credits and the most the shield may keep for its
    /// fee; `performShield` runs the same one (`ShieldedTransferCoordinator.shieldCapacityRefusal`).
    var shieldCapacityRefusal: @MainActor (_ amountCredits: UInt64, _ maxFeeCredits: UInt64) async -> Error? = {
        await ShieldedTransferCoordinator.shieldCapacityRefusal(amountCredits: $0, maxFeeCredits: $1)
    }

    func run(
        route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64, isMax: Bool,
        shieldedPlan: PlannedShieldedSpend?
    ) async -> CreditsSendResult {
        switch Self.request(
            route: route, destination: destination, amount: amount, bindingFeeDuffs: bindingFeeDuffs, isMax: isMax,
            shieldedPlan: shieldedPlan) {
        case .success(let request): return await perform(request)
        case .failure(let error): return .failed(error, handedOver: false)
        }
    }

    /// The refusals `run` meets before its spend call: an amount it cannot count, a recipient it cannot read, and the
    /// readers its coordinator call runs before authorizing: a Shielded Max's sweep (`sweepRefusal`) and Platform to
    /// Shielded's capacity (`shieldCapacityRefusal`), read as `perform` reads the coordinator's failure.
    func refusalBeforeSend(
        route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64, isMax: Bool,
        shieldedPlan: PlannedShieldedSpend?
    ) async -> Error? {
        switch Self.request(
            route: route, destination: destination, amount: amount, bindingFeeDuffs: bindingFeeDuffs, isMax: isMax,
            shieldedPlan: shieldedPlan) {
        case .success(let request): return await refusal(before: request)
        case .failure(let error): return error
        }
    }

    /// The send in the credits the coordinator counts: what the SDK plan's recipient receives on a Shielded source.
    private static func request(
        route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64, isMax: Bool,
        shieldedPlan: PlannedShieldedSpend?
    ) -> Result<Request, PlatformAddressSyncCoordinator.SendError> {
        let (amountCredits, amountOverflow) = amount.multipliedReportingOverflow(
            by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
        guard !amountOverflow else { return .failure(.invalidAmount) }
        return .success(Request(
            route: route, destination: destination, credits: shieldedPlan?.recipientCredits ?? amountCredits,
            bindingFeeDuffs: bindingFeeDuffs, isMax: isMax, shieldedPlan: shieldedPlan))
    }

    /// The most a Platform transfer, shield or withdrawal may keep for its Platform fee, from the fee Confirm showed. A
    /// withdrawal's shown fee also holds the Core fee, which Platform takes out of what it withdraws, so it is not
    /// part of the limit. nil when the shown fee cannot hold a Platform fee: the coordinator then refuses the spend.
    static func platformFeeLimitCredits(route: SendRoute, bindingFeeDuffs: UInt64) -> UInt64? {
        let (shown, overflow) = bindingFeeDuffs.multipliedReportingOverflow(
            by: PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
        guard !overflow, shown > 0 else { return nil }
        guard route == .platformToCore else { return shown }
        return shown > WithdrawalCoreFee.feeCredits ? shown - WithdrawalCoreFee.feeCredits : nil
    }

    @MainActor
    private func refusal(before request: Request) async -> Error? {
        let found: Error?
        switch request.route {
        case .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity:
            let step = Self.shieldedSpendStep(
                route: request.route, destination: request.destination, credits: request.credits,
                isMax: request.isMax, plan: request.shieldedPlan)
            switch step {
            case .refused(.failed(let error, _)): return error
            // No plan to spend: the send itself reports it (`notStarted`).
            case .refused(.completed), .refused(.unconfirmed), .refused(.notStarted): return nil
            case .call: break
            }
            // Only a Max re-plans its sweep before the spend; a typed amount runs its plan as it is.
            guard request.isMax, let sdkPlan = request.shieldedPlan?.sdkPlan else { return nil }
            found = await sweepRefusal(
                sdkPlan, LiveShieldedSpendPlanner.coreAddress(route: request.route, destination: request.destination))
        case .platformToShielded:
            guard shieldedRaw43(request.destination) != nil else { return CoordinatorError.noShieldedAddress }
            guard let feeLimit = Self.platformFeeLimitCredits(
                route: request.route, bindingFeeDuffs: request.bindingFeeDuffs)
            else { return CoordinatorError.platformFeeUnavailable }
            found = await shieldCapacityRefusal(request.credits, feeLimit)
        case .platformToCore, .platformToPlatform, .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform,
             .platformToIdentity, .identityToCore, .identityToPlatform, .identityToIdentity:
            found = nil
        }
        guard let found else { return nil }
        return Self.readBeforeSpend(found, route: request.route, isMax: request.isMax)
    }

    /// A failure a coordinator call meets before its spend call, read as `perform` reads the coordinator's: the
    /// coordinator's reading of a failure before the spend (`blockedBeforeSpend`, `failureProvesNothingSent`), then
    /// `maxRead` and `verdictRead`.
    @MainActor
    static func readBeforeSpend(_ failure: Error, route: SendRoute, isMax: Bool) -> Error {
        let blocked = ShieldedTransferCoordinator.blockedBeforeSpend(failure, spendCalled: false, lockHeld: false)
        let sentNothing = blocked != nil || ShieldedTransferCoordinator.failureProvesNothingSent(
            failure, spendCalled: false, lockHeld: false, proven: nil)
        return LiveCoreTwoStepSend.verdictRead(
            maxRead(blocked ?? failure, route: route, isMax: isMax), sentNothing: sentNothing)
    }

    /// The active wallet's re-plan of `plan`'s sweep. Without an open wallet there is nothing to re-plan here; the
    /// spend then refuses before it starts (`notStarted` or the coordinator's own environment check).
    @MainActor
    private static func liveSweepRefusal(_ plan: ShieldedSpendPlan, toCoreAddress: String?) async -> Error? {
        guard let manager = SwiftDashSDKHost.shared.manager, let wallet = SwiftDashSDKHost.shared.wallet else {
            return nil
        }
        return await ShieldedTransferCoordinator.sweepRefusal(
            plan: plan, toCoreAddress: toCoreAddress, manager: manager, walletId: wallet.walletId)
    }

    @MainActor
    private func perform(_ request: Request) async -> CreditsSendResult {
        let coordinator = ShieldedTransferCoordinator()
        let refusal: CreditsSendResult?
        switch request.route {
        case .shieldedToShielded, .shieldedToContact, .shieldedToCore, .shieldedToPlatform, .shieldedToIdentity:
            refusal = await performShielded(coordinator, request)
        default:
            refusal = await performPlatform(coordinator, request)
        }
        if let refusal { return refusal }
        switch coordinator.phase {
        case .success:
            return .completed
        case .submittedUnconfirmed:
            return .unconfirmed
        case .idle, .signing, .locking, .proving, .broadcasting, .failed:
            let failure = coordinator.lastFailure ?? UnfinishedTransfer()
            let proven = coordinator.lastFailure == nil ? !coordinator.spendCalled : coordinator.lastFailureSentNothing
            return .failed(LiveCoreTwoStepSend.verdictRead(
                Self.maxRead(failure, route: request.route, isMax: request.isMax), sentNothing: proven), handedOver: false)
        }
    }

    /// A Platform to Shielded Max is the SDK's capacity, which `performShield` checks again at send: a capacity that
    /// moved, or a check that threw, is a Max not confirmed at send (nothing sent: see `platformShieldCapacityChanged`
    /// in `SendOutcome`). A Shielded Max runs its SDK sweep plan: a fresh sweep at send that selects other notes
    /// (`shieldedSweepChanged`), or notes that moved since (`shieldedPlanChanged`, when the wallet's delivery class reads
    /// the refusal as not sent), are a Max not confirmed too. A typed amount keeps its
    /// own error. A Shielded sweep whose earlier spends or new plan cannot be read is not confirmed either.
    static func maxRead(_ failure: Error, route: SendRoute, isMax: Bool) -> Error {
        if isMax, let refused = failure as? ShieldedSpendPlanRefused, case .failed = refused.reason {
            DWLogger.log("External send refused: the Shielded Max could not be checked at send")
            return MaxNotConfirmedAtSend(underlying: failure)
        }
        guard isMax, let error = failure as? CoordinatorError else { return failure }
        if route.source == .shielded {
            // At spend the coordinator re-plans the sweep: another selection is a Max not confirmed.
            if case .shieldedSweepChanged = error {
                DWLogger.log("External send refused: the Shielded Max is no longer the whole sweep at send")
                return MaxNotConfirmedAtSend(underlying: error)
            }
            guard case .transferFailed(let inner) = error, case PlatformWalletError.shieldedPlanChanged = inner,
                  case .notSent = SendOutcome(error: inner) else { return failure }
            DWLogger.log("External send refused: the Shielded Max plan changed before it was spent")
            return MaxNotConfirmedAtSend(underlying: error)
        }
        guard route == .platformToShielded else { return failure }
        switch error {
        case .platformShieldCapacityChanged, .platformShieldPreflightFailed, .platformFeeUnavailable, .platformFeeRose:
            DWLogger.log("External send refused: the Platform to Shielded Max could not be confirmed at send")
            return MaxNotConfirmedAtSend(underlying: error)
        case .noWallet, .noNetwork, .noModelContainer, .noManager, .noShieldedAddress, .noReceiveAddress,
             .noPlatformAddress, .authCancelled, .authFailed, .shieldedBalanceUnavailable, .shieldedPoolFeeUnavailable,
             .addressFundingFeeUnavailable, .shieldedSweepWaiting, .shieldedSweepChanged, .shieldedAmountExceedsBundle,
             .withdrawalAboveMaximum, .withdrawalBelowMinimum, .coinJoinDrainRequiresSync, .assetLockInFlight, .walletReloading, .drainRecipientUnknown,
             .drainRecipientUnavailable, .assetLockRowMissing, .resumeRecipientMismatch, .drainBalanceChanged,
             .drainPreviewUnreadable, .assetLockFeeRose, .shieldedFeeChanged, .shieldedPlanChanged,
             .shieldedPoolTooSmall, .shieldedSpendRefused, .transferFailed:
            return failure
        }
    }

    /// One Shielded-source coordinator call: the credits, whether it is a sweep, the recipient and the SDK plan it runs.
    enum ShieldedSpendCall: Equatable {
        case transfer(credits: UInt64, sweepAll: Bool, recipientRaw43: Data, plan: PlannedShieldedSpend)
        case withdraw(credits: UInt64, sweepAll: Bool, toCoreAddress: String, plan: PlannedShieldedSpend)
        case unshield(credits: UInt64, sweepAll: Bool, toPlatformAddress: String, plan: PlannedShieldedSpend)
        case identityTopUp(credits: UInt64, sweepAll: Bool, identityId: Data, plan: PlannedShieldedSpend)
    }

    /// The call a Shielded-source send makes, or the result when it cannot be made: a recipient that cannot be read,
    /// or no plan prepared at Continue (nothing is spent without one).
    enum ShieldedSpendStep {
        case call(ShieldedSpendCall)
        case refused(CreditsSendResult)
    }

    /// The coordinator call of a Shielded-source route for `credits` (the plan's credits) and its plan.
    @MainActor
    static func shieldedSpendStep(
        route: SendRoute, destination: Destination, credits: UInt64, isMax: Bool, plan: PlannedShieldedSpend?
    ) -> ShieldedSpendStep {
        switch route {
        case .shieldedToShielded, .shieldedToContact:
            guard let raw43 = ShieldedDestination.raw43(destination.text) else {
                return .refused(.failed(CoordinatorError.noShieldedAddress, handedOver: false))
            }
            guard let plan else { return .refused(.notStarted) }
            return .call(.transfer(credits: credits, sweepAll: isMax, recipientRaw43: raw43, plan: plan))
        case .shieldedToCore:
            guard let plan else { return .refused(.notStarted) }
            return .call(.withdraw(credits: credits, sweepAll: isMax, toCoreAddress: destination.text, plan: plan))
        case .shieldedToPlatform:
            guard let plan else { return .refused(.notStarted) }
            return .call(.unshield(credits: credits, sweepAll: isMax, toPlatformAddress: destination.text, plan: plan))
        case .shieldedToIdentity:
            guard let identityId = ScriptAddressCodec.base58Decode(destination.text), identityId.count == 32 else {
                return .refused(.failed(PlatformAddressSyncCoordinator.SendError.invalidDestination, handedOver: false))
            }
            guard let plan else { return .refused(.notStarted) }
            return .call(.identityTopUp(credits: credits, sweepAll: isMax, identityId: identityId, plan: plan))
        case .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform, .platformToCore, .platformToShielded,
             .platformToPlatform, .platformToIdentity, .identityToCore, .identityToPlatform, .identityToIdentity:
            preconditionFailure("\(route) is not a Shielded-source coordinator route")
        }
    }

    /// Runs the Shielded-source coordinator call against the SDK plan prepared at Continue; a result when the call
    /// could not be made. A plan a test made (no SDK plan in it) is never spent.
    @MainActor
    private func performShielded(
        _ coordinator: ShieldedTransferCoordinator, _ request: Request
    ) async -> CreditsSendResult? {
        let step = Self.shieldedSpendStep(
            route: request.route, destination: request.destination, credits: request.credits, isMax: request.isMax,
            plan: request.shieldedPlan)
        guard case .call(let call) = step else {
            if case .refused(let result) = step { return result }
            return nil
        }
        switch call {
        case let .transfer(credits, sweepAll, raw43, plan):
            guard let sdkPlan = plan.sdkPlan else { return .notStarted }
            await coordinator.performShieldedTransfer(
                amountCredits: credits, quote: nil, sweepAll: sweepAll, recipientRaw43: raw43, plan: sdkPlan)
        case let .withdraw(credits, sweepAll, address, plan):
            guard let sdkPlan = plan.sdkPlan else { return .notStarted }
            await coordinator.performWithdraw(
                amountCredits: credits, quote: nil, sweepAll: sweepAll, toCoreAddress: address, plan: sdkPlan)
        case let .unshield(credits, sweepAll, address, plan):
            guard let sdkPlan = plan.sdkPlan else { return .notStarted }
            await coordinator.performUnshield(
                amountCredits: credits, quote: nil, sweepAll: sweepAll, toPlatformAddress: address, plan: sdkPlan)
        case let .identityTopUp(credits, sweepAll, identityId, plan):
            guard let sdkPlan = plan.sdkPlan else { return .notStarted }
            await coordinator.performIdentityTopUpFromPool(
                amountCredits: credits, sweepAll: sweepAll, identityId: identityId, plan: sdkPlan)
        }
        return nil
    }

    /// Runs the Platform-source coordinator call; a result when the call could not be made.
    @MainActor
    private func performPlatform(
        _ coordinator: ShieldedTransferCoordinator, _ request: Request
    ) async -> CreditsSendResult? {
        let destination = request.destination
        let feeLimit = Self.platformFeeLimitCredits(route: request.route, bindingFeeDuffs: request.bindingFeeDuffs)
        switch request.route {
        case .platformToPlatform:
            await coordinator.performPlatformSend(
                destination: destination.text, amountCredits: request.credits, maxFeeCredits: feeLimit)
        case .platformToCore:
            // Exactly the amount, a Max too (the SDK's maximum); the SDK adds the fee (#1606).
            await coordinator.performPlatformWithdraw(
                amountCredits: request.credits, maxFeeCredits: feeLimit, toCoreAddress: destination.text)
        case .platformToShielded:
            guard let raw43 = shieldedRaw43(destination) else { return noShieldedAddress }
            await coordinator.performShield(
                amountCredits: request.credits, maxFeeCredits: feeLimit, recipientRaw43: raw43)
        default:
            preconditionFailure("\(request.route) is not a Platform-source coordinator route")
        }
        return nil
    }

    private var noShieldedAddress: CreditsSendResult {
        .failed(CoordinatorError.noShieldedAddress, handedOver: false)
    }

    @MainActor
    private func shieldedRaw43(_ destination: Destination) -> Data? {
        ShieldedDestination.raw43(destination.text)
    }
}

/// The identity top-up from Platform credits (`IdentityCreditsTopUp.fromPlatform`, the core of the Top Up sheet). Every
/// identity, the holder's Current one too, takes the SDK's top-up for any identity (dashpay/platform#5929): it reads
/// the identity from Platform, so one Platform does not show yet is `identityNotFound` before anything is signed. A
/// missing wallet is `notStarted`; a failure carries its error.
struct LiveIdentityTopUpFromCredits: IdentityTopUpFromCreditsSending {
    /// The wallet or its store is not open, so nothing was planned or sent.
    struct WalletNotOpen: Error {}

    /// Tops up `identityId` with `amountDuffs` from the Platform addresses; `owner` is whose the identity is, for
    /// History's row.
    var topUp: @MainActor (
        _ identityId: Data, _ amountDuffs: UInt64, _ owner: CreditSendDestinationOwner
    ) async throws -> Void = Self.topUpFromPlatform

    func run(
        route: SendRoute, destination: Destination, amount: UInt64, bindingFeeDuffs: UInt64,
        destinationOwner: CreditSendDestinationOwner
    ) async -> CreditsSendResult {
        await topUp(route: route, destination: destination, amount: amount, owner: destinationOwner)
    }

    @MainActor
    private func topUp(
        route: SendRoute, destination: Destination, amount: UInt64, owner: CreditSendDestinationOwner
    ) async -> CreditsSendResult {
        guard let identityId = ScriptAddressCodec.base58Decode(destination.text), identityId.count == 32
        else { return .notStarted }
        precondition(route == .platformToIdentity, "\(route) is not an identity top-up from credits route")
        do {
            try await topUp(identityId, amount, owner)
            return .completed
        } catch is WalletNotOpen {
            return .notStarted
        } catch let error as PlatformWalletError where IdentityTopUpFromAddresses.isRemovedBeforeSend(error) {
            // The reading History's row of this top-up settles by too (`IdentityTopUpFromAddresses.outcome(of:)`).
            return .notStarted
        } catch {
            // A `PlanningError` is thrown before any credits moved; `SendOutcome(error:)` reports it not sent.
            return .failed(error, handedOver: false)
        }
    }

    @MainActor
    private static func topUpFromPlatform(
        identityId: Data, amountDuffs: UInt64, owner: CreditSendDestinationOwner
    ) async throws {
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let network = SwiftDashSDKHost.shared.runningNetwork,
              let modelContainer = SwiftDashSDKHost.shared.modelContainer
        else { throw WalletNotOpen() }
        // Announced as the wallet's own top-up, so Receive does not show the rise as received (ADR-0034); for
        // someone else's identity nothing in the wallet reads it.
        _ = try await IdentityTopUpDidComplete.announcing(
            walletId: wallet.walletId, network: network, identityId: identityId,
            suppliedCredits: amountDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff) {
            try await IdentityCreditsTopUp().fromPlatform(
                identityId: identityId, amountDuffs: amountDuffs, wallet: wallet, modelContainer: modelContainer,
                destinationOwner: owner)
        }
    }
}

/// The Current identity's credit spends the app already makes (`IdentityCreditSpend`: `withdrawCredits` as
/// `IdentityWithdrawViewModel.withdraw`, `transferCreditsToAddresses` and `transferCredits`), signed by
/// `KeychainSigner`. None of these calls reports a handed-over transition or a Max flag:
/// a failure is `handedOver: false` and `SendOutcome(error:)` decides.
struct LiveIdentityCreditsSend: IdentityCreditsSending {
    func run(
        route: SendRoute, destination: Destination, identityId: Data, amountCredits: UInt64, bindingFeeCredits: UInt64,
        isMax: Bool, destinationOwner: CreditSendDestinationOwner
    ) async -> CreditsSendResult {
        // A withdrawal to Core within Platform's range (`withdrawalCreditsRange`), checked first in this seam.
        if let range = ExternalSendExecutor.withdrawalCreditsRange(route), !range.contains(amountCredits) {
            let refusal: Error = amountCredits < range.lowerBound
                ? MinimumAmountRefusal(minimumCredits: range.lowerBound)
                : ShieldedTransferCoordinator.CoordinatorError.withdrawalAboveMaximum
            return .failed(refusal, handedOver: false)
        }
        return await spend(
            route: route, destination: destination, identityId: identityId, amountCredits: amountCredits,
            destinationOwner: destinationOwner)
    }

    @MainActor
    private func spend(
        route: SendRoute, destination: Destination, identityId: Data, amountCredits: UInt64,
        destinationOwner: CreditSendDestinationOwner
    ) async -> CreditsSendResult {
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let modelContainer = SwiftDashSDKHost.shared.modelContainer
        else { return .notStarted }
        // Signs on the running wallet's network (#1679); nil when the host moved on after the read above.
        guard let signer = SwiftDashSDKHost.shared.keychainSigner(over: modelContainer) else { return .notStarted }
        // The SDK hands the signer's unretained callback context to the FFI; keep it alive until every call returned.
        defer { withExtendedLifetime(signer) {} }
        do {
            switch route {
            case .identityToCore:
                try await IdentityCreditSpend.withdraw(
                    wallet: wallet, identityId: identityId, amountCredits: amountCredits,
                    toCoreAddress: destination.text, destinationOwner: destinationOwner, signer: signer)
            case .identityToPlatform:
                guard let recipient = PlatformAddressDestination(
                    bech32mAddress: destination.text, onMainnet: WalletEnvironment.isMainnet)
                else { return .failed(PlatformAddressSyncCoordinator.SendError.invalidDestination, handedOver: false) }
                do {
                    try await IdentityCreditSpend.transfer(
                        wallet: wallet, identityId: identityId,
                        to: PlatformAddressDestinationCredit(destination: recipient, credits: amountCredits),
                        platformAddress: destination.text, destinationOwner: destinationOwner, signer: signer)
                } catch {
                    // The network's refusal of a retired address type, in the words the Address step has for it.
                    throw ShieldedTransferCoordinator.outsideRecipientError(error)
                }
            case .identityToIdentity:
                guard let toIdentityId = ScriptAddressCodec.base58Decode(destination.text),
                      toIdentityId.count == 32 else {
                    return .failed(PlatformAddressSyncCoordinator.SendError.invalidDestination, handedOver: false)
                }
                try await IdentityCreditSpend.transfer(
                    wallet: wallet, identityId: identityId, toIdentityId: toIdentityId, amountCredits: amountCredits,
                    destinationOwner: destinationOwner, signer: signer)
            default:
                preconditionFailure("\(route) is not an Identity-source route")
            }
            return .completed
        } catch {
            return .failed(error, handedOver: false)
        }
    }
}
