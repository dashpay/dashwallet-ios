//
//  Created by Andrei Ashikhmin
//  Copyright © 2025 Dash Core Group. All rights reserved.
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
import DashUIKit
import UIKit

/// Set once the merchant-types explainer has been shown before Where to Spend.
private let kMerchantTypesShown = "merchantTypesInfoDialogShownKey"

struct ExploreMenuScreen: View {
    /// Weak: this page sits in `vc`'s own stack.
    private weak var vc: UINavigationController?
    private let showBackButton: Bool
    private let onShowSendPayment: () -> Void
    private let onShowReceivePayment: () -> Void
    private let onShowGiftCard: (Data) -> Void
    private let isTestnetProvider: () -> Bool
    private let receiveAddressProvider: () -> String?

    var shouldShowGetTestDash: Bool {
        isTestnetProvider()
    }

    init(vc: UINavigationController?,
         showBackButton: Bool = true,
         onShowSendPayment: @escaping () -> Void,
         onShowReceivePayment: @escaping () -> Void,
         onShowGiftCard: @escaping (Data) -> Void,
         isTestnetProvider: @escaping () -> Bool = { WalletEnvironment.isTestnet },
         receiveAddressProvider: @escaping () -> String? = { SwiftDashSDKReceiveAddressReader.receiveAddress() }) {
        self.vc = vc
        self.showBackButton = showBackButton
        self.onShowSendPayment = onShowSendPayment
        self.onShowReceivePayment = onShowReceivePayment
        self.onShowGiftCard = onShowGiftCard
        self.isTestnetProvider = isTestnetProvider
        self.receiveAddressProvider = receiveAddressProvider
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showBackButton {
                DashUIKit.NavigationBar(leading: {
                    DashUIKit.NavigationBarElement.back.button {
                        vc?.popViewController(animated: true)
                    }
                })
            }

            TopIntro(
                title: String(localized: "Explore Dash", comment: "Explore menu: screen title. Explore Dash is a feature name: find merchants and places to get Dash."),
                subtitle: String(localized: "Find merchants who accept Dash and where to buy it.", comment: "Explore menu: description under the Explore Dash title.")
            )
            .padding(.leading, 20)
            .padding(.trailing, 60)
            .padding(.top, 10)
            .padding(.bottom, 20)

            // Menu list
            VStack(spacing: 2) {
                if shouldShowGetTestDash {
                    MenuItem(
                        title: String(localized: "Get Test Dash",
                            comment: "Explore menu: title of the item that opens a faucet website, shown only on testnet. Test Dash = coins of the test network, with no value."),
                        subtitle: String(localized: "Test Dash is free and can be obtained from what is called a faucet.",
                            comment: "Explore menu: subtitle of the Get Test Dash item. Faucet = a website that gives out free test coins."),
                        icon: .custom("dashCurrency", maxHeight: 30),
                        action: { getTestDashAction() }
                    )
                    .frame(minHeight: 56)
                }

                MenuItem(
                    title: String(localized: "Buy & Sell Dash",
                        comment: "Title of the Buy & Sell Dash screen, which lists the services to buy, sell and convert Dash, and of the Explore menu item that opens it."),
                    subtitle: String(localized: "Select a service to buy, sell, convert and transfer Dash",
                        comment: "Subtitle under the Buy & Sell Dash title, on its screen and on the Explore menu item that opens it."),
                    icon: .custom("image.buy.and.sell", maxHeight: 30),
                    action: { showBuySellPortal() }
                )
                .frame(minHeight: 56)

                MenuItem(
                    title: String(localized: "Where to Spend?", comment: "Explore menu: title of the item that opens the list of merchants that accept Dash."),
                    subtitle: String(localized: "Find merchants that accept Dash payments", comment: "Explore menu: subtitle of the Where to Spend? item."),
                    icon: .custom("image-menu-merchant", maxHeight: 30),
                    action: { showWhereToSpend() }
                )
                .frame(minHeight: 56)

                MenuItem(
                    title: String(localized: "Username Marketplace",
                        comment: "Explore menu: title of the item that opens the Username Marketplace, where Dash usernames are bought and sold."),
                    subtitle: String(localized: "Buy, sell and transfer DashPay usernames", comment: "Username marketplace: Explore row subtitle"),
                    icon: .system("at.circle.fill"),
                    action: { showUsernameMarketplace() }
                )
                .frame(minHeight: 56)

                MenuItem(
                    title: String(localized: "ATMs", comment: "Explore menu: title of the item that opens the list of ATMs that buy or sell Dash. ATM = cash machine."),
                    subtitle: String(localized: "Find ATMs where you can buy or sell Dash", comment: "Explore menu: subtitle of the ATMs item. ATM = cash machine."),
                    icon: .custom("image-menu-atm", maxHeight: 30),
                    action: { showAtms() }
                )
                .frame(minHeight: 56)

            }
            .padding(6)
            .background(Color.dash.secondaryBackground)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: Color.dash.shadow, radius: 20, x: 0, y: 5)
            .padding(.horizontal, 20)

            Spacer()
        }
        .background(Color.dash.primaryBackground)
        .navigationBarHidden(true)
    }

    private func getTestDashAction() {
        if let paymentAddress = currentTestDashReceiveAddress() {
            UIPasteboard.general.string = paymentAddress
        }
        if let url = URL(string: "http://faucet.testnet.networks.dash.org/") {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }

    func currentTestDashReceiveAddress() -> String? {
        receiveAddressProvider()
    }

    private func showWhereToSpend() {
        if UserDefaults.standard.bool(forKey: kMerchantTypesShown) != true {
            let hostingController = UIHostingController(rootView: MerchantTypesDialog {
                UserDefaults.standard.setValue(true, forKey: kMerchantTypesShown)
                showMerchants()
            })
            hostingController.setDetent(640)
            vc?.present(hostingController, animated: true)
        } else {
            showMerchants()
        }
    }

    private func showMerchants() {
        let merchantVC = MerchantListViewController()
        merchantVC.customNavBar = MerchantListViewController.CustomNavBarConfiguration(
            title: String(localized: "Where to Spend", comment: "Explore › Where to Spend: screen title, the list of merchants that accept Dash."),
            onBack: { [weak merchantVC] in merchantVC?.closeOrPop() },
            onInfo: nil)
        merchantVC.payWithDashHandler = { onShowSendPayment() }
        merchantVC.onGiftCardPurchased = { txId in
            Self.popToRootAfterCurrentTransition(vc) {
                onShowGiftCard(txId)
            }
        }
        vc?.pushViewController(merchantVC, animated: true)
    }

    /// Takes the tab back to its root once the pay screen's own dismissal has finished, and only
    /// then runs `then` (which switches to Home and shows the card).
    ///
    /// Switching tabs while the pay screen's pop is still running left that pop unfinished while
    /// the tab was off screen, and the pop to the root asked for meanwhile was lost: the tab kept
    /// the whole Explore stack, with the tab bar over it when the user came back.
    static func popToRootAfterCurrentTransition(_ navigationController: UINavigationController?,
                                                then: @escaping () -> Void) {
        guard let navigationController else {
            DispatchQueue.main.async(execute: then)
            return
        }
        navigationController.afterCurrentTransition { [weak navigationController] in
            navigationController?.popToRootViewController(animated: false)
            then()
        }
    }

    /// Same auth gate the row carried in the More menu — the portal
    /// exposes account-linked balances (Coinbase/Uphold), so it stays
    /// behind PIN/biometrics wherever it is reached from.
    private func showBuySellPortal() {
        AuthenticationService.shared.authenticate(
            withPrompt: nil,
            usingBiometricAuthentication: DWGlobalOptions.sharedInstance().biometricAuthEnabled,
            alertIfLockout: true
        ) { authenticated, _, _ in
            guard authenticated else { return }
            let controller = BuySellPortalViewController.controller()
            vc?.pushViewController(controller, animated: true)
        }
    }

    private func showUsernameMarketplace() {
        let controller = UIHostingController(
            rootView: UsernameMarketplaceScreen(vc: vc))
        vc?.pushViewController(controller, animated: true)
    }

    private func showAtms() {
        let atmVC = AtmListViewController()
        atmVC.payWithDashHandler = { onShowReceivePayment() }
        atmVC.sellDashHandler = { onShowSendPayment() }
        vc?.pushViewController(atmVC, animated: true)
    }
}
