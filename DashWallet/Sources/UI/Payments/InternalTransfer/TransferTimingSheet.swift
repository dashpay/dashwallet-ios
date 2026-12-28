//
//  TransferTimingSheet.swift
//  DashWallet
//

import SwiftUI
import DashUIKit

/// Why a shielded transfer is instant one way and slow the other, shown once
/// before the first internal transfer.
///
/// `fillsHeight: false` rather than `BottomSheet.selfSizing`: the host presents
/// this from UIKit, and SwiftUI's `.presentationDetents` does not bridge to a
/// `UIHostingController` shown with `present()`. `PaymentsLandingHostingController`
/// measures the content and sets a matching UIKit detent instead.
struct TransferTimingSheet: View {
    var onConfirm: () -> Void

    var body: some View {
        DashUIKit.BottomSheet(
            showBackButton: .constant(false),
            fillsHeight: false
        ) {
            VStack(alignment: .leading, spacing: 0) {

                VStack(alignment: .leading, spacing: 20) {
                    Text(String(localized: "Transfers take different times",
                        comment: "Payments › Internal transfer › Transfer times sheet: title. Explains how long moves between balances take."))
                        .dashFont(.title1)
                        .foregroundStyle(Color.dash.primaryText)

                    VStack(alignment: .leading, spacing: 16) {
                        SheetFeature(
                            title: String(localized: "From Dash Wallet to Shielded balance",
                                comment: "Internal transfer › Transfer times sheet: first item title. Dash Wallet = the main balance; Shielded balance = the private one."),
                            description: String(localized: "The transfer is instant",
                                comment: "Payments › Internal transfer › Transfer times sheet: description under 'From Dash Wallet to Shielded balance'."),
                            icon: DashIcon.Features.instant.source,
                            iconColor: .dash.yellow
                        )

                        SheetFeature(
                            title: String(localized: "From Shielded balance to Dash Wallet",
                                comment: "Internal transfer › Transfer times sheet: second item title. Shielded balance = the private one; Dash Wallet = the main balance."),
                            description: String(localized: "The transfer could take up to 10 minutes",
                                comment: "Payments › Internal transfer › Transfer times sheet: description under 'From Shielded balance to Dash Wallet'."),
                            icon: DashIcon.Features.timerPurple.source
                        )
                    }
                }
                .padding(.horizontal, 60)
                .padding(.top, 20)
                .padding(.bottom, 32)

                DashButton(
                    text: String(localized: "I got it", comment: "Payments › Internal transfer › Transfer times sheet: button that closes the sheet, meaning I understand."),
                    style: .filledBlue,
                    size: .large,
                    action: onConfirm
                )
                .padding(.horizontal, 60)
                .padding(.vertical, 20)
            }
        }
    }
}

#if DEBUG

@available(iOS 17, *)
#Preview("Sheet") {
    Color.dash.primaryBackground
        .ignoresSafeArea()
        .sheet(isPresented: .constant(true)) {
            TransferTimingSheet(onConfirm: {})
        }
}

@available(iOS 17, *)
#Preview("Content") {
    TransferTimingSheet(onConfirm: {})
}

/// The rows wrap and the button must stay reachable at the largest type sizes.
@available(iOS 17, *)
#Preview("Large type") {
    TransferTimingSheet(onConfirm: {})
        .environment(\.dynamicTypeSize, .accessibility1)
}

#endif
