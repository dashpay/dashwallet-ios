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
import XCTest

#if DASHPAY
/// The contact's Core payment opened by «Pay via Core» (pay-contact-from-profile AC-05, AC-07): in DASH with the
/// carried amount, or empty after Max or an empty field on Send, checked by the same rules as an amount the payer types.
@MainActor
final class SendViewModelPresetAmountTests: XCTestCase {
    private let contact = ContactItem.fixture(relationship: .established, createdAt: Date(timeIntervalSince1970: 0))

    /// 1 DASH of Core, of which 0.9999 DASH can be sent with the fee reserve held back.
    private let coreGate = FixedCoreSendGate(spendableDuffs: 100_000_000, reserveDuffs: 10_000)

    private func makeViewModel() -> SendViewModel {
        let contact = contact
        return SendViewModel(contactLookup: { _ in contact }, coreSendGate: coreGate)
    }

    func testAPresetOpensInDashWithThatAmount() {
        let viewModel = makeViewModel()
        viewModel.setContactRecipient(contact, presetDuffs: 50_000_000)
        XCTAssertEqual(viewModel.unit, .dash)
        XCTAssertEqual(viewModel.dashDuffsUnsigned, 50_000_000)
    }

    func testAPresetWithSatoshiPrecisionKeepsEveryDuff() {
        let viewModel = makeViewModel()
        viewModel.setContactRecipient(contact, presetDuffs: 123_456_789)
        XCTAssertEqual(viewModel.dashDuffsUnsigned, 123_456_789)
    }

    func testAPresetOpensInDashEvenWhenFiatWasTheUnit() {
        let viewModel = makeViewModel()
        viewModel.unit = .fiat
        viewModel.setContactRecipient(contact, presetDuffs: 50_000_000)
        XCTAssertEqual(viewModel.unit, .dash)
        XCTAssertEqual(viewModel.dashDuffsUnsigned, 50_000_000)
    }

    /// The carried amount reads with the separator the keypad types, as Send showed it, and still parses to the
    /// same duffs (AC-05).
    func testAPresetReadsWithTheLocalesDecimalSeparator() {
        XCTAssertEqual(SendViewModel.presetAmountText(duffs: 1_000_000, locale: Locale(identifier: "uk_UA")), "0,01")
        XCTAssertEqual(SendViewModel.presetAmountText(duffs: 1_000_000, locale: Locale(identifier: "en_US")), "0.01")
        XCTAssertEqual(SendViewModel.presetAmountText(duffs: 123_456_789_000, locale: Locale(identifier: "de_DE")),
                       "1234,56789")
        let arabic = Locale(identifier: "ar_SA@numbers=arab")
        XCTAssertEqual(SendViewModel.presetAmountText(duffs: 150_000_000, locale: arabic), "1.5",
                       "a separator the field cannot read falls back to the dot")
        let viewModel = makeViewModel()
        viewModel.setContactRecipient(contact, presetDuffs: 123_456_789)
        XCTAssertEqual(viewModel.amountText, SendViewModel.presetAmountText(duffs: 123_456_789))
        XCTAssertEqual(viewModel.dashDuffsUnsigned, 123_456_789)
        for locale in ["uk_UA", "en_US", "de_DE", "de_CH", "fa_IR", "ar_SA@numbers=arab"] {
            for duffs: UInt64 in [1, 1_000_000, 123_456_789, 123_456_789_000] {
                let text = SendViewModel.presetAmountText(duffs: duffs, locale: Locale(identifier: locale))
                let typed = makeViewModel()
                typed.setContactRecipient(contact)
                typed.amountText = text
                XCTAssertEqual(typed.dashDuffsUnsigned, duffs, "reads back to the same duffs: \(locale) \(text)")
                let fits = InternalTransferViewModel.typedTextFitsPrecision(text, unit: .dash)
                XCTAssertTrue(fits, "\(locale) \(text)")
                let plain = !text.contains("e") && !text.contains(" ") && !text.contains("\u{00A0}")
                XCTAssertTrue(plain, "no exponent or grouping: \(locale) \(text)")
            }
        }
    }

    /// After Max on Send: the amount is empty, as the Core payment opens today.
    func testNoPresetLeavesTheAmountEmpty() {
        let viewModel = makeViewModel()
        viewModel.setContactRecipient(contact, presetDuffs: nil)
        let today = makeViewModel()
        today.setContactRecipient(contact)
        XCTAssertEqual(viewModel.amountText, today.amountText)
        XCTAssertEqual(viewModel.dashDuffsUnsigned, 0)
        XCTAssertEqual(viewModel.unit, .dash)
    }

    /// A preset the Core balance cannot pay with its fee gets today's explanation, word for word, the one the same
    /// typed amount gets; the amount stays, Continue stays off and nothing is prepared (AC-07; re-review P4).
    func testAPresetOverTheBalanceIsExplainedAsTheSameTypedAmount() {
        for duffs: UInt64 in [99_990_001, 150_000_000, 2_100_000_000_000_000] {
            let preset = makeViewModel()
            preset.setContactRecipient(contact, presetDuffs: duffs)
            let typed = makeViewModel()
            typed.setContactRecipient(contact)
            typed.amountText = preset.amountText
            let expected = TransferSpendAmountPolicy.insufficientBalanceMessage(
                balanceName: ChainNetwork.core.balanceName, requestedDuffs: duffs, spendableDuffs: 99_990_000)
            XCTAssertNotNil(expected)
            XCTAssertEqual(preset.amountValidationMessage, expected, "\(duffs)")
            XCTAssertEqual(typed.amountValidationMessage, expected, "\(duffs)")
            XCTAssertEqual(preset.dashDuffsUnsigned, duffs, "the amount stays: \(duffs)")
            XCTAssertFalse(preset.canContinue, "\(duffs)")
            XCTAssertFalse(preset.isPreparingContactPayment, "\(duffs)")
            XCTAssertNil(preset.contactSendError, "\(duffs)")
        }
    }

    /// A preset below the smallest Core payment gets today's explanation, the one the same typed amount gets; the
    /// amount stays and Continue stays off (AC-07).
    func testAPresetBelowTheMinimumIsExplainedAsTheSameTypedAmount() {
        for duffs: UInt64 in [1, 545] {
            let preset = makeViewModel()
            preset.setContactRecipient(contact, presetDuffs: duffs)
            let typed = makeViewModel()
            typed.setContactRecipient(contact)
            typed.amountText = preset.amountText
            XCTAssertNotNil(preset.amountValidationMessage, "\(duffs)")
            XCTAssertEqual(preset.amountValidationMessage, typed.amountValidationMessage, "\(duffs)")
            XCTAssertEqual(preset.dashDuffsUnsigned, duffs, "the amount stays: \(duffs)")
            XCTAssertFalse(preset.canContinue, "\(duffs)")
        }
    }

    /// A preset the balance covers says nothing, as the same typed amount; down to the smallest Core payment.
    func testAPresetTheBalanceCoversIsTreatedAsTheSameTypedAmount() {
        for duffs: UInt64 in [546, 50_000_000, 99_990_000] {
            let preset = makeViewModel()
            preset.setContactRecipient(contact, presetDuffs: duffs)
            let typed = makeViewModel()
            typed.setContactRecipient(contact)
            typed.amountText = preset.amountText
            XCTAssertNil(preset.amountValidationMessage, "\(duffs)")
            XCTAssertEqual(preset.amountValidationMessage, typed.amountValidationMessage, "\(duffs)")
            XCTAssertEqual(preset.dashDuffsUnsigned, duffs, "\(duffs)")
            XCTAssertFalse(preset.isPreparingContactPayment, "\(duffs)")
        }
    }

    /// Max fills what the contact's Core payment may send, from the same gate its check and texts read (re-review
    /// Q6): 1 DASH less the fee reserve, whatever a preset carried.
    func testMaxFillsWhatTheGateAllows() {
        for preset: UInt64? in [nil, 150_000_000] {
            let viewModel = makeViewModel()
            viewModel.setContactRecipient(contact, presetDuffs: preset)
            viewModel.fillMaxFromWallet()
            XCTAssertEqual(viewModel.dashDuffsUnsigned, 99_990_000, "\(String(describing: preset))")
            XCTAssertNil(viewModel.amountValidationMessage, "\(String(describing: preset))")
        }
    }

    /// Opening with a preset sends nothing: no payment is prepared until the payer confirms in the review.
    func testAPresetPreparesNothing() {
        let viewModel = makeViewModel()
        viewModel.setContactRecipient(contact, presetDuffs: 50_000_000)
        XCTAssertFalse(viewModel.isPreparingContactPayment)
        XCTAssertNil(viewModel.contactSendError)
    }
}
#endif
