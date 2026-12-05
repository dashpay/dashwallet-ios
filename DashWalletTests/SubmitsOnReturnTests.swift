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

@testable import dashpay
import XCTest

final class SubmitsOnReturnTests: XCTestCase {

    func testReturnTakesOutItsLineBreakAndSubmits() {
        let edit = SubmitsOnReturn.edit(from: "alice", to: "alice\n")
        XCTAssertEqual(edit?.text, "alice")
        XCTAssertEqual(edit?.isReturn, true)
    }

    func testReturnInTheMiddleSubmitsToo() {
        let edit = SubmitsOnReturn.edit(from: "alice", to: "al\nice")
        XCTAssertEqual(edit?.text, "alice")
        XCTAssertEqual(edit?.isReturn, true)
    }

    /// A paste that brings a line break is cleaned but does not submit.
    func testAPastedLineBreakIsTakenOutWithoutSubmitting() {
        let edit = SubmitsOnReturn.edit(from: "", to: "key\n")
        XCTAssertEqual(edit?.text, "key")
        XCTAssertEqual(edit?.isReturn, false)
        XCTAssertEqual(SubmitsOnReturn.edit(from: "a", to: "a\r\nb")?.isReturn, false)
    }

    func testAnEditWithoutALineBreakIsLeftAlone() {
        XCTAssertNil(SubmitsOnReturn.edit(from: "alic", to: "alice"))
        XCTAssertNil(SubmitsOnReturn.edit(from: "alice", to: ""))
    }
}
