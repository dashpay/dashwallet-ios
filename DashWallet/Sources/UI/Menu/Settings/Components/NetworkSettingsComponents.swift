//
//  NetworkSettingsComponents.swift
//  DashWallet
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
import UIKit

// The parts the settings pages of the two developer networks share: a devnet
// (`DevnetSettingsScreen`) and the local network (`LocalNetworkSettingsScreen`).

/// The frame of a network settings page: back button, title and one card.
struct NetworkSettingsPage<Content: View>: View {
    let title: String
    let onBack: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(leading: {
                DashUIKit.NavigationBarElement.back.button {
                    onBack()
                }
            })

            TopIntro(title: title)
                .padding(.leading, 20)
                .padding(.trailing, 60)
                .padding(.top, 10)
                .padding(.bottom, 20)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    content
                }
                .padding(16)
                .background(Color.dash.secondaryBackground)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .shadow(color: Color.dash.shadow, radius: 20, x: 0, y: 5)
                .padding(.horizontal, 20)
            }

            Spacer(minLength: 0)
        }
        .background(Color.dash.primaryBackground)
        .navigationBarHidden(true)
    }
}

/// One editable value with its explanation, and the reason it was refused.
struct NetworkSettingsField: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    var keyboard: UIKeyboardType = .default
    let helper: String
    var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .dashFont(.subheadMedium)
                .foregroundColor(Color.dash.primaryText)

            TextField(placeholder, text: $text)
                .font(.system(.footnote, design: .monospaced))
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(10)
                .background(Color.dash.primaryBackground)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            if let error {
                Text(error)
                    .dashFont(.caption1)
                    .foregroundColor(Color.dash.errorText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(helper)
                .dashFont(.caption1)
                .foregroundColor(Color.dash.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The save button and, under it, what the last save did.
struct NetworkSettingsSaveSection: View {
    let isApplying: Bool
    let status: String?
    let onSave: () -> Void

    var body: some View {
        DashButton(
            text: String(localized: "Save", comment: "Settings › Devnet Settings, Local Network Settings: button, a verb: save the entered network values."),
            style: .filled,
            size: .large,
            action: onSave
        )
        .disabled(isApplying)
        .padding(.top, 4)

        if let status {
            Text(status)
                .dashFont(.subhead)
                .foregroundColor(Color.dash.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Hosting controller

/// UIKit bridge of a network settings page for the Settings navigation stack,
/// mirroring the sibling hosting controllers in `SettingsScreen.swift`.
final class NetworkSettingsHostingViewController<Screen: View>: BaseViewController, NavigationBarDisplayable {
    var isBackButtonHidden: Bool { true }
    var isNavigationBarHidden: Bool { true }

    private let makeScreen: (_ onBack: @escaping () -> Void) -> Screen

    init(makeScreen: @escaping (_ onBack: @escaping () -> Void) -> Screen) {
        self.makeScreen = makeScreen
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .dw_background()

        let hostingController = UIHostingController(rootView: makeScreen { [weak self] in
            self?.navigationController?.popViewController(animated: true)
        })
        hostingController.view.backgroundColor = .clear
        dw_embedChild(hostingController)
    }
}
