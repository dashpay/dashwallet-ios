//
//  POIDetailsViewModelCardsRelayTests.swift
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

import Combine
@testable import dashpay
import SwiftUI
import UIKit
import XCTest

/// The merchant details view model's CardsRelay session check and sign-out (AC-08..AC-11, AC-13).
@MainActor
final class POIDetailsViewModelCardsRelayTests: XCTestCase {
    private final class StubCTXRepository: DashSpendRepository {
        var isUserSignedIn = true
        var isUserSignedInPublisher: AnyPublisher<Bool, Never> { Just(true).eraseToAnyPublisher() }
        var userEmailPublisher: AnyPublisher<String?, Never> { Just("ctx@example.com").eraseToAnyPublisher() }
        private(set) var logoutCalls = 0

        func signUp(email: String) async throws -> Bool { true }
        func login(email: String) async throws -> Bool { true }
        func verifyEmail(code: String) async throws -> Bool { true }
        func logout() { logoutCalls += 1 }
    }

    /// Publishes whenever the test sends, on the thread the test sends from.
    private final class SubjectCTXRepository: DashSpendRepository {
        let signedIn = CurrentValueSubject<Bool, Never>(true)
        var isUserSignedIn: Bool { signedIn.value }
        var isUserSignedInPublisher: AnyPublisher<Bool, Never> { signedIn.eraseToAnyPublisher() }
        var userEmailPublisher: AnyPublisher<String?, Never> { Just("ctx@example.com").eraseToAnyPublisher() }

        func signUp(email: String) async throws -> Bool { true }
        func login(email: String) async throws -> Bool { true }
        func verifyEmail(code: String) async throws -> Bool { true }
        func logout() {}
    }

    /// Behaves like the repository: a failed call republishes the stored state,
    /// so an ended session reads as signed out.
    private final class StubCardsRelay: CardsRelaySessionControl {
        @Published var isUserSignedIn = true
        @Published var email: String? = "user@example.com"
        @Published var isRemovalPending = false
        var isRemovalPendingPublisher: AnyPublisher<Bool, Never> { $isRemovalPending.eraseToAnyPublisher() }
        var isUserSignedInPublisher: AnyPublisher<Bool, Never> { $isUserSignedIn.eraseToAnyPublisher() }
        var userEmailPublisher: AnyPublisher<String?, Never> { $email.eraseToAnyPublisher() }

        var checkResult: Result<Void, CardsRelayError> = .success(())
        var signOutResults: [Result<Void, CardsRelayError>] = [.success(())]
        var holdSignOut = false
        var holdCheck = false
        private(set) var checkCalls = 0
        private(set) var signOutCalls = 0
        private var gate: CheckedContinuation<Void, Never>?
        private var checkGate: CheckedContinuation<Void, Never>?

        func signUp(email: String) async throws -> Bool { true }
        func login(email: String) async throws -> Bool { true }
        func verifyEmail(code: String) async throws -> Bool { true }
        func logout() {}

        func checkSession() async throws {
            checkCalls += 1
            if holdCheck { await withCheckedContinuation { checkGate = $0 } }
            do {
                try checkResult.get()
            } catch let error as CardsRelayError {
                if error.kind == .signInAgain {
                    isUserSignedIn = false
                    email = nil
                }
                throw error
            }
        }

        var target = CardsRelayCallContext(walletId: Data("test-wallet-a".utf8), network: .testnet)
        private(set) var signOutTargets: [CardsRelayCallContext] = []

        func signOutTarget() -> CardsRelayCallContext { target }

        func signOut(from target: CardsRelayCallContext) async throws {
            signOutTargets.append(target)
            signOutCalls += 1
            if holdSignOut { await withCheckedContinuation { gate = $0 } }
            let result = signOutResults.isEmpty ? .success(()) : signOutResults.removeFirst()
            switch result {
            case .success:
                isUserSignedIn = false
                email = nil
                isRemovalPending = false
            case .failure(let error):
                // The session is no longer used, but the device still holds it: signed in, no email.
                email = nil
                isRemovalPending = true
                throw error
            }
        }

        func release() {
            gate?.resume()
            gate = nil
        }

        func releaseCheck() {
            checkGate?.resume()
            checkGate = nil
        }
    }

    private static let networkKey = "CURRENT_CHAIN_TYPE_KEY"
    private var savedNetwork: Any?
    private var ctx = StubCTXRepository()
    private var cardsRelay = StubCardsRelay()

    override func setUp() {
        super.setUp()
        savedNetwork = UserDefaults.standard.object(forKey: Self.networkKey)
        use(.testnet)
        ctx = StubCTXRepository()
        cardsRelay = StubCardsRelay()
    }

    override func tearDown() {
        if let savedNetwork {
            UserDefaults.standard.set(savedNetwork, forKey: Self.networkKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.networkKey)
        }
        super.tearDown()
    }

    /// The network the explore mapping of provider ids reads.
    private func use(_ network: WalletEnvironment.NetworkKind) {
        UserDefaults.standard.set(network.rawValue, forKey: Self.networkKey)
    }

    private func merchant(providerIds: [String],
                          paymentMethod: ExplorePointOfUse.Merchant.PaymentMethod = .giftCard,
                          deeplink: String? = nil,
                          enabled: Bool? = true) -> ExplorePointOfUse {
        ExplorePointOfUse(
            id: 0, name: "Test Merchant",
            category: .merchant(ExplorePointOfUse.Merchant(
                merchantId: "merchant-1", paymentMethod: paymentMethod, type: .online, deeplink: deeplink,
                savingsBasisPoints: 0, denominationsType: "range", denominations: [], redeemType: "online",
                giftCardProviders: providerIds.map {
                    .init(providerId: $0, savingsPercentage: 0, denominationsType: "range", sourceId: nil, isEnabled: enabled)
                })),
            active: true, city: nil, territory: nil,
            address1: nil, address2: nil, address3: nil, address4: nil, latitude: nil, longitude: nil,
            website: nil, phone: nil, logoLocation: nil, coverImage: nil, source: nil)
    }

    /// Built with CardsRelay selected, once the repository's values have reached the view model on main.
    private func makeViewModel(providerIds: [String] = ["cardsrelay"],
                               testnet: Bool = true,
                               enabled: Bool? = true,
                               ctxMerchantEnabled: ((String) async throws -> Bool)? = nil) async -> POIDetailsViewModel {
        let offered = OfferedGiftCardProviders(network: testnet ? .testnet : .devnet, piggyCardsRestricted: false)
        let dependencies = POIDetailsViewModel.Dependencies(ctx: ctx, cardsRelay: cardsRelay,
                                                            ctxMerchantEnabled: ctxMerchantEnabled, offered: offered)
        let viewModel = POIDetailsViewModel(merchant: merchant(providerIds: providerIds, enabled: enabled),
                                            dependencies: dependencies)
        viewModel.selectProvider(.cardsRelay)
        await mainQueueTurn()
        return viewModel
    }

    /// The offered snapshot of the network the test selected with `use(_:)`, PiggyCards not restricted.
    private func offeredSnapshot() -> OfferedGiftCardProviders {
        OfferedGiftCardProviders(network: WalletEnvironment.networkKind, piggyCardsRestricted: false)
    }

    /// Lets every block already queued on the main queue run, such as a repository value delivered there.
    private func mainQueueTurn() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }

    private func assertNothingShownStillSignedIn(_ viewModel: POIDetailsViewModel,
                                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(viewModel.showSessionExpired, file: file, line: line)
        XCTAssertFalse(viewModel.showSignOutProblem, file: file, line: line)
        XCTAssertTrue(cardsRelay.isUserSignedIn, file: file, line: line)
        XCTAssertTrue(viewModel.isUserSignedIn, file: file, line: line)
    }

    // MARK: - Session check

    func testNoCheckForAMerchantWithoutCardsRelay() async {
        let viewModel = await makeViewModel(providerIds: ["ctx"])
        await viewModel.checkCardsRelaySession()
        await mainQueueTurn()
        XCTAssertEqual(cardsRelay.checkCalls, 0)
    }

    func testNoCheckOnDevnet() async {
        let viewModel = await makeViewModel(testnet: false)
        await viewModel.checkCardsRelaySession()
        await mainQueueTurn()
        XCTAssertEqual(cardsRelay.checkCalls, 0)
    }

    /// A CardsRelay row that cannot be chosen offers no sign-in, so its session is not checked either (AC-07): an
    /// expired session must not ask to sign in again on a screen where CardsRelay cannot be chosen.
    func testNoCheckForAMerchantWhoseCardsRelayEntryIsDisabled() async {
        cardsRelay.checkResult = .failure(.authInvalid)
        for mark in [false, nil] as [Bool?] {
            let viewModel = await makeViewModel(providerIds: ["ctx", "cardsrelay"], enabled: mark)
            await viewModel.checkCardsRelaySession()
            await mainQueueTurn()
            XCTAssertFalse(viewModel.showSessionExpired, "mark \(String(describing: mark))")
        }
        XCTAssertEqual(cardsRelay.checkCalls, 0)
    }

    /// The network comes from the opening's one offered snapshot (ADR-0109), not from a second read: a snapshot
    /// without CardsRelay means no check even while the wallet reads testnet.
    func testNoCheckWhenTheOpeningsSnapshotDoesNotOfferCardsRelay() async {
        use(.testnet)
        let viewModel = await makeViewModel(testnet: false)
        await viewModel.checkCardsRelaySession()
        await mainQueueTurn()
        XCTAssertEqual(cardsRelay.checkCalls, 0)
    }

    /// The repository may not have published the stored session yet on the first open of a run: the check runs
    /// anyway, and the repository answers from the store.
    func testCheckRunsBeforeTheRepositoryPublishedASignIn() async {
        cardsRelay.isUserSignedIn = false
        let viewModel = await makeViewModel()
        await viewModel.checkCardsRelaySession()
        await mainQueueTurn()
        XCTAssertEqual(cardsRelay.checkCalls, 1)
    }

    func testActiveSessionShowsNothingAndStaysSignedIn() async {
        let viewModel = await makeViewModel()
        await viewModel.checkCardsRelaySession()
        await mainQueueTurn()
        XCTAssertEqual(cardsRelay.checkCalls, 1)
        assertNothingShownStillSignedIn(viewModel)
    }

    func testServiceUnavailableShowsNothingAndStaysSignedIn() async {
        cardsRelay.checkResult = .failure(.serviceUnavailable)
        let viewModel = await makeViewModel()
        await viewModel.checkCardsRelaySession()
        await mainQueueTurn()
        assertNothingShownStillSignedIn(viewModel)
    }

    func testRateLimitedShowsNothingAndStaysSignedIn() async {
        cardsRelay.checkResult = .failure(.rateLimited(retryAfter: 30))
        let viewModel = await makeViewModel()
        await viewModel.checkCardsRelaySession()
        await mainQueueTurn()
        assertNothingShownStillSignedIn(viewModel)
    }

    func testInvalidInputShowsNothingAndStaysSignedIn() async {
        cardsRelay.checkResult = .failure(.invalidInput(inputs: ["refresh"]))
        let viewModel = await makeViewModel()
        await viewModel.checkCardsRelaySession()
        await mainQueueTurn()
        assertNothingShownStillSignedIn(viewModel)
    }

    func testAuthInvalidShowsSessionExpiredAndSignsOut() async {
        cardsRelay.checkResult = .failure(.authInvalid)
        let viewModel = await makeViewModel()
        await viewModel.checkCardsRelaySession()
        await mainQueueTurn()
        XCTAssertTrue(viewModel.showSessionExpired)
        XCTAssertFalse(viewModel.showSignOutProblem)
        XCTAssertFalse(viewModel.isUserSignedIn)
        XCTAssertNil(viewModel.userEmail)
        XCTAssertEqual(ctx.logoutCalls, 0)
        XCTAssertTrue(ctx.isUserSignedIn)
    }

    func testRenewalAbandonedShowsSessionExpiredAndSignsOut() async {
        cardsRelay.checkResult = .failure(.renewalAbandoned)
        let viewModel = await makeViewModel()
        await viewModel.checkCardsRelaySession()
        await mainQueueTurn()
        XCTAssertTrue(viewModel.showSessionExpired)
        XCTAssertFalse(viewModel.isUserSignedIn)
        XCTAssertEqual(ctx.logoutCalls, 0)
    }

    /// One representative error per kind goes through the check; each kind has its defined outcome.
    func testEveryErrorKindHasItsDefinedOutcome() async {
        let representatives: [CardsRelayError] = [
            .authInvalid, .renewalAbandoned, .noSession,
            .serviceUnavailable, .connectionFailed, .stillProcessing, .sessionStoreFailed,
            .rateLimited(retryAfter: 5),
            .invalidInput(inputs: []), .unexpectedResponse(httpStatus: 400),
        ]
        var seen: [CardsRelayErrorKind] = []

        for error in representatives {
            cardsRelay = StubCardsRelay()
            cardsRelay.checkResult = .failure(error)
            let viewModel = await makeViewModel()
            await viewModel.checkCardsRelaySession()
            await mainQueueTurn()

            switch error.kind {
            case .signInAgain:
                XCTAssertTrue(viewModel.showSessionExpired, "\(error)")
                XCTAssertFalse(viewModel.isUserSignedIn, "\(error)")
            case .temporary, .wait, .refusal:
                XCTAssertFalse(viewModel.showSessionExpired, "\(error)")
                XCTAssertTrue(viewModel.isUserSignedIn, "\(error)")
            }
            seen.append(error.kind)
        }

        XCTAssertTrue(seen.contains(.signInAgain))
        XCTAssertTrue(seen.contains(.temporary))
        XCTAssertTrue(seen.contains(.wait(seconds: 5)))
        XCTAssertTrue(seen.contains(.refusal))
    }

    func testASessionEndedByACheckDuringASignOutShowsNoSessionExpired() async {
        cardsRelay.checkResult = .failure(.authInvalid)
        cardsRelay.holdCheck = true
        let viewModel = await makeViewModel()
        let check = Task { await viewModel.checkCardsRelaySession() }
        while cardsRelay.checkCalls == 0 { await Task.yield() }

        await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target)

        await mainQueueTurn()
        cardsRelay.releaseCheck()
        await check.value

        XCTAssertFalse(viewModel.showSessionExpired, "a deliberate sign-out was followed by «session expired»")
        XCTAssertFalse(viewModel.showSignOutProblem)
    }

    func testRepositoryStatePublishedOffTheMainThreadReachesTheViewModelOnMain() async {
        let subjectCTX = SubjectCTXRepository()
        let dependencies = POIDetailsViewModel.Dependencies(ctx: subjectCTX, cardsRelay: cardsRelay)
        let viewModel = POIDetailsViewModel(merchant: merchant(providerIds: ["ctx"]), dependencies: dependencies)
        viewModel.selectProvider(.ctx)
        await mainQueueTurn()
        await mainQueueTurn()
        var deliveredOnMain: [Bool] = []
        let watching = viewModel.$isUserSignedIn.dropFirst().sink { _ in deliveredOnMain.append(Thread.isMainThread) }
        defer { watching.cancel() }

        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                subjectCTX.signedIn.send(false)
                continuation.resume()
            }
        }
        await mainQueueTurn()

        XCTAssertEqual(deliveredOnMain, [true], "the view model's state changed off the main thread")
        XCTAssertFalse(viewModel.isUserSignedIn)
    }

    // MARK: - Sign-out

    /// The Log Out tap signs out of the wallet active at the tap, even when another one is active by the time its task
    /// runs (PR #1649 review).
    func testALogOutTapSignsOutTheWalletActiveAtTheTap() async {
        let viewModel = await makeViewModel()
        let atTap = cardsRelay.target
        viewModel.requestLogout(provider: .cardsRelay)
        cardsRelay.target = CardsRelayCallContext(walletId: Data("test-wallet-b".utf8), network: .testnet)
        for _ in 0..<200 where cardsRelay.signOutTargets.isEmpty {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(cardsRelay.signOutTargets, [atTap])
    }

    func testLogOutSignsOut() async {
        let viewModel = await makeViewModel()
        await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target)
        await mainQueueTurn()
        XCTAssertEqual(cardsRelay.signOutCalls, 1)
        XCTAssertFalse(viewModel.isUserSignedIn)
        XCTAssertFalse(viewModel.isSigningOut)
        XCTAssertFalse(viewModel.showSignOutProblem)
        XCTAssertEqual(ctx.logoutCalls, 0)
    }

    func testLogOutTappedTwiceCallsSignOutOnce() async {
        cardsRelay.holdSignOut = true
        let viewModel = await makeViewModel()

        let first = Task { await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target) }
        while cardsRelay.signOutCalls == 0 { await Task.yield() }
        XCTAssertTrue(viewModel.isSigningOut)

        await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target)

        await mainQueueTurn()
        XCTAssertEqual(cardsRelay.signOutCalls, 1)

        cardsRelay.release()
        await first.value
        XCTAssertFalse(viewModel.isSigningOut)
        XCTAssertEqual(cardsRelay.signOutCalls, 1)
    }

    /// The sign-out problem asks to tap Log Out again: it holds only while that Log Out acts on CardsRelay's pending
    /// removal (precheck P8).
    func testSignOutProblemHoldsOnlyWhileCardsRelayIsChosenWithItsRemovalPending() async {
        cardsRelay.signOutResults = [.failure(.sessionStoreFailed)]
        let viewModel = await makeViewModel(providerIds: ["ctx", "cardsrelay"])
        await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target)
        await mainQueueTurn()
        XCTAssertTrue(viewModel.dialogStillHolds(.signOutProblem))

        viewModel.selectProvider(.ctx)
        await mainQueueTurn()
        XCTAssertFalse(viewModel.dialogStillHolds(.signOutProblem),
                       "«Tap Log Out» would sign out of CTX")

        viewModel.selectProvider(.cardsRelay)
        await mainQueueTurn()
        XCTAssertTrue(viewModel.dialogStillHolds(.signOutProblem))
    }

    func testSignOutProblemDoesNotHoldForASignedInSessionWithNoRemovalPending() async {
        cardsRelay.isUserSignedIn = true
        let viewModel = await makeViewModel()
        XCTAssertFalse(viewModel.dialogStillHolds(.signOutProblem),
                       "a session with no removal pending is another wallet's or a fresh one")
    }

    /// CTX's merchant status is CTX's own: it gates Buy only while CTX is chosen (precheck P6).
    func testCTXMerchantStatusGatesOnlyCTX() {
        XCTAssertFalse(POIDetailsViewModel.isAvailable(.ctx, ctxMerchantEnabled: false))
        XCTAssertTrue(POIDetailsViewModel.isAvailable(.ctx, ctxMerchantEnabled: true))
        XCTAssertTrue(POIDetailsViewModel.isAvailable(.cardsRelay, ctxMerchantEnabled: false),
                      "a disabled CTX merchant disabled Buy for CardsRelay")
        XCTAssertTrue(POIDetailsViewModel.isAvailable(nil, ctxMerchantEnabled: false))
        XCTAssertTrue(POIDetailsViewModel.isAvailable(.piggyCards, ctxMerchantEnabled: false))
    }

    /// CTX's merchant status is asked when CTX becomes the chosen provider, not only at open (S6, AC-15).
    func testChoosingCTXAfterCardsRelayAsksCTXsMerchantStatus() async {
        var asked = 0
        let viewModel = await makeViewModel(providerIds: ["cardsrelay", "ctx"],
                                            ctxMerchantEnabled: { _ in asked += 1; return false })
        XCTAssertEqual(viewModel.selectedProvider, .cardsRelay)
        XCTAssertTrue(viewModel.selectedProviderIsAvailable)

        viewModel.selectProvider(.ctx)
        let deadline = Date().addingTimeInterval(2)
        while viewModel.merchantEnabled, Date() < deadline { await mainQueueTurn() }

        XCTAssertFalse(viewModel.selectedProviderIsAvailable, "CTX Buy stayed enabled for a merchant CTX disabled")
        viewModel.selectProvider(.cardsRelay)
        viewModel.selectProvider(.ctx)
        await mainQueueTurn()
        XCTAssertEqual(asked, 1, "CTX's status was asked again")
    }

    /// A CardsRelay sign-out in progress dims only CardsRelay's Log Out (S10, AC-11).
    func testACardsRelaySignOutInProgressLeavesCTXsLogOutEnabled() async {
        cardsRelay.holdSignOut = true
        let viewModel = await makeViewModel(providerIds: ["ctx", "cardsrelay"])
        let signingOut = Task { await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target) }
        while !viewModel.isSigningOut { await mainQueueTurn() }
        XCTAssertFalse(viewModel.isLogOutEnabled)

        viewModel.selectProvider(.ctx)
        XCTAssertTrue(viewModel.isLogOutEnabled, "CTX's Log Out was dimmed by CardsRelay's sign-out")

        cardsRelay.release()
        await signingOut.value
    }

    /// The presenter search walks only through what the details present; a sheet another screen presents over them
    /// covers them (S9).
    func testThePresenterSearchStopsAtASheetTheDetailsDidNotPresent() async throws {
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let own = NSHashTable<UIViewController>.weakObjects()
        XCTAssertIdentical(POIDetailsViewController.topPresenter(from: root, ownPresentations: own), root)

        let ownSheet = UIViewController()
        own.add(ownSheet)
        root.present(ownSheet, animated: false)
        try await settlePresentation(of: ownSheet)
        XCTAssertIdentical(POIDetailsViewController.topPresenter(from: root, ownPresentations: own), ownSheet)

        let other = UIViewController()
        ownSheet.present(other, animated: false)
        try await settlePresentation(of: other)
        XCTAssertNil(POIDetailsViewController.topPresenter(from: root, ownPresentations: own),
                     "a dialog would show over another screen's sheet")
    }

    private func settlePresentation(of controller: UIViewController) async throws {
        let deadline = Date().addingTimeInterval(2)
        while controller.isBeingPresented || controller.presentingViewController == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Dismissing the details sheet takes what it presents with it (S5).
    func testDismissingTheSheetTakesItsDialogWithIt() async throws {
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let sheet = UIViewController()
        root.present(sheet, animated: false)
        try await settlePresentation(of: sheet)
        let dialog = UIViewController()
        sheet.present(dialog, animated: false)
        try await settlePresentation(of: dialog)

        let done = expectation(description: "dismissed")
        POIDetailsViewController.dismissSheet(sheet, fallback: root) { done.fulfill() }
        await fulfillment(of: [done], timeout: 2)

        XCTAssertNil(root.presentedViewController, "the sheet stayed up over the next screen")
    }

    func testSessionStoreFailureShowsProblemThenRemovalPending() async {
        cardsRelay.signOutResults = [.failure(.sessionStoreFailed)]
        let viewModel = await makeViewModel()
        await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target)
        await mainQueueTurn()

        XCTAssertTrue(viewModel.showSignOutProblem)
        XCTAssertFalse(viewModel.isSigningOut)
        XCTAssertTrue(viewModel.isRemovalPending)
        XCTAssertTrue(viewModel.isUserSignedIn)
        XCTAssertNil(viewModel.userEmail)
        XCTAssertFalse(viewModel.showSessionExpired)
    }

    func testLogOutInRemovalPendingSucceedsAndSignsOut() async {
        cardsRelay.signOutResults = [.failure(.sessionStoreFailed), .success(())]
        let viewModel = await makeViewModel()
        await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target)
        await mainQueueTurn()
        XCTAssertTrue(viewModel.isRemovalPending)

        await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target)

        await mainQueueTurn()
        XCTAssertEqual(cardsRelay.signOutCalls, 2)
        XCTAssertFalse(viewModel.isUserSignedIn)
        XCTAssertFalse(viewModel.isRemovalPending)
        XCTAssertFalse(viewModel.isSigningOut)
    }

    func testCTXLogOutCallsTheCTXRepository() async {
        let viewModel = await makeViewModel()
        await viewModel.logout(provider: .ctx, cardsRelayTarget: nil)
        await mainQueueTurn()
        XCTAssertEqual(ctx.logoutCalls, 1)
        XCTAssertEqual(cardsRelay.signOutCalls, 0)
        XCTAssertTrue(cardsRelay.isUserSignedIn)
    }

    // MARK: - Merchant details states

    /// A view model on the provider the merchant's explore data selects by itself.
    private func makeListedViewModel(
        providerIds: [String],
        paymentMethod: ExplorePointOfUse.Merchant.PaymentMethod = .giftCard
    ) async -> POIDetailsViewModel {
        let dependencies = POIDetailsViewModel.Dependencies(ctx: ctx, cardsRelay: cardsRelay,
                                                            offered: offeredSnapshot())
        let viewModel = POIDetailsViewModel(merchant: merchant(providerIds: providerIds, paymentMethod: paymentMethod),
                                            dependencies: dependencies)
        await mainQueueTurn()
        return viewModel
    }

    func testCardsRelayIsARowOfThePickerNextToCTX() async {
        let viewModel = await makeListedViewModel(providerIds: ["ctx", "cardsrelay"])
        XCTAssertTrue(viewModel.showsProviderBlock)
        XCTAssertTrue(viewModel.showProviderPicker)
        XCTAssertEqual(Set(viewModel.sortedProviders.map(\.displayName)), ["CTX", "CardsRelay"])
    }

    func testCardsRelayAloneIsTheSingleProviderBlock() async {
        let viewModel = await makeListedViewModel(providerIds: ["cardsrelay"])
        XCTAssertTrue(viewModel.showsProviderBlock)
        XCTAssertFalse(viewModel.showProviderPicker)
        XCTAssertEqual(viewModel.selectedProvider?.displayName, "CardsRelay")
    }

    /// AC-14: signed in to CardsRelay, Buy opens the Enter amount screen.
    func testBuyForCardsRelaySignedInOpensThePurchase() async {
        let viewModel = await makeViewModel()
        XCTAssertTrue(viewModel.isUserSignedIn)
        XCTAssertTrue(viewModel.providerAllowsBuy)
        XCTAssertEqual(viewModel.buyAction, .buyGiftCard(.cardsRelay))
    }

    func testBuyIsDisabledForCardsRelayRemovalPending() async {
        cardsRelay.signOutResults = [.failure(.sessionStoreFailed)]
        let viewModel = await makeViewModel()
        await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target)
        await mainQueueTurn()
        XCTAssertTrue(viewModel.isRemovalPending)
        XCTAssertFalse(viewModel.providerAllowsBuy)
    }

    func testBuyIsEnabledForCardsRelaySignedOutAndLeadsToSignIn() async {
        cardsRelay.isUserSignedIn = false
        cardsRelay.email = nil
        let viewModel = await makeViewModel()
        XCTAssertFalse(viewModel.isUserSignedIn)
        XCTAssertTrue(viewModel.providerAllowsBuy)
        XCTAssertFalse(viewModel.showsLoginRow)
    }

    func testBuyIsEnabledAgainAfterLogOut() async {
        let viewModel = await makeViewModel()
        await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target)
        await mainQueueTurn()
        XCTAssertTrue(viewModel.providerAllowsBuy)
    }

    func testCTXChosenWhileSignedInToCardsRelayKeepsCTXBuyAndRow() async {
        let viewModel = await makeListedViewModel(providerIds: ["ctx", "cardsrelay"])
        viewModel.selectProvider(.cardsRelay)
        await mainQueueTurn()
        XCTAssertEqual(viewModel.buyAction, .buyGiftCard(.cardsRelay))
        viewModel.selectProvider(.ctx)
        await mainQueueTurn()
        XCTAssertTrue(viewModel.providerAllowsBuy)
        XCTAssertTrue(viewModel.showsLoginRow)
        XCTAssertEqual(viewModel.loginRowText, "CTX: Logged in as c******@example.com")
    }

    func testCardsRelayRemovalPendingDoesNotChangeTheCTXRow() async {
        cardsRelay.signOutResults = [.failure(.sessionStoreFailed)]
        let viewModel = await makeListedViewModel(providerIds: ["ctx", "cardsrelay"])
        viewModel.selectProvider(.cardsRelay)
        await mainQueueTurn()
        await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target)
        await mainQueueTurn()
        viewModel.selectProvider(.ctx)
        await mainQueueTurn()
        XCTAssertTrue(viewModel.providerAllowsBuy)
        XCTAssertEqual(viewModel.loginRowText, "CTX: Logged in as c******@example.com")
    }

    func testNoProviderOnDevnetHidesProviderBlockAndDisablesBuy() async {
        use(.devnet)
        let viewModel = await makeListedViewModel(providerIds: ["cardsrelay"])
        XCTAssertTrue(viewModel.sortedProviders.isEmpty)
        XCTAssertFalse(viewModel.showsProviderBlock)
        XCTAssertFalse(viewModel.providerAllowsBuy)
    }

    func testNoProviderForAnUnmappedProviderHidesProviderBlockAndDisablesBuy() async {
        let viewModel = await makeListedViewModel(providerIds: ["unknown-provider"])
        XCTAssertFalse(viewModel.showsProviderBlock)
        XCTAssertFalse(viewModel.providerAllowsBuy)
    }

    func testDevnetOffersCTXAndNotCardsRelay() async {
        use(.devnet)
        let viewModel = await makeListedViewModel(providerIds: ["ctx", "cardsrelay"])
        XCTAssertEqual(viewModel.sortedProviders.map(\.displayName), ["CTX"])
        XCTAssertTrue(viewModel.showsProviderBlock)
        XCTAssertTrue(viewModel.providerAllowsBuy)
    }

    private func deeplinkViewModel(canOpen: Bool,
                                   select provider: GiftCardProvider? = nil) async -> POIDetailsViewModel {
        let dependencies = POIDetailsViewModel.Dependencies(ctx: ctx, cardsRelay: cardsRelay,
                                                            canOpenURL: { _ in canOpen }, offered: offeredSnapshot())
        let viewModel = POIDetailsViewModel(
            merchant: merchant(providerIds: ["cardsrelay"], deeplink: "https://example.com/gift"),
            dependencies: dependencies)
        if let provider { viewModel.selectProvider(provider) }
        await mainQueueTurn()
        return viewModel
    }

    /// With no provider left, a deeplink the pay action opens keeps Buy, as before CardsRelay.
    func testGiftCardMerchantWithADeeplinkKeepsBuyWithoutAProvider() async {
        use(.devnet)
        let viewModel = await deeplinkViewModel(canOpen: true)
        XCTAssertFalse(viewModel.showsProviderBlock)
        XCTAssertTrue(viewModel.providerAllowsBuy)
        XCTAssertEqual(viewModel.deeplinkToOpen, URL(string: "https://example.com/gift"))
    }

    func testADeeplinkTheAppCannotOpenKeepsBuyDisabledWithoutAProvider() async {
        use(.devnet)
        let viewModel = await deeplinkViewModel(canOpen: false)
        XCTAssertNil(viewModel.deeplinkToOpen, "the pay action would fall through to a provider that is not there")
        XCTAssertFalse(viewModel.providerAllowsBuy)
    }

    func testADeeplinkIsIgnoredWhileSignedInToCardsRelay() async {
        let viewModel = await deeplinkViewModel(canOpen: true, select: .cardsRelay)
        XCTAssertTrue(viewModel.isUserSignedIn)
        XCTAssertEqual(viewModel.buyAction, .buyGiftCard(.cardsRelay))
    }

    func testADeeplinkDoesNotEnableBuyWhileCardsRelayRemovalIsPending() async {
        cardsRelay.email = nil
        cardsRelay.isRemovalPending = true
        let viewModel = await deeplinkViewModel(canOpen: true, select: .cardsRelay)
        XCTAssertFalse(viewModel.providerAllowsBuy)
    }

    // MARK: Buy's one decision (review U5)

    private func providersViewModel(_ ids: [String], deeplink: String?, canOpen: Bool = true,
                                    paymentMethod: ExplorePointOfUse.Merchant.PaymentMethod = .giftCard,
                                    select provider: GiftCardProvider?,
                                    ctxRepository: (any DashSpendRepository)? = nil) async -> POIDetailsViewModel {
        let dependencies = POIDetailsViewModel.Dependencies(ctx: ctxRepository ?? ctx, cardsRelay: cardsRelay,
                                                            canOpenURL: { _ in canOpen }, offered: offeredSnapshot())
        let viewModel = POIDetailsViewModel(
            merchant: merchant(providerIds: ids, paymentMethod: paymentMethod, deeplink: deeplink),
            dependencies: dependencies)
        if let provider { viewModel.selectProvider(provider) }
        await mainQueueTurn()
        return viewModel
    }

    private let deeplinkURL = URL(string: "https://example.com/gift")

    func testBuyWithCardsRelayChosenAndSignedOutSignsInAndIgnoresTheDeeplink() async {
        cardsRelay.isUserSignedIn = false
        cardsRelay.email = nil
        let viewModel = await providersViewModel(["cardsrelay"], deeplink: "https://example.com/gift",
                                                 select: .cardsRelay)
        XCTAssertEqual(viewModel.buyAction, .signIn(.cardsRelay))
        XCTAssertTrue(viewModel.providerAllowsBuy)
    }

    func testBuyWithCardsRelaySignedInBuysAndRemovalPendingIsNoActionWithADeeplink() async {
        let signedIn = await providersViewModel(["cardsrelay"], deeplink: "https://example.com/gift",
                                                select: .cardsRelay)
        XCTAssertEqual(signedIn.buyAction, .buyGiftCard(.cardsRelay))
        cardsRelay.email = nil
        cardsRelay.isRemovalPending = true
        let pending = await providersViewModel(["cardsrelay"], deeplink: "https://example.com/gift",
                                               select: .cardsRelay)
        XCTAssertEqual(pending.buyAction, .none)
        XCTAssertFalse(pending.providerAllowsBuy)
    }

    func testBuyWithCTXChosenFollowsCTXAndIgnoresTheDeeplink() async {
        let signedIn = await providersViewModel(["ctx", "cardsrelay"], deeplink: "https://example.com/gift",
                                                select: .ctx)
        XCTAssertEqual(signedIn.buyAction, .buyGiftCard(.ctx))
        let signedOutCTX = SubjectCTXRepository()
        signedOutCTX.signedIn.send(false)
        let signedOut = await providersViewModel(["ctx", "cardsrelay"], deeplink: "https://example.com/gift",
                                                 select: .ctx, ctxRepository: signedOutCTX)
        XCTAssertEqual(signedOut.buyAction, .signIn(.ctx))
    }

    func testBuyWithNoProviderOpensAnOpenableDeeplinkElseIsNoAction() async {
        use(.devnet)
        let openable = await providersViewModel(["cardsrelay"], deeplink: "https://example.com/gift", select: nil)
        XCTAssertEqual(openable.buyAction, deeplinkURL.map { .openDeeplink($0) })
        let unopenable = await providersViewModel(["cardsrelay"], deeplink: "https://example.com/gift",
                                                  canOpen: false, select: nil)
        XCTAssertEqual(unopenable.buyAction, POIDetailsViewModel.BuyAction.none)
        let noLink = await providersViewModel(["cardsrelay"], deeplink: nil, select: nil)
        XCTAssertEqual(noLink.buyAction, POIDetailsViewModel.BuyAction.none)
    }

    func testBuyAtAPayWithDashMerchantOpensItsDeeplinkElsePaysWithDash() async {
        let withLink = await providersViewModel([], deeplink: "https://example.com/gift", paymentMethod: .dash,
                                                select: nil)
        XCTAssertEqual(withLink.buyAction, deeplinkURL.map { .openDeeplink($0) })
        let withoutLink = await providersViewModel([], deeplink: nil, paymentMethod: .dash, select: nil)
        XCTAssertEqual(withoutLink.buyAction, .payWithDash)
    }

    func testPayWithDashMerchantKeepsBuyEnabledWithoutProviders() async {
        let viewModel = await makeListedViewModel(providerIds: [], paymentMethod: .dash)
        XCTAssertTrue(viewModel.providerAllowsBuy)
    }

    // MARK: Login row

    func testCardsRelaySignedInRowShowsTheMaskedEmail() async {
        let viewModel = await makeViewModel()
        XCTAssertTrue(viewModel.showsLoginRow)
        XCTAssertEqual(viewModel.loginRowText, "CardsRelay: Logged in as u******@example.com")
    }

    func testCardsRelaySingleCharacterNameIsFullyMasked() async {
        cardsRelay.email = "a@example.com"
        let viewModel = await makeViewModel()
        XCTAssertEqual(viewModel.loginRowText, "CardsRelay: Logged in as ******@example.com")
    }

    func testCardsRelayRemovalPendingRowHasNoEmail() async {
        cardsRelay.signOutResults = [.failure(.sessionStoreFailed)]
        let viewModel = await makeViewModel()
        await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target)
        await mainQueueTurn()
        XCTAssertTrue(viewModel.showsLoginRow)
        XCTAssertEqual(viewModel.loginRowText, "CardsRelay: Logging out didn't finish")
    }

    func testRemovalPendingFromTheStoredStateShowsTheRowAndDisablesBuy() async {
        cardsRelay.email = nil
        cardsRelay.isRemovalPending = true
        let viewModel = await makeViewModel()
        XCTAssertTrue(viewModel.isRemovalPending)
        XCTAssertTrue(viewModel.showsLoginRow)
        XCTAssertEqual(viewModel.loginRowText, "CardsRelay: Logging out didn't finish")
        XCTAssertFalse(viewModel.providerAllowsBuy)
        XCTAssertTrue(viewModel.isLogOutEnabled)
    }

    func testRemovalPendingFollowsTheRepositoryAfterASuccessfulSignOut() async {
        cardsRelay.email = nil
        cardsRelay.isRemovalPending = true
        let viewModel = await makeViewModel()
        XCTAssertTrue(viewModel.isRemovalPending)

        await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target)

        await mainQueueTurn()
        XCTAssertFalse(cardsRelay.isRemovalPending)
        XCTAssertFalse(viewModel.isRemovalPending)
        XCTAssertFalse(viewModel.showsLoginRow)
        XCTAssertTrue(viewModel.providerAllowsBuy)
    }

    func testCardsRelaySignedOutHasNoLoginRow() async {
        cardsRelay.isUserSignedIn = false
        cardsRelay.email = nil
        let viewModel = await makeViewModel()
        XCTAssertFalse(viewModel.showsLoginRow)
        XCTAssertNil(viewModel.loginRowText)
    }

    func testLogOutIsDisabledWhileSigningOut() async {
        cardsRelay.holdSignOut = true
        let viewModel = await makeViewModel()
        XCTAssertTrue(viewModel.isLogOutEnabled)

        let pending = Task { await viewModel.logout(provider: .cardsRelay, cardsRelayTarget: cardsRelay.target) }
        while cardsRelay.signOutCalls == 0 { await Task.yield() }
        XCTAssertFalse(viewModel.isLogOutEnabled)

        cardsRelay.release()
        await pending.value
        XCTAssertTrue(viewModel.isLogOutEnabled)
    }

    // MARK: After sign-in

    /// AC-14: after a CardsRelay sign-in the Enter amount screen opens, as for CTX and PiggyCards.
    func testSignInToCardsRelayOpensThePaymentScreen() async {
        let viewModel = await makeViewModel()
        XCTAssertEqual(viewModel.destinationAfterSignIn(provider: .cardsRelay), .payment)
    }

    func testSignInToCTXOpensThePaymentScreen() async {
        let viewModel = await makeViewModel()
        XCTAssertEqual(viewModel.destinationAfterSignIn(provider: .ctx), .payment)
    }

    func testSignInToPiggyCardsOpensThePaymentScreen() async {
        let viewModel = await makeViewModel()
        XCTAssertEqual(viewModel.destinationAfterSignIn(provider: .piggyCards), .payment)
    }

    // MARK: - Dialogs that cannot be presented (AC-10, AC-11)

    /// A dialog of the merchant details that cannot be presented returns at once, unanswered (`nil`), instead of
    /// waiting forever; `nil` is never the user's «No» (precheck P5).
    private func answer(of presenter: UIViewController) async -> Bool? {
        let answered = expectation(description: "the dialog answered")
        var result: Bool? = true
        Task { @MainActor in
            result = await presenter.showModalDialog(heading: "Your session expired", positiveButtonText: "Dismiss")
            answered.fulfill()
        }
        await fulfillment(of: [answered], timeout: 2)
        return result
    }

    func testADialogFromAControllerOutsideTheWindowIsUnanswered() async {
        let offWindow = UIViewController()
        let result = await answer(of: offWindow)
        XCTAssertNil(result, "an unanswered dialog answered \(String(describing: result))")
        XCTAssertNil(offWindow.presentedViewController)
    }

    func testADialogFromAControllerThatAlreadyPresentsIsUnanswered() async {
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let sheet = UIViewController()
        root.present(sheet, animated: false)
        XCTAssertIdentical(root.presentedViewController, sheet)

        let result = await answer(of: root)

        XCTAssertNil(result, "an unanswered dialog answered \(String(describing: result))")
        XCTAssertIdentical(root.presentedViewController, sheet, "the sheet was replaced or dismissed")
    }

    func testADialogDismissedByAnotherControllerReturnsUnanswered() async throws {
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let answered = expectation(description: "the dialog answered")
        var result: Bool? = true
        Task { @MainActor in
            result = await root.showModalDialog(heading: "Your session expired", positiveButtonText: "Dismiss")
            answered.fulfill()
        }
        let deadline = Date().addingTimeInterval(2)
        while root.presentedViewController == nil, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNotNil(root.presentedViewController, "the dialog was not presented")
        try await Task.sleep(nanoseconds: 600_000_000)

        root.dismiss(animated: false)

        await fulfillment(of: [answered], timeout: 2)
        XCTAssertNil(result, "an unanswered dialog answered \(String(describing: result))")
    }

    func testAnAnsweringDialogDismissedByAnotherControllerIsUnanswered() async throws {
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let returned = expectation(description: "the dialog returned")
        var result: Bool? = true
        Task { @MainActor in
            result = await root.presentModalDialog { _ in Text("Couldn't log out") }
            returned.fulfill()
        }
        let deadline = Date().addingTimeInterval(2)
        while root.presentedViewController == nil, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 600_000_000)

        root.dismiss(animated: false)

        await fulfillment(of: [returned], timeout: 2)
        XCTAssertNil(result, "a dialog the user did not answer answered \(String(describing: result))")
    }

    /// The user's own button answers the dialog and takes it away (review U11).
    func testAnAnsweringDialogAnswersWhatItsButtonAnswered() async throws {
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let returned = expectation(description: "the dialog returned")
        var result: Bool?
        var answer: ((Bool) -> Void)?
        Task { @MainActor in
            result = await root.presentModalDialog { answer = $0; return Text("Couldn't log out") }
            returned.fulfill()
        }
        let deadline = Date().addingTimeInterval(2)
        while root.presentedViewController == nil, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 600_000_000)

        answer?(true)

        await fulfillment(of: [returned], timeout: 2)
        XCTAssertTrue(result ?? false, "the user's answer was lost")
        XCTAssertNil(root.presentedViewController, "the answered dialog is still shown")
    }

    /// The async `showModalDialog`'s button is the user's answer: it answers `true`, says so when tapped (before the
    /// dialog is gone) and takes the dialog away (review U13, U14; SCR-06, «Connection Error»).
    func testTheLegacyDialogsButtonAnswersTrueAndReportsTheAnswerWhenTapped() async throws {
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let returned = expectation(description: "the dialog returned")
        var result: Bool?
        var answersReported = 0
        Task { @MainActor in
            result = await root.showModalDialog(heading: "Your session expired", positiveButtonText: "Dismiss",
                                                onAnswer: { answersReported += 1 })
            returned.fulfill()
        }
        let deadline = Date().addingTimeInterval(2)
        while root.presentedViewController == nil, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 600_000_000)
        let hosted = try XCTUnwrap(root.presentedViewController as? HostedRootView, "the dialog was not presented")
        let tap = try XCTUnwrap(Self.action(named: "positiveButtonAction", in: hosted.hostedRootView),
                                "the dialog has no positive button")

        tap()
        XCTAssertEqual(answersReported, 1, "the tap was not reported as the user's answer")

        await fulfillment(of: [returned], timeout: 2)
        XCTAssertTrue(result ?? false, "the user's Dismiss did not answer true")
        XCTAssertNil(root.presentedViewController, "the answered dialog is still shown")
    }

    /// The user's first tap is the answer: a second tap while the dialog is going away changes nothing and reports
    /// nothing (review U15; `IdentityCreditBalance`'s «Buy credits» then «Maybe later»).
    func testASecondTapWhileTheDialogGoesAwayChangesNoAnswer() async throws {
        let root = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let sheet = UIViewController()
        root.present(sheet, animated: false)
        let ready = Date().addingTimeInterval(2)
        while !sheet.canPresentModalDialog, Date() < ready { try await Task.sleep(nanoseconds: 10_000_000) }
        let returned = expectation(description: "the dialog returned")
        var result: Bool?
        var answer: ((Bool) -> Void)?
        var answersReported = 0
        Task { @MainActor in
            result = await sheet.presentModalDialog(onAnswer: { answersReported += 1 }) { answer = $0; return Text("Credits") }
            returned.fulfill()
        }
        let deadline = Date().addingTimeInterval(2)
        while sheet.presentedViewController == nil, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 600_000_000)

        let tap = try XCTUnwrap(answer, "the dialog was not presented")
        tap(true)
        tap(false)

        await fulfillment(of: [returned], timeout: 2)
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertTrue(result ?? false, "a second tap changed the user's answer")
        XCTAssertEqual(answersReported, 1, "a second tap was reported as another answer")
        XCTAssertIdentical(root.presentedViewController, sheet, "a second tap dismissed the dialog's presenter")
    }

    /// A turn marks the queue answered at the user's tap, so a request while the answered dialog goes away gets its
    /// own turn, and ends the dialog in the queue with the answer (review U16).
    func testATurnAnsweredByTheUserGivesARequestDuringItsCloseItsOwnTurn() async {
        let queue = DetailsDialogQueue()
        queue.request(.sessionExpired([.ctx]))
        let shown = queue.next { _ in true }
        XCTAssertEqual(shown, .sessionExpired([.ctx]))
        let answered = await POIDetailsViewController.runTurn(of: .sessionExpired([.ctx]), from: UIViewController(),
                                                              queue: queue) { _, _, onAnswer in
            onAnswer()
            queue.request(.sessionExpired([.cardsRelay]))
            return true
        }
        XCTAssertTrue(answered)
        XCTAssertEqual(queue.next { _ in true }, .sessionExpired([.cardsRelay]),
                       "a session that ended while the answered dialog went away was lost")
        XCTAssertNil(queue.next { _ in true })
    }

    /// A turn the user did not answer puts the dialog back for its next turn (review U16).
    func testATurnNotAnsweredPutsTheDialogBack() async {
        let queue = DetailsDialogQueue()
        queue.request(.connectionError)
        _ = queue.next { _ in true }
        let answered = await POIDetailsViewController.runTurn(of: .connectionError, from: UIViewController(),
                                                              queue: queue) { _, _, _ in false }
        XCTAssertFalse(answered)
        XCTAssertEqual(queue.next { _ in true }, .connectionError, "an unanswered dialog was dropped")
    }

    /// Each details dialog reports the user's tap to the queue's turn (review U16; SCR-06, SCR-07, Connection Error).
    func testEachDetailsDialogReportsTheUsersTap() async throws {
        for dialog in [DetailsDialog.sessionExpired([.cardsRelay]), .signOutProblem, .connectionError] {
            let root = UIViewController()
            let window = UIWindow(frame: UIScreen.main.bounds)
            window.rootViewController = root
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            let returned = expectation(description: "\(dialog) returned")
            var result: Bool?
            var reported = 0
            Task { @MainActor in
                result = await POIDetailsViewController.show(dialog, from: root, onAnswer: { reported += 1 })
                returned.fulfill()
            }
            let deadline = Date().addingTimeInterval(2)
            while root.presentedViewController == nil, Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            try await Task.sleep(nanoseconds: 600_000_000)
            let hosted = try XCTUnwrap(root.presentedViewController as? HostedRootView, "\(dialog) was not presented")
            let tap = try XCTUnwrap(Self.userButton(in: hosted.hostedRootView), "\(dialog) has no button")

            tap()
            XCTAssertEqual(reported, 1, "\(dialog) did not report the user's tap")

            await fulfillment(of: [returned], timeout: 2)
            XCTAssertTrue(result ?? false, "\(dialog)'s Dismiss did not answer true")
        }
    }

    /// The button the user answers a details dialog with: the legacy dialog's positive button, or the DashUIKit
    /// dialog's primary action.
    private static func userButton(in view: Any) -> (() -> Void)? {
        if let legacy = action(named: "positiveButtonAction", in: view) { return legacy }
        guard let primary = child(named: "primaryAction", in: view) else { return nil }
        return action(named: "handler", in: primary)
    }

    private static func child(named label: String, in value: Any) -> Any? {
        for child in Mirror(reflecting: value).children {
            if child.label == label { return child.value }
            if let found = Self.child(named: label, in: child.value) { return found }
        }
        return nil
    }

    /// The closure stored under `label` in a view, searched through the views it wraps.
    private static func action(named label: String, in value: Any) -> (() -> Void)? {
        for child in Mirror(reflecting: value).children {
            if child.label == label, let action = child.value as? () -> Void { return action }
            if let found = action(named: label, in: child.value) { return found }
        }
        return nil
    }

    /// A dialog whose presenter went away before its turn is not shown and answers `false`, so it waits again
    /// (review U13).
    func testADialogTurnWithNoPresenterShowsNothingAndAnswersFalse() async {
        var shown = false
        let answered = await POIDetailsViewController.answer(of: .connectionError, from: nil,
                                                              show: { _, _, _ in shown = true; return true },
                                                              onAnswer: { })
        XCTAssertFalse(answered, "a dialog with no presenter answered true")
        XCTAssertFalse(shown, "a dialog was shown with no presenter")
    }

    /// A turn with a presenter answers what the dialog answered and passes the answer report through (review U13).
    func testADialogTurnAnswersWhatTheDialogAnswered() async {
        let presenter = UIViewController()
        var reported = 0
        for expected in [true, false] {
            let answered = await POIDetailsViewController.answer(of: .connectionError, from: presenter,
                                                                  show: { _, _, onAnswer in onAnswer(); return expected },
                                                                  onAnswer: { reported += 1 })
            XCTAssertEqual(answered, expected)
        }
        XCTAssertEqual(reported, 2, "the user's answer was not reported to the queue")
    }

    /// `IdentityCreditBalance` shares the async dialog: a low-credit warning that was not shown or not answered stops
    /// the profile write instead of reading as «Maybe later» (precheck P5).
    func testAnUnansweredCreditWarningStopsTheWrite() {
        XCTAssertEqual(IdentityCreditGate.afterWarning(answer: nil, isWarning: true, isEmpty: false), .stop,
                       "an unseen low-credit warning let the write go ahead")
        XCTAssertEqual(IdentityCreditGate.afterWarning(answer: nil, isWarning: false, isEmpty: true), .stop)
        XCTAssertEqual(IdentityCreditGate.afterWarning(answer: false, isWarning: true, isEmpty: false), .proceed)
        XCTAssertEqual(IdentityCreditGate.afterWarning(answer: false, isWarning: false, isEmpty: true), .stop)
        XCTAssertEqual(IdentityCreditGate.afterWarning(answer: true, isWarning: true, isEmpty: false), .topUp)
    }

    func testAnAnsweringDialogThatCannotBePresentedIsUnanswered() async {
        let offWindow = UIViewController()
        let result = await offWindow.presentModalDialog { _ in Text("Couldn't log out") }
        XCTAssertNil(result, "a refused dialog answered \(String(describing: result))")
        XCTAssertNil(offWindow.presentedViewController)
    }

    /// SCR-07's Dismiss is the user's answer, so the dialog is not shown again (review U11).
    func testSignOutProblemDismissIsTheUsersAnswer() {
        var answered: Bool?
        let dialog = cardsRelaySignOutProblemDialog(answer: { answered = $0 })
        dialog.primaryAction.handler()
        XCTAssertTrue(answered == true, "Dismiss did not answer the dialog")
    }

    // MARK: The details' dialog queue (review U1, U4)

    func testASecondSessionExpiredWhileOneIsShownIsNotQueued() {
        let queue = DetailsDialogQueue()
        queue.request(.sessionExpired([.ctx]))
        XCTAssertEqual(queue.next { _ in true }, .sessionExpired([.ctx]))
        queue.request(.sessionExpired([.cardsRelay]))
        XCTAssertNil(queue.next { _ in true }, "a second dialog while one is shown")
        queue.answered()
        XCTAssertNil(queue.next { _ in true }, "the same session-expired dialog was shown twice")
    }

    func testSessionExpiredRequestsWaitingTogetherAreOneDialog() {
        let queue = DetailsDialogQueue()
        queue.request(.sessionExpired([.ctx]))
        queue.request(.sessionExpired([.cardsRelay]))
        XCTAssertEqual(queue.next { _ in true }, .sessionExpired([.ctx, .cardsRelay]))
        queue.answered()
        XCTAssertNil(queue.next { _ in true })
    }

    func testTheSameSignOutProblemIsQueuedOnce() {
        let queue = DetailsDialogQueue()
        queue.request(.signOutProblem)
        queue.request(.signOutProblem)
        XCTAssertEqual(queue.next { _ in true }, .signOutProblem)
        queue.answered()
        XCTAssertNil(queue.next { _ in true })
    }

    func testAWaitingDialogWhoseReasonNoLongerHoldsIsDroppedAndTheNextOneIsShown() {
        let queue = DetailsDialogQueue()
        queue.request(.sessionExpired([.cardsRelay]))
        queue.request(.signOutProblem)
        let next = queue.next { $0 != .sessionExpired([.cardsRelay]) }
        XCTAssertEqual(next, .signOutProblem, "a session-expired dialog over a signed-in provider")
        queue.answered()
        XCTAssertNil(queue.next { _ in true })
    }

    func testDialogsAreShownOneAfterAnotherInTheirOrder() {
        let queue = DetailsDialogQueue()
        queue.request(.signOutProblem)
        queue.request(.connectionError)
        XCTAssertEqual(queue.next { _ in true }, .signOutProblem)
        queue.answered()
        XCTAssertEqual(queue.next { _ in true }, .connectionError)
    }

    func testADialogWhoseShowingWasRefusedIsShownNextBeforeTheOthers() {
        let queue = DetailsDialogQueue()
        queue.request(.sessionExpired([.cardsRelay]))
        queue.request(.connectionError)
        XCTAssertEqual(queue.next { _ in true }, .sessionExpired([.cardsRelay]))
        queue.putBack()
        XCTAssertTrue(queue.hasWaiting)
        XCTAssertFalse(queue.isShowing)
        XCTAssertEqual(queue.next { _ in true }, .sessionExpired([.cardsRelay]), "the refused dialog was lost")
        queue.answered()
        XCTAssertEqual(queue.next { _ in true }, .connectionError)
    }

    /// A provider whose session ended while «Your session expired» was shown goes back with that dialog, so it is not
    /// dropped when the shown provider is signed in again (review U10).
    func testASessionExpiredRequestedWhileOneIsShownGoesBackWithIt() {
        let queue = DetailsDialogQueue()
        queue.request(.sessionExpired([.ctx]))
        XCTAssertEqual(queue.next { _ in true }, .sessionExpired([.ctx]))
        queue.request(.sessionExpired([.cardsRelay]))
        queue.putBack()
        let next = queue.next { dialog in
            guard case .sessionExpired(let providers) = dialog else { return true }
            return providers.contains(.cardsRelay)
        }
        XCTAssertEqual(next, .sessionExpired([.ctx, .cardsRelay]), "the CardsRelay reason was lost on the put-back")
    }

    /// A dialog requested after the user answered the shown one, while it is still going away, gets its own turn: it
    /// is neither merged into the answered dialog nor dropped as its duplicate (review U14).
    func testADialogRequestedAfterTheUserAnsweredTheShownOneGetsItsOwnTurn() {
        let cases: [(shown: DetailsDialog, requested: DetailsDialog)] = [
            (.sessionExpired([.ctx]), .sessionExpired([.cardsRelay])),
            (.connectionError, .connectionError),
            (.signOutProblem, .signOutProblem),
        ]
        for (shown, requested) in cases {
            let queue = DetailsDialogQueue()
            queue.request(shown)
            XCTAssertEqual(queue.next { _ in true }, shown)
            queue.shownWasAnswered()
            queue.request(requested)
            queue.finish(answered: true)
            XCTAssertEqual(queue.next { _ in true }, requested, "\(requested) was lost after \(shown) was answered")
        }
    }

    /// Before the user answers, a second request still joins the shown dialog (review U10).
    func testADialogRequestedBeforeTheUserAnsweredJoinsTheShownOne() {
        let queue = DetailsDialogQueue()
        queue.request(.connectionError)
        XCTAssertEqual(queue.next { _ in true }, .connectionError)
        queue.request(.connectionError)
        queue.shownWasAnswered()
        queue.finish(answered: true)
        XCTAssertNil(queue.next { _ in true }, "a dialog the user read was shown again")
    }

    /// An answered dialog is done; one that ended without the user's answer waits for its next turn (review U11).
    func testAFinishedDialogIsDoneOnlyWhenTheUserAnsweredIt() {
        let queue = DetailsDialogQueue()
        queue.request(.signOutProblem)
        queue.request(.connectionError)
        XCTAssertEqual(queue.next { _ in true }, .signOutProblem)
        queue.finish(answered: false)
        XCTAssertEqual(queue.next { _ in true }, .signOutProblem, "a dialog the user did not answer was dropped")
        queue.finish(answered: true)
        XCTAssertEqual(queue.next { _ in true }, .connectionError, "an answered dialog was shown again")
    }

    // MARK: Whether a waiting dialog still holds (review U7)

    func testSessionExpiredHoldsWhileTheCardsRelayRemovalIsPending() async {
        let viewModel = await makeViewModel()
        cardsRelay.email = nil
        cardsRelay.isRemovalPending = true
        await mainQueueTurn()
        XCTAssertTrue(viewModel.dialogStillHolds(.sessionExpired([.cardsRelay])),
                      "«Your session expired» was dropped for a session that only failed to leave the device")
    }

    func testSessionExpiredIsDroppedOnceCardsRelayIsSignedInAgain() async {
        let viewModel = await makeViewModel()
        XCTAssertFalse(viewModel.dialogStillHolds(.sessionExpired([.cardsRelay])))
    }

    func testSessionExpiredHoldsWhileCardsRelayIsSignedOut() async {
        cardsRelay.isUserSignedIn = false
        let viewModel = await makeViewModel()
        XCTAssertTrue(viewModel.dialogStillHolds(.sessionExpired([.cardsRelay])))
    }

    func testSessionExpiredForCTXHoldsWhileCTXIsSignedOut() async {
        ctx.isUserSignedIn = false
        let viewModel = await makeViewModel()
        XCTAssertTrue(viewModel.dialogStillHolds(.sessionExpired([.ctx])))
        ctx.isUserSignedIn = true
        XCTAssertFalse(viewModel.dialogStillHolds(.sessionExpired([.ctx])))
    }

    func testSessionExpiredForTwoProvidersHoldsWhileEitherHasNoLiveSession() async {
        ctx.isUserSignedIn = true
        cardsRelay.isRemovalPending = true
        let viewModel = await makeViewModel()
        await mainQueueTurn()
        XCTAssertTrue(viewModel.dialogStillHolds(.sessionExpired([.ctx, .cardsRelay])))
    }

    func testSignOutProblemHoldsWhileLogOutIsShownAndConnectionErrorAlways() async {
        cardsRelay.isRemovalPending = true
        let viewModel = await makeViewModel()
        await mainQueueTurn()
        XCTAssertTrue(viewModel.dialogStillHolds(.signOutProblem))
        XCTAssertTrue(viewModel.dialogStillHolds(.connectionError))
        cardsRelay.isUserSignedIn = false
        cardsRelay.isRemovalPending = false
        await mainQueueTurn()
        XCTAssertFalse(viewModel.dialogStillHolds(.signOutProblem))
    }

    // MARK: - Choice, order, Buy and the duplicate line (AC-03, AC-06, AC-07, AC-09, AC-10, AC-11, AC-12)

    /// One provider entry of a merchant's explore data.
    private struct Entry {
        var id: String
        var percent = 0
        var type = "min-max"
        var isEnabled: Bool? = true
    }

    private func detailsViewModel(entries: [Entry],
                                  offered: OfferedGiftCardProviders? = nil,
                                  deeplink: String? = nil,
                                  duplicateNote: CardsRelayEntryPicker.DuplicateNote? = nil,
                                  merchantId: String = "merchant-details") async -> POIDetailsViewModel {
        var merchantData = ExplorePointOfUse.Merchant(
            merchantId: merchantId, paymentMethod: .giftCard, type: .online, deeplink: deeplink,
            savingsBasisPoints: 0, denominationsType: "range", denominations: [], redeemType: "online",
            giftCardProviders: entries.map {
                .init(providerId: $0.id, savingsPercentage: $0.percent, denominationsType: $0.type, sourceId: nil,
                      isEnabled: $0.isEnabled)
            })
        merchantData.duplicateNote = duplicateNote
        let point = ExplorePointOfUse(
            id: 0, name: "Test Merchant", category: .merchant(merchantData),
            active: true, city: nil, territory: nil,
            address1: nil, address2: nil, address3: nil, address4: nil, latitude: nil, longitude: nil,
            website: nil, phone: nil, logoLocation: nil, coverImage: nil, source: nil)
        let snapshot = offered ?? OfferedGiftCardProviders(network: .testnet, piggyCardsRestricted: false)
        let dependencies = POIDetailsViewModel.Dependencies(ctx: ctx, cardsRelay: cardsRelay,
                                                            canOpenURL: { _ in true }, offered: snapshot)
        let viewModel = POIDetailsViewModel(merchant: point, dependencies: dependencies)
        await mainQueueTurn()
        return viewModel
    }

    // AC-03: order and default

    func testCardsRelayIsTheLastRowAndTheFirstChoosableRowIsChosen() async {
        let viewModel = await detailsViewModel(entries: [Entry(id: "ctx", percent: 5),
                                                         Entry(id: "cardsrelay", percent: 10)])
        XCTAssertEqual(viewModel.sortedProviders, [.ctx, .cardsRelay], "CardsRelay outranked CTX by its discount")
        XCTAssertEqual(viewModel.selectedProvider, .ctx)
        XCTAssertTrue(viewModel.isChoosable(.cardsRelay))
    }

    func testCTXAndPiggyCardsKeepTheirDiscountOrderAndCardsRelayIsAppendedLast() async {
        let viewModel = await detailsViewModel(entries: [Entry(id: "cardsrelay", percent: 20),
                                                         Entry(id: "ctx", percent: 5),
                                                         Entry(id: "piggycards", percent: 8)])
        XCTAssertEqual(viewModel.sortedProviders, [.piggyCards, .ctx, .cardsRelay])
        XCTAssertEqual(viewModel.selectedProvider, .piggyCards)
    }

    func testCardsRelayIsTheDefaultOnlyWhenItIsTheOnlyChoosableProvider() async {
        let alone = await detailsViewModel(entries: [Entry(id: "cardsrelay", percent: 10)])
        XCTAssertEqual(alone.selectedProvider, .cardsRelay)
        XCTAssertFalse(alone.showProviderPicker)

        let restricted = OfferedGiftCardProviders(network: .testnet, piggyCardsRestricted: true)
        let afterRestriction = await detailsViewModel(
            entries: [Entry(id: "piggycards", percent: 8), Entry(id: "cardsrelay", percent: 10)], offered: restricted)
        XCTAssertEqual(afterRestriction.selectedProvider, .cardsRelay)
        XCTAssertEqual(afterRestriction.sortedProviders, [.cardsRelay])
    }

    func testTheRestrictedRegionComesFromTheInjectedSnapshotNotTheSingleton() async {
        let restricted = OfferedGiftCardProviders(network: .testnet, piggyCardsRestricted: true)
        let viewModel = await detailsViewModel(entries: [Entry(id: "ctx", percent: 5), Entry(id: "piggycards", percent: 8)],
                                               offered: restricted)
        XCTAssertEqual(viewModel.sortedProviders, [.ctx], "PiggyCards stayed although the snapshot restricts it")
        XCTAssertEqual(viewModel.selectedProvider, .ctx)
    }

    // AC-06: a disabled CardsRelay entry is refused by the one selection function

    func testADisabledCardsRelayEntryIsARowButNeverChoosableNorTheDefault() async {
        for mark in [false, nil] as [Bool?] {
            let viewModel = await detailsViewModel(entries: [Entry(id: "ctx", percent: 0),
                                                             Entry(id: "cardsrelay", percent: 10, isEnabled: mark)])
            XCTAssertEqual(viewModel.sortedProviders, [.ctx, .cardsRelay], "mark \(String(describing: mark))")
            XCTAssertFalse(viewModel.isChoosable(.cardsRelay), "mark \(String(describing: mark))")
            XCTAssertTrue(viewModel.isChoosable(.ctx))
            XCTAssertEqual(viewModel.selectedProvider, .ctx)
        }
    }

    func testTappingADisabledCardsRelayRowKeepsTheCurrentChoice() async {
        for mark in [false, nil] as [Bool?] {
            let viewModel = await detailsViewModel(entries: [Entry(id: "ctx"),
                                                             Entry(id: "cardsrelay", isEnabled: mark)])
            viewModel.selectProvider(.cardsRelay)
            await mainQueueTurn()
            XCTAssertEqual(viewModel.selectedProvider, .ctx, "mark \(String(describing: mark))")
            XCTAssertEqual(viewModel.buyAction, .buyGiftCard(.ctx), "mark \(String(describing: mark))")
        }
    }

    func testARestoredOrRepeatedSelectionOfADisabledCardsRelayEntryIsRefused() async {
        let viewModel = await detailsViewModel(entries: [Entry(id: "ctx"), Entry(id: "cardsrelay", isEnabled: false)])
        viewModel.selectProvider(.ctx)
        viewModel.selectProvider(.cardsRelay)
        viewModel.selectProvider(.cardsRelay)
        XCTAssertEqual(viewModel.selectedProvider, .ctx)
        XCTAssertFalse(viewModel.showsLoginRow && viewModel.loginRowText?.hasPrefix("CardsRelay") == true,
                       "the disabled provider's session row was observed")
    }

    func testAnEnabledCardsRelayRowCanBeChosenAndLeft() async {
        let viewModel = await detailsViewModel(entries: [Entry(id: "ctx"), Entry(id: "cardsrelay")])
        viewModel.selectProvider(.cardsRelay)
        XCTAssertEqual(viewModel.selectedProvider, .cardsRelay)
        viewModel.selectProvider(.ctx)
        XCTAssertEqual(viewModel.selectedProvider, .ctx)
    }

    /// One rule for every provider: a CTX whose only entry is marked disabled cannot be chosen,
    /// as a disabled CardsRelay entry; the enabled CardsRelay row is chosen instead.
    func testACTXEntryWithAFalseMarkCannotBeChosen() async {
        let viewModel = await detailsViewModel(entries: [Entry(id: "ctx", isEnabled: false),
                                                         Entry(id: "cardsrelay", isEnabled: true)])
        XCTAssertFalse(viewModel.isChoosable(.ctx))
        XCTAssertEqual(viewModel.selectedProvider, .cardsRelay)
        viewModel.selectProvider(.ctx)
        XCTAssertEqual(viewModel.selectedProvider, .cardsRelay)
    }

    // AC-07: nothing chosen, Buy does nothing

    func testAMerchantWhoseOnlyProviderIsADisabledCardsRelayEntryHasNothingChosenAndNoBuy() async {
        for mark in [false, nil] as [Bool?] {
            let viewModel = await detailsViewModel(entries: [Entry(id: "cardsrelay", isEnabled: mark)],
                                                   deeplink: "https://example.com/gift")
            XCTAssertTrue(viewModel.showsProviderBlock, "mark \(String(describing: mark))")
            XCTAssertEqual(viewModel.sortedProviders, [.cardsRelay])
            XCTAssertNil(viewModel.selectedProvider, "mark \(String(describing: mark))")
            XCTAssertEqual(viewModel.buyAction, POIDetailsViewModel.BuyAction.none,
                           "Buy fell back to the merchant's link or a sign-in")
            XCTAssertFalse(viewModel.providerAllowsBuy)
            XCTAssertFalse(viewModel.showsLoginRow)
        }
    }

    func testADisabledOnlyMerchantOffersNoLogOutToAWalletUserSignedInToCardsRelay() async {
        XCTAssertTrue(cardsRelay.isUserSignedIn)
        let viewModel = await detailsViewModel(entries: [Entry(id: "cardsrelay", isEnabled: false)],
                                               deeplink: "https://example.com/gift")
        XCTAssertNil(viewModel.selectedProvider)
        XCTAssertFalse(viewModel.showsLoginRow, "a Log Out row was offered with nothing chosen")
        XCTAssertNil(viewModel.loginRowText)
        XCTAssertEqual(viewModel.buyAction, POIDetailsViewModel.BuyAction.none)
        XCTAssertEqual(cardsRelay.signOutCalls, 0)
    }

    func testAMerchantWhoseOtherProviderIsRestrictedIsDisabledOnlyToo() async {
        let restricted = OfferedGiftCardProviders(network: .testnet, piggyCardsRestricted: true)
        let viewModel = await detailsViewModel(
            entries: [Entry(id: "piggycards", percent: 8), Entry(id: "cardsrelay", isEnabled: false)],
            offered: restricted, deeplink: "https://example.com/gift")
        XCTAssertEqual(viewModel.sortedProviders, [.cardsRelay])
        XCTAssertNil(viewModel.selectedProvider)
        XCTAssertEqual(viewModel.buyAction, POIDetailsViewModel.BuyAction.none)
        XCTAssertFalse(viewModel.showsLoginRow)
    }

    // AC-09: Buy with CardsRelay chosen

    func testBuyWithAnEnabledCardsRelayChosenSignsInWhenSignedOutAndBuysWhenSignedIn() async {
        cardsRelay.isUserSignedIn = false
        cardsRelay.email = nil
        let signedOut = await detailsViewModel(entries: [Entry(id: "cardsrelay")], deeplink: "https://example.com/gift")
        XCTAssertEqual(signedOut.buyAction, .signIn(.cardsRelay))

        cardsRelay.isUserSignedIn = true
        let signedIn = await detailsViewModel(entries: [Entry(id: "cardsrelay")], deeplink: "https://example.com/gift")
        XCTAssertEqual(signedIn.buyAction, .buyGiftCard(.cardsRelay))
    }

    func testChoosingCTXOnTheSameMerchantGivesCTXsOwnBuy() async {
        let viewModel = await detailsViewModel(entries: [Entry(id: "ctx", percent: 5), Entry(id: "cardsrelay")])
        viewModel.selectProvider(.cardsRelay)
        await mainQueueTurn()
        XCTAssertEqual(viewModel.buyAction, .buyGiftCard(.cardsRelay))
        viewModel.selectProvider(.ctx)
        await mainQueueTurn()
        XCTAssertEqual(viewModel.buyAction, .buyGiftCard(.ctx))
    }

    // AC-10: mainnet and devnet

    func testAMainnetSnapshotHasTheCardsRelayRow() async {
        let mainnet = OfferedGiftCardProviders(network: .mainnet, piggyCardsRestricted: false)
        let only = await detailsViewModel(entries: [Entry(id: "cardsrelay", percent: 10)], offered: mainnet)
        XCTAssertEqual(only.sortedProviders, [.cardsRelay])
        XCTAssertTrue(only.showsProviderBlock)
    }

    func testADevnetSnapshotHasNoCardsRelayRowEvenWhenTheMerchantListsOne() async {
        let devnet = OfferedGiftCardProviders(network: .devnet, piggyCardsRestricted: false)
        let withCTX = await detailsViewModel(entries: [Entry(id: "ctx", percent: 5), Entry(id: "cardsrelay", percent: 10)],
                                             offered: devnet)
        XCTAssertEqual(withCTX.sortedProviders, [.ctx])
        XCTAssertEqual(withCTX.selectedProvider, .ctx)
        XCTAssertFalse(withCTX.showProviderPicker)

        let only = await detailsViewModel(entries: [Entry(id: "cardsrelay", percent: 10)], offered: devnet)
        XCTAssertFalse(only.showsProviderBlock)
        XCTAssertNil(only.selectedProvider)
    }

    // AC-11: a merchant without CardsRelay is as on develop

    func testAMerchantWithoutCardsRelayKeepsItsRowsOrderAndDefault() async {
        let ctxOnly = await detailsViewModel(entries: [Entry(id: "ctx", percent: 5)])
        XCTAssertEqual(ctxOnly.sortedProviders, [.ctx])
        XCTAssertEqual(ctxOnly.selectedProvider, .ctx)
        XCTAssertFalse(ctxOnly.showProviderPicker)
        let both = await detailsViewModel(entries: [Entry(id: "ctx", percent: 5), Entry(id: "piggycards", percent: 8)])
        XCTAssertEqual(both.sortedProviders, [.piggyCards, .ctx])
        XCTAssertEqual(both.selectedProvider, .piggyCards)
        XCTAssertTrue(both.showProviderPicker)
        // No PiggyCards session in this test: Buy follows the chosen PiggyCards and asks to sign in to it.
        XCTAssertEqual(both.buyAction, .signIn(.piggyCards))
    }

    // AC-12: one duplicate line per opening

    /// Every CardsRelay line the app logger wrote while `body` ran.
    private func capturedLines(_ body: () async -> Void) async -> [String] {
        let capture = CapturingLogger(marker: CardsRelayLog.prefix)
        DDLog.add(capture, with: .all)
        defer { DDLog.remove(capture) }
        await body()
        try? await Task.sleep(nanoseconds: 300_000_000)
        DDLog.flushLog()
        return capture.texts
    }

    func testOpeningAMerchantWithADuplicateNoteWritesExactlyOneLinePerOpening() async {
        let note = CardsRelayEntryPicker.DuplicateNote(keptKind: .range, keptIsEnabled: false, droppedCount: 1)
        let lines = await capturedLines {
            _ = await detailsViewModel(entries: [Entry(id: "ctx"), Entry(id: "cardsrelay", isEnabled: false)],
                                       duplicateNote: note, merchantId: "explore-dup-17")
        }
        let own = lines.filter { $0.contains("explore-dup-17") }
        XCTAssertEqual(own.count, 1, "lines: \(lines)")
        XCTAssertTrue(own.first?.hasPrefix(CardsRelayLog.prefix) == true, "lines: \(lines)")
        XCTAssertTrue(own.first?.contains("kept=range") == true, "lines: \(own)")
        XCTAssertTrue(own.first?.contains("enabled=false") == true, "lines: \(own)")

        let reopened = await capturedLines {
            _ = await detailsViewModel(entries: [Entry(id: "ctx"), Entry(id: "cardsrelay", isEnabled: false)],
                                       duplicateNote: note, merchantId: "explore-dup-17")
            _ = await detailsViewModel(entries: [Entry(id: "ctx"), Entry(id: "cardsrelay", isEnabled: false)],
                                       duplicateNote: note, merchantId: "explore-dup-17")
        }
        XCTAssertEqual(reopened.filter { $0.contains("explore-dup-17") }.count, 2, "one line per opening")
    }

    func testTheDuplicateLineNamesTheKeptKindAndNothingAboutTheWalletUser() async {
        let note = CardsRelayEntryPicker.DuplicateNote(keptKind: .fixed, keptIsEnabled: true, droppedCount: 2)
        let lines = await capturedLines {
            _ = await detailsViewModel(entries: [Entry(id: "cardsrelay", type: "fixed")], duplicateNote: note,
                                       merchantId: "explore-dup-18")
        }
        let own = lines.filter { $0.contains("explore-dup-18") }
        XCTAssertEqual(own.count, 1, "lines: \(lines)")
        XCTAssertTrue(own.first?.contains("kept=fixed") == true, "lines: \(own)")
        XCTAssertTrue(own.first?.contains("enabled=true") == true, "lines: \(own)")
        for secret in ["user@example.com", "u******@example.com", "signedIn", "email"] {
            XCTAssertFalse(own.first?.contains(secret) == true, "the line holds \(secret)")
        }
    }

    /// Guard: no note, no line.
    func testAMerchantWithoutADuplicateNoteWritesNoLine() async {
        let lines = await capturedLines {
            _ = await detailsViewModel(entries: [Entry(id: "ctx"), Entry(id: "cardsrelay")], merchantId: "explore-dup-19")
        }
        XCTAssertTrue(lines.filter { $0.contains("explore-dup-19") }.isEmpty, "lines: \(lines)")
    }
}

/// The root view a presented hosting controller shows, whatever its type.
@MainActor
private protocol HostedRootView {
    var hostedRootView: Any { get }
}

extension UIHostingController: HostedRootView {
    var hostedRootView: Any { rootView }
}
