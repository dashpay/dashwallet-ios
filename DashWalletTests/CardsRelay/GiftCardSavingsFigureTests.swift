//
//  GiftCardSavingsFigureTests.swift
//  DashWalletTests
//
//  AC-04: a premium is never shown as a saving. `GiftCardSavingsFigure` is the one place that
//  decides the sign, the text and the visibility of a savings figure from signed basis points
//  (positive = discount, negative = premium over face value). A discount reads exactly as the
//  provider rows read it today (`PercentageFormatter`, «-10%», «-0.5%»), not as the list's «~N%».
//

import XCTest
@testable import dashpay

final class GiftCardSavingsFigureTests: XCTestCase {

    // MARK: - Discount

    func testDiscountOfTenPercentReadsMinusTen() {
        let figure = GiftCardSavingsFigure(basisPoints: 1000)
        XCTAssertEqual(figure.text, "-10%")
    }

    func testFractionalDiscountIsFormattedAsToday() {
        XCTAssertEqual(GiftCardSavingsFigure(basisPoints: 50).text, "-0.5%")
        XCTAssertEqual(GiftCardSavingsFigure(basisPoints: 1350).text, "-13.5%")
        XCTAssertEqual(GiftCardSavingsFigure(basisPoints: 920).text, "-9.2%")
    }

    func testDiscountTextEqualsTodaysProviderRowFormatting() {
        for bps in [1, 50, 150, 400, 920, 1000, 1350, 2500] {
            XCTAssertEqual(GiftCardSavingsFigure(basisPoints: bps).text,
                           PercentageFormatter.format(basisPoints: bps, includeSign: true),
                           "bps \(bps)")
        }
    }

    func testDiscountIsNotRoundedLikeTheList() {
        // The list label rounds to «~N%»; the details keep today's one-decimal text.
        XCTAssertEqual(GiftCardSavingsFigure(basisPoints: 150).text, "-1.5%")
    }

    // MARK: - Premium

    func testPremiumReadsPlus() {
        let figure = GiftCardSavingsFigure(basisPoints: -920)
        XCTAssertEqual(figure.text, "+9.2%")
    }

    func testWholePremiumHasNoDecimals() {
        let figure = GiftCardSavingsFigure(basisPoints: -1000)
        XCTAssertEqual(figure.text, "+10%")
    }

    func testPremiumIsNeverShownWithAMinusSign() {
        for bps in [-1, -50, -920, -1000, -2500] {
            let text = GiftCardSavingsFigure(basisPoints: bps).text
            XCTAssertNotNil(text, "bps \(bps)")
            XCTAssertTrue(text?.hasPrefix("+") ?? false, "bps \(bps): \(text ?? "nil")")
            XCTAssertFalse(text?.contains("-") ?? true, "bps \(bps): \(text ?? "nil")")
        }
    }

    /// The value comes from the explore database unchecked: the extremes format without trapping.
    func testExtremeStoredValuesDoNotTrap() {
        XCTAssertTrue(GiftCardSavingsFigure(basisPoints: Int.min).text?.hasPrefix("+") ?? false)
        XCTAssertTrue(GiftCardSavingsFigure(basisPoints: Int.max).text?.hasPrefix("-") ?? false)
    }

    // MARK: - Zero

    func testZeroShowsNoFigure() {
        let figure = GiftCardSavingsFigure(basisPoints: 0)
        XCTAssertNil(figure.text)
        XCTAssertFalse(figure.isVisible)
    }

    func testNonZeroFiguresAreVisible() {
        XCTAssertTrue(GiftCardSavingsFigure(basisPoints: 1000).isVisible)
        XCTAssertTrue(GiftCardSavingsFigure(basisPoints: -920).isVisible)
    }
}
