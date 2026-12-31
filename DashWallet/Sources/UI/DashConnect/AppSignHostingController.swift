//
//  AppSignHostingController.swift
//  DashWallet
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
import UIKit

/// Presents `AppSignSheet` over the tab bar, whatever tab is open, and hands
/// it the requests that come while it is up.
final class AppSignHostingController: UIHostingController<AppSignSheet>, UIAdaptivePresentationControllerDelegate {
    private let viewModel: AppSignViewModel
    /// The sheet that waits for what covers the tab bar to close. Held by that
    /// dismissal alone, so that one that never ends blocks no later request.
    private static weak var waitingForCover: AppSignHostingController?

    init(viewModel: AppSignViewModel) {
        self.viewModel = viewModel
        super.init(rootView: AppSignSheet(viewModel: viewModel))
        rootView.onTopUp = Self.topUp(over: self)
        // The PIN prompt brings its own keyboard; the sheet under it stays put.
        safeAreaRegions = .container
        viewModel.onClose = { [weak self] in self?.presentingViewController?.dismiss(animated: true) }

        modalPresentationStyle = .pageSheet
        sheetPresentationController?.detents = [.large()]
        sheetPresentationController?.preferredCornerRadius = 32
        presentationController?.delegate = self
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard isBeingDismissed else { return }
        NotificationCenter.default.post(name: DashConnectInbox.requestDidCloseNotification, object: nil)
    }

    @MainActor dynamic required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Shows `uri` on a new sheet (`makeScreen`), when no other request has the
    /// screen. What covers the tab bar is closed first, as for a
    /// `dashpay://connect` request.
    static func route(
        _ uri: String,
        carrier: AppSignCarrier,
        tabBar: UITabBarController,
        makeScreen: () -> AppSignHostingController
    ) {
        let screen = makeScreen()
        screen.viewModel.receive(uri, carrier: carrier)
        guard tabBar.presentedViewController != nil else {
            tabBar.present(screen, animated: true)
            return
        }
        waitingForCover = screen
        tabBar.dismiss(animated: false) {
            waitingForCover = nil
            tabBar.present(screen, animated: true)
        }
    }

    /// The sheet of a request over `tabBar`, also one that is about to come up;
    /// `nil` without one, or when it is closing.
    static func open(on tabBar: UITabBarController) -> AppSignHostingController? {
        if let waitingForCover { return waitingForCover }
        guard let sheet = tabBar.presentedViewController as? AppSignHostingController, !sheet.isBeingDismissed else { return nil }
        return sheet
    }

    /// Says on the sheet that another request is not taken while it is open.
    func refuseAnotherRequest() {
        viewModel.refuseAnotherRequest()
    }

    /// Swiped away: a request that was not decided is declined, and the sheet
    /// is gone, so nothing is asked about a return.
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        viewModel.decline(asksToReturn: false)
    }

    /// The identity top-up, over this sheet. `nil` in a build without
    /// DashPay, which has no top-up.
    private static func topUp(over controller: UIViewController) -> (() -> Void)? {
        #if DASHPAY
        return { [weak controller] in
            controller?.present(IdentityCreditGate.makeTopUpController(), animated: true)
        }
        #else
        return nil
        #endif
    }
}
