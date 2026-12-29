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

// MARK: - OperationStatusView

/// Full-screen success / failure result of a Coinbase operation.
struct OperationStatusView: View {
    @ObservedObject var viewModel: OperationStatusViewModel

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    illustration
                        .padding(.bottom, 30)
                        .accessibilityHidden(true)

                    VStack(spacing: 6) {
                        Text(viewModel.title)
                            .dashFont(.title1)
                            .foregroundColor(Color.dash.primaryText)
                            .multilineTextAlignment(.center)
                            .accessibilityAddTraits(.isHeader)

                        Text(viewModel.message)
                            .dashFont(.subhead)
                            .foregroundColor(Color.dash.secondaryText)
                            .multilineTextAlignment(.center)
                            .lineSpacing(3)
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    if viewModel.kind == .failure, let supportTitle = viewModel.supportButtonTitle {
                        DashUIKit.DashButton(
                            text: supportTitle,
                            size: .small,
                            style: .tintedBlue
                        ) {
                            viewModel.contactSupport()
                        }
                        .padding(.top, 20)
                    }
                }
                .padding(.horizontal, 40)
                .padding(.vertical, 20)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehaviorBasedOnSizeIfAvailable()
            .frame(maxHeight: .infinity)

            buttons
                .padding(.vertical, 20)
                .padding(.horizontal, 60)
        }
        .background(Color.dash.secondaryBackground.ignoresSafeArea())
    }

    @ViewBuilder
    private var illustration: some View {
        switch viewModel.kind {
        case .success: SuccessIllustration()
        case .failure: ErrorIllustration()
        }
    }

    @ViewBuilder
    private var buttons: some View {
        switch viewModel.kind {
        case .success:
            DashUIKit.DashButton(
                text: String(localized: "Close", comment: "Operation success screen: button that closes the screen after an operation finished."),
                fillsWidth: true,
                size: .large,
                style: .filledBlue
            ) {
                viewModel.close()
            }
        case .failure:
            VStack(spacing: 16) {
                DashUIKit.DashButton(
                    text: String(localized: "Retry", comment: "Button, a verb: try the failed action again."),
                    fillsWidth: true,
                    size: .large,
                    style: .filledBlue
                ) {
                    viewModel.retry()
                }

                DashUIKit.DashButton(
                    text: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."),
                    fillsWidth: true,
                    size: .large,
                    style: .tintedGray
                ) {
                    viewModel.close()
                }
            }
        }
    }
}

private extension View {
    /// Content that fits doesn't bounce; at large type sizes it scrolls.
    @ViewBuilder
    func scrollBounceBehaviorBasedOnSizeIfAvailable() -> some View {
        if #available(iOS 16.4, *) {
            scrollBounceBehavior(.basedOnSize)
        } else {
            self
        }
    }
}

#if DEBUG
#Preview("Success") {
    OperationStatusView(viewModel: OperationStatusViewModel(
        kind: .success,
        title: "Transfer successful",
        message: "It could take up to 10 minutes to transfer Dash from Coinbase to Dash Wallet on this device"
    ))
}

#Preview("Failure") {
    OperationStatusView(viewModel: OperationStatusViewModel(
        kind: .failure,
        title: "Transfer Failed",
        message: "Something went wrong. Please try again.",
        supportButtonTitle: "Contact Coinbase Support"
    ))
}

#Preview("Failure, large type") {
    OperationStatusView(viewModel: OperationStatusViewModel(
        kind: .failure,
        title: "Transfer Failed",
        message: "Something went wrong. Please try again.",
        supportButtonTitle: "Contact Coinbase Support"
    ))
    .environment(\.dynamicTypeSize, .accessibility3)
}
#endif
