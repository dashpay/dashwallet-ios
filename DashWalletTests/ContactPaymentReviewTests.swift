//
//  ContactPaymentReviewTests.swift
//  DashWalletTests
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

import XCTest
@testable import dashpay
import SwiftDashSDK

/// Which duffs a contact payment spends, and how often. A fiat entry used to
/// be converted again at the Send tap, so the payment differed from the
/// review; the review now fixes the amount, and these pin that it is spent as
/// reviewed, once, and never after a cancel.
final class ContactPaymentReviewTests: XCTestCase {
    private typealias Review = SendViewModel.ContactPaymentReview

    func testTheSpendGetsTheReviewedDuffs() {
        var review = Review()
        XCTAssertTrue(review.begin(duffs: 2_275_171, feeDuffs: 226, totalDuffs: 2_275_397))
        review.confirm()

        XCTAssertTrue(review.isSending)
        XCTAssertEqual(review.take(), 2_275_171)
    }

    func testAReviewCannotBeSpentTwice() {
        var review = Review()
        _ = review.begin(duffs: 1_000, feeDuffs: 226, totalDuffs: 1_226)
        review.confirm()

        XCTAssertEqual(review.take(), 1_000)
        XCTAssertNil(review.take())
    }

    func testACancelledReviewSpendsNothing() {
        var review = Review()
        _ = review.begin(duffs: 1_000, feeDuffs: 226, totalDuffs: 1_226)
        review.cancel()
        review.confirm()

        XCTAssertFalse(review.isSending)
        XCTAssertNil(review.duffs)
        XCTAssertNil(review.take())
    }

    func testNothingIsSpentBeforeTheReviewsSend() {
        var review = Review()
        _ = review.begin(duffs: 1_000, feeDuffs: 226, totalDuffs: 1_226)

        XCTAssertNil(review.take())
        XCTAssertEqual(review.duffs, 1_000, "a refused take leaves the review open")
    }

    func testSendWithoutAnOpenReviewDoesNotStartSending() {
        var review = Review()
        review.confirm()

        XCTAssertFalse(review.isSending)
    }

    /// An edited entry reviewed again must pay the new figure.
    func testReviewingAgainBeforeSendReplacesTheAmount() {
        var review = Review()
        _ = review.begin(duffs: 1_000, feeDuffs: 226, totalDuffs: 1_226)
        XCTAssertTrue(review.begin(duffs: 2_000, feeDuffs: 226, totalDuffs: 2_226))
        review.confirm()

        XCTAssertEqual(review.take(), 2_000)
    }

    func testAReopenedReviewCannotReplaceTheCommittedAmount() {
        var review = Review()
        _ = review.begin(duffs: 1_000, feeDuffs: 226, totalDuffs: 1_226)
        review.confirm()
        XCTAssertFalse(review.begin(duffs: 9_999, feeDuffs: 226, totalDuffs: 10_225))
        review.cancel()

        XCTAssertEqual(review.take(), 1_000)
    }

    /// The review shows the fee of the payment that was signed, and a
    /// re-review shows the new payment's fee, not the old one's.
    func testTheReviewCarriesTheSignedPaymentsFee() {
        var review = Review()
        _ = review.begin(duffs: 1_000, feeDuffs: 226, totalDuffs: 1_226)
        XCTAssertEqual(review.feeDuffs, 226)
        _ = review.begin(duffs: 2_000, feeDuffs: 374, totalDuffs: 2_374)
        XCTAssertEqual(review.feeDuffs, 374)
        XCTAssertEqual(review.totalDuffs, 2_374)

        review.cancel()
        XCTAssertNil(review.feeDuffs, "a closed review shows no fee")
        XCTAssertNil(review.totalDuffs)
    }

    func testAFinishedSendLeavesNothingToSpend() {
        var review = Review()
        _ = review.begin(duffs: 1_000, feeDuffs: 226, totalDuffs: 1_226)
        review.confirm()
        _ = review.take()
        review.finish()

        XCTAssertFalse(review.isSending)
        XCTAssertNil(review.take())
    }

    func testTheSuccessScreenNamesTheContactBeforeTheProjectionListsThePayment() {
        let txid = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let contactId = Data(repeating: 0xab, count: 32)
        WalletSendService.shared.recentSends.record(
            txidWire: txid, address: nil, amount: 1_000, fee: 226,
            contactPayment: .init(
                amountDuffs: 1_000, isOutgoing: true, counterpartyIdentityId: contactId,
                counterpartyName: "Alice", counterpartyAlias: nil,
                counterpartyAvatarURL: nil, counterpartyUsername: "alice"))

        let party = TxDetailModel(txidWire: txid).contactParty

        XCTAssertEqual(party?.identityId, contactId)
        XCTAssertEqual(party?.name, "Alice")
        XCTAssertEqual(party?.isOutgoing, true)
    }

    #if DASHPAY
    func testOnlyAnEstablishedContactCanBePaid() {
        let date = Date(timeIntervalSince1970: 0)
        let established = ContactItem.fixture(relationship: .established, createdAt: date)

        XCTAssertEqual(SendViewModel.establishedContact(established), established)
        XCTAssertNil(SendViewModel.establishedContact(nil), "a removed contact")
        XCTAssertNil(SendViewModel.establishedContact(.fixture(relationship: .incoming, createdAt: date)))
        XCTAssertNil(SendViewModel.establishedContact(.fixture(relationship: .outgoing, createdAt: date)))
    }

    func testAContactAddedPrivatelyCannotBePaidFromCore() {
        let date = Date(timeIntervalSince1970: 0)
        for kind in [ContactRequestKind.older, .unknown] {
            XCTAssertEqual(
                ContactItem.fixture(relationship: .established, createdAt: date, requestKind: kind).payability, .payable,
                "Only a request known to be private takes Pay away")
        }
        let broken = ContactItem.fixture(relationship: .established, paymentChannelBroken: true, createdAt: date)
        XCTAssertEqual(broken.payability, .channelBroken)
        let hidden = ContactItem.fixture(
            relationship: .established, paymentChannelBroken: true, createdAt: date, requestKind: .keyExchange)
        XCTAssertEqual(hidden.payability, .privateOnly, "Another request would not help")

        XCTAssertNil(ContactItem.Payability.payable.unavailableMessage)
        XCTAssertNil(hidden.payability.unavailableMessage, "paid from Shielded, not refused")
        XCTAssertNotNil(broken.payability.unavailableMessage)
    }

    /// The kinds are read anew after every launch; a private address the wallet holds tells it until then.
    func testAContactWithAPrivateAddressIsPaidPrivatelyBeforeTheRequestKindIsRead() {
        func payability(_ kind: ContactRequestKind, broken: Bool = false) -> ContactItem.Payability {
            ContactItem.fixture(
                relationship: .established, paymentChannelBroken: broken, createdAt: Date(timeIntervalSince1970: 0),
                requestKind: kind, holdsPrivateAddress: true).payability
        }
        XCTAssertEqual(payability(.unknown), .privateOnly)
        XCTAssertEqual(payability(.unknown, broken: true), .privateOnly)
        XCTAssertEqual(payability(.keyExchange), .privateOnly)
        XCTAssertEqual(payability(.older), .payable, "a public request can carry a private address beside its Core one")
        XCTAssertEqual(payability(.older, broken: true), .channelBroken)
    }

    @MainActor
    func testAContactThatBecamePrivateDisablesTheOpenStep() {
        let date = Date(timeIntervalSince1970: 0)
        let latest = ContactItem.fixture(relationship: .established, createdAt: date, requestKind: .keyExchange)
        let viewModel = SendViewModel(contactLookup: { _ in latest })

        viewModel.setContactRecipient(.fixture(relationship: .established, createdAt: date))

        XCTAssertTrue(viewModel.isContactPaymentUnavailable)
        XCTAssertEqual(
            viewModel.contactUnavailableMessage, UnavailableReason.onlyShieldedPaysContact.localizedMessage,
            "this step pays from Core")
    }

    @MainActor
    func testAContactAlreadyGoneOpensTheStepUnavailable() {
        let viewModel = SendViewModel(contactLookup: { _ in nil })

        viewModel.setContactRecipient(.fixture(relationship: .established, createdAt: Date(timeIntervalSince1970: 0)))

        XCTAssertTrue(viewModel.isContactPaymentUnavailable)
        XCTAssertEqual(viewModel.contactUnavailableMessage, SendViewModel.contactGoneMessage)
    }

    @MainActor
    func testAContactNoLongerEstablishedOpensTheStepUnavailable() {
        let date = Date(timeIntervalSince1970: 0)
        let viewModel = SendViewModel(contactLookup: { _ in .fixture(relationship: .incoming, createdAt: date) })

        viewModel.setContactRecipient(.fixture(relationship: .established, createdAt: date))

        XCTAssertTrue(viewModel.isContactPaymentUnavailable)
    }

    @MainActor
    func testAnEstablishedContactLeavesTheStepAvailable() {
        let contact = ContactItem.fixture(relationship: .established, createdAt: Date(timeIntervalSince1970: 0))
        let viewModel = SendViewModel(contactLookup: { _ in contact })

        viewModel.setContactRecipient(contact)

        XCTAssertFalse(viewModel.isContactPaymentUnavailable)
        XCTAssertNil(viewModel.contactUnavailableMessage)
    }
    #endif

    /// The SDK's broadcast outcomes carry a reason and a payment class; only
    /// the reason reaches the amount step's message.
    func testABroadcastOutcomeShowsOnlyItsReason() {
        let payment = PlatformPaymentClass(delivery: .notSent, isRetryable: true)
        let cases: [(PlatformWalletError, String, Int)] = [
            (.transactionBroadcastUnconfirmed("node timed out", payment: payment), "node timed out", 10),
            (.transactionBroadcastRejected("bad-txns", payment: payment), "bad-txns", 9),
        ]
        for (error, reason, code) in cases {
            let mapped = WalletSendService.contactPaymentError(from: error) as NSError
            XCTAssertEqual(mapped.code, code)
            XCTAssertTrue(mapped.localizedDescription.hasSuffix(". \(reason)"), mapped.localizedDescription)
            XCTAssertFalse(mapped.localizedDescription.contains("payment"), mapped.localizedDescription)
        }
    }
}
