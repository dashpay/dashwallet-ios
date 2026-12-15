//
//  SendingView.swift
//  DashWallet
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//

import SwiftUI
import UIKit

/// What covers the app while a send waits for the network: a spinner over the message. It holds
/// no state: it is shown for the whole wait and removed with its window when the outcome comes.
struct SendingView: View {
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            SwiftUI.ProgressView()
                .controlSize(.large)
            Text(message)
                .font(.body)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: 280)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Builds the hosting controller the "Sending" window shows (`DWAppRootViewController`).
@objc(DWSendingViewFactory)
final class SendingViewFactory: NSObject {
    @objc static func makeController(message: String) -> UIViewController {
        let controller = UIHostingController(rootView: SendingView(message: message))
        controller.view.backgroundColor = .clear
        return controller
    }
}

#Preview("Sending") {
    SendingView(message: "Sending")
}

#Preview("Sending, dark") {
    SendingView(message: "Sending")
        .preferredColorScheme(.dark)
}

#Preview("Long translation") {
    SendingView(message: "Відправлення платежу, зачекайте, будь ласка, поки мережа його прийме")
}
