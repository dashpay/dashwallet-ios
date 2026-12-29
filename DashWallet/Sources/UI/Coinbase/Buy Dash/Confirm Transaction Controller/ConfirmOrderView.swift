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

import DashUIKit
import SwiftUI

// MARK: - ConfirmOrderView

struct ConfirmOrderView: View {
    @ObservedObject var viewModel: ConfirmOrderViewModel
    let onBack: () -> Void
    let onCancel: () -> Void
    let onFeeInfo: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(
                leading: { DashUIKit.NavigationBarElement.back.button { onBack() } },
                central: {
                    Text(viewModel.title)
                        .dashFont(.calloutMedium)
                        .foregroundColor(Color.dash.primaryText)
                        .accessibilityAddTraits(.isHeader)
                },
                trailing: { EmptyView() }
            )

            ScrollView {
                VStack(spacing: 12) {
                    card {
                        ForEach(Array(viewModel.orderRows.enumerated()), id: \.element.id) { index, row in
                            if index > 0 {
                                Divider().padding(.leading, 16)
                            }
                            rowView(row)
                        }
                    }

                    card {
                        rowView(viewModel.amountInDash)
                        Text(viewModel.amountInDashNote)
                            .dashFont(.footnote)
                            .foregroundColor(Color.dash.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 14)
                    }

                    if !viewModel.isNetworkOnline {
                        NetworkUnavailableStateView()
                            .frame(maxWidth: .infinity, minHeight: 200)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
            }

            if viewModel.isNetworkOnline {
                HStack(spacing: 10) {
                    DashUIKit.DashButton(
                        text: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."),
                        isEnabled: !viewModel.isPlacingOrder,
                        fillsWidth: true,
                        size: .large,
                        style: .tintedGray,
                        action: onCancel
                    )

                    DashUIKit.DashButton(
                        text: String(localized: "Confirm", comment: "Coinbase › Buy Dash › Order preview: button, a verb: confirm and place the order."),
                        isLoading: viewModel.isPlacingOrder,
                        fillsWidth: true,
                        size: .large,
                        style: .filledBlue
                    ) {
                        viewModel.confirm()
                    }
                    .layoutPriority(1)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 20)
            }
        }
        .background(Color.dash.primaryBackground.ignoresSafeArea())
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.dash.secondaryBackground)
        )
    }

    private func rowView(_ row: ConfirmOrderViewModel.Row) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            HStack(spacing: 4) {
                Text(row.item.localizedTitle)
                    .dashFont(.subhead)
                    .foregroundColor(Color.dash.secondaryText)

                if row.item.hasInfo {
                    Button(action: onFeeInfo) {
                        Image(systemName: "info.circle")
                            .foregroundColor(Color.dash.blue)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(localized: "Fees in crypto purchases", comment: "Title of the sheet that explains the fees of a crypto purchase (Coinbase order preview and Dash DEX order preview)."))
                }
            }

            Spacer(minLength: 8)

            Text(row.value)
                .dashFont(row.item.isEmphasized ? .subheadMedium : .subhead)
                .foregroundColor(Color.dash.primaryText)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .accessibilityElement(children: .contain)
    }
}
