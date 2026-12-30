//
//  Created by Roman Chornyi
//  Copyright © 2025 Dash Core Group. All rights reserved.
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

/// The panel's cart rule: per-row add limits and the warning under the list.
struct DashSpendCartLimits {
    let quantities: [Decimal: Int]
    let inventoryLimits: [Decimal: Int]
    /// The most cards the whole cart may hold; nil = no cap.
    let totalCap: Int?

    var capReached: Bool {
        guard let totalCap else { return false }
        return quantities.values.reduce(0, +) >= totalCap
    }

    /// The most cards the row of `denomination` may hold; nil = no limit. Once the cap is reached no row can grow:
    /// its limit is what it holds now.
    func addLimit(for denomination: Decimal) -> Int? {
        capReached ? (quantities[denomination] ?? 0) : inventoryLimits[denomination]
    }

    /// «One card per order» when the cap is reached; without a cap, the stock message for a row at its stock; else nil.
    var warning: String? {
        if totalCap != nil {
            return capReached ? String(localized: "One card per order",
                comment: "DashSpend › Buy gift card screen: note under the list when the merchant sells only one card per order and that card is chosen.") : nil
        }
        for (denomination, count) in quantities where count > 0 {
            if let limit = inventoryLimits[denomination], count >= limit {
                return String(localized: "Merchant has only \(limit) cards available",
                    comment: "DashSpend › Buy gift card screen: warning when the user picks more cards than the store has. %lld = the number of cards left.")
            }
        }
        return nil
    }
}

struct DashSpendMultiplePanel: View {
    let denominations: [Decimal]
    let iconName: String
    @Binding var quantities: [Decimal: Int]
    let actionEnabled: Bool
    let inProgress: Bool
    let error: (any Error)?
    let showCost: Bool
    let costMessage: String
    let inventoryLimits: [Decimal: Int]
    var totalCap: Int?
    /// The amount being paid stays on screen until the purchase is over: the list only scrolls.
    var isListLocked = false
    /// A card value as the card's currency writes it; `nil` writes it in US dollars.
    var cardValueLabel: ((Decimal) -> String)? = nil
    /// Loads the merchant again; set when the error on screen is one a new load may clear.
    var onRetry: (() -> Void)? = nil
    let onContinue: () -> Void
    let onReset: () -> Void

    /// The list's natural height: it takes no more than this, and scrolls when the panel has less.
    @State private var listHeight: CGFloat = 0
    @State private var warningHeight: CGFloat = 0

    /// How far the warning hangs below the list, and the card's inner padding.
    private static let warningOverhang: CGFloat = 20
    private static let cardPadding: CGFloat = 20

    /// Extra scroll room, so the last row and Reset can be scrolled clear of a warning in large type.
    private var warningInset: CGFloat {
        inventoryWarning == nil ? 0 : max(0, warningHeight - Self.warningOverhang - Self.cardPadding)
    }

    private var limits: DashSpendCartLimits {
        DashSpendCartLimits(quantities: quantities, inventoryLimits: inventoryLimits, totalCap: totalCap)
    }

    private var inventoryWarning: String? { limits.warning }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                ScrollView {
                    DenominationCard(
                        denominations: denominations,
                        iconName: iconName,
                        cardValueLabel: cardValueLabel,
                        // A VoiceOver action may still reach a disabled stepper; it changes nothing then.
                        quantities: isListLocked ? .constant(quantities) : $quantities,
                        totalCap: totalCap,
                        inventoryLimits: inventoryLimits,
                        onReset: onReset
                    )
                    .disabled(isListLocked)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                .contentMargins(.bottom, warningInset, for: .scrollContent)
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: listHeight)
                .background(Color.dash.secondaryBackground)
                .cornerRadius(20)

                if let warning = inventoryWarning {
                    Text(warning)
                        .font(.caption)
                        .foregroundColor(Color.dash.whiteText)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.dash.black1000Alpha70)
                        .cornerRadius(10)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { warningHeight = $0 }
                        .offset(y: Self.warningOverhang)
                        .allowsHitTesting(false)
                }
            }
            // Room for the warning, which hangs below the list.
            .padding(.bottom, 24)
            .frame(maxHeight: .infinity, alignment: .top)

            VStack(spacing: 16) {
                if let error = error {
                    Text(error.localizedDescription)
                        .font(.caption)
                        .foregroundColor(DashSpendErrorCaption.color(for: error))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 4)

                    if let onRetry {
                        DashSpendRetryButton(action: onRetry)
                    }
                } else if showCost {
                    Text(costMessage)
                        .font(.subhead)
                        .foregroundColor(Color.dash.primaryText)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 4)
                }

                DashButton(
                    text: String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
                    isEnabled: actionEnabled,
                    isLoading: inProgress,
                    action: onContinue
                )
                .padding(.horizontal, 40)
            }
        }
        .padding(.horizontal, 20)
    }
}

private struct DenominationCard: View {
    let denominations: [Decimal]
    let iconName: String
    let cardValueLabel: ((Decimal) -> String)?
    @Binding var quantities: [Decimal: Int]
    let totalCap: Int?
    let inventoryLimits: [Decimal: Int]
    let onReset: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            ForEach(denominations, id: \.self) { denomination in
                DashSpendDenominationRow(
                    denomination: denomination,
                    iconName: iconName,
                    count: Binding(
                        get: { quantities[denomination] ?? 0 },
                        set: { newValue in
                            if newValue > 0 {
                                quantities[denomination] = newValue
                            } else {
                                quantities.removeValue(forKey: denomination)
                            }
                        }
                    ),
                    inventoryLimit: DashSpendCartLimits(quantities: quantities, inventoryLimits: inventoryLimits,
                                                        totalCap: totalCap).addLimit(for: denomination),
                    label: cardValueLabel?(denomination)
                )
            }

            if !quantities.isEmpty {
                HStack {
                    Spacer()
                    DashButton(
                        text: String(localized: "Reset",
                            comment: "DashSpend › Buy gift card screen: small button, a verb: clear the chosen quantities of gift cards. Keep it short."),
                        size: .extraSmall,
                        action: onReset
                    )
                    .overrideForegroundColor(.dash.primaryText)
                    .overrideBackgroundColor(.dash.gray300Alpha10)
                    .frame(maxWidth: 126, alignment: .trailing)
                }
            }
        }
        .padding(20)
    }
}

#Preview("Default") {
    DashSpendMultiplePanelPreview(denominations: [5, 10, 50, 100], inventoryLimits: [50: 3])
}

#Preview("Fixed, sold-out row") {
    DashSpendMultiplePanelPreview(denominations: [10, 25, 50, 100], inventoryLimits: [50: 0], totalCap: 1)
}

#Preview("Fixed, one card, cap reached") {
    DashSpendMultiplePanelPreview(
        denominations: [10, 25, 50, 100], inventoryLimits: [50: 0], totalCap: 1, initial: [25: 1]
    )
}

#Preview("Fixed, long list") {
    DashSpendMultiplePanelPreview(
        denominations: [5, 10, 15, 20, 25, 30, 40, 50, 75, 100, 150, 200, 250, 500], inventoryLimits: [50: 0],
        totalCap: 1, initial: [25: 1]
    )
}

#Preview("Locked while paying") {
    DashSpendMultiplePanelPreview(
        denominations: [10, 25, 50, 100], inventoryLimits: [50: 0], totalCap: 1, initial: [25: 1], isListLocked: true
    )
}

#Preview("CTX, no cap") {
    DashSpendMultiplePanelPreview(denominations: [5, 10, 25], inventoryLimits: [:], initial: [10: 2])
}

private struct DashSpendMultiplePanelPreview: View {
    let denominations: [Decimal]
    let inventoryLimits: [Decimal: Int]
    var totalCap: Int?
    var isListLocked = false
    @State private var quantities: [Decimal: Int]

    init(
        denominations: [Decimal],
        inventoryLimits: [Decimal: Int],
        totalCap: Int? = nil,
        initial: [Decimal: Int] = [:],
        isListLocked: Bool = false
    ) {
        self.denominations = denominations
        self.inventoryLimits = inventoryLimits
        self.totalCap = totalCap
        self.isListLocked = isListLocked
        _quantities = State(initialValue: initial)
    }

    var body: some View {
        ZStack {
            Color.dash.primaryBackground.ignoresSafeArea()

            DashSpendMultiplePanel(
                denominations: denominations,
                iconName: GiftCardProvider.cardsRelay.denominationIconName,
                quantities: $quantities,
                actionEnabled: !quantities.isEmpty,
                inProgress: false,
                error: nil,
                showCost: !quantities.isEmpty,
                costMessage: "You are buying a $25 gift card for $23.75 (5% discount)",
                inventoryLimits: inventoryLimits,
                totalCap: totalCap,
                isListLocked: isListLocked,
                onContinue: {},
                onReset: { quantities.removeAll() }
            )
        }
    }
}
