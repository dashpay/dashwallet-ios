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

/// The requested amount over the QR that encodes it, the address under that,
/// and Share. The amount is `SwapAmountView`, the same component the amount
/// step enters it with, and the card below is `PaymentsReceiveContent`'s —
/// same QR size, same address row, same pill actions — so the sheet reads as
/// the Receive tab with an amount on it.
///
/// Values in, closures out: the model stays with the host, because
/// `DWReceiveModelProtocol` is an ObjC protocol with a delegate that pushes
/// updates rather than publishing them.
struct RequestAmountScreen: View {
    let amountDuffs: UInt64
    let fiatAmount: String
    let qrCodeImage: UIImage?
    let paymentAddress: String?
    /// The caption over the address: Core's by default, the option's own
    /// (the same as on its Receive card) for Shielded, Platform and Identity.
    var addressCaption: String = RequestAmountScreen.coreAddressCaption
    /// DashPay only; `nil` everywhere else, and the row is dropped.
    var username: String? = nil
    /// The address is the permanent shielded one, so the Receive card's
    /// linkability warning goes with it.
    var showsShieldedFallbackWarning: Bool = false

    /// True while the attended receive session is live behind this sheet.
    /// Default false so every other presenter of this screen is unchanged.
    var isWatchingForReceipt: Bool = false

    var onCopyAddress: () -> Void
    var onCopyQRCode: () -> Void
    var onCopyUsername: () -> Void = {}
    var onShare: () -> Void

    /// Taken from `PaymentsReceiveContent`, the Receive tab this sheet is the
    /// amount-carrying twin of: the same 200pt QR in the same 10pt well, the
    /// same address row, the same pill actions, the same `MenuViewModifier`
    /// card around all of it.
    private enum Layout {
        static let contentInset: CGFloat = 20
        /// A fixed square, not a fraction of the width — the Receive tab sizes
        /// its QR this way so the rows under it never shift.
        static let qrSide: CGFloat = 200
        static let qrPadding: CGFloat = 10
        /// The DashPay avatar, or the Dash "D", at the centre of the code.
        static let qrBadgeFraction: CGFloat = 0.18
    }

    private var hasAddress: Bool { paymentAddress != nil }

    static var coreAddressCaption: String {
        String(localized: "Your DASH address", comment: "Payments › Receive › Request amount sheet: caption above the user's Dash address.")
    }

    var body: some View {
        VStack(spacing: 20) {
            amount
            card
                .padding(.horizontal, 20)

            if isWatchingForReceipt {
                // This sheet is the handoff surface — a QR with the amount
                // already in it, held up for someone to pay — so the session
                // keeps running behind it and says so.
                ReceiveWatchingIndicator()
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Amount

    /// The same component the amount step draws with, so the number keeps its
    /// size and weight as the user crosses from "Specify amount" into this
    /// sheet. It renders the Dash glyph itself, and scales the whole group down
    /// to fit rather than truncating the digits.
    ///
    /// Interaction is all opt-in and stays off here: no paste, no currency
    /// chevron, no swap. This amount is a result, not an input.
    private var amount: some View {
        DashUIKit.SwapAmountView(
            amount: amountDuffs.formattedDashAmountWithoutCurrencySymbol,
            // An empty secondary renders as "0" inside the component, so the
            // "rates have not arrived" case has to pass nil to drop the line.
            secondaryText: fiatAmount.isEmpty ? nil : fiatAmount,
            showDashLogo: true
        )
        .padding(.horizontal, Layout.contentInset)
    }

    // MARK: - Card

    /// The Receive tab's card, rebuilt around this screen's contents: the QR
    /// and its rows share one block of padding, and the action sits below them
    /// with its own, so the button keeps the tab's 20pt frame instead of
    /// inheriting the rows' spacing.
    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .center, spacing: 20) {
                Text(String(localized: "This QR contains the specified amount",
                    comment: "Payments › Receive › Request amount sheet: text above the QR code, which includes the requested amount."))
                    .dashFont(.footnote)
                    .foregroundStyle(Color.dash.primaryText)

                qrCode

                if showsShieldedFallbackWarning {
                    ShieldedFallbackWarning()
                }

                if let paymentAddress {
                    addressRow(
                        caption: addressCaption,
                        value: paymentAddress,
                        action: onCopyAddress)
                }

                if let username {
                    addressRow(
                        caption: String(localized: "Username", comment: "Label of a row or field with a DashPay username, the user's name on Dash Platform. A noun."),
                        value: username,
                        action: onCopyUsername)
                }

                // The host wires `onShare` to the share sheet; without a
                // control bound to it the requested payment could be copied
                // but never sent to anyone.
                DashUIKit.DashButton(
                    text: String(localized: "Share", comment: "Payments › Receive › Request amount sheet: button that shares the payment request. Verb."),
                    isEnabled: hasAddress,
                    fillsWidth: true,
                    size: .medium,
                    style: .tintedGray,
                    action: onShare
                )
                .padding(.bottom, 6)
            }
            .padding(.horizontal, Layout.contentInset)
            .padding(.top, 40)
            .padding(.bottom, 10)
        }
        .modifier(MenuViewModifier(innerPadding: 0))
    }

    // MARK: - QR

    /// The Receive tab's QR: a fixed 200pt square in a 10pt well, drawn
    /// straight onto the card rather than into a container of its own.
    ///
    /// Tapping copies the image, as the original's QR button did. The badge in
    /// the middle is the DashPay avatar when there is one, and the Dash "D"
    /// otherwise — the tab has no badge because it has no DashPay identity to
    /// show, this screen does.
    @ViewBuilder
    private var qrCode: some View {
        if let qrCodeImage {
            Button(action: onCopyQRCode) {
                Image(uiImage: qrCodeImage)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: Layout.qrSide, height: Layout.qrSide)
                    .padding(Layout.qrPadding)
                    .overlay(qrBadge(side: Layout.qrSide * Layout.qrBadgeFraction))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(String(
                localized: "Copy QR code", comment: "Receive: the QR image doubles as a copy control")))
        } else {
            // The same 220pt square the QR occupies, so the rows below do not
            // jump once the address resolves.
            SwiftUI.ProgressView()
                .frame(width: Layout.qrSide + Layout.qrPadding * 2,
                       height: Layout.qrSide + Layout.qrPadding * 2)
        }
    }

    @ViewBuilder
    private func qrBadge(side: CGFloat) -> some View {
        if let avatarInitial {
            Text(avatarInitial)
                .dashFont(.subheadMedium)
                .foregroundColor(Color.dash.white)
                .frame(width: side, height: side)
                .background(Circle().fill(Color.dash.blue))
                .overlay(Circle().stroke(Color.dash.white, lineWidth: 3))
        } else {
            DashIcon.Menu.dashLogoSquare.image
                .resizable()
                .scaledToFit()
                .frame(width: side, height: side)
        }
    }

    /// Stand-in for Android's avatar image: the profile picture is not on this
    /// screen's model, so the username's first letter carries it.
    private var avatarInitial: String? {
        guard let first = username?.first else { return nil }
        return String(first).uppercased()
    }

    // MARK: - Copyable rows

    /// The Receive tab's address row: caption over a wrapping value, with a
    /// `tintedGray` copy pill on the trailing edge.
    ///
    /// One deviation from the tab — the text takes the full width. The tab has
    /// a single row and can let the pair sit centred; this screen can show two
    /// (address and username), and centred rows of different lengths would put
    /// their copy pills at different x.
    private func addressRow(caption: String, value: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 40) {
            VStack(alignment: .leading, spacing: 2) {
                Text(caption)
                    .dashFont(.footnote)
                    .foregroundStyle(Color.dash.secondaryText)

                Text(value)
                    .dashFont(.subhead)
                    .foregroundColor(Color.dash.primaryText)
                    .multilineTextAlignment(.leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            DashUIKit.DashButton(
                leadingIcon: .custom(DashIcon.Icons.copyOutline.rawValue, bundle: .dashUIKit),
                size: .medium,
                style: .tintedGray,
                action: action
            )
        }
        .padding(.vertical, 6)
    }
}

#if DEBUG

/// The screen as the host actually shows it — inside `DashUIKit.BottomSheet`,
/// over a dimmed backdrop. On its own it has no chrome and no background of its
/// own, so previewing it bare would flatter it.
private func requestAmountSheet(
    amountDuffs: UInt64 = 125_000_000,
    fiatAmount: String = "$32.75",
    address: String? = "XyZ8kFqW3nR5tHmB2vJcL7pQaS4dEuG9wN",
    addressCaption: String = RequestAmountScreen.coreAddressCaption,
    username: String? = nil,
    showsShieldedFallbackWarning: Bool = false
) -> some View {
    DashUIKit.BottomSheet(
        showBackButton: .constant(false),
        fillsHeight: false
    ) {
        RequestAmountScreen(
            amountDuffs: amountDuffs,
            fiatAmount: fiatAmount,
            qrCodeImage: address.flatMap { QRCodeGenerator.image(for: $0) },
            paymentAddress: address,
            addressCaption: addressCaption,
            username: username,
            showsShieldedFallbackWarning: showsShieldedFallbackWarning,
            onCopyAddress: {},
            onCopyQRCode: {},
            onCopyUsername: {},
            onShare: {})
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
}

@available(iOS 17, *)
#Preview("Address") {
    requestAmountSheet()
}

/// DashPay: the username row joins the address, and the badge in the middle of
/// the QR becomes the avatar instead of the Dash logo.
@available(iOS 17, *)
#Preview("With username") {
    requestAmountSheet(username: "Epsilon2")
}

/// Before the address resolves: a spinner in the QR's square so nothing below
/// moves when it arrives, and Share dimmed rather than sharing nothing.
@available(iOS 17, *)
#Preview("No address") {
    requestAmountSheet(address: nil)
}

/// The address must ellipsize in the middle rather than push the copy button
/// off the row — the failure this layout is most likely to have.
@available(iOS 17, *)
#Preview("Long address · username") {
    requestAmountSheet(
        address: "yTBaseS8fJ4vFrmqhUvBaseLongAddressPaddedOutToItsFullWidth1234",
        username: "a-rather-long-dashpay-username")
}

/// Whole units and a fraction read differently at this size; the fiat line
/// disappears when rates have not arrived.
@available(iOS 17, *)
#Preview("Fractional · no rate") {
    requestAmountSheet(amountDuffs: 12_345_678, fiatAmount: "")
}

/// Shielded: the bech32m address is twice a Core address's length and wraps
/// under the card's caption. No username row: only Core's request names one.
@available(iOS 17, *)
#Preview("Shielded") {
    requestAmountSheet(
        address: "dash1zqqgqrsn5x0cdlh6pxwswpk4uqrhx5jmq7v0nd2a8mrtq9fucyw6a2t7j4zvsq2xknhul8g0xe5e3mjl")
}

@available(iOS 17, *)
#Preview("Shielded · permanent address") {
    requestAmountSheet(
        address: "dash1zqqgqrsn5x0cdlh6pxwswpk4uqrhx5jmq7v0nd2a8mrtq9fucyw6a2t7j4zvsq2xknhul8g0xe5e3mjl",
        showsShieldedFallbackWarning: true)
}

@available(iOS 17, *)
#Preview("Platform") {
    requestAmountSheet(address: "dash1krma5z3ttj75la4m93xcndna9ullamq9y5e9n5rs")
}

/// Identity: the Base58 Identity ID under its own caption, the smallest amount.
@available(iOS 17, *)
#Preview("Identity") {
    requestAmountSheet(
        amountDuffs: 1,
        fiatAmount: "$0.00",
        address: "4EfA9Jrvv3nnCFdSf7fad59851iiTRZ6Wcu6YVJ4iSeF",
        addressCaption: String(localized: "Identity ID",
            comment: "Payments › Receive › Request amount sheet: caption above the identity ID, a long code. Identity = the user's account on Dash Platform."))
}

#endif
