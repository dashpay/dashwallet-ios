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
    @StateObject private var viewModel: KeysOverviewViewModel
    let onBack: () -> Void
    let onOpenKey: (MNKey) -> Void

    @MainActor
    init(viewModel: @escaping @MainActor () -> KeysOverviewViewModel = { KeysOverviewViewModel() },
         onBack: @escaping () -> Void,
         onOpenKey: @escaping (MNKey) -> Void) {
        _viewModel = StateObject(wrappedValue: viewModel())
        self.onBack = onBack
        self.onOpenKey = onOpenKey
    }

    var body: some View {
        VStack(spacing: 0) {
            DashUIKit.NavigationBar(leading: {
                DashUIKit.NavigationBarElement.back.button(action: onBack)
                    .accessibilityLabel(Text(DashUIKit.NavigationBarElement.back.localizedAccessibilityLabel ?? ""))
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

    private let authenticate: @MainActor () async -> AuthenticationGate.Outcome
    private let isAppActive: @MainActor () -> Bool
    private var isAuthorizing = false

    /// The keys are private material, so a key list opens only after the PIN,
    /// and only while the app is active: a list pushed later would miss the
    /// resign-active notification that closes it.
    ///
    /// A tap is refused while the previous request is unresolved, so prompts
    /// never stack. A prompt dismissed from outside leaves its request
    /// unresolved until the shared gate's timeout.
    func authorizeKeyAccess() async -> Bool {
        guard !isAuthorizing else {
            DWLogger.log("Masternode keys: tap refused, a PIN request is pending")
            return false
        }
        isAuthorizing = true
        defer { isAuthorizing = false }

        let outcome = await authenticate()
        DWLogger.log("Masternode keys: PIN request ended \(outcome)")
        switch outcome {
        case .ok:
            guard isAppActive() else {
                DWLogger.log("Masternode keys: list not opened, the app is not active")
                return false
            }
            return true
        case .cancelled, .failed, .timedOut:
            return false
        }
    }

    convenience init() {
        let usage = MasternodeKeyUsage.resolve()
        self.init(items: MNKey.allCases.map { key in
            Item(key: key,
                 keyCount: max(usage.firstUnusedIndex(for: key), 1),
                 usedCount: usage.usedCount(for: key))
        })
    }

    init(items: [Item],
         authenticate: @escaping @MainActor () async -> AuthenticationGate.Outcome = {
             await AuthenticationGate.authenticate(biometric: false)
         },
         isAppActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active }) {
        self.items = items
        self.authenticate = authenticate
        self.isAppActive = isAppActive
    }
}

// MARK: - Preview

@MainActor
private func previewViewModel(keyCount: Int, usedCount: Int) -> KeysOverviewViewModel {
    KeysOverviewViewModel(items: MNKey.allCases.map {
        KeysOverviewViewModel.Item(key: $0, keyCount: keyCount, usedCount: usedCount)
    }, authenticate: { .cancelled })
}

#Preview("No keys used") {
    KeysOverviewContentView(viewModel: { previewViewModel(keyCount: 1, usedCount: 0) }, onBack: {}, onOpenKey: { _ in })
}

#Preview("Keys in use") {
    KeysOverviewContentView(viewModel: { previewViewModel(keyCount: 4, usedCount: 3) }, onBack: {}, onOpenKey: { _ in })
}

#Preview("Large counts") {
    KeysOverviewContentView(viewModel: { previewViewModel(keyCount: 100_000, usedCount: 99_999) }, onBack: {}, onOpenKey: { _ in })
}
