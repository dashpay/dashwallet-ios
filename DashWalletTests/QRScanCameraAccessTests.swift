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

import AVFoundation
import XCTest
@testable import dashpay

/// The payment scanner's camera permission: asking the first time, the
/// notifications around the system prompt, and the Settings alert after a
/// refusal. No camera is touched — the system's answer is stubbed.
@MainActor
final class QRScanCameraAccessTests: XCTestCase {
    /// A system prompt the test answers by hand.
    private final class Prompt {
        var status: AVAuthorizationStatus
        private(set) var requests = 0
        private var answer: ((Bool) -> Void)?

        init(_ status: AVAuthorizationStatus) { self.status = status }

        var access: QRScanCameraAccess {
            QRScanCameraAccess(status: { self.status },
                               request: { self.requests += 1; self.answer = $0 })
        }

        /// Answers from a background queue, as `AVCaptureDevice` does.
        func reply(_ granted: Bool) {
            let answer = answer
            DispatchQueue.global().async { answer?(granted) }
        }
    }

    private var posted: [Notification.Name] = []
    private var tokens: [NSObjectProtocol] = []

    override func setUp() {
        super.setUp()
        posted = []
        tokens = [Notification.Name.willRequestOSPermission, .didRequestOSPermission].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
                MainActor.assumeIsolated { self?.posted.append(note.name) }
            }
        }
    }

    override func tearDown() {
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
        tokens = []
        super.tearDown()
    }

    // MARK: QRScanCameraAccess

    func testAuthorizedIsGrantedWithoutAsking() {
        let prompt = Prompt(.authorized)
        var result: Bool?
        prompt.access.resolve { result = $0 }

        XCTAssertEqual(result, true)
        XCTAssertEqual(prompt.requests, 0)
        XCTAssertEqual(posted, [])
    }

    func testDeniedAndRestrictedAreRefusedWithoutAsking() {
        for status in [AVAuthorizationStatus.denied, .restricted] {
            let prompt = Prompt(status)
            var result: Bool?
            prompt.access.resolve { result = $0 }

            XCTAssertEqual(result, false, "\(status.rawValue)")
            XCTAssertEqual(prompt.requests, 0)
        }
        XCTAssertEqual(posted, [])
    }

    func testFirstTimeAsksAndPairsTheNotificationsWhenRefused() {
        let prompt = Prompt(.notDetermined)
        let answered = expectation(description: "answered")
        var result: Bool?
        prompt.access.resolve {
            XCTAssertTrue(Thread.isMainThread)
            result = $0
            answered.fulfill()
        }

        XCTAssertEqual(prompt.requests, 1)
        XCTAssertEqual(posted, [.willRequestOSPermission])

        prompt.reply(false)
        wait(for: [answered], timeout: 2)

        XCTAssertEqual(result, false)
        XCTAssertEqual(posted, [.willRequestOSPermission, .didRequestOSPermission])
    }

    func testFirstTimeAsksAndPairsTheNotificationsWhenGranted() {
        let prompt = Prompt(.notDetermined)
        let answered = expectation(description: "answered")
        var result: Bool?
        prompt.access.resolve {
            result = $0
            answered.fulfill()
        }

        prompt.reply(true)
        wait(for: [answered], timeout: 2)

        XCTAssertEqual(result, true)
        XCTAssertEqual(posted, [.willRequestOSPermission, .didRequestOSPermission])
    }

    // MARK: QRScanViewModel

    func testDeniedShowsTheSettingsAlert() {
        let viewModel = QRScanViewModel(model: DWQRScanModel(), cameraAccess: Prompt(.denied).access)
        viewModel.start()

        XCTAssertTrue(viewModel.showsCameraDeniedAlert)
    }

    func testRefusingTheFirstPromptShowsTheSettingsAlert() {
        let prompt = Prompt(.notDetermined)
        let viewModel = QRScanViewModel(model: DWQRScanModel(), cameraAccess: prompt.access)
        viewModel.start()
        XCTAssertFalse(viewModel.showsCameraDeniedAlert)

        let shown = expectation(description: "alert")
        let observation = viewModel.$showsCameraDeniedAlert.dropFirst().sink { if $0 { shown.fulfill() } }
        prompt.reply(false)
        wait(for: [shown], timeout: 2)
        observation.cancel()

        XCTAssertTrue(viewModel.showsCameraDeniedAlert)
    }

    func testRefusalAfterTheScannerClosedShowsNothing() {
        let prompt = Prompt(.notDetermined)
        let viewModel = QRScanViewModel(model: DWQRScanModel(), cameraAccess: prompt.access)
        viewModel.start()
        viewModel.stop()

        let didRequest = expectation(forNotification: .didRequestOSPermission, object: nil)
        prompt.reply(false)
        wait(for: [didRequest], timeout: 2)
        // The completion runs right after the notification, in the same main-queue block.
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        XCTAssertFalse(viewModel.showsCameraDeniedAlert)
    }
}
