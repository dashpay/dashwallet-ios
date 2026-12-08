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

import SwiftUI
import DashUIKit

/// Everything the screen needs to draw one endpoint — the single source of
/// truth behind every `ConverterCard` row and both endpoint picker sheets.
///
/// One icon and one balance, because every consumer is now a design-system
/// component: `MenuItem` and `ConverterCard` both draw a flat 30pt catalog
/// asset and format the duffs themselves. The second pair of fields existed
/// for `TransferSourceRow`, which drew an SF Symbol in a tinted circle and
/// took a preformatted string; nothing in this flow uses that row any more.
///
/// `@MainActor` because every balance it reads is main-actor state on the
/// view model.
@MainActor
struct TransferEndpointDisplay {
    let icon: DashIconSource
    let title: String
    /// Duffs — every consumer formats the amount itself.
    let dashBalance: Int64?

    static func network(
        _ network: ChainNetwork,
        in viewModel: InternalTransferViewModel
    ) -> TransferEndpointDisplay {
        switch network {
        case .core:
            return .init(
                icon: DashIcon.Menu.dashLogoSquare.source,
                title: network.balanceName,
                dashBalance: Int64(viewModel.coreBalanceDuffs))
        case .platform:
            // Platform and Shielded are held in credits — 1000 per duff.
            return .init(
                icon: DashIcon.Features.platform.source,
                title: network.balanceName,
                dashBalance: Int64(viewModel.platformCredits / 1000))
        case .shielded:
            return .init(
                icon: DashIcon.Features.shield.source,
                title: network.balanceName,
                // A held balance shows no amount, the one read before included (AC-17).
                dashBalance: viewModel.isShieldedHeld
                    ? nil : viewModel.shieldedBalanceState.credits.map { Int64($0 / 1000) })
        }
    }

    /// Identity Shielded with the store's balance once it is read; no balance while it is syncing, unknown or held
    /// after a transfer (a transfer's source: only a spendable balance, as Shielded's row while held).
    static func identityShielded(in viewModel: InternalTransferViewModel) -> TransferEndpointDisplay {
        let credits: UInt64?
        switch viewModel.identityShieldedState {
        case .available(let read): credits = read
        case .noIdentity, .syncing, .unknown, .held: credits = nil
        }
        return .init(
            icon: DashIcon.Features.shield.source,
            title: String(localized: "Identity Shielded", comment: "The identity's own shielded balance"),
            dashBalance: credits.map { Int64($0 / 1000) })
    }

    static func identity(in viewModel: InternalTransferViewModel) -> TransferEndpointDisplay {
        .init(
            icon: DashIcon.Features.identity.source,
            title: InternalTransferViewModel.identityBalanceName,
            dashBalance: Int64(viewModel.identityBalanceCredits / 1000))
    }
}

struct TransferSourceRow: View {
    let iconSystemName: String
    let caption: String
    let title: String
    let balanceTrailing: AnyView
    let selected: Bool
    /// False renders a fixed (non-picker) endpoint card: no radio circle
    /// and no selection border.
    var showsRadio: Bool = true
    /// With `showsRadio` false: true renders a tappable collapsed selector
    /// (chevron trailing, expands a picker on tap) instead of a fixed card.
    var showsChevron: Bool = false
    var action: () -> Void

    /// Trailing balance amount + Dash currency glyph, the standard trailing
    /// content for these rows.
    static func dashBalanceTrailing(_ formatted: String) -> AnyView {
        AnyView(
            HStack(spacing: 2) {
                Text(formatted)
                    .scaledSystemFont(size: 14, weight: .semibold, relativeTo: .subheadline)
                    .foregroundColor(.dash.primaryText)
                Image("icon_dash_currency")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 14, height: 14)
            })
    }

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: iconSystemName)
                    .scaledSystemFont(size: 18, weight: .semibold, relativeTo: .body)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // drawn inside a fixed-size badge
                    .foregroundColor(.blue)
                    .frame(width: 36, height: 36)
                    .background(Color.dash.blue.opacity(0.08))
                    .clipShape(Circle())

                VStack(alignment: .leading, spacing: 2) {
                    Text(caption)
                        .scaledSystemFont(size: 11, relativeTo: .caption2)
                        .foregroundColor(Color.dash.secondaryText)
                    Text(title)
                        .scaledSystemFont(size: 15, weight: .semibold, relativeTo: .subheadline)
                        .foregroundColor(.dash.primaryText)
                    // At accessibility text sizes there is no room for the
                    // balance beside the title; it moves under it instead.
                    if dynamicTypeSize.isAccessibilitySize {
                        balanceTrailing
                    }
                }

                Spacer()

                if !dynamicTypeSize.isAccessibilitySize {
                    balanceTrailing
                }

                if showsRadio {
                    radioIndicator
                } else if showsChevron {
                    Image(systemName: "chevron.down")
                        .scaledSystemFont(size: 13, weight: .semibold, relativeTo: .footnote)
                        .foregroundColor(Color.dash.secondaryText)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Color.dash.secondaryBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(showsRadio && selected ? Color.dash.blue : Color.clear,
                            lineWidth: showsRadio && selected ? 1.5 : 0))
            .cornerRadius(12)
        }
        .buttonStyle(.plain)
        .disabled(!showsRadio && !showsChevron)
    }

    private var radioIndicator: some View {
        ZStack {
            Circle()
                .stroke(selected ? Color.dash.blue : Color.dash.gray300.opacity(0.6), lineWidth: 1.5)
                .frame(width: 18, height: 18)
            if selected {
                Circle()
                    .fill(Color.dash.blue)
                    .frame(width: 10, height: 10)
            }
        }
    }
}

#if DEBUG

/// One row per trailing treatment, on the background the screen actually puts
/// them on — the selection border only reads correctly against it.
private func sourceRowGallery(
    balance: String = "2.45",
    title: String = "Transparent"
) -> some View {
    VStack(spacing: 8) {
        TransferSourceRow(
            iconSystemName: "d.circle.fill",
            caption: "From",
            title: title,
            balanceTrailing: TransferSourceRow.dashBalanceTrailing(balance),
            selected: true,
            action: {})

        TransferSourceRow(
            iconSystemName: "creditcard.fill",
            caption: "From",
            title: "Platform",
            balanceTrailing: TransferSourceRow.dashBalanceTrailing("1.2"),
            selected: false,
            action: {})

        TransferSourceRow(
            iconSystemName: "shield.fill",
            caption: "To",
            title: "Shielded",
            balanceTrailing: TransferSourceRow.dashBalanceTrailing("0.785"),
            selected: false,
            showsRadio: false,
            action: {})

        TransferSourceRow(
            iconSystemName: "d.circle.fill",
            caption: "From",
            title: title,
            balanceTrailing: TransferSourceRow.dashBalanceTrailing(balance),
            selected: false,
            showsRadio: false,
            showsChevron: true,
            action: {})
    }
    .padding(20)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(Color.dash.primaryBackground)
}

@available(iOS 17, *)
#Preview("Variants") {
    sourceRowGallery()
}

@available(iOS 17, *)
#Preview("Dark") {
    sourceRowGallery()
        .preferredColorScheme(.dark)
}

/// A 5-fraction-digit balance next to a long balance name is the widest the
/// row ever gets — the title must shrink or truncate before the amount does.
@available(iOS 17, *)
#Preview("Widest content") {
    sourceRowGallery(balance: "123.45678", title: "Transparent balance")
}

/// The caption/title column stacks at accessibility sizes; the balance and the
/// radio must stay on the same line as the icon.
@available(iOS 17, *)
#Preview("Large type") {
    sourceRowGallery()
        .environment(\.dynamicTypeSize, .accessibility1)
}

#endif
