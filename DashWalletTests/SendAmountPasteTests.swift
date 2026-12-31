//
//  SendAmountPasteTests.swift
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

import DashUIKit
import UIKit
import XCTest
@testable import dashpay

/// Pasting an amount on the Send amount step, for an address and for a contact: the amount row
/// offers the paste, only a bare number is accepted, extra decimals are cut rather than rounded,
/// and a refused paste changes nothing.
@MainActor
final class SendAmountPasteTests: XCTestCase {
    /// The host app shares the send slot and can keep it closed for a while after launch (see
    /// `SendInFlightTests`), and a paste is refused meanwhile. Wait for it, with a bound.
    override func setUp() async throws {
        try await super.setUp()
        let deadline = Date().addingTimeInterval(60)
        while SendInFlight.currentRefusal != nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertNil(SendInFlight.currentRefusal, "the host app kept the send slot closed")
    }

    override func tearDown() async throws {
        // A failed test must not leave the slot held for the next one.
        if SendInFlight.isActive { SendInFlight.end() }
        try await super.tearDown()
    }

    // MARK: Models

    /// The amount step of a Core address funded with 2.45 DASH, where an affordable amount can
    /// continue. The address is set after the model is made, so that it is classified.
    private func addressModel() -> SendViewModel {
        let model = SendViewModel.makeForPreview(platformCredits: 0, shieldedCredits: 0)
        model.readPasteboard = { nil }
        model.addressText = WalletEnvironment.isMainnet
            ? "Xrt6xwqYD4PQWbwwnJ9e2ejR1KX94b9EZe"
            : "ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLr"
        return model
    }

    private func fiatModel() -> SendViewModel {
        let model = addressModel()
        model.unit = .fiat
        return model
    }

    #if DASHPAY
    private func contactModel() -> SendViewModel {
        let contact = ContactItem.fixture(
            idByte: 0xaa, relationship: .established, createdAt: Date(timeIntervalSince1970: 0))
        let model = SendViewModel(contactLookup: { _ in contact })
        model.readPasteboard = { nil }
        model.setContactRecipient(contact)
        return model
    }
    #endif

    private func turnRunLoop() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    // MARK: The amount row

    /// Calls the paste callback of the row the screen builds, with the real pasteboard.
    private func assertTheAmountRowPastes(
        into model: SendViewModel, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        UIPasteboard.general.string = "0.12345678"
        defer { UIPasteboard.general.items = [] }
        model.readPasteboard = { UIPasteboard.general.string }
        let screen = ExternalSendAmountScreen(
            viewModel: model,
            onBack: {},
            onContinueCore: { _, _ in },
            onContinueContact: {},
            onSendCompleted: {})

        let onPaste = try XCTUnwrap(screen.enterAmountView.onPaste, "the amount row offers no paste", file: file, line: line)
        XCTAssertEqual(model.amountText, "0", "building the row pastes nothing", file: file, line: line)

        onPaste()

        XCTAssertEqual(model.amountText, "0.12345678", file: file, line: line)
    }

    func testTheAmountRowPastesIntoAnAddressSend() throws {
        try assertTheAmountRowPastes(into: addressModel())
    }

    #if DASHPAY
    func testTheAmountRowPastesIntoAContactSend() throws {
        try assertTheAmountRowPastes(into: contactModel())
    }
    #endif

    /// The release of a short hold reaches the row as a tap too.
    func testTheReleaseOfAPasteHoldKeepsTheUnit() throws {
        for text in ["0.12345678", "abc"] {
            let model = addressModel()
            model.amountText = "0.5"
            var now: TimeInterval = 100
            // iOS can hold the read on its own permission question.
            model.readPasteboard = {
                now += 5
                return text
            }
            model.uptime = { now }
            let row = ExternalSendAmountScreen(
                viewModel: model,
                onBack: {},
                onContinueCore: { _, _ in },
                onContinueContact: {},
                onSendCompleted: {}).enterAmountView
            let swap = try XCTUnwrap(row.onSwap)
            let chevron = try XCTUnwrap(row.onCurrencyTap)

            swap()
            XCTAssertEqual(model.unit, .fiat, "precondition: a tap switches the unit")
            swap()
            XCTAssertEqual(model.unit, .dash)

            try XCTUnwrap(row.onPaste)()
            let pasted = model.amountText
            if text == "0.12345678" { XCTAssertEqual(pasted, text) }
            now += 0.35
            swap()
            XCTAssertEqual(model.unit, .dash, "the row, \(text)")
            chevron()
            XCTAssertEqual(model.unit, .dash, "the chevron, \(text)")
            XCTAssertEqual(model.amountText, pasted, text)

            now += 0.2
            swap()
            XCTAssertEqual(model.unit, .fiat, "a later tap switches the unit again, \(text)")
        }
    }

    /// A model as the screens make it reads the system pasteboard.
    func testTheClipboardIsTheSystemPasteboard() {
        UIPasteboard.general.string = "0.25"
        defer { UIPasteboard.general.items = [] }
        let model = SendViewModel.makeForPreview()

        model.pasteAmountFromClipboard()

        XCTAssertEqual(model.amountText, "0.25")
    }

    // MARK: Accepted amounts

    func testAnExactDashAmount() {
        let model = addressModel()

        model.pasteAmount("0.12345678")

        XCTAssertEqual(model.amountText, "0.12345678")
        XCTAssertEqual(model.dashDuffsIfRepresentable, 12_345_678)
        XCTAssertEqual(model.unit, .dash)
        XCTAssertTrue(model.canContinue)
    }

    func testACommaAndADotAreTheSameDecimalMark() {
        for text in ["0,001", "0.001"] {
            let model = addressModel()

            model.pasteAmount(text)

            XCTAssertEqual(model.amountText, "0.001", text)
            XCTAssertEqual(model.dashDuffsIfRepresentable, 100_000, text)
        }
    }

    func testAFiatAmountStaysInFiat() {
        let model = fiatModel()

        model.pasteAmount("12.34")

        XCTAssertEqual(model.amountText, "12.34")
        XCTAssertEqual(model.unit, .fiat)
        // The test host may have no rate; both sides are 0 then.
        let expected = (try? CurrencyExchanger.shared.convertToDash(
            amount: Decimal(string: "12.34")!, currency: model.fiatCurrencyCode)) ?? 0
        XCTAssertEqual(model.parsedDashAmount, expected)
    }

    // MARK: Fraction digits

    func testDashIsCutAtEightDigitsNotRounded() {
        let cases = [
            ("0.123456789", "0.12345678"),
            ("0.999999999", "0.99999999"),
            ("0." + String(repeating: "9", count: 60), "0.99999999"),
        ]
        for (text, expected) in cases {
            let model = addressModel()

            model.pasteAmount(text)

            XCTAssertEqual(model.amountText, expected, text)
        }
    }

    func testFiatIsCutAtTwoDigitsNotRounded() {
        for (text, expected) in [("12.349", "12.34"), ("1.999", "1.99")] {
            let model = fiatModel()

            model.pasteAmount(text)

            XCTAssertEqual(model.amountText, expected, text)
        }
    }

    func testAnAmountThatIsZeroOnceCutIsRefused() {
        let dash = addressModel()
        dash.amountText = "0.5"
        for text in ["0.000000009", "0", "0.00"] {
            dash.pasteAmount(text)
            XCTAssertEqual(dash.amountText, "0.5", text)
        }

        let fiat = fiatModel()
        fiat.amountText = "0.5"
        for text in ["0.009", "0", "0.00"] {
            fiat.pasteAmount(text)
            XCTAssertEqual(fiat.amountText, "0.5", text)
        }
    }

    // MARK: Separators and digits

    func testDecimalAndGroupingMarks() {
        let cases = [
            // Grouped, with either decimal mark.
            ("1,234.56", "1234.56"),
            ("1.234,56", "1234.56"),
            ("1,234,567", "1234567"),
            // A lone comma or dot is the decimal mark.
            ("1,234", "1.234"),
            ("1.234", "1.234"),
            // Apostrophe and space grouping.
            ("1'234", "1234"),
            ("1\u{202F}234", "1234"),
            ("1 234,56", "1234.56"),
            // Arabic digits, decimal mark (U+066B) and thousands mark (U+066C).
            ("\u{0661}\u{0662}\u{066B}\u{0663}\u{0664}", "12.34"),
            ("\u{0661}\u{066C}\u{0662}\u{0663}\u{0664}", "1234"),
            ("\u{0661}\u{066C}\u{0662}\u{0663}\u{0664}\u{066B}\u{0665}\u{0666}", "1234.56"),
            ("1\u{066C}234", "1234"),
        ]
        for (text, expected) in cases {
            XCTAssertEqual(SendViewModel.pastedAmountText(from: text, maxFractionDigits: 8), expected, text)
        }
    }

    func testAMarkThatGroupsNothingIsRefused() {
        for text in ["12'5", "12\u{202F}5", "12 34"] {
            XCTAssertNil(SendViewModel.pastedAmountText(from: text, maxFractionDigits: 8), text)
        }
    }

    func testTheTextIsTidied() {
        for (text, expected) in [(".5", "0.5"), ("5.", "5"), ("007.50", "7.50"), (" 3.26\n", "3.26")] {
            XCTAssertEqual(SendViewModel.pastedAmountText(from: text, maxFractionDigits: 8), expected, text)
        }
    }

    func testTwentyWholeDigitsAreTheMost() {
        let twenty = String(repeating: "9", count: 20)
        XCTAssertEqual(SendViewModel.pastedAmountText(from: twenty, maxFractionDigits: 8), twenty)
        XCTAssertNil(SendViewModel.pastedAmountText(from: twenty + "9", maxFractionDigits: 8))
    }

    // MARK: Refused text

    private let refusedTexts = [
        "$12.34", "€12.34", "12.34USD", "12.34 USD", "0.5 DASH", "5%",
        "-5", "+5", "(5)", "1e3", "abc", "", "   ",
        // Numerals that are not decimal digits: ten thousand, and a superscript.
        "1\u{4E07}", "12\u{00B2}",
        String(repeating: "9", count: 39),
        String(repeating: "9", count: 160),
    ]

    func testOnlyABareNumberIsAccepted() {
        for digits in [8, 2] {
            for text in refusedTexts {
                XCTAssertNil(
                    SendViewModel.pastedAmountText(from: text, maxFractionDigits: digits),
                    "\(text), \(digits) digits")
            }
            XCTAssertEqual(SendViewModel.pastedAmountText(from: "12.34", maxFractionDigits: digits), "12.34")
        }
    }

    func testARefusedPasteChangesNothing() {
        for model in [addressModel(), fiatModel()] {
            let unit = model.unit
            model.amountText = "0.5"
            model.sendWasHandedOff()

            for text in refusedTexts {
                model.pasteAmount(text)

                XCTAssertEqual(model.amountText, "0.5", "\(text), \(unit)")
                XCTAssertEqual(model.unit, unit, text)
                XCTAssertTrue(model.isSendHandedOff, "\(text), \(unit)")
            }
        }
    }

    // MARK: Too large to send

    func testAnAmountTooLargeToSendCannotContinue() {
        let model = addressModel()
        XCTAssertEqual(model.route, .coreToCore, "precondition")
        model.pasteAmount("1")
        XCTAssertTrue(model.canContinue, "precondition: 1 DASH can continue")

        model.pasteAmount("184467440738.09551616")

        XCTAssertEqual(model.amountText, "184467440738.09551616")
        XCTAssertNil(model.dashDuffsIfRepresentable)
        XCTAssertFalse(model.canContinue)
        XCTAssertEqual(model.amountValidationMessage, String(localized: "The amount is too large to transfer."))
    }

    func testTheLargestAmountThatCanBeSent() {
        let model = addressModel()

        model.pasteAmount("184467440.73709551")

        XCTAssertEqual(model.amountText, "184467440.73709551")
        XCTAssertEqual(model.dashDuffsIfRepresentable, 18_446_744_073_709_551)
        XCTAssertNotEqual(model.amountValidationMessage, String(localized: "The amount is too large to transfer."))
    }

    func testOneDuffMoreIsTooLargeToSend() {
        let model = addressModel()

        model.pasteAmount("184467440.73709552")

        XCTAssertEqual(model.amountText, "184467440.73709552")
        XCTAssertNil(model.dashDuffsIfRepresentable)
        XCTAssertEqual(model.amountValidationMessage, String(localized: "The amount is too large to transfer."))
    }

    // MARK: What an entry ends

    func testOnlyAnAcceptedPasteClearsTheMaxNotice() {
        let model = SendViewModel.makeForPreview(source: .platform)
        model.readPasteboard = { nil }
        model.fillMaxFromWallet()
        let notice = model.shieldedMaxNotice
        XCTAssertNotNil(notice, "precondition: Max left a notice")

        model.pasteAmount("0.5 DASH")
        XCTAssertEqual(model.shieldedMaxNotice, notice)

        model.pasteAmount("0.5")
        XCTAssertNil(model.shieldedMaxNotice)
    }

    #if DASHPAY
    /// The test host has no wallet, so any contact amount is short.
    func testAnAcceptedPasteEndsAHandOff() {
        let model = contactModel()
        model.amountText = "0.5"
        XCTAssertNotNil(model.amountValidationMessage, "precondition: the amount is short")
        model.sendWasHandedOff()
        XCTAssertNil(model.amountValidationMessage, "precondition: a handed-off amount is not judged")

        model.pasteAmount("0.6")

        XCTAssertFalse(model.isSendHandedOff)
        XCTAssertNotNil(model.amountValidationMessage)
    }
    #endif

    // MARK: Busy

    func testNothingIsPastedWhileASendWaits() throws {
        // Notifications an earlier test queued on the main queue are delivered first.
        turnRunLoop()
        let model = SendViewModel()
        var reads = 0
        model.readPasteboard = {
            reads += 1
            return "0.5"
        }

        try SendInFlight.begin()
        turnRunLoop()
        XCTAssertTrue(model.isSendBusy)
        model.pasteAmountFromClipboard()
        XCTAssertEqual(reads, 0, "the pasteboard was read during a send")
        model.pasteAmount("0.5")
        XCTAssertEqual(model.amountText, "0")

        SendInFlight.end()
        turnRunLoop()
        XCTAssertFalse(model.isSendBusy)
        model.pasteAmountFromClipboard()
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(model.amountText, "0.5")
    }

    func testNothingIsPastedWhileAMaxEstimateLoads() {
        let model = addressModel()
        var reads = 0
        model.readPasteboard = {
            reads += 1
            return "0.5"
        }
        model.coreDrainMax.select()
        defer { model.coreDrainMax.clear() }
        XCTAssertTrue(model.isCoreDrainLoading, "precondition: the estimate loads")

        model.pasteAmountFromClipboard()
        model.pasteAmount("0.5")

        XCTAssertEqual(reads, 0, "the pasteboard was read while the estimate loads")
        XCTAssertEqual(model.amountText, "0")
        XCTAssertTrue(model.isCoreShieldedDrain, "the Max selection stays")
    }

    /// iOS can hold the read on its own permission question, and a send can start meanwhile.
    func testASendThatStartsDuringTheReadRefusesThePaste() {
        turnRunLoop()
        let model = SendViewModel()
        model.readPasteboard = {
            do { try SendInFlight.begin() } catch { XCTFail("the send slot was taken: \(error)") }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            return "0.5"
        }

        model.pasteAmountFromClipboard()

        XCTAssertTrue(model.isSendBusy, "precondition: the send started")
        XCTAssertEqual(model.amountText, "0")
    }
}
