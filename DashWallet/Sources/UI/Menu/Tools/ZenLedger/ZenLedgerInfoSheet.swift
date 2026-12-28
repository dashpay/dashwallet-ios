//
//  Created by Andrei Ashikhmin
//  Copyright © 2024 Dash Core Group. All rights reserved.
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

private let logger = AppLogger(category: "zen-ledger-info-sheet")

struct ZenLedgerInfoSheet: View {
    @ObservedObject private var viewModel = ZenLedgerViewModel()
    @State private var showAlert: Bool = false
    @State private var errorAlert: Bool = false
    @State private var inProgress: Bool = false
    @Environment(\.presentationMode) private var presentationMode

    @Binding var safariLink: String?

    var body: some View {
        VStack(spacing: 0) {
            // Content
            VStack(spacing: 0) {
                // Icon
                Image("zenledger-large")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 94, height: 100)
                    .padding(.top, 20)
                    .padding(.bottom, 10)

                // Text content
                VStack(alignment: .center, spacing: 6) {
                    Text(String(localized: "Simplify your crypto taxes",
                        comment: "Tools: subtitle of the ZenLedger menu row and title of the ZenLedger info sheet. ZenLedger is a crypto tax service."))
                        .font(.system(size: 28, weight: .bold))
                        .foregroundColor(Color.dash.primaryText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(String(localized: "Connect your crypto wallets to the ZenLedger platform. Learn more and get started with your Dash Wallet transactions.",
                        comment: "Tools › ZenLedger info sheet: description. ZenLedger is a crypto tax service, keep as is."))
                        .font(.system(size: 15))
                        .foregroundColor(Color.dash.secondaryText)
                        .multilineTextAlignment(.center)
                        .lineSpacing(5)
                        .fixedSize(horizontal: false, vertical: true)

                    // zenledger.io link
                    Button(action: {
                        safariLink = "https://app.zenledger.io/new_sign_up/"
                        presentationMode.wrappedValue.dismiss()
                    }) {
                        Text(verbatim: "zenledger.io")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.blue)
                    }
                    .padding(.top, 8)
                }
                .padding(.horizontal, 40)
                .padding(.top, 20)
                .padding(.bottom, 32)
            }

            Spacer()

            // Button
            VStack(spacing: 0) {
                DashButton(
                    text: String(localized: "Export all transactions",
                        comment: "Tools › ZenLedger info sheet: button, a verb phrase: send the whole transaction history to ZenLedger, a tax service."),
                    style: .filledBlue,
                    size: .large,
                    stretch: true,
                    isEnabled: true,
                    isLoading: inProgress,
                    action: { showAlert = true }
                )
                .padding(.horizontal, 60)
            }
            .padding(.top, 20)
            .padding(.bottom, 20)
        }
        .alert(isPresented: $showAlert) {
            resolveAlert()
        }
    }

    private func resolveAlert() -> Alert {
        if errorAlert {
            Alert(
                title: Text(String(localized: "Error",
                    comment: "Title of an error alert. Noun.")),
                message: Text(String(localized: "There was an error when exporting your transaction history to ZenLedger",
                    comment: "Menu › Tools › ZenLedger: alert message when sending the transaction history to ZenLedger failed. ZenLedger is a product name, do not translate.")),
                dismissButton: .cancel(Text(String(localized: "Close", comment: "Tools › ZenLedger: button that closes the error alert."))) {
                    errorAlert = false
                }
            )
        } else if !viewModel.isSynced {
            Alert(
                title: Text(String(localized: "The chain is syncing…",
                    comment: "Menu › Tools › ZenLedger: alert title when the wallet has not finished syncing with the Dash network.")),
                message: Text(String(localized: "Wait until the chain is fully synced, so we can review your transaction history.",
                    comment: "Menu › Tools › ZenLedger: alert message when the wallet has not finished syncing; the export needs the full transaction history.")),
                dismissButton: .cancel(Text(String(localized: "Close", comment: "Tools › ZenLedger: button that closes the alert saying the chain is still syncing.")))
            )
        } else {
            Alert(
                title: Text(String(localized: "Allow sending all transactions from Dash Wallet to Zenledger?",
                    comment: "Menu › Tools › ZenLedger: alert asking to send the transaction history to ZenLedger, a tax service. Keep the product names.")),
                primaryButton: .default(Text(String(localized: "Allow",
                    comment: "Menu › Tools › ZenLedger: alert button, a verb: allow sending the transaction history to ZenLedger."))) {
                    export()
                },
                secondaryButton: .cancel()
            )
        }
    }

    private func export() {
        Task {
            inProgress = true

            do {
                if let signupLink = try await viewModel.export() {
                    safariLink = signupLink
                    presentationMode.wrappedValue.dismiss()
                }
            } catch {
                logger.error("ZenLedger error: \(error)")
                errorAlert = true
                showAlert = true
            }

            inProgress = false
        }
    }
}
