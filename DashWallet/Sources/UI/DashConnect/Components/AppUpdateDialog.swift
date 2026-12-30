//
//  AppUpdateDialog.swift
//  DashWallet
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

/// Tells the user that a link needs a newer version of the app, and offers the
/// App Store.
///
/// It has the measures of DashUIKit's `ModalDialog`, which cannot draw it: that
/// one has no information tile and no filled button, and puts the main action
/// last.
struct AppUpdateDialog: View {
    let onOpenAppStore: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(spacing: 30) {
            ViewThatFits(in: .vertical) {
                topContent
                ScrollView { topContent }
                    .scrollBounceBehavior(.basedOnSize)
            }
            VStack(spacing: 10) {
                DashUIKit.DashButton(
                    text: String(localized: "Open App Store", comment: "DashConnect: a link needs a newer version of the app"),
                    fillsWidth: true, size: .medium, style: .filledBlue, action: onOpenAppStore)
                DashUIKit.DashButton(
                    text: String(localized: "Not now", comment: ""),
                    fillsWidth: true, size: .medium, style: .tintedGray, action: onDismiss)
            }
        }
        .padding(.top, 30)
        .padding([.horizontal, .bottom], 20)
        .frame(maxWidth: 330)
        .background(Color.dash.secondaryBackground)
        .clipShape(RoundedRectangle(cornerRadius: 34, style: .continuous))
        .padding(20)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, onDismiss)
    }

    private var topContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            Image(systemName: "info")
                .resizable()
                .scaledToFit()
                .fontWeight(.bold)
                .frame(height: 18)
                .foregroundStyle(Color.dash.whiteText)
                .frame(width: 46, height: 46)
                .background(Color.dash.blue)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "Update the app to continue", comment: "DashConnect: a link needs a newer version of the app"))
                    .dashFont(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text(DashConnectMockError.needsNewerWallet.localizedDescription)
                    .dashFont(.subhead)
            }
            .foregroundStyle(Color.dash.primaryText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
    }
}

extension UIViewController {
    @objc(dw_presentAppUpdateDialog)
    func presentAppUpdateDialog() {
        presentAppUpdateDialog(opening: { UIApplication.shared.open($0) })
    }

    /// Shows the dialog over whatever is on screen, once: a second link opened
    /// while it is up leaves it as it is.
    func presentAppUpdateDialog(opening open: @escaping (URL) -> Void) {
        let presenter = topController()
        guard !sequence(first: presenter, next: \.presentingViewController)
            .contains(where: { $0 is UIHostingController<AppUpdateDialog> }) else { return }
        presenter.showModalDialog(dialog: AppUpdateDialog(
            onOpenAppStore: { [weak presenter] in
                presenter?.dismiss(animated: true)
                open(AppStorePage.url)
            },
            onDismiss: { [weak presenter] in presenter?.dismiss(animated: true) }))
    }
}

#if DEBUG

#Preview("Light") {
    ZStack {
        Color.dash.backgroundOverlay.ignoresSafeArea()
        AppUpdateDialog(onOpenAppStore: {}, onDismiss: {})
    }
}

#Preview("Dark") {
    ZStack {
        Color.dash.backgroundOverlay.ignoresSafeArea()
        AppUpdateDialog(onOpenAppStore: {}, onDismiss: {})
    }
    .preferredColorScheme(.dark)
}

#endif
