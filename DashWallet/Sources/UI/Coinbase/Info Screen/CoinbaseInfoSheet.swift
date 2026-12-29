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

// MARK: - CoinbaseInfoSheet

/// Explains the Coinbase authorization limit; shown when an amount is over it.
/// Static content, so it has no view model.
struct CoinbaseInfoSheet: View {
    var onDismiss: () -> Void

    var body: some View {
        DashUIKit.BottomSheet(
            showBackButton: .constant(false),
            fillsHeight: false
        ) {
            VStack(spacing: 0) {
                VStack(spacing: 16) {
                    Image("coinbase.info")
                        .accessibilityHidden(true)

                    VStack(spacing: 6) {
                        Text(String(localized: "Make sure you set up the right authorization limit on Coinbase",
                                    comment: "Coinbase authorization limit info screen"))
                            .dashFont(.title3)
                            .foregroundStyle(Color.dash.primaryText)
                            .accessibilityAddTraits(.isHeader)

                        Text(String(localized: "You can change it anytime by logging out of your Coinbase account in Dash Wallet and logging back in.",
                                    comment: "Coinbase authorization limit info screen"))
                            .dashFont(.subhead)
                            .foregroundStyle(Color.dash.secondaryText)
                    }
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 40)
                .padding(.top, 20)
                .padding(.bottom, 12)

                DashUIKit.DashButton(
                    text: String(localized: "I got it", comment: "Coinbase › authorization limit info screen: button that closes the screen, meaning I understand."),
                    fillsWidth: true,
                    size: .large,
                    style: .filledBlue,
                    action: onDismiss
                )
                .padding(.horizontal, 60)
                .padding(.vertical, 20)
            }
        }
    }
}

// MARK: - Presentation

extension UIViewController {
    /// Presents `CoinbaseInfoSheet` as a sheet sized to its content.
    func presentCoinbaseInfoSheet() {
        let host = UIHostingController(rootView: CoinbaseInfoSheet(onDismiss: { [weak self] in
            // Dismissing from the presenter closes the sheet it presented.
            self?.dismiss(animated: true)
        }))
        host.modalPresentationStyle = .pageSheet
        host.view.backgroundColor = UIColor(Color.dash.primaryBackground)

        if let sheet = host.sheetPresentationController {
            // `BottomSheet` draws its own grabber.
            sheet.prefersGrabberVisible = false
            if #unavailable(iOS 26.0) {
                sheet.preferredCornerRadius = 24
            }
            // `.presentationDetents` doesn't bridge to a presented hosting
            // controller, so measure the content and give it a matching detent.
            if #available(iOS 16.0, *) {
                let width = view.bounds.width
                let bottomInset = view.window?.safeAreaInsets.bottom ?? 0
                let contentHeight = host
                    .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
                    .height
                sheet.detents = [.custom { context in
                    min(contentHeight + bottomInset, context.maximumDetentValue)
                }]
            } else {
                sheet.detents = [.medium()]
            }
        }
        present(host, animated: true)
    }
}

#if DEBUG
@available(iOS 17, *)
#Preview("Sheet") {
    Color.dash.primaryBackground
        .ignoresSafeArea()
        .sheet(isPresented: .constant(true)) {
            CoinbaseInfoSheet(onDismiss: {})
        }
}

@available(iOS 17, *)
#Preview("Large type") {
    CoinbaseInfoSheet(onDismiss: {})
        .environment(\.dynamicTypeSize, .accessibility1)
}
#endif
