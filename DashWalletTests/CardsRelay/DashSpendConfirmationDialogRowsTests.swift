//
//  DashSpendConfirmationDialogRowsTests.swift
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

@testable import dashpay
import XCTest

/// AC-08, AC-12, AC-17: the Confirm sheet shows the snapshot's price as given, «Premium» for a negative saving and
/// the percentage with up to 2 decimals.
@MainActor
final class DashSpendConfirmationDialogRowsTests: XCTestCase {
    private func dialog(price: Decimal, discount: Decimal, youPay: Decimal,
                        readsAsPremium: Bool = false) -> DashSpendConfirmationDialog {
        DashSpendConfirmationDialog(
            merchantName: "Merchant", merchantIconUrl: "", originalPrice: price, discount: discount, youPay: youPay,
            dashAmount: 25_375_000, quantities: nil, isWaiting: false, readsAsPremium: readsAsPremium,
            onConfirm: {}, onCancel: {})
    }

    func testTheConfirmButtonCountsDownDuringTheOrderWait() {
        var rows = dialog(price: 25, discount: 0, youPay: 25)
        XCTAssertEqual(rows.confirmText, "Confirm")
        XCTAssertTrue(rows.isConfirmEnabled)
        for (seconds, text) in [(10, "Confirm in 10 s"), (1, "Confirm in 1 s")] {
            rows.confirmSecondsLeft = seconds
            XCTAssertEqual(rows.confirmText, text)
            XCTAssertFalse(rows.isConfirmEnabled)
        }
    }

    func testADiscountReadsDiscountWithTwoDecimals() {
        let rows = dialog(price: 40, discount: Decimal(string: "0.0475") ?? 0, youPay: Decimal(string: "38.10") ?? 0)
        XCTAssertEqual(rows.savingsRowTitle, "Discount")
        XCTAssertEqual(rows.savingsRowFigure, "4.75%")
        XCTAssertEqual(rows.formattedYouPay, "$38.10")
    }

    func testAPremiumReadsPremiumWithItsMagnitudeAndThePriceAsGiven() {
        let rows = dialog(price: 10, discount: Decimal(string: "-0.015") ?? 0, youPay: Decimal(string: "10.15") ?? 0,
                          readsAsPremium: true)
        XCTAssertEqual(rows.savingsRowTitle, "Premium")
        XCTAssertEqual(rows.savingsRowFigure, "1.5%")
        XCTAssertEqual(rows.formattedYouPay, "$10.15")
    }

    /// AC-17: a negative saving of CTX or PiggyCards keeps develop's row, «Discount» with a minus sign.
    func testANegativeSavingNotReadAsPremiumKeepsTheDiscountRowWithItsSign() {
        let rows = dialog(price: 10, discount: Decimal(string: "-0.015") ?? 0, youPay: Decimal(string: "10.15") ?? 0)
        XCTAssertEqual(rows.savingsRowTitle, "Discount")
        XCTAssertEqual(rows.savingsRowFigure, "-1.5%")
    }

    func testZeroSavingsReadsZeroPercentDiscountAtFaceValue() {
        let rows = dialog(price: 10, discount: 0, youPay: 10)
        XCTAssertEqual(rows.savingsRowTitle, "Discount")
        XCTAssertEqual(rows.savingsRowFigure, "0%")
        XCTAssertEqual(rows.formattedYouPay, "$10.00")
    }

    /// The sheet writes the price in the snapshot's card currency.
    func testYouPayIsWrittenInTheCardCurrency() {
        let rows = DashSpendConfirmationDialog(
            merchantName: "Merchant", merchantIconUrl: "", originalPrice: 10, discount: Decimal(string: "0.03") ?? 0,
            youPay: Decimal(string: "9.70") ?? 0, currency: "GBP", dashAmount: 19_400_000, quantities: nil,
            isWaiting: false, onConfirm: {}, onCancel: {})
        XCTAssertEqual(rows.formattedYouPay, GiftCardCurrency.string(Decimal(string: "9.70") ?? 0, currency: "GBP"))
        XCTAssertNotEqual(rows.formattedYouPay, GiftCardCurrency.string(Decimal(string: "9.70") ?? 0, currency: "USD"))
    }

    /// The price comes from the snapshot, never recomputed from the face value and the discount: half a cent up.
    func testYouPayIsTheSnapshotPriceNotARecomputation() {
        let rows = dialog(price: 25, discount: Decimal(string: "0.035") ?? 0, youPay: Decimal(string: "24.13") ?? 0)
        XCTAssertEqual(rows.formattedYouPay, "$24.13")
    }

    /// The lines per card value are written in the card currency, the smallest value first.
    func testTheCardLinesAreWrittenInTheCardCurrency() {
        let rows = DashSpendConfirmationDialog(
            merchantName: "Merchant", merchantIconUrl: "", originalPrice: 25, discount: 0, youPay: 25,
            currency: "GBP", dashAmount: 50_000_000, quantities: [50: 1, 5: 2, 20: 1, 10: 3], isWaiting: false,
            onConfirm: {}, onCancel: {})
        let pounds = { GiftCardCurrency.string($0, currency: "GBP") }
        XCTAssertEqual(rows.quantityLines,
                       ["2 x \(pounds(5))", "3 x \(pounds(10))", "1 x \(pounds(20))", "1 x \(pounds(50))"])
    }

    /// The "Price updated" sheet writes the new price in the currency the buyer confirmed it in.
    func testThePriceUpdatedSheetWritesTheNewPriceInTheCardCurrency() {
        let change = GiftCardPaymentGuard.PriceChange(confirmedAmount: 100_000_000, confirmedFiat: 5000,
                                                      requestedAmount: 110_000_000, requestedFiat: 5500,
                                                      needsWarning: true)
        let sheet = DashSpendPriceUpdatedDialog(change: change, currency: "JPY", onPay: {}, onCancel: {})
        XCTAssertEqual(sheet.approximateRequestedFiat, "≈ " + GiftCardCurrency.string(5500, currency: "JPY"))
        XCTAssertNotEqual(sheet.approximateRequestedFiat, "≈ " + GiftCardCurrency.string(5500, currency: "USD"))
    }
}
