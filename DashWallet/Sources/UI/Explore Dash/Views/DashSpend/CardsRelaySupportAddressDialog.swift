//
//  Created by Andrei Ashikhmin
//  Copyright © 2025 Dash Core Group. All rights reserved.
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

/// SCR-10: the support address, for a device that cannot open an email draft.
struct CardsRelaySupportAddressDialog: View {
    let onCopy: () -> Void
    let onClose: () -> Void

    var body: some View {
        LegacyModalDialog(
            style: .warning,
            icon: .system("exclamationmark.triangle.fill"),
            heading: String(localized: "Contact Support", comment: "Wallet preparation support"),
            textBlock1: String(
                localized: "Your device can't open an email draft. Write to \(CardsRelaySupportDraft.supportEmail).",
                comment: "DashSpend: the argument is an email address"),
            positiveButtonText: String(localized: "Copy address", comment: "DashSpend: copies the support email"),
            positiveButtonAction: onCopy,
            negativeButtonText: String(localized: "Close", comment: ""),
            negativeButtonAction: onClose
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.dash.backgroundOverlay)
        .edgesIgnoringSafeArea(.all)
    }
}

extension CardsRelaySupportAddressDialog {
    /// Puts the support address on the pasteboard and says so.
    static func copyAddress() {
        UIPasteboard.general.string = CardsRelaySupportDraft.supportEmail
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?
            .rootViewController?.topController().view
            .dw_showInfoHUD(withText: String(localized: "Copied", comment: ""))
    }
}

#Preview {
    CardsRelaySupportAddressDialog(onCopy: {}, onClose: {})
}
