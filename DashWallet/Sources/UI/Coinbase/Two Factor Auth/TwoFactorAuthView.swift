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

// MARK: - TwoFactorAuthView

struct TwoFactorAuthView: View {
    @ObservedObject var viewModel: TwoFactorAuthViewModel

    @Environment(\.openURL) private var openURL

    private var codeBinding: Binding<String> {
        Binding(get: { viewModel.code }, set: { viewModel.updateCode($0) })
    }

    var body: some View {
        VStack(spacing: 0) {
            DashUIKit.NavigationBar(
                leading: { DashUIKit.NavigationBarElement.back.button { viewModel.back() } }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    TopIntro(
                        title: String(localized: "Enter Coinbase 2FA code", comment: "Coinbase › Two-factor code screen: screen title asking for the Coinbase two-factor authentication code."),
                        subtitle: String(localized: "This extra step shows it’s really you trying to make a transaction.",
                                         comment: "Coinbase › Two-factor code screen: subtitle under the title.")
                    )

                    VStack(alignment: .leading, spacing: 8) {
                        codeField
                        hint
                    }

                    supportLink
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HardwareNumericKeyboardView(
                value: codeBinding,
                showDecimalSeparator: false,
                actionButtonText: String(localized: "Verify", comment: "Coinbase › Two-factor authentication: button, a verb: check the code the user typed."),
                actionEnabled: viewModel.canVerify,
                inProgress: viewModel.isVerifying,
                actionHandler: { viewModel.verify() }
            )
        }
        .background(Color.dash.primaryBackground.ignoresSafeArea())
    }

    private var codeField: some View {
        let placeholder = String(localized: "Coinbase 2FA code", comment: "Coinbase › Two-factor code screen: placeholder of the field for the two-factor authentication code.")
        return Text(viewModel.code.isEmpty ? placeholder : viewModel.code)
            .dashFont(.body)
            .foregroundColor(viewModel.code.isEmpty ? Color.dash.secondaryText : Color.dash.primaryText)
            .padding(.horizontal, 15)
            .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(viewModel.isInvalidCode ? Color.dash.red.opacity(0.1) : Color.dash.secondaryBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(viewModel.isInvalidCode ? Color.clear : Color.dash.blue, lineWidth: 1)
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(placeholder)
            .accessibilityValue(viewModel.code)
    }

    @ViewBuilder
    private var hint: some View {
        if viewModel.isInvalidCode {
            Label {
                Text(String(localized: "The code is incorrect. Please check and try again!", comment: "Coinbase › Two-factor code screen: error shown when the entered code is wrong."))
            } icon: {
                Image(systemName: "exclamationmark.circle.fill")
            }
            .dashFont(.footnote)
            .foregroundColor(Color.dash.red)
        } else {
            Text(String(localized: "It could be the code from the SMS on your phone. If not, enter the code from the authentication app.",
                        comment: "Coinbase › Two-factor code screen: hint under the code field, where to find the code."))
                .dashFont(.footnote)
                .foregroundColor(Color.dash.secondaryText)
        }
    }

    private var supportLink: some View {
        Button {
            openURL(kCoinbaseContactURL)
        } label: {
            (Text(String(localized: "Need help? ", comment: "Coinbase › Two-factor code screen: text before the 'Contact Coinbase Support' link. Keep the space at the end."))
                .foregroundColor(Color.dash.primaryText)
                + Text(String(localized: "Contact Coinbase Support", comment: "Coinbase: link on the two-factor code screen and button on the failed transfer screen, a verb phrase: contact Coinbase's support team."))
                .foregroundColor(Color.dash.blue))
                .dashFont(.subhead)
                .multilineTextAlignment(.leading)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isLink)
    }
}

#if DEBUG
#Preview("Empty") {
    TwoFactorAuthView(viewModel: TwoFactorAuthViewModel(idem: UUID()))
}

#Preview("Invalid code") {
    let viewModel = TwoFactorAuthViewModel(idem: UUID())
    viewModel.updateCode("123456")
    viewModel.showInvalidCode()
    return TwoFactorAuthView(viewModel: viewModel)
}
#endif
