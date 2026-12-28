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
import DashUIKit
import SwiftUI

/// The success screen of a send with no Core transaction (a Shielded, Platform or Identity source, or a Core send
/// that funds Shielded or an identity): the send as Confirm showed it, in Confirm's components, with the Close that
/// ends the flow. `details` is the screen's whole model: already formatted text and no actions but Close.
struct SendSuccessDetailsView: View {
    let details: SendSuccessDetails
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 20) {
                    header
                    card
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            DashUIKit.DashButton(
                text: String(localized: "Close", comment: "Send › Sent details screen: button, a verb: closes the screen."),
                fillsWidth: true,
                size: .large,
                style: .filledBlue,
                action: onClose)
                .accessibilityIdentifier("send_success_close_button")
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
        }
        .background(Color.dash.primaryBackground.ignoresSafeArea())
        .accessibilityAction(.escape, onClose)
    }

    private var header: some View {
        VStack(spacing: 4) {
            Image(systemName: "arrow.up.right")
                .dashFont(.title2)
                .foregroundStyle(Color.dash.blue)
                .frame(width: 56, height: 56)
                .background(Circle().fill(Color.dash.blueAlpha5))
                .accessibilityHidden(true)
                .padding(.top, 48)
                .padding(.bottom, 8)

            Text(String(localized: "Sent", comment: "Send › Sent details screen: title, past participle: the payment was sent."))
                .dashFont(.headline)
                .foregroundStyle(Color.dash.primaryText)
                .accessibilityAddTraits(.isHeader)

            VStack(spacing: 4) {
                // Every digit stays on screen: the largest size whose whole row fits ("~", figure and symbol
                // together), rather than a figure that ends in "…".
                ViewThatFits(in: .horizontal) {
                    ForEach(Self.amountFontSizes, id: \.self) { amountRow(fontSize: $0) }
                }
                if let fiatText = details.fiatText {
                    Text(fiatText)
                        .dashFont(.subhead)
                        .foregroundStyle(Color.dash.secondaryText)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(details.amountAccessibilityText)
        }
    }

    /// From the size Confirm draws the amount at down to one that fits the largest supply on the narrowest phone.
    private static let amountFontSizes: [CGFloat] = [34, 28, 22, 17]

    private func amountRow(fontSize: CGFloat) -> some View {
        HStack(spacing: 4) {
            if details.isAmountEstimate {
                // The font `DashAmount` draws its figure in, so the mark matches it at every size.
                Text(verbatim: "~")
                    .font(.system(size: fontSize, weight: .bold))
                    .foregroundStyle(Color.dash.primaryText)
            }
            if let figure = details.exactAmountFigure {
                ExactDashAmount(figure: figure, fontSize: fontSize)
            } else {
                DashUIKit.DashAmount(
                    amount: details.amountDuffs, fontSize: fontSize, weight: .bold, sign: .none,
                    maximumFractionDigits: SendSuccessDetails.amountFractionDigits)
            }
        }
        .fixedSize()
    }

    private var card: some View {
        VStack(spacing: 0) {
            DashUIKit.List1View(label: String(localized: "From", comment: "Send › Sent details screen: label of the row with the balance the payment came from. Preposition."), value: details.fromText)
                .accessibilityElement(children: .combine)
            DashUIKit.List1View(label: String(localized: "To", comment: "Send › Sent details screen: label of the row with the recipient. Preposition, where the money went."), value: details.toText)
                .accessibilityElement(children: .combine)
            if let feeText = details.feeText {
                DashUIKit.List1View(label: String(localized: "Network fee", comment: "Send › Sent details screen: label of the row with the fee paid to the network for this payment."), value: feeText)
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(details.feeAccessibilityText)
            }
            DashUIKit.List1View(label: String(localized: "Date", comment: "Send › Sent details screen: label of the row with the date and time of the payment. Noun."), value: details.dateText)
                .accessibilityElement(children: .combine)
        }
        .modifier(DashUIKit.MenuViewModifier())
        .accessibilityElement(children: .contain)
    }
}

/// A figure at credit precision with the Dash symbol, drawn as `DashUIKit.DashAmount` draws a duff amount: a contact
/// payment's amount on Confirm and on the success screen (MO-1240 AC-1). `DashAmount` takes whole duffs only.
struct ExactDashAmount: View {
    let figure: String
    let fontSize: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            Text(verbatim: figure)
                .font(.system(size: fontSize, weight: .bold))
                .lineLimit(1)
            DashIcon.Common.iconDashCurrency.image
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: fontSize, height: fontSize)
                .padding(.leading, 2)
        }
        // One element: the amount and its currency. The symbol alone is read as its asset name.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: Self.spoken(figure)))
    }

    /// The figure as VoiceOver reads it, with the currency the symbol shows.
    static func spoken(_ figure: String) -> String {
        String(localized: "\(figure) DASH", comment: "Send › Confirm sheet: VoiceOver label of a Dash amount. %@ = the amount as a number, e.g. 0.5. DASH is the currency code, keep it.")
    }
}

#if DEBUG
private func previewDetails(
    amount: Int64 = 12_345_000, isEstimate: Bool = false, fiat: String? = "€ 3.09", from: String = "Shielded balance",
    to: String = "alice · dash1qx0f8kz3m2vlfh7t6m9d2r5u8yqe4pz0xn3j7u4k", fee: String? = "0.0001 DASH"
) -> SendSuccessDetails {
    let about: (String) -> String = { isEstimate ? "about " + $0 : $0 }
    let spoken = about(SendSuccessDetails.amountFigure(of: amount) + " DASH")
    return SendSuccessDetails(
        amountDuffs: amount, isAmountEstimate: isEstimate,
        amountAccessibilityText: [spoken, fiat.map(about)].compactMap { $0 }.joined(separator: ", "),
        fiatText: fiat.map { isEstimate ? "~ " + $0 : $0 }, fromText: from, toText: to, feeText: fee,
        feeAccessibilityText: fee.map { $0.hasPrefix("~ ") ? "about " + $0.dropFirst(2) : $0 } ?? "",
        date: Date(timeIntervalSince1970: 1_796_000_000), dateText: "29 November 2026 at 10:13")
}

#Preview("Shielded, exact fee") {
    SendSuccessDetailsView(details: previewDetails()) {}
}

#Preview("Platform, estimated fee") {
    SendSuccessDetailsView(details: previewDetails(
        from: "Platform balance", to: "dash1kz8mq0w3hc2vlfh7t6m9d2r5u8yqe4pz0xn3j7", fee: "~ 0.00002 DASH")) {}
}

#Preview("Platform → Core Max, estimated amount") {
    SendSuccessDetailsView(details: previewDetails(
        amount: 123_456_789_012, isEstimate: true, fiat: "€ 30,864.20", from: "Platform balance",
        to: "XpESxaUmonkq8RaLLp46Brx2K39ggQe226", fee: "~ 0.00002 DASH")) {}
}

#Preview("No fiat rate") {
    SendSuccessDetailsView(details: previewDetails(fiat: nil)) {}
}

#Preview("No network fee") {
    SendSuccessDetailsView(details: previewDetails(fee: nil)) {}
}

#Preview("Largest text size") {
    SendSuccessDetailsView(details: previewDetails(isEstimate: true, fee: "~ 0.00002 DASH")) {}
        .dynamicTypeSize(.accessibility5)
}

#Preview("Contact payment, exact credits") {
    let figure = "0.02000000613"
    SendSuccessDetailsView(details: SendSuccessDetails(
        amountDuffs: 2_000_000, exactAmountFigure: figure, isAmountEstimate: false,
        amountAccessibilityText: ExactDashAmount.spoken(figure) + ", € 0.50", fiatText: "€ 0.50",
        fromText: "Identity Shielded", toText: "Alice Smith\n@alice", feeText: "0.00114140787 DASH",
        feeAccessibilityText: "0.00114140787 DASH", date: Date(timeIntervalSince1970: 1_796_000_000),
        dateText: "29 November 2026 at 10:13")) {}
}

#Preview("Long name, large amount") {
    SendSuccessDetailsView(details: previewDetails(
        amount: 2_099_999_999_999_999, fiat: "€ 520,123,456,789.00", from: "Identity balance",
        to: "a-contact-with-a-very-long-display-name-that-wraps · 8xJ3kQm9vR2tLp5wN7yZ4cB6dF1gH3jK")) {}
}
#endif
