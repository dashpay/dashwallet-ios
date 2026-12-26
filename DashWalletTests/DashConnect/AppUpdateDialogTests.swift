//
//  AppUpdateDialogTests.swift
//  DashWalletTests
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

import SwiftUI
import XCTest
@testable import dashpay

@MainActor
final class AppUpdateDialogTests: XCTestCase {
    func testAScannedCodeGoesWhereItBelongs() {
        typealias Code = ConnectionsScreen.ScannedCode
        XCTAssertEqual(Code(" \(AppSignVector.uri)\n"), .signRequest(AppSignVector.uri))
        XCTAssertEqual(Code(" dashpay://future?v=3\n"), .needsNewerApp)
        for other in ["dashpay://connect?v=3", "dash-key:example", "dash-st:example", "https://example.com", "text", ""] {
            XCTAssertEqual(Code(other), .other, other)
        }
    }

    func testTheDialogShowsOnceOverWhatIsOnScreen() async throws {
        let (window, root) = try makeWindow()
        defer { window.isHidden = true }
        root.presentAppUpdateDialog(opening: { _ in })
        let dialog = try XCTUnwrap(root.presentedViewController as? UIHostingController<AppUpdateDialog>)

        root.presentAppUpdateDialog(opening: { _ in })
        XCTAssertTrue(root.presentedViewController === dialog)
        XCTAssertNil(dialog.presentedViewController, "a second link stacked another dialog")

        let alert = UIAlertController(title: "Not a Dash URL", message: nil, preferredStyle: .alert)
        let shown = expectation(for: NSPredicate { _, _ in !dialog.isBeingPresented }, evaluatedWith: nil)
        await fulfillment(of: [shown], timeout: 5)
        await withCheckedContinuation { up in
            dialog.present(alert, animated: false) { up.resume() }
        }
        XCTAssertTrue(alert.presentingViewController === dialog)
        root.presentAppUpdateDialog(opening: { _ in })
        XCTAssertNil(alert.presentedViewController, "a dialog went over the alert that covers the first one")
    }

    /// Closing an approval sheet declines its request.
    func testNotNowLeavesTheSheetUnderTheDialogOpen() async throws {
        let (window, root) = try makeWindow()
        defer { window.isHidden = true }
        let sheet = UIViewController()
        await withCheckedContinuation { shown in
            root.present(sheet, animated: false) { shown.resume() }
        }
        root.presentAppUpdateDialog(opening: { _ in })
        let dialog = try XCTUnwrap(sheet.presentedViewController as? UIHostingController<AppUpdateDialog>)

        dialog.rootView.onDismiss()
        await assertDismissed(from: sheet)
        XCTAssertTrue(root.presentedViewController === sheet)
    }

    func testOpeningTheAppStoreClosesTheDialog() async throws {
        let (window, root) = try makeWindow()
        defer { window.isHidden = true }
        var opened: [URL] = []
        root.presentAppUpdateDialog(opening: { opened.append($0) })
        let dialog = try XCTUnwrap(root.presentedViewController as? UIHostingController<AppUpdateDialog>)

        dialog.rootView.onOpenAppStore()
        XCTAssertEqual(opened.map(\.absoluteString), ["https://apps.apple.com/app/dash-wallet/id1206647026"])
        await assertDismissed(from: root)
    }

    func testNotNowClosesTheDialogAndOpensNothing() async throws {
        let (window, root) = try makeWindow()
        defer { window.isHidden = true }
        root.presentAppUpdateDialog(opening: { XCTFail("opened \($0)") })
        let dialog = try XCTUnwrap(root.presentedViewController as? UIHostingController<AppUpdateDialog>)

        dialog.rootView.onDismiss()
        await assertDismissed(from: root)
    }

    private func makeWindow() throws -> (UIWindow, UIViewController) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        return (window, root)
    }

    private func assertDismissed(from presenter: UIViewController, line: UInt = #line) async {
        let gone = expectation(for: NSPredicate { _, _ in presenter.presentedViewController == nil }, evaluatedWith: nil)
        await fulfillment(of: [gone], timeout: 5)
        XCTAssertNil(presenter.presentedViewController, line: line)
    }
}
