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
import SwiftDashSDK
import SwiftUI

/// SCR-02 Pay choice: Core always, Shielded once the contact can be paid privately, with the reason while it
/// cannot. Draws `ContactPayChoiceViewModel`; the host closes it and opens the next step.
struct ContactPayChoiceSheet: View {
    @ObservedObject var viewModel: ContactPayChoiceViewModel
    let onClose: () -> Void
    /// The sheet as its host measures it before presenting: the body at its own height, not inside the scroll cap,
    /// whose height is read only after a render. So the first detent already holds the body, and no overflow is read
    /// while the sheet is shorter than its content.
    var measuresNaturalHeight = false

    var body: some View {
        DashUIKit.BottomSheet.selfSizing(
            title: viewModel.title,
            showBackButton: .constant(false),
            isDismissalEnabled: .constant(true),
            onClose: onClose,
            content: {
                if measuresNaturalHeight {
                    sheetBody
                } else {
                    CappedSheetBody { sheetBody }
                }
            })
            .task { await viewModel.open() }
    }

    private var sheetBody: some View {
        VStack(spacing: 0) {
            DashUIKit.MenuItem(
                leadingIcon: DashIcon.Menu.dashLogoSquare.source,
                title: String(localized: "Core", comment: "Pay contact"),
                helpText: String(localized: "Regular payment to this contact", comment: "Pay contact"),
                action: viewModel.chooseCore)
                .accessibilityIdentifier("pay_choice_core")
            DashUIKit.MenuItem(
                leadingIcon: DashIcon.Features.shield.source,
                isEnabled: viewModel.shielded.isSelectable,
                title: String(localized: "Shielded", comment: "Pay contact"),
                helpText: viewModel.shielded.reason,
                accessory: checkAgain,
                action: viewModel.chooseShielded)
                .accessibilityIdentifier("pay_choice_shielded")
        }
        .modifier(MenuViewModifier())
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }

    private var checkAgain: MenuItemAccessory {
        guard viewModel.shielded.offersCheckAgain else { return .none }
        return .button(DashUIKit.DashButton(
            text: String(localized: "Check again", comment: "Pay contact"),
            size: .small,
            style: .tintedBlue,
            action: { Task { await viewModel.checkAgain() } }))
    }
}

#if DEBUG

/// A fixed read: no wallet, no SDK.
@MainActor
private final class PreviewReader: ContactRecipientReading {
    let answer: ContactRecipientAnswer?

    init(_ answer: ContactRecipientAnswer?) {
        self.answer = answer
    }

    func read(username: String, contactIdentityId: Data) async -> ContactRecipientAnswer {
        guard let answer else {
            // Stays «Checking…».
            try? await Task.sleep(for: .seconds(3600))
            return .couldNotBeChecked
        }
        return answer
    }
}

@MainActor
private func previewSheet(
    _ answer: ContactRecipientAnswer?, name: String = "Alice", username: String? = "alice"
) -> some View {
    let contact = ContactItem(
        contactIdentityId: Data(repeating: 0xC1, count: 32), relationship: .established, username: username,
        profileDisplayName: name, alias: nil, note: nil, isHidden: false, paymentChannelBroken: false,
        avatarURL: nil, publicMessage: nil, createdAt: Date(timeIntervalSince1970: 1_780_000_000),
        incomingCreatedAt: nil, outgoingCreatedAt: nil)
    let viewModel = ContactPayChoiceViewModel(contact: contact, reader: PreviewReader(answer))
    return Color.dash.primaryBackground.ignoresSafeArea()
        .sheet(isPresented: .constant(true)) { ContactPayChoiceSheet(viewModel: viewModel, onClose: {}) }
}

private let previewReview = ShieldedTipReview(
    recipient: ShieldedTipRecipient(identityId: Data(repeating: 0xC1, count: 32),
                                    address: Data(repeating: 0xD4, count: 43)),
    change: .new, unresolved: false)

#Preview("Payable") { previewSheet(.payable(previewReview)) }
#Preview("Checking") { previewSheet(nil) }
#Preview("Username not known") { previewSheet(nil, username: nil) }
#Preview("Username moved") { previewSheet(.usernameMoved) }
#Preview("Not published") { previewSheet(.notPublished) }
#Preview("Could not be checked") { previewSheet(.couldNotBeChecked) }
#Preview("Long name") {
    previewSheet(.payable(previewReview), name: "Alexandria Montgomery-Wellington of the Northern Shores")
}
#Preview("Largest text size") {
    previewSheet(.couldNotBeChecked).environment(\.dynamicTypeSize, .accessibility5)
}

#endif
