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

struct DashSpendDenominationRow: View {
    let denomination: Decimal
    let iconName: String
    @Binding var count: Int
    var inventoryLimit: Int? = nil
    /// The card value as the card's currency writes it; `nil` writes `denomination` in US dollars.
    var label: String? = nil

    /// The icons differ in shape (square, 2:1, wide); one width keeps every provider's amounts in the same column.
    private static let iconWidth: CGFloat = 52

    private let fiatFormatter: NumberFormatter = {
        let formatter = NumberFormatter.fiatFormatter(currencyCode: kDefaultCurrencyCode)
        formatter.minimumFractionDigits = 0
        return formatter
    }()

    var body: some View {
        HStack {
            HStack(spacing: 12) {
                Icon(name: .custom(iconName, maxHeight: 26))
                    .frame(width: Self.iconWidth, alignment: .leading)
                    .accessibilityHidden(true)

                Text(label ?? fiatFormatter.string(from: NSDecimalNumber(decimal: denomination)) ?? "")
                    .font(.headline)
                    .fontWeight(.semibold)
                    .foregroundColor(.dash.primaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            DashStepper(count: $count, maxCount: inventoryLimit)
        }
    }
}

private func denominationRowPreview(_ rows: [(Decimal, String)]) -> some View {
    VStack(spacing: 10) {
        ForEach(rows, id: \.0) { DashSpendDenominationRowPreview(denomination: $0.0, iconName: $0.1) }
    }
    .padding(20)
    .background(Color.dash.secondaryBackground)
    .cornerRadius(20)
    .padding(20)
}

#Preview("CardsRelay") {
    denominationRowPreview([(10, "icon-gift_card-cardsrelay"), (25, "icon-gift_card-cardsrelay"), (100, "icon-gift_card-cardsrelay")])
}

#Preview("CTX") {
    denominationRowPreview([(10, "ctx.logo"), (25, "ctx.logo"), (100, "ctx.logo")])
}

#Preview("PiggyCards") {
    denominationRowPreview([(10, "icon-gift_card-piggy_cards"), (25, "icon-gift_card-piggy_cards"), (100, "icon-gift_card-piggy_cards")])
}

private struct DashSpendDenominationRowPreview: View {
    let denomination: Decimal
    let iconName: String
    @State private var count = 0

    var body: some View {
        DashSpendDenominationRow(
            denomination: denomination,
            iconName: iconName,
            count: $count
        )
    }
}
