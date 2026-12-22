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
import XCTest

/// Where each end of the Send flow takes the host, by the host's origin, and the one report of the end to its opener
/// (pay-contact-from-profile AC-03, AC-04; ADR-0002).
@MainActor
final class ExternalSendHostOriginTests: XCTestCase {
    private typealias Host = ExternalSendHostController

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

    // MARK: - Two reports: back on the opener, then the result gone (re-review P1)

    private typealias Event = Host.EndReport.Event

    /// An end the host started itself (every finish) is reported in two steps, each once: `ended` when its dismissal
    /// completed (the payer is on the opener, which may act again), `settled` when its result, a Toast, left the
    /// screen (the opener may close). The host leaving the screen first reports nothing.
    func testAFinishIsReportedOnceLandedAndOnceSettled() {
        let finishes: [ExternalSendFlow.Finish] = [
            .closed, .backToMenu, .toast(title: "Send in progress", message: "Wait"),
            .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil),
            .success(.transactionDetails, txidWire: Data([1]), callbackURL: nil),
            .payViaCore(Self.alice, duffs: nil),
        ]
        for finish in finishes {
            var reported: [Event] = []
            var report = Host.EndReport()
            report.finished(finish)
            report.left { reported.append($0) }
            XCTAssertEqual(reported, [], "left before its end landed: \(finish)")
            report.landed { reported.append($0) }
            report.landed { reported.append($0) }
            XCTAssertEqual(reported, [.ended(finish)], "landed: \(finish)")
            report.settled { reported.append($0) }
            report.settled { reported.append($0) }
            report.left { reported.append($0) }
            XCTAssertEqual(reported, [.ended(finish), .settled], "\(finish)")
        }
    }

    /// The transaction details' Close dismisses the host while it is covered, so it never sees itself leave and
    /// shows no result after: the settled end reports both.
    func testASettledEndIsReportedWithoutTheHostSeeingItselfLeave() {
        var reported: [Event] = []
        var report = Host.EndReport()
        let finish = ExternalSendFlow.Finish.success(.transactionDetails, txidWire: Data([1]), callbackURL: nil)
        report.finished(finish)
        report.settled { reported.append($0) }
        XCTAssertEqual(reported, [.ended(finish), .settled])
    }

    func testLeavingWithoutAFinishIsReportedOnceAsNilAndSettled() {
        var reported: [Event] = []
        var report = Host.EndReport()
        report.left { reported.append($0) }
        report.finished(.closed)
        report.left { reported.append($0) }
        report.landed { reported.append($0) }
        report.settled { reported.append($0) }
        XCTAssertEqual(reported, [.ended(nil), .settled])
    }

    func testNothingIsReportedBeforeTheHostLeaves() {
        var report = Host.EndReport()
        report.finished(.closed)
        XCTAssertFalse(report.isEnded)
        XCTAssertFalse(report.isSettled)
    }

    // MARK: - The opener hears of the end after it is over (review-2026-12-11 R1, R3; re-review P1)

    /// A Toast end over the profile: the opener hears it is back once the host's dismissal completed, with the Toast
    /// on it (Pay may open again, AC-01); it hears the end settled once the Toast left (a gone contact's profile may
    /// close then, AC-04).
    func testAToastEndIsReportedOnTheOpenerAndSettledAfterTheToastLeft() async {
        // The test host completes animations at once, so the Toast's 3.5 s on screen is not measured here.
        let presented = presentHost(origin: .presenter)
        let (window, base, flow, host) = (presented.window, presented.base, presented.flow, presented.host)
        var presentedAtEnd: UIViewController? = UIViewController()
        var childrenAtSettle: [UIViewController] = [UIViewController()]
        var order: [String] = []
        let ended = expectation(description: "onEnd")
        let settled = expectation(description: "onSettled")
        host.onEnd = { finish in
            presentedAtEnd = base.presentedViewController
            XCTAssertEqual(finish, .toast(title: "Send in progress", message: "Wait"))
            order.append("ended")
            ended.fulfill()
        }
        host.onSettled = {
            childrenAtSettle = base.children
            order.append("settled")
            settled.fulfill()
        }
        flow.onFinish?(.toast(title: "Send in progress", message: "Wait"))
        await fulfillment(of: [ended, settled], timeout: 10, enforceOrder: true)
        XCTAssertNil(presentedAtEnd, "the host was gone when the opener heard it was back")
        XCTAssertTrue(childrenAtSettle.isEmpty, "the Toast had left the opener when the end settled")
        XCTAssertEqual(order, ["ended", "settled"])
        window.isHidden = true
    }

    /// «Pay via Core» and a close: the opener hears of the end once the host's dismissal completed, so it can present
    /// its Core payment (AC-05).
    func testAnEndThatLeavesIsReportedAfterTheDismissalCompleted() async {
        for finish in [ExternalSendFlow.Finish.payViaCore(Self.alice, duffs: 1000), .closed, .backToMenu] {
            let presented = presentHost(origin: .presenter)
            let (window, base, flow, host) = (presented.window, presented.base, presented.flow, presented.host)
            var presentedAtEnd: UIViewController?
            var isDismissingAtEnd = true
            let ended = expectation(description: "onEnd \(finish)")
            host.onEnd = { reported in
                XCTAssertEqual(reported, finish)
                presentedAtEnd = base.presentedViewController
                isDismissingAtEnd = host.isBeingDismissed
                ended.fulfill()
            }
            flow.onFinish?(finish)
            await fulfillment(of: [ended], timeout: 5)
            XCTAssertNil(presentedAtEnd, "\(finish)")
            XCTAssertFalse(isDismissingAtEnd, "\(finish)")
            window.isHidden = true
        }
    }

    /// A dismissal from below, with no finish: reported as nil once that dismissal is over.
    func testADismissalFromBelowIsReportedAsNilAfterItCompleted() async {
        let presented = presentHost(origin: .presenter)
        let (window, base, host) = (presented.window, presented.base, presented.host)
        var presentedAtEnd: UIViewController?
        var reported: [ExternalSendFlow.Finish?] = []
        let ended = expectation(description: "onEnd")
        host.onEnd = { finish in
            reported.append(finish)
            presentedAtEnd = base.presentedViewController
            ended.fulfill()
        }
        base.dismiss(animated: true)
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertEqual(reported, [nil])
        XCTAssertNil(presentedAtEnd)
        window.isHidden = true
    }

    // MARK: - Every end the host starts, ended then settled (re-review P2)

    /// Holds each Toast the host shows until the test lets it go.
    private final class HeldToasts {
        var messages: [String] = []
        var gone: [() -> Void] = []
    }

    private final class Reports {
        var events: [Host.EndReport.Event] = []
    }

    private func holdToasts(of host: Host) -> HeldToasts {
        let toasts = HeldToasts()
        host.presentResult = { _, _, message, gone in
            toasts.messages.append(message)
            toasts.gone.append(gone)
            return nil
        }
        return toasts
    }

    private func record(_ host: Host) -> Reports {
        let reports = Reports()
        host.onEnd = { reports.events.append(.ended($0)) }
        host.onSettled = { reports.events.append(.settled) }
        return reports
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 2_000_000) }
    }

    /// A few main-queue turns: a report hopped onto main by then has landed.
    private func mainTurns() async {
        for _ in 0 ..< 5 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
    }

    /// «Send in progress» and «Sent»: the opener hears it is back with the Toast on it, and that the end settled only
    /// once the Toast is gone, however long it stays.
    func testAToastEndSettlesOnlyOnceItsToastIsGone() async {
        let finishes: [ExternalSendFlow.Finish] = [
            .toast(title: "Send in progress", message: "Wait"),
            .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil),
        ]
        for finish in finishes {
            let presented = presentHost(origin: .presenter)
            let toasts = holdToasts(of: presented.host)
            let reports = record(presented.host)
            presented.flow.onFinish?(finish)
            await waitUntil { !reports.events.isEmpty }
            await mainTurns()
            XCTAssertEqual(reports.events, [.ended(finish)], "\(finish)")
            XCTAssertEqual(toasts.messages.count, 1, "\(finish)")
            XCTAssertNil(presented.base.presentedViewController, "\(finish)")
            toasts.gone.forEach { $0() }
            await waitUntil { reports.events.count == 2 }
            XCTAssertEqual(reports.events, [.ended(finish), .settled], "\(finish)")
            presented.window.isHidden = true
        }
    }

    /// Every end with no Toast (a close, back, «Pay via Core», a dismissal from below) reports ended, then settled,
    /// each once, after the host is gone.
    func testAnEndWithoutAToastIsReportedEndedThenSettled() async {
        let finishes: [ExternalSendFlow.Finish?] = [.closed, .backToMenu, .payViaCore(Self.alice, duffs: 1000), nil]
        for finish in finishes {
            let presented = presentHost(origin: .presenter)
            let reports = record(presented.host)
            if let finish { presented.flow.onFinish?(finish) } else { presented.base.dismiss(animated: true) }
            await waitUntil { reports.events.count == 2 }
            await mainTurns()
            XCTAssertEqual(reports.events, [.ended(finish), .settled], "\(String(describing: finish))")
            XCTAssertNil(presented.base.presentedViewController)
            presented.window.isHidden = true
        }
    }

    /// A host pushed on the Payments sheet's stack is popped by an end that leaves, and reports once it is popped.
    func testAPushedHostThatLeavesReportsOnceItIsPopped() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let navigation = UINavigationController(rootViewController: UIViewController())
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        let flow = ExternalSendFlow()
        let host = Host(flow: flow)
        navigation.pushViewController(host, animated: false)
        await waitUntil { navigation.topViewController === host && host.view.window != nil }
        await mainTurns()
        let reports = record(host)
        flow.onFinish?(.backToMenu)
        await waitUntil { reports.events.count == 2 }
        await mainTurns()
        XCTAssertEqual(reports.events, [.ended(.backToMenu), .settled])
        XCTAssertEqual(navigation.viewControllers.count, 1)
        window.isHidden = true
    }

    /// The transaction details' Close ends the flow's screens and reports the end, ended and settled at once.
    func testTheTransactionDetailsCloseReportsTheEnd() async {
        let presented = presentHost(origin: .root)
        let reports = record(presented.host)
        let finish = ExternalSendFlow.Finish.success(.transactionDetails, txidWire: nil, callbackURL: nil)
        presented.flow.onFinish?(finish)
        await mainTurns()
        XCTAssertEqual(reports.events, [], "nothing before the details' Close")
        presented.host.transactionDetailsClosed()
        await waitUntil { reports.events.count == 2 }
        await mainTurns()
        XCTAssertEqual(reports.events, [.ended(finish), .settled])
        XCTAssertNil(presented.base.presentedViewController)
        presented.window.isHidden = true
    }

    // MARK: - A success screen that leaves without its Close

    private func presentObserved(over base: UIViewController) -> (controller: UIViewController, lefts: Reports2) {
        let controller = UIViewController()
        let lefts = Reports2()
        LeftForGoodObserver.attach(to: controller) { lefts.count += 1 }
        base.present(controller, animated: false)
        return (controller, lefts)
    }

    private final class Reports2 {
        var count = 0
    }

    /// Dismissed from the root below it, the observed controller reports its leave once.
    func testASuccessScreenDismissedFromBelowIsReportedLeftOnce() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let base = UIViewController()
        window.rootViewController = base
        window.makeKeyAndVisible()
        let observed = presentObserved(over: base)
        await mainTurns()
        XCTAssertEqual(observed.lefts.count, 0)
        base.dismiss(animated: true)
        await waitUntil { observed.lefts.count > 0 }
        await mainTurns()
        XCTAssertEqual(observed.lefts.count, 1)
        window.isHidden = true
    }

    /// A screen it presents over itself (a share sheet) is no leave.
    func testAScreenOverTheSuccessScreenIsNoLeave() async {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let base = UIViewController()
        window.rootViewController = base
        window.makeKeyAndVisible()
        let observed = presentObserved(over: base)
        await mainTurns()
        let sheet = UIViewController()
        sheet.modalPresentationStyle = .fullScreen
        observed.controller.present(sheet, animated: false)
        await mainTurns()
        observed.controller.dismiss(animated: false)
        await mainTurns()
        XCTAssertNotNil(base.presentedViewController)
        XCTAssertEqual(observed.lefts.count, 0)
        window.isHidden = true
    }

    /// A host whose send success screen is taken off by a dismissal from below still reports ended, then settled, once.
    func testASendSuccessScreenDismissedFromBelowReportsTheHostsEnd() async {
        let details = SendSuccessDetails(
            amountDuffs: 150_000_000, isAmountEstimate: false, amountAccessibilityText: "1.5 Dash",
            fiatText: nil, fromText: "Shielded balance", toText: "alice",
            feeText: "~ 0.0001 DASH", feeAccessibilityText: "about 0.0001 Dash",
            date: Date(timeIntervalSince1970: 1_796_000_000), dateText: "29 November 2026 at 10:13")
        let presented = presentHost(origin: .root)
        let reports = record(presented.host)
        let finish = ExternalSendFlow.Finish.success(.sendDetails(details), txidWire: nil, callbackURL: nil)
        presented.flow.onFinish?(finish)
        await waitUntil { presented.host.presentedViewController != nil }
        await mainTurns()
        XCTAssertEqual(reports.events, [], "nothing before the screen leaves")
        presented.base.dismiss(animated: false)
        await waitUntil { reports.events.count >= 2 }
        await mainTurns()
        XCTAssertEqual(reports.events, [.ended(finish), .settled])
        presented.window.isHidden = true
    }

    private struct Presented {
        let window: UIWindow
        let base: UIViewController
        let flow: ExternalSendFlow
        let host: Host
    }

    private func presentHost(origin: Host.Origin) -> Presented {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let base = UIViewController()
        window.rootViewController = base
        window.makeKeyAndVisible()
        let flow = ExternalSendFlow()
        let host = Host(flow: flow, origin: origin)
        base.present(host, animated: false)
        return Presented(window: window, base: base, flow: flow, host: host)
    }
}
