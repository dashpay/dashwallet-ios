//
//  Created by Andrew Podkovyrin
//  Copyright © 2019 Dash Core Group. All rights reserved.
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

import UIKit
import SwiftUI
import DashUIKit
import Combine
import MessageUI

struct SettingsScreen: View {
    /// Weak: this page sits in `vc`'s own stack.
    private weak var vc: UINavigationController?
    // Retained solely for the frozen MainMenuViewController call site; the
    // rescan controls were removed with the dead DashSync rescan actions
    // (post-M6 there is no SDK rescan API), so this closure is never invoked.
    private let onDidRescan: () -> ()

    @StateObject private var viewModel = SettingsMenuViewModel()
    @State private var showNetworkAlert = false
    @State private var showCSVExportActivity = false

    init(vc: UINavigationController?, onDidRescan: @escaping () -> ()) {
        self.vc = vc
        self.onDidRescan = onDidRescan
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(leading: {
                DashUIKit.NavigationBarElement.back.button {
                    vc?.popViewController(animated: true)
                }
            })

            TopIntro(title: String(localized: "Settings", comment: "Settings: screen title of the app's settings. A noun."))
                .padding(.leading, 20)
                .padding(.trailing, 60)
                .padding(.top, 10)
                .padding(.bottom, 20)

            // Menu list
            VStack(spacing: 2) {
                // Keyed by title, not by the model's per-build UUID: a toggle
                // rebuilds the items, and a stable key lets SwiftUI update each
                // row in place — the switch slides and VoiceOver keeps its focus.
                ForEach(viewModel.items, id: \.title) { item in
                    row(for: item)
                }
            }
            .padding(6)
            .background(Color.dash.secondaryBackground)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: Color.dash.shadow, radius: 20, x: 0, y: 5)
            .padding(.horizontal, 20)

            Spacer()
        }
        .background(Color.dash.primaryBackground)
        .navigationBarHidden(true)
        .onReceive(viewModel.$navigationDestination) { destination in
            handleNavigation(destination)
        }
        .onReceive(viewModel.$showCSVExportActivity) { show in
            showCSVExportActivity = show
        }
        .networkChoiceAlert(
            isPresented: $showNetworkAlert,
            onMainnet: {
                Task {
                    if await viewModel.switchToMainnet() {
                        updateView()
                    }
                }
            },
            onTestnet: {
                Task {
                    if await viewModel.switchToTestnet() {
                        updateView()
                    }
                }
            },
            // Internal builds only — see `WalletEnvironment.isDevnetAvailable`.
            // A nil handler is what keeps the button out of the alert.
            onDevnet: WalletEnvironment.isDevnetAvailable ? {
                Task {
                    if await viewModel.switchToDevnet() {
                        updateView()
                    }
                }
            } : nil,
            // Debug builds only — see `WalletEnvironment.isLocalAvailable`.
            onLocal: WalletEnvironment.isLocalAvailable ? {
                Task {
                    if await viewModel.switchToLocal() {
                        updateView()
                    }
                }
            } : nil)
        .networkSwitchErrorAlert(message: $viewModel.networkSwitchErrorMessage)
        .sheet(isPresented: $viewModel.showAdvancedModeInfo) {
            AdvancedModeInfoSheet()
        }
        // Destination choice (Dash Wallet vs Shielded), the same sheet the
        // post-sync popup presents. Deliberately no `onDismiss` hook: unlike the
        // popup this row is user-initiated, so closing it must not persist a
        // "Later" that would suppress the popup for good.
        .sheet(isPresented: $viewModel.showCoinJoinMoveFundsSheet) {
            CoinJoinMoveFundsSheet(amountDuffs: viewModel.coinJoinLeftoverDuffs) {
                viewModel.showCoinJoinMoveFundsSheet = false
            }
            .presentationDetents([.medium, .large])
        }
        .coinJoinSweepAlerts(
            isConfirming: $viewModel.showCoinJoinSweepConfirmation,
            amount: viewModel.coinJoinLeftoverFormatted,
            moveText: viewModel.coinJoinMoveText,
            canMove: viewModel.canMoveCoinJoin,
            onConfirm: { Task { await viewModel.performCoinJoinSweep() } },
            errorMessage: $viewModel.coinJoinSweepErrorMessage)
        .sheet(isPresented: $showCSVExportActivity) {
            if let csvData = viewModel.csvExportData {
                ActivityView(activityItems: [csvData.file])
            }
        }
    }
    
    // MARK: - Rows

    /// One settings row, rendered by the design system's `MenuItem`.
    ///
    /// What a tap means is decided here, per row:
    ///
    /// - a toggle row that also has something to explain hands the explanation
    ///   to `MenuItem` as its row action: the icon and text are one button that
    ///   opens it, and the switch stays its own element that toggles (the info
    ///   glyph is drawn by `MenuItem` but is not itself a button);
    /// - every other row with an action is a button that runs it — for a plain
    ///   toggle row that is the toggle, so the whole row flips the switch.
    @ViewBuilder
    private func row(for item: MenuItemModel) -> some View {
        // One binding for the switch on screen and the one VoiceOver reads.
        let isOn = Self.toggleBinding(item)
        let content = Self.menuItem(for: item, isOn: isOn)
        // For a row wrapped in a button below, the row's full height is the
        // tap target: `MenuItem` draws no background of its own, so without
        // the shape a plain-style button would answer only on the icon and
        // text, not on the gaps or the strip the minimum height adds. A row
        // that explains its toggle is not wrapped: there only `MenuItem`'s own
        // icon-and-text button opens the explainer.
        .frame(minHeight: 60)
        .contentShape(Rectangle())

        if Self.explainerAction(item) != nil {
            // `MenuItem` already splits this row into the body button and the
            // switch. The group carries the row's name, so a UI test finds
            // both inside it.
            content
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(Self.accessibilityIdentifier(item))
        } else if let action = item.action {
            // For a plain toggle row the action is the toggle itself, so a tap
            // anywhere on the row flips the switch.
            Button(action: action) { content }
                .buttonStyle(.plain)
                .modifier(ToggleRowAccessibility(item: item, isOn: isOn))
                .accessibilityIdentifier(Self.accessibilityIdentifier(item))
        } else {
            content
        }
    }

    /// What the body of a toggle row opens instead of flipping the switch, or
    /// `nil` for a row that does not explain its toggle. The one place both
    /// `row(for:)` and `menuItem(for:isOn:)` decide the split.
    private static func explainerAction(_ item: MenuItemModel) -> (() -> Void)? {
        item.showToggle ? item.infoAction : nil
    }

    private static func menuItem(for item: MenuItemModel, isOn: Binding<Bool>) -> DashUIKit.MenuItem {
        let leadingIcon = item.icon.map(iconSource)
        let info: MenuItemInfo? = item.showInfo ? .round(color: Color.dash.gray300Alpha70) : nil
        let accessory: MenuItemAccessory = item.showToggle
            ? .toggle(isOn: isOn)
            : (item.details.map { .text($0) } ?? .none)

        if let explainer = explainerAction(item) {
            return DashUIKit.MenuItem(leadingIcon: leadingIcon, title: item.title, helpText: item.subtitle,
                                      info: info, accessory: accessory, action: explainer)
        }
        return DashUIKit.MenuItem(leadingIcon: leadingIcon, title: item.title, helpText: item.subtitle,
                                  info: info, accessory: accessory)
    }

    /// Names a row for UI tests, e.g. `settings_row_enable_voting`.
    private static func accessibilityIdentifier(_ item: MenuItemModel) -> String {
        "settings_row_\(item.title.lowercased().replacingOccurrences(of: " ", with: "_"))"
    }

    /// Writing through the switch runs the row's action, which is what the
    /// view model already uses to flip the underlying setting; the getter stays
    /// the model's value so a refresh is what moves the switch.
    private static func toggleBinding(_ item: MenuItemModel) -> Binding<Bool> {
        Binding(
            get: { item.isToggled },
            set: { _ in item.action?() }
        )
    }

    /// `IconName` predates `DashIconSource` and says the same things. The one
    /// field with no counterpart is `maxHeight`: `MenuItem` sizes its own icon.
    private static func iconSource(_ icon: IconName) -> DashIconSource {
        switch icon {
        case .system(let name):
            .system(name)
        case .custom(let name, let bundle, _):
            .custom(name, bundle: bundle)
        case .image(let uiImage, _):
            .uiImage(uiImage)
        }
    }

    private func handleNavigation(_ destination: SettingsMenuNavigationDestination?) {
        switch destination {
        case .currencySelector:
            showCurrencySelector()
        case .network:
            showNetworkAlert = true
        case .about:
            showAboutController()
        case .exportCSV:
            handleCSVExport()
        case .devnetSettings:
            showDevnetSettings()
        #if DASH_LOCALNET
        case .localNetworkSettings:
            showLocalNetworkSettings()
        #endif
        case .none:
            break
        }
        
        // Reset navigation destination after handling
        if destination != nil {
            viewModel.resetNavigation()
        }
    }
    
    private func showCurrencySelector() {
        let view = LocalCurrencyView(
            currencyCode: nil,
            leadingAction: .back { [weak vc] in
                vc?.popViewController(animated: true)
            },
            onSelect: { [weak vc] _ in
                vc?.popViewController(animated: true)
            }
        )
        let controller = LocalCurrencyHostingViewController(rootView: view)
        vc?.pushViewController(controller, animated: true)
    }
    
    private func showAboutController() {
        let controller = AboutDashHostingViewController()
        vc?.pushViewController(controller, animated: true)
    }

    private func showDevnetSettings() {
        let controller = NetworkSettingsHostingViewController { DevnetSettingsScreen(onBack: $0) }
        vc?.pushViewController(controller, animated: true)
    }

    #if DASH_LOCALNET
    private func showLocalNetworkSettings() {
        let controller = NetworkSettingsHostingViewController { LocalNetworkSettingsScreen(onBack: $0) }
        vc?.pushViewController(controller, animated: true)
    }
    #endif
    
    private func handleCSVExport() {
        Task {
            do {
                try await viewModel.exportCSV()
            } catch {
                // Handle error display if needed
            }
        }
    }
    
    private func updateView() {
        // Trigger view refresh after network change
        viewModel.resetNavigation()
    }
}



private final class LocalCurrencyHostingViewController: BaseViewController {
    private let rootView: LocalCurrencyView

    init(rootView: LocalCurrencyView) {
        self.rootView = rootView
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .dw_background()

        let hostingController = UIHostingController(rootView: rootView)
        hostingController.view.backgroundColor = .clear
        dw_embedChild(hostingController)
    }
}

extension LocalCurrencyHostingViewController: NavigationBarDisplayable {
    var isBackButtonHidden: Bool { true }
    var isNavigationBarHidden: Bool { true }
}

private final class AboutDashHostingViewController: BaseViewController {
    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .dw_background()

        let rootView = AboutDashView(
            onBack: { [weak self] in
                self?.navigationController?.popViewController(animated: true)
            },
            onContactSupport: { [weak self] in
                self?.presentSupportEmailController()
            }
        )

        let hostingController = UIHostingController(rootView: rootView)
        hostingController.view.backgroundColor = .clear
        dw_embedChild(hostingController)
    }
}

extension AboutDashHostingViewController: NavigationBarDisplayable {
    var isBackButtonHidden: Bool { true }
    var isNavigationBarHidden: Bool { true }
}

extension AboutDashHostingViewController: MFMailComposeViewControllerDelegate {
    func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
        controller.dismiss(animated: true)
    }
}

/// One element for VoiceOver on a plain toggle row: the row reads as the
/// switch it flips, with its state and subtitle, rather than a stateless
/// button next to a second switch element. Other rows are left as they are.
private struct ToggleRowAccessibility: ViewModifier {
    let item: MenuItemModel
    let isOn: Binding<Bool>

    func body(content: Content) -> some View {
        if item.showToggle {
            content
                .accessibilityRepresentation {
                    Toggle(isOn: isOn) {
                        Text(item.title)
                        if let subtitle = item.subtitle {
                            Text(subtitle)
                        }
                    }
                }
        } else {
            content
        }
    }
}

#if DEBUG && targetEnvironment(simulator)
/// Isolated UI-test launch surface for the Settings rows: the real
/// `SettingsScreen` with no wallet behind it, so `SettingsRowsUITests` can
/// tap the rows without navigating there first.
@objc(DWSettingsRowsUITestFixture)
final class DWSettingsRowsUITestFixture: NSObject {
    @objc static func makeViewControllerIfRequested() -> UIViewController? {
        guard ProcessInfo.processInfo.environment["SETTINGS_ROWS_UI_TEST"] == "1" else { return nil }
        let navigation = UINavigationController()
        navigation.setNavigationBarHidden(true, animated: false)
        navigation.viewControllers = [UIHostingController(rootView: SettingsScreen(vc: navigation, onDidRescan: {}))]
        return navigation
    }
}
#endif
