//
//  WalletAccountDetailScreen.swift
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
//  Account detail screen (Wallets → wallet → tap an account). Shows the
//  account's overview, balance, address-pool stats, per-pool address lists
//  (tap an address to copy it), and the extended public key for provider
//  key accounts — the same information as the SwiftExampleApp's
//  `AccountDetailView`, in the app's house style. All logic lives in
//  `WalletAccountDetailViewModel`; this view only renders.
//

import SwiftUI
import DashUIKit
import UIKit

struct WalletAccountDetailScreen: View {
    /// Weak: this page sits in `vc`'s own stack.
    private weak var vc: UINavigationController?

    @StateObject private var viewModel: WalletAccountDetailViewModel
    /// Address string just copied, for a transient "Copied" confirmation.
    @State private var copiedAddress: String? = nil

    init(vc: UINavigationController?, walletId: Data, account: WalletAccountRow) {
        self.vc = vc
        _viewModel = StateObject(
            wrappedValue: WalletAccountDetailViewModel(walletId: walletId, account: account))
    }

    var body: some View {
        ZStack {
            Color.dash.primaryBackground.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 0) {
                header

                if let detail = viewModel.detail {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            overviewCard(detail)

                            if detail.isProviderKeyAccount {
                                extendedPublicKeyCard(detail)
                            } else if detail.showsBalance {
                                balanceCard(detail)
                            }

                            if !detail.isProviderKeyAccount {
                                poolSummaryCard(detail)
                            }

                            ForEach(detail.addressSections) { section in
                                addressListCard(section, isPlatform: detail.isPlatformPayment)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 4)
                        .padding(.bottom, 20)
                    }
                } else {
                    ContentUnavailableView(
                        String(localized: "Account Not Found", comment: "Wallets › account details: title shown when the account opened no longer exists in the wallet."),
                        systemImage: "exclamationmark.triangle",
                        description: Text(String(
                            localized: "This account is no longer in the wallet's store.",
                            comment: "Wallets › account details: text under Account Not Found.")))
                }

                Spacer(minLength: 0)
            }
        }
        .navigationBarHidden(true)
        .onAppear { viewModel.reload() }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashUIKit.NavigationBar(leading: {
                DashUIKit.NavigationBarElement.back.button { vc?.popViewController(animated: true) }
            })

            VStack(alignment: .leading, spacing: 4) {
                Text(viewModel.detail?.typeName ?? String(localized: "Account",
                    comment: "Menu › Wallets › wallet › Accounts › account details: screen title used when the account's type is not known yet. A noun."))
                    .font(.title)
                    .fontWeight(.bold)
                    .foregroundColor(.dash.primaryText)
                if let detail = viewModel.detail, detail.showsBalance {
                    Text(verbatim: "#\(detail.accountIndex.formatted())")
                        .font(.subheadline)
                        .foregroundColor(.dash.secondaryText)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 30)
            .padding(.bottom, 10)
        }
    }

    // MARK: - Cards

    private func overviewCard(_ detail: WalletAccountDetail) -> some View {
        card(
            title: String(localized: "Account Information", comment: "Wallets › account details: title of the card with the account's type, index and network."),
            systemImage: "info.circle.fill"
        ) {
            infoRow(String(localized: "Type",
                comment: "Wallets › account details: row title; the value is the kind of account (e.g. BIP44). A noun."), detail.typeName)
            infoRow(String(localized: "Index",
                comment: "Menu › Wallets › account details: row title, a noun; the value is the account's number (e.g. #0)."), "#\(detail.accountIndex)", monospaced: true)
            infoRow(String(localized: "Network",
                comment: "Menu › Wallets › account details: row title, a noun; the value is the Dash network (e.g. Mainnet or Testnet)."), detail.networkName)
        }
    }

    private func balanceCard(_ detail: WalletAccountDetail) -> some View {
        card(
            title: String(localized: "Balance", comment: "Menu › Wallets › wallet › Accounts › account details: card title, a noun: the account's balance."),
            systemImage: detail.isPlatformPayment ? "creditcard" : "circle.hexagongrid.fill"
        ) {
            if detail.isPlatformPayment {
                infoRow(
                    String(localized: "Platform Credits",
                        comment: "Wallets › account details: row title of the balance of a Platform payment account, in Platform credits, the unit of Dash Platform."),
                    Self.formatCredits(detail.platformCredits))
                infoRow(
                    String(localized: "Raw Credits", comment: "Wallets › account details: row title of the same Platform balance as a plain whole number of credits, unformatted."),
                    "\(detail.platformCredits)",
                    monospaced: true)
            } else {
                infoRow(String(localized: "Confirmed",
                    comment: "Wallets › account details: row title of the confirmed balance, funds the network has confirmed. An adjective."), detail.confirmed.formattedDashAmount)
                if detail.unconfirmed > 0 {
                    infoRow(String(localized: "Pending",
                        comment: "Settings › Wallets › account: label of the balance not yet confirmed by the network. Adjective."), detail.unconfirmed.formattedDashAmount)
                }
                Divider()
                HStack {
                    Text(String(localized: "Total Balance", comment: "Wallets › account details: title of the account's total balance, confirmed plus pending."))
                        .font(.footnote)
                        .foregroundColor(.dash.secondaryText)
                    Spacer()
                    Text((detail.confirmed + detail.unconfirmed).formattedDashAmount)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.dash.primaryText)
                }
            }
        }
    }

    private func poolSummaryCard(_ detail: WalletAccountDetail) -> some View {
        card(
            title: String(localized: "Address Pool",
                comment: "Wallets › account details: title of the card about the account's address pool, the addresses the wallet has generated in advance."),
            systemImage: "square.stack.3d.up.fill"
        ) {
            if detail.isPlatformPayment {
                // DIP-17 pools are flat — no external/internal split, no
                // core transactions, no UTXOs.
                infoRow(String(localized: "Total Addresses",
                    comment: "Wallets › account details › Address Pool: row title, the number of addresses generated for this account."), "\(detail.platformAddressesTotal)")
                infoRow(String(localized: "Addresses Used",
                    comment: "Wallets › account details › Address Pool: row title, the number of addresses that have received funds."), "\(detail.platformAddressesUsed)")
                infoRow(
                    String(localized: "Highest Used",
                        comment: "Wallets › account details › Address Pool: row title; the value is the index of the last address that was used. Highest = largest number."),
                    detail.platformHighestUsed.map { "\($0)" } ?? "—")
                if detail.hasPostQuantumAddresses {
                    infoRow(
                        String(localized: "Highest Used (Post-Quantum)", comment: "Wallets › account details › Address Pool: row title; the value is the index of the last post-quantum address that was used. Highest = largest number. Post-quantum = safe against quantum computers."),
                        detail.postQuantumHighestUsed.map { "\($0)" } ?? "—")
                }
            } else {
                if detail.externalPoolSize > 0 {
                    infoRow(String(localized: "Pool Size (External)",
                        comment: "Wallets › account details: count of receiving addresses made ahead. External = addresses given out to receive."), "\(detail.externalPoolSize)")
                }
                if detail.internalPoolSize > 0 {
                    infoRow(String(localized: "Pool Size (Internal)",
                        comment: "Wallets › account details: count of change addresses made ahead. Internal = addresses for the wallet's change."), "\(detail.internalPoolSize)")
                }
                infoRow(
                    String(localized: "Highest Used (External)",
                        comment: "Wallets › account details › Address Pool: index of the last receiving address used. External = addresses given out to receive."),
                    detail.externalHighestUsed.map { "\($0)" } ?? "—")
                infoRow(
                    String(localized: "Highest Used (Internal)",
                        comment: "Wallets › account details › Address Pool: index of the last change address used. Internal = addresses for the wallet's own change."),
                    detail.internalHighestUsed.map { "\($0)" } ?? "—")
                infoRow(String(localized: "Transactions",
                    comment: "Menu › Wallets › wallet › Accounts › account details: row title, a noun: the number of transactions of this account."), "\(detail.transactionCount)")
                infoRow(String(localized: "TXOs",
                    comment: "Wallets › account details › Address Pool: number of this account's transaction outputs. TXO = transaction output."), "\(detail.txoCount)")
            }
        }
    }

    private func addressListCard(_ section: AccountAddressSection, isPlatform: Bool) -> some View {
        card(
            title: section.title,
            systemImage: isPlatform ? "creditcard" : Self.poolIcon(for: section.name)
        ) {
            ForEach(Array(section.items.enumerated()), id: \.element.id) { idx, item in
                addressRow(item, isPlatform: isPlatform)
                if idx < section.items.count - 1 {
                    Divider()
                }
            }
        }
    }

    private func addressRow(_ item: AccountAddressItem, isPlatform: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.address ?? String(localized: "Not available", comment: ""))
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundColor(.dash.primaryText)
                HStack(spacing: 6) {
                    Text(verbatim: "#\(item.index.formatted())")
                    if item.isUsed {
                        Text("• " + String(localized: "used", comment: "Wallet accounts — address flag"))
                    }
                    if let balance = item.balance {
                        if balance > 0 {
                            Text(isPlatform
                                ? "• " + String(localized: "\(balance) credits", comment: "Menu › Wallets › account details: balance of a Platform address. %llu = the amount in credits, Platform's unit.")
                                : "• \(balance.formattedDashAmount)")
                        }
                    } else {
                        Text(verbatim: "• —")
                    }
                }
                .font(.caption2)
                .foregroundColor(.dash.secondaryText)
            }
            Spacer()
            if item.address == nil {
                EmptyView()
            } else if copiedAddress == item.address {
                Label(String(localized: "Copied", comment: "Shown after something is copied to the clipboard. A past participle: it has been copied."), systemImage: "checkmark")
                    .font(.caption2)
                    .foregroundColor(.green)
            } else {
                Image(systemName: "doc.on.doc")
                    .font(.caption2)
                    .foregroundColor(.dash.blue)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(item.address == nil ? [] : .isButton)
        .onTapGesture { item.address.map(copy) }
    }

    /// Extended-public-key card for provider key-material accounts
    /// (operator = BLS, platform node = Ed25519). These accounts derive
    /// masternode / platform-node keys and hold no on-chain addresses or
    /// balance. The per-index derived keys live in Tools → Masternode Keys.
    private func extendedPublicKeyCard(_ detail: WalletAccountDetail) -> some View {
        card(
            title: String(localized: "Extended Public Key",
                comment: "Menu › Wallets › wallet › Accounts › account details: card title: the account's extended public key (xpub), from which its addresses are derived."),
            systemImage: "key.horizontal.fill"
        ) {
            if let hex = detail.extendedPublicKeyHex, !hex.isEmpty {
                Text(String(
                    localized: "This account derives masternode keys. It has no on-chain addresses or balance.",
                    comment: "Wallets › account details › Extended Public Key: note on a masternode key account, which has no addresses or balance."))
                    .font(.caption)
                    .foregroundColor(.dash.secondaryText)
                Text(hex)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.dash.primaryText)
                    .textSelection(.enabled)
            } else {
                Text(String(
                    localized: "No extended public key has been persisted for this account yet.",
                    comment: "Wallets › account details › Extended Public Key: shown instead of the key when none has been saved for this account."))
                    .font(.caption)
                    .foregroundColor(.dash.secondaryText)
            }
        }
    }

    // MARK: - Building blocks

    private func card(
        title: String,
        systemImage: String,
        @ViewBuilder content: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(.dash.primaryText)
            Divider()
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.dash.secondaryBackground)
        .cornerRadius(12)
        .shadow(color: Color.dash.shadow, radius: 20, x: 0, y: 5)
    }

    private func infoRow(_ label: String, _ value: String, monospaced: Bool = false) -> some View {
        HStack {
            Text(label)
                .font(.footnote)
                .foregroundColor(.dash.secondaryText)
            Spacer()
            Text(value)
                .font(monospaced ? .system(.footnote, design: .monospaced) : .system(.footnote))
                .fontWeight(.medium)
                .foregroundColor(.dash.primaryText)
                .multilineTextAlignment(.trailing)
        }
    }

    private func copy(_ address: String) {
        UIPasteboard.general.string = address
        copiedAddress = address
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedAddress == address { copiedAddress = nil }
        }
    }

    private static func poolIcon(for name: String) -> String {
        switch name {
        case "External": return "arrow.down.circle"
        case "Internal": return "arrow.triangle.2.circlepath"
        default: return "square.stack"
        }
    }

    private static func formatCredits(_ credits: UInt64) -> String {
        let dash = Double(credits) / 100_000_000_000.0
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 8
        let number = formatter.string(from: NSNumber(value: dash)) ?? String(format: "%.8f", dash)
        return "\(number) DASH"
    }
}
