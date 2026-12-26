//
//  UsernameTypesInfoSheet.swift
//  DashWallet
//
//  "What are contested and non-contested usernames?" — opened from the note
//  a non-contested-only invitation puts under the username rules (Android:
//  `UsernameTypesDialog`).
//

import DashUIKit
import SwiftUI

struct UsernameTypesInfoSheet: View {
    var onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(String(localized: "What are contested and non-contested usernames?",
                comment: "DashPay › Create username: link and sheet title. Contested = names that go to a masternode vote; non-contested = the rest."))
                .dashFont(.title3)
                .foregroundColor(.dash.primaryText)
                .fixedSize(horizontal: false, vertical: true)

            Text(String(
                localized: "There are two types of usernames: contested and non-contested.\n\nNon-contested usernames have at least one number (2-9) or are between 20 and 23 characters long and will be automatically approved.\n\nIf you want to create a contested username which is shorter and without numbers, you need to register with DashPay without an invitation, pay the required fee and wait for approval upon completion of the voting period.",
                comment: "Create username › username types sheet: text. Contested = a name decided by a vote. Fee = the registration price. Keep the gaps"))
                .dashFont(.body)
                .foregroundColor(.dash.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            DashUIKit.DashButton(
                text: String(localized: "Close", comment: "DashPay › Create username › info sheet about contested usernames: button that closes the sheet."),
                fillsWidth: true,
                size: .large,
                style: .tintedGray,
                action: onClose)
                .padding(.top, 8)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 20)
    }
}
