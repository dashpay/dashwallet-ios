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

/// What the app says a private contact request costs, and when it says the
/// Shielded balance cannot pay for one.
@MainActor
final class ContactRequestCostTests: XCTestCase {
    private struct NoPrice: Error {}

    /// The types that were priced, in order.
    private var priced: [String] = []

    private func estimate(hasKeyExchange: Bool, fees: [String: UInt64], payment: UInt64? = 0) async -> UInt64? {
        await ContactRequestCost.estimateCredits(
            hasKeyExchange: hasKeyExchange,
            fee: { contractId, type in
                self.priced.append(type)
                XCTAssertEqual(
                    contractId,
                    type == ContactRequestCost.keyExchangeDocumentType
                        ? ContactRequestCost.keyExchangeContractId : DWDashPayIdentityKeys.dashPayContractId)
                guard let fee = fees[type] else { throw NoPrice() }
                return fee
            },
            paymentFee: {
                guard let payment else { throw NoPrice() }
                return payment
            })
    }

    func testTheFirstRequestPaysForTheExchangeToo() async {
        let fees: [String: UInt64] = ["privateContactRequestV2": 70, "keyExchange": 50]
        let first = await estimate(hasKeyExchange: false, fees: fees, payment: 30)
        XCTAssertEqual(first, 90, "One payment holds both, so what it costs itself counts once")
        XCTAssertEqual(priced, ["privateContactRequestV2", "keyExchange"])

        priced = []
        let later = await estimate(hasKeyExchange: true, fees: fees, payment: 30)
        XCTAssertEqual(later, 70)
        XCTAssertEqual(priced, ["privateContactRequestV2"])
    }

    func testAPartWithoutAPriceLeavesNoNumber() async {
        let noExchange = await estimate(hasKeyExchange: false, fees: ["privateContactRequestV2": 70])
        XCTAssertNil(noExchange)
        let nothing = await estimate(hasKeyExchange: true, fees: [:])
        XCTAssertNil(nothing)
        let overflow = await estimate(
            hasKeyExchange: false, fees: ["privateContactRequestV2": .max, "keyExchange": 1])
        XCTAssertNil(overflow)

        let fees: [String: UInt64] = ["privateContactRequestV2": 70, "keyExchange": 50]
        let noPayment = await estimate(hasKeyExchange: false, fees: fees, payment: nil)
        XCTAssertNil(noPayment)
        let paymentAboveItsEntry = await estimate(hasKeyExchange: false, fees: fees, payment: 51)
        XCTAssertNil(paymentAboveItsEntry)
    }

    func testTheCostIsShownAsAnEstimateInWholeDuffs() {
        let text = ContactActionPreview(step: .keyExchange, feeCredits: 123_456_001).cost?.text
        let duffs = UInt64(123_457).formattedDashAmountWithoutCurrencySymbol
        XCTAssertEqual(text?.hasPrefix(TransferCost.marked("\(duffs) DASH", .estimate)), true, text ?? "nil")
        XCTAssertNil(ContactActionPreview(step: .keyExchange).cost?.text)
    }

    func testTheKeyExchangeContractIdIsAnIdentifier() {
        XCTAssertEqual(ContactRequestCost.keyExchangeContractId.count, 32)
        XCTAssertEqual(
            ContactRequestCost.keyExchangeContractId.toBase58String(),
            "8hhcyo8oyfQmKH3qQUn3WojfC3VPBUBeHz7jw4GELHiu")
    }

    private func refusal(
        estimated: UInt64? = 100, balance: dashpay.ShieldedBalanceState = .refreshed(1_000), notes: UInt64? = 400
    ) -> String? {
        ContactRequestCost.refusal(estimatedCredits: estimated, balance: balance, poolNoteCount: notes)
    }

    func testAKnownBalanceBelowTheEstimateRefuses() {
        XCTAssertNil(refusal())
        XCTAssertNil(refusal(balance: .refreshed(100)))
        XCTAssertNotNil(refusal(balance: .refreshed(99)))
        XCTAssertNotNil(refusal(balance: .restored(0)))
        XCTAssertNil(refusal(balance: .unavailable), "The SDK decides about a balance the app does not know")
        XCTAssertNil(refusal(estimated: nil), "Without a price any balance may do")
        XCTAssertNotNil(refusal(estimated: nil, balance: .refreshed(0)))
    }

    func testAPoolWithTooFewNotesRefuses() {
        XCTAssertNil(refusal(notes: 250))
        XCTAssertNil(refusal(notes: nil), "A node decides about a pool the app does not know")
        let text = refusal(notes: 249)
        XCTAssertEqual(text?.contains(ShieldedIdentityFundingReadiness.poolTooSmallMessage(current: 249)), true)
    }

    // MARK: What the sheet shows

    func testAPaidRequestSaysWhatPaysEvenWithoutAPrice() throws {
        let priced = try XCTUnwrap(ContactActionPreview(step: .keyExchange, feeCredits: 207_472_000).cost)
        XCTAssertEqual(priced.text?.hasPrefix("~"), true, "An estimate (ADR-0104)")

        let unpriced = try XCTUnwrap(ContactActionPreview(step: .keyExchange, feeCredits: nil).cost)
        XCTAssertNil(unpriced.text, "No figure is made up")
        XCTAssertEqual(unpriced.source, priced.source)
        XCTAssertFalse(unpriced.source.isEmpty)
    }

    func testOnlyAStepThatPaysHasACost() {
        for step: ContactRequestStep in [.classical, .notAvailable(.contactHasNoKeys)] {
            XCTAssertNil(ContactActionPreview(step: step).cost)
        }
        for step: ContactRequestStep in [.enableDashPay, .addKeyExchangeKeys] {
            XCTAssertNotNil(ContactActionPreview(step: step).cost?.text)
        }
    }
}
