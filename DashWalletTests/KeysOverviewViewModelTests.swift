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
        var pending: CheckedContinuation<Bool, Never>?
        let viewModel = KeysOverviewViewModel(items: [], authenticate: {
            prompts += 1
            return await withCheckedContinuation { pending = $0 }
        })

        let first = Task { await viewModel.authorizeKeyAccess() }
        while pending == nil { await Task.yield() }
        let second = await viewModel.authorizeKeyAccess()

        XCTAssertFalse(second)
        XCTAssertEqual(prompts, 1)
        pending?.resume(returning: true)
        let firstAllowed = await first.value
        XCTAssertTrue(firstAllowed)
    }

    func testAnsweredPromptLetsTheNextTapAskAgain() async {
        var answers = [false, true]
        let viewModel = KeysOverviewViewModel(items: [], authenticate: { answers.removeFirst() })

        let refused = await viewModel.authorizeKeyAccess()
        let allowed = await viewModel.authorizeKeyAccess()

        XCTAssertFalse(refused)
        XCTAssertTrue(allowed)
    }
}
