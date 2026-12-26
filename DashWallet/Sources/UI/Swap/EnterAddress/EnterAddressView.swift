//
//  EnterAddressView.swift
//  DashWallet
//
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

import DashUIKit
import SwiftUI
import UIKit

// MARK: - EnterAddressView

struct EnterAddressView: View {
    @ObservedObject var viewModel: EnterAddressViewModel
    var onBack: (() -> Void)?
    var onScanQR: (() -> Void)?
    var onContinue: ((String) -> Void)?
    var onLoginUphold: (() -> Void)?
    var onLoginCoinbase: (() -> Void)?

    var body: some View {
        ZStack {
            Color.dash.primaryBackground
                .ignoresSafeArea()

            VStack(spacing: 0) {
                DashUIKit.NavigationBar(
                    leading: { DashUIKit.NavigationBarElement.back.button { onBack?() } },
                    central: {
                        Text(String(localized: "Enter address", comment: "Dash DEX › Enter address: screen title; the user enters the address that receives the swapped coins."))
                            .dashFont(.subheadMedium)
                            .foregroundColor(Color.dash.primaryText)
                    }
                )

                addressContent

                continueButton
                    .padding(.horizontal, 60)
                    .padding(.bottom, 16)
            }
        }
        .dexOfflineToast(isOnline: viewModel.isOnline)
        .onChange(of: viewModel.addressText) { _ in
            viewModel.onAddressChanged()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            // UIKit app lifecycle: scenePhase isn't driven here, so refresh on the foreground
            // notification — the only moment iOS exposes another app's freshly-copied clipboard.
            viewModel.refreshClipboardAddress()
        }
        .onAppear {
            viewModel.loadAddressSources()
            // Refresh whenever the screen (re)appears so the clipboard card is never stale.
            viewModel.refreshClipboardAddress()
        }
    }

    // MARK: - Content

    /// The online address-entry content: address field + sources menu + clipboard rows.
    private var addressContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                addressField
                addressSourcesMenu

                if viewModel.addressText.isEmpty {
                    if let clipboardContent = viewModel.clipboardContent {
                        clipboardContentRow(clipboardContent)
                    } else if viewModel.hasClipboardCandidate {
                        clipboardPermissionRow
                    }
                }
            }
            .modifier(MenuViewModifier())
            .padding(.horizontal, 20)
            .padding(.top, 10)
        }
    }

    // MARK: - Address Field

    private var addressField: some View {
        AddressFieldView(
            text: $viewModel.addressText,
            label: viewModel.addressLabel,
            placeholder: viewModel.placeholderText,
            hasError: viewModel.showAddressError,
            errorText: viewModel.addressValidationErrorMessage ?? viewModel.errorMessage,
            onScanQR: onScanQR,
            onPaste: { viewModel.pasteFromClipboard() }
        )
        .padding(14)
    }

    // MARK: - Address Sources Menu

    private var addressSourcesMenu: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(String(localized: "Paste address from", comment: "Dash DEX › Enter address: heading above the sources (Coinbase, Uphold, Clipboard) to paste an address from."))
                .dashFont(.footnote)
                .foregroundColor(Color.dash.tertiaryText)
                .padding(.vertical, 10)
                .padding(.horizontal, 14)

            addressSourceRow(type: .uphold, state: viewModel.upholdState) {
                if case .loggedOut = viewModel.upholdState { onLoginUphold?() }
                else { viewModel.selectUpholdAddress() }
            }

            addressSourceRow(type: .coinbase, state: viewModel.coinbaseState) {
                if case .loggedOut = viewModel.coinbaseState { onLoginCoinbase?() }
                else { viewModel.selectCoinbaseAddress() }
            }
        }
    }

    // MARK: - Clipboard

    private var clipboardPermissionRow: some View {
        Button(action: { viewModel.pasteFromClipboard() }) {
            DashUIKit.MenuItem(
                leadingIcon: .custom("masternode-keys"),
                title: String(localized: "Clipboard", comment: "Dash DEX › Enter address › Paste address from: menu item, a noun: paste the address copied to the clipboard."),
                helpText: String(localized: "Show content in the clipboard", comment: "Dash DEX › Enter address › Paste address from: help text under the Clipboard item."),
                accessory: .none
            )
        }
        .buttonStyle(.plain)
    }

    private func clipboardContentRow(_ content: String) -> some View {
        addressSourceRow(type: .clipboard, state: .available(content)) {
            viewModel.pasteFromClipboard()
        }
    }

    // MARK: - Address Source Row (DashUIKit.MenuItem)

    @ViewBuilder
    private func addressSourceRow(
        type: AddressSourceType,
        state: AddressSourceState,
        onTap: @escaping () -> Void
    ) -> some View {
        let isDisabled: Bool = {
            switch state { case .loading, .notAvailable: return true; default: return false }
        }()

        Button(action: onTap) {
            DashUIKit.MenuItem(
                leadingIcon: leadingIcon(for: type),
                title: type.title,
                helpText: helpText(for: state),
                accessory: accessory(for: state, onTap: onTap)
            )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }

    private func leadingIcon(for type: AddressSourceType) -> DashIconSource {
        switch type {
        case .uphold:    return .custom("menu-uphold")
        case .coinbase:  return .custom("menu-coinbase")
        case .clipboard: return .custom("masternode-keys")
        }
    }

    private func helpText(for state: AddressSourceState) -> String? {
        switch state {
        case .available(let address):
            guard address.count > 20 else { return address }
            return "\(address.prefix(10))…\(address.suffix(8))"
        case .notAvailable: return String(localized: "Not available",
            comment: "Dash DEX › Enter address › Paste address from: shown instead of the address when this source has none. Adjective phrase.")
        case .loading:      return String(localized: "Loading...",
            comment: "Dash DEX › Enter address › Paste address from: shown in place of the address of a linked Coinbase or Uphold account while it loads.")
        case .loggedOut:    return nil
        }
    }

    private func accessory(
        for state: AddressSourceState,
        onTap: @escaping () -> Void
    ) -> MenuItemAccessory {
        switch state {
        case .loggedOut:
            return .button(DashUIKit.DashButton(
                text: String(localized: "Log In",
                    comment: "Dash DEX › Enter address › Paste address from: small button, a verb: sign in to Coinbase or Uphold to paste its address. Keep it short."),
                size: .small,
                style: .plainBlue,
                action: onTap
            ))
        case .loading, .available, .notAvailable:
            return .none
        }
    }

    // MARK: - Continue Button

    private var continueButton: some View {
        DashUIKit.DashButton(
            text: String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
            isEnabled: viewModel.isContinueEnabled && viewModel.isOnline,
            fillsWidth: true,
            size: .large,
            style: .filledBlue,
            action: {
                guard let address = viewModel.attemptContinue() else { return }
                onContinue?(address)
            }
        )
    }
}

#Preview("Default") {
    EnterAddressView(viewModel: EnterAddressViewModel(coin: SwapCryptoCurrency.supportedCoins[0]), onBack: {})
}

#Preview("Clipboard Revealed") {
    EnterAddressView(
        viewModel: {
            let viewModel = EnterAddressViewModel(coin: SwapCryptoCurrency.supportedCoins[0])
            viewModel.clipboardContent = "dash:Xq9M8LkYh6sQa7u7pVv3mY8i7fQ5j8m4Kc?amount=0.1"
            return viewModel
        }(),
        onBack: {}
    )
}
