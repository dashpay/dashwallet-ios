//
//  InstalledNavigationBarHitTests.swift
//  DashWalletTests
//
//  A bar installed with `installNavigationBar` must take the touches on it,
//  even where the screen's content reaches under it.
//

import UIKit
import XCTest
@testable import dashpay

@MainActor
final class InstalledNavigationBarHitTests: XCTestCase {

    func testCoinbaseFeeInfoCloseButtonTakesTheTap() throws {
        let controller = BasicInfoController()
        controller.icon = "coinbase.fee.info"
        controller.headerText = "Fee"
        controller.descriptionText = "Fee description"
        controller.actionButtonText = ""

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = BaseNavigationController(rootViewController: controller)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()

        let bar = try XCTUnwrap(controller.view.subviews.first { $0.layer.zPosition == 1 })
        XCTAssertGreaterThan(bar.bounds.height, 0)

        // The trailing Close circle, inside the bar's 20pt edge padding.
        let point = bar.convert(CGPoint(x: bar.bounds.maxX - 37, y: bar.bounds.midY), to: controller.view)
        let hit = try XCTUnwrap(controller.view.hitTest(point, with: nil))

        XCTAssertTrue(hit.isDescendant(of: bar), "The tap went to \(type(of: hit)), not the bar")
    }
}
