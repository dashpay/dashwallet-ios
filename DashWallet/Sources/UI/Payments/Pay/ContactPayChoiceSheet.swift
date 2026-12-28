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

#if DASHPAY

/// SCR-02 Pay choice: Core always, Shielded once the contact can be paid privately, with the reason while it
/// cannot. Draws `ContactPayChoiceViewModel`; the host closes it and opens the next step.
struct ContactPayChoiceSheet: View {
    @ObservedObject var viewModel: ContactPayChoiceViewModel
    let onClose: () -> Void
    /// Only the rows, as the host measures them before presenting (`naturalHeight(of:width:)`).
    var rowsOnly = false

    var body: some View {
        if rowsOnly {
            sheetBody
        } else {
            // The header (title, Close) stays pinned; only the rows scroll, and only when the sheet cannot show them
            // all. The sheet's height is the header plus the rows at their natural height, which does not depend on
            // the height the sheet offers, so the detent catching up never shrinks it (`ContactPayChoiceSheetHost`).
            DashUIKit.BottomSheet(
                title: viewModel.title,
                showBackButton: .constant(false),
                isDismissalEnabled: .constant(true),
                onClose: onClose,
                fillsHeight: true,
                content: { scrollingRows })
                .task { await viewModel.open() }
        }
    }

    /// The rows in a scroll view that bounces only when they do not fit; they publish the sheet's height.
    private var scrollingRows: some View {
        ScrollView {
            sheetBody.background(GeometryReader { (proxy: GeometryProxy) in
                Color.clear.preference(
                    key: DashUIKit.BottomSheetHeightPreferenceKey.self,
                    value: CappedSheetBody<EmptyView>.headerHeight + proxy.size.height)
            })
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    /// The sheet's natural height at `width`: the header plus the rows.
    static func naturalHeight(of viewModel: ContactPayChoiceViewModel, width: CGFloat) -> CGFloat {
        let rows = UIHostingController(rootView: ContactPayChoiceSheet(viewModel: viewModel, onClose: {}, rowsOnly: true))
            .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        return CappedSheetBody<EmptyView>.headerHeight + rows
    }

    private var sheetBody: some View {
        VStack(spacing: 0) {
            DashUIKit.MenuItem(
                leadingIcon: DashIcon.Menu.dashLogoSquare.source,
                title: String(localized: "Core", comment: "Send to a contact › Pay choice sheet: option title: pay from the balance on the main Dash chain (Dash Core). Keep it short."),
                helpText: String(localized: "Regular payment to this contact", comment: "Send to a contact › Pay choice sheet: text under the Core option: a normal, not private, payment to the contact."),
                action: viewModel.chooseCore)
                .accessibilityIdentifier("pay_choice_core")
            DashUIKit.MenuItem(
                leadingIcon: DashIcon.Features.shield.source,
                isEnabled: viewModel.shielded.isSelectable,
                title: String(localized: "Shielded", comment: "Send to a contact › Pay choice sheet: option title: pay privately from a Shielded balance. Adjective used as a name; keep it short."),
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
            text: String(localized: "Check again", comment: "Send to a contact › Pay choice sheet: button, a verb: read the contact's profile from Dash Platform again."),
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

    func read(username: String, contactIdentityId: Data, source: ShieldedTipSource) async -> ContactRecipientAnswer {
        guard let answer else {
            // Stays «Checking…».
            try? await Task.sleep(for: .seconds(3600))
            return .couldNotBeChecked
        }
        return answer
    }
}

/// The preview reads no profile.
@MainActor
private struct PreviewProfiles: ContactProfileRefreshing {
    func refresh(contactIdentityId: Data) async {}
}

/// The preview lists no contact, so the sheet keeps the one it opened with.
@MainActor
private struct PreviewContacts: EstablishedContactChecking {
    func contact(contactIdentityId: Data) -> ContactItem? { nil }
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
    let viewModel = ContactPayChoiceViewModel(
        contact: contact, reader: PreviewReader(answer), profiles: PreviewProfiles(), contacts: PreviewContacts(),
        notificationCenter: NotificationCenter())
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
#endif
