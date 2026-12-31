//
//  PlatformRefusal.swift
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

/// The rs-dpp consensus codes the app branches on
/// (`packages/rs-dpp/src/errors/consensus/codes.rs` in dashpay/platform).
/// Each constant is named after the rs-dpp error it numbers.
enum PlatformConsensusCode {
    /// `IdentityAssetLockTransactionOutPointAlreadyConsumedError`
    static let assetLockOutPointAlreadyConsumed: UInt32 = 10504
    /// `DocumentCreationNotAllowedError`
    static let documentCreationNotAllowed: UInt32 = 10416
    /// `ClassicalIdentityPublicKeyNotAllowedError`
    static let classicalIdentityPublicKeyNotAllowed: UInt32 = 10541
    /// `TemporaryIdentityPublicKeyBudgetError`
    static let temporaryIdentityPublicKeyBudget: UInt32 = 10542
    /// `DeprecatedPlatformAddressTypeError`
    static let deprecatedPlatformAddressType: UInt32 = 10830
    /// `IdentityNotFoundError`
    static let identityNotFound: UInt32 = 20000
    /// `InvalidStateTransitionSignatureError`
    static let invalidStateTransitionSignature: UInt32 = 20002
    /// `DocumentNotFoundError`
    static let documentNotFound: UInt32 = 40101
    /// `DuplicateUniqueIndexError`
    static let duplicateUniqueIndex: UInt32 = 40105
    /// `IdentityInsufficientBalanceError`
    static let identityInsufficientBalance: UInt32 = 40210
    /// `TemporaryIdentityPublicKeyLimitExceededError`
    static let temporaryIdentityPublicKeyLimitExceeded: UInt32 = 40223
    /// `MasternodeNotFoundError`
    static let masternodeNotFound: UInt32 = 40300
    /// `VotePollNotFoundError`
    static let votePollNotFound: UInt32 = 40301
    /// `VotePollNotAvailableForVotingError`
    static let votePollNotAvailableForVoting: UInt32 = 40302
    /// `MasternodeVotedTooManyTimesError`
    static let masternodeVotedTooManyTimes: UInt32 = 40303
    /// `MasternodeVoteAlreadyPresentError`
    static let masternodeVoteAlreadyPresent: UInt32 = 40304
    /// `MasternodeIncorrectVotingAddressError`
    static let masternodeIncorrectVotingAddress: UInt32 = 40305
    /// `MasternodeIncorrectVoterIdentityIdError`
    static let masternodeIncorrectVoterIdentityId: UInt32 = 40306
    /// `AddressNotEnoughFundsError`
    static let addressNotEnoughFunds: UInt32 = 40601
    /// `AddressesNotEnoughFundsError`
    static let addressesNotEnoughFunds: UInt32 = 40602
    /// `InvalidAnchorError`
    static let invalidAnchor: UInt32 = 40900
    /// `NullifierAlreadySpentError`
    static let nullifierAlreadySpent: UInt32 = 40901
    /// `InvalidShieldedProofError`
    static let invalidShieldedProof: UInt32 = 40902
    /// `InsufficientPoolNotesError`
    static let insufficientPoolNotes: UInt32 = 40903
    /// `InsufficientShieldedFeeError`
    static let insufficientShieldedFee: UInt32 = 40904
    /// `StateTransitionRefusedByEmergencySwitchError`
    static let refusedByEmergencySwitch: UInt32 = 41400
}

/// What Platform refused a state transition for, read from the consensus code
/// the SDK error carries and never from its rendered text.
///
/// A code this table does not name is `.other(code:)`, and an error that
/// carries no consensus code has no `PlatformRefusal` at all: neither is
/// folded into a named case.
enum PlatformRefusal: Equatable {
    /// The asset lock's output was already spent on Platform.
    case assetLockOutPointConsumed
    /// The contract takes no new documents of this type.
    case documentTypeClosed
    /// The network takes no new classical key of this kind.
    case classicalKeyNotAllowed
    /// A temporary classical key with a budget or an expiry outside what the
    /// network allows such a key.
    case temporaryKeyLimitOutOfBounds
    /// The node knows no identity with an id the transition names.
    case identityNotFound
    /// The signature on the transition does not verify.
    case signatureInvalid
    /// The network has this kind of transition switched off for now.
    case switchedOff
    /// The transition credits a P2PKH or P2SH Platform address, which the
    /// network stopped crediting at protocol 16.
    case platformAddressTypeRetired
    /// The Shielded transition was built on a state of the pool the network
    /// does not accept.
    case shieldedAnchorNotAccepted
    /// A note the Shielded transition spends is already spent.
    case shieldedNoteAlreadySpent
    /// The proof of a Shielded transition does not verify.
    case shieldedProofInvalid
    /// The shared pool holds fewer notes than a transition out of it needs.
    case shieldedPoolTooSmall
    /// The Shielded transition pays less than the network's fee.
    case shieldedFeeTooLow
    /// The document a replace or delete names does not exist.
    case documentNotFound
    /// A document with the same unique-index values already exists.
    case duplicateUniqueIndex
    /// The identity's credit balance cannot pay for the transition.
    case identityBalanceTooLow
    /// One Platform address funding the transition holds less than the
    /// amount drawn from it.
    case addressBalanceTooLow
    /// The Platform addresses funding the transition hold too little
    /// together.
    case combinedAddressBalanceTooLow
    /// The voting masternode is not known to Platform.
    case voterNotFound
    /// The vote poll does not exist.
    case votePollNotFound
    /// The vote poll no longer takes votes.
    case votePollNotAvailable
    /// The masternode has used all its votes on this poll.
    case votedTooManyTimes
    /// The masternode already holds this exact vote.
    case voteAlreadyPresent
    /// The voting key does not match the masternode's voting address.
    case incorrectVotingAddress
    /// The voter identity id does not match the masternode.
    case incorrectVoterIdentityId
    /// A consensus code this table does not name.
    case other(code: UInt32)

    init(code: UInt32) {
        switch code {
        case PlatformConsensusCode.assetLockOutPointAlreadyConsumed: self = .assetLockOutPointConsumed
        case PlatformConsensusCode.documentCreationNotAllowed: self = .documentTypeClosed
        case PlatformConsensusCode.classicalIdentityPublicKeyNotAllowed: self = .classicalKeyNotAllowed
        case PlatformConsensusCode.temporaryIdentityPublicKeyBudget,
             PlatformConsensusCode.temporaryIdentityPublicKeyLimitExceeded: self = .temporaryKeyLimitOutOfBounds
        case PlatformConsensusCode.identityNotFound: self = .identityNotFound
        case PlatformConsensusCode.invalidStateTransitionSignature: self = .signatureInvalid
        case PlatformConsensusCode.refusedByEmergencySwitch: self = .switchedOff
        case PlatformConsensusCode.deprecatedPlatformAddressType: self = .platformAddressTypeRetired
        case PlatformConsensusCode.invalidAnchor: self = .shieldedAnchorNotAccepted
        case PlatformConsensusCode.nullifierAlreadySpent: self = .shieldedNoteAlreadySpent
        case PlatformConsensusCode.invalidShieldedProof: self = .shieldedProofInvalid
        case PlatformConsensusCode.insufficientPoolNotes: self = .shieldedPoolTooSmall
        case PlatformConsensusCode.insufficientShieldedFee: self = .shieldedFeeTooLow
        case PlatformConsensusCode.documentNotFound: self = .documentNotFound
        case PlatformConsensusCode.duplicateUniqueIndex: self = .duplicateUniqueIndex
        case PlatformConsensusCode.identityInsufficientBalance: self = .identityBalanceTooLow
        case PlatformConsensusCode.addressNotEnoughFunds: self = .addressBalanceTooLow
        case PlatformConsensusCode.addressesNotEnoughFunds: self = .combinedAddressBalanceTooLow
        case PlatformConsensusCode.masternodeNotFound: self = .voterNotFound
        case PlatformConsensusCode.votePollNotFound: self = .votePollNotFound
        case PlatformConsensusCode.votePollNotAvailableForVoting: self = .votePollNotAvailable
        case PlatformConsensusCode.masternodeVotedTooManyTimes: self = .votedTooManyTimes
        case PlatformConsensusCode.masternodeVoteAlreadyPresent: self = .voteAlreadyPresent
        case PlatformConsensusCode.masternodeIncorrectVotingAddress: self = .incorrectVotingAddress
        case PlatformConsensusCode.masternodeIncorrectVoterIdentityId: self = .incorrectVoterIdentityId
        default: self = .other(code: code)
        }
    }

    /// The consensus rejection `error` carries, from the SDK or from the
    /// wallet layer; `nil` for any other error. Only the error itself is
    /// examined: a caller holding a wrapped error unwraps it first.
    ///
    /// An unconfirmed result is `nil` even when the SDK's error carries a code
    /// (`shieldedSpendUnconfirmed`): that code is one node's word, and the
    /// transition may still execute.
    ///
    /// This is also the list of errors App Connect records as refused for
    /// good (ADR-0021), so an error type added here changes that too.
    static func consensusError(in error: Error) -> PlatformConsensusError? {
        guard !isUnconfirmedOutcome(error) else { return nil }
        return switch error {
        case let error as SDKError: error.consensusError
        case let error as PlatformWalletError: error.consensusError
        default: nil
        }
    }

    /// The refusal `error` carries, or `nil` when it carries no consensus
    /// code. Only the error itself is examined, as in `consensusError(in:)`.
    static func of(_ error: Error) -> PlatformRefusal? {
        consensusError(in: error).map { PlatformRefusal(code: $0.code) }
    }

    /// The code of the refusal behind an unconfirmed spend from the shielded
    /// pool, where the SDK marks it as one (`isPlatformRefusal`); `nil` for
    /// any other error, and for a spend whose outcome nothing settled.
    ///
    /// Only for what a payment screen says. The spend's notes stay held and
    /// the wallet may still send it, so this is no refusal for `of(_:)` or
    /// `consensusError(in:)`, and nothing may take it as "not sent".
    static func codeBehindUnconfirmedSpend(_ error: Error) -> UInt32? {
        guard case PlatformWalletError.shieldedSpendUnconfirmed = error,
              let error = error as? PlatformWalletError, error.isPlatformRefusal
        else { return nil }
        return error.consensusError?.code
    }

    /// The code of the refusal behind an identity top-up from Platform
    /// addresses that a node refused on arrival; `nil` for any other error,
    /// and for a top-up refused before it was sent.
    ///
    /// Ask only about a top-up's own failure: other writes carry the same case
    /// and class. The wallet keeps sending the refused top-up, so it can still
    /// go through, and nothing may take it as "not sent" or refused for good.
    static func codeBehindRefusedTopUp(_ error: Error) -> UInt32? {
        guard case PlatformWalletError.consensusRejection(let consensus, _, let payment?) = error,
              payment.delivery == .maybeSent, payment.isPlatformRefusal
        else { return nil }
        return consensus.code
    }

    /// Whether `error` is one of the SDK's typed "unconfirmed" results: the
    /// transition was sent and nothing settled whether Platform took it.
    static func isUnconfirmedOutcome(_ error: Error) -> Bool {
        switch error {
        case PlatformWalletError.privateContactRequestPending(_, let payment):
            // Paid for and not read back yet. Classed as not sent, it names an
            // earlier request that holds the contact.
            payment?.delivery == .maybeSent
        case SDKError.stateTransitionResultUnconfirmed,
             PlatformWalletError.transactionBroadcastUnconfirmed,
             PlatformWalletError.shieldedSpendUnconfirmed,
             PlatformWalletError.shieldedBroadcastUnconfirmed,
             PlatformWalletError.masternodeWithdrawalUnconfirmed,
             PlatformWalletError.publicContactRequestUnconfirmed:
            true
        default:
            false
        }
    }

    /// Whether a classifier may read `error`'s text to name a refusal: only
    /// when it carries no consensus code and is not an unconfirmed result.
    /// The text of an unconfirmed result is a diagnostic of one attempt, not
    /// a verdict, so it names no refusal.
    static func textMayNameRefusal(_ error: Error) -> Bool {
        consensusError(in: error) == nil && !isUnconfirmedOutcome(error)
    }
}

// MARK: - Wording

extension PlatformRefusal {
    /// The sentence a screen shows for a refusal the SDK types, whether the
    /// wallet refused before it signed or a node did; `nil` for an error that
    /// has no sentence of its own here, which keeps the caller's wording.
    ///
    /// The sentence says "Nothing was sent" only when the SDK classed the
    /// error so. Only the error itself is examined, as in `consensusError(in:)`.
    static func userMessage(for error: Error) -> String? {
        let payment = (error as? PlatformWalletError)?.payment
        switch error {
        case PlatformWalletError.newIdentityKeysRefused:
            return newIdentityKeysMessage(delivery: payment?.delivery)
        case PlatformWalletError.addressFeeAboveLimit(let feeCredits, _, _):
            let fee = PlatformWithdrawalAmountPolicy.minimumDuffs(feeCredits).formattedDashAmountWithoutCurrencySymbol
            return String(
                localized: "The Platform fee for this transfer is now up to \(fee) DASH. Nothing was sent. Review the transfer and confirm it again.",
                comment: "Send or Internal transfer from Platform: error when the fee rose above the limit the user confirmed, so nothing was sent. %@ = the new highest fee, a number of Dash.")
        case PlatformWalletError.documentTypeClosedToNewDocuments:
            return sentence(for: .documentTypeClosed).map { withDelivery($0, payment?.delivery) }
        case PlatformWalletError.identityKeysUpdateRefused:
            // The code does not tell a refused key type from refused limits.
            return withDelivery(String(
                localized: "The network does not accept the keys or key limits this change would give your identity.",
                comment: "Identity update: the network refuses an added key or its limits"), payment?.delivery)
        case PlatformWalletError.shieldedBalanceHeld, PlatformWalletError.pendingOperationInProgress:
            return NotSentReason.earlierPaymentPending.localizedMessage
        case PlatformWalletError.earlierOperationExecuted:
            return String(
                localized: "An earlier payment like this one went through, so nothing was sent now. Check your balance before you pay again.",
                comment: "Internal transfer, identity top-up, Shielded and username registration: error when the wallet finds that an earlier payment of the same kind, whose result was unknown until now, has arrived, so it did not pay a second time.")
        case PlatformWalletError.unfinishedAssetLocks:
            return NotSentReason.earlierPaymentUnfinished(nil).localizedMessage
        case PlatformWalletError.publicContactRequestAlreadyDelivered:
            // It says itself what was sent and what was not.
            return String(
                localized: "Your earlier contact request to this person was delivered. A private request was not sent.",
                comment: "DashPay › Contacts: error when the user asks for a private contact request and the wallet finds that their earlier, ordinary request to the same person has arrived.")
        default:
            if let sentence = privateContactSentence(for: error) { return withDelivery(sentence, payment?.delivery) }
            return of(error).flatMap(sentence(for:)).map { withDelivery($0, payment?.delivery) }
        }
    }

    /// The text a screen shows for `error`: its sentence from
    /// `userMessage(for:)`, else the error's own description.
    static func text(for error: Error) -> String {
        userMessage(for: error) ?? error.localizedDescription
    }

    /// The code to keep with a stored failure so `sentence(for:)` can word it
    /// later, in the language of that moment; `nil` when `error` names no
    /// refusal by code.
    static func storableCode(of error: Error) -> UInt32? {
        if case PlatformWalletError.documentTypeClosedToNewDocuments = error {
            return PlatformConsensusCode.documentCreationNotAllowed
        }
        return consensusError(in: error)?.code
    }

    /// The sentence for `refusal`, without a delivery note; `nil` when it has
    /// none here.
    static func sentence(for refusal: PlatformRefusal) -> String? {
        switch refusal {
        case .documentTypeClosed:
            return String(
                localized: "The network no longer accepts this kind of request.",
                comment: "Platform refusal: the contract takes no new documents of this type")
        case .platformAddressTypeRetired:
            return String(
                localized: "The network no longer accepts payments to this type of Platform address.",
                comment: "Platform refusal: the receiving address is of the old type")
        case .classicalKeyNotAllowed:
            return String(
                localized: "The network no longer accepts this type of key. Update the wallet, then try again.",
                comment: "Platform refusal: a key type the network stopped taking")
        case .temporaryKeyLimitOutOfBounds:
            return String(
                localized: "The network does not accept this expiry or spending limit for a temporary key.",
                comment: "Platform refusal: a temporary key's limits are outside what the network allows")
        case .signatureInvalid:
            return String(
                localized: "The network could not verify the wallet's signature. Please try again.",
                comment: "Error when the Dash Platform network refused a payment or a change because the signature made by the wallet did not pass its check.")
        case .shieldedAnchorNotAccepted:
            return String(
                localized: "The wallet's data about the shared privacy pool was out of date.",
                comment: "Platform refusal of a Shielded transfer: it was built on an old state of the pool")
        case .shieldedNoteAlreadySpent:
            return String(
                localized: "These Shielded funds were already spent.",
                comment: "Platform refusal of a Shielded transfer")
        case .shieldedProofInvalid:
            return String(
                localized: "The network could not verify the privacy proof.",
                comment: "Platform refusal of a Shielded transfer")
        case .shieldedPoolTooSmall:
            return String(
                localized: "The shared privacy pool does not hold enough deposits yet.",
                comment: "Platform refusal of a Shielded transfer: transfers out of the pool need a minimum number of notes in it")
        case .shieldedFeeTooLow:
            return String(
                localized: "The network fee was too low.",
                comment: "Platform refusal of a Shielded transfer")
        case .switchedOff:
            return String(
                localized: "The network has paused this operation for now. Please try again later.",
                comment: "Platform refusal: an emergency switch is on")
        default:
            return nil
        }
    }

    /// The sentence for a private contact request the SDK refused before it paid
    /// for one; `nil` for any other error.
    private static func privateContactSentence(for error: Error) -> String? {
        switch error {
        case PlatformWalletError.keyExchangeNoShieldedFunds:
            return String(
                localized: "A private contact request is paid from your Shielded balance, which has no funds to spend.",
                comment: "DashPay › Contacts: error when a private contact request cannot be paid for. Shielded = the wallet's private balance.")
        case PlatformWalletError.keyExchangeShieldedBalanceNotKnown:
            return String(
                localized: "A private contact request is paid from your Shielded balance, which has not loaded yet. Try again in a moment.",
                comment: "DashPay › Contacts: error when a private contact request cannot be paid for yet. Shielded = the wallet's private balance.")
        case PlatformWalletError.keyExchangeSigningKeyMissing:
            return String(
                localized: "Your identity does not have the keys for private contact requests yet.",
                comment: "DashPay › Contacts: error when the user's DashPay identity (account) lacks the keys a private contact request needs.")
        case PlatformWalletError.keyExchangeRecipientUnavailable:
            return String(
                localized: "This person cannot receive private contact requests yet.",
                comment: "DashPay › Contacts: error when the other person's DashPay identity (account) has no key a private contact request can be written to.")
        case PlatformWalletError.keyExchangePending:
            return String(
                localized: "Your earlier private contact request to this person is not confirmed yet.",
                comment: "DashPay › Contacts: error when an earlier private contact request to the same person is paid for and still waits for confirmation.")
        case PlatformWalletError.keyExchangeAlreadyEstablished:
            return String(
                localized: "You already have a private connection with this person.",
                comment: "DashPay › Contacts: error when the user asks for a new private connection with a person they already have one with.")
        case PlatformWalletError.keyExchangeReadNotSettled:
            let isRetryable = (error as? PlatformWalletError)?.isRetryable ?? false
            return isRetryable
                ? String(
                    localized: "The private contact requests with this person could not be checked. Please try again.",
                    comment: "DashPay › Contacts: error when the network's data that decides a private contact request was not complete, and trying again can help.")
                : String(
                    localized: "The private contact requests with this person could not be checked.",
                    comment: "DashPay › Contacts: error when the network's data that decides a private contact request was not complete, and trying again at once does not help.")
        case PlatformWalletError.keyExchangeSigningTurnedOff:
            return String(
                localized: "The network no longer accepts private contact requests.",
                comment: "DashPay › Contacts: error when the network has switched off the keys that private contact requests are signed with.")
        case PlatformWalletError.privateContactPaymentsNotRestored:
            return String(
                localized: "The wallet is still restoring your private payments. Please try again later.",
                comment: "DashPay › Contacts: error when a contact request has to wait until the wallet restored its private payments.")
        case PlatformWalletError.privateContactRecoveryUnsupported:
            return String(
                localized: "This app cannot keep private contact requests safe on this device, so they are turned off.",
                comment: "DashPay › Contacts: error when the app's storage lacks what private contact requests need.")
        case PlatformWalletError.sdkPinnedBelowProtocolVersion:
            return String(
                localized: "This version of the app does not support private contact requests on this network.",
                comment: "DashPay › Contacts: error when the app works with an older version of the network's rules than private contact requests need.")
        default:
            return nil
        }
    }

    /// What a screen says about a spend from the shielded pool the network
    /// refused with `code` while the SDK keeps its notes held
    /// (`codeBehindUnconfirmedSpend`).
    static func heldSpendMessage(code: UInt32) -> String {
        [
            String(localized: "The network refused this transfer.", comment: "Shielded transfer refused; the reason follows"),
            reason(code: code),
            String(
                localized: "The funds stay held for now, and the wallet frees them by itself later. The transfer can still go through until then, so check your history before you send it again.",
                comment: "Shielded transfer refused; follows the reason"),
        ].joined(separator: " ")
    }

    /// What a screen says about an identity top-up a node refused with `code`
    /// while the wallet keeps sending it (`codeBehindRefusedTopUp`).
    static func refusedTopUpMessage(code: UInt32) -> String {
        [
            String(
                localized: "The network refused this top-up.",
                comment: "Identity top-up paid from the Platform balance: first sentence of the error when the network refused it; the reason follows. Top-up = adding Dash to the user's identity (Dash network account)."),
            reason(code: code),
            String(
                localized: "It can still go through, so check your identity's balance before you top up again.",
                comment: "Identity top-up refused by the network: last sentence of the error, after the reason. It = the refused top-up, which may still be credited. Identity = the user's Dash network account."),
        ].joined(separator: " ")
    }

    private static func reason(code: UInt32) -> String {
        sentence(for: PlatformRefusal(code: code)) ?? String(
            localized: "The reason code is \(String(code)).",
            comment: "Transfer from the Shielded balance or identity top-up refused by the network: second sentence of the error, when the app cannot explain the reason. %@ = the network's code of the reason, a number.")
    }

    private static func withDelivery(_ sentence: String, _ delivery: PlatformPaymentDelivery?) -> String {
        guard case .notSent? = delivery else { return sentence }
        return [sentence, String(localized: "Nothing was sent.", comment: "Platform refusal: added when the wallet refused before sending")]
            .joined(separator: " ")
    }

    /// A refusal under a lock already funded says so: another payment must
    /// not follow it.
    private static func newIdentityKeysMessage(delivery: PlatformPaymentDelivery?) -> String {
        let refused = String(
            localized: "The network does not accept the keys this version of the wallet gives a new identity. Update the wallet, then try again.",
            comment: "New identity: the network refuses its keys")
        switch delivery {
        case .notSent?, nil:
            return withDelivery(refused, delivery)
        case .maybeSent?, .lockHeld?:
            return [refused, String(
                localized: "Your earlier payment is kept. Do not pay again.",
                comment: "New identity: its keys were refused after it was paid for")].joined(separator: " ")
        }
    }
}
