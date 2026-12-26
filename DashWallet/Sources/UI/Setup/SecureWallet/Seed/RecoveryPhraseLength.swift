//
//  RecoveryPhraseLength.swift
//  DashWallet
//
//  Created by Dash Core Group.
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

// MARK: - RecoveryPhraseLength

/// The BIP39 word counts a user can pick when creating a new wallet.
///
/// SwiftDashSDK's `Mnemonic.generate(wordCount:)` accepts 12/15/18/21/24;
/// the app offers the two lengths people actually ask for. Restoring keeps
/// accepting every BIP39 length regardless of this choice.
enum RecoveryPhraseLength: Int, CaseIterable, Identifiable {
    case twelve = 12
    case twentyFour = 24

    /// What a fresh wallet gets when the user doesn't choose (the historical
    /// app behaviour).
    static let `default`: RecoveryPhraseLength = .twelve

    var id: Int { rawValue }

    /// The value handed to `Mnemonic.generate(wordCount:)`.
    var wordCount: UInt32 { UInt32(rawValue) }

    /// Segment label: "12 words" / "24 words".
    var title: String {
        String(localized: "\(rawValue) words",
            comment: "Recovery phrase length picker: segment label. %lld = the number of words in the recovery phrase (12 or 24). Keep it short.")
    }
}

// MARK: - RecoveryPhraseLengthPicker

/// Segmented 12 / 24-word choice shown before a new recovery phrase is
/// generated. Shared by onboarding (`BackupInfoViewController`, hosted) and
/// the multi-wallet "Create New Wallet" sheet (`WalletsScreen`).
struct RecoveryPhraseLengthPicker: View {
    @Binding var selection: RecoveryPhraseLength

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "Recovery phrase length", comment: "Create wallet › Advanced: title of the picker of the number of words (12 or 24)."))
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.dash.secondaryText)

            Picker(
                String(localized: "Recovery phrase length", comment: "Create wallet › Advanced: title of the picker of the number of words (12 or 24)."),
                selection: $selection
            ) {
                ForEach(RecoveryPhraseLength.allCases) { length in
                    Text(length.title).tag(length)
                }
            }
            .pickerStyle(.segmented)

            Text(String(
                localized: "12 words is the standard. 24 words is longer to write down and restore, but significantly harder for advanced computer systems in the distant future to break.",
                comment: "Create wallet › Recovery phrase length › Advanced: explanation under the 12/24 words picker."))
                .font(.system(size: 12))
                .foregroundColor(.dash.tertiaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - RecoveryPhraseLengthPickerModel

/// State of the onboarding phrase-length picker: the user's selection and
/// whether it is still changeable. Owned by the UIKit host
/// (`BackupInfoViewController`), which reads `selection` when it creates the
/// wallet and sets `isLocked` right after — the wallet's length can't change
/// once it exists, so the picker hides itself.
@MainActor
final class RecoveryPhraseLengthPickerModel: ObservableObject {
    @Published var selection: RecoveryPhraseLength = .default
    @Published var isLocked = false
}

// MARK: - RecoveryPhraseLengthPickerHost

/// UIKit-hostable wrapper around `RecoveryPhraseLengthPicker`, driven by a
/// `RecoveryPhraseLengthPickerModel`. Renders nothing once locked.
///
/// Onboarding keeps the length choice out of new users' way: all that shows
/// by default is a small "Advanced" disclosure; tapping it reveals the
/// 12/24-word picker. Collapsing again doesn't reset the selection.
struct RecoveryPhraseLengthPickerHost: View {
    @ObservedObject var model: RecoveryPhraseLengthPickerModel
    @State private var showsAdvanced = false

    var body: some View {
        if !model.isLocked {
            VStack(alignment: .leading, spacing: 10) {
                Button(action: {
                    withAnimation(.easeInOut(duration: 0.2)) { showsAdvanced.toggle() }
                }) {
                    HStack(spacing: 5) {
                        Text(String(localized: "Advanced",
                            comment: "Create wallet › Recovery phrase length: button that shows the advanced options (the 12/24 words picker). Adjective used as a noun."))
                            .font(.system(size: 14, weight: .semibold))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .rotationEffect(.degrees(showsAdvanced ? 180 : 0))
                    }
                    .foregroundColor(.dash.blue)
                }

                if showsAdvanced {
                    RecoveryPhraseLengthPicker(selection: $model.selection)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
