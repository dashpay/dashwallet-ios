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

import XCTest
@testable import dashpay

@MainActor
final class KeysOverviewViewModelTests: XCTestCase {
    func testTapWhilePromptIsPendingAsksNothing() async {
        var prompts = 0
        var pending: CheckedContinuation<AuthenticationGate.Outcome, Never>?
        let viewModel = makeViewModel {
            prompts += 1
            // Only the first request suspends: a second one that gets through
            // answers at once, so the test fails instead of hanging.
            guard prompts == 1 else { return .ok }
            return await withCheckedContinuation { pending = $0 }
        }

        let first = Task { await viewModel.authorizeKeyAccess() }
        while pending == nil { await Task.yield() }
        let second = await viewModel.authorizeKeyAccess()

        XCTAssertFalse(second)
        XCTAssertEqual(prompts, 1)
        pending?.resume(returning: .ok)
        let firstAllowed = await first.value
        XCTAssertTrue(firstAllowed)
    }

    func testOnlyAnAcceptedPINOpensAndEveryAnswerFreesTheNextTap() async {
        var answers: [AuthenticationGate.Outcome] = [.cancelled, .failed, .timedOut, .ok]
        let viewModel = makeViewModel { answers.removeFirst() }

        for expected in [false, false, false, true] {
            let allowed = await viewModel.authorizeKeyAccess()
            XCTAssertEqual(allowed, expected)
        }
        XCTAssertTrue(answers.isEmpty)
    }

    func testAcceptedPINOpensNothingWhileTheAppIsNotActive() async {
        let viewModel = makeViewModel(isAppActive: false) { .ok }

        let allowed = await viewModel.authorizeKeyAccess()

        XCTAssertFalse(allowed)
    }

    private func makeViewModel(
        isAppActive: Bool = true,
        authenticate: @escaping @MainActor () async -> AuthenticationGate.Outcome) -> KeysOverviewViewModel {
        KeysOverviewViewModel(items: [], authenticate: authenticate, isAppActive: { isAppActive })
    }
}
