//
//  ConfirmPaymentModelTests.swift
//  DashWalletTests
//
//  The confirm button's published state, as `ConfirmPaymentSheet` renders it:
//  the "Sending…" / "Paying…" cycle and its reset when sending is re-enabled.
//  The cycle is stepped by hand; only the double-start check runs the timer.
//

import Combine
import XCTest
@testable import dashpay

@MainActor
final class ConfirmPaymentModelTests: XCTestCase {

    func testSendingCycleAndReenable() {
        let controller = ConfirmPaymentViewController(
            dataSource: FakeConfirmDataSource(hasCommonName: false), fiatCurrency: "USD")
        let model = controller.model
        XCTAssertEqual(model.actionButtonTitle, "Confirm")

        controller.isSendingEnabled = false
        model.confirmPayment()
        XCTAssertFalse(model.isSendingEnabled)
        XCTAssertTrue(controller.isModalInPresentation)

        var titles = [model.actionButtonTitle]
        for _ in 0..<4 {
            model.advanceSendingAnimation()
            titles.append(model.actionButtonTitle)
        }
        XCTAssertEqual(titles, ["Sending", "Sending.", "Sending..", "Sending...", "Sending"])

        model.advanceSendingAnimation()
        XCTAssertEqual(model.period, 1)

        controller.isSendingEnabled = true
        XCTAssertTrue(model.isSendingEnabled)
        XCTAssertFalse(controller.isModalInPresentation)
        XCTAssertEqual(model.period, 0)
        XCTAssertEqual(model.actionButtonTitle, "Confirm")
    }

    func testPayingCycleForNamedMerchant() {
        let model = ConfirmPaymentModel(
            dataSource: FakeConfirmDataSource(hasCommonName: true), fiatCurrency: "USD")

        model.confirmPayment()
        var titles = [model.actionButtonTitle]
        for _ in 0..<3 {
            model.advanceSendingAnimation()
            titles.append(model.actionButtonTitle)
        }
        XCTAssertEqual(titles, ["Paying", "Paying.", "Paying..", "Paying..."])

        model.stopPayment()
        XCTAssertEqual(model.actionButtonTitle, "Confirm")
    }

    /// Starting twice — the Uphold flow's Confirm tap, then its commit — must
    /// not leave a second animation running alongside the first.
    func testConfirmPaymentTwiceStillStops() {
        let model = ConfirmPaymentModel(
            dataSource: FakeConfirmDataSource(hasCommonName: false), fiatCurrency: "USD")

        model.confirmPayment()
        model.confirmPayment()
        model.stopPayment()

        let stepped = expectation(description: "no timer advances the period")
        stepped.isInverted = true
        let observer = model.$period.dropFirst().sink { _ in stepped.fulfill() }
        wait(for: [stepped], timeout: 1.2)
        observer.cancel()
        XCTAssertEqual(model.period, 0)
    }
}

private final class FakeConfirmDataSource: NSObject, ConfirmPaymentDataSource {
    let hasCommonName: Bool
    let amountToDisplay: UInt64 = 100_000
    var nameInfo: DWTitleDetailItem? { nil }
    var generalInfo: DWTitleDetailItem? { nil }

    init(hasCommonName: Bool) {
        self.hasCommonName = hasCommonName
    }

    func address(with font: UIFont, tintColor: UIColor) -> DWTitleDetailItem? { nil }
    func fee(with font: UIFont, tintColor: UIColor) -> DWTitleDetailItem? { nil }

    func total(with font: UIFont, tintColor: UIColor) -> DWTitleDetailItem {
        DWTitleDetailCellModel(style: .default, plainLeftAlignedDetail: "0.001")
    }
}
