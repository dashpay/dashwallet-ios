//
//  KeysOverviewView.swift
//  DashWallet
//
//  SwiftUI version of the Masternode Keys overview page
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

// MARK: - KeysOverviewContentView

struct KeysOverviewContentView: View {
    @StateObject private var viewModel = KeysOverviewViewModel()
    let onBack: () -> Void
    let onOpenKey: (MNKey) -> Void

    var body: some View {
        VStack(spacing: 0) {
            DashUIKit.NavigationBar(leading: {
                DashUIKit.NavigationBarElement.back.button(action: onBack)
            })

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Title
                    Text(String(localized: "Masternode keys", comment: "Menu › Tools › Masternode Keychain: screen title; the screen lists the wallet's masternode key types."))
                        .font(.system(size: 28, weight: .bold))
                        .foregroundColor(Color(uiColor: .dw_label()))
                        .padding(.horizontal, 20)

                    // Keys list container
                    VStack(spacing: kMenuVGap) {
                        ForEach(viewModel.items) { item in
                            KeyItemButton(item: item) {
                                Task {
                                    if await viewModel.authorizeKeyAccess() {
                                        onOpenKey(item.key)
                                    }
                                }
                            }
                        }
                    }
                    .padding(kMenuPadding)
                    .background(Color(uiColor: .dw_background()))
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .padding(.horizontal, 20)
                }
                .padding(.top, 10)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .background(Color(uiColor: .dw_secondaryBackground()).ignoresSafeArea())
    }
}

// MARK: - KeyItemButton

struct KeyItemButton: View {
    let item: KeysOverviewViewModel.Item
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.key.title)
                        .font(.subheadline)
                        .foregroundColor(Color(uiColor: .dw_label()))

                    Text(String(localized: "\(item.keyCount) key(s)",
                        comment: "Menu › Tools › Masternode Keychain: line under a key type. %lld = how many keys of this type the wallet has."))
                        .font(.caption)
                        .foregroundColor(Color(uiColor: .dw_secondaryText()))
                }

                Spacer()

                Text(String.localizedStringWithFormat(String(localized: "%ld used",
                    comment: "Menu › Tools › Masternode Keychain: count at the end of a key type's row. %ld = how many keys of this type masternodes use."), item.usedCount))
                    .font(.footnote)
                    .foregroundColor(Color(uiColor: .dw_secondaryText()))
                    .padding(.trailing, 8)

                Image("list-chevron-right")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(height: 11)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(height: 62)
            .background(Color(uiColor: .dw_background()))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }
}

// MARK: - KeysOverviewViewModel

@MainActor
class KeysOverviewViewModel: ObservableObject {
    struct Item: Identifiable {
        let key: MNKey
        /// Keys to show: everything up to the first unused index, minimum 1
        /// (DashSync's `max(firstUnusedIndex, 1)` semantics).
        let keyCount: Int
        let usedCount: Int

        var id: MNKey { key }
    }

    @Published var items: [Item] = []

    /// The keys are private material, so a key list opens only after the PIN.
    /// The shared gate dismisses an unanswered prompt after its timeout.
    @MainActor
    func authorizeKeyAccess() async -> Bool {
        await AuthenticationGate.authenticate(biometric: false) == .ok
    }

    init() {
        let usage = MasternodeKeyUsage.resolve()
        items = MNKey.allCases.map { key in
            Item(key: key,
                 keyCount: max(usage.firstUnusedIndex(for: key), 1),
                 usedCount: usage.usedCount(for: key))
        }
    }
}

// MARK: - Preview

#Preview {
    KeysOverviewContentView(onBack: {}, onOpenKey: { _ in })
}
