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

import SwiftDashSDK
import XCTest
@testable import dashpay

/// How an attempt to send or answer a contact request that threw is read. A
/// request through a key exchange pays, so none that may have gone out may end
/// as one the user is told to try again.
final class ContactActionOutcomeTests: XCTestCase {
    private typealias ServiceError = SwiftDashSDKContactsService.ServiceError
    private struct Foreign: Error {}

    private let raw = "raw SDK text"
    private let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
    private let notSentRetryable = PlatformPaymentClass(delivery: .notSent, isRetryable: true)
    private let steps: [ContactRequestStep] = [.classical, .keyExchange]

    private func isNotSent(_ outcome: ContactActionOutcome) -> Bool {
        if case .notSent = outcome { return true }
        return false
    }

    private func refusal(_ outcome: ContactActionOutcome) -> String? {
        if case .refused(let text) = outcome { return text }
        return nil
    }

    func testAnErrorBeforeTheCallSentNothingWhateverClassItCarries() {
        let error = PlatformWalletError.walletOperation(raw, payment: .maybeSent)
        XCTAssertTrue(isNotSent(.of(error, sentOn: nil)))
        XCTAssertTrue(isNotSent(.of(Foreign(), sentOn: nil)))
    }

    func testACallTheWalletNeverTookSentNothing() {
        for error: PlatformWalletError in [.invalidHandle(raw), .invalidParameter(raw)] {
            for step in steps {
                XCTAssertTrue(isNotSent(.of(error, sentOn: step)), "\(error), \(step)")
            }
        }
    }

    func testAnErrorWithoutAClassMayHavePaidThroughAKeyExchange() {
        for error: Error in [PlatformWalletError.walletOperation(raw), SDKError.unknown(raw), Foreign(), CancellationError()] {
            XCTAssertEqual(ContactActionOutcome.of(error, sentOn: .keyExchange), .mayHaveBeenSent, "\(error)")
        }
        XCTAssertNotNil(refusal(.of(PlatformWalletError.walletOperation(raw), sentOn: .classical)))
    }

    func testTheDeliveryClassWinsOverTheKindOfTheError() {
        for step in steps {
            XCTAssertEqual(
                ContactActionOutcome.of(PlatformWalletError.keyExchangeReadNotSettled(raw, payment: .maybeSent), sentOn: step),
                .mayHaveBeenSent)
            XCTAssertTrue(isNotSent(.of(PlatformWalletError.walletOperation(raw, payment: notSent), sentOn: step)))
        }
    }

    func testAPrivateRequestThatHoldsThePairIsPendingOrPaid() {
        for step in steps {
            XCTAssertEqual(
                ContactActionOutcome.of(PlatformWalletError.privateContactRequestPending(raw, payment: .maybeSent), sentOn: step),
                .paidNotReadBack)
            XCTAssertEqual(
                ContactActionOutcome.of(PlatformWalletError.privateContactRequestPending(raw, payment: notSent), sentOn: step),
                .pending)
            XCTAssertEqual(
                ContactActionOutcome.of(PlatformWalletError.keyExchangePending(raw, payment: notSent), sentOn: step),
                .pending)
        }
    }

    func testAPublicRequestWithoutAProvedOutcomeIsNotOfferedAgain() {
        let errors: [Error] = [
            PlatformWalletError.publicContactRequestUnconfirmed(raw),
            PlatformWalletError.transactionBroadcastUnconfirmed(raw),
            SDKError.stateTransitionResultUnconfirmed(raw),
            SDKError.stateTransitionResultUnconfirmed(
                raw, receipt: VerifiedTransactionReceipt(blockHeight: 14_000, code: 40_105, gasUsed: 5_000_000)),
        ]
        for error in errors {
            XCTAssertEqual(ContactActionOutcome.of(error, sentOn: .classical), .mayHaveBeenSent, "\(error)")
        }
    }

    func testTheSDKsRefusalsOfferNoRetryAndNeverShowItsText() {
        let refusals: [PlatformWalletError] = [
            .keyExchangeNoShieldedFunds(raw, payment: notSent),
            .keyExchangeShieldedBalanceNotKnown(raw, payment: notSent),
            .keyExchangeSigningKeyMissing(raw, payment: notSent),
            .keyExchangeRecipientUnavailable(raw, payment: notSent),
            .keyExchangeAlreadyEstablished(raw, payment: notSent),
            .keyExchangeReadNotSettled(raw, payment: notSent),
            .keyExchangeSigningTurnedOff(raw, payment: notSent),
            .keyExchangeRequestsUsedUp(raw, payment: notSent),
            .shieldedBalanceHeld(raw, payment: notSent),
            .privateContactPaymentsNotRestored(raw, payment: notSent),
            .privateContactRecoveryUnsupported(raw, payment: notSent),
            .sdkPinnedBelowProtocolVersion(raw, payment: notSent),
            .privateContactRequestNeedsPrivateReply(raw, payment: notSent),
            .documentTypeClosedToNewDocuments(raw, payment: notSent),
            .publicContactRequestAlreadyDelivered(raw, payment: notSent),
        ]
        var texts: Set<String> = []
        for error in refusals {
            let text = refusal(.of(error, sentOn: .keyExchange))
            XCTAssertNotNil(text, "\(error)")
            XCTAssertFalse(text?.contains(raw) ?? true, "\(error)")
            texts.insert(text ?? "")
        }
        XCTAssertEqual(texts.count, refusals.count, "Each refusal has its own words")
    }

    func testAReadThatWasNotSettledIsOfferedAgainOnlyWhereTheSDKSaysSo() {
        XCTAssertTrue(isNotSent(.of(
            PlatformWalletError.keyExchangeReadNotSettled(raw, payment: notSentRetryable), sentOn: .keyExchange)))
        XCTAssertNotNil(refusal(.of(
            PlatformWalletError.keyExchangeReadNotSettled(raw, payment: notSent), sentOn: .keyExchange)))
        XCTAssertTrue(isNotSent(.of(
            PlatformWalletError.privateContactStoreNotRead(raw, payment: notSentRetryable), sentOn: .keyExchange)))
    }

    func testTheServicesOwnErrorsAreReadLikeWhatTheyWrap() {
        XCTAssertEqual(
            ContactActionOutcome.of(ServiceError.sdk(PlatformWalletError.walletOperation(raw)), sentOn: .keyExchange),
            .mayHaveBeenSent)
        XCTAssertEqual(
            ContactActionOutcome.of(ServiceError.contactAskedFirst, sentOn: .keyExchange),
            .refused(ServiceError.contactAskedFirst.localizedDescription),
            "The service raises its own errors before it calls the SDK")
    }
}
