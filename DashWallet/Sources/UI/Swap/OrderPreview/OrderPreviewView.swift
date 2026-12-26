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

struct OrderPreviewView: View {
    private enum Layout {
        static let cardSpacing: CGFloat = 2
        static let rowHPadding: CGFloat = 14
        static let rowVPadding: CGFloat = 12
        static let coinLogoSize: CGFloat = 20
        static let coinLogoCornerRadius: CGFloat = 7
        static let logoTextSpacing: CGFloat = 8
        static let labelSpacing: CGFloat = 20
        static let infoSpacing: CGFloat = 6
        static let rowMinHeight: CGFloat = 46
    }

    @ObservedObject var viewModel: OrderPreviewViewModel
    let onCancel: () -> Void

    var body: some View {
        // This view is only the editable order-preview form. Once a swap is submitted, the
        // full-screen transaction status flow (pending → success / failure) is pushed by
        // OrderPreviewHostingController, which observes `viewModel.swapStatus`.
        orderPreviewContent
            .dexOfflineToast(isOnline: viewModel.isOnline)
            .task { await viewModel.onAppearLoad() }
            .alert(
                String(localized: "Swap in progress", comment: "Dash DEX › Order preview: title of the alert shown when another swap is still running."),
                isPresented: pendingSwapAlertIsPresented
            ) {
                Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it.")) {
                    viewModel.pendingSwapAlertMessage = nil
                }
            } message: {
                Text(viewModel.pendingSwapAlertMessage ?? "")
            }
    }

    private var pendingSwapAlertIsPresented: Binding<Bool> {
        Binding(
            get: { viewModel.pendingSwapAlertMessage != nil },
            set: { isPresented in
                if !isPresented {
                    viewModel.pendingSwapAlertMessage = nil
                }
            }
        )
    }

    private var orderPreviewContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(leading: {
                DashUIKit.NavigationBarElement.back.button { onCancel() }
            })

            TopIntro(title: String(localized: "Order preview",
                comment: "Dash DEX › Order preview: screen title; it shows the swap before it is confirmed. Order = a swap request."))
                .padding(.top, 10)
                .padding(.horizontal, 20)
                .padding(.bottom, 20)

            VStack(spacing: Layout.cardSpacing) {
                fromRow
                toRow
                addressRow
                purchaseRow
                feeRow
                networkRow
                totalRow
            }
            .modifier(MenuViewModifier(shadowRadius: 20))
            .padding(.horizontal, 20)

            Text(String(localized: "The final amount you receive may differ from this estimate by up to \(SwapKitConstants.defaultSlippagePercent)% due to price slippage.",
                comment: "Dash DEX › Order preview: note under the amounts. %lld = the largest difference in percent (e.g. 2), followed by the percent sign."))
                .dashFont(.caption1)
                .foregroundColor(Color.dash.tertiaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                .padding(.top, 12)

            Spacer(minLength: 0)

            VStack(spacing: 16) {
                HStack(spacing: 0) {

                    HStack(spacing: 8) {
                        DashIcon.SystemMessage.timerSmall.image

                        Text(String(localized: "Quote expires",
                            comment: "Dash DEX › Order preview: label before the countdown until the price offer ends. Quote = the price offer."))
                            .dashFont(.subheadMedium)
                            .foregroundColor(Color.dash.primaryText)
                    }

                    Spacer(minLength: 0)

                    //Timer ~ 10 sec
                    Text(viewModel.timerText)
                        .dashFont(.subheadMedium)
                        .foregroundColor(Color.dash.primaryText)
                }
                .padding(.horizontal, 20)

                DashUIKit.DashButton(
                    text: viewModel.confirmButtonText,
                    isEnabled: !(viewModel.isSubmitting || viewModel.isRefreshing || !viewModel.isOnline),
                    fillsWidth: true,
                    size: .large,
                    style: .filledBlue
                ) {
                    Task { await viewModel.handlePrimaryAction() }
                }
            }
            .padding(.horizontal, 60)
            .padding(.vertical, 20)
        }
    }

    // MARK: - Rows

    private var fromRow: some View {
        HStack(spacing: Layout.labelSpacing) {
            Text(String(localized: "From", comment: "Dash DEX › Order preview: label of the row with the coin the user gives. Preposition."))
                .dashFont(.subheadMedium)
                .foregroundColor(Color.dash.tertiaryText)
                .fixedSize()

            HStack(spacing: Layout.logoTextSpacing) {
                Icon(name: .custom("dashCircleFilled"))
                    .frame(width: Layout.coinLogoSize, height: Layout.coinLogoSize)
                    .clipShape(.rect(cornerRadius: Layout.coinLogoCornerRadius))

                Text(String(localized: "Dash Wallet",
                    comment: "Dash DEX and DashSpend: label of the source of the funds, the user's main Dash balance in this app. Dash Wallet is the app's name."))
                    .dashFont(.subhead)
                    .foregroundColor(Color.dash.primaryText)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, Layout.rowHPadding)
        .padding(.vertical, Layout.rowVPadding)
        .frame(minHeight: Layout.rowMinHeight)
    }

    private var toRow: some View {
        HStack(spacing: Layout.labelSpacing) {
            Text(String(localized: "To", comment: "Dash DEX › Order preview: label of the row with the coin the user gets. Preposition."))
                .dashFont(.subheadMedium)
                .foregroundColor(Color.dash.tertiaryText)
                .fixedSize()

            HStack(spacing: Layout.logoTextSpacing) {
                SwapCoinIconView(
                    coin: viewModel.coin,
                    size: Layout.coinLogoSize,
                    cornerRadius: Layout.coinLogoCornerRadius
                )

                Text(viewModel.coin.name)
                    .dashFont(.subhead)
                    .foregroundColor(Color.dash.primaryText)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, Layout.rowHPadding)
        .padding(.vertical, Layout.rowVPadding)
        .frame(minHeight: Layout.rowMinHeight)
    }

    private var addressRow: some View {
        OrderPreviewTableRow(
            leading: String(localized: "\(viewModel.coin.name) address",
                comment: "Dash DEX › Order preview: row title for the address the coins go to. %@ = the coin's name (e.g. Bitcoin)."),
            trailing: viewModel.address,
            rowHPadding: Layout.rowHPadding,
            rowVPadding: Layout.rowVPadding,
            labelSpacing: Layout.labelSpacing,
            rowMinHeight: Layout.rowMinHeight
        )
    }

    private var purchaseRow: some View {
        OrderPreviewTableRow(
            leading: String(localized: "Purchase", comment: "Order preview (Coinbase, Dash DEX): row title, the amount being bought. Noun."),
            trailing: viewModel.purchaseAmount,
            trailingSecondary: viewModel.purchaseFiatAmount,
            rowHPadding: Layout.rowHPadding,
            rowVPadding: Layout.rowVPadding,
            labelSpacing: Layout.labelSpacing,
            rowMinHeight: Layout.rowMinHeight
        )
    }

    private var feeRow: some View {
        OrderPreviewFeeRow(
            feeTitle: viewModel.feeLabel,
            feeText: viewModel.mayaFee,
            feeTextSecondary: viewModel.mayaFeeFiatAmount,
            usesGenericFeeInfo: viewModel.usesGenericFeeLabel,
            rowHPadding: Layout.rowHPadding,
            rowVPadding: Layout.rowVPadding,
            labelSpacing: Layout.labelSpacing,
            infoSpacing: Layout.infoSpacing,
            rowMinHeight: Layout.rowMinHeight
        )
    }

    private var totalRow: some View {
        HStack(alignment: .lastTextBaseline, spacing: Layout.labelSpacing) {
            Text(String(localized: "Total", comment: "Dash DEX › Order preview: label of the row with the total amount. Noun."))
                .dashFont(.subheadMedium)
                .foregroundColor(Color.dash.tertiaryText)

            Text(viewModel.totalAmount)
                .dashFont(.title3Medium)
                .foregroundColor(Color.dash.primaryText)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, Layout.rowHPadding)
        .padding(.vertical, Layout.rowVPadding)
    }

    /// Execution network row — AC#5: shows which provider (Maya, NEAR, …) runs this swap.
    private var networkRow: some View {
        OrderPreviewTableRow(
            leading: String(localized: "Network", comment: "Dash DEX › Order preview: row title; the value is the swap service that runs this swap (e.g. Maya, NEAR). A noun."),
            trailing: viewModel.resolvedExecutionNetwork,
            rowHPadding: Layout.rowHPadding,
            rowVPadding: Layout.rowVPadding,
            labelSpacing: Layout.labelSpacing,
            rowMinHeight: Layout.rowMinHeight
        )
    }
}

#if DEBUG
#Preview {
    let quote = SwapQuoteResult(
        error: nil,
        expectedAmountOut: "25700000",
        fees: SwapFeeResult(total: "320000", outbound: "180000"),
        inboundAddress: "XhzzCcWvvx3rFfbEgkf39rE5Bqt7TP66hR",
        memo: "=:ETH.ETH:0x1234...",
        executionNetwork: "Maya"
    )

    let viewModel = OrderPreviewViewModel(
        coin: SwapCryptoCurrency.supportedCoins[0],
        address: "bc1qxy2kgdygjrsqtzq2n0yrf2493p83kkfjhx0wlh",
        dashSatoshis: 10_000_000,
        fromDashAmount: "0.1",
        fromFiatAmount: "$2.75",
        cryptoFiatRate: 4000,
        fiatCurrencyCode: "USD",
        initialQuote: quote
    )

    OrderPreviewView(viewModel: viewModel, onCancel: {})
        .background(Color.dash.primaryBackground.ignoresSafeArea())
}
#endif
