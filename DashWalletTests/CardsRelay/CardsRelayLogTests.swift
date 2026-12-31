//
//  CardsRelayLogTests.swift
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

@testable import dashpay
import XCTest

/// The CardsRelay log line (AC-26): an allow-list of fields, and none of the secrets.
/// Expected shape: `CARDSRELAY :: call=<name> network=<name> outcome=<..> key=value ...`.
final class CardsRelayLogTests: XCTestCase {
    private typealias Fixtures = CardsRelayGuideFixtures

    private let orderId = "0b8f4a52-0000-4000-8000-000000000001"
    private let paymentTxId = "aa11paymenttx0000000000000000000000000000000000000000000000beef"
    private let refundTxId = "3f2a00000000000000000000000000000000000000000000000000000000c9d1"
    private let partialTxId = "bb2200000000000000000000000000000000000000000000000000000000cafe"

    private let neverLogged = [
        "HIDDEN-CARD-NUMBER-9911", "HIDDEN-PIN-7342", "HIDDEN-BARCODE-VALUE-4417",
        "https://cards.example.invalid/barcode/hidden.png",
        "https://cards.example.invalid/redeem/hidden", "HIDDEN-CHALLENGE-55", "yRefundAddressHidden1111111111111111",
        "yPartialRefundAddressHidden22222222222", "dash:yPaymentAddressHidden3333333333333?amount=1.2345",
        "reader@example.invalid", "654321", "access-token-hidden", "refresh-token-hidden",
        Fixtures.errorMessageText,
    ]

    private func refund(_ txId: String, address: String) -> CardsRelayRefund {
        CardsRelayRefund(txId: txId, cryptoAmount: CardsRelayAmount(text: "0.4999"), address: address,
                         sentAt: Date(timeIntervalSince1970: 1_764_000_000))
    }

    private func order(id: String? = nil,
                       status: CardsRelayOrderStatus = .rejected,
                       network: CardsRelayOrderNetwork = .core,
                       reason: CardsRelayOrderReason? = nil,
                       refundTx: String? = nil,
                       partialRefundTx: String? = nil,
                       withRefunds: Bool = true) -> CardsRelayOrder {
        let card = CardsRelayCard(redeemType: .url, number: "HIDDEN-CARD-NUMBER-9911", pin: "HIDDEN-PIN-7342",
                                  barcodeValue: "HIDDEN-BARCODE-VALUE-4417", barcodeFormat: .code128,
                                  barcodeURL: "https://cards.example.invalid/barcode/hidden.png",
                                  redeemURL: "https://cards.example.invalid/redeem/hidden",
                                  redeemURLChallenge: "HIDDEN-CHALLENGE-55")
        let partialDetails = refund(partialRefundTx ?? partialTxId, address: "yPartialRefundAddressHidden22222222222")
        return CardsRelayOrder(
            id: id ?? orderId, status: status, network: network, reason: reason,
            paymentCryptoAmount: CardsRelayAmount(text: "1.2345"), paymentCryptoCurrency: "DASH",
            paymentFiatAmount: CardsRelayAmount(text: "47.50"), paymentFiatCurrency: "USD",
            rate: CardsRelayAmount(text: "38.4615"), percentDiscount: CardsRelayAmount(text: "5.0"),
            savingsBasisPoints: nil,
            paymentURI: "dash:yPaymentAddressHidden3333333333333?amount=1.2345", shieldedPaymentURI: nil,
            expiresAt: Date(timeIntervalSince1970: 1_764_000_000),
            refundAddress: "yRefundAddressHidden1111111111111111", cards: [card],
            refund: withRefunds ? refund(refundTx ?? refundTxId, address: "yRefundAddressHidden1111111111111111") : nil,
            partialRefund: withRefunds
                ? CardsRelayPartialRefund(cardsRefunded: 1, status: .refunded, details: partialDetails)
                : nil)
    }

    private func decodedOrder(_ json: String) throws -> CardsRelayOrder {
        try JSONDecoder().decode(CardsRelayOrder.self, from: Data(json.utf8))
    }

    private func assertNoSecrets(_ line: String, file: StaticString = #filePath, line number: UInt = #line) {
        for value in neverLogged {
            XCTAssertFalse(line.contains(value), "line leaks \(value)", file: file, line: number)
        }
    }

    // MARK: - Orders

    func testOrderLineHasAllowedFieldsAndNoCardSecretsOrAddresses() {
        let line = CardsRelayLog.line(call: .order, network: .mainnet,
                                      outcome: .order(order(reason: .refunded)), paymentTxId: paymentTxId)
        XCTAssertTrue(line.contains("call=order"), line)
        XCTAssertTrue(line.contains("network=mainnet"), line)
        XCTAssertTrue(line.contains("outcome=success"), line)
        XCTAssertTrue(line.contains("order=\(orderId)"), line)
        XCTAssertTrue(line.contains("status=rejected"), line)
        XCTAssertTrue(line.contains("reason=refunded"), line)
        XCTAssertTrue(line.contains("paymentTx=\(paymentTxId)"), line)
        XCTAssertTrue(line.contains("refundTx=\(refundTxId)"), line)
        XCTAssertTrue(line.contains("partialRefundTx=\(partialTxId)"), line)
        assertNoSecrets(line)
    }

    func testOrderWithoutRefundsCarriesNoRefundTxFields() {
        let line = CardsRelayLog.line(call: .placeOrder, network: .testnet,
                                      outcome: .order(order(status: .unpaid, withRefunds: false)))
        XCTAssertTrue(line.contains("call=placeOrder"), line)
        XCTAssertTrue(line.contains("network=testnet"), line)
        XCTAssertTrue(line.contains("status=unpaid"), line)
        XCTAssertFalse(line.contains("refundTx="), line)
        XCTAssertFalse(line.contains("partialRefundTx="), line)
        XCTAssertFalse(line.contains("reason="), line)
        XCTAssertFalse(line.contains("paymentTx="), line)
        assertNoSecrets(line)
    }

    func testDecodedUrlCardOrderLeaksNothing() throws {
        let decoded = try decodedOrder(Fixtures.fulfilledUrlCard)
        let line = CardsRelayLog.line(call: .order, network: .mainnet, outcome: .order(decoded))
        XCTAssertTrue(line.contains("status=fulfilled"), line)
        for leak in ["FAKE-URL-5555", "https://cards.example.invalid/redeem/fake", "FAKECHAL",
                     "yFakeAddressFixture000000000000000000", "dash:yFake"] {
            XCTAssertFalse(line.contains(leak), "line leaks \(leak)")
        }
    }

    func testDecodedBarcodeCardOrdersLeakNoBarcodeValue() throws {
        for body in [Fixtures.fulfilledBarcodeCard, Fixtures.fulfilledBarcodeValueWithoutFormatCard] {
            let decoded = try decodedOrder(body)
            let line = CardsRelayLog.line(call: .order, network: .mainnet, outcome: .order(decoded))
            XCTAssertTrue(line.contains("status=fulfilled"), line)
            for leak in ["4000123456789012", "4000123456780019", "TEST-7C2E-5B10-A3F9", "TEST-1D4F-8E27-B6C0",
                         "code128"] {
                XCTAssertFalse(line.contains(leak), "line leaks \(leak): \(line)")
            }
        }
    }

    func testRefundAndPartialRefundTxidsPresentAddressesAbsent() throws {
        let refunded = try decodedOrder(Fixtures.rejectedRefunded)
        let refundLine = CardsRelayLog.line(call: .order, network: .mainnet, outcome: .order(refunded))
        XCTAssertTrue(refundLine.contains("refundTx=\(refundTxId)"), refundLine)
        XCTAssertTrue(refundLine.contains("reason=refunded"), refundLine)
        XCTAssertFalse(refundLine.contains("yFakeRefundAddress0000000000000000000"), refundLine)
        XCTAssertFalse(refundLine.contains("yFakeAddressFixture000000000000000000"), refundLine)

        let partial = try decodedOrder(Fixtures.partialRefundRefunded)
        let partialLine = CardsRelayLog.line(call: .order, network: .mainnet, outcome: .order(partial))
        XCTAssertTrue(partialLine.contains("partialRefundTx=\(refundTxId)"), partialLine)
        XCTAssertFalse(partialLine.contains("yFakeRefundAddress0000000000000000000"), partialLine)
        XCTAssertFalse(partialLine.contains("TEST-6A3A-36D8-F87E"), partialLine)
    }

    /// ADR-0082: a server status string becomes an allowlisted class; the model keeps the text, the line does not.
    func testUnrecognisedStatusAndReasonAreLoggedAsAFixedClass() {
        let line = CardsRelayLog.line(
            call: .order, network: .mainnet,
            outcome: .order(order(status: .unrecognised("on_hold"),
                                  reason: .unrecognised("SUPPLIER_ON_STRIKE"), withRefunds: false)))
        XCTAssertTrue(line.contains("status=unrecognised"), line)
        XCTAssertTrue(line.contains("reason=unrecognised"), line)
        XCTAssertFalse(line.contains("on_hold") || line.contains("SUPPLIER_ON_STRIKE"), line)
    }

    // MARK: - The payment network

    func testAnOrderLineNamesThePaymentNetworkOfTheAnswerRightAfterItsStatus() {
        let names: [(CardsRelayOrderNetwork, String)] = [
            (.core, "core"), (.shielded, "shielded"), (.notNamed, "notNamed"), (.unrecognised, "unrecognised"),
        ]
        let calls: [(CardsRelayLog.Call, String)] = [
            (.placeOrder, "placeOrder"), (.order, "order"), (.orderByTransaction, "orderByTransaction"),
        ]
        for (network, name) in names {
            for (call, callName) in calls {
                let read = order(status: .rejected, network: network, reason: .quoteExpired, withRefunds: false)
                XCTAssertEqual(
                    CardsRelayLog.line(call: call, network: .testnet, outcome: .order(read), paymentNetwork: .shielded),
                    "call=\(callName) network=testnet outcome=success order=\(orderId) status=rejected "
                        + "paymentNetwork=\(name) reason=quoteExpired")
            }
        }
    }

    func testAFailedShieldedPlacementNamesItsPaymentNetworkAndACoreOneStaysAsItWas() {
        let rows: [(CardsRelayLog.Outcome, String)] = [
            (.failure(.shieldedPaymentsUnavailable(.notForThisApp), code: "VALIDATION_ERROR", messageLength: 38),
             "outcome=shieldedPaymentsUnavailable kind=refusal code=VALIDATION_ERROR messageLength=38"),
            (.failure(.shieldedPaymentsUnavailable(.noDashPayment), code: "CRYPTO_UNAVAILABLE", messageLength: nil),
             "outcome=shieldedPaymentsUnavailable kind=refusal code=CRYPTO_UNAVAILABLE"),
            (.failure(.invalidInput(inputs: ["refundAddress"]), code: nil, messageLength: nil),
             "outcome=invalidInput kind=refusal inputs=refundAddress"),
            (.failure(.orderMayExist(after: .connectionFailed), code: nil, messageLength: nil),
             "outcome=connectionFailed kind=temporary mayExist=true"),
        ]
        for (outcome, text) in rows {
            func line(_ asked: CardsRelayPaymentNetwork?) -> String {
                CardsRelayLog.line(call: .placeOrder, network: .testnet, outcome: outcome, paymentNetwork: asked)
            }
            XCTAssertEqual(line(.shielded), "call=placeOrder network=testnet \(text) paymentNetwork=shielded")
            XCTAssertEqual(line(.core), "call=placeOrder network=testnet \(text)")
            XCTAssertEqual(line(nil), "call=placeOrder network=testnet \(text)")
        }
    }

    func testACancelledCallNamesNoPaymentNetwork() {
        XCTAssertEqual(CardsRelayLog.line(call: .placeOrder, network: .testnet, outcome: .cancelled,
                                          paymentNetwork: .shielded),
                       "call=placeOrder network=testnet outcome=cancelled")
    }

    // MARK: - Errors

    func testAmountBelowLimitLogsCodeMessageLengthAndInputNameOnly() {
        let error = CardsRelayError.amountBelowLimit(inputs: ["fiatAmount"], min: CardsRelayAmount(text: "5.00"),
                                                     max: CardsRelayAmount(text: "200.00"))
        let line = CardsRelayLog.line(
            call: .placeOrder, network: .mainnet,
            outcome: .failure(error, code: "AMOUNT_BELOW_LIMIT",
                              messageLength: Fixtures.errorMessageText.count))
        XCTAssertTrue(line.contains("call=placeOrder"), line)
        XCTAssertTrue(line.contains("outcome=amountBelowLimit"), line)
        XCTAssertTrue(line.contains("kind=refusal"), line)
        XCTAssertTrue(line.contains("code=AMOUNT_BELOW_LIMIT"), line)
        XCTAssertTrue(line.contains("messageLength=\(Fixtures.errorMessageText.count)"), line)
        XCTAssertTrue(line.contains("inputs=fiatAmount"), line)
        for leak in ["5.00", "200.00", "Fixture", "refusal text", "7f3a"] {
            XCTAssertFalse(line.contains(leak), "line leaks \(leak)")
        }
    }

    func testWrappedFailureLogsTheWrappedCaseKindAndTheMayExistMark() {
        let error = CardsRelayError.orderMayExist(after: .orderRefused)
        let line = CardsRelayLog.line(call: .placeOrder, network: .mainnet,
                                      outcome: .failure(error, code: "ORDER_REFUSED",
                                                        messageLength: Fixtures.errorMessageText.count))
        XCTAssertTrue(line.contains("call=placeOrder"), line)
        XCTAssertTrue(line.contains("outcome=orderRefused"), line)
        XCTAssertTrue(line.contains("kind=refusal"), line)
        XCTAssertTrue(line.contains("mayExist=true"), line)
        XCTAssertTrue(line.contains("code=ORDER_REFUSED"), line)
        XCTAssertTrue(line.contains("messageLength=\(Fixtures.errorMessageText.count)"), line)
        XCTAssertFalse(line.contains("outcome=orderMayExist"), line)
        XCTAssertFalse(line.contains("Fixture"), line)
    }

    func testWrappedFailureKeepsTheInputNamesOfTheWrappedFailure() {
        let error = CardsRelayError.orderMayExist(after: .invalidInput(inputs: ["fiatAmount"]))
        let line = CardsRelayLog.line(call: .placeOrder, network: .mainnet,
                                      outcome: .failure(error, code: nil, messageLength: nil))
        XCTAssertTrue(line.contains("outcome=invalidInput"), line)
        XCTAssertTrue(line.contains("inputs=fiatAmount"), line)
        XCTAssertTrue(line.contains("mayExist=true"), line)
    }

    func testUnwrappedFailureHasNoMayExistMark() {
        let line = CardsRelayLog.line(call: .placeOrder, network: .mainnet,
                                      outcome: .failure(.orderRefused, code: "ORDER_REFUSED", messageLength: nil))
        XCTAssertFalse(line.contains("mayExist"), line)
    }

    func testVerifyLoginCodeFailureHasNoEmailAndNoCode() {
        let error = CardsRelayError.codeInvalid(attemptsLeft: 2)
        let line = CardsRelayLog.line(call: .verifyLoginCode, network: .mainnet,
                                      outcome: .failure(error, code: "CODE_INVALID", messageLength: 25))
        XCTAssertTrue(line.contains("call=verifyLoginCode"), line)
        XCTAssertTrue(line.contains("outcome=codeInvalid"), line)
        XCTAssertTrue(line.contains("code=CODE_INVALID"), line)
        XCTAssertFalse(line.contains("reader@example.invalid"), line)
        XCTAssertFalse(line.contains("654321"), line)
    }

    func testErrorWithoutBodyLogsOutcomeAndKindWithoutCodeOrLength() {
        let line = CardsRelayLog.line(call: .order, network: .devnet,
                                      outcome: .failure(.serviceUnavailable, code: nil, messageLength: nil))
        XCTAssertTrue(line.contains("network=devnet"), line)
        XCTAssertTrue(line.contains("outcome=serviceUnavailable"), line)
        XCTAssertTrue(line.contains("kind=temporary"), line)
        XCTAssertFalse(line.contains("code="), line)
        XCTAssertFalse(line.contains("messageLength="), line)
    }

    // MARK: - Other outcomes

    func testMerchantAndVoidOutcomesCarryNoPayload() {
        let merchantLine = CardsRelayLog.line(call: .merchant, network: .mainnet, outcome: .completed)
        XCTAssertTrue(merchantLine.contains("call=merchant"), merchantLine)
        XCTAssertTrue(merchantLine.contains("outcome=success"), merchantLine)

        let doneLine = CardsRelayLog.line(call: .sendLoginCode, network: .mainnet, outcome: .completed)
        XCTAssertTrue(doneLine.contains("call=sendLoginCode"), doneLine)
        XCTAssertTrue(doneLine.contains("outcome=success"), doneLine)
        assertNoSecrets(doneLine)
    }

    // MARK: - One sanitizer for every free value (T16, AC-26)

    private let placeholder = "<unreadable>"
    private var hostileValues: [String] {
        ["bad\nvalue", "carriage\rreturn", "has space", "semi;colon", "emoji-\u{1F600}",
         String(repeating: "a", count: 129), String(repeating: "b", count: 500)]
    }

    /// An error code is written only when it reads as one: an address or a key passes `clean` but not this.
    func testOnlyACodeShapedErrorCodeIsWritten() {
        for code in ["SOME_NEW_CODE", "A1_B2", "A", "E" + String(repeating: "R", count: 47)] {
            XCTAssertEqual(CardsRelayLog.cleanCode(code), code, "a code of its form is written whole")
        }
        for hostile in ["ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLr", "0b8f4a52-0000-4000-8000-000000000001", "code.1", "", "some_code", "1CODE", "Mixed_Case",
                        String(repeating: "A", count: 49)] {
            XCTAssertEqual(CardsRelayLog.cleanCode(hostile), placeholder)
            XCTAssertEqual(CardsRelayError.unrecognised(code: hostile, httpStatus: 422, inputs: []).wireCode,
                           placeholder)
            let line = CardsRelayLog.line(call: .placeOrder, network: .testnet,
                                          outcome: .failure(.orderRefused, code: hostile, messageLength: nil))
            XCTAssertTrue(line.contains("code=\(placeholder)"), line)
        }
    }

    /// A value `clean` would let through is not written where only a txid or a field name belongs.
    func testAnAddressShapedTxIdOrFieldNameIsNotWritten() {
        let address = "ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLr"
        let line = CardsRelayLog.line(call: .order, network: .testnet,
                                      outcome: .order(order(refundTx: address, partialRefundTx: address)))
        XCTAssertTrue(line.contains("refundTx=\(placeholder)"), line)
        XCTAssertTrue(line.contains("partialRefundTx=\(placeholder)"), line)
        let refused = CardsRelayLog.line(
            call: .placeOrder, network: .testnet,
            outcome: .failure(.invalidInput(inputs: [address, "Idempotency-Key"]), code: nil, messageLength: nil))
        XCTAssertTrue(refused.contains("inputs=\(placeholder),Idempotency-Key"), refused)
    }

    func testFreeValuesOfAnOrderPassTheSanitizer() {
        for hostile in hostileValues {
            let line = CardsRelayLog.line(
                call: .order, network: .mainnet,
                outcome: .order(order(id: hostile, status: .unrecognised(hostile),
                                      reason: .unrecognised(hostile), refundTx: hostile,
                                      partialRefundTx: hostile)))
            XCTAssertTrue(line.contains("order=\(placeholder)"), line)
            XCTAssertTrue(line.contains("status=unrecognised"), line)
            XCTAssertTrue(line.contains("reason=unrecognised"), line)
            XCTAssertTrue(line.contains("refundTx=\(placeholder)"), line)
            XCTAssertTrue(line.contains("partialRefundTx=\(placeholder)"), line)
            XCTAssertFalse(line.contains("\n") || line.contains("\r"), "the line spans several lines")
            XCTAssertFalse(line.contains("bbbbbbbbbb") || line.contains("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"), line)
            XCTAssertFalse(line.contains("semi;colon") || line.contains("has space"), line)
        }
    }

    func testFreeValuesOfAFailurePassTheSanitizer() {
        for hostile in hostileValues {
            let line = CardsRelayLog.line(
                call: .placeOrder, network: .mainnet,
                outcome: .failure(.invalidInput(inputs: [hostile, "refundAddress"]), code: hostile,
                                  messageLength: 12))
            XCTAssertTrue(line.contains("code=\(placeholder)"), line)
            XCTAssertTrue(line.contains("inputs=\(placeholder),refundAddress"), line)
            XCTAssertTrue(line.contains("messageLength=12"), line)
            XCTAssertFalse(line.contains("\n") || line.contains("\r"), "the line spans several lines")
            XCTAssertFalse(line.contains("bbbbbbbbbb") || line.contains("semi;colon"), line)
        }
    }

    func testSanitizerKeepsAllowedCharactersAndSixtyFourCharacters() {
        let allowed = "Az09.:-_" + String(repeating: "x", count: 56)
        XCTAssertEqual(allowed.count, 64)
        let line = CardsRelayLog.line(call: .order, network: .mainnet,
                                      outcome: .failure(.orderNotFound, code: nil, messageLength: nil),
                                      requestedId: allowed)
        XCTAssertTrue(line.contains("order=\(allowed)"), line)
        XCTAssertFalse(line.contains(placeholder), line)
    }

    // MARK: - A code and an input name are written only in their own form (review T4, AC-26)

    /// Shaped like a Dash address, a transaction id, a login code: none is a code or an input name.
    private var valueShapedServerTexts: [String] {
        ["yTfakeAddressFixture000000000000AB", String(repeating: "ab", count: 32),
         String(repeating: "AB", count: 32), "123456", "0x1F"]
    }

    func testACodeIsWrittenOnlyInTheFormOfACode() {
        let notCodes = ["lower_case", "MIXED_case", "HAS-DASH", "_LEADING", String(repeating: "A", count: 49)]
        for code in valueShapedServerTexts + notCodes {
            let line = CardsRelayLog.line(call: .placeOrder, network: .testnet,
                                          outcome: .failure(.orderRefused, code: code, messageLength: nil))
            XCTAssertTrue(line.contains("code=\(placeholder)"), line)
        }
        for code in ["ORDER_REFUSED", "A", "RATE_LIMITED_2", String(repeating: "A", count: 48)] {
            let line = CardsRelayLog.line(call: .placeOrder, network: .testnet,
                                          outcome: .failure(.orderRefused, code: code, messageLength: nil))
            XCTAssertTrue(line.contains("code=\(code)"), line)
        }
    }

    func testAnInputNameIsWrittenOnlyInTheFormOfAFieldName() {
        for name in valueShapedServerTexts + ["9field", ".field", "has:colon", String(repeating: "a", count: 33)] {
            let line = CardsRelayLog.line(call: .placeOrder, network: .testnet,
                                          outcome: .failure(.invalidInput(inputs: [name]), code: nil,
                                                            messageLength: nil))
            XCTAssertTrue(line.contains("inputs=\(placeholder)"), line)
        }
        for name in ["email", "fiatAmount", "Idempotency-Key", "items.0.denomination", "refund_address",
                     String(repeating: "a", count: 32)] {
            let line = CardsRelayLog.line(call: .placeOrder, network: .testnet,
                                          outcome: .failure(.invalidInput(inputs: [name]), code: nil,
                                                            messageLength: nil))
            XCTAssertTrue(line.contains("inputs=\(name)"), line)
        }
    }

    // MARK: - Every id the client accepts reaches the line (T42, AC-26)

    func testAnIdOfOneHundredTwentyEightCharactersIsLoggedAsItIs() {
        let id = "Az09-_" + String(repeating: "x", count: 122)
        XCTAssertEqual(id.count, 128)
        for call in [CardsRelayLog.Call.order, .merchant] {
            let line = CardsRelayLog.line(call: call, network: .testnet,
                                          outcome: .failure(.orderNotFound, code: nil, messageLength: nil),
                                          requestedId: id)
            XCTAssertTrue(line.hasSuffix("=\(id)"), line)
            XCTAssertFalse(line.contains(placeholder), line)
        }
    }

    func testAnIdOfOneHundredTwentyNineCharactersIsUnreadable() {
        let line = CardsRelayLog.line(call: .order, network: .testnet,
                                      outcome: .failure(.orderNotFound, code: nil, messageLength: nil),
                                      requestedId: String(repeating: "x", count: 129))
        XCTAssertTrue(line.hasSuffix("=\(placeholder)"), line)
    }

    // MARK: - signOut (T37)

    func testSignOutLineHasCallNetworkAndOutcomeOnly() {
        let line = CardsRelayLog.line(call: .signOut, network: .mainnet, outcome: .completed)
        XCTAssertEqual(line, "call=signOut network=mainnet outcome=success")
        assertNoSecrets(line)
    }

    func testSignOutStoreFailureLineNamesTheOutcomeAndLeaksNothing() {
        let line = CardsRelayLog.line(call: .signOut, network: .testnet,
                                      outcome: .failure(.sessionStoreFailed, code: nil, messageLength: nil))
        XCTAssertTrue(line.contains("call=signOut"), line)
        XCTAssertTrue(line.contains("network=testnet"), line)
        XCTAssertTrue(line.contains("outcome=sessionStoreFailed"), line)
        assertNoSecrets(line)
    }

    // MARK: - checkSession

    func testCheckSessionLineHasCallNetworkAndOutcomeOnly() {
        let line = CardsRelayLog.line(call: .checkSession, network: .testnet, outcome: .completed)
        XCTAssertEqual(line, "call=checkSession network=testnet outcome=success")
        assertNoSecrets(line)
    }

    func testCheckSessionFailureLineNamesTheOutcomeAndLeaksNothing() {
        let line = CardsRelayLog.line(call: .checkSession, network: .testnet,
                                      outcome: .failure(.renewalAbandoned, code: nil, messageLength: nil))
        XCTAssertTrue(line.contains("call=checkSession"), line)
        XCTAssertTrue(line.contains("outcome=renewalAbandoned"), line)
        assertNoSecrets(line)
    }

}
