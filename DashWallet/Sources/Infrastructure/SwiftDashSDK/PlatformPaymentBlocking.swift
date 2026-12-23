//
//  PlatformPaymentBlocking.swift
//  DashWallet
//

import SwiftDashSDK

/// Whether a refusal the wallet classes not sent may have been caused by another payment, read by its code. The
/// sent-nothing proof (`SpendFailureProof`) and the outcome readers (`SendOutcome`, `ShieldedRefusal`) share it: such
/// a refusal never proves this payment sent nothing.
extension PlatformWalletError {
    /// Whether a payment the wallet classes not sent may have been refused because another payment blocks it: an
    /// earlier payment for the same inputs, contact or identity is still settling, or the shielded recovery that would
    /// settle it cannot run yet (Rust's `is_retryable`, which never allows running these again). Some have codes of
    /// their own. Others, `InputMidBroadcast` (an input still held by an earlier broadcast) and the token pool's
    /// pending spend among them, reach Swift under the codes the FFI folds unnamed failures into (`walletOperation`,
    /// `unknown`; dashpay/platform#4309), next to refusals proven not sent that the case cannot tell apart: a fold code
    /// is read as blocked unless the wallet allows running it again. dashpay/platform#6010 tracks the signal from the
    /// wallet that would replace this inference. No other code carries a refusal another payment causes (some are
    /// shared by several refusals of their own).
    var mayBeBlockedByAnotherPayment: Bool {
        isNamedBlockedByAnotherPayment || isNotRetryableFold
    }

    /// The codes of their own that carry only refusals another payment causes (`mayBeBlockedByAnotherPayment`).
    var isNamedBlockedByAnotherPayment: Bool {
        blockReading == .named
    }

    /// A code the FFI folds unnamed failures into (`walletOperation`, `unknown`) that the wallet does not allow
    /// running again: blocked by another payment, or a refusal of its own the code cannot tell apart.
    var isNotRetryableFold: Bool {
        blockReading == .fold && !isRetryable
    }

    enum BlockReading { case named, fold, other }

    private var blockReading: BlockReading {
        switch self {
        case .shieldedTipPending, .shieldedIdentityDebitPending, .privateContactRequestPending,
             .publicContactRequestUnconfirmed, .shieldedRecoveryCorrupted, .shieldedRecoveryKeysRequired:
            return .named
        case .walletOperation, .unknown:
            return .fold
        case .nullPointer, .invalidHandle, .invalidParameter, .invalidIdentifier, .invalidNetwork, .identityNotFound,
             .identityBalanceUnavailable, .contactNotFound, .utf8Conversion, .serialization, .deserialization,
             .memoryAllocation, .arithmeticOverflow, .noSelectableInputs, .coreInsufficientFunds, .assetLockNotTracked,
             .assetLockAlreadyConsumed, .assetLockFundingMismatch, .assetLockInsufficientFunds, .assetLockTooManyInputs,
             .assetLockRecipientMismatch, .assetLockNotChainLocked, .invitationKeysAlreadyRegistered,
             .invitationClaimedByThisWallet, .invitationNotReady, .privateContactRequestNeedsPrivateReply,
             .shieldedBuildRequired, .protocolVersionNotActive, .privateContactPaymentsNotRestored,
             .privateContactRecoveryUnsupported, .privateContactStoreNotRead, .sdkPinnedBelowProtocolVersion,
             .shieldedPlanChanged, .shieldedSpendTooManyNotes,
             .shieldedWithdrawalAmountOutOfRange, .networkProtocolVersionUnsupported, .identityLookupFailed,
             .balanceHistoryInconsistentHeights, .shieldedOperationInProgress, .shieldedTipRecipientMismatch,
             .shieldedTipNameNotFound, .shieldedTipNoShieldedAddress, .shieldedTipRecipientChanged,
             .shieldedBalanceBusy, .walletAlreadyExists, .shieldedBroadcastFailed, .shieldedBroadcastUnconfirmed,
             .shieldedIdentityCreateInputsConsumed, .shieldedSpendUnconfirmed, .shieldedNoRecordedAnchor,
             .shieldedMerkleWitnessUnavailable, .withdrawalAmountOutOfRange, .shieldedInsufficientBalance,
             .transactionBroadcastUnconfirmed, .masternodeWithdrawalUnconfirmed, .masternodeListUnavailable,
             .transactionBroadcastRejected, .addressNonceMismatch, .shutdownIncomplete, .spvProcessRestartRequired,
             .signingKeyUnavailable, .staleReservationToken, .reservationTokenConsumed, .reservationWalletMismatch,
             .notForSale, .priceChanged, .insufficientIdentityCredits, .contestedNameNotTradable,
             .assetLockInputConflict, .assetLockInputContested, .persisterLoadTransient, .persisterLoadFatal,
             .persisterStoreTransient, .persisterStoreFatal, .persisterStoreConstraint, .persisterRestore, .notFound,
             .consensusRejection, .assetLockFeeAboveCeiling:
            return .other
        }
    }
}
