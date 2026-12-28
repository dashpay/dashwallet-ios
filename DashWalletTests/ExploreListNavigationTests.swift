//
//  ExploreListNavigationTests.swift
//  DashWalletTests
//
//  The Explore lists draw DashUIKit's bar in place of the system one. The
//  navigation controller asks whether to hide its bar before the list's view
//  loads, and the bar's leading control follows how the list was shown:
//  back and pop when pushed, close and dismiss when it is a modal root.
//  None of these tests load a list's view. A details screen's "Show all
//  locations" hands its opener's handlers on.
//

import UIKit
import SwiftUI
import XCTest
@testable import dashpay

@MainActor
final class ExploreListNavigationTests: XCTestCase {

    // MARK: - System bar policy before the view loads

    func testUnloadedAtmListHidesTheSystemBar() {
        let atmList = AtmListViewController()

        XCTAssertFalse(atmList.isViewLoaded)
        XCTAssertTrue(atmList.isNavigationBarHidden)
        XCTAssertTrue(atmList.isBackButtonHidden)
    }

    func testMerchantListWithoutConfigurationKeepsTheSystemBar() {
        let merchantList = MerchantListViewController()

        XCTAssertFalse(merchantList.isNavigationBarHidden)
        XCTAssertFalse(merchantList.isBackButtonHidden)
    }

    func testConfiguredMerchantListHidesTheSystemBar() {
        let merchantList = MerchantListViewController()
        merchantList.customNavBar = .init(title: "Where to Spend", leading: .close, onBack: { }, onInfo: nil)

        XCTAssertFalse(merchantList.isViewLoaded)
        XCTAssertTrue(merchantList.isNavigationBarHidden)
        XCTAssertTrue(merchantList.isBackButtonHidden)
    }

    // MARK: - Leading control

    func testPushedAtmListShowsBack() {
        let navigationController = UINavigationController(rootViewController: UIViewController())
        let atmList = AtmListViewController()
        navigationController.pushViewController(atmList, animated: false)

        XCTAssertEqual(atmList.defaultCustomNavBarLeading, .back)
    }

    func testModalRootAtmListShowsClose() {
        let atmList = AtmListViewController()
        let navigationController = PresentedNavigationController(rootViewController: atmList)
        navigationController.presenter = UIViewController()

        XCTAssertEqual(atmList.defaultCustomNavBarLeading, .close)
    }

    func testRootOfAnUnpresentedStackShowsBack() {
        let atmList = AtmListViewController()
        _ = UINavigationController(rootViewController: atmList)

        XCTAssertEqual(atmList.defaultCustomNavBarLeading, .back)
    }

    // MARK: - Back action

    func testBackFromAPushedListPops() {
        let navigationController = SpyNavigationController(rootViewController: UIViewController())
        let atmList = SpyAtmListViewController()
        navigationController.pushViewController(atmList, animated: false)

        atmList.closeOrPop()

        XCTAssertEqual(navigationController.popCount, 1)
        XCTAssertEqual(atmList.dismissCount, 0)
    }

    func testCloseFromAModalRootDismisses() {
        let atmList = SpyAtmListViewController()
        let navigationController = SpyNavigationController(rootViewController: atmList)

        atmList.closeOrPop()

        XCTAssertEqual(navigationController.popCount, 0)
        XCTAssertEqual(atmList.dismissCount, 1)
    }

    func testCloseWithoutANavigationControllerDismisses() {
        let atmList = SpyAtmListViewController()

        atmList.closeOrPop()

        XCTAssertEqual(atmList.dismissCount, 1)
    }

    // MARK: - DashSpend sign-in

    private func giftCardPlace() -> ExplorePointOfUse {
        let merchant = ExplorePointOfUse.Merchant(merchantId: "1", paymentMethod: .giftCard, type: .physical, deeplink: nil,
                                                  savingsBasisPoints: 0, denominationsType: nil, redeemType: nil)
        return ExplorePointOfUse(id: 1, name: "Place", category: .merchant(merchant), active: true, city: nil,
                                 territory: nil, address1: nil, address2: nil, address3: nil, address4: nil,
                                 latitude: nil, longitude: nil, website: nil, phone: nil, logoLocation: nil,
                                 coverImage: nil, source: nil)
    }

    /// Details A -> all locations -> details B, with `signInSteps` sign-in screens over B.
    private func stackSigningInFromB(signInSteps: Int) -> (UINavigationController, a: UIViewController, b: POIDetailsViewController) {
        let a = POIDetailsViewController(pointOfUse: giftCardPlace())
        let b = POIDetailsViewController(pointOfUse: giftCardPlace())
        let navigation = UINavigationController()
        navigation.viewControllers = [a, UIViewController(), b] + (0..<signInSteps).map { _ in UIViewController() }
        return (navigation, a, b)
    }

    /// Whatever the number of sign-in screens, closing them returns to the details Buy was tapped on.
    func testClosingTheSignInReturnsToTheSameDetails() {
        for steps in 0...3 {
            let (navigation, a, b) = stackSigningInFromB(signInSteps: steps)
            b.closeSignIn(animated: false)
            XCTAssertEqual(navigation.viewControllers.count, 3, "\(steps) steps")
            XCTAssertTrue(navigation.viewControllers.first === a, "\(steps) steps")
            XCTAssertTrue(navigation.topViewController === b, "\(steps) steps")
        }
    }

    /// After a sign-in the payment screen is right over the details Buy was tapped on, so Back opens them.
    func testAfterASignInThePaymentScreenIsOverTheSameDetails() {
        for provider in [GiftCardProvider.cardsRelay, .ctx] {
            for steps in 1...3 {
                let (navigation, _, b) = stackSigningInFromB(signInSteps: steps)
                b.continueAfterSignIn(provider: provider)
                XCTAssertEqual(navigation.viewControllers.count, 4, "\(provider), \(steps) steps")
                XCTAssertTrue(navigation.previousController === b, "\(provider), \(steps) steps")
                XCTAssertTrue(navigation.viewControllers.last is UIHostingController<DashSpendPayScreen>,
                              "\(provider), \(steps) steps")
            }
        }
    }

    // MARK: - Show all locations

    /// A location opened from "Show all locations" completes a payment or a
    /// gift card purchase through the handlers the merchant's details got.
    func testShowAllLocationsCarriesTheDetailsHandlers() {
        let place = giftCardPlace()
        let details = POIDetailsViewController(pointOfUse: place)
        var paid = false
        var sold = false
        var purchasedGiftCard: Data?
        details.payWithDashHandler = { paid = true }
        details.sellDashHandler = { sold = true }
        details.onGiftCardPurchased = { purchasedGiftCard = $0 }

        let allLocations = details.makeAllLocationsController(searchRadius: kDefaultRadius)
        allLocations.payWithDashHandler?()
        allLocations.sellDashHandler?()
        allLocations.onGiftCardPurchased?(Data([1, 2]))

        XCTAssertTrue(paid)
        XCTAssertTrue(sold)
        XCTAssertEqual(purchasedGiftCard, Data([1, 2]))
    }

    // MARK: - After a gift card purchase

    func testPurchaseTakesTheTabBackToItsRootBeforeShowingTheCard() {
        let root = UIViewController()
        let navigationController = UINavigationController(rootViewController: root)
        navigationController.pushViewController(UIViewController(), animated: false)
        navigationController.pushViewController(UIViewController(), animated: false)

        let shown = expectation(description: "card shown")
        var stackWhenShown: [UIViewController] = []
        ExploreMenuScreen.popToRootAfterCurrentTransition(navigationController) {
            stackWhenShown = navigationController.viewControllers
            shown.fulfill()
        }
        wait(for: [shown], timeout: 1)

        XCTAssertEqual(stackWhenShown, [root])
    }

    /// The pay screen's own animated dismissal is still running when the purchase callback runs.
    /// The tab must still end on its root, and the card is shown only after that.
    func testPurchaseDuringTheDismissalWaitsForItThenTakesTheTabBackToItsRoot() throws {
        let root = UIViewController()
        let navigationController = AppearanceReportingNavigationController(rootViewController: root)
        let appeared = expectation(description: "navigation controller appeared")
        navigationController.onDidAppear = { appeared.fulfill() }
        // A window outside the app's scene never finishes its animations, so the dismissal would
        // never end (see ReceiveAmountRequestTests).
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = navigationController
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKeyWindow?.makeKey()
        }
        navigationController.pushViewController(UIViewController(), animated: false)
        navigationController.pushViewController(UIViewController(), animated: false)
        navigationController.pushViewController(UIViewController(), animated: false)
        // Before the navigation controller has appeared, UIKit may run an animated pop without a transition.
        wait(for: [appeared], timeout: 5)

        navigationController.popViewController(animated: true)
        let shown = expectation(description: "card shown")
        var isShown = false
        var stackWhenShown: [UIViewController] = []
        ExploreMenuScreen.popToRootAfterCurrentTransition(navigationController) {
            isShown = true
            stackWhenShown = navigationController.viewControllers
            shown.fulfill()
        }
        waitForMainQueue()
        XCTAssertNotNil(navigationController.transitionCoordinator, "the dismissal is still running")
        XCTAssertFalse(isShown, "the card waits for the dismissal")
        wait(for: [shown], timeout: 5)

        XCTAssertEqual(stackWhenShown, [root])
    }

    // MARK: - After the running transition

    func testWithoutATransitionTheNextStepRunsOnTheNextTurn() {
        let navigationController = UINavigationController(rootViewController: UIViewController())
        let ran = expectation(description: "ran")
        var hasRun = false
        navigationController.afterCurrentTransition {
            hasRun = true
            ran.fulfill()
        }
        XCTAssertFalse(hasRun, "the next step waits for the next turn, when a dismissal may start")
        wait(for: [ran], timeout: 1)
        XCTAssertTrue(hasRun)
    }

    func testDuringATransitionTheNextStepWaitsForItsEnd() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let navigationController = AppearanceReportingNavigationController(rootViewController: UIViewController())
        let appeared = expectation(description: "navigation controller appeared")
        navigationController.onDidAppear = { appeared.fulfill() }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = navigationController
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousKeyWindow?.makeKey()
        }
        navigationController.pushViewController(UIViewController(), animated: false)
        // Before the navigation controller has appeared, UIKit may run an animated pop without a transition.
        wait(for: [appeared], timeout: 5)

        navigationController.popViewController(animated: true)
        let transition = try XCTUnwrap(navigationController.transitionCoordinator, "the pop runs in a transition")
        XCTAssertTrue(transition.isAnimated)
        let ran = expectation(description: "ran")
        var hasRun = false
        var transitionRunningWhenRun = true
        navigationController.afterCurrentTransition {
            hasRun = true
            transitionRunningWhenRun = navigationController.transitionCoordinator?.isAnimated == true
                && navigationController.viewControllers.count > 1
            ran.fulfill()
        }
        waitForMainQueue()
        XCTAssertFalse(hasRun)
        wait(for: [ran], timeout: 5)
        XCTAssertFalse(transitionRunningWhenRun)
    }

    func testPurchaseWithoutANavigationControllerStillShowsTheCard() {
        let shown = expectation(description: "card shown")
        ExploreMenuScreen.popToRootAfterCurrentTransition(nil) { shown.fulfill() }
        wait(for: [shown], timeout: 1)
    }

    private func waitForMainQueue() {
        let drained = expectation(description: "main queue drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 1)
    }
}

// MARK: - Test doubles

/// Reports a presenter without being presented, so the test never loads the
/// list's view.
private final class PresentedNavigationController: UINavigationController {
    var presenter: UIViewController?

    override var presentingViewController: UIViewController? { presenter }
}

/// Reports when it has appeared. From then on an animated pop runs in a transition.
private final class AppearanceReportingNavigationController: UINavigationController {
    var onDidAppear: (() -> Void)?

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        onDidAppear?()
        onDidAppear = nil
    }
}

private final class SpyNavigationController: UINavigationController {
    private(set) var popCount = 0

    override func popViewController(animated: Bool) -> UIViewController? {
        popCount += 1
        return nil
    }
}

private final class SpyAtmListViewController: AtmListViewController {
    private(set) var dismissCount = 0

    override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
        dismissCount += 1
    }
}
