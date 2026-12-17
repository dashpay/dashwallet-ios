//
//  OnboardingViewModelTests.swift
//  DashWalletTests
//
//  The onboarding carousel's model: the mini wallet plays a page once per
//  real page change, the dots wait for it, Get Started shows on the last
//  page only, and a legacy install is greeted with "We Upgraded".
//

import XCTest
@testable import dashpay

@MainActor
final class OnboardingViewModelTests: XCTestCase {

    private func makeModel() -> (OnboardingViewModel, () -> [Int]) {
        let model = OnboardingViewModel(pages: OnboardingPage.all(defaults: isolatedDefaults()))
        var changes: [Int] = []
        model.onPageChange = { changes.append($0) }
        return (model, { changes })
    }

    private func isolatedDefaults() -> UserDefaults {
        let name = "OnboardingViewModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    // MARK: - Page changes

    func testNoCallbackInitiallyOrForTheSamePage() {
        let (model, changes) = makeModel()
        XCTAssertEqual(changes(), [])
        model.page = 0
        model.select(page: 0)
        XCTAssertEqual(changes(), [])
    }

    func testOneCallbackPerRealChange() {
        let (model, changes) = makeModel()
        model.select(page: 1)
        model.select(page: 1)
        model.page = 2
        XCTAssertEqual(changes(), [1, 2])
    }

    func testSelectionWaitsForTheMiniWallet() {
        let (model, changes) = makeModel()
        model.isInteractive = false
        model.select(page: 1)
        XCTAssertEqual(model.page, 0)
        XCTAssertEqual(changes(), [])

        model.isInteractive = true
        model.select(page: 1)
        XCTAssertEqual(model.page, 1)
        XCTAssertEqual(changes(), [1])
    }

    func testSelectionOutsideThePagesIsIgnored() {
        let (model, changes) = makeModel()
        model.select(page: -1)
        model.select(page: model.pages.count)
        XCTAssertEqual(model.page, 0)
        XCTAssertEqual(changes(), [])
    }

    func testOnlyTheLastPageIsLast() {
        let (model, _) = makeModel()
        XCTAssertEqual(model.pages.count, 3)
        XCTAssertFalse(model.isLastPage)
        model.select(page: 1)
        XCTAssertFalse(model.isLastPage)
        model.select(page: 2)
        XCTAssertTrue(model.isLastPage)
    }

    // MARK: - First page title

    func testFreshInstallIsWelcomed() {
        let pages = OnboardingPage.all(defaults: isolatedDefaults())
        XCTAssertEqual(pages.first?.title, String(localized: "Welcome", comment: ""))
    }

    func testLegacyInstallIsToldOfTheUpgrade() {
        let defaults = isolatedDefaults()
        defaults.set(0, forKey: "BALANCE")
        let pages = OnboardingPage.all(defaults: defaults)
        XCTAssertEqual(pages.first?.title, String(localized: "We Upgraded", comment: ""))
    }
}
