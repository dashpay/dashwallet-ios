//
//  DevnetSettingsScreen.swift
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

// MARK: - DevnetSettingsViewModel

/// Settings → Devnet Settings. Edits the two user-editable devnet values
/// (`DevnetConfiguration`) and, when the wallet is already running on
/// devnet, restarts the runtime so a changed quorum URL / devnet name takes
/// effect immediately (the SDK reads them only at build/SPV-start time).
@MainActor
final class DevnetSettingsViewModel: ObservableObject {
    @Published var quorumURL: String
    @Published var devnetName: String
    @Published var statusMessage: String?
    /// Why the typed devnet name was refused, shown under the field. Nil
    /// while the name is usable — including while it is empty, which is how
    /// devnet is deliberately unconfigured.
    @Published var devnetNameError: String?
    /// True while a save is queued behind, or running on, the runtime's
    /// lifecycle queue; Save is disabled meanwhile so two saves cannot
    /// interleave their writes with one restart.
    @Published private(set) var isApplying = false

    /// The last-applied values, to detect whether a save changed anything
    /// the running devnet SDK/SPV depends on. Refreshed after each save so a
    /// second, identical save doesn't restart the runtime again.
    private var initialQuorumURL: String
    private var initialDevnetName: String

    init() {
        let quorum = DevnetConfiguration.quorumURL ?? ""
        let name = DevnetConfiguration.devnetName ?? ""
        quorumURL = quorum
        devnetName = name
        initialQuorumURL = quorum
        initialDevnetName = name
    }

    func save() {
        // The native SPV start rejects a name with whitespace or "/", and it
        // does so after the runtime has already been torn down. Refuse it
        // here instead, beside the field, and leave everything as it was.
        let trimmedName = devnetName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let error = DevnetConfiguration.devnetNameValidationError(trimmedName) {
            devnetNameError = error
            statusMessage = nil
            return
        }
        devnetNameError = nil

        let newQuorumURL = quorumURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let networkValuesChanged =
            newQuorumURL != initialQuorumURL || trimmedName != initialDevnetName
        let willBeConfigured = !newQuorumURL.isEmpty && !trimmedName.isEmpty
        initialQuorumURL = newQuorumURL
        initialDevnetName = trimmedName

        if !WalletEnvironment.isDevnet {
            statusMessage = String(
                localized: "Saved. The values apply when you switch to Devnet.",
                comment: "Settings › Devnet Settings: status after saving, when the app is not on the devnet now. Devnet = the name of the developer test network.")
        } else if !willBeConfigured {
            statusMessage = String(
                localized: "Saved, but Devnet needs both a Quorum URL and a Devnet Name — syncing will fail until both are set.",
                comment: "Settings › Devnet Settings: status after saving when one of the two required fields is empty. Quorum URL and Devnet Name are the field names.")
        } else if !networkValuesChanged {
            statusMessage = String(localized: "Saved.", comment: "Settings › Devnet Settings: status after saving when nothing that affects the connection changed.")
        } else {
            statusMessage = String(
                localized: "Saved. Devnet is reconnecting with the new settings.",
                comment: "Settings › Devnet Settings: status after saving while the app is on the devnet and reconnects with the new values.")
        }

        // The writes go through the runtime's lifecycle queue rather than
        // straight to UserDefaults: a start already in flight finishes with
        // the configuration it began with, and a changed quorum URL or name on
        // a running devnet is applied between a full teardown and the rebuild
        // (the SDK re-reads the quorum URL, SPV the peers and name, and the
        // stores open the named devnet's own `persistenceScope`). Nothing is
        // deleted — switching back finds the earlier chain's state where it was.
        isApplying = true
        Task { [weak self] in
            await SwiftDashSDKWalletRuntime.applyDevnetConfiguration(
                // Any changed coordinate restarts a running devnet, clearing
                // included: an incomplete configuration then stays stopped
                // instead of the wallet running on the previous devnet.
                restartIfRunningOnDevnet: networkValuesChanged
            ) {
                DevnetConfiguration.setQuorumURL(newQuorumURL)
                DevnetConfiguration.setDevnetName(trimmedName)
            }
            self?.isApplying = false
        }
    }
}

// MARK: - DevnetSettingsScreen

struct DevnetSettingsScreen: View {
    private let onBack: () -> Void
    @StateObject private var viewModel = DevnetSettingsViewModel()

    init(onBack: @escaping () -> Void) {
        self.onBack = onBack
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(leading: {
                DashUIKit.NavigationBarElement.back.button {
                    onBack()
                }
            })

            TopIntro(title: String(localized: "Devnet Settings",
                comment: "Settings › Devnet Settings: screen title; the screen sets up the connection to a devnet, a developer test network."))
                .padding(.leading, 20)
                .padding(.trailing, 60)
                .padding(.top, 10)
                .padding(.bottom, 20)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    field(
                        title: String(localized: "Quorum URL",
                            comment: "Settings › Devnet Settings: title of the field for the URL of the devnet's node-list server. Devnet = a developer test network."),
                        placeholder: "https://quorums.<devnet>.networks.dash.org",
                        text: $viewModel.quorumURL,
                        keyboard: .URL,
                        helper: String(
                            localized: "Base URL of the devnet's quorum-list server. SPV peers and Platform (DAPI) nodes are both auto-discovered from {Quorum URL}/masternodes — no manual peer entry.",
                            comment: "Settings › Devnet Settings: help under the Quorum URL field. Keep {Quorum URL} and /masternodes unchanged. SPV, DAPI = technical terms."))

                    field(
                        title: String(localized: "Devnet Name",
                            comment: "Settings › Devnet Settings: title of the field for the devnet's name. Devnet = a developer test network."),
                        placeholder: String(localized: "e.g. moutai (matches dashd -devnet=<name>)",
                            comment: "Settings › Devnet Settings: example placeholder in the Devnet Name field. Keep moutai and dashd -devnet=<name> unchanged."),
                        text: $viewModel.devnetName,
                        keyboard: .default,
                        helper: String(
                            localized: "The devnet chain name. It is embedded in the sync user agent (devnet.devnet-<name>) — devnet nodes reject connections without it. Each devnet keeps its own chain state, so naming a different one does not reinterpret this one's history.",
                            comment: "Settings › Devnet Settings: help text under the Devnet Name field. Keep devnet.devnet-<name> unchanged."),
                        error: viewModel.devnetNameError)

                    DashButton(
                        text: String(localized: "Save", comment: "Settings › Devnet Settings: button, a verb: save the entered devnet values."),
                        style: .filled,
                        size: .large
                    ) {
                        viewModel.save()
                    }
                    .disabled(viewModel.isApplying)
                    .padding(.top, 4)

                    if let status = viewModel.statusMessage {
                        Text(status)
                            .dashFont(.subhead)
                            .foregroundColor(Color.dash.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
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

    private func field(
        title: String,
        placeholder: String,
        text: Binding<String>,
        keyboard: UIKeyboardType,
        helper: String,
        error: String? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .dashFont(.subheadMedium)
                .foregroundColor(Color.dash.primaryText)

            TextField(placeholder, text: text)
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

// MARK: - Hosting controller

/// UIKit bridge for the Settings navigation stack, mirroring the sibling
/// hosting controllers in `SettingsScreen.swift`.
final class DevnetSettingsHostingViewController: BaseViewController {
    private weak var navController: UINavigationController?

    init(vc: UINavigationController?) {
        navController = vc
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .dw_background()

        let rootView = DevnetSettingsScreen(onBack: { [weak self] in
            self?.navigationController?.popViewController(animated: true)
        })
        let hostingController = UIHostingController(rootView: rootView)
        hostingController.view.backgroundColor = .clear
        dw_embedChild(hostingController)
    }
}

extension DevnetSettingsHostingViewController: NavigationBarDisplayable {
    var isBackButtonHidden: Bool { true }
    var isNavigationBarHidden: Bool { true }
}
