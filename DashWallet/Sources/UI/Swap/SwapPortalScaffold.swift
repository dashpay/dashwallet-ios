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

import DashUIKit
import SwiftUI
import UIKit

struct SwapPortalScaffold: View {
    let logoIcon: DashIconSource
    let title: String
    let description: String
    var showBuy: Bool = false
    var isOnline: Bool = true
    var onBack: () -> Void
    var onBuyDash: (() -> Void)?
    var onSellDash: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            DashUIKit.NavigationBar(leading: {
                DashUIKit.NavigationBarElement.back.button { onBack() }
            })

            ScrollView {
                VStack(spacing: 20) {
                    introSection
                    actionsCard
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color.dash.primaryBackground.ignoresSafeArea())
        .dexOfflineToast(isOnline: isOnline)
    }

    private var introSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            logoContainer
            descriptionBlock
        }
        .modifier(MenuViewModifier(innerPadding: 20))
    }

    private var actionsCard: some View {
        VStack(spacing: 0) {
            if showBuy {
                Button(
                    action: { guard isOnline else { return }; onBuyDash?() },
                    label: {
                        DashUIKit.MenuItem(
                            leadingIcon: DashIcon.Menu.receive.source,
                            isEnabled: isOnline,
                            disabledLeadingIcon: disabledMenuIcon(
                                assetName: DashIcon.Menu.receiveDisabled.assetName,
                                fallbackName: "menu-receive"
                            ),
                            title: String(localized: "Buy Dash",
                                comment: "A verb phrase, buy Dash: a menu item and screen title on the Coinbase, Uphold and Dash DEX screens, and a button on an ATM's details in Explore."),
                            helpText: String(localized: "From any crypto to your Dash Wallet",
                                comment: "Dash DEX screen: help text under Buy Dash; another coin is swapped to Dash that arrives in this wallet."),
                            accessory: .none
                        )
                        .contentShape(.rect)
                    }
                )
                .buttonStyle(.plain)
                .disabled(!isOnline)
                .accessibilityIdentifier("swap_portal_buy")
            }

            Button(
                action: { guard isOnline else { return }; onSellDash?() },
                label: {
                    DashUIKit.MenuItem(
                        leadingIcon: DashIcon.Menu.send.source,
                        isEnabled: isOnline,
                        disabledLeadingIcon: disabledMenuIcon(
                            assetName: DashIcon.Menu.sendDisabled.assetName,
                            fallbackName: "menu-send"
                        ),
                        title: String(localized: "Sell Dash",
                            comment: "A verb phrase, sell Dash: a menu item on the Coinbase, Uphold and Dash DEX screens, and a button on an ATM's details in Explore."),
                        helpText: String(localized: "From Dash Wallet to any crypto",
                            comment: "Dash DEX screen: help text under Sell Dash; Dash from this wallet is swapped to another coin."),
                        accessory: .none
                    )
                    .contentShape(.rect)
                }
            )
            .buttonStyle(.plain)
            .disabled(!isOnline)
        }
        .modifier(MenuViewModifier())
    }

    private var logoContainer: some View {
        Image(dash: logoIcon)
            .resizable()
            .scaledToFit()
            .frame(width: 60, height: 60)
    }

    private var descriptionBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .dashFont(.title2)
                .foregroundColor(Color.dash.primaryText)

            Text(description)
                .dashFont(.footnote)
                .foregroundColor(Color.dash.secondaryText)
                .multilineTextAlignment(.leading)
                .lineSpacing(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func disabledMenuIcon(assetName: String, fallbackName: String) -> DashIconSource {
        if let image = UIImage(named: assetName, in: .dashUIKit, compatibleWith: nil) {
            return .uiImage(image)
        }

        return .custom(fallbackName, bundle: .dashUIKit)
    }
}
