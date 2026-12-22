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
import DashUIKit
import SwiftUI
import XCTest

#if DASHPAY
/// The pay choice is hosted from UIKit, where SwiftUI's detents do not apply: the one self-sizing detent
/// (`SelfSizingSheetDetent`, also Request amount's) sizes the sheet to the height its content publishes, and again
/// whenever that height changes.
@MainActor
final class ContactPayChoiceSheetHostTests: XCTestCase {
    func testTheDetentIsTheContentHeightPlusTheHomeIndicatorUpToTheMaximum() {
        XCTAssertEqual(SelfSizingSheetDetent.detentHeight(content: 300, bottomInset: 34, maximum: 800), 334)
        XCTAssertEqual(SelfSizingSheetDetent.detentHeight(content: 900, bottomInset: 34, maximum: 800), 800)
    }

    func testANewContentHeightReplacesTheMeasuredOne() {
        let host = SelfSizingSheetDetent(controller: UIViewController(), initialHeight: 260)
        XCTAssertEqual(host.measuredHeight, 260)
        host.contentHeightDidChange(320)
        XCTAssertEqual(host.measuredHeight, 320, "the read's answer grew the content")
        host.contentHeightDidChange(320.2)
        XCTAssertEqual(host.measuredHeight, 320, "a sub-point change is ignored")
        host.contentHeightDidChange(0)
        XCTAssertEqual(host.measuredHeight, 320, "no height is not a height")
        host.contentHeightDidChange(240)
        XCTAssertEqual(host.measuredHeight, 240, "the content shrank")
    }

    /// The height the hosted content publishes reaches the host.
    func testTheHeightTheContentPublishesReachesTheHost() async {
        let content = Color.clear.frame(height: 10)
            .preference(key: DashUIKit.BottomSheetHeightPreferenceKey.self, value: 412)
        let host = ContactPayChoiceSheetHost(rootView: AnyView(content), initialHeight: 260)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        for _ in 0 ..< 200 where host.measuredHeight != 412 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(host.measuredHeight, 412)
        window.isHidden = true
    }

    /// As it appears, the host measures its content again at its own width (a page sheet on iPad is narrower than
    /// the screen it was seeded on).
    func testTheHostMeasuresItsContentAgainAtItsOwnWidth() {
        var widths: [CGFloat] = []
        let host = ContactPayChoiceSheetHost(rootView: AnyView(EmptyView()), initialHeight: 260, measure: { width in
            widths.append(width)
            return width == 320 ? 300 : 260
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 700))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
        XCTAssertEqual(widths.last, 320)
        XCTAssertEqual(host.measuredHeight, 300)
        window.isHidden = true
    }

    func testThePresentedSheetHasOneDetentSizedToItsContent() {
        let host = ContactPayChoiceSheetHost(rootView: AnyView(EmptyView()), initialHeight: 260)
        XCTAssertEqual(host.sheetPresentationController?.detents.count, 1)
        XCTAssertNotEqual(host.sheetPresentationController?.detents.first, .medium())
        XCTAssertNotEqual(host.sheetPresentationController?.detents.first, .large())
    }
}
#endif
