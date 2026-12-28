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

struct SendIntro<Content: View>: View {
    @State private var balanceHidden: Bool = true
    
    var title: String
    var preposition: String = String(localized: "to", comment: "Send › Enter amount: preposition between the title Send and the recipient (Send to address). Keep it short.")
    var destination: String? = nil
    var dashBalance: UInt64? = nil
    var balanceLabel: String? = nil
    var authCallback: ((@escaping (Bool) -> Void) -> Void)? = nil
    @ViewBuilder var avatarView: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.title)
                .fontWeight(.bold)
            
            if let destination = destination {
                HStack(spacing: 2) {
                    Text(preposition)
                        .font(.subheadline)
                    avatarView()
                        .padding(.leading, 2)
                        .frame(width: 20, height: 20)
                    Text(destination)
                        .font(.subheadline)
                        .padding(.leading, 2)
                }
                .padding(.top, 4)
                .padding(.bottom, 2)
            }
            
            if let dashBalance = dashBalance {
                HStack(spacing: 4) {
                    if let balanceLabel = balanceLabel {
                        Text(balanceLabel).font(.subheadline)
                    } else {
                        Text(String(localized: "Balance", comment: "Send screen: label before the user's balance, a noun; a colon and the amount follow.") + ":").font(.subheadline)
                    }

                    if balanceHidden {
                        Text(verbatim: "***********").font(.subheadline)
                    } else {
                        DashAmount(amount: Int64(dashBalance), font: .subheadline, showDirection: false)
                        Text(verbatim: "~").font(.subheadline)
                        FormattedFiatText(from: dashBalance)
                    }
                    
                    Button(action: {
                        toggleBalanceVisibility()
                    }) {
                        Image(systemName: balanceHidden ? "eye.slash.fill" : "eye.fill")
                            .resizable()
                            .scaledToFit()
                            .imageScale(.medium)
                            .frame(width: 17, height: 17)
                            .frame(width: 28, height: 28)
                            .foregroundColor(.dash.gray500)
                            .background(Color.dash.primaryText.opacity(0.05))
                            .clipShape(Circle())
                    }
                    .frame(width: 36, height: 36)
                }
                .foregroundColor(.dash.secondaryText)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
    
    private func toggleBalanceVisibility() {
        if let authCallback = authCallback, balanceHidden {
            authCallback { [self] isAuthenticated in
                if isAuthenticated {
                    balanceHidden.toggle()
                }
            }
        } else {
            balanceHidden.toggle()
        }
    }
    
    @ViewBuilder
    private func FormattedFiatText(from dashAmount: UInt64) -> some View {
        let text = (try? CurrencyExchanger.shared.convertDash(amount: dashAmount.dashAmount, to: App.fiatCurrency).formattedFiatAmount) ?? String(localized: "Not available",
            comment: "Shown instead of an amount, usually its value in local currency, when it cannot be calculated (e.g. no exchange rate). Adjective phrase.")
            
        Text(text)
            .font(.subheadline)
            .foregroundColor(.dash.secondaryText)
    }
}
