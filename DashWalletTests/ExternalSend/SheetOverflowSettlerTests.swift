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

/// A self-sizing sheet's body lowers its bound only for an overflow that holds once the sheet stopped moving: one
/// read while the sheet is still at its first detent, or while it grows to new content, is not the sheet's limit
/// (taking it would cap Confirm below its content and cut its buttons off).
@MainActor
final class SheetOverflowSettlerTests: XCTestCase {
    private final class FakeClock {
        var pending: [(id: Int, action: () -> Void)] = []
        private var next = 0

        func schedule(_ action: @escaping () -> Void) -> () -> Void {
            next += 1
            let id = next
            pending.append((id, action))
            return { [weak self] in self?.pending.removeAll { $0.id == id } }
        }
        func fire() {
            let due = pending
            pending = []
            due.forEach { $0.action() }
        }
    }

    private var clock = FakeClock()
    private var reported: [CGFloat] = []

    private func makeSettler(current: @escaping () -> CGFloat) -> SheetOverflowSettler {
        SheetOverflowSettler(
            schedule: { [clock] action in clock.schedule(action) },
            currentOverflow: current,
            onSettledOverflow: { [weak self] in self?.reported.append($0) })
    }

    func testAnOverflowGoneOnceTheSheetCaughtUpIsNeverReported() {
        var overflow: CGFloat = 180
        let settler = makeSettler { overflow }
        settler.sheetChanged()
        overflow = 0
        settler.sheetChanged()
        clock.fire()
        XCTAssertEqual(reported, [], "the sheet grew to its content: no limit")
    }

    func testAnOverflowThatHoldsAfterTheSheetSettledIsReportedOnce() {
        let overflow: CGFloat = 40
        let settler = makeSettler { overflow }
        settler.sheetChanged()
        settler.sheetChanged()
        clock.fire()
        XCTAssertEqual(reported, [40], "the system gives the sheet less than its content: the body scrolls")
    }

    func testNoOverflowSchedulesNothing() {
        let settler = makeSettler { 0 }
        settler.sheetChanged()
        XCTAssertTrue(clock.pending.isEmpty)
    }
}
