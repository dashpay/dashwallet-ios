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

import Combine
import SwiftDashSDK
import SwiftUI
import UIKit

#if DASHPAY

/// The one way every screen pays a username (pay-any-username AC-08, AC-09): the pay choice over the screen, then the
/// screen's Core payment or the Send flow over it, ending back on it. It knows whether anything opened from Pay, or a
/// payment's result, is still over the screen: nothing closes under them. A screen only says whether it may close.
@MainActor
final class UsernamePayPresenter: ObservableObject {
    /// What Pay has open over the screen.
    enum Presented: Equatable {
        case none
        case payChoice
        /// The screen's own Core payment; `presetDuffs` is the amount «Pay via Core» carried (nil: none).
        case corePayment(presetDuffs: UInt64?)
        /// The Send flow, presented over the screen.
        case sendHost
    }

    /// One Send host opened from the screen: its reports reach the screen only while they are its own.
    struct SendHost: Hashable {
        fileprivate let number: Int
    }

    /// What the screen does once a Send host it opened has ended (`ExternalSendHostController.onEnd`).
    enum AfterSendEnd: Equatable {
        case nothing
        /// «Pay via Core»: the screen's Core payment opens with the carried amount (`presented`).
        case openCorePayment
    }

    @Published private(set) var presented: Presented = .none

    private let logName: String
    private let log: (String) -> Void
    private let start: (ExternalSendFlow, Destination) -> Void
    private var hostsOpened = 0
    /// The Send host open now, until it reports it ended.
    private var openHost: SendHost?
    /// Hosts that ended and whose result (a Toast) may still be on the screen, until each reports it settled.
    private var resultsOnScreen: Set<SendHost> = []

    /// `logName` heads the log lines: which screen Pay was tapped on.
    init(logName: String, log: @escaping (String) -> Void = { DWLogger.log($0) },
         start: @escaping (ExternalSendFlow, Destination) -> Void = { flow, destination in
             Task { await flow.start(destination: destination) }
         }) {
        self.logName = logName
        self.log = log
        self.start = start
    }

    var isCoveringScreen: Bool {
        switch presented {
        case .none: return false
        case .payChoice, .corePayment, .sendHost: return true
        }
    }

    /// Opens the pay choice; false while something Pay opened is still up. A result's Toast does not hold it.
    func tapPay() -> Bool {
        guard presented == .none else {
            log("\(logName): Pay refused, \(Self.coverName(presented)) open")
            return false
        }
        presented = .payChoice
        log("\(logName): Pay tapped")
        return true
    }

    /// Opens the screen's Core payment; false when no pay choice is open.
    @discardableResult
    func chooseCore() -> Bool {
        guard presented == .payChoice else { return false }
        presented = .corePayment(presetDuffs: nil)
        log("\(logName): pay choice Core")
        return true
    }

    /// Opens the Send flow; the host it returns is the one whose reports the screen takes (nil: no pay choice is open).
    @discardableResult
    func chooseShielded() -> SendHost? {
        guard presented == .payChoice else { return nil }
        hostsOpened += 1
        let host = SendHost(number: hostsOpened)
        openHost = host
        presented = .sendHost
        log("\(logName): pay choice Shielded")
        return host
    }

    /// The pay choice closed, by its X or a swipe: nothing was sent.
    func closePayChoice() {
        guard presented == .payChoice else { return }
        presented = .none
        log("\(logName): pay choice closed")
    }

    /// The Core payment is gone from the screen: the payer is back.
    func coreDismissed() {
        guard case .corePayment = presented else { return }
        presented = .none
        log("\(logName): back from the Core payment")
    }

    /// The Send flow `host` ended (nil finish: it left without one): the payer is back on the screen, where Pay opens
    /// again, or in the screen's Core payment after «Pay via Core», which only a `contact` is offered. Its result may
    /// still be on the screen until `sendSettled`. Another host's report changes nothing.
    @discardableResult
    func sendEnded(_ finish: ExternalSendFlow.Finish?, contact: ContactItem?, host: SendHost) -> AfterSendEnd {
        guard presented == .sendHost, openHost == host else { return .nothing }
        openHost = nil
        resultsOnScreen.insert(host)
        log("\(logName): Send ended (\(Self.outcomeClass(finish)))")
        switch contact.map({ SendToContactEntry.afterSend(finish, contact: $0) }) ?? .nothing {
        case .nothing:
            presented = .none
            return .nothing
        case .corePayment(let presetDuffs):
            presented = .corePayment(presetDuffs: presetDuffs)
            return .openCorePayment
        }
    }

    /// The result `host`'s end showed has left the screen (`ExternalSendHostController.onSettled`). Returns whether the
    /// screen closes now.
    func sendSettled(host: SendHost, mayClose: Bool) -> Bool {
        resultsOnScreen.remove(host)
        return shouldClose(mayClose: mayClose)
    }

    /// A screen that may close (its person is gone from the lists) does so only once nothing opened from Pay, and no
    /// Send result, is over it (AC-09).
    func shouldClose(mayClose: Bool) -> Bool {
        mayClose && !isCoveringScreen && resultsOnScreen.isEmpty
    }

    /// The pay choice `choice` over `screen`, then whichever way the payer picks. Call after `tapPay`.
    /// `openCore` opens the screen's Core payment, `mayClose` is asked and `close` called once nothing is over it.
    func open( // swiftlint:disable:this function_parameter_count
        _ choice: ContactPayChoiceViewModel, over screen: UIViewController, origin: ExternalSendHostController.Origin,
        openCore: @escaping (_ contact: PickedContact?, _ presetDuffs: UInt64?) -> Void, mayClose: @escaping () -> Bool,
        close: @escaping () -> Void
    ) {
        // `contact` is the one the sheet shows, with the profile read fresh on opening (MO-1237 AC-3).
        choice.onCore = { [weak self, weak screen] contact in
            let opens = self?.chooseCore() == true
            screen?.dismiss(animated: true) { if opens { openCore(contact, nil) } }
        }
        // Shielded pays whom the pay choice checked, not the screen's own copy, which follows the list sooner.
        choice.onShielded = { [weak self, weak screen] destination, contact in
            guard let self, let host = chooseShielded() else {
                screen?.dismiss(animated: true)
                return
            }
            screen?.dismiss(animated: true) {
                guard let screen else { return }
                self.openSend(to: destination, contact: contact, over: screen, origin: origin, host: host,
                              openCore: openCore, mayClose: mayClose, close: close)
            }
        }
        let sheet = ContactPayChoiceSheetHost.present(
            choice, over: screen, onClose: { [weak screen] in screen?.dismiss(animated: true) })
        sheet.onDisappear = { [weak self] in
            guard let self else { return }
            closePayChoice()
            if shouldClose(mayClose: mayClose()) { close() }
        }
    }

    // swiftlint:disable:next function_parameter_count
    private func openSend(
        to destination: Destination, contact: PickedContact?, over screen: UIViewController,
        origin: ExternalSendHostController.Origin, host: SendHost,
        openCore: @escaping (PickedContact?, UInt64?) -> Void, mayClose: @escaping () -> Bool,
        close: @escaping () -> Void
    ) {
        let flow = ExternalSendFlow()
        let controller = ExternalSendHostController(flow: flow, origin: origin)
        controller.onEnd = { [weak self] finish in
            guard let self else { return }
            switch sendEnded(finish, contact: contact?.item, host: host) {
            case .openCorePayment:
                if case .corePayment(let presetDuffs) = presented { openCore(contact, presetDuffs) }
            case .nothing:
                break
            }
        }
        controller.onSettled = { [weak self] in
            if self?.sendSettled(host: host, mayClose: mayClose()) == true { close() }
        }
        screen.present(controller, animated: true)
        start(flow, destination)
    }

    private static func coverName(_ presented: Presented) -> String {
        switch presented {
        case .none: return "nothing"
        case .payChoice: return "pay choice"
        case .corePayment: return "Core payment"
        case .sendHost: return "Send flow"
        }
    }

    private static func outcomeClass(_ finish: ExternalSendFlow.Finish?) -> String {
        switch finish {
        case .closed: return "closed"
        case .backToMenu: return "back"
        case .toast: return "in progress"
        case .success: return "sent"
        case .payViaCore: return "Pay via Core"
        case .failedAfterLeaving: return "not sent"
        case .leftHeldLock: return "lock held"
        case nil: return "left"
        }
    }
}
#endif
