//
//  ReceiveAmountRequestTests.swift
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

import Combine
import SwiftDashSDK
import DashUIKit
import SwiftUI
import XCTest
@testable import dashpay

/// Specify amount on Shielded, Platform and Identity: the request is
/// `dash:<address-or-ID>?amount=<DASH>`, the amount formatted exactly as Core's.
@MainActor
final class ReceiveAmountRequestTests: XCTestCase {

    // MARK: Fixtures

    private static let platformMainnet = "dash1krma5z3ttj75la4m93xcndna9ullamq9y5e9n5rs"
    private static let platformTestnet = "tdash1krma5z3ttj75la4m93xcndna9ullamq9y5fzq2j7"

    /// DIP-0018 shielded display form: `0x10` + 43 raw Orchard bytes.
    private static func shielded(hrp: String) throws -> String {
        let payload = Data([0x10]) + Data((0..<43).map { UInt8($0 * 5) })
        return try XCTUnwrap(Bech32m.encode(hrp: hrp, data: payload))
    }

    private static let identityId = Data((1...32).map { UInt8($0) })
    private static var identityIdBase58: String { ScriptAddressCodec.base58Encode(identityId) }

    private func request(_ address: String, _ duffs: UInt64,
                         option: ReceiveOption = .platform) -> OptionAmountRequestModel {
        OptionAmountRequestModel(address: address, amount: duffs, option: option)
    }

    // MARK: Payload per option

    func testPlatformPayloadMainnetAndTestnet() {
        XCTAssertEqual(request(Self.platformMainnet, 1_234_567_890).paymentAddressOrRequestToShare(),
                       "dash:\(Self.platformMainnet)?amount=12.3456789")
        XCTAssertEqual(request(Self.platformTestnet, 1_234_567_890).paymentAddressOrRequestToShare(),
                       "dash:\(Self.platformTestnet)?amount=12.3456789")
    }

    func testShieldedPayloadMainnetAndTestnet() throws {
        for hrp in ["dash", "tdash"] {
            let address = try Self.shielded(hrp: hrp)
            XCTAssertEqual(request(address, 25_000_000, option: .shielded).paymentAddressOrRequestToShare(),
                           "dash:\(address)?amount=0.25")
        }
    }

    func testIdentityPayloadCarriesTheBareBase58Id() {
        let id = Self.identityIdBase58
        XCTAssertEqual(request(id, 1_234_567_890, option: .identity).paymentAddressOrRequestToShare(),
                       "dash:\(id)?amount=12.3456789")
    }

    /// Smallest and largest amounts: no exponent, no trailing zeros, nothing
    /// but `amount=` after the address (no fiat, no username).
    func testAmountFormattingAtTheEdges() {
        let a = Self.platformMainnet
        XCTAssertEqual(request(a, 1).paymentAddressOrRequestToShare(), "dash:\(a)?amount=0.00000001")
        XCTAssertEqual(request(a, 100_000_000).paymentAddressOrRequestToShare(), "dash:\(a)?amount=1")
        XCTAssertEqual(request(a, 2_100_000_000_000_000).paymentAddressOrRequestToShare(),
                       "dash:\(a)?amount=21000000")
        XCTAssertEqual(request(a, 2_099_999_999_999_999).paymentAddressOrRequestToShare(),
                       "dash:\(a)?amount=20999999.99999999")
    }

    /// The scanner on the current network reads the amount back from a
    /// Platform and a Shielded request.
    func testSendReadsTheAmountBackForPlatformAndShielded() throws {
        let hrp = Bech32m.platformHrp(mainnet: WalletEnvironment.isMainnet)
        let platform = hrp == "dash" ? Self.platformMainnet : Self.platformTestnet
        for address in [platform, try Self.shielded(hrp: hrp)] {
            let parsed = ParsedPaymentURI.parse(
                paymentString: request(address, 1_234_567_890).paymentAddressOrRequestToShare())
            XCTAssertEqual(parsed.address, address)
            XCTAssertEqual(parsed.amount, 1_234_567_890)
        }
    }

    // MARK: What the sheet shows

    func testSheetShowsTheValueWithTheCaptionOfItsOption() {
        let platform = request(Self.platformMainnet, 1)
        XCTAssertEqual(platform.paymentAddress, Self.platformMainnet)
        XCTAssertEqual(platform.addressCaption, String(localized: "Your DASH address", comment: ""))
        XCTAssertNil(platform.username)
        XCTAssertNotNil(platform.qrCodeImage)

        let identity = request(Self.identityIdBase58, 1, option: .identity)
        XCTAssertEqual(identity.paymentAddress, Self.identityIdBase58)
        XCTAssertEqual(identity.addressCaption, String(localized: "Identity ID", comment: ""))
    }

    /// Copy puts the whole request on the pasteboard, as Core's sheet does.
    func testCopyCopiesTheRequest() {
        let model = request(Self.platformMainnet, 100_000_000)
        UIPasteboard.general.string = nil
        model.copyAddressToPasteboard()
        XCTAssertEqual(UIPasteboard.general.string, "dash:\(Self.platformMainnet)?amount=1")
    }

    /// The sheet's own balance check reads Core addresses only; on these rails
    /// the landing's receipt is what closes it.
    func testTheSheetsOwnReceivedCheckNeverFires() {
        XCTAssertNil(request(Self.platformMainnet, 1).requestAmountReceivedInfoIfReceived())
    }

    // MARK: Enabled state per option

    func testSpecifyAmountIsOfferedOnEveryOptionWithAnAddress() throws {
        let model = PaymentsLandingViewModel.makeForPreview(
            activeTab: .receive,
            coreAddress: "XyZ8kFqW3nR5tHmB2vJcL7pQaS4dEuG9wN",
            platformAddress: Self.platformMainnet,
            shieldedState: .ready(.fresh(try Self.shielded(hrp: "dash"))))
        model.updateReceiveState(
            isAdvancedMode: true,
            identity: try XCTUnwrap(ReceiveIdentity(identityId: Self.identityId, username: "alice")))

        for option in ReceiveOption.allCases {
            model.network = option
            XCTAssertTrue(model.canSpecifyAmount, "\(option)")
        }
    }

    func testSpecifyAmountIsNotOfferedWithoutAnAddressOrId() {
        let model = PaymentsLandingViewModel.makeForPreview(
            activeTab: .receive, coreAddress: nil, platformAddress: nil, shieldedState: .ready(.notReady))
        model.updateReceiveState(isAdvancedMode: true, identity: nil)

        for option in ReceiveOption.allCases {
            model.network = option
            XCTAssertFalse(model.canSpecifyAmount, "\(option)")
        }
    }

    // MARK: The request the landing builds

    func testLandingSendsTheRequestToTheSelectedOption() throws {
        let shielded = try Self.shielded(hrp: "dash")
        let model = PaymentsLandingViewModel.makeForPreview(
            activeTab: .receive, platformAddress: Self.platformMainnet, shieldedState: .ready(.fresh(shielded)))
        model.updateReceiveState(
            isAdvancedMode: true,
            identity: try XCTUnwrap(ReceiveIdentity(identityId: Self.identityId, username: "alice")))

        let expected: [ReceiveOption: String] = [
            .platform: Self.platformMainnet,
            .shielded: shielded,
            .identity: Self.identityIdBase58,
        ]
        for (option, address) in expected {
            model.network = option
            XCTAssertEqual(
                model.amountRequestDestination,
                .option(option, address: address, isShieldedFallback: false),
                "\(option)")
        }
    }

    /// The permanent shielded address is marked as such in the request's
    /// destination, and only there: another option selected meanwhile is not.
    func testOnlyTheShieldedFallbackMarksItsDestination() throws {
        let shielded = try Self.shielded(hrp: "dash")
        for (state, isFallback) in [
            (ShieldedReceiveSessionState.ready(.fallback(shielded)), true),
            (.ready(.fresh(shielded)), false),
        ] {
            for option in [ReceiveOption.shielded, .platform] {
                let model = PaymentsLandingViewModel.makeForPreview(
                    activeTab: .receive, network: option, platformAddress: Self.platformMainnet, shieldedState: state)
                let address = option == .shielded ? shielded : Self.platformMainnet
                XCTAssertEqual(
                    model.amountRequestDestination,
                    .option(option, address: address, isShieldedFallback: isFallback && option == .shielded),
                    "\(option), fallback \(isFallback)")
            }
        }
    }

    /// Core keeps its own model, which adds the fiat and username parameters.
    func testLandingLeavesCoreToItsOwnModel() {
        let model = PaymentsLandingViewModel.makeForPreview(activeTab: .receive, network: .core)
        XCTAssertEqual(model.amountRequestDestination, .core)
    }

    /// The host compares the destination captured when the amount step opened
    /// with the current one, and presents nothing when they differ. A Shielded
    /// destination must never compare equal to Core, or a lost Shielded address
    /// would become a Core request.
    func testAChangedOrLostDestinationDoesNotMatchTheOneCaptured() throws {
        let model = PaymentsLandingViewModel.makeForPreview(
            activeTab: .receive, network: .shielded, shieldedState: .ready(.fresh(try Self.shielded(hrp: "dash"))))
        let captured = try XCTUnwrap(model.amountRequestDestination)

        model.network = .core
        XCTAssertNotEqual(model.amountRequestDestination, captured)

        model.network = .platform
        XCTAssertNotEqual(model.amountRequestDestination, captured)

        let withoutAddress = PaymentsLandingViewModel.makeForPreview(
            activeTab: .receive, network: .shielded, shieldedState: .ready(.notReady))
        XCTAssertNil(withoutAddress.amountRequestDestination)
    }

    // MARK: A receipt closes the request on every option

    /// The landing on `option`, in a navigation controller on screen.
    private func landing(on option: ReceiveOption) throws
        -> (PaymentsLandingHostingController, UINavigationController, PaymentsLandingViewModel, UIWindow) {
        let model = PaymentsLandingViewModel.makeForPreview(
            activeTab: .receive,
            platformAddress: Self.platformMainnet,
            shieldedState: .ready(.fresh(try Self.shielded(hrp: "dash"))))
        model.updateReceiveState(
            isAdvancedMode: true,
            identity: try XCTUnwrap(ReceiveIdentity(identityId: Self.identityId, username: "alice")))
        model.network = option
        XCTAssertNotNil(model.amountRequestDestination, "\(option)")

        let (landing, navigation, window) = try onScreen(model)
        return (landing, navigation, model, window)
    }

    private func onScreen(_ model: PaymentsLandingViewModel) throws
        -> (PaymentsLandingHostingController, UINavigationController, UIWindow) {
        let landing = PaymentsLandingHostingController(activeTab: .receive, viewModel: model)
        let navigation = UINavigationController(rootViewController: landing)
        // A window outside the app's scene is never drawn, so its push and pop
        // animations never finish and the next push is dropped.
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        addTeardownBlock { @MainActor in
            window.isHidden = true
            previousKeyWindow?.makeKey()
        }
        return (landing, navigation, window)
    }

    private func waitUntil(
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out: \(message)", file: file, line: line)
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func receipt(on option: ReceiveOption, id: String = "first") -> ReceiveReceipt {
        ReceiveReceipt(
            id: "receipt-\(option)-\(id)", rail: option, amountDuffs: 100_000_000,
            receivedAt: Date(timeIntervalSince1970: 1_793_000_000), memo: nil, transactionId: nil)
    }

    /// Pushes the amount step and waits until its push has finished: UIKit
    /// drops a pop sent while the push is still running.
    private func pushAmountStep(
        _ landing: PaymentsLandingHostingController,
        _ navigation: UINavigationController
    ) async throws {
        // A push sent before the landing has appeared leaves the step out of
        // the window, and nothing presented from it would open.
        try await waitUntil("landing on screen") { landing.isSurfaceOnScreen }
        landing.pushSpecifyAmount()
        try await waitUntil("amount step") {
            navigation.topViewController is SpecifyAmountViewController
                && navigation.topViewController?.viewIfLoaded?.window != nil
                && navigation.transitionCoordinator == nil
        }
    }

    /// The request sheet is gone and the pop back to the landing has finished:
    /// UIKit drops a push sent while a transition is still running.
    private func waitUntilBackOnLanding(
        _ landing: PaymentsLandingHostingController,
        _ navigation: UINavigationController,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await waitUntil("sheet closed, \(message)", file: file, line: line) { navigation.presentedViewController == nil }
        try await waitUntil("back on the landing, \(message)", file: file, line: line) {
            navigation.topViewController === landing && navigation.transitionCoordinator == nil
        }
    }

    /// Pushes the amount step and submits an amount: the request sheet opens.
    private func openRequest(
        _ landing: PaymentsLandingHostingController,
        _ navigation: UINavigationController
    ) async throws {
        try await pushAmountStep(landing, navigation)
        let step = try XCTUnwrap(navigation.topViewController as? SpecifyAmountViewController)
        landing.specifyAmountViewController(step, didInput: 100_000_000)
        // Fully on screen: a dismiss sent while the sheet is still being
        // presented is dropped.
        try await waitUntil("request sheet") {
            guard let sheet = navigation.presentedViewController as? RequestAmountHostingController else { return false }
            return !sheet.isBeingPresented && navigation.transitionCoordinator == nil
        }
    }

    /// Whether the landing was on screen each time the toast was raised. The
    /// toast clears its own flag, so the raise is recorded, not sampled.
    private final class ToastLog {
        var landingOnScreen: [Bool] = []
        var subscription: AnyCancellable?
    }

    private func recordToasts(
        _ landing: PaymentsLandingHostingController,
        _ model: PaymentsLandingViewModel
    ) -> ToastLog {
        let log = ToastLog()
        log.subscription = model.$showsDestinationChangedToast
            .filter { $0 }
            .sink { [weak log, weak landing] _ in log?.landingOnScreen.append(landing?.isSurfaceOnScreen == true) }
        return log
    }

    private func assertOneToast(
        _ log: ToastLog,
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await waitUntil("toast, \(message)", file: file, line: line) { !log.landingOnScreen.isEmpty }
        XCTAssertEqual(log.landingOnScreen, [true], message, file: file, line: line)
    }

    func testAReceiptClosesTheRequestSheetAndTheAmountStepOnEveryNewOption() async throws {
        for option in [ReceiveOption.shielded, .platform, .identity] {
            let (landing, navigation, model, window) = try landing(on: option)
            try await openRequest(landing, navigation)

            model.acceptReceipt(receipt(on: option))
            try await waitUntilBackOnLanding(landing, navigation, "first receipt, \(option)")

            // With the receipt dealt with, the request opens again, and the
            // observers the receipt removed are armed anew: a second receipt
            // closes the reopened request too.
            model.finishReceiving()
            try await openRequest(landing, navigation)
            XCTAssertNil(model.receipt, "\(option)")
            model.acceptReceipt(receipt(on: option, id: "second"))
            try await waitUntilBackOnLanding(landing, navigation, "second receipt, \(option)")
            window.isHidden = true
        }
    }

    /// A destination that changes under the amount step or its request sheet
    /// closes both, returns to the landing and says why; an unchanged one
    /// raises no toast.
    func testAChangedDestinationReturnsToTheLandingWithAToast() async throws {
        let unchanged = try landing(on: .shielded)
        try await openRequest(unchanged.0, unchanged.1)
        XCTAssertFalse(unchanged.2.showsDestinationChangedToast)
        unchanged.3.isHidden = true

        let onStep = try landing(on: .shielded)
        try await pushAmountStep(onStep.0, onStep.1)
        let onStepToasts = recordToasts(onStep.0, onStep.2)
        onStep.2.network = .platform
        try await waitUntilBackOnLanding(onStep.0, onStep.1, "changed on the amount step")
        try await assertOneToast(onStepToasts, "changed on the amount step")
        onStep.3.isHidden = true

        let onSheet = try landing(on: .shielded)
        try await openRequest(onSheet.0, onSheet.1)
        let onSheetToasts = recordToasts(onSheet.0, onSheet.2)
        onSheet.2.network = .platform
        try await waitUntilBackOnLanding(onSheet.0, onSheet.1, "changed under the request sheet")
        try await assertOneToast(onSheetToasts, "changed under the request sheet")
        onSheet.3.isHidden = true
    }

    /// Continue tapped before the change is delivered drops the amount itself.
    func testAnAmountSubmittedAfterTheDestinationChangedShowsTheToastOnTheLanding() async throws {
        let (landing, navigation, model, window) = try landing(on: .shielded)
        try await pushAmountStep(landing, navigation)
        let step = try XCTUnwrap(navigation.topViewController as? SpecifyAmountViewController)
        let toasts = recordToasts(landing, model)
        model.network = .platform
        landing.specifyAmountViewController(step, didInput: 100_000_000)
        try await waitUntilBackOnLanding(landing, navigation, "changed before Continue")
        try await assertOneToast(toasts, "changed before Continue")
        window.isHidden = true
    }

    /// The currency list opened from the amount step closes with the step.
    func testTheCurrencyListClosesWithTheAmountStep() async throws {
        // UIKit may give the list to a container above the step, or leave it
        // to the step itself.
        for (trigger, presentedByStep) in [("receipt", false), ("destination", false), ("receipt", true), ("destination", true)] {
            let (landing, navigation, model, window) = try landing(on: .shielded)
            try await pushAmountStep(landing, navigation)
            let step = try XCTUnwrap(navigation.topViewController)
            let list = LocalCurrencyModalController(currencyCode: "USD", changesAppCurrency: false, onSelect: { _ in })
            if presentedByStep {
                step.definesPresentationContext = true
                list.modalPresentationStyle = .overCurrentContext
            }
            step.present(list, animated: true)
            try await waitUntil("currency list, \(trigger)") {
                list.presentingViewController != nil && !list.isBeingPresented && list.transitionCoordinator == nil
            }
            XCTAssertEqual(list.presentingViewController === step, presentedByStep)
            let toasts = recordToasts(landing, model)

            if trigger == "receipt" {
                model.acceptReceipt(receipt(on: .shielded))
            } else {
                model.network = .platform
            }
            try await waitUntilBackOnLanding(landing, navigation, "currency list open, \(trigger)")
            try await waitUntil("currency list closed, \(trigger), \(presentedByStep)") { list.presentingViewController == nil }
            if trigger == "receipt" {
                XCTAssertEqual(toasts.landingOnScreen, [], "a receipt is not a dropped amount")
            } else {
                try await assertOneToast(toasts, "currency list open")
            }
            window.isHidden = true
        }
    }

    /// The notice is about Receive: it does not appear over another tab.
    func testTheToastDoesNotAppearOverAnotherTab() async throws {
        let (landing, navigation, model, window) = try landing(on: .shielded)
        try await pushAmountStep(landing, navigation)
        let toasts = recordToasts(landing, model)
        model.network = .platform
        landing.select(tab: .send)
        try await waitUntilBackOnLanding(landing, navigation, "sent to another tab")
        try await waitUntil("landing on screen") { landing.isSurfaceOnScreen }
        XCTAssertEqual(toasts.landingOnScreen, [])
        window.isHidden = true
    }

    /// A toast already up goes when the landing's tab changes in place, and
    /// does not come back with Receive.
    func testTheToastGoesWhenTheTabChanges() async throws {
        for tab in PaymentsLandingTab.allCases where tab != .receive {
            let (landing, _, model, window) = try landing(on: .shielded)
            try await waitUntil("landing on screen") { landing.isSurfaceOnScreen }
            model.showsDestinationChangedToast = true
            landing.select(tab: .receive)
            XCTAssertTrue(model.showsDestinationChangedToast)
            landing.select(tab: tab)
            XCTAssertFalse(model.showsDestinationChangedToast, "\(tab)")
            landing.select(tab: .receive)
            XCTAssertFalse(model.showsDestinationChangedToast, "back from \(tab)")
            window.isHidden = true
        }
    }

    /// A toast still up when the landing goes off screen is not left for the
    /// next visit.
    func testTheToastDoesNotOutliveTheVisit() async throws {
        let (landing, navigation, model, window) = try landing(on: .shielded)
        try await waitUntil("landing on screen") { landing.isSurfaceOnScreen }
        model.showsDestinationChangedToast = true
        try await pushAmountStep(landing, navigation)
        XCTAssertFalse(model.showsDestinationChangedToast)
        window.isHidden = true
    }

    /// The request to the permanent shielded address opens with the card's
    /// warning, and one to a fresh address without it.
    func testTheRequestSheetCarriesTheFallbackWarning() async throws {
        let shielded = try Self.shielded(hrp: "dash")
        for (state, isFallback) in [
            (ShieldedReceiveSessionState.ready(.fallback(shielded)), true),
            (.ready(.fresh(shielded)), false),
        ] {
            let model = PaymentsLandingViewModel.makeForPreview(
                activeTab: .receive, network: .shielded, shieldedState: state)
            let (landing, navigation, window) = try onScreen(model)
            try await openRequest(landing, navigation)
            let sheet = try XCTUnwrap(navigation.presentedViewController as? RequestAmountHostingController)
            XCTAssertEqual(sheet.showsShieldedFallbackWarning, isFallback)
            window.isHidden = true
        }
    }

    /// The sheet and the card draw the warning: it makes them taller, and on
    /// the card it does not depend on the QR code.
    func testTheWarningIsDrawnOnTheSheetAndOnTheCard() throws {
        let shielded = try Self.shielded(hrp: "dash")
        let size = CGSize(width: 375, height: CGFloat.greatestFiniteMagnitude)
        func sheetHeight(_ warned: Bool) -> CGFloat {
            UIHostingController(rootView: RequestAmountScreen(
                amountDuffs: 100_000_000, fiatAmount: "$32.75", qrCodeImage: nil,
                paymentAddress: shielded, showsShieldedFallbackWarning: warned,
                onCopyAddress: {}, onCopyQRCode: {}, onShare: {})).sizeThatFits(in: size).height
        }
        func cardHeight(_ address: String, _ isFallback: Bool) -> CGFloat {
            let model = PaymentsLandingViewModel.makeForPreview(
                activeTab: .receive, network: .shielded,
                shieldedState: .ready(isFallback ? .fallback(address) : .fresh(address)))
            return UIHostingController(rootView: PaymentsReceiveContent(
                viewModel: model, onCopyAddress: {}, onShareAddress: {}, onSpecifyAmount: {},
                onViewTransaction: { _ in })).sizeThatFits(in: size).height
        }
        XCTAssertGreaterThan(sheetHeight(true), sheetHeight(false))
        XCTAssertGreaterThan(cardHeight(shielded, true), cardHeight(shielded, false))

        // Longer than a QR code can hold: the address row still offers it.
        let noQR = String(repeating: "a", count: 10_000)
        XCTAssertNil(QRCodeGenerator.image(for: noQR))
        XCTAssertGreaterThan(cardHeight(noQR, true), cardHeight(noQR, false))
    }

    /// A request taller than the sheet, as with the warning on most phones, scrolls
    /// inside the sheet, so Share stays reachable.
    func testATallRequestScrollsInsideTheSheet() async throws {
        // Long enough to overflow the sheet on the tallest phone too.
        let address = try Self.shielded(hrp: "tdash") + String(repeating: "q", count: 900)
        let model = PaymentsLandingViewModel.makeForPreview(
            activeTab: .receive, network: .shielded, shieldedState: .ready(.fallback(address)))
        let (landing, navigation, window) = try onScreen(model)
        try await openRequest(landing, navigation)
        let sheet = try XCTUnwrap(navigation.presentedViewController as? RequestAmountHostingController)
        func scrollView(in view: UIView) -> UIScrollView? {
            (view as? UIScrollView) ?? view.subviews.lazy.compactMap(scrollView).first
        }
        let scroll = try XCTUnwrap(scrollView(in: sheet.view))
        let inWindow = { scroll.convert(scroll.bounds, to: window) }
        try await waitUntil("content capped inside the sheet") {
            inWindow().minY >= window.safeAreaInsets.top
                && inWindow().maxY - scroll.adjustedContentInset.bottom
                    <= window.bounds.height - window.safeAreaInsets.bottom + 0.5
        }
        XCTAssertGreaterThan(
            scroll.contentSize.height + scroll.adjustedContentInset.bottom, scroll.bounds.height,
            "taller than the sheet, so it scrolls")
        window.isHidden = true
    }

    /// Share presented over the request closes with it: a receipt or a changed
    /// destination leaves no request QR on screen.
    func testAModalOverTheRequestClosesWithIt() async throws {
        for trigger in ["receipt", "destination"] {
            let (landing, navigation, model, window) = try landing(on: .shielded)
            try await openRequest(landing, navigation)
            let sheet = try XCTUnwrap(navigation.presentedViewController as? RequestAmountHostingController)
            let share = UIViewController()
            sheet.present(share, animated: true)
            try await waitUntil("share over the request, \(trigger)") {
                sheet.presentedViewController === share && !share.isBeingPresented && sheet.transitionCoordinator == nil
            }

            if trigger == "receipt" {
                model.acceptReceipt(receipt(on: .shielded))
            } else {
                model.network = .platform
            }
            try await waitUntilBackOnLanding(landing, navigation, "share open, \(trigger)")
            window.isHidden = true
        }
    }

    /// A destination that changes while the amount step is still being pushed,
    /// or its request sheet still presented, closes them once they are up.
    func testADestinationChangedDuringTheOpeningAnimationStillReturnsToTheLanding() async throws {
        let duringPush = try landing(on: .shielded)
        // A push sent before the landing has appeared is not animated.
        try await waitUntil("landing on screen") { duringPush.0.isSurfaceOnScreen }
        duringPush.0.pushSpecifyAmount()
        XCTAssertNotNil(duringPush.1.transitionCoordinator, "the change has to land mid-push")
        let duringPushToasts = recordToasts(duringPush.0, duringPush.2)
        duringPush.2.network = .platform
        try await waitUntilBackOnLanding(duringPush.0, duringPush.1, "changed during the push")
        try await assertOneToast(duringPushToasts, "changed during the push")
        duringPush.3.isHidden = true

        let duringPresent = try landing(on: .shielded)
        try await pushAmountStep(duringPresent.0, duringPresent.1)
        let step = try XCTUnwrap(duringPresent.1.topViewController as? SpecifyAmountViewController)
        duringPresent.0.specifyAmountViewController(step, didInput: 100_000_000)
        let sheet = try XCTUnwrap(duringPresent.1.presentedViewController as? RequestAmountHostingController)
        XCTAssertTrue(sheet.isBeingPresented)
        let duringPresentToasts = recordToasts(duringPresent.0, duringPresent.2)
        duringPresent.2.network = .platform
        try await waitUntilBackOnLanding(duringPresent.0, duringPresent.1, "changed during the presentation")
        try await assertOneToast(duringPresentToasts, "changed during the presentation")
        duringPresent.3.isHidden = true
    }

    func testAReceiptOnTheAmountStepReturnsToTheLandingOnEveryNewOption() async throws {
        for option in [ReceiveOption.shielded, .platform, .identity] {
            let (landing, navigation, model, window) = try landing(on: option)
            try await pushAmountStep(landing, navigation)
            model.acceptReceipt(receipt(on: option))
            try await waitUntilBackOnLanding(landing, navigation, "first receipt, \(option)")

            // The amount step opened again arms its observer anew.
            model.finishReceiving()
            try await pushAmountStep(landing, navigation)
            model.acceptReceipt(receipt(on: option, id: "second"))
            try await waitUntilBackOnLanding(landing, navigation, "second receipt, \(option)")
            window.isHidden = true
        }
    }

    // MARK: A fresh shielded address and the amount step

    /// A new address for every session, as the SDK gives on Shielded.
    private final class RotatingShieldedAddressSource: ImmediateShieldedReceiveAddressSource {
        private(set) var count = 0

        func receiveAddress(walletId: Data) async -> ShieldedReceiveAddress {
            await receiveAddressNow(walletId: walletId)
        }

        @MainActor
        func receiveAddressNow(walletId: Data) -> ShieldedReceiveAddress {
            count += 1
            return .fresh("tdash1fresh-\(count)")
        }
    }

    private func shieldedModel(_ source: RotatingShieldedAddressSource) -> PaymentsLandingViewModel {
        PaymentsLandingViewModel(
            activeTab: .receive, network: .shielded, shieldedAddressSource: source,
            activeWalletId: { Data(repeating: 9, count: 32) },
            shieldedRunning: Empty().eraseToAnyPublisher())
    }

    /// Back from the amount step shows a new address, but the change comes
    /// with the return: it is no dropped amount and raises no toast.
    func testBackFromTheAmountStepShowsANewShieldedAddressWithoutAToast() async throws {
        let source = RotatingShieldedAddressSource()
        let model = shieldedModel(source)
        let (landing, navigation, window) = try onScreen(model)
        try await waitUntil("landing on screen") { landing.isSurfaceOnScreen }
        let before = try XCTUnwrap(model.currentAddress)
        let toasts = recordToasts(landing, model)

        try await pushAmountStep(landing, navigation)
        XCTAssertEqual(model.currentAddress, before)
        navigation.popViewController(animated: true)
        try await waitUntilBackOnLanding(landing, navigation, "back")
        try await waitUntil("landing on screen again") { landing.isSurfaceOnScreen }
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(source.count, 2, "one session for the arrival, one for the return")
        XCTAssertNotEqual(model.currentAddress, before)
        XCTAssertEqual(toasts.landingOnScreen, [])
        window.isHidden = true
    }

    /// A swipe back that is cancelled makes the landing appear and disappear
    /// under the step: the address and the step stay.
    func testACancelledSwipeBackKeepsTheAddressAndTheAmountStep() async throws {
        let source = RotatingShieldedAddressSource()
        let model = shieldedModel(source)
        let (landing, navigation, window) = try onScreen(model)
        try await pushAmountStep(landing, navigation)
        let before = try XCTUnwrap(model.currentAddress)
        let toasts = recordToasts(landing, model)

        landing.beginAppearanceTransition(true, animated: false)
        landing.beginAppearanceTransition(false, animated: false)
        landing.endAppearanceTransition()
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(model.currentAddress, before)
        XCTAssertTrue(navigation.topViewController is SpecifyAmountViewController)
        XCTAssertEqual(toasts.landingOnScreen, [])
        window.isHidden = true
    }

    /// The request keeps the address it was opened for: closing its sheet is
    /// no gain of focus for Receive.
    func testClosingTheRequestSheetKeepsTheShieldedAddress() async throws {
        let source = RotatingShieldedAddressSource()
        let model = shieldedModel(source)
        let (landing, navigation, window) = try onScreen(model)
        try await openRequest(landing, navigation)
        let before = try XCTUnwrap(model.currentAddress)

        navigation.dismiss(animated: true)
        try await waitUntil("sheet closed") { navigation.presentedViewController == nil }
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(model.currentAddress, before)
        XCTAssertTrue(navigation.topViewController is SpecifyAmountViewController)
        window.isHidden = true
    }

    // MARK: No username before unlock

    /// Quick Receive runs before unlock: its Core request has no username to
    /// show, copy, put in the link or draw on the QR. The unlocked one has.
    func testCoreRequestCarriesTheUsernameOnlyAfterUnlock() throws {
        let options = DWGlobalOptions.sharedInstance()
        // The header declares it under `#ifdef DASHPAY`, so Swift here reaches it by key.
        let key = "dashpayUsername"
        let previous = options.value(forKey: key)
        addTeardownBlock { options.setValue(previous, forKey: key) }
        options.setValue("alice", forKey: key)

        for isQuickReceive in [false, true] {
            let landing = PaymentsLandingHostingController(
                activeTab: .receive,
                viewModel: .makeForPreview(activeTab: .receive, isQuickReceive: isQuickReceive))
            let model = try XCTUnwrap(
                landing.amountRequest(to: .core, amount: 100_000_000).model as? DWReceiveModel)
            XCTAssertEqual(model.ownUsername(), isQuickReceive ? nil : "alice")

            let raw = UIGraphicsImageRenderer(size: CGSize(width: 50, height: 50)).image { _ in }
            let drawn = model.qrCodeImage(withRawQRImage: raw, hasAmount: true).pngData()
            options.setValue(nil, forKey: key)
            let withoutUsername = model.qrCodeImage(withRawQRImage: raw, hasAmount: true).pngData()
            options.setValue("alice", forKey: key)
            XCTAssertEqual(drawn == withoutUsername, isQuickReceive, "the QR's initial")
        }
    }
}
