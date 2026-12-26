//
//  ShieldedSubmittedUnconfirmedView.swift
//  DashWallet
//

import SwiftUI
import DashUIKit

/// sync.
struct ShieldedSubmittedUnconfirmedView: View {
    var title = String(localized: "Submitted — confirming",
        comment: "Shielded transfer result screen: title when the transfer was submitted but is not confirmed yet. Submitted = sent to the network.")
    var message = String(
        localized: "Your transfer may have reached the network, but its result is not confirmed yet. Don't resend it. Wait for the wallet to sync and check its status.",
        comment: "Shielded transfer result screen: message under 'Submitted — confirming'. Resend = send the same transfer again.")
    var onDone: () -> Void
    /// Where this transfer's status can be checked later, when the surface
    /// that started it has a place for that.
    var detail: String? = nil
    /// Continues this same transfer on its recorded asset lock, when the
    /// surface that started it still holds the recipient.
    var onResume: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "paperplane.circle.fill")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 56, height: 56)
                .foregroundColor(.dash.blue)
                .padding(.top, 24)

            Text(title)
                .font(.title3)
                .fontWeight(.semibold)
                .foregroundColor(.dash.primaryText)

            Text(message)
                .font(.callout)
                .foregroundColor(.dash.secondaryText)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 24)

            if let detail {
                Text(detail)
                    .font(.footnote)
                    .foregroundColor(.dash.secondaryText)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 24)
            }

            Spacer(minLength: 12)

            if let onResume {
                ButtonsGroup(
                    orientation: .horizontal,
                    size: .large,
                    positiveButtonText: String(localized: "Resume", comment: "Shielded transfer result screen: button that continues the unfinished transfer. Verb."),
                    positiveButtonAction: onResume,
                    negativeButtonText: String(localized: "Done", comment: "Shielded transfer result screen: button next to Resume that closes the screen. Finished."),
                    negativeButtonAction: onDone)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
            } else {
                DashButton(
                    text: String(localized: "Done", comment: "Shielded transfer result screen: button that closes the screen. Finished."),
                    style: .filled,
                    stretch: true,
                    action: onDone)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
            }
        }
    }
}

#if DEBUG


@available(iOS 17, *)
#Preview("Submitted — confirming") {
    ShieldedSubmittedUnconfirmedView(onDone: {})
        .background(Color.dash.primaryBackground)
}

#endif

