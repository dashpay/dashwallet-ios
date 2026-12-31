//
//  AppSignCards.swift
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

/// The card every part of the `dashpay://sign` sheet sits in.
struct AppSignCard: ViewModifier {
    var tint = Color.dash.gray300Alpha10

    func body(content: Content) -> some View {
        content
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tint)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

/// A white glyph on a filled, rounded tile, as the DashConnect dialogs open with.
struct AppSignIconTile: View {
    let systemName: String
    let color: Color
    var size: CGFloat = 46

    var body: some View {
        Image(systemName: systemName)
            .resizable()
            .scaledToFit()
            .fontWeight(.bold)
            .frame(width: size * 0.48, height: size * 0.44)
            .foregroundStyle(Color.dash.whiteText)
            .frame(width: size, height: size)
            .background(color)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.3, style: .continuous))
            .accessibilityHidden(true)
    }
}

// MARK: - Risk

/// What can go wrong with a High or Critical request, and that it takes the PIN.
struct AppSignRiskCard: View {
    let risk: AppSignRisk

    private var color: Color { risk.level == .critical ? Color.dash.red : Color.dash.orange }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                AppSignIconTile(
                    systemName: risk.level == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill",
                    color: color, size: 36)
                Text(Self.title(of: risk.level))
                    .dashFont(.headline)
                    .foregroundColor(Color.dash.primaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
            }
            ForEach(Array(risk.reasons.enumerated()), id: \.offset) { _, reason in
                Text(Self.text(of: reason))
                    .dashFont(.subhead)
                    .foregroundColor(Color.dash.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .accessibilityHidden(true)
                Text(String(
                    localized: "Approving this always needs your PIN.",
                    comment: "DashConnect sign: Face ID or Touch ID is not enough for a risky request"))
                    .dashFont(.footnote)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundColor(Color.dash.secondaryText)
        }
        .padding(10)
        .modifier(AppSignCard(tint: risk.level == .critical ? Color.dash.redAlpha10 : Color.dash.orangeAlpha10))
        .accessibilityElement(children: .combine)
    }

    static func title(of level: AppSignRisk.Level) -> String {
        level == .critical
            ? String(localized: "Critical risk", comment: "DashConnect sign: title of the warning on a request that can cost the user the identity")
            : String(localized: "High risk", comment: "DashConnect sign: title of the warning on a request that cannot be undone")
    }

    static func text(of reason: AppSignRisk.Reason) -> String {
        switch reason {
        case .addsMasterKey:
            return String(
                localized: "It adds a master key. Whoever holds it can lock you out of your identity for good.",
                comment: "DashConnect sign: a risk of approving the request")
        case .addsUnlimitedKey:
            return String(
                localized: "It adds a key that works with every contract. Whoever holds it can spend your identity's credits or tokens and act as you.",
                comment: "DashConnect › Sign a request: a risk of approving it, on a red warning card. It = the request, key = a public key added to the identity, contract = a data contract on Dash Platform")
        case .turnsOffMasterKey:
            return String(
                localized: "It turns off a master key. Without another one that you hold, nobody can change your identity's keys again.",
                comment: "DashConnect sign: a risk of approving the request")
        case .shieldsToUnknownAddress:
            return String(
                localized: "It moves credits to a shielded address that the wallet cannot see. If the address is not yours, you cannot get them back.",
                comment: "DashConnect sign: a risk of approving the request")
        case .givesAwayDocument:
            return String(
                localized: "It gives away something you own, such as a username. You cannot take it back.",
                comment: "DashConnect sign: a risk of approving the request")
        case .sellsDocument:
            return String(
                localized: "It puts something you own up for sale, such as a username. Anyone can buy it at this price.",
                comment: "DashConnect sign: a risk of approving the request")
        case .issuesTokens:
            return String(
                localized: "It uses your rights over a token, such as to create, destroy, freeze or price it. This can affect everyone who holds the token.",
                comment: "DashConnect sign: a risk of approving the request")
        case .changesContract:
            return String(
                localized: "It changes a data contract. Every app that uses the contract is affected.",
                comment: "DashConnect sign: a risk of approving the request")
        case .unknownAction:
            return String(
                localized: "The wallet does not know what this action can do. Read the decoded fields before you approve.",
                comment: "DashConnect sign: a risk of approving the request")
        }
    }
}

// MARK: - Topping up

/// What the identity is short of, and the balance that tops it up with the
/// same approval.
struct AppSignFundingCard: View {
    let funding: AppSignFunding
    @Binding var source: ChainNetwork?
    var isEnabled = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .dashFont(.headline)
                    .foregroundColor(Color.dash.primaryText)
                    .accessibilityAddTraits(.isHeader)
                Text(text)
                    .dashFont(.footnote)
                    .foregroundColor(Color.dash.secondaryText)
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.top, 10)

            if !funding.options.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "Pay from", comment: "DashConnect sign: over the balances that can top the identity up"))
                        .dashFont(.caption1)
                        .foregroundColor(Color.dash.tertiaryText)
                        .padding(.horizontal, 10)
                    ForEach(funding.options) { option in
                        AppSignTopUpRow(
                            option: option, isSelected: option.id == source, isEnabled: isEnabled,
                            onSelect: { source = option.id })
                    }
                }
            }
        }
        .padding(.bottom, funding.options.isEmpty ? 10 : 0)
        .modifier(AppSignCard(tint: Color.dash.blueAlpha5))
    }

    private var title: String {
        let amount = PlatformCreditsFormatter.dashString(AppSignTopUp.roundedUp(funding.shortfallCredits))
        return funding.isCertain
            ? String(
                localized: "Your identity needs \(amount) more",
                comment: "DashConnect › Sign a request: title when the balance of the identity is too low. %@ = the missing amount with its unit, e.g. 0.49 DASH")
            : String(
                localized: "Your identity may need \(amount) more",
                comment: "DashConnect › Sign a request: title when the balance may not cover the estimated fee. %@ = the missing amount with its unit, e.g. 0.49 DASH")
    }

    private var text: String {
        switch (funding.isCertain, funding.options.isEmpty) {
        case (true, false):
            return String(
                localized: "The wallet tops it up first, then signs the request. One approval covers both.",
                comment: "DashConnect sign: over the balances that can top the identity up")
        case (true, true):
            return String(
                localized: "Your identity's balance cannot pay for this request, and none of your balances can pay the whole top-up.",
                comment: "DashConnect sign: nothing can top the identity up")
        case (false, false):
            return String(
                localized: "Its balance covers the request, but maybe not the network fee. You can approve it as it is, or choose a balance to top it up first.",
                comment: "DashConnect sign: over the balances that can top the identity up, when only the estimated fee is missing")
        case (false, true):
            return String(
                localized: "Its balance covers the request, but maybe not the network fee. You can still approve it.",
                comment: "DashConnect sign: only the estimated fee is missing, and nothing can top the identity up")
        }
    }
}

private struct AppSignTopUpRow: View {
    let option: AppSignTopUpOption
    let isSelected: Bool
    let isEnabled: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                Image(systemName: Self.symbol(of: option.id))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Color.dash.blue)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.dash.blueAlpha10))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.id.balanceName)
                        .dashFont(.subhead)
                        .foregroundColor(Color.dash.primaryText)
                    Text(String(
                        localized: "\(Self.dash(option.balanceDuffs - option.balanceDuffs % 10_000)) available",
                        comment: "DashConnect › Sign a request: under a balance that can pay the top-up. %@ = the amount in it with its unit, e.g. 0.49 DASH"))
                        .dashFont(.footnote)
                        .foregroundColor(Color.dash.secondaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: "−" + Self.dash(option.topUp.amountDuffs))
                    .dashFont(.footnote)
                    .foregroundColor(isSelected ? Color.dash.primaryText : Color.dash.tertiaryText)
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20))
                    .foregroundColor(isSelected ? Color.dash.blue : Color.dash.gray300)
                    .accessibilityHidden(true)
            }
            .padding(10)
            .background(isSelected ? Color.dash.secondaryBackground : .clear)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
    }

    private static func dash(_ duffs: UInt64) -> String {
        PlatformCreditsFormatter.dashString(duffs.multipliedReportingOverflow(by: PlatformCreditsFormatter.creditsPerDuff).partialValue)
    }

    private static func symbol(of source: ChainNetwork) -> String {
        switch source {
        case .core: return "d.circle.fill"
        case .platform: return "creditcard.fill"
        case .shielded: return "shield.fill"
        }
    }
}

// MARK: - Values

/// One line of what a request does. An amount turns into credits and back when
/// it is tapped; an identity shows the name the wallet found for it.
struct AppSignDetailRow: View {
    let line: AppSignDescription.Line
    var profile: AppSignProfile?
    @State private var showsCredits = false

    var body: some View {
        if let credits = line.credits {
            Button(action: { showsCredits.toggle() }) {
                HStack(spacing: 8) {
                    DashConnectDetailLine(
                        title: line.title,
                        value: showsCredits
                            ? String(
                                localized: "\(credits.formatted()) credits",
                                comment: "DashConnect › Sign a request: an amount in credits, Dash Platform's own unit (not a loan). %@ = the number of credits")
                            : line.value,
                        isSelectable: false)
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Color.dash.blue)
                        .padding(.trailing, 14)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text(String(
                localized: "Switches between DASH and credits", comment: "DashConnect sign: spoken for an amount that can be tapped")))
        } else {
            VStack(alignment: .leading, spacing: 0) {
                if let profile, profile.username != nil || profile.isContact {
                    HStack(spacing: 8) {
                        Text(line.title)
                            .dashFont(.caption1)
                            .foregroundColor(Color.dash.tertiaryText)
                        Spacer(minLength: 0)
                        if profile.isContact { contactBadge }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 12)
                    DashConnectDetailLine(title: profile.username ?? "", value: line.value, isProminent: true)
                        .padding(.top, -10)
                } else {
                    DashConnectDetailLine(title: line.title, value: line.value)
                }
                if let whole = line.whole { AppSignCopyButton(text: whole) }
            }
        }
    }

    private var contactBadge: some View {
        Text(String(localized: "Contact", comment: "DashConnect sign: a badge next to a recipient who is a contact of the user"))
            .dashFont(.caption1)
            .foregroundColor(Color.dash.blueText)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.dash.blueAlpha10))
    }
}

/// An id the request claims, shortened, with the whole of it and Copy one tap away.
struct AppSignClaimedIdRow: View {
    let title: String
    let id: String
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: { withAnimation { isExpanded.toggle() } }) {
                HStack(spacing: 8) {
                    DashConnectDetailLine(
                        title: title, value: isExpanded ? id : DashConnectIdentifierFormatting.truncateMiddle(id),
                        isSelectable: false)
                    ChevronIcon(direction: isExpanded ? .up : .down, size: 10, color: Color.dash.secondaryText)
                        .padding(.trailing, 14)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isExpanded { AppSignCopyButton(text: id) }
        }
    }
}

/// Copies the whole of a value that is shown shortened.
struct AppSignCopyButton: View {
    let text: String
    @State private var isCopied = false

    var body: some View {
        DashUIKit.DashButton(
            text: isCopied ? String(localized: "Copied", comment: "") : String(localized: "Copy", comment: ""),
            size: .small, style: .plainBlue,
            action: {
                UIPasteboard.general.string = text
                isCopied = true
            })
            .padding(.horizontal, 4)
    }
}

// MARK: - Another identity

/// A request for an identity that is not in this wallet, which has one of its
/// own: the user signs in to the app with that one.
struct AppSignNotInWalletView: View {
    let request: AppSignViewModel.NotInWallet
    /// Where the return leads; `nil` for a scanned request.
    let returnHost: String?
    let note: String?
    let onReturn: () -> Void
    let onClose: () -> Void

    var body: some View {
        DashUIKit.BottomSheet(
            showBackButton: .constant(false), onClose: onClose, background: Color.dash.secondaryBackground
        ) {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 30) {
                        AppSignIconTile(systemName: "exclamationmark.triangle.fill", color: Color.dash.yellow, size: 68)
                            .padding(.leading, 14)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(String(
                                localized: "This request is for another identity",
                                comment: "DashConnect sign: the identity that has to sign is not in this wallet"))
                                .dashFont(.title1)
                                .accessibilityAddTraits(.isHeader)
                            Text(Self.emphasized(text))
                                .dashFont(.subhead)
                        }
                        .foregroundColor(Color.dash.primaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                }
                .scrollBounceBehavior(.basedOnSize)
                VStack(spacing: 10) {
                    DashConnectInlineErrorToast(message: note)
                    if let returnHost {
                        DashUIKit.DashButton(
                            text: String(
                                localized: "Return to \(returnHost)",
                                comment: "DashConnect › Sign a request: button that opens the app or website the request came from. %@ = a website, e.g. yap.pr"),
                            fillsWidth: true, size: .large, style: .filledBlue, action: onReturn)
                        DashUIKit.DashButton(
                            text: String(localized: "Stay in wallet", comment: "DashConnect sign: do not return to the app"),
                            fillsWidth: true, size: .large, style: .tintedGray, action: onClose)
                    } else {
                        DashUIKit.DashButton(
                            text: String(localized: "Close", comment: ""),
                            fillsWidth: true, size: .large, style: .tintedGray, action: onClose)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 20)
            }
        }
    }

    var text: String {
        let (requested, active) = (Self.bold(request.requested), Self.bold(request.active))
        guard let host = request.host else {
            return String(
                localized: "The app requested a signature from \(requested), but this wallet uses \(active). Sign in to the app as \(active) and try again.",
                comment: "DashConnect › Sign a request: message when the identity asked for is not in this wallet. In order: %@ = the identity asked for, %@ = the wallet's identity, %@ = the wallet's identity again")
        }
        return String(
            localized: "\(host) requested a signature from \(requested), but this wallet uses \(active). Sign in to \(host) as \(active) and try again.",
            comment: "DashConnect › Sign a request: message when the identity asked for is not in this wallet. In order: %@ = a website, %@ = the identity asked for, %@ = the wallet's identity, %@ = the website again, %@ = the wallet's identity again")
    }

    /// Around a name that is shown bold. Not Markdown: a website or a name that
    /// reads as a link must not become one. No name holds it, since
    /// `AppSignText.escaped` writes private characters out.
    private static let mark: Character = "\u{E000}"

    private static func bold(_ name: String) -> String { "\(mark)\(name)\(mark)" }

    static func emphasized(_ text: String) -> AttributedString {
        text.split(separator: mark, omittingEmptySubsequences: false).enumerated().reduce(into: AttributedString()) { shown, part in
            var run = AttributedString(String(part.element))
            if part.offset % 2 == 1 { run.inlinePresentationIntent = .stronglyEmphasized }
            shown += run
        }
    }
}
