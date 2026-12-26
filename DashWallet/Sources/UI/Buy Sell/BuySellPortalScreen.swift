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

private struct MenuCardStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(6)
            .background(Color.dash.secondaryBackground)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: Color.dash.shadow, radius: 20, x: 0, y: 5)
            .padding(.horizontal, 20)
    }
}

struct BuySellPortalScreen: View {
    @Environment(\.colorScheme)
    private var colorScheme
    @ObservedObject var model: BuySellPortalModel
    private let onBack: () -> Void
    private let onTopper: () -> Void
    private let onCoinbase: () -> Void
    private let onUphold: () -> Void

    init(model: BuySellPortalModel,
         onBack: @escaping () -> Void,
         onTopper: @escaping () -> Void,
         onCoinbase: @escaping () -> Void,
         onUphold: @escaping () -> Void) {
        self.model = model
        self.onBack = onBack
        self.onTopper = onTopper
        self.onCoinbase = onCoinbase
        self.onUphold = onUphold
    }

    private var coinbaseItem: ServiceItem? {
        model.items.first { $0.service == .coinbase }
    }

    private var upholdItem: ServiceItem? {
        model.items.first { $0.service == .uphold }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(leading: {
                DashUIKit.NavigationBarElement.back.button(action: onBack)
            })

            TopIntro(
                title: String(localized: "Buy & Sell Dash",
                    comment: "Title of the Buy & Sell Dash screen, which lists the services to buy, sell and convert Dash, and of the Explore menu item that opens it."),
                subtitle: String(localized: "Select a service to buy, sell, convert and transfer Dash",
                    comment: "Subtitle under the Buy & Sell Dash title, on its screen and on the Explore menu item that opens it.")
            )

            VStack(spacing: 20) {
                // Topper
                VStack(spacing: 0) {
                    MenuItem(
                        title: String(localized: "Topper",
                            comment: "Topper, a service for buying Dash: Buy & Sell Dash item and Home shortcut label. Brand name, keep as is. 24 characters max."),
                        subtitle: String(localized: "Buy Dash · No account needed",
                            comment: "Buy & Sell Dash screen: subtitle of the Topper service, which sells Dash without an account. Keep the middle dot as a separator."),
                        icon: .custom("service-topper", maxHeight: 30),
                        action: onTopper
                    )
                    .frame(minHeight: 56)

                    HStack(spacing: 6) {
                        Image("service-uphold")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 18, height: 18)
                        Text(String(localized: "Powered by Uphold", comment: "Buy & Sell Dash: note naming the company that provides the service. Uphold is a company name."))
                            .font(.caption)
                            .foregroundColor(.dash.secondaryText)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(colorScheme == .dark ? Color.dash.whiteAlpha5 : Color.dash.primaryBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .modifier(MenuCardStyle())

                // Coinbase
                VStack(spacing: 0) {
                    MenuItem(
                        title: String(localized: "Coinbase", comment: "Buy & Sell Dash and the Home shortcut bar: name of the Coinbase exchange service. Brand name, keep as is."),
                        subtitle: coinbaseSubtitle,
                        icon: .custom("service-coinbase", maxHeight: 30),
                        trailingView: serviceBalanceView(item: coinbaseItem),
                        action: onCoinbase
                    )
                    .frame(minHeight: 56)
                }
                .modifier(MenuCardStyle())

                // Uphold
                VStack(spacing: 0) {
                    MenuItem(
                        title: String(localized: "Uphold",
                            comment: "Uphold, an exchange: Buy & Sell Dash item, alert title and Home shortcut label. Brand name, keep as is. 24 characters max."),
                        subtitle: upholdSubtitle,
                        icon: .custom("service-uphold", maxHeight: 30),
                        trailingView: serviceBalanceView(item: upholdItem),
                        action: onUphold
                    )
                    .frame(minHeight: 56)
                }
                .modifier(MenuCardStyle())
            }

            Spacer()
        }
        .background(Color.dash.primaryBackground)
        .navigationBarHidden(true)
    }

    // MARK: - Helpers

    private func serviceSubtitle(for item: ServiceItem?) -> String? {
        guard let item else {
            return String(localized: "Link your account", comment: "Buy & Sell Dash: subtitle under Coinbase or Uphold when no account of that service is linked yet.")
        }
        switch item.status {
        case .syncing:
            return String(localized: "Syncing...", comment: "Shown instead of an amount, a price or a status while the data is still syncing. Present participle.")
        case .authorized:
            return nil
        default:
            return String(localized: "Link your account", comment: "Buy & Sell Dash: subtitle under Coinbase or Uphold when no account of that service is linked yet.")
        }
    }

    private var coinbaseSubtitle: String? { serviceSubtitle(for: coinbaseItem) }
    private var upholdSubtitle: String? { serviceSubtitle(for: upholdItem) }

    private func serviceBalanceView(item: ServiceItem?) -> AnyView? {
        guard let item, item.status == .authorized, let formattedAmount = item.dashBalanceFormatted else {
            return nil
        }

        return AnyView(
            VStack(alignment: .trailing, spacing: 2) {
                HStack(spacing: 4) {
                    Text(formattedAmount)
                        .font(.footnote)
                        .fontWeight(.medium)
                    Image("dash-logo-black")
                        .resizable()
                        .renderingMode(.template)
                        .scaledToFit()
                        .frame(width: 12)
                }
                .foregroundColor(.dash.primaryText)
                if let fiat = item.fiatBalanceFormatted, (item.dashBalance ?? 0) > 0 {
                    Text(fiat)
                        .font(.caption)
                        .foregroundColor(.dash.secondaryText)
                }
            }
        )
    }
}
