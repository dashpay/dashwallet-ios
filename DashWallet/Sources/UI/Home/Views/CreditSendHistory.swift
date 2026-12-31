//
//  Created by Roman Chornyi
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
//  Outgoing Platform-address and identity credit sends in the home history:
//  the list item projected from `CreditSendRecord`, and the detail sheet a
//  tapped row opens. See `CreditSendActivityStore.swift` for what is recorded.
//

import DashUIKit
import Foundation
import SwiftUI

// MARK: - List item

struct CreditSendActivityItem: Identifiable, Equatable {
    let recordId: Int64
    let send: CreditSend
    let isPending: Bool
    /// The destination is the wallet's own identity, as the ledger decided when it wrote the row: a transfer of own
    /// funds, not a send.
    let isOwnDestination: Bool
    let date: Date
    /// Who an identity destination is, when the wallet knows.
    let recipient: Recipient?

    struct Recipient: Equatable {
        let name: String
        let isContact: Bool
    }

    init(record: CreditSendRecord) {
        self.init(record: record, recipient: nil)
    }

    init(record: CreditSendRecord, recipient: Recipient?) {
        self.recipient = recipient
        recordId = record.id
        send = record.send
        switch record.status {
        case .sent: isPending = false
        // A send whose call has not returned, or whose result was not confirmed. Nothing settles a pending row
        // later: it stays Pending.
        case .pending, .submitting: isPending = true
        }
        isOwnDestination = record.isOwnDestination
        date = record.sentAt
    }

    var id: String { "credit-send-\(recordId)" }

    var title: String {
        if isOwnDestination {
            return String(localized: "Internal Transfer", comment: "Transaction within the wallet, transfer of own funds")
        }
        if let recipient, recipient.isContact {
            return String(
                localized: "Sent to \(recipient.name)",
                comment: "Home › transaction list and details: title of a DashPay payment the user sent to a contact. %@ = the contact's name.")
        }
        return String(localized: "Sent", comment: "")
    }

    /// Row pill: where the money went, shortened, for a send; none for an own transfer, whose icon pair names the
    /// route.
    var detailsText: String? {
        guard !isOwnDestination else { return nil }
        if let recipient, !recipient.isContact { return recipient.name }
        return ShieldedActivityItem.shortAddress(send.destination)
    }

    var trailingStatusText: String? {
        isPending ? String(localized: "Pending", comment: "") : nil
    }

    /// The source balance's symbol, as on the Internal transfer cards.
    var sourceSymbol: String {
        switch send.source {
        case .platform: return "creditcard.fill"
        case .identity: return "person.crop.circle.fill"
        }
    }

    /// Corner badge: the own destination's symbol, or the sent arrow.
    var secondarySymbol: String {
        guard isOwnDestination else { return "arrow.up" }
        switch send.destinationKind {
        case .core: return "d.circle.fill"
        case .platform: return "creditcard.fill"
        case .identity: return "person.crop.circle.fill"
        }
    }

    /// Negative for a send; an own transfer moved funds and keeps no sign.
    var signedDashAmount: Int64 {
        let magnitude = Int64(clamping: send.amountDuffs)
        return isOwnDestination ? magnitude : -magnitude
    }

    var fiatAmount: String {
        CurrencyExchanger.shared.fiatAmountString(for: send.amountDuffs.dashAmount)
    }

    var shortTimeString: String {
        DWDateFormatter.sharedInstance.timeOnly(from: date)
    }

    var sourceName: String {
        switch send.source {
        case .platform:
            return String(
                localized: "Your Platform balance", comment: "Shielded activity: source/destination of an internal move")
        case .identity:
            return String(
                localized: "Your identity",
                comment: "Home › details of a payment: the user's own identity on Dash Platform, as where the money came from or went to")
        }
    }

    /// The destination as the detail sheet names it: the own balance, or the recipient in full.
    var destinationName: String {
        guard isOwnDestination else { return send.destination }
        switch send.destinationKind {
        case .core:
            return String(
                localized: "Your Core balance", comment: "Shielded activity: source/destination of an internal move")
        case .platform:
            return String(
                localized: "Your Platform balance", comment: "Shielded activity: source/destination of an internal move")
        case .identity:
            return String(
                localized: "Your identity",
                comment: "Home › details of a payment: the user's own identity on Dash Platform, as where the money came from or went to")
        }
    }
}

// MARK: - Detail sheet

/// Read-only detail for one recorded Platform or identity send.
struct CreditSendActivityDetailsView: View {
    let item: CreditSendActivityItem
    /// The amount in the user's fiat currency and the send's date, as shown.
    let fiatAmount: String
    let dateText: String

    init(item: CreditSendActivityItem) {
        self.init(
            item: item, fiatAmount: item.fiatAmount,
            dateText: DWDateFormatter.sharedInstance.longString(from: item.date))
    }

    init(item: CreditSendActivityItem, fiatAmount: String, dateText: String) {
        self.item = item
        self.fiatAmount = fiatAmount
        self.dateText = dateText
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: item.sourceSymbol)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundColor(.dash.blue)
                    .frame(width: 56, height: 56)
                    .background(Circle().fill(Color.dash.blue.opacity(0.08)))
                    .accessibilityHidden(true)
                Image(systemName: item.secondarySymbol)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(Color.dash.whiteText)
                    .frame(width: 20, height: 20)
                    .background(Circle().fill(Color.dash.blue))
                    .offset(x: 4, y: 4)
                    .accessibilityHidden(true)
            }
            .padding(.top, 24)

            Text(item.title)
                .font(.headline)
                .foregroundColor(.dash.primaryText)
                .padding(.top, 12)

            DashAmount(amount: item.signedDashAmount, font: .title2, showDirection: !item.isOwnDestination)
                .padding(.top, 4)
            Text(fiatAmount)
                .font(.footnote)
                .foregroundColor(.dash.tertiaryText)
                .padding(.top, 2)

            VStack(spacing: 0) {
                infoRow(String(localized: "From", comment: ""), item.sourceName)
                if item.isOwnDestination {
                    infoRow(String(localized: "To", comment: ""), item.destinationName)
                } else {
                    copyableRow(String(localized: "To", comment: ""), item.destinationName)
                }
                if let status = item.trailingStatusText {
                    infoRow(String(localized: "Status", comment: "Transaction details › Platform payment: row title of the payment's status, a noun."), status)
                }
                infoRow(String(localized: "Date", comment: ""), dateText)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(Color.dash.secondaryBackground)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 20)
            .padding(.top, 24)

            Spacer(minLength: 24)
        }
    }

    @ViewBuilder
    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.footnote)
                .foregroundColor(.dash.tertiaryText)
            Spacer()
            Text(value)
                .font(.footnote)
                .foregroundColor(.dash.primaryText)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func copyableRow(_ label: String, _ value: String) -> some View {
        Button {
            UIPasteboard.general.string = value
        } label: {
            HStack(alignment: .firstTextBaseline) {
                Text(label)
                    .font(.footnote)
                    .foregroundColor(.dash.tertiaryText)
                Spacer()
                Text(value.prefix(8) + "…" + value.suffix(8))
                    .font(.footnote)
                    .monospaced()
                    .foregroundColor(.dash.primaryText)
                Image(systemName: "doc.on.doc")
                    .font(.caption2)
                    .foregroundColor(.dash.blue)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Previews

private func previewItem(
    source: CreditSendSource, kind: CreditSendDestinationKind, destination: String, own: Bool,
    status: CreditSendStatus = .sent, amountCredits: UInt64 = 1_000_000_000
) -> CreditSendActivityItem {
    CreditSendActivityItem(
        record: CreditSendRecord(
            id: 1, operationId: "preview", walletId: Data(repeating: 1, count: 32), scope: "testnet",
            send: CreditSend(
                source: source, destinationKind: kind, destination: destination, amountCredits: amountCredits),
            isOwnDestination: own, status: status, sentAt: Date(timeIntervalSince1970: 1_800_000_000)))
}

private func previewView(_ item: CreditSendActivityItem, fiatAmount: String = "US$ 31.42") -> some View {
    CreditSendActivityDetailsView(item: item, fiatAmount: fiatAmount, dateText: "15 January 2027 at 08:00")
}

#Preview("Sent to a Platform address") {
    previewView(previewItem(
        source: .platform, kind: .platform, destination: "tdash1krma5z0gmqlwsr8c7n8ac8c3g2xk9ns0ue2k9yh", own: false))
}

#Preview("Sent to an identity, pending") {
    previewView(previewItem(
        source: .identity, kind: .identity, destination: "8kSGh4JiXHrswkG5ckapT6zkJ3qrH1V9X2ELYrQo4Jdy",
        own: false, status: .pending))
}

#Preview("Top-up of an own identity") {
    previewView(previewItem(
        source: .platform, kind: .identity, destination: "8kSGh4JiXHrswkG5ckapT6zkJ3qrH1V9X2ELYrQo4Jdy", own: true))
}

#Preview("Large amount") {
    previewView(previewItem(
        source: .identity, kind: .core, destination: "yP8A3cbdxRtLRduy5mXDsBnJtMzHWs6ZXr", own: false,
        amountCredits: 2_100_000_000_000_000_000), fiatAmount: "US$ 659,400,000.00")
}
