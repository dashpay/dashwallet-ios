//
//  Created by Roman Chornyi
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
import SwiftUI
import XCTest

/// Where each end of the Send flow takes the host, by the host's origin, and the one report of the end to its opener
/// (pay-contact-from-profile AC-03, AC-04; ADR-0002).
@MainActor
final class ExternalSendHostOriginTests: XCTestCase {
    private typealias Host = ExternalSendHostController

    private var savedMustWait: (() -> Bool)?
    private var previousKeyWindow: UIWindow?

    /// The ends here run in an app on screen: an outcome shows at once rather than waiting for the unlocked app.
    override func setUp() async throws {
        try await super.setUp()
        savedMustWait = DetachedSendOutcomes.mustWait
        DetachedSendOutcomes.mustWait = { false }
    }

    override func tearDown() async throws {
        if let savedMustWait { DetachedSendOutcomes.mustWait = savedMustWait }
        previousKeyWindow?.makeKey()
        try await super.tearDown()
    }

    private let origins: [Host.Origin] = [.root, .presenter]
    private let resultSteps: [ExternalSendFlow.Step] = [
        .sent(.toast(message: "Sent")), .sendFailed(ExternalSendHostOriginTests.failedContent), .lockHeld,
    ]
    private let earlierSteps: [ExternalSendFlow.Step?] = [nil, .address, .send, .selectSource, .confirm]

    private static let failedContent = SendFailedContent(
        title: "Send failed", reason: "Network", info: "Nothing was sent.")
    private static let alice: ContactTarget = {
        let contact = ContactItem.fixture(
            idByte: 0xC1, relationship: .established, username: "alice", createdAt: Date(timeIntervalSince1970: 1))
        guard let target = ContactTarget(contact: contact) else { preconditionFailure("alice has a username") }
        return target
    }()

    // MARK: - Ending by origin

    func testAToastEndsOnTheOrigin() {
        for origin in origins {
            XCTAssertEqual(Host.ending(for: .toast(title: "Send in progress", message: "Wait"), on: .confirm,
                                       origin: origin), .dismiss(to: origin), "\(origin)")
        }
    }

    func testASuccessToastEndsOnTheOrigin() {
        for origin in origins {
            XCTAssertEqual(Host.ending(for: .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil),
                                       on: .sent(.toast(message: "Sent")), origin: origin),
                           .dismiss(to: origin), "\(origin)")
        }
    }

    func testClosingAResultStepEndsOnTheOrigin() {
        for origin in origins {
            for step in resultSteps {
                XCTAssertEqual(Host.ending(for: .closed, on: step, origin: origin), .dismiss(to: origin),
                               "\(origin) \(step)")
            }
        }
    }

    func testClosingAnEarlierStepLeavesTheHostOnly() {
        for origin in origins {
            for step in earlierSteps {
                XCTAssertEqual(Host.ending(for: .closed, on: step, origin: origin), .leave,
                               "\(origin) \(String(describing: step))")
            }
        }
    }

    func testBackToTheMenuLeavesTheHostOnly() {
        for origin in origins {
            XCTAssertEqual(Host.ending(for: .backToMenu, on: .address, origin: origin), .leave, "\(origin)")
        }
    }

    /// «Pay via Core» closes the host only, whatever the origin: the entry under it opens its Core payment.
    func testPayViaCoreLeavesTheHostOnly() {
        for origin in origins {
            XCTAssertEqual(Host.ending(for: .payViaCore(Self.alice, duffs: 1000), on: .send, origin: origin), .leave,
                           "\(origin)")
        }
    }

    /// Reached only by a Core txid; its Close keeps ending on the root (ADR-0002).
    func testTransactionDetailsAreShownWhateverTheOrigin() {
        for origin in origins {
            XCTAssertEqual(Host.ending(for: .success(.transactionDetails, txidWire: Data([1]), callbackURL: nil),
                                       on: .sent(.transactionDetails), origin: origin),
                           .transactionDetails, "\(origin)")
        }
    }

    /// A send with no Core transaction (a contact payment among them) shows its success screen over the host; its
    /// Close ends on the origin, so a payment opened from a profile comes back to it (AC-03).
    func testASendsSuccessScreenEndsOnTheOrigin() {
        let details = SendSuccessDetails(
            amountDuffs: 150_000_000, isAmountEstimate: false, amountAccessibilityText: "1.5 Dash",
            fiatText: nil, fromText: "Shielded balance", toText: "alice",
            feeText: "~ 0.0001 DASH", feeAccessibilityText: "about 0.0001 Dash",
            date: Date(timeIntervalSince1970: 1_796_000_000), dateText: "29 November 2026 at 10:13")
        for origin in origins {
            XCTAssertEqual(Host.ending(for: .success(.sendDetails(details), txidWire: nil, callbackURL: nil),
                                       on: .sent(.sendDetails(details)), origin: origin),
                           .sendDetails(to: origin), "\(origin)")
        }
    }

    // MARK: - The end report: ended once, settled once (re-review P1, P2)

    private typealias Event = Host.EndReport.Event

    /// The reports the opener got, and at each one whether anything of the host was still on the screen. Holds
    /// neither the host nor its reporter.
    private final class Reports {
        var events: [Event] = []
        var hostShownAtEvent: [Bool] = []
    }

    private func record(_ report: Host.EndReport, hostShown: @escaping () -> Bool = { false }) -> Reports {
        let reports = Reports()
        report.onEnd = { [reports] finish in
            reports.events.append(.ended(finish))
            reports.hostShownAtEvent.append(hostShown())
        }
        report.onSettled = { [reports] in
            reports.events.append(.settled)
            reports.hostShownAtEvent.append(hostShown())
        }
        return reports
    }

    private func record(_ host: Host, hostShown: @escaping () -> Bool) -> Reports {
        let reports = Reports()
        host.onEnd = { [reports] finish in
            reports.events.append(.ended(finish))
            reports.hostShownAtEvent.append(hostShown())
        }
        host.onSettled = { [reports] in
            reports.events.append(.settled)
            reports.hostShownAtEvent.append(hostShown())
        }
        return reports
    }

    /// An end the host started itself (every finish) is reported in two steps, each once: `ended` when its dismissal
    /// completed (the payer is on the opener, which may act again), `settled` when its result, a Toast, left the
    /// screen (the opener may close). The host leaving the screen first reports nothing.
    func testAFinishIsReportedOnceLandedAndOnceSettled() async {
        let finishes: [ExternalSendFlow.Finish] = [
            .closed, .backToMenu, .toast(title: "Send in progress", message: "Wait"),
            .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil),
            .success(.transactionDetails, txidWire: Data([1]), callbackURL: nil),
            .payViaCore(Self.alice, duffs: nil),
        ]
        for finish in finishes {
            let report = Host.EndReport()
            let reports = record(report)
            report.finished(finish)
            report.left()
            await mainTurns()
            XCTAssertEqual(reports.events, [], "left before its end landed: \(finish)")
            report.landed()
            report.landed()
            await mainTurns()
            XCTAssertEqual(reports.events, [.ended(finish)], "landed: \(finish)")
            report.settled()
            report.settled()
            report.left()
            await mainTurns()
            XCTAssertEqual(reports.events, [.ended(finish), .settled], "\(finish)")
            withExtendedLifetime(report) {}
        }
    }

    /// The transaction details' Close dismisses the host while it is covered, so it never sees itself leave and
    /// shows no result after: the settled end reports both.
    func testASettledEndIsReportedWithoutTheHostSeeingItselfLeave() async {
        let report = Host.EndReport()
        let reports = record(report)
        let finish = ExternalSendFlow.Finish.success(.transactionDetails, txidWire: Data([1]), callbackURL: nil)
        report.finished(finish)
        report.settled()
        await mainTurns()
        XCTAssertEqual(reports.events, [.ended(finish), .settled])
        withExtendedLifetime(report) {}
    }

    /// A host that left with no finish of its own reports nothing itself: a later finish is not its end, and the
    /// release reports it as nil.
    func testLeavingWithoutAFinishIsReportedAsNilAtTheRelease() async {
        var report: Host.EndReport? = Host.EndReport()
        let reports = record(report!)
        report?.left()
        report?.finished(.closed)
        report?.landed()
        report?.settled()
        await mainTurns()
        XCTAssertEqual(reports.events, [], "nothing while the reporter is held")
        report = nil
        await mainTurns()
        XCTAssertEqual(reports.events, [.ended(nil), .settled])
    }

    func testNothingIsReportedBeforeTheHostLeaves() {
        let report = Host.EndReport()
        report.finished(.closed)
        XCTAssertFalse(report.isEnded)
        XCTAssertFalse(report.isSettled)
    }

    /// The last reference dropped in each state reports exactly what is left: both with nothing reported (nil without
    /// a finish), settled after a landed end, nothing after a settled one.
    func testTheReporterReportsWhatIsLeftWhenItIsReleased() async {
        let finish = ExternalSendFlow.Finish.toast(title: "Send in progress", message: "Wait")
        let states: [(name: String, act: (Host.EndReport) -> Void, held: [Event], released: [Event])] = [
            ("nothing", { _ in }, [], [.ended(nil), .settled]),
            ("left", { $0.left() }, [], [.ended(nil), .settled]),
            ("finished", { $0.finished(finish) }, [], [.ended(finish), .settled]),
            ("landed", { $0.finished(finish); $0.landed() }, [.ended(finish)], [.ended(finish), .settled]),
            ("settled", { $0.finished(finish); $0.settled() }, [.ended(finish), .settled], [.ended(finish), .settled]),
        ]
        for state in states {
            var report: Host.EndReport? = Host.EndReport()
            let reports = record(report!)
            state.act(report!)
            await mainTurns()
            XCTAssertEqual(reports.events, state.held, "held: \(state.name)")
            report = nil
            await mainTurns()
            XCTAssertEqual(reports.events, state.released, "released: \(state.name)")
        }
    }

    // MARK: - The opener hears of the end after it is over, on every path (review-2026-12-11 R1, R3; #1665)

    /// A Toast end over the profile: the opener hears it is back once the host's dismissal completed, with the Toast
    /// on it (Pay may open again, AC-01); it hears the end settled once the Toast left (a gone contact's profile may
    /// close then, AC-04).
    func testAToastEndIsReportedOnTheOpenerAndSettledAfterTheToastLeft() async {
        // The test host completes animations at once, so the Toast's 3.5 s on screen is not measured here.
        let presented = await presentHost(origin: .presenter)
        let base = presented.base
        var presentedAtEnd: UIViewController? = UIViewController()
        var childrenAtSettle: [UIViewController] = [UIViewController()]
        var order: [String] = []
        let ended = expectation(description: "onEnd")
        let settled = expectation(description: "onSettled")
        presented.host?.onEnd = { finish in
            presentedAtEnd = base.presentedViewController
            XCTAssertEqual(finish, .toast(title: "Send in progress", message: "Wait"))
            order.append("ended")
            ended.fulfill()
        }
        presented.host?.onSettled = {
            childrenAtSettle = base.children
            order.append("settled")
            settled.fulfill()
        }
        presented.flow.onFinish?(.toast(title: "Send in progress", message: "Wait"))
        await fulfillment(of: [ended, settled], timeout: 10, enforceOrder: true)
        XCTAssertNil(presentedAtEnd, "the host was gone when the opener heard it was back")
        XCTAssertTrue(childrenAtSettle.isEmpty, "the Toast had left the opener when the end settled")
        XCTAssertEqual(order, ["ended", "settled"])
        presented.window.isHidden = true
    }

    /// Holds each Toast the host shows until the test lets it go.
    private final class HeldToasts {
        var messages: [String] = []
        var gone: [() -> Void] = []
    }

    private func holdToasts(of host: Host?) -> HeldToasts {
        let toasts = HeldToasts()
        host?.presentResult = { [toasts] _, _, message, gone in
            toasts.messages.append(message)
            toasts.gone.append(gone)
            return nil
        }
        return toasts
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 2_000_000) }
    }

    /// A few main-queue turns: a report hopped onto main by then has landed.
    private func mainTurns() async {
        for _ in 0 ..< 5 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
    }

    /// Waits for the two reports and the host's release: exactly `expected`, none while anything of the host showed.
    private func assertReportedOnceGone(_ presented: Presented, _ expected: [Event], _ label: String = "",
                                        file: StaticString = #filePath, line: UInt = #line) async {
        await waitUntil { presented.reports.events.count >= 2 && presented.host == nil }
        await mainTurns()
        XCTAssertEqual(presented.reports.events, expected, label, file: file, line: line)
        XCTAssertEqual(presented.reports.hostShownAtEvent, [false, false], "reported early: \(label)",
                       file: file, line: line)
        XCTAssertNil(presented.host, "the host was released: \(label)", file: file, line: line)
    }

    /// The host's own ends that leave (a close, back, «Pay via Core»): ended and settled at the dismissal's
    /// completion, so the opener can present its Core payment (AC-05).
    func testAnEndThatLeavesIsReportedAfterTheDismissalCompleted() async {
        for finish in [ExternalSendFlow.Finish.payViaCore(Self.alice, duffs: 1000), .closed, .backToMenu] {
            let presented = await presentHost(origin: .presenter)
            await mainTurns()
            XCTAssertEqual(presented.reports.events, [], "\(finish)")
            presented.flow.onFinish?(finish)
            await assertReportedOnceGone(presented, [.ended(finish), .settled], "\(finish)")
            presented.window.isHidden = true
        }
    }

    /// «Send in progress» and «Sent»: the opener hears it is back with the Toast on it, and that the end settled only
    /// once the Toast is gone, however long it stays.
    func testAToastEndSettlesOnlyOnceItsToastIsGone() async {
        let finishes: [ExternalSendFlow.Finish] = [
            .toast(title: "Send in progress", message: "Wait"),
            .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil),
        ]
        for finish in finishes {
            let presented = await presentHost(origin: .presenter)
            let toasts = holdToasts(of: presented.host)
            presented.flow.onFinish?(finish)
            await waitUntil { !presented.reports.events.isEmpty }
            await mainTurns()
            XCTAssertEqual(presented.reports.events, [.ended(finish)], "\(finish)")
            XCTAssertEqual(toasts.messages.count, 1, "\(finish)")
            XCTAssertNil(presented.base.presentedViewController, "\(finish)")
            do {
                let gone = toasts.gone
                toasts.gone = []
                gone.forEach { $0() }
            }
            await assertReportedOnceGone(presented, [.ended(finish), .settled], "\(finish)")
            presented.window.isHidden = true
        }
    }

    /// Holds the notices `DetachedSendOutcomes` shows, on a screen that can show them now, until the test lets them
    /// go; restores the real seams after the test.
    private func holdDetachedNotices(over presenter: UIViewController) -> HeldToasts {
        let held = HeldToasts()
        let saved = (DetachedSendOutcomes.canShow, DetachedSendOutcomes.presenter, DetachedSendOutcomes.show,
                     DetachedSendOutcomes.currentWalletGeneration)
        DetachedSendOutcomes.resetForTests()
        DetachedSendOutcomes.canShow = { true }
        DetachedSendOutcomes.presenter = { presenter }
        DetachedSendOutcomes.currentWalletGeneration = { SwiftDashSDKWalletRuntime.activeWalletGeneration }
        DetachedSendOutcomes.show = { [held] notice, _ in
            held.messages.append(notice.text ?? "")
            held.gone.append { notice.onGone?() }
        }
        addTeardownBlock { @MainActor in
            DetachedSendOutcomes.resetForTests()
            (DetachedSendOutcomes.canShow, DetachedSendOutcomes.presenter, DetachedSendOutcomes.show,
             DetachedSendOutcomes.currentWalletGeneration) = saved
        }
        return held
    }

    /// A held lock left without a Finish result, and a send outcome while the app could not show it (queued for the
    /// unlocked app): the opener hears it is back once the host is gone, and that the end settled only once the
    /// notice has left the screen, never before (#1665 review: `onSettled` before the notice).
    func testAHeldLockNoticeOrAQueuedOutcomeSettlesOnlyOnceTheNoticeIsGone() async {
        let cases: [(ExternalSendFlow.Finish, mustWait: Bool)] = [
            (.leftHeldLock(finishing: false), false),
            (.leftHeldLock(finishing: true), false),
            (.toast(title: "Send failed", message: "Nothing was sent."), true),
            (.success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil), true),
        ]
        for (finish, mustWait) in cases {
            let presented = await presentHost(origin: .presenter)
            let notices = holdDetachedNotices(over: presented.base)
            DetachedSendOutcomes.mustWait = { mustWait }
            presented.flow.onFinish?(finish)
            await waitUntil { !presented.reports.events.isEmpty && !notices.gone.isEmpty }
            await mainTurns()
            XCTAssertEqual(presented.reports.events, [.ended(finish)], "\(finish)")
            XCTAssertEqual(notices.messages.count, 1, "\(finish)")
            DetachedSendOutcomes.mustWait = { false }
            do {
                let gone = notices.gone
                notices.gone = []
                gone.forEach { $0() }
            }
            await assertReportedOnceGone(presented, [.ended(finish), .settled], "\(finish)")
            presented.window.isHidden = true
        }
    }

    /// A dismissal from below and the host's own dismissal (what a swipe ends in), with no finish: ended as nil and
    /// settled once the host is released, never while it shows.
    func testADismissalWithoutAFinishIsReportedAsNilAtTheHostsRelease() async {
        for fromBelow in [true, false] {
            let presented = await presentHost(origin: .presenter)
            await mainTurns()
            XCTAssertEqual(presented.reports.events, [])
            if fromBelow { presented.base.dismiss(animated: true) } else { presented.host?.dismiss(animated: true) }
            await assertReportedOnceGone(presented, [.ended(nil), .settled], "from below: \(fromBelow)")
            presented.window.isHidden = true
        }
    }

    /// A screen over the host (the scanner, a full-screen controller, a sheet) hides the host from the dismissal from
    /// below: the end is still reported as nil, once the host is released.
    func testAScreenOverTheHostDismissedFromBelowIsReportedAtTheHostsRelease() async {
        let overs: [(String, (Host) -> Void)] = [
            ("scanner", { $0.presentScanner() }),
            ("full screen", { host in
                let over = UIViewController()
                over.modalPresentationStyle = .fullScreen
                host.present(over, animated: false)
            }),
            ("sheet", { host in
                let over = UIViewController()
                over.modalPresentationStyle = .pageSheet
                host.present(over, animated: false)
            }),
        ]
        for (name, presentOver) in overs {
            let presented = await presentHost(origin: .root)
            if let host = presented.host { presentOver(host) }
            await waitUntil {
                guard let over = presented.host?.presentedViewController else { return false }
                return !over.isBeingPresented
            }
            await mainTurns()
            XCTAssertNotNil(presented.host?.presentedViewController, name)
            XCTAssertEqual(presented.reports.events, [], name)
            presented.base.dismiss(animated: true)
            await assertReportedOnceGone(presented, [.ended(nil), .settled], name)
            presented.window.isHidden = true
        }
    }

    /// A host pushed on the Payments sheet's stack: popped by its own end, or by a pop with no finish, it reports
    /// once it is popped and released.
    func testAPushedHostReportsOnceItIsPopped() async {
        for finish in [ExternalSendFlow.Finish.backToMenu, nil] {
            let pushed = await pushHost()
            await mainTurns()
            XCTAssertEqual(pushed.reports.events, [])
            if let finish {
                pushed.flow.onFinish?(finish)
            } else {
                pushed.navigation.popViewController(animated: true)
            }
            await assertReportedOnceGone(pushed, [.ended(finish), .settled], "\(String(describing: finish))")
            XCTAssertEqual(pushed.navigation.viewControllers.count, 1)
            pushed.window.isHidden = true
        }
    }

    /// The transaction details' own Close (`SuccessTxDetailViewController.closeAction`): it dismisses itself, then
    /// the host ends the flow's screens; the end is reported once that dismissal completed, never in between.
    func testTheTransactionDetailsCloseReportsTheEndOnceEverythingIsGone() async throws {
        let presented = await presentHost(origin: .root)
        let finish = ExternalSendFlow.Finish.success(.transactionDetails, txidWire: Self.txid(), callbackURL: nil)
        presented.flow.onFinish?(finish)
        weak var details = try await shownSuccessScreen(of: presented) as? SuccessTxDetailViewController
        XCTAssertNotNil(details)
        XCTAssertEqual(presented.reports.events, [], "nothing before the details' Close")
        details?.closeAction()
        // Its own dismissal done, the host is still up until the host's dismissal completes: nothing yet.
        await waitUntil { presented.host?.presentedViewController == nil || presented.host == nil }
        if presented.base.presentedViewController != nil {
            XCTAssertEqual(presented.reports.events, [], "nothing after the details' own dismissal")
        }
        await assertReportedOnceGone(presented, [.ended(finish), .settled])
        XCTAssertNil(presented.base.presentedViewController)
        XCTAssertNil(details)
        presented.window.isHidden = true
    }

    /// The send's success screen's Close ends the flow's screens and reports the end once they are gone.
    func testTheSendDetailsCloseReportsTheEndOnceEverythingIsGone() async throws {
        let presented = await presentHost(origin: .presenter)
        let finish = ExternalSendFlow.Finish.success(.sendDetails(Self.details), txidWire: nil, callbackURL: nil)
        presented.flow.onFinish?(finish)
        weak var screen = try await shownSuccessScreen(of: presented) as? UIHostingController<SendSuccessDetailsView>
        XCTAssertNotNil(screen)
        XCTAssertEqual(presented.reports.events, [], "nothing before the Close")
        screen?.rootView.onClose()
        await assertReportedOnceGone(presented, [.ended(finish), .settled])
        XCTAssertNil(presented.base.presentedViewController)
        presented.window.isHidden = true
    }

    /// A success screen taken off with the host by a dismissal from below, alone or with a screen over it (a
    /// full-screen Safari, a share sheet): ended with the finish and settled once the host and the screen are
    /// released.
    func testASuccessScreenDismissedFromBelowReportsTheEndAtTheRelease() async throws {
        let finishes: [ExternalSendFlow.Finish] = [
            .success(.sendDetails(Self.details), txidWire: nil, callbackURL: nil),
            .success(.transactionDetails, txidWire: Self.txid(), callbackURL: nil),
        ]
        let overs: [UIModalPresentationStyle?] = [nil, .overFullScreen, .pageSheet]
        for finish in finishes {
            for style in overs {
                let label = "\(finish.logLabel) \(String(describing: style?.rawValue))"
                let presented = await presentHost(origin: .root)
                presented.flow.onFinish?(finish)
                weak var screen = try await shownSuccessScreen(of: presented)
                if let style {
                    let over = UIViewController()
                    over.modalPresentationStyle = style
                    screen?.present(over, animated: false)
                    await waitUntil { screen?.presentedViewController?.isBeingPresented == false }
                }
                await mainTurns()
                XCTAssertEqual(presented.reports.events, [], label)
                presented.base.dismiss(animated: true)
                await assertReportedOnceGone(presented, [.ended(finish), .settled], label)
                XCTAssertNil(screen, label)
                presented.window.isHidden = true
            }
        }
    }

    /// A pushed host popped while its success screen shows: the screen holds the end, which is reported only once
    /// that screen is gone too.
    func testAPushedHostPoppedUnderItsSuccessScreenReportsOnceTheScreenIsGone() async throws {
        let pushed = await pushHost()
        let finish = ExternalSendFlow.Finish.success(.sendDetails(Self.details), txidWire: nil, callbackURL: nil)
        pushed.flow.onFinish?(finish)
        await waitUntil { pushed.navigation.presentedViewController?.isBeingPresented == false }
        XCTAssertNotNil(pushed.navigation.presentedViewController)
        pushed.navigation.popToRootViewController(animated: false)
        await waitUntil { pushed.host == nil }
        await mainTurns()
        XCTAssertNotNil(pushed.navigation.presentedViewController)
        XCTAssertEqual(pushed.reports.events, [], "the success screen still shows")
        pushed.navigation.dismiss(animated: true)
        await assertReportedOnceGone(pushed, [.ended(finish), .settled])
        pushed.window.isHidden = true
    }

    // MARK: - Fixtures

    private static let details = SendSuccessDetails(
        amountDuffs: 150_000_000, isAmountEstimate: false, amountAccessibilityText: "1.5 Dash",
        fiatText: nil, fromText: "Shielded balance", toText: "alice",
        feeText: "~ 0.0001 DASH", feeAccessibilityText: "about 0.0001 Dash",
        date: Date(timeIntervalSince1970: 1_796_000_000), dateText: "29 November 2026 at 10:13")

    /// A txid the wallet does not know: the transaction details render it as a sent transaction of no amount.
    private static func txid() -> Data {
        Data((0 ..< 32).map { _ in UInt8.random(in: 0 ... 255) })
    }

    /// The host's window, the screen under it, its flow and the reports it made. Holds the host weakly, so a test
    /// sees it released.
    private final class Presented {
        let window: UIWindow
        let base: UIViewController
        let flow: ExternalSendFlow
        weak var host: Host?
        let reports: Reports

        init(window: UIWindow, base: UIViewController, flow: ExternalSendFlow, host: Host, reports: Reports) {
            self.window = window
            self.base = base
            self.flow = flow
            self.host = host
            self.reports = reports
        }

        var navigation: UINavigationController {
            guard let navigation = base as? UINavigationController else { preconditionFailure("not pushed") }
            return navigation
        }
    }

    /// A window in the app's scene: without one, UIKit never completes an animated navigation transition.
    private func makeWindow(root: UIViewController) -> UIWindow {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        if previousKeyWindow == nil { previousKeyWindow = scene?.keyWindow }
        let window = scene.map(UIWindow.init(windowScene:)) ?? UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root
        window.makeKeyAndVisible()
        return window
    }

    /// The host presented full screen over a plain screen; a report counts it shown while that screen presents
    /// anything.
    private func presentHost(origin: Host.Origin) async -> Presented {
        let base = UIViewController()
        let window = makeWindow(root: base)
        let flow = ExternalSendFlow()
        let host = Host(flow: flow, origin: origin)
        let reports = record(host) { [base] in base.presentedViewController != nil }
        base.present(host, animated: false)
        await waitUntil { base.presentedViewController === host && !host.isBeingPresented }
        return Presented(window: window, base: base, flow: flow, host: host, reports: reports)
    }

    /// The host pushed on a navigation stack; a report counts it shown while the stack has more than its root or
    /// presents anything.
    private func pushHost() async -> Presented {
        let navigation = UINavigationController(rootViewController: UIViewController())
        let window = makeWindow(root: navigation)
        let flow = ExternalSendFlow()
        let host = Host(flow: flow)
        let reports = record(host) { [navigation] in
            navigation.viewControllers.count > 1 || navigation.presentedViewController != nil
        }
        navigation.pushViewController(host, animated: false)
        await waitUntil { navigation.topViewController === host && host.view.window != nil }
        await mainTurns()
        return Presented(window: window, base: navigation, flow: flow, host: host, reports: reports)
    }

    /// The success screen the host presented once it finished appearing; held weakly by the caller.
    private func shownSuccessScreen(of presented: Presented) async throws -> UIViewController {
        await waitUntil { presented.host?.presentedViewController?.isBeingPresented == false }
        await mainTurns()
        return try XCTUnwrap(presented.host?.presentedViewController)
    }
}
