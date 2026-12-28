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

import SwiftUI
import DashUIKit

struct AboutDashView: View {

    @StateObject private var viewModel = AboutDashViewModel()

    var onBack: (() -> Void)? = nil
    var onContactSupport: (() -> Void)? = nil

    init(onBack: (() -> Void)? = nil, onContactSupport: (() -> Void)? = nil) {
        self.onBack = onBack
        self.onContactSupport = onContactSupport
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(
                leading: { DashUIKit.NavigationBarElement.back.button { onBack?() } }
            )

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Image(dash: .custom("logo"))
                        .padding(.vertical, 20)
                        .frame(maxWidth: .infinity, alignment: .center)

                VStack(alignment: .leading, spacing: 2) {
                    List1View(label: String(localized: "App version",
                        comment: "Settings › About: row title; the value is the app's version number. A noun."), value: viewModel.appVersion)
                }
                .modifier(MenuViewModifier())

                VStack(alignment: .leading, spacing: 2) {
                    List1View(label: String(localized: "Explore Dash",
                        comment: "Settings › About: row title; its value is the sync status of the Explore Dash data. Explore Dash is a feature name."),
                        value: viewModel.exploreStatus)
                    List1View(label: String(localized: "Last device sync",
                        comment: "Settings › About: row title; the value is when the Explore Dash merchant data was last synced to this device."), value: viewModel.lastDeviceSync)
                    List1View(label: String(localized: "Last device update",
                        comment: "Settings › About: row title; the value is the date of the Explore Dash merchant data now on this device."), value: viewModel.lastDeviceUpdate)
                }
                .modifier(MenuViewModifier())

                VStack(alignment: .leading, spacing: 2) {
                    MenuItem(
                        title: String(localized: "Review app", comment: "Settings › About: row that opens the App Store to rate and review the app. A verb phrase."),
                        icon: .custom("app-review"),
                        action: { viewModel.reviewApp() }
                    )
                    MenuItem(
                        title: String(localized: "Contact support", comment: "Settings › About: menu item, a verb phrase: contact the support team of this wallet app."),
                        icon: .custom("support"),
                        action: { onContactSupport?() }
                    )
                }
                .modifier(MenuViewModifier())

                VStack(alignment: .center, spacing: 2) {
                    VStack(alignment: .center, spacing: 2) {
                        Text(String(localized: "Dash Wallet is an open sourced app forked from Bitcoin Wallet",
                            comment: "Settings › About: note at the bottom of the screen. Dash Wallet and Bitcoin Wallet are app names, do not translate them."))
                            .dashFont(.footnote)
                            .foregroundStyle(Color.dash.tertiaryText)
                            .multilineTextAlignment(.center)

                        repositoryLink
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)

                    Text(String(localized: "Copyright © 2026 Dash Core Group",
                        comment: "Settings › About: copyright line at the bottom of the screen. Dash Core Group is a company name, do not translate it."))
                        .dashFont(.footnote)
                        .foregroundStyle(Color.dash.tertiaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                }
                .shadow(color: Color.dash.shadow, radius: 10, x: 0, y: 5)
                .padding(.horizontal, 20)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
        .background(Color.dash.primaryBackground)
        .alert(
            "" as String,
            isPresented: Binding(
                get: { viewModel.techInfo != nil },
                set: { if !$0 { viewModel.techInfo = nil } }
            ),
            presenting: viewModel.techInfo
        ) { _ in
            Button(String(localized: "Copy", comment: "Settings › About: button in the dialog with the app's technical details, a verb: copy the details to the clipboard.")) {
                viewModel.copyTechInfo()
                viewModel.techInfo = nil
            }
            Button(String(localized: "Copy Logs",
                comment: "Settings › About › technical info alert: button that exports the app's diagnostic logs as a file to share. A verb phrase.")) {
                viewModel.techInfo = nil
                viewModel.exportLogs()
            }
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."), role: .cancel) {
                viewModel.techInfo = nil
            }
        } message: { techInfo in
            Text(techInfo)
        }
        .sheet(
            isPresented: Binding(
                get: { viewModel.exportedLogsURL != nil },
                set: { if !$0 { viewModel.exportedLogsURL = nil } }
            )
        ) {
            if let url = viewModel.exportedLogsURL {
                ActivityView(activityItems: [url])
            }
        }
        .alert(
            String(localized: "Export Logs", comment: "Settings › About: title of the error alert when the diagnostic logs could not be exported. A verb phrase."),
            isPresented: Binding(
                get: { viewModel.logExportErrorMessage != nil },
                set: { if !$0 { viewModel.logExportErrorMessage = nil } }
            ),
            presenting: viewModel.logExportErrorMessage
        ) { _ in
            Button(String(localized: "OK", comment: "Button that closes an alert or message after the user has read it.")) { viewModel.logExportErrorMessage = nil }
        } message: { message in
            Text(message)
        }
    }

    private var repositoryLink: some View {
        guard let url = URL(string: viewModel.repositoryURL) else {
            return AnyView(EmptyView())
        }

        return AnyView(
            Link(destination: url) {
                Text(viewModel.repositoryURL)
                    .dashFont(.footnote)
                    .foregroundStyle(Color.dash.blueText)
                    .multilineTextAlignment(.center)
            }
        )
    }
}

#Preview {
    AboutDashView()
}
