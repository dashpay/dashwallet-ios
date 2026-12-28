//
//  Created by Dash Core Group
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

// MARK: - RecoveryPhraseViewModelTests

@MainActor
final class RecoveryPhraseViewModelTests: XCTestCase {
    /// Placeholder words: the view model only splits and shows them.
    private let phrase = "one two three four five six seven eight nine ten eleven twelve"

    private func makeViewModel(
        mode: RecoveryPhraseViewModel.Mode,
        phrase: String? = nil,
        sleep: @escaping RecoveryPhraseViewModel.Sleep = { _ in }
    ) -> RecoveryPhraseViewModel {
        RecoveryPhraseViewModel(mode: mode, seedPhrase: DWSeedPhraseModel(seed: phrase ?? self.phrase), sleep: sleep)
    }

    // MARK: Continue gate

    func testBackupContinueWaitsForConfirmation() {
        let viewModel = makeViewModel(mode: .backup)
        XCTAssertFalse(viewModel.canContinue)

        viewModel.isConfirmed = true
        XCTAssertTrue(viewModel.canContinue)
    }

    func testPreviewDoneIsAlwaysEnabled() {
        let viewModel = makeViewModel(mode: .preview)
        XCTAssertTrue(viewModel.canContinue)
    }

    func testBackupWithoutWordsCannotContinue() {
        let viewModel = makeViewModel(mode: .backup, phrase: "")
        viewModel.isConfirmed = true

        XCTAssertFalse(viewModel.hasPhrase)
        XCTAssertFalse(viewModel.canContinue)
    }

    // MARK: Reveal

    func testRevealShowsEveryWordThenTheConfirmation() async {
        let delays = DelayRecorder()
        let viewModel = makeViewModel(mode: .backup) { delays.append($0) }

        await viewModel.appear(reduceMotion: false)

        XCTAssertEqual(viewModel.visibleWords, 12)
        XCTAssertTrue(viewModel.isConfirmationVisible)
        XCTAssertEqual(delays.values.filter { $0 == RecoveryPhraseViewModel.wordAppearance }.count, 12)
        XCTAssertEqual(delays.values.filter { $0 == RecoveryPhraseViewModel.confirmationDelay }.count, 1)
    }

    func testReduceMotionShowsTheWordsAtOnce() async {
        let delays = DelayRecorder()
        let viewModel = makeViewModel(mode: .preview) { delays.append($0) }

        await viewModel.appear(reduceMotion: true)

        XCTAssertEqual(viewModel.visibleWords, 12)
        XCTAssertFalse(viewModel.isConfirmationVisible)
        XCTAssertTrue(delays.values.isEmpty)
    }

    func testCancelledRevealStopsAndResumesOnTheNextAppearance() async {
        let delays = DelayRecorder()
        delays.isCancelled = true
        let viewModel = makeViewModel(mode: .backup) { delay in
            delays.append(delay)
            if delays.isCancelled { throw CancellationError() }
        }

        await viewModel.appear(reduceMotion: false)
        XCTAssertEqual(viewModel.visibleWords, 1)
        XCTAssertFalse(viewModel.isConfirmationVisible)

        delays.isCancelled = false
        await viewModel.appear(reduceMotion: false)
        XCTAssertEqual(viewModel.visibleWords, 12)
        XCTAssertTrue(viewModel.isConfirmationVisible)
    }

    func testCancellingTheViewTaskStopsTheReveal() async {
        let viewModel = makeViewModel(mode: .backup) { try await Task.sleep(for: .seconds($0 * 1000)) }

        let task = Task { await viewModel.appear(reduceMotion: false) }
        task.cancel()
        await task.value

        XCTAssertLessThan(viewModel.visibleWords, 12)
        XCTAssertFalse(viewModel.isConfirmationVisible)
    }
}

/// Records the requested delays; `isCancelled` makes the test's sleep throw.
private final class DelayRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TimeInterval] = []
    private var cancelled = false

    var values: [TimeInterval] { lock.withLock { recorded } }

    var isCancelled: Bool {
        get { lock.withLock { cancelled } }
        set { lock.withLock { cancelled = newValue } }
    }

    func append(_ value: TimeInterval) {
        lock.withLock { recorded.append(value) }
    }
}

// MARK: - RecoveryPhraseViewControllerTests

@MainActor
final class RecoveryPhraseViewControllerTests: XCTestCase {
    private func makePhraseController() -> RecoveryPhraseViewController {
        let model = DWPreviewSeedPhraseModel(existingSeedPhrase: "one two three four five six seven eight nine ten eleven twelve")
        return RecoveryPhraseViewController(model: model, mode: .backup)
    }

    func testLeavingTheAppClosesThePhraseUnderAnotherScreen() {
        let root = UIViewController()
        let phrase = makePhraseController()
        let navigation = UINavigationController(rootViewController: root)
        navigation.setViewControllers([root, phrase, UIViewController()], animated: false)

        phrase.closePhrase()

        XCTAssertEqual(navigation.viewControllers, [root])
    }

    func testLeavingTheAppClosesThePhraseOnTop() {
        let root = UIViewController()
        let phrase = makePhraseController()
        let navigation = UINavigationController(rootViewController: root)
        navigation.setViewControllers([root, phrase], animated: false)

        phrase.closePhrase()

        XCTAssertEqual(navigation.viewControllers, [root])
    }

    func testPhraseAsModalRootLeavesTheDismissalToThePresenter() {
        let phrase = makePhraseController()
        let navigation = UINavigationController(rootViewController: phrase)
        navigation.setViewControllers([phrase, UIViewController()], animated: false)

        phrase.closePhrase()

        XCTAssertEqual(navigation.viewControllers, [phrase])
    }

    func testVerifiedBackupKeepsOnlyTheSuccessScreen() {
        let root = UIViewController()
        let phrase = makePhraseController()
        let success = VerifiedSuccessfullyViewController.controller()
        let navigation = UINavigationController(rootViewController: root)
        navigation.setViewControllers([root, phrase, UIViewController(), success], animated: false)

        phrase.closePhrase()

        XCTAssertEqual(navigation.viewControllers, [root, success])
    }

    func testVerifiedBackupWithThePhraseAsRootKeepsOnlyTheSuccessScreen() {
        let phrase = makePhraseController()
        let success = VerifiedSuccessfullyViewController.controller()
        let navigation = UINavigationController(rootViewController: phrase)
        navigation.setViewControllers([phrase, UIViewController(), success], animated: false)

        phrase.closePhrase()

        XCTAssertEqual(navigation.viewControllers, [success])
    }
}

// MARK: - RevealSessionTests

final class RevealSessionTests: XCTestCase {
    func testARequestMadeInTheSessionIsCurrent() {
        let session = RevealSession()
        let token = session.token

        XCTAssertTrue(session.isCurrent(token))
    }

    func testLeavingTheAppEndsEveryPendingRequest() {
        let session = RevealSession()
        let first = session.token
        let second = session.token

        session.end()

        XCTAssertFalse(session.isCurrent(first))
        XCTAssertFalse(session.isCurrent(second))
    }

    func testARequestAfterReturningIsCurrent() {
        let session = RevealSession()
        session.end()

        XCTAssertTrue(session.isCurrent(session.token))
    }
}

// MARK: - BackupInfoViewControllerTests

@MainActor
final class BackupInfoViewControllerTests: XCTestCase {
    func testResigningActiveEndsThePendingRevealRequest() {
        let controller = BackupInfoViewController.controller(with: .reminder)
        controller.loadViewIfNeeded()
        let token = controller.revealSession.token

        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)

        XCTAssertFalse(controller.revealSession.isCurrent(token))
    }

    func testARequestFromBeforeResigningActiveShowsNothing() {
        let root = UIViewController()
        let controller = BackupInfoViewController.controller(with: .reminder)
        let navigation = UINavigationController(rootViewController: root)
        navigation.pushViewController(controller, animated: false)
        controller.loadViewIfNeeded()
        let token = controller.revealSession.token
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)

        controller.showSeedPhrase(token: token)

        XCTAssertEqual(navigation.viewControllers, [root, controller])
        XCTAssertNil(controller.presentedViewController)
    }
}
