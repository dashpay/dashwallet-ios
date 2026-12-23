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

@testable import dashpay
import SwiftDashSDK
import XCTest

/// ADR-0007 of pay-contact-shielded: one exhaustive table from the tip's errors to the payer's outcome, and the
/// Retry each refusal offers (AC-13, AC-14, AC-15, AC-16, AC-17).
final class ContactPaymentOutcomeTests: XCTestCase {
    private let text = "raw platform text"

    private func notSentReason(_ error: PlatformWalletError) -> NotSentReason? {
        if case .notSent(let reason) = ContactPaymentOutcome.map(error) { return reason }
        return nil
    }

    // MARK: - AC-17's table, one row each

    func testTheAddressChangedAfterTheReviewIsNotSentWithRetry() {
        XCTAssertEqual(notSentReason(.shieldedTipRecipientChanged(text)), .contactAddressChanged)
        XCTAssertTrue(NotSentReason.contactAddressChanged.offersRetry)
    }

    func testAPlanThatNoLongerHoldsGoesBackToSend() {
        XCTAssertEqual(ContactPaymentOutcome.map(.shieldedPlanChanged(text)), .backToSend)
    }

    /// AC-15: a pending earlier payment may be this same one, so it is never offered Retry, whatever the class the
    /// SDK gives it; only the app's own busy door (`anotherPaymentSending`) offers Retry.
    func testAPendingTipIsAnEarlierPaymentThatMayArriveWithoutRetry() {
        XCTAssertEqual(ContactPaymentOutcome.map(.shieldedTipPending(text)), .notSent(.earlierPaymentMayArrive))
        let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: true)
        let maybeSent = PlatformPaymentClass(delivery: .maybeSent, isRetryable: false)
        for error in [PlatformWalletError.shieldedTipPending(text), .shieldedTipPending(text, payment: notSent),
                      .shieldedTipPending(text, payment: maybeSent)] {
            XCTAssertEqual(ContactPaymentOutcome.outcome(ofTipError: error), .notSent(.earlierPaymentMayArrive),
                           "\(error)")
        }
        XCTAssertFalse(NotSentReason.earlierPaymentMayArrive.offersRetry)
        XCTAssertTrue(NotSentReason.anotherPaymentSending.offersRetry)
    }

    func testANetworkRefusalIsNotSentWithRetry() {
        for error in [PlatformWalletError.shieldedBroadcastFailed(text), .transactionBroadcastRejected(text)] {
            XCTAssertEqual(notSentReason(error), .rejected, "\(error)")
        }
        XCTAssertTrue(NotSentReason.rejected.offersRetry)
    }

    func testARefusalThisSpecDoesNotNameIsNotSentWithRetry() {
        for error in [PlatformWalletError.walletOperation(text), .shieldedNoRecordedAnchor(text),
                      .shieldedMerkleWitnessUnavailable(text), .shieldedOperationInProgress(text)] {
            let reason = notSentReason(error)
            XCTAssertNotNil(reason, "\(error)")
            XCTAssertTrue(reason?.offersRetry ?? false, "\(error)")
        }
    }

    func testAUsernameOfSomeoneElseIsNotSentWithoutRetry() {
        XCTAssertEqual(notSentReason(.shieldedTipRecipientMismatch(text)), .contactUsernameMoved)
        XCTAssertFalse(NotSentReason.contactUsernameMoved.offersRetry)
    }

    func testAUsernameThatNoLongerExistsIsNotSentWithoutRetry() {
        XCTAssertEqual(notSentReason(.shieldedTipNameNotFound(text)), .contactNameGone)
        XCTAssertFalse(NotSentReason.contactNameGone.offersRetry)
    }

    func testAContactNoLongerEstablishedHasNoRetry() {
        XCTAssertFalse(NotSentReason.contactNotEstablished.offersRetry)
    }

    func testTheContactRemovingItsAddressAfterContinueIsNotSentWithRetry() {
        XCTAssertEqual(notSentReason(.shieldedTipNoShieldedAddress(text)), .contactNoAddress)
        XCTAssertTrue(NotSentReason.contactNoAddress.offersRetry)
    }

    func testTheAccountsOwnAddressOrAnInputRefusalIsNotSentWithoutRetry() {
        XCTAssertEqual(notSentReason(.invalidParameter(text)), .contactCannotBePaid)
        XCTAssertFalse(NotSentReason.contactCannotBePaid.offersRetry)
    }

    func testAPaymentNotActiveOnThisNetworkIsNotSentWithoutRetry() {
        for error in [PlatformWalletError.networkProtocolVersionUnsupported(text), .protocolVersionNotActive(text),
                      .sdkPinnedBelowProtocolVersion(text)] {
            XCTAssertEqual(notSentReason(error), .notActiveOnNetwork, "\(error)")
        }
        XCTAssertFalse(NotSentReason.notActiveOnNetwork.offersRetry)
    }

    func testAChangedScopeHasNoRetry() {
        XCTAssertFalse(NotSentReason.contactScopeChanged.offersRetry)
    }

    // MARK: - AC-16: an unknown outcome is in progress

    func testAnUnknownOutcomeIsInProgress() {
        for error in [PlatformWalletError.shieldedSpendUnconfirmed(text), .shieldedBroadcastUnconfirmed(text),
                      .transactionBroadcastUnconfirmed(text), .unknown(text)] {
            XCTAssertEqual(ContactPaymentOutcome.map(error), .inFlight, "\(error)")
        }
    }

    /// Unconfirmed or pending errors of other operations: the tip's contract says it sent nothing (ADR-0007).
    func testUnconfirmedErrorsOfOtherOperationsAreNotSentWithRetry() {
        for error in [PlatformWalletError.masternodeWithdrawalUnconfirmed(text), .publicContactRequestUnconfirmed(text),
                      .shieldedIdentityDebitPending(text)] {
            XCTAssertEqual(notSentReason(error), .failed, "\(error)")
        }
        XCTAssertTrue(NotSentReason.failed.offersRetry)
    }

    /// The tip's contract: an error other than the unconfirmed ones means it sent nothing (`sendShieldedTip`).
    func testAPlatformRefusalOfTheTipIsNotSentWithRetry() {
        let refusal = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: PlatformConsensusCode.identityInsufficientBalance, kind: .state), text)
        XCTAssertEqual(notSentReason(refusal), .rejected)
    }

    func testRefusalsOfOtherOperationsAreNotSentWithRetry() {
        for error in [PlatformWalletError.addressNonceMismatch(text), .notForSale(text),
                      .priceChanged(documentId: "doc", expected: 1, actual: 2),
                      .insufficientIdentityCredits(identityId: "id", required: 2, available: 1)] {
            XCTAssertEqual(notSentReason(error), .failed, "\(error)")
        }
    }

    // MARK: - OD-33: no Retry says so

    /// The contact payment's reasons (the route reasons are #1358's).
    func testEachContactReasonWithoutRetrySaysTryingAgainWontHelp() {
        let contactReasons: [NotSentReason] = [
            .contactAddressChanged, .anotherPaymentSending, .contactUsernameMoved, .contactNameGone,
            .contactNotEstablished, .earlierPaymentMayArrive, .contactCannotBePaid, .notActiveOnNetwork,
            .contactNoAddress, .contactScopeChanged
        ]
        for reason in contactReasons where !reason.offersRetry {
            let message = reason.localizedMessage
            XCTAssertTrue(
                message.contains("Trying again won't help") || message.contains("Check History before paying again")
                    || message.contains("Start the payment again"),
                "\(reason): \(message)")
        }
        XCTAssertEqual(Set(contactReasons.map(\.category)).count, contactReasons.count)
    }

    func testTheReasonsUseTheOwnerConfirmedTexts() {
        XCTAssertEqual(NotSentReason.contactAddressChanged.localizedMessage,
                       "This contact's shielded address has changed.")
        XCTAssertEqual(NotSentReason.anotherPaymentSending.localizedMessage, "Another payment is still being sent.")
        XCTAssertEqual(NotSentReason.contactNoAddress.localizedMessage,
                       "This contact has not published a shielded address")
        XCTAssertEqual(NotSentReason.contactUsernameMoved.localizedMessage,
                       "This contact's username now belongs to someone else. Trying again won't help.")
        XCTAssertEqual(NotSentReason.contactNameGone.localizedMessage,
                       "This contact's username no longer exists. Trying again won't help.")
        XCTAssertEqual(NotSentReason.contactNotEstablished.localizedMessage,
                       "This contact can't be paid now. Trying again won't help.")
        XCTAssertEqual(NotSentReason.contactCannotBePaid.localizedMessage,
                       "This contact can't be paid privately now. Trying again won't help.")
        XCTAssertEqual(NotSentReason.notActiveOnNetwork.localizedMessage,
                       "Private payments to contacts aren't available on this network. Trying again won't help.")
        XCTAssertEqual(NotSentReason.earlierPaymentMayArrive.localizedMessage,
                       "An earlier payment from this wallet is still being sent. Check History before paying again.")
    }

    /// #1358's reasons keep their Retry.
    func testTheExistingReasonsKeepRetry() {
        for reason in [NotSentReason.offline, .rejected, .earlierPaymentPending, .signingKeyUnavailable,
                       .identityNotFound, .belowMinimum, .amountOutOfRange, .needsRecovery, .shieldedNeedsUpdate, .expired,
                       .balanceChanged, .failed] {
            XCTAssertTrue(reason.offersRetry, "\(reason)")
        }
    }
}
