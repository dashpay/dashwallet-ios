//
//  BalanceInfoSheet.swift
//  DashWallet
//

import SwiftUI
import DashUIKit

/// Explains one of the three balances — Transparent, Platform, or
/// Shielded — with a short summary and its pros and cons. Presented as a
/// sheet when the user taps a balance row in the home header's breakdown
/// card (the row body; the in/out arrows keep their transfer actions).
struct BalanceInfoSheet: View {
    let network: ChainNetwork
    var onDone: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                        .frame(maxWidth: .infinity)
                        .padding(.top, 28)

                    Text(info.summary)
                        .font(.subheadline)
                        .foregroundColor(.dash.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    pointsCard(
                        title: String(localized: "Pros", comment: "Home › Balance info sheet: title of the list of advantages of this balance. Noun, the opposite of 'Cons'."),
                        points: info.pros,
                        symbol: "checkmark.circle.fill",
                        tint: .green)

                    pointsCard(
                        title: String(localized: "Cons", comment: "Home › Balance info sheet: title of the list of disadvantages of this balance. Noun, the opposite of 'Pros'."),
                        points: info.cons,
                        symbol: "minus.circle.fill",
                        tint: .orange)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)

            DashButton(
                text: String(localized: "Got it",
                    comment: "Button that closes an info sheet (DashConnect info sheets, Home balance info). An acknowledgement, like 'OK, I understand'."),
                style: .filled,
                stretch: true,
                action: onDone)
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
        }
        .background(Color.dash.primaryBackground)
    }

    private var header: some View {
        VStack(spacing: 12) {
            Image(systemName: info.iconSystemName)
                .font(.system(size: 26, weight: .semibold))
                .foregroundColor(.dash.blue)
                .frame(width: 56, height: 56)
                .background(Circle().fill(Color.dash.blue.opacity(0.08)))

            Text(info.title)
                .font(.title3)
                .fontWeight(.semibold)
                .foregroundColor(.dash.primaryText)
        }
    }

    private func pointsCard(title: String, points: [String], symbol: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundColor(.dash.secondaryText)

            ForEach(points, id: \.self) { point in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: symbol)
                        .font(.system(size: 15))
                        .foregroundColor(tint)
                    Text(point)
                        .font(.subheadline)
                        .foregroundColor(.dash.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
    }

    // MARK: - Content

    private struct BalanceInfo {
        let iconSystemName: String
        let title: String
        let summary: String
        let pros: [String]
        let cons: [String]
    }

    /// Copy stays grounded in what this wallet actually does — the timing
    /// caveats mirror the transfer confirm sheet's tips (10-minute spend
    /// delay, ~2-hour privacy window, withdrawal processing).
    private var info: BalanceInfo {
        switch network {
        case .core:
            return BalanceInfo(
                iconSystemName: "d.circle.fill",
                title: ChainNetwork.core.balanceName,
                summary: String(
                    localized: "Your main Dash balance on the Core blockchain — what you send and receive with other wallets, exchanges, and merchants.",
                    comment: "Home › Balance info sheet: summary of the main Dash balance. Core = the main Dash blockchain, keep as is."),
                pros: [
                    String(localized: "Works with every Dash wallet, exchange, and merchant",
                        comment: "Home › Balance info sheet › Dash Wallet (Core) balance: an item in the Pros list (an advantage)."),
                    String(localized: "Payments confirm in seconds with InstantSend",
                        comment: "Home › Balance info sheet › Dash Wallet (Core) balance: an item in the Pros list (an advantage). InstantSend = a Dash feature, keep as is."),
                    String(localized: "Low fees for everyday spending",
                        comment: "Home › Balance info sheet › Dash Wallet (Core) balance: an item in the Pros list (an advantage)."),
                ],
                cons: [
                    String(localized: "Amounts and addresses are public on the blockchain",
                        comment: "Home › Balance info sheet › Dash Wallet (Core) balance: an item in the Cons list (a disadvantage)."),
                    String(localized: "Anyone who knows an address can view its history",
                        comment: "Home › Balance info sheet › Dash Wallet (Core) balance: an item in the Cons list (a disadvantage)."),
                ])
        case .platform:
            return BalanceInfo(
                iconSystemName: "creditcard.fill",
                title: String(localized: "Platform",
                    comment: "Home › balance info sheet: title, the name of the Platform balance (Dash Platform, a network layer for usernames and fast payments). Keep it short."),
                summary: String(
                    localized: "A credit balance on Dash Platform used for instant payments between Platform addresses and for features like usernames.",
                    comment: "Home › Balance info sheet: summary of the Platform balance. Credit = Dash Platform's unit of balance, not a loan."),
                pros: [
                    String(localized: "Transfers to other platform addresses and shielded addresses are instant and final",
                        comment: "Home › Balance info sheet › Platform balance: an item in the Pros list (an advantage)."),
                    String(localized: "Very efficient with low fees", comment: "Home › Balance info sheet › Platform balance: an item in the Pros list (an advantage)."),
                    String(localized: "Almost instantaneous to sync balances", comment: "Home › Balance info sheet › Platform balance: an item in the Pros list (an advantage)."),
                ],
                cons: [
                    String(localized: "Not widely accepted by merchants yet", comment: "Home › Balance info sheet › Platform balance: an item in the Cons list (a disadvantage)."),
                    String(localized: "Activity is public but not easy to trace",
                        comment: "Home › Balance info sheet › Platform balance: an item in the Cons list (a disadvantage)."),
                    String(localized: "Transaction history isn't available", comment: "Home › Balance info sheet › Platform balance: an item in the Cons list (a disadvantage)."),
                ])
        case .shielded:
            return BalanceInfo(
                iconSystemName: "shield.fill",
                title: String(localized: "Shielded",
                    comment: "Home › balance info sheet: title, the name of the Shielded balance (a private balance whose amounts are encrypted). Keep it short."),
                summary: String(
                    localized: "Your private balance. Amounts and addresses are encrypted on-chain, so your holdings and history stay confidential.",
                    comment: "Home › Balance info sheet: summary of the Shielded balance."),
                pros: [
                    String(localized: "Balances and transfers are not publicly visible",
                        comment: "Home › Balance info sheet › Shielded balance: an item in the Pros list (an advantage)."),
                    String(localized: "The most private place to hold your Dash",
                        comment: "Home › Balance info sheet › Shielded balance: an item in the Pros list (an advantage)."),
                    String(localized: "Uses one of the most audited and tested zero-knowledge libraries (Orchard)",
                        comment: "Home › Balance info sheet › Shielded balance: an item in the Pros list (an advantage). Orchard is a library's name, keep as is."),
                ],
                cons: [
                    String(localized: "Transfers take longer — privacy proofs take time to build",
                        comment: "Home › Balance info sheet › Shielded balance: an item in the Cons list (a disadvantage). Privacy proof = a zero-knowledge proof."),
                    String(localized: "Not widely accepted by merchants", comment: "Home › Balance info sheet › Shielded balance: an item in the Cons list (a disadvantage)."),
                    String(localized: "Higher fees around 7 cents (still lower than other blockchains offering similar privacy)",
                        comment: "Home › Balance info sheet › Shielded balance: an item in the Cons list (a disadvantage). 7 cents = about 0.07 US dollars."),
                ])
        }
    }
}

#if DEBUG
#Preview("Shielded") {
    BalanceInfoSheet(network: .shielded)
}
#endif
