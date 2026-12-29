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

import XCTest
@testable import dashpay

/// Which stored phrase backing up shows: the active wallet's own, never a
/// stand-in for it.
final class ActiveWalletIdResolutionTests: XCTestCase {
    private let active = Data(repeating: 0x0A, count: 32)
    private let other = Data(repeating: 0x0B, count: 32)
    private let third = Data(repeating: 0x0C, count: 32)

    private func resolve(_ registered: Data?, _ ids: [Data]) -> Data? {
        DWPreviewSeedPhraseModel.resolveActiveWalletId(registered: registered, among: ids)
    }

    func testARegisteredWalletWithItsPhraseStoredIsTheOne() {
        XCTAssertEqual(resolve(active, [other, active]), active)
        XCTAssertEqual(resolve(active, [active]), active)
    }

    func testARegisteredWalletWithNoPhraseIsNotReplacedByTheOnlyOtherOne() {
        XCTAssertNil(resolve(active, [other]))
    }

    func testARegisteredWalletWithNoPhraseIsNotReplacedAmongSeveral() {
        XCTAssertNil(resolve(active, [other, third]))
    }

    func testNothingRegisteredUsesTheOnlyStoredWallet() {
        XCTAssertEqual(resolve(nil, [other]), other)
    }

    func testNothingRegisteredAmongSeveralResolvesNothing() {
        XCTAssertNil(resolve(nil, [other, third]))
        XCTAssertNil(resolve(nil, []))
    }
}
