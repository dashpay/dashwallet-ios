//
//  ProfileShieldedAddressCreditsNoticeTests.swift
//  DashWalletTests
//
//  The credits message of the automatic publish: shown once, on the visible
//  screen, only while the app is active and unlocked; OK clears it.
//

@testable import dashpay
import SwiftDashSDK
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
    private let store = FakeStore()
    private let center = NotificationCenter()
    private var lines: [String] = []
    private var isActive = true
    private var isLocked = false
    private var canPresent = true
    private var presentations: [@MainActor () -> Void] = []
    /// What keeps each shown dialog alive, as the window does; removing one is UIKit dropping or tearing it down.
    private var dialogs: [NSObject] = []
    private let clock = FakeClock()

    private lazy var autoPublisher = ProfileShieldedAddressAutoPublisher(
        store: store, reader: FakeReader(), record: ProfileShieldedAddressPublishRecord(defaults: defaults),
        clock: FakeClock(),
        sources: .init(hasRegisteredUsername: { _ in true }, isOtherWriteInFlight: { false }),
        log: { [unowned self] in self.lines.append($0) })

    private lazy var notice = ProfileShieldedAddressCreditsNotice(
        autoPublisher: autoPublisher,
        environment: .init(
            isActive: { [unowned self] in self.isActive },
            isLocked: { [unowned self] in self.isLocked },
            present: { [unowned self] onOK in
                guard self.canPresent else { return nil }
                self.presentations.append(onOK)
                let dialog = NSObject()
                self.dialogs.append(dialog)
                return dialog
            }),
        notificationCenter: center, clock: clock,
        log: { [unowned self] in self.lines.append($0) })

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func settle() async {
        for _ in 0..<30 { await Task.yield() }
    }

    /// The automatic write is refused for credits: the auto-publisher holds one pending message.
    private func refuseForCredits(identity: UInt8 = 5) async {
        _ = notice
        store.scope = IdentityShieldedScope(walletId: Data(repeating: 1, count: 32),
                                            network: IdentityShieldedScope.networkKey(.testnet),
                                            identityId: Data(repeating: identity, count: 32), identityIndex: 0,
                                            managerInstance: ObjectIdentifier(manager))
        store.outcomes = [.refusedCredits]
        autoPublisher.tick()
        await settle()
        XCTAssertTrue(autoPublisher.isCreditsMessagePending)
    }

    func testAPendingMessageIsShownOnceWhileTheAppIsActiveAndUnlocked() async {
        await refuseForCredits()
        XCTAssertEqual(presentations.count, 1)
        XCTAssertTrue(lines.contains("AUTO-PUBLISH creditsMessage shown"))
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await settle()
        XCTAssertEqual(presentations.count, 1, "not shown twice while it is up")
    }

    func testOKClearsTheMessageSoItIsNeverShownAgain() async {
        await refuseForCredits()
        presentations.first?()
        await settle()
        XCTAssertFalse(autoPublisher.isCreditsMessagePending)
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await settle()
        XCTAssertEqual(presentations.count, 1)
    }

    func testInTheBackgroundTheMessageWaitsForTheAppToBecomeActive() async {
        isActive = false
        await refuseForCredits()
        XCTAssertTrue(presentations.isEmpty)
        isActive = true
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await settle()
        XCTAssertEqual(presentations.count, 1)
    }

    func testBehindTheLockScreenTheMessageWaitsForTheUnlock() async {
        isLocked = true
        await refuseForCredits()
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await settle()
        XCTAssertTrue(presentations.isEmpty)
        isLocked = false
        center.post(name: Notification.Name("DWAppDidUnlockNotification"), object: nil)
        await settle()
        XCTAssertEqual(presentations.count, 1)
    }

    func testWithNoScreenToShowItOnTheMessageStaysPending() async {
        canPresent = false
        await refuseForCredits()
        XCTAssertTrue(lines.allSatisfy { $0 != "AUTO-PUBLISH creditsMessage shown" })
        canPresent = true
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await settle()
        XCTAssertEqual(presentations.count, 1)
    }

    func testAPresentThatUIKitDroppedIsTriedAgainAfterTheRetryDelay() async {
        await refuseForCredits()
        XCTAssertEqual(presentations.count, 1)
        dialogs.removeAll()
        clock.pass(ProfileShieldedAddressCreditsNotice.retryDelay)
        await settle()
        XCTAssertEqual(presentations.count, 2, "a dropped dialog left the message never shown")
        XCTAssertTrue(lines.contains("AUTO-PUBLISH creditsMessage notShown reason=gone"), "\(lines)")
    }

    func testAPresentRefusedIsTriedAgainAfterTheRetryDelayWithNoOtherTrigger() async {
        canPresent = false
        await refuseForCredits()
        canPresent = true
        clock.pass(ProfileShieldedAddressCreditsNotice.retryDelay)
        await settle()
        XCTAssertEqual(presentations.count, 1)
    }

    func testWhileTheDialogIsUpTheRetryPresentsNothing() async {
        await refuseForCredits()
        clock.pass(ProfileShieldedAddressCreditsNotice.retryDelay)
        await settle()
        XCTAssertEqual(presentations.count, 1)
    }

    func testADialogTornDownAfterARetryFoundItUpIsShownAgain() async {
        await refuseForCredits()
        clock.pass(ProfileShieldedAddressCreditsNotice.retryDelay)
        await settle()
        XCTAssertEqual(presentations.count, 1, "still up at the first retry")
        dialogs.removeAll()
        clock.pass(ProfileShieldedAddressCreditsNotice.retryDelay)
        await settle()
        XCTAssertEqual(presentations.count, 2, "a dialog torn down after the first retry left the message never shown")
    }

    func testTheRetriesStopOnceOKClearedTheMessage() async {
        await refuseForCredits()
        presentations.first?()
        await settle()
        clock.pass(ProfileShieldedAddressCreditsNotice.retryDelay)
        await settle()
        let sleeps = clock.sleeps.count
        clock.pass(ProfileShieldedAddressCreditsNotice.retryDelay)
        await settle()
        XCTAssertEqual(clock.sleeps.count, sleeps, "no retry is scheduled once the message is not due")
        XCTAssertEqual(presentations.count, 1)
    }

    func testOKOnTheDialogOfAnIdentityLeftKeepsTheMessageOfTheActiveOne() async {
        await refuseForCredits()
        await refuseForCredits(identity: 6)
        XCTAssertEqual(presentations.count, 1, "the first identity's dialog is still up")
        presentations.first?()
        dialogs.removeAll()
        await settle()
        XCTAssertTrue(autoPublisher.isCreditsMessageDue,
                      "OK on the dialog of an identity left cleared another's message")
        clock.pass(ProfileShieldedAddressCreditsNotice.retryDelay)
        await settle()
        XCTAssertEqual(presentations.count, 2)
    }

    func testAMessageForAnIdentityNoLongerActiveIsNotShown() async {
        isActive = false
        await refuseForCredits()
        store.scope = nil
        isActive = true
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await settle()
        XCTAssertTrue(presentations.isEmpty)
    }

    func testAMessageWhoseScopeComesBackWithNoOtherEventIsShownAtTheNextRetry() async {
        isActive = false
        await refuseForCredits()
        let refused = store.scope
        store.scope = nil
        isActive = true
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await settle()
        XCTAssertTrue(presentations.isEmpty)
        store.scope = refused
        clock.pass(ProfileShieldedAddressCreditsNotice.retryDelay)
        await settle()
        XCTAssertEqual(presentations.count, 1, "the scope came back and the pending message was never shown")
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
        XCTAssertEqual(ProfileShieldedAddressCreditsDialog.heading, "Shielded address not added")
        XCTAssertEqual(ProfileShieldedAddressCreditsDialog.paragraph,
                       "Your identity's credits don't cover adding your shielded address to your profile. "
                           + "Add credits with Top Up in My Profile, then tap Publish there.")
    }
}
