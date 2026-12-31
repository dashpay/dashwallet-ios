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

#if DASHPAY
@testable import dashpay
import SwiftDashSDK
import UIKit
import XCTest

/// The screen the presenter presents over: keeps what it was asked to show, and dismisses at once.
private final class Screen: UIViewController {
    private(set) var shown: [UIViewController] = []

    override func present(_ viewController: UIViewController, animated: Bool, completion: (() -> Void)? = nil) {
        shown.append(viewController)
        completion?()
    }

    override func dismiss(animated: Bool, completion: (() -> Void)? = nil) {
        completion?()
    }
}

@MainActor
private final class Reader: ContactRecipientReading {
    func read(
        username: String, contactIdentityId: Data, source: ShieldedTipSource, withName: Bool
    ) async -> ContactRecipientAnswer {
        .payable(ShieldedTipReview(
            recipient: ShieldedTipRecipient(identityId: contactIdentityId,
                                            address: Data(repeating: 0xD4, count: 43)),
            change: .new, unresolved: false))
    }
}

@MainActor
private struct Profiles: ContactProfileRefreshing {
    func refresh(contactIdentityId: Data) async {}
}

/// pay-any-username AC-08, AC-09: every entry opens the pay choice and the Send flow through one presenter, returns to
/// its screen on each end, and closes nothing under an open payment.
@MainActor
final class UsernamePayPresenterTests: XCTestCase {
    private let screen = Screen()
    private var cores: [UInt64?] = []
    private var closes = 0
    private var started: [Destination] = []

    private func makePresenter() -> UsernamePayPresenter {
        UsernamePayPresenter(logName: "Add contact", log: { _ in }, start: { [unowned self] _, destination in
            started.append(destination)
        })
    }

    private func open(_ presenter: UsernamePayPresenter, mayClose: Bool = false) async -> ContactPayChoiceViewModel {
        let choice = ContactPayChoiceViewModel(
            identityId: Data(repeating: 0xE5, count: 32), username: "carol.dash", reader: Reader(),
            profiles: Profiles())
        XCTAssertTrue(presenter.tapPay())
        presenter.open(choice, over: screen, origin: .presenter,
                       openCore: { [unowned self] _, preset in cores.append(preset) },
                       mayClose: { mayClose }, close: { [unowned self] in closes += 1 })
        await choice.open()
        return choice
    }

    private func sendHost() throws -> ExternalSendHostController {
        try XCTUnwrap(screen.shown.last as? ExternalSendHostController)
    }

    func testShieldedOpensSendOverTheScreenAndEveryEndReturnsToIt() async throws {
        let carol = ContactTarget(identityId: Data(repeating: 0xE5, count: 32), username: "carol.dash",
                                  displayName: nil)
        let ends: [ExternalSendFlow.Finish?] = [
            .closed, .backToMenu, nil, .toast(title: "Sending", message: "Wait"),
            .success(.toast(message: "Sent"), txidWire: nil, callbackURL: nil),
            .failedAfterLeaving(SendFailedContent(title: "Failed", reason: "Offline.", info: "Nothing was sent.")),
            .leftHeldLock(finishing: false), .leftHeldLock(finishing: true),
            // Someone who is not a contact is never offered «Pay via Core»; a report of it lands on the screen.
            .payViaCore(carol, duffs: 1_000),
        ]
        for end in ends {
            let presenter = makePresenter()
            let choice = await open(presenter)
            choice.chooseShielded()
            XCTAssertEqual(presenter.presented, .sendHost)
            XCTAssertFalse(presenter.shouldClose(mayClose: true), "nothing closes under a payment")
            try sendHost().onEnd?(end)
            XCTAssertEqual(presenter.presented, .none, "\(String(describing: end))")
        }
        XCTAssertEqual(started.count, ends.count)
        XCTAssertTrue(cores.isEmpty)
    }

    /// The person is in none of the lists: the screen closes only once the result has left it.
    func testAScreenThatMayCloseClosesOnlyAfterTheResult() async throws {
        let presenter = makePresenter()
        let choice = await open(presenter, mayClose: true)
        choice.chooseShielded()
        let host = try sendHost()
        host.onEnd?(.closed)
        XCTAssertEqual(closes, 0)
        host.onSettled?()
        XCTAssertEqual(closes, 1)
    }

    func testClosingThePayChoiceSendsNothingAndLetsPayOpenAgain() async throws {
        let presenter = makePresenter()
        _ = await open(presenter)
        try XCTUnwrap(screen.shown.last as? ContactPayChoiceSheetHost).onDisappear?()
        XCTAssertEqual(presenter.presented, .none)
        XCTAssertTrue(started.isEmpty)
        XCTAssertTrue(presenter.tapPay())
    }

    /// A contact picked by a searched name goes on under it: to the Core payment, and back into it on «Pay via Core».
    func testThePickedContactReachesTheCorePaymentFromEveryWay() async throws {
        let listed = ContactItem.fixture(idByte: 0xE5, relationship: .established, username: "alice", alias: nil,
                                         createdAt: Date(timeIntervalSince1970: 1))
        let picked = PickedContact(listed, foundUsername: "bobby")
        let target = try XCTUnwrap(ContactTarget(contact: picked.item))
        var opened: [PickedContact?] = []

        for payViaCore in [false, true] {
            let presenter = makePresenter()
            let choice = ContactPayChoiceViewModel(
                picked: picked, reader: Reader(), profiles: Profiles(), payer: .registered)
            XCTAssertTrue(presenter.tapPay())
            presenter.open(choice, over: screen, origin: .presenter,
                           openCore: { contact, _ in opened.append(contact) }, mayClose: { false }, close: {})
            await choice.open()
            if payViaCore {
                choice.chooseShielded()
                try sendHost().onEnd?(.payViaCore(target, duffs: 1_000))
            } else {
                choice.chooseCore()
            }
        }

        XCTAssertEqual(opened, [picked, picked])
    }

    func testASecondPayWhileOneIsOpenOpensNothing() async {
        let presenter = makePresenter()
        _ = await open(presenter)
        XCTAssertFalse(presenter.tapPay())
    }
}
#endif
