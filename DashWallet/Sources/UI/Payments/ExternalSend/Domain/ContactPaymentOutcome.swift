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

/// What a contact payment's tip ended in, for the payer (ADR-0007 of pay-contact-shielded). #1358's `SendOutcome`
/// mapping, with its `default:` arms, is not used for contact routes.
enum ContactPaymentOutcome: Equatable {
    case sent
    /// The SDK left it unknown whether the money moved: shown as in progress, never sent again (AC-16).
    case inFlight
    /// The plan no longer holds: nothing was sent or held, and the payer reviews again on Send (AC-14).
    case backToSend
    case notSent(NotSentReason)

    /// What the payer is shown for a tip that threw `error` after its SDK call. Whether it sent nothing is the one
    /// sent-nothing proof (`SpendFailureProof`, Rust's class), never the case: an error the wallet does not class as
    /// not sent is in progress whatever `map` names, and an error it classes not sent is never in progress (AC-16,
    /// AC-17). A pending tip is the exception: its case is one another payment causes, which the proof never reads as
    /// sent nothing, and it is never offered Retry, since the earlier payment may be this same one (AC-15).
    static func outcome(ofTipError error: PlatformWalletError) -> ContactPaymentOutcome {
        let table = map(error)
        if case .shieldedTipPending = error { return table }
        guard SpendFailureProof.sentNothing(error, afterSpendCall: true) else { return .inFlight }
        return table == .inFlight ? .notSent(.failed) : table
    }

    // swiftlint:disable cyclomatic_complexity
    /// The outcome of a tip that threw `error`, by its case. Every case is named, so an SDK case added later does not compile
    /// until someone decides its row. The tip's contract: only its unconfirmed errors (spend, shielded broadcast,
    /// transaction broadcast) mean the tip may have left the wallet; every other error means it sent nothing
    /// (`sendShieldedTip`). One switch on purpose: the table is read and tested as one (ADR-0007).
    static func map(_ error: PlatformWalletError) -> ContactPaymentOutcome {
        switch error {
        // The contact's recipient (AC-13, AC-17, ADR-0004).
        case .shieldedTipRecipientChanged: return .notSent(.contactAddressChanged)
        case .shieldedTipRecipientMismatch: return .notSent(.contactUsernameMoved)
        case .shieldedTipNameNotFound: return .notSent(.contactNameGone)
        case .shieldedTipNoShieldedAddress: return .notSent(.contactNoAddress)
        // An earlier payment to the recipient is not settled; it may be this same one, so no Retry (AC-15). Whether
        // it executed or failed, no later read tells (`shieldedTipPending`'s contract).
        case .shieldedTipPending: return .notSent(.earlierPaymentMayArrive)
        case .shieldedPlanChanged: return .backToSend
        // The paying account's own address, or an input the wallet refuses (OD-39).
        case .invalidParameter: return .notSent(.contactCannotBePaid)
        // A shielded payment to a recipient is not active on the connected network (OD-18).
        case .networkProtocolVersionUnsupported, .protocolVersionNotActive, .sdkPinnedBelowProtocolVersion:
            return .notSent(.notActiveOnNetwork)
        // The paying identity is no longer the wallet's: the payment starts again from the contact.
        case .identityNotFound: return .notSent(.contactScopeChanged)
        case .signingKeyUnavailable: return .notSent(.signingKeyUnavailable)
        // The network refused it.
        case .shieldedBroadcastFailed, .transactionBroadcastRejected, .consensusRejection: return .notSent(.rejected)
        // May have left the wallet (the tip's unconfirmed errors), or unclassed (AC-16, ADR-0007).
        case .shieldedSpendUnconfirmed, .shieldedBroadcastUnconfirmed, .transactionBroadcastUnconfirmed, .unknown:
            return .inFlight
        // An earlier operation of the wallet, unsettled or found executed, or an earlier key exchange payment: the
        // same payment may still pay, or has paid (as `SendOutcome` reads them).
        case .pendingOperationInProgress, .earlierOperationExecuted, .keyExchangePending:
            return .inFlight
        // Refusals the spec does not name, made before anything was sent: not sent, with Retry (AC-17). Unconfirmed
        // or pending errors of other operations are among them: the tip's contract says it sent nothing.
        case .masternodeWithdrawalUnconfirmed, .publicContactRequestUnconfirmed, .shieldedIdentityDebitPending,
             .addressNonceMismatch, .notForSale, .priceChanged, .insufficientIdentityCredits, .nullPointer,
             .invalidHandle, .invalidIdentifier, .invalidNetwork, .walletOperation,
             .identityBalanceUnavailable, .contactNotFound, .utf8Conversion, .serialization, .deserialization,
             .memoryAllocation, .arithmeticOverflow, .noSelectableInputs, .coreInsufficientFunds,
             .assetLockNotTracked, .assetLockAlreadyConsumed, .assetLockFundingMismatch, .assetLockInsufficientFunds,
             .assetLockTooManyInputs, .assetLockRecipientMismatch, .assetLockNotChainLocked,
             .assetLockInputConflict, .assetLockInputContested, .invitationKeysAlreadyRegistered,
             .invitationClaimedByThisWallet, .invitationNotReady, .privateContactRequestNeedsPrivateReply,
             .shieldedBuildRequired, .privateContactRequestPending, .privateContactPaymentsNotRestored,
             .privateContactRecoveryUnsupported, .privateContactStoreNotRead, .shieldedWithdrawalAmountOutOfRange,
             .identityLookupFailed, .balanceHistoryInconsistentHeights,
             .shieldedBalanceBusy, .walletAlreadyExists, .shieldedNoRecordedAnchor,
             .shieldedMerkleWitnessUnavailable, .shieldedSpendTooManyNotes, .shieldedInsufficientBalance,
             .withdrawalAmountOutOfRange, .masternodeListUnavailable, .shutdownIncomplete,
             .spvProcessRestartRequired, .staleReservationToken, .reservationTokenConsumed,
             .reservationWalletMismatch, .contestedNameNotTradable, .persisterLoadTransient, .persisterLoadFatal,
             .persisterStoreTransient, .persisterStoreFatal, .persisterStoreConstraint, .persisterRestore,
             .shieldedRecoveryCorrupted, .shieldedRecoveryKeysRequired, .notFound,
             .shieldedIdentityCreateInputsConsumed, .assetLockFeeAboveCeiling,
             .addressFeeAboveLimit, .assetLockAbandonedBeforeSend, .assetLockConsumptionUnknown,
             .assetLockRecipientUnknown, .assetLockRegistrationSlotMismatch, .documentTypeClosedToNewDocuments,
             .identityFundingBelowMinimum, .identityKeysNotDerivedAtSlot, .identityKeysUpdateRefused,
             .identityUpdateKeysAlreadyHeld, .invitationVoucherTooSmall, .keyExchangeAlreadyEstablished,
             .keyExchangeNoShieldedFunds, .keyExchangeReadNotSettled, .keyExchangeRecipientUnavailable,
             .keyExchangeShieldedBalanceNotKnown, .keyExchangeSigningKeyMissing, .keyExchangeSigningTurnedOff,
             .newIdentityClassicalDashPayKeys, .newIdentityKeysRefused, .p2pqkhAddressStorageUnsupported,
             .pendingBatchLookup, .pendingBatchNotFound, .pendingBatchResolution, .pendingBatchStoreUnavailable,
             .pendingOperationNotAbandoned, .pendingOperationStore:
            return .notSent(.failed)
        }
    }
    // swiftlint:enable cyclomatic_complexity
}
