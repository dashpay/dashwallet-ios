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

import DashUIKit
import SwiftUI

/// SCR-02 Address. Draws the ViewModel's state; the scan button and the next step are the flow's callbacks.
struct AddressScreen: View {
    @ObservedObject var viewModel: AddressViewModel

    var onBack: (() -> Void)?
    var onScan: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            DashUIKit.NavigationBar(
                leading: {
                    if let onBack {
                        DashUIKit.NavigationBarElement.back.button(action: onBack)
                    }
                },
                central: {
                    Text(String(localized: "Address", comment: "Send › Address step: screen title, a noun: the address the user pays to."))
                        .dashFont(.headline)
                        .foregroundStyle(Color.dash.primaryText)
                })

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    addressCard

                    if let retryMessage {
                        DashUIKit.SystemMessageView(
                            title: retryMessage,
                            backgroundColor: Color.dash.redAlpha5,
                            buttonName: String(localized: "Try again", comment: "Send › Address step: button, a verb: repeat the check of the entered address or Identity ID that failed."),
                            onAction: { Task { await viewModel.retry() } })
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
            }
            // Return in the field ends editing; a drag on the content is the other way to close the keyboard.
            .scrollDismissesKeyboard(.interactively)

            DashUIKit.DashButton(
                text: viewModel.isFieldReadOnly
                    ? String(localized: "Checking…", comment: "Send › Address step: label of the Continue button while the entered address is being checked. Present participle.")
                    : String(localized: "Continue", comment: "Send › Address step: button, a verb: go on to the amount step with the entered address."),
                isEnabled: viewModel.canContinue,
                isLoading: viewModel.isFieldReadOnly,
                fillsWidth: true,
                size: .large,
                style: .filledBlue,
                action: { Task { await viewModel.continueTapped() } })
                // While checking, the button draws a spinner instead of its text; VoiceOver still says what it does.
                .accessibilityLabel(viewModel.isFieldReadOnly
                    ? String(localized: "Checking…", comment: "Send › Address step: label of the Continue button while the entered address is being checked. Present participle.")
                    : String(localized: "Continue", comment: "Send › Address step: button, a verb: go on to the amount step with the entered address."))
                .accessibilityIdentifier("send_address_continue")
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
        }
        .background(Color.dash.primaryBackground)
    }

    /// The field and the clipboard area in one white card (Figma `7057:48069`).
    private var addressCard: some View {
        VStack(alignment: .leading, spacing: 20) {
            DashUIKit.AddressFieldView(
                text: Binding(get: { viewModel.text }, set: { viewModel.setText($0) }),
                label: String(localized: "DASH address", comment: "Send › Address step: label above the address field, a Dash address. DASH is the currency code, keep it."),
                placeholder: String(localized: "Enter address", comment: "Send › Address step: placeholder of the address field, a verb: type or paste an address."),
                hasError: fieldError != nil,
                errorText: fieldError,
                isDisabled: viewModel.isFieldReadOnly,
                onScanQR: onScan,
                isFocused: $viewModel.isFieldFocused)
                .fieldIdentifier("send_address_field")

            clipboardArea
        }
        .padding(20) // 6 outer + 14 inner, as in the frame
        // `MenuViewModifier`'s tokens, but with the shadow on the card's shape only: on the whole
        // view it is cast by the label, field and button too and draws halos inside the card.
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.dash.secondaryBackground)
                .shadow(color: Color.dash.shadow, radius: 10, x: 0, y: 5))
    }

    private var fieldError: String? {
        switch viewModel.state {
        case .invalid:
            return String(localized: "Not a valid address for this network", comment: "Send › Address step: error under the address field: the text is not an address of the current network.")
        case .notFound:
            return String(localized: "Identity not found", comment: "Send › Address step: error under the address field: no Dash Platform identity exists for the entered Identity ID.")
        case .refused(let refusal) where !viewModel.canRetry:
            return refusal.localizedDescription
        case .initial, .entered, .checking, .checkFailed, .refused:
            return nil
        }
    }

    /// The message beside Try again: the check gave no answer about these contents (`AddressViewModel.canRetry`).
    private var retryMessage: String? {
        guard viewModel.canRetry else { return nil }
        if case .refused(let refusal) = viewModel.state { return refusal.localizedDescription }
        return String(
            localized: "Couldn't check the identity. Check your connection and try again.",
            comment: "Send › Address step: error message when an Identity ID could not be looked up because of the connection.")
    }

    /// The Show clipboard button, or what the tap found, in the same place.
    @ViewBuilder private var clipboardArea: some View {
        switch viewModel.clipboard {
        case .found(_, let shown):
            // Figma `7062:48931`: caption-1 caption, then the whole destination highlighted line by line.
            VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Tap the address from the clipboard to paste it", comment: "Send › Address step: hint above the clipboard row: tap the address found on the clipboard to paste it."))
                    .dashFont(.caption1)
                    .foregroundStyle(Color.dash.primaryText)
                Button(action: viewModel.fillFromClipboard) {
                    Text(highlighted(shown))
                        .dashFont(.subhead)
                        // A plain button with its own colour does not dim when disabled: read-only while checking.
                        .foregroundStyle(viewModel.isFieldReadOnly ? Color.dash.secondaryText : Color.dash.blueText)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isFieldReadOnly)
                .accessibilityLabel(String(localized: "Paste \(shown)", comment: "Send › Address step: VoiceOver label of the clipboard row. %@ = the address found on the clipboard."))
                .accessibilityIdentifier("send_address_clipboard_value")
            }
        case .nothing:
            VStack(spacing: 12) {
                Text(String(localized: "No address, Identity ID or dash: link on the clipboard",
                            comment: "Send › Address step: clipboard row text when the clipboard holds no usable address, Identity ID or link. 'dash:' is a link prefix, keep it."))
                    .dashFont(.footnote)
                    .foregroundStyle(Color.dash.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                showClipboardButton
            }
        case .button:
            showClipboardButton
        }
    }

    private var showClipboardButton: some View {
        DashUIKit.DashButton(
            text: String(localized: "Show clipboard", comment: "Send › Address step: button, a verb: reveal the address found on the clipboard."),
            isEnabled: !viewModel.isFieldReadOnly,
            size: .medium,
            style: .tintedBlue,
            action: viewModel.showClipboard)
            .accessibilityIdentifier("send_address_show_clipboard")
            .frame(maxWidth: .infinity)
    }

    /// The `blue alpha-5` highlight sits behind each wrapped line, as in the frame, not behind one box.
    private func highlighted(_ text: String) -> AttributedString {
        var string = AttributedString(text)
        string.backgroundColor = Color.dash.blueAlpha5
        return string
    }
}

#if DEBUG

private let previewAddress = "XyZ8kFqW3nR5tHmB2vJcL7pQaS4dEuG9wN"
private let previewIdentityID = "4EfA9Jrvv7vTuTWfQsoCgQ9nQJi1JkZDzrmAu5AY4DpZ"
private let previewLongAddress = "dash1kxqyzzjn8cl0sgr5vmw4pe3tq7h2fuaxd9yc6gs0lnrzv5w8j4ek3m2pt7qhxy9"

/// A clipboard row showing `shown`, which fills the field with `destination`.
private func previewFound(_ destination: Destination, shown: String? = nil) -> AddressViewModel.Clipboard {
    .found(destination, text: shown ?? destination.text)
}

private struct PreviewClipboard: ClipboardReading {
    var content: String?

    func readString() -> String? { content }
    var hasContent: Bool { content != nil }
}

private struct PreviewLookup: IdentityLooking {
    var result: IdentityLookupResult

    func lookup(id: String, network: WalletEnvironment.NetworkKind) async -> IdentityLookupResult { result }
}

@MainActor
private func previewScreen(_ state: AddressViewModel.State = .initial, text: String = "",
                           focused: Bool = false,
                           clipboard: AddressViewModel.Clipboard = .button) -> some View {
    let viewModel = AddressViewModel.preview(state, text: text, clipboard: clipboard)
    viewModel.isFieldFocused = focused
    return AddressScreen(viewModel: viewModel, onBack: {}, onScan: {})
}

@MainActor
private extension AddressViewModel {
    static func preview(_ state: State, text: String, clipboard: Clipboard) -> AddressViewModel {
        let vm = AddressViewModel(network: .mainnet, identityLookup: PreviewLookup(result: .couldNotCheck),
                                  pasteboard: PreviewClipboard(content: nil))
        vm.setText(text)
        vm.setPreviewState(state)
        vm.setPreviewClipboard(clipboard)
        return vm
    }
}

#Preview("Default") { previewScreen() }

#Preview("Clipboard") {
    previewScreen(clipboard: previewFound(Destination(type: .platformAddress, text: previewLongAddress)))
}

#Preview("Clipboard link") {
    previewScreen(clipboard: previewFound(
        Destination(type: .coreAddress, text: previewAddress, amountDuffs: 150_000_000, label: "Coffee Shop"),
        shown: "dash:\(previewAddress)?amount=1.5&label=Coffee%20Shop"))
}

#Preview("Clipboard none") { previewScreen(clipboard: .nothing) }

#Preview("Clipboard over an error") {
    previewScreen(.checkFailed, text: previewIdentityID,
                  clipboard: previewFound(Destination(type: .coreAddress, text: previewAddress)))
}

#Preview("Entered") { previewScreen(.entered, text: previewAddress) }

#Preview("Entered, editing") { previewScreen(.entered, text: previewAddress, focused: true) }

#Preview("Invalid") { previewScreen(.invalid(.invalid), text: "not-an-address") }

#Preview("Wrong network") { previewScreen(.invalid(.wrongNetwork), text: previewAddress) }

#Preview("Checking") { previewScreen(.checking, text: previewIdentityID) }

#Preview("Checking, clipboard shown") {
    previewScreen(.checking, text: previewIdentityID,
                  clipboard: previewFound(Destination(type: .coreAddress, text: previewAddress)))
}

#Preview("Not found") { previewScreen(.notFound, text: previewIdentityID) }

#Preview("Could not check") { previewScreen(.checkFailed, text: previewIdentityID) }

#Preview("Platform address retired") { previewScreen(.refused(.retired), text: previewLongAddress) }

#Preview("Platform address, version unknown") { previewScreen(.refused(.versionUnknown), text: previewLongAddress) }

#Preview("Long text, large Dynamic Type") {
    previewScreen(clipboard: previewFound(Destination(type: .platformAddress, text: previewLongAddress)))
        .dynamicTypeSize(.accessibility3)
}

#endif
