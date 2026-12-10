//
//  SendHandOffAmountMessageTests.swift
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

/// Once a send of the form has gone on, the form can still be on screen (a
/// sheet over it closing, the success screen not open yet) while that send
/// reserves and spends the balance the amount was checked against. The amount
/// is not judged against it then, or the form says the balance is short for a
/// payment that is going through. Each test starts from an amount the balance
/// does not cover, so the shortfall message is there to be hidden.
@MainActor
final class SendHandOffAmountMessageTests: XCTestCase {

    // MARK: Internal Transfer

    func testAHandedOffTransferHidesTheShortfall() {
        let model = InternalTransferViewModel.makeForPreview(
            source: .core, target: .platform, amountText: "5", coreDuffs: 100_000_000)
        XCTAssertNotNil(model.amountValidationMessage, "precondition: 5 DASH from 1 DASH is short")

        model.transferWasHandedOff()

        XCTAssertNil(model.amountValidationMessage)
    }

    #if DASHPAY
    // MARK: Send (contact route; the test host has no wallet, so any amount is short)

    private func contactStep(amount: String = "0.5") -> SendViewModel {
        let contact = ContactItem.fixture(relationship: .established, createdAt: Date(timeIntervalSince1970: 0))
        let model = SendViewModel(contactLookup: { _ in contact })
        model.setContactRecipient(contact)
        model.amountText = amount
        XCTAssertNotNil(model.amountValidationMessage, "precondition: the amount is short")
        return model
    }

    func testAHandedOffSendHidesTheShortfall() {
        let model = contactStep()

        model.sendWasHandedOff()

        XCTAssertTrue(model.isSendHandedOff)
        XCTAssertNil(model.amountValidationMessage)
    }

    func testANewAmountJudgesTheAmountAgain() {
        let model = contactStep()
        model.sendWasHandedOff()

        model.amountText = "0.6"

        XCTAssertFalse(model.isSendHandedOff)
        XCTAssertNotNil(model.amountValidationMessage)
    }

    func testANewSourceJudgesTheAmountAgain() {
        let model = contactStep()
        model.sendWasHandedOff()

        model.source = .core

        XCTAssertFalse(model.isSendHandedOff)
        XCTAssertNotNil(model.amountValidationMessage)
    }

    func testAClosedReviewJudgesTheAmountAgain() {
        let model = contactStep()
        model.sendWasHandedOff()

        model.cancelContactReview()

        XCTAssertFalse(model.isSendHandedOff)
        XCTAssertNotNil(model.amountValidationMessage)
    }

    func testAContactSendThatSendsNothingJudgesTheAmountAgain() async {
        let model = contactStep()
        model.sendWasHandedOff()

        let txid = await model.sendToContact()

        XCTAssertNil(txid)
        XCTAssertFalse(model.isSendHandedOff)
        XCTAssertNotNil(model.amountValidationMessage)
    }

    func testAReviewThatDoesNotOpenJudgesTheAmountAgain() async {
        let model = contactStep()

        let opens = await model.prepareContactReview()

        XCTAssertFalse(opens)
        XCTAssertFalse(model.isSendHandedOff)
        XCTAssertNotNil(model.amountValidationMessage)
    }
    #endif
}
