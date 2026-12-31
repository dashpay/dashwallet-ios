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

/// An amount below what Platform accepts for the route, refused before anything was built.
struct MinimumAmountRefusal: LocalizedError {
    let minimumCredits: UInt64

    var errorDescription: String? { NotSentReason.belowMinimum.localizedMessage }
}

/// A Max the route's own check at send could not confirm (the amount it can pay moved, or the check could not be
/// read), raised by the executor only for a Max and only from checks that run before anything is proved or broadcast,
/// so nothing was sent: a Max not confirmed (`NotSentReason.balanceChanged`). The same error class from a typed
/// amount is that error's own outcome.
struct MaxNotConfirmedAtSend: Error {
    let underlying: Error
}

/// A Shielded Max's sweep plan, made again right before its spend, was refused (`ShieldedRefusal`): only a plan ran,
/// so nothing was dispatched, and Send failed says `reason`.
struct ShieldedSpendPlanRefused: LocalizedError {
    let reason: NotSentReason

    var errorDescription: String? { reason.localizedMessage }
}

/// A coordinator call the coordinator proved sent nothing (`ShieldedTransferCoordinator.lastFailureSentNothing`): it
/// stopped before its SDK call (for an asset lock, `beginLockCall`), so nothing was built or sent, whatever `underlying`
/// is. A failure Rust classes not sent is reported as it came instead, so its class gives the words.
struct TransferStoppedBeforeLock: Error {
    let underlying: Error
}

/// A failed send whose money may have left: the coordinator could not prove nothing was sent
/// (`ShieldedTransferCoordinator.lastFailureSentNothing` false), whatever `underlying` says. In progress.
struct PaymentMayHaveLeft: Error {
    let underlying: Error
}

/// The Core asset lock the wallet says holds a send's money (`PlatformPaymentDelivery.lockHeld`), its Platform step
/// not finished: the outpoint and route that
/// `AssetLockRecoveryService.retry` resumes.
struct HeldAssetLock: Equatable {
    /// `PersistentAssetLock.fundingTypeRaw` of the lock: 5 for Core to Shielded, 2 for Core to someone else's
    /// identity, 4 for Core to someone else's Platform address. Each resumes to the recipient the lock recorded.
    let fundingTypeRaw: Int
    let txidWire: Data
    let vout: UInt32
}

/// What happened to a send. Only `notSent` offers Retry; any error not proven to be before the broadcast is
/// `inFlight` (ADR-0040).
enum SendOutcome {
    case sent
    /// Submitted, its result unknown: it settles with sync.
    case inFlight
    /// The money left the source into an asset lock that is recorded, and the Platform step did not finish: it stays
    /// in the lock until the lock is resumed.
    case lockHeld(HeldAssetLock)
    case notSent(NotSentReason)

    init(error: Error) {
        if let error = error as? ShieldedTransferCoordinator.CoordinatorError {
            self = Self.outcome(for: error)
        } else if let error = error as? SwiftDashSDKTransactionSender.SendError {
            self = Self.outcome(for: error)
        } else if let error = error as? PlatformWalletError {
            self = Self.outcome(for: error)
        } else if let error = error as? PlatformAddressSyncCoordinator.SendError {
            self = Self.outcome(for: error)
        } else if case BIP70Error.failedAfterAcknowledgement = error {
            // The merchant acknowledged the Payment and holds the signed bytes.
            self = .inFlight
        } else if case BIP70Error.expired = error {
            // Thrown before the claim is spent: nothing was POSTed or broadcast.
            self = .notSent(.expired)
        } else if error is MaxNotConfirmedAtSend {
            self = .notSent(.balanceChanged)
        } else if let refused = error as? ShieldedSpendPlanRefused {
            self = .notSent(refused.reason)
        } else if error is MinimumAmountRefusal {
            self = .notSent(.belowMinimum)
        } else if error is PaymentMayHaveLeft {
            self = .inFlight
        } else if let stopped = error as? TransferStoppedBeforeLock {
            self = Self.outcome(beforeLock: stopped.underlying)
        } else if error is AssetLockInputLimit.TooManyInputsError {
            // `AssetLockInputLimit.requireFits` refuses before authorizing and before any lock exists; `mappingRefusal`
            // maps only an SDK refusal Rust classes not sent.
            self = .notSent(.failed)
        } else if let refusal = error as? ShieldedSpendRefusal {
            self = Self.outcome(for: refusal)
        } else if let topUp = error as? IdentityTopUpViewModel.TopUpError {
            self = Self.outcome(for: topUp)
        } else if error is PlatformPaymentIdentityFundingPolicy.PlanningError {
            // The identity top-up from Platform credits plans its inputs before any credits move.
            self = .notSent(.failed)
        } else {
            self = Self.outcome(for: error as NSError)
        }
    }

    /// The outcome as its log line names it.
    var logName: String {
        switch self {
        case .sent: return "sent"
        case .inFlight: return "inFlight"
        case .lockHeld(let lock): return "lockHeld(type=\(lock.fundingTypeRaw))"
        case .notSent(let reason): return "notSent(\(reason.category))"
        }
    }

    /// Not sent. Only reasons true before anything was built are kept: a Max not confirmed, another Max drain still
    /// pending (an earlier payment); anything else (a rejection, a signing key, an identity) would speak of steps that
    /// never ran, so it is a plain failure.
    private static func outcome(beforeLock error: Error) -> SendOutcome {
        // Rust's class outranks where the attempt was (`SpendFailureProof`): one it classes as having maybe left is in
        // progress.
        guard SpendFailureProof.sentNothing(error, afterSpendCall: false) else { return .inFlight }
        if case CoreShieldedDrainFileStore.StoreError.pendingOperation = error { return .notSent(.earlierPaymentPending) }
        if let refusal = error as? ShieldedSpendRefusal { return outcome(for: refusal) }
        guard let error = error as? ShieldedTransferCoordinator.CoordinatorError else { return .notSent(.failed) }
        switch error {
        // Thrown only for a Max (a drain's quote moved or could not be read again, a sweep re-priced): a Max not
        // confirmed.
        case .drainBalanceChanged, .drainPreviewUnreadable, .shieldedSweepChanged:
            return .notSent(.balanceChanged)
        case .shieldedSweepWaiting:
            return .notSent(.earlierPaymentPending)
        case .withdrawalBelowMinimum:
            return .notSent(.belowMinimum)
        // Also thrown for a typed amount, so never a Max not confirmed here.
        case .noWallet, .noNetwork, .noModelContainer, .noManager, .noShieldedAddress, .noReceiveAddress,
             .noPlatformAddress, .authCancelled, .authFailed, .shieldedBalanceUnavailable, .shieldedPoolFeeUnavailable,
             .addressFundingFeeUnavailable, .platformShieldCapacityChanged, .platformShieldPreflightFailed,
             .shieldedAmountExceedsBundle, .withdrawalAboveMaximum, .coinJoinDrainRequiresSync, .assetLockInFlight,
             .walletReloading, .drainRecipientUnknown, .drainRecipientUnavailable, .assetLockRowMissing,
             .resumeRecipientMismatch, .assetLockFeeRose, .unsupportedSourceAccount, .transferFailed:
            return .notSent(.failed)
        }
    }

    private static func outcome(for error: ShieldedTransferCoordinator.CoordinatorError) -> SendOutcome {
        // An SDK failure the coordinator wraps keeps Rust's class (`SpendFailureProof`): one it classes as having maybe
        // left is in progress, whatever the wrapper says.
        guard SpendFailureProof.sentNothing(error, afterSpendCall: false) else { return .inFlight }
        switch error {
        case .authCancelled, .authFailed, .noWallet, .noShieldedAddress, .shieldedBalanceUnavailable,
             .coinJoinDrainRequiresSync:
            return .notSent(.failed)
        // Thrown by the Shielded- and Platform-source `perform*` calls before `authorize()` and before the phase
        // reaches proving or broadcasting; `withdrawalAboveMaximum` also by `LiveIdentityCreditsSend` before signing.
        case .noReceiveAddress, .noPlatformAddress, .shieldedAmountExceedsBundle, .withdrawalAboveMaximum:
            return .notSent(.failed)
        // A Shielded withdrawal below Platform's minimum, refused before authorization.
        case .withdrawalBelowMinimum:
            return .notSent(.belowMinimum)
        // Thrown only for a Max, before anything was built: the Max drain found its quote moved or could not read it
        // again before its operation was prepared, or a Shielded sweep re-priced at send no longer pays the planned
        // amount (`submittableAmount` with `sweepAll`). A Max not confirmed at send, like the Platform and Identity
        // ones.
        case .drainBalanceChanged, .drainPreviewUnreadable, .shieldedSweepChanged:
            return .notSent(.balanceChanged)
        // Thrown while the coordinator resolves its manager, network, storage or fee estimate, or when a removal
        // refuses its funding call, before any asset lock.
        case .noManager, .noNetwork, .noModelContainer, .shieldedPoolFeeUnavailable, .addressFundingFeeUnavailable,
             .walletReloading:
            return .notSent(.failed)
        // Not sent at either site. `performShield`'s capacity preflight runs before `authorize()`. The second
        // `platformShieldCapacityChanged` comes after `authorize()` and `phase = .proving`, from inside the SDK's shield
        // call: the SDK's capacity refusal (`shieldedInsufficientBalance`, read by its case), whose three producers in
        // the wallet all run during input selection and the input fetch, before the proof is built or anything is
        // broadcast, and which Rust classes not sent. A typed amount throws them too, so only the executor, which
        // knows a Max, reads them as a Max not confirmed (`MaxNotConfirmedAtSend`).
        case .platformShieldCapacityChanged, .platformShieldPreflightFailed:
            return .notSent(.failed)
        case .shieldedSweepWaiting:
            return .notSent(.earlierPaymentPending)
        // The asset lock's build would pay more miner fee than confirmed: refused before the lock was built. A source
        // account the SDK does not spend by amount is refused before any read or spend.
        case .assetLockFeeRose, .unsupportedSourceAccount:
            return .notSent(.failed)
        case .transferFailed(let inner):
            return SendOutcome(error: inner)
        // A lock may exist or a drain may already be paying: recovery finishes it.
        case .assetLockInFlight, .drainRecipientUnknown, .drainRecipientUnavailable, .assetLockRowMissing,
             .resumeRecipientMismatch:
            return .inFlight
        }
    }

    /// A Shielded spend the balance's holds refused before anything was sent (`ShieldedTransferCoordinator`'s gate): an
    /// earlier transfer from the balance is still being processed (decision 5), or the holds are not read yet.
    private static func outcome(for refusal: ShieldedSpendRefusal) -> SendOutcome {
        switch refusal {
        case .held(.pending), .held(.awaitingScan):
            return .notSent(.earlierPaymentPending)
        case .balanceNotRead:
            return .notSent(.failed)
        }
    }

    /// The identity top-up from credits (`IdentityCreditsTopUp`): the wallet that changed and the missing address are
    /// raised before any SDK call; the shielded route's second leg moved the money to Platform first, so it is in
    /// progress whatever follows.
    private static func outcome(for error: IdentityTopUpViewModel.TopUpError) -> SendOutcome {
        switch error {
        case .walletChanged, .noPlatformReceiveAddress:
            return .notSent(.failed)
        case .movedToPlatform, .secondLegCancelled:
            return .inFlight
        }
    }

    private static func outcome(for error: SwiftDashSDKTransactionSender.SendError) -> SendOutcome {
        switch error {
        case .transactionRejected:
            return .notSent(.rejected)
        // Refused before anything was signed or broadcast.
        case .walletNotReady, .invalidInput, .invalidSwapMemo, .coinJoinMoveQuoteStale, .signerChanged,
             .outputBelowMinimum:
            return .notSent(.failed)
        case .transactionStatusUnknown:
            return .inFlight
        }
    }

    /// The cases the Platform routes throw while they resolve the destination and its own addresses, before the asset
    /// lock is built or anything is signed or submitted, read by each case's own answer
    /// (`PlatformAddressSyncCoordinator.SendError.isRaisedBeforeItsSDKCall`).
    private static func outcome(for error: PlatformAddressSyncCoordinator.SendError) -> SendOutcome {
        error.isRaisedBeforeItsSDKCall ? .notSent(.failed) : .inFlight
    }

    /// The wallet's class of the failed payment decides first (`PlatformWalletError.delivery`, owned by Rust): one
    /// error case can come back in different classes (a resumed tracked lock, or the dispatch wrapper re-classing the
    /// source error), so a case alone never proves nothing left. Maybe sent or a held lock is in progress whatever the
    /// case (a Retry could fund a second lock). Not sent never left and can never execute, and Retry starts a new
    /// attempt from Send (AC-19), so it is not sent, with the words of its case, unless another payment may block it
    /// (`PlatformWalletError.mayBeBlockedByAnotherPayment`): that payment may be this same one and may still pay the recipient, so it is
    /// in progress (ADR-0040: doubt is `inFlight`). An unclassified error (`nil`) proves nothing (`SpendFailureProof`):
    /// in progress, whatever its case.
    private static func outcome(for error: PlatformWalletError) -> SendOutcome {
        // The one proof every screen reads (`SpendFailureProof`): only Rust's not-sent class, and not a refusal another
        // payment may cause. Anything else is in progress.
        guard SpendFailureProof.sentNothing(error, afterSpendCall: true) else { return .inFlight }
        // Classed not sent, a withdrawal outside Platform's bounds for its Core fee says so.
        if case .shieldedWithdrawalAmountOutOfRange = error { return .notSent(.amountOutOfRange) }
        if case .notSent(let reason) = outcomeByCase(for: error) { return .notSent(reason) }
        return .notSent(.failed)
    }


    /// The app's reading of an error case: the words of one the wallet classes not sent.
    private static func outcomeByCase(for error: PlatformWalletError) -> SendOutcome {
        switch error {
        case .transactionBroadcastRejected:
            return .notSent(.rejected)
        case .signingKeyUnavailable:
            return .notSent(.signingKeyUnavailable)
        case .staleReservationToken, .coreInsufficientFunds, .shieldedNoRecordedAnchor:
            return .notSent(.failed)
        // Refusals of an asset lock's coin selection, for a fresh build: nothing was built or broadcast. (A resumed
        // tracked lock comes back classed maybe sent, which decides before this table.)
        case .assetLockInsufficientFunds, .noSelectableInputs, .assetLockTooManyInputs, .assetLockFeeAboveCeiling:
            return .notSent(.failed)
        // The external identity top-up throws it, before anything is signed, for an identity Platform does not know.
        case .identityNotFound:
            return .notSent(.identityNotFound)
        // The address top-ups read the identity from Platform before they sign (dashpay/platform#5860): a failed
        // read (80) sent nothing.
        case .identityLookupFailed:
            return .notSent(.failed)
        // The Platform withdrawal's address network check runs before signing; the Platform-to-shielded capacity
        // checks run during input selection and the input fetch, before the proof is built.
        case .invalidNetwork, .shieldedInsufficientBalance:
            return .notSent(.failed)
        // The SDK documents it as definitively not executed, with any note reservations released and retry safe.
        case .shieldedBroadcastFailed:
            return .notSent(.failed)
        // In progress when unclassified: the wallet classes a nonce mismatch maybe sent.
        case .addressNonceMismatch:
            return .inFlight
        // In progress when unclassified: not proven to be before the payment left.
        case .nullPointer, .invalidHandle, .invalidParameter, .invalidIdentifier, .walletOperation,
             .identityBalanceUnavailable, .contactNotFound, .utf8Conversion, .serialization, .deserialization,
             .memoryAllocation, .arithmeticOverflow, .assetLockNotTracked, .assetLockAlreadyConsumed,
             .assetLockFundingMismatch, .assetLockRecipientMismatch, .assetLockNotChainLocked,
             .invitationKeysAlreadyRegistered, .invitationClaimedByThisWallet, .invitationNotReady,
             .privateContactRequestNeedsPrivateReply, .shieldedBuildRequired, .protocolVersionNotActive,
             .privateContactRequestPending, .privateContactPaymentsNotRestored, .privateContactRecoveryUnsupported,
             .privateContactStoreNotRead, .sdkPinnedBelowProtocolVersion, .publicContactRequestUnconfirmed,
             .shieldedPlanChanged, .shieldedSpendTooManyNotes, .shieldedWithdrawalAmountOutOfRange,
             .networkProtocolVersionUnsupported, .balanceHistoryInconsistentHeights,
             .shieldedTipPending, .shieldedTipRecipientMismatch, .shieldedBalanceBusy, .walletAlreadyExists, .shieldedBroadcastUnconfirmed, .shieldedIdentityCreateInputsConsumed,
             .shieldedTipNameNotFound, .shieldedTipNoShieldedAddress, .shieldedTipRecipientChanged,
             .shieldedSpendUnconfirmed, .shieldedMerkleWitnessUnavailable, .withdrawalAmountOutOfRange,
             .transactionBroadcastUnconfirmed, .masternodeWithdrawalUnconfirmed, .masternodeListUnavailable,
             .shutdownIncomplete, .spvProcessRestartRequired, .reservationTokenConsumed, .reservationWalletMismatch,
             .notForSale, .priceChanged, .insufficientIdentityCredits, .contestedNameNotTradable,
             .assetLockInputConflict, .assetLockInputContested, .persisterLoadTransient, .persisterLoadFatal,
             .persisterStoreTransient, .persisterStoreFatal, .persisterStoreConstraint, .persisterRestore,
             .shieldedIdentityDebitPending, .shieldedRecoveryCorrupted, .shieldedRecoveryKeysRequired, .notFound,
             .consensusRejection, .unknown, .pendingOperationInProgress, .earlierOperationExecuted, .keyExchangePending,
             .identityFundingBelowMinimum, .pendingOperationStore, .pendingOperationNotAbandoned,
             .newIdentityClassicalDashPayKeys, .identityUpdateKeysAlreadyHeld, .p2pqkhAddressStorageUnsupported,
             .pendingBatchStoreUnavailable, .pendingBatchNotFound, .pendingBatchLookup, .pendingBatchResolution,
             .assetLockRegistrationSlotMismatch, .identityKeysNotDerivedAtSlot, .addressFeeAboveLimit,
             .newIdentityKeysRefused, .documentTypeClosedToNewDocuments, .identityKeysUpdateRefused,
             .keyExchangeNoShieldedFunds, .keyExchangeShieldedBalanceNotKnown, .keyExchangeSigningKeyMissing,
             .keyExchangeRecipientUnavailable, .keyExchangeAlreadyEstablished, .keyExchangeReadNotSettled,
             .keyExchangeSigningTurnedOff, .assetLockRecipientUnknown, .assetLockConsumptionUnknown,
             .assetLockAbandonedBeforeSend, .invitationVoucherTooSmall, .shieldedTipNameNotFound,
             .shieldedTipNoShieldedAddress, .shieldedTipRecipientChanged:
            return .inFlight
        }
    }

    private static func outcome(for error: NSError) -> SendOutcome {
        guard error.domain == WalletSendService.errorDomain else { return .inFlight }
        switch WalletSendService.ErrorCode(rawValue: error.code) {
        case .offline:
            return .notSent(.offline)
        case .broadcastRejected:
            return .notSent(.rejected)
        case .authenticationCancelled, .authenticationFailed:
            return .notSent(.failed)
        // Thrown before any transaction is built: the restored wallet's initial sync, an empty CoinJoin balance, a
        // swap memo the builder refuses.
        case .initialRestoreSync, .coinJoinSweepUnavailable, .invalidSwapMemo:
            return .notSent(.failed)
        // Refused by the one send slot before the send ran (`SendInFlight.isRefusal`): another send holds it, or the
        // wallet is stopping. Nothing was sent; another send still running reads as an earlier payment.
        case .sendInFlight:
            return .notSent(.earlierPaymentPending)
        case .walletStopping:
            return .notSent(.failed)
        // The transaction may have left: broadcast before, or its outcome unknown. A DashPay payment's refusal is also
        // read from its broadcast's error (`contactPaymentError(from:)`), so it proves nothing.
        case .alreadyBroadcast, .broadcastUnknown, .coinJoinSweepPartial, .dashPayPaymentUnavailable, nil:
            return .inFlight
        }
    }
}

/// A send's outcome and what decided it, written as the send's one log line.
struct SendDecision {
    /// What makes an error's outcome known whatever the error says.
    enum Fact {
        /// The coordinator recorded the asset lock it built: the money left the source.
        case assetLockRecorded
        /// The seam handed the spend over: the money left the source.
        case handedOver
        /// The asset lock holding the money is known.
        case lockHeld(HeldAssetLock)

        var logName: String {
            switch self {
            case .assetLockRecorded: return "assetLockRecorded"
            case .handedOver: return "handedOver"
            case .lockHeld: return "lockHeld"
            }
        }
    }

    let outcome: SendOutcome
    /// What decided `outcome`: the deciding error's `errorName`, with ` after=<Fact>` when a fact overrode it, or the
    /// name of the step that decided it without an error. Nil for a send that went through.
    let cause: String?

    init(_ outcome: SendOutcome, cause: String? = nil) {
        self.outcome = outcome
        self.cause = cause
    }

    /// The one place an error becomes a send's outcome: `SendOutcome(error:)`, or what `fact` makes it.
    static func decided(by error: Error, after fact: Fact? = nil) -> SendDecision {
        let outcome: SendOutcome
        switch fact {
        case nil:
            outcome = SendOutcome(error: error)
        case .assetLockRecorded?, .handedOver?:
            outcome = .inFlight
        case .lockHeld(let lock)?:
            outcome = .lockHeld(lock)
        }
        let cause = errorName(error) + (fact.map { " after=\($0.logName)" } ?? "")
        return SendDecision(outcome, cause: cause)
    }

    /// `External send outcome: <outcome> route=<route> max=<isMax>[ cause=<cause>]`. It names no address, amount,
    /// key or error text.
    func logLine(route: SendRoute, isMax: Bool) -> String {
        var line = "External send outcome: \(outcome.logName) route=\(route) max=\(isMax)"
        if let cause { line += " cause=\(cause)" }
        return line
    }

    /// The error's type and case, as `PlatformWalletError.walletOperation`, never its payload (Platform's raw text). A
    /// case's associated error is named the same way in parentheses; an `NSError` is its domain and code.
    static func errorName(_ error: Error) -> String {
        if type(of: error) is NSError.Type {
            let error = error as NSError
            return "NSError(\(error.domain):\(error.code))"
        }
        // The module and any `(unknown context …)` of a private type are dropped.
        let typeName = String(reflecting: type(of: error)).split(separator: ".").dropFirst()
            .filter { !$0.hasPrefix("(") }.joined(separator: ".")
        let mirror = Mirror(reflecting: error)
        guard mirror.displayStyle == .enum else { return typeName }
        if let payload = mirror.children.first, let caseName = payload.label {
            if let inner = payload.value as? Error { return "\(typeName).\(caseName)(\(errorName(inner)))" }
            return "\(typeName).\(caseName)"
        }
        // A case without a payload describes itself by its name, unless the type describes itself otherwise.
        let caseName = String(describing: error)
        guard !caseName.isEmpty, caseName.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }) else {
            return typeName
        }
        return "\(typeName).\(caseName)"
    }
}

enum NotSentReason {
    case offline
    case rejected
    case earlierPaymentPending
    case signingKeyUnavailable
    case identityNotFound
    case belowMinimum
    /// A Shielded withdrawal's amount is outside what Platform accepts for its Core fee.
    case amountOutOfRange
    /// The wallet's Shielded recovery cannot run, so a Shielded spend's plan is refused until it does (read only where
    /// a plan is made, `ShieldedRefusal`; a spend's own failure keeps the delivery class's reading).
    case needsRecovery
    /// A Shielded spend's plan was refused in a way only an app update lifts (read only where a plan is made).
    case shieldedNeedsUpdate
    case expired
    /// A Max could not be confirmed at send: the balance it pays changed after Confirm showed it (for a Shielded Max,
    /// the notes its SDK plan selected) or could not be read again, its fee rose or could not be read, or the checks
    /// did not answer in time. Nothing was sent; Send failed says so, and with the screen up the flow plans the Max
    /// again behind it.
    case balanceChanged
    /// A Core to Identity send whose identity's owner could no longer be confirmed at Confirm's Send (the identity
    /// context not ready, the Current identity moved or still loading). Nothing was sent; the holder is back on Send
    /// with its line and Try again.
    case identityUnverified
    case failed
    // A contact payment's refusals (ADR-0007 of pay-contact-shielded).
    /// The contact's shielded address changed after the review (AC-13).
    case contactAddressChanged
    /// Another contact payment of the wallet is being sent (AC-15).
    case anotherPaymentSending
    /// The contact's username now belongs to another identity (AC-13).
    case contactUsernameMoved
    /// The contact's username no longer exists.
    case contactNameGone
    /// Another tip of this wallet is still being sent, whoever it pays, and it may be this same payment: nothing was
    /// sent now, and no Retry (AC-15; `shieldedTipPending`).
    case earlierPaymentMayArrive
    /// The contact's address is the paying account's own, or the wallet refused an input (OD-39).
    case contactCannotBePaid
    /// A shielded payment to a recipient is not active on the connected network (OD-18).
    case notActiveOnNetwork
    /// The contact removed its shielded address after Continue.
    case contactNoAddress
    /// The wallet, network or active identity changed since the review (AC-19).
    case contactScopeChanged

    /// Whether Retry is offered: only where a repeat can end differently (AC-17).
    var offersRetry: Bool {
        switch self {
        case .offline, .rejected, .earlierPaymentPending, .signingKeyUnavailable, .identityNotFound, .belowMinimum,
             .amountOutOfRange, .needsRecovery, .shieldedNeedsUpdate, .expired, .balanceChanged, .failed,
             .contactAddressChanged, .anotherPaymentSending, .contactNoAddress, .identityUnverified:
            return true
        case .contactUsernameMoved, .contactNameGone, .earlierPaymentMayArrive,
             .contactCannotBePaid, .notActiveOnNetwork, .contactScopeChanged:
            return false
        }
    }

    var category: String {
        switch self {
        case .offline: return "offline"
        case .rejected: return "rejected"
        case .earlierPaymentPending: return "earlierPaymentPending"
        case .signingKeyUnavailable: return "signingKeyUnavailable"
        case .identityNotFound: return "identityNotFound"
        case .belowMinimum: return "belowMinimum"
        case .amountOutOfRange: return "amountOutOfRange"
        case .needsRecovery: return "needsRecovery"
        case .shieldedNeedsUpdate: return "shieldedNeedsUpdate"
        case .expired: return "expired"
        case .balanceChanged: return "balanceChanged"
        case .identityUnverified: return "identityUnverified"
        case .failed: return "failed"
        case .contactAddressChanged: return "contactAddressChanged"
        case .anotherPaymentSending: return "anotherPaymentSending"
        case .contactUsernameMoved: return "contactUsernameMoved"
        case .contactNameGone: return "contactNameGone"
        case .earlierPaymentMayArrive: return "earlierPaymentMayArrive"
        case .contactCannotBePaid: return "contactCannotBePaid"
        case .notActiveOnNetwork: return "notActiveOnNetwork"
        case .contactNoAddress: return "contactNoAddress"
        case .contactScopeChanged: return "contactScopeChanged"
        }
    }

    var localizedMessage: String { localizedMessage(to: nil) }

    // One switch over every reason.
    /// `localizedMessage`, naming the recipient where the reason's text does.
    func localizedMessage(to name: String?) -> String { // swiftlint:disable:this cyclomatic_complexity
        // swiftlint:disable:next line_length
        let name = name ?? String(localized: "This person", comment: "Send: stands in for the recipient's name where it is not known, at the start of a sentence.")
        switch self {
        case .offline:
            return String(
                localized: "You are offline. Check your connection and try again.",
                comment: "Send › Send failed sheet: message when the device is offline.")
        case .rejected:
            return String(
                localized: "The network rejected the payment. Your funds were not sent.",
                comment: "Send › Send failed sheet: message when the network rejected the payment.")
        case .earlierPaymentPending:
            return String(
                localized: "An earlier payment is still being processed. Try again in a moment.",
                comment: "Send › Send failed sheet: message when an earlier payment blocks this one.")
        case .signingKeyUnavailable:
            return String(
                localized: "The signing key is unavailable. Your funds were not sent.",
                comment: "Send › Send failed sheet: message when the key that signs the payment cannot be used.")
        case .identityNotFound:
            return String(
                localized: "This identity could not be found. Your funds were not sent.",
                comment: "Send › Send failed sheet: message when the recipient identity no longer exists.")
        case .belowMinimum:
            return String(
                localized: "The amount is below the minimum for this payment. Your funds were not sent.",
                comment: "Send › Send failed sheet: message when the amount is below the smallest allowed.")
        case .amountOutOfRange:
            return String(
                localized: "The amount is outside the limits for a withdrawal to Core. Your funds were not sent.",
                comment: "Send › Send failed sheet: message when the amount is outside the limits of a withdrawal from Platform to Core.")
        case .needsRecovery:
            return String(
                localized: "Shielded can't send until its recovery finishes. Sync again, or restore the wallet if it stays.",
                comment: "Send › Send failed sheet: message when the Shielded balance must finish recovering before it can send.")
        case .shieldedNeedsUpdate:
            return String(
                localized: "This payment can't be sent from Shielded right now. Update the app and try again.",
                comment: "Send › Send failed sheet: message when this kind of payment from Shielded needs a newer app version.")
        case .expired:
            return String(
                localized: "The payment request has expired. Your funds were not sent.",
                comment: "Send › Send failed sheet: message when the payment request is past its expiry time.")
        case .balanceChanged:
            return String(
                localized: "The maximum amount could not be confirmed. Check the amount and try again. Your funds were not sent.",
                comment: "Send › Send failed sheet: message when the Max amount could not be confirmed at send. Max = the largest possible amount.")
        case .identityUnverified:
            return String(localized: "Can't check this identity right now. Try again.", comment: "Send › Enter amount or Confirm: message when the app cannot yet tell whose the recipient identity is, so nothing was sent; Try again checks it again.")
        case .failed:
            return String(
                localized: "The payment failed. Your funds were not sent.",
                comment: "Send › Send failed sheet: general message when the payment failed for another reason.")
        case .contactAddressChanged:
            return String(localized: "\(name)'s shielded address has changed.", comment: "Send › Send failed sheet, private payment to a username: message, nothing was sent because the recipient's shielded address changed since Confirm. %@ = the recipient's name.")
        case .anotherPaymentSending:
            return String(localized: "Another payment is still being sent.", comment: "Send › Send failed sheet, private payment to a contact: message, nothing was sent because another private payment of the wallet is still being sent.")
        case .contactUsernameMoved:
            return String(
                localized: "This username now belongs to someone else. Trying again won't help.",
                comment: "Send › Send failed sheet, private payment to a contact: message, nothing was sent because the contact's username was moved to another DashPay user.")
        case .contactNameGone:
            return String(
                localized: "This username no longer exists. Trying again won't help.",
                comment: "Send › Send failed sheet, private payment to a contact: message, nothing was sent because the contact's username no longer exists.")
        case .earlierPaymentMayArrive:
            return String(
                localized:
                    "An earlier payment from this wallet is still being sent. Check History before paying again.",
                comment: "Send › Send failed sheet: message, nothing was sent now; an earlier payment from this wallet is still being sent and may take money.")
        case .contactCannotBePaid:
            return String(
                localized: "\(name) can't be paid privately now. Trying again won't help.",
                // swiftlint:disable:next line_length
                comment: "Send › Send failed sheet, private payment to a contact: message, nothing was sent because the contact cannot receive a private payment now. %@ = the recipient's name.")
        case .notActiveOnNetwork:
            return String(
                localized: "Private payments aren't available on this network. Trying again won't help.",
                comment: "Send › Send failed sheet, private payment to a contact: message, nothing was sent because the connected network does not support private payments to contacts yet.")
        case .contactNoAddress:
            return String(localized: "\(name) has not published a shielded address", comment: "Send › Enter amount of a private payment to a username: error, the recipient has no shielded (private) address on their DashPay profile, so they cannot be paid privately. %@ = the recipient's name.")
        case .contactScopeChanged:
            return String(
                localized: "The wallet, network or identity changed. Start the payment again.",
                comment: "Send › Send failed sheet, private payment to a contact: message, nothing was sent because the wallet, network or identity changed after the payment was reviewed.")
        }
    }
}
