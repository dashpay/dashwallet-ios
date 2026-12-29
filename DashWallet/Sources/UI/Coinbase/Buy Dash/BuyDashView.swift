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

// MARK: - BuyDashView

struct BuyDashView: View {
    @ObservedObject var viewModel: BuyDashViewModel
    let onBack: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(
                leading: { DashUIKit.NavigationBarElement.back.button { onBack() } }
            )

            VStack(alignment: .leading, spacing: 20) {
                TopIntro(title: viewModel.title, subtitle: viewModel.dashPrice)

                DashUIKit.EnterAmountView(
                    value: Binding(get: { viewModel.inputValue }, set: { viewModel.setInput($0) }),
                    selectedCurrency: $viewModel.selectedCurrency,
                    options: viewModel.currencyOptions
                )
                .frame(height: 70)

                ReceiveEstimateView(
                    isVisible: viewModel.receiveAmount != nil || viewModel.errorMessage != nil,
                    title: String(localized: "You will receive", comment: "Coinbase › Transfer Dash: label above the amount that arrives."),
                    amount: viewModel.receiveAmount,
                    fiat: viewModel.receiveFiat,
                    errorMessage: viewModel.errorMessage
                )
                .animation(.easeInOut(duration: 0.2), value: viewModel.receiveAmount)
                .animation(.easeInOut(duration: 0.2), value: viewModel.errorMessage)

                Spacer(minLength: 0)
            }
            .padding(.top, 10)
            .padding(.horizontal, 20)

            if viewModel.isNetworkOnline {
                HardwareNumericKeyboardView(
                    value: Binding(get: { viewModel.inputValue }, set: { viewModel.setInput($0) }),
                    showDecimalSeparator: true,
                    actionButtonText: String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
                    actionEnabled: viewModel.canContinue,
                    inProgress: viewModel.isProcessing,
                    helperText: String(localized: "Sending to:", comment: "Coinbase › Buy Dash: label before where the bought Dash is sent.") + " "
                        + String(localized: "Dash Wallet on this device", comment: "Coinbase › Buy Dash: the destination shown after 'Sending to:', this Dash Wallet app on the user's phone."),
                    actionHandler: { viewModel.buy() }
                )
            } else {
                NetworkUnavailableStateView()
                    .frame(maxWidth: .infinity, maxHeight: 320)
                    .padding(.horizontal, 20)
            }
        }
        .background(Color.dash.primaryBackground.ignoresSafeArea())
    }
}
