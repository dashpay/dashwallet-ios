//
//  ProfileShieldedAddressCreditsNoticeTests.swift
//  DashWalletTests
//
//  The credits message is visible, without blocking anything, until the
//  holder closes it or it no longer applies: published, another identity,
//  wallet or network, a wipe. It survives a relaunch.
//

@testable import dashpay
import Combine
import SwiftDashSDK
import SwiftUI
import UIKit
import XCTest

@MainActor
final class ProfileShieldedAddressCreditsNoticeTests: XCTestCase {
    private typealias FakeStore = ProfileShieldedAddressAutoPublisherTests.FakeStore
    private typealias FakeReader = ProfileShieldedAddressStoreTests.FakeReader
    private typealias FakeClock = ProfileShieldedAddressReaderTests.FakeClock

    private let manager = NSObject()
    private let suite = "ProfileShieldedAddressCreditsNoticeTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite) ?? UserDefaults()
    private lazy var record = ProfileShieldedAddressPublishRecord(defaults: defaults)
    private let store = FakeStore()
    private let reader = FakeReader()
    private let center = NotificationCenter.default
    private let scopes = CurrentValueSubject<IdentityShieldedScope?, Never>(nil)

    private lazy var autoPublisher = ProfileShieldedAddressAutoPublisher(
        store: store, reader: reader, record: record, clock: FakeClock(),
        sources: .init(hasRegisteredUsername: { _ in true }, isOtherWriteInFlight: { false }),
        log: { _ in })

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func scope(identity: UInt8 = 5, wallet: UInt8 = 1, network: Network = .testnet) -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: Data(repeating: wallet, count: 32),
                              network: IdentityShieldedScope.networkKey(network),
                              identityId: Data(repeating: identity, count: 32), identityIndex: 0,
                              managerInstance: ObjectIdentifier(manager))
    }

    private func settle() async {
        for _ in 0..<30 { await Task.yield() }
    }

    private func banner() -> ProfileShieldedAddressCreditsBannerViewModel {
        ProfileShieldedAddressCreditsBannerViewModel(record: record, scopes: scopes.eraseToAnyPublisher(),
                                                     notificationCenter: center)
    }

    /// The automatic write of `refused` is refused for credits; the session's scope is `refused`.
    private func refuseForCredits(_ refused: IdentityShieldedScope) async {
        store.scope = refused
        scopes.send(refused)
        reader.defaultAddressValue = Data(repeating: 1, count: 43)
        store.outcomes = [.refusedCredits]
        autoPublisher.tick()
        await settle()
    }

    /// Another scope becomes the session's: the store's scope, the banner's, and a tick.
    private func becomeSession(_ next: IdentityShieldedScope?) async {
        store.scope = next
        scopes.send(next)
        autoPublisher.tick()
        await settle()
    }

    // MARK: - Shown until closed or no longer applying

    func testACreditsRefusalShowsTheMessage() async {
        let model = banner()
        XCTAssertFalse(model.isShown)
        await refuseForCredits(scope())
        XCTAssertTrue(model.isShown)
    }

    func testTheHoldersCloseRemovesItAndALaterRefusalShowsItAgain() async {
        let model = banner()
        let refused = scope()
        await refuseForCredits(refused)
        model.close()
        XCTAssertFalse(model.isShown)
        XCTAssertFalse(record.hasCreditsMessage(refused))
        record.setCreditsMessage(refused, since: record.ticket(refused))
        await settle()
        XCTAssertTrue(model.isShown, "a later credits refusal shows the message again")
    }

    func testAnotherIdentityWalletOrNetworkEndsTheMessage() async {
        // Each case refuses its own identity: a refused identity keeps the device's mark.
        let cases: [(refused: UInt8, next: IdentityShieldedScope)] = [
            (10, scope(identity: 6)), (11, scope(identity: 11, wallet: 2)), (12, scope(identity: 12, network: .mainnet)),
        ]
        for (identity, next) in cases {
            let model = banner()
            let refused = scope(identity: identity)
            await refuseForCredits(refused)
            XCTAssertTrue(model.isShown)
            await becomeSession(next)
            XCTAssertFalse(model.isShown, "\(next.network)")
            XCTAssertFalse(record.hasCreditsMessage(refused), "the message of the scope left stayed stored")
            await becomeSession(refused)
            XCTAssertFalse(model.isShown, "coming back does not bring back a message that no longer applied")
        }
    }

    func testAScopeNotKnownForAWhileKeepsTheMessage() async {
        let model = banner()
        let refused = scope()
        await refuseForCredits(refused)
        await becomeSession(nil)
        XCTAssertFalse(model.isShown, "nothing is shown without a scope")
        await becomeSession(refused)
        XCTAssertTrue(model.isShown)
    }

    func testAWipeEndsTheMessage() async {
        for wipe in [{ (record: ProfileShieldedAddressPublishRecord, scope: IdentityShieldedScope) in
                         record.clear(walletIdHex: scope.walletId.hexEncodedString()) },
                     { (record: ProfileShieldedAddressPublishRecord, _: IdentityShieldedScope) in record.clearAll() }] {
            let model = banner()
            let refused = scope()
            await refuseForCredits(refused)
            wipe(ProfileShieldedAddressPublishRecord(defaults: defaults), refused)
            for _ in 0..<20 where model.isShown { try? await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertFalse(model.isShown)
        }
    }

    func testTheMessageSurvivesARelaunch() async {
        let refused = scope()
        await refuseForCredits(refused)
        // A new run: a new record over the same defaults, a new banner, the same scope resolved again.
        let relaunched = ProfileShieldedAddressCreditsBannerViewModel(
            record: ProfileShieldedAddressPublishRecord(defaults: defaults),
            scopes: Just(refused).eraseToAnyPublisher())
        XCTAssertTrue(relaunched.isShown)
    }

    func testShowingTheMessagePresentsNothing() async {
        let model = banner()
        await refuseForCredits(scope())
        XCTAssertTrue(model.isShown)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIHostingController(rootView: ProfileShieldedAddressCreditsBanner(model: model))
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.view.layoutIfNeeded()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(root.presentedViewController, "the message presented a screen")
        window.isHidden = true
    }

    /// The credit gate's dialog may meet this message's dialog on the same editor: an awaited dialog always
    /// answers, so the save waiting on it never hangs with its pending mark.
    func testAnAwaitedDialogThatUIKitCannotPresentAnswersUnansweredAtOnce() async {
        let offScreen = UIViewController()
        let answer = await offScreen.showModalDialog(heading: "Your credit balance is low",
                                                     positiveButtonText: "Buy credits",
                                                     negativeButtonText: "Maybe later")
        XCTAssertEqual(answer, .unanswered, "a dialog nobody saw answered for the user")
        XCTAssertNil(offScreen.presentedViewController)
    }

    func testTheLatchAnswersOnceWithTheFirstTap() async {
        let answer = await withCheckedContinuation { continuation in
            let latch = DialogAnswerLatch(continuation)
            XCTAssertTrue(latch.choose(.positive))
            XCTAssertFalse(latch.choose(.negative), "a second tap changed the answer")
            latch.finish()
            latch.finish()
        }
        XCTAssertEqual(answer, .positive)
    }

    func testALatchThatGoesAwayWithNoTapAnswersUnanswered() async {
        let answer = await withCheckedContinuation { continuation in
            _ = DialogAnswerLatch(continuation)
        }
        XCTAssertEqual(answer, .unanswered)
    }

    func testADialogTakenDownFromOutsideAnswersUnanswered() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        try? await Task.sleep(nanoseconds: 200_000_000)
        let other = UIViewController()
        root.present(other, animated: false)
        for _ in 0..<20 where other.presentingViewController == nil { try? await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertIdentical(root.presentedViewController, other, "the test's own screen was not presented")
        let answered = expectation(description: "answered")
        var answer: ModalDialogAnswer?
        Task { @MainActor in
            answer = await root.showModalDialog(heading: "Your credit balance is low",
                                                positiveButtonText: "Buy credits",
                                                negativeButtonText: "Maybe later")
            answered.fulfill()
        }
        for _ in 0..<20 where other.presentedViewController == nil { try? await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertNotNil(other.presentedViewController, "the dialog was not shown on the topmost controller")
        root.dismiss(animated: false)
        await fulfillment(of: [answered], timeout: 5)
        XCTAssertEqual(answer, .unanswered)
        window.isHidden = true
    }

    func testADialogClosedWhileItStillAppearsClosesOnceItHasAndAnswers() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let answered = expectation(description: "answered")
        Task { @MainActor in
            _ = await root.showModalDialog(heading: "Your credit balance is low", positiveButtonText: "Buy credits")
            answered.fulfill()
        }
        for _ in 0..<50 where root.presentedViewController == nil { await Task.yield() }
        let host = root.presentedViewController as? AnsweringDialogHost
        XCTAssertNotNil(host)
        XCTAssertEqual(host?.isBeingPresented, true, "the close must come while the dialog still appears")
        host?.closeWhenShown()
        await fulfillment(of: [answered], timeout: 5)
        XCTAssertNil(root.presentedViewController, "a close during the present left the dialog on screen")
        window.isHidden = true
    }

    func testTheCreditWarningsUnansweredDialogNeverLetsTheWriteThrough() {
        let low = IdentityCreditBalance.Info(credits: IdentityCreditBalance.lowBalance)
        let empty = IdentityCreditBalance.Info(credits: 0)
        XCTAssertEqual(IdentityCreditGate.decide(balance: low, answer: .positive), .topUp)
        XCTAssertEqual(IdentityCreditGate.decide(balance: low, answer: .negative), .proceed)
        XCTAssertEqual(IdentityCreditGate.decide(balance: low, answer: .unanswered), .unanswered)
        XCTAssertEqual(IdentityCreditGate.decide(balance: empty, answer: .positive), .topUp)
        XCTAssertEqual(IdentityCreditGate.decide(balance: empty, answer: .negative), .stop)
        XCTAssertEqual(IdentityCreditGate.decide(balance: empty, answer: .unanswered), .unanswered)
    }

    func testTheTextsSayWhatToDo() {
        XCTAssertEqual(ProfileShieldedAddressCreditsBannerContent.heading, "Shielded address not added")
        XCTAssertEqual(ProfileShieldedAddressCreditsBannerContent.paragraph,
                       "Your identity's credits don't cover adding your shielded address to your profile. "
                           + "Add credits with Top Up in My Profile, then tap Publish there.")
    }
}
