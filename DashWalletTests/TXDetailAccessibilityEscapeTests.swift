//
//  TXDetailAccessibilityEscapeTests.swift
//  DashWalletTests
//

import XCTest
@testable import dashpay

/// VoiceOver's escape on the transaction detail. A host that embeds the detail answers escape
/// through `onAccessibilityEscape`; returning `false` leaves the escape to the responders above
/// the detail, as a controller without the hook does. Escape handling never loads the view, whose
/// `viewDidLoad` starts explorer and database lookups.
@MainActor
final class TXDetailAccessibilityEscapeTests: XCTestCase {
    func testEscapeIsConsumedWhenTheHookActs() {
        let detail = makeDetail()
        let hook = CountingHook(returning: true)
        detail.onAccessibilityEscape = hook.callAsFunction

        XCTAssertTrue(detail.accessibilityPerformEscape())
        XCTAssertEqual(hook.calls, 1)
        XCTAssertFalse(detail.isViewLoaded)
    }

    func testEscapeRisesWhenTheHookDeclines() {
        let detail = makeDetail()
        let hook = CountingHook(returning: false)
        detail.onAccessibilityEscape = hook.callAsFunction

        XCTAssertFalse(detail.accessibilityPerformEscape())
        XCTAssertEqual(hook.calls, 1)
        XCTAssertFalse(detail.isViewLoaded)
    }

    func testEscapeRisesWithoutAHook() {
        let detail = makeDetail()

        XCTAssertFalse(detail.accessibilityPerformEscape())
        XCTAssertFalse(detail.isViewLoaded)
    }

    func testEscapeSkipsTheHookWhilePresentedViewControllerIsSet() {
        let detail = makePresentingDetail()
        let hook = CountingHook(returning: true)
        detail.onAccessibilityEscape = hook.callAsFunction

        XCTAssertFalse(detail.accessibilityPerformEscape())
        XCTAssertEqual(hook.calls, 0)
        XCTAssertFalse(detail.isViewLoaded)
    }

    /// The send success screen has only Close as its way out: escape closes
    /// it the same way, so the send flow finishes.
    func testEscapeOnTheSendSuccessScreenFinishesTheSendFlow() {
        let success = RecordingSuccessDetail(model: makeModel())
        let delegate = FinishCounter()
        success.delegate = delegate

        XCTAssertTrue(success.accessibilityPerformEscape())
        XCTAssertEqual(success.dismissals, 1)
        XCTAssertEqual(delegate.finishes, 1)
        XCTAssertFalse(success.isViewLoaded)
    }

    /// Close and escape both land in `closeAction`: while the screen is
    /// already being dismissed, the send flow is not finished a second time.
    func testTheSendSuccessScreenFinishesTheSendFlowOnce() {
        let success = RecordingSuccessDetail(model: makeModel())
        let delegate = FinishCounter()
        success.delegate = delegate
        success.dismissing = true

        success.closeAction()
        _ = success.accessibilityPerformEscape()

        XCTAssertEqual(success.dismissals, 0)
        XCTAssertEqual(delegate.finishes, 0)
    }

    /// Close, then escape before the dismissal is over: the send flow
    /// finishes once.
    func testCloseThenEscapeFinishesTheSendFlowOnce() {
        let success = RecordingSuccessDetail(model: makeModel())
        let delegate = FinishCounter()
        success.delegate = delegate

        success.closeAction()
        _ = success.accessibilityPerformEscape()

        XCTAssertEqual(success.dismissals, 1)
        XCTAssertEqual(delegate.finishes, 1)
    }

    /// A removal's outcome is still due: escape closes nothing, on the send
    /// success screen and on the plain detail alike.
    func testEscapeClosesNothingWhileARemovalIsHeld() {
        let success = RecordingSuccessDetail(model: makeModel())
        let delegate = FinishCounter()
        success.delegate = delegate
        success.viewModel.holdsScreenForRemoval = true

        XCTAssertTrue(success.accessibilityPerformEscape())
        XCTAssertEqual(success.dismissals, 0)
        XCTAssertEqual(delegate.finishes, 0)

        let detail = makeDetail()
        let hook = CountingHook(returning: true)
        detail.onAccessibilityEscape = hook.callAsFunction
        detail.viewModel.holdsScreenForRemoval = true

        XCTAssertTrue(detail.accessibilityPerformEscape())
        XCTAssertEqual(hook.calls, 0)
    }

    // MARK: - Helpers

    /// A success screen that records its dismissal instead of running one.
    private final class RecordingSuccessDetail: SuccessTxDetailViewController {
        var dismissing = false
        private(set) var dismissals = 0

        override var isBeingDismissed: Bool { dismissing }

        override func dismiss(animated flag: Bool, completion: (() -> Void)? = nil) {
            dismissals += 1
            // A real dismissal is under way from here on.
            dismissing = true
            completion?()
        }
    }

    private final class FinishCounter: NSObject, SuccessTxDetailViewControllerDelegate {
        private(set) var finishes = 0

        func txDetailViewControllerDidFinish(controller: SuccessTxDetailViewController) {
            finishes += 1
        }
    }

    private final class CountingHook {
        private let result: Bool
        private(set) var calls = 0

        init(returning result: Bool) {
            self.result = result
        }

        func callAsFunction() -> Bool {
            calls += 1
            return result
        }
    }

    /// A detail whose `presentedViewController` is set, without loading the view or putting it
    /// in a window.
    private final class PresentingDetail: TXDetailViewController {
        private let presented = UIViewController()

        override var presentedViewController: UIViewController? {
            presented
        }
    }

    private func makeModel() -> TxDetailModel {
        TxDetailModel(transaction: Transaction(
            syntheticTxid: Data(repeating: 1, count: 32),
            directionRaw: 0,
            netAmount: 100,
            fee: nil,
            contextRaw: 0,
            date: Date(timeIntervalSince1970: 1)))
    }

    private func makeDetail() -> TXDetailViewController {
        TXDetailViewController(model: makeModel())
    }

    private func makePresentingDetail() -> TXDetailViewController {
        PresentingDetail(model: makeModel())
    }
}
