import DashUIKit
import SwiftUI

/// Multi-select transaction filter: one checkbox per category plus an "Only"
/// shortcut per row, applied live through the binding (the sheet stays open
/// while toggling). The "All" row checks every box; a fully checked selection
/// means "show everything", including transactions that fit no category
/// (internal transfers, CoinJoin mixing groups). The Rewards and Masternode
/// rows are offered only when the wallet has ever had a masternode/mining
/// reward or a masternode special transaction, respectively.
struct TransactionFilterDialog: View {
    @Binding var selectedFilters: Set<TransactionFilterCategory>
    let showRewards: Bool
    let showMasternode: Bool

    /// Sheet detent height for the current row count (options + the All row),
    /// matching the BottomSheet's title + row + padding metrics.
    static func height(showRewards: Bool, showMasternode: Bool) -> CGFloat {
        let rows = 6 + (showRewards ? 1 : 0) + (showMasternode ? 1 : 0)
        return CGFloat(134 + rows * 54)
    }

    private var filterOptions: [FilterOption] {
        var options = [
            FilterOption(category: .sent, title: String(localized: "Sent",
                comment: "Transaction list, filters and Apple Watch: type of a transaction that sent Dash from this wallet. Past participle."), icon: .custom("tx.item.sent.icon")),
            FilterOption(category: .received, title: String(localized: "Received",
                comment: "Home › Filter transactions sheet: option that shows received payments. Adjective, a payment that was received."), icon: .custom("tx.item.received.icon"))
        ]
        if showRewards {
            options.append(FilterOption(category: .rewards, title: String(localized: "Rewards",
                comment: "Home › Filter transactions sheet: option that shows masternode reward payments. Noun, plural."), icon: .system("trophy")))
        }
        if showMasternode {
            options.append(FilterOption(category: .masternode, title: String(localized: "Masternode",
                comment: "Home › transaction filter: option that shows only masternode transactions. A noun used as a category."), icon: .system("server.rack")))
        }
        options.append(contentsOf: [
            FilterOption(category: .giftCard, title: String(localized: "Gift card",
                comment: "Home › Filter transactions sheet: option that shows gift card purchases made with DashSpend. Noun."), icon: .custom("image.dashspend.giftcard")),
            FilterOption(category: .shieldedSent, title: String(localized: "Shielded sent",
                comment: "Home › Filter transactions sheet: option that shows payments sent from the private Shielded balance."), icon: .system("shield.fill")),
            FilterOption(category: .shieldedReceived, title: String(localized: "Shielded received",
                comment: "Home › Filter transactions sheet: option that shows payments received into the private Shielded balance."), icon: .system("shield"))
        ])
        return options
    }

    private var offeredCategories: Set<TransactionFilterCategory> {
        Set(filterOptions.map { $0.category })
    }

    private var allChecked: Bool {
        selectedFilters.isSuperset(of: offeredCategories)
    }

    var body: some View {
        DashUIKit.BottomSheet(
            title: String(localized: "Filter transactions", comment: "Home: title of the sheet where the user picks which kinds of transactions the list shows."),
            showBackButton: .constant(false)
        ) {
            VStack(spacing: 4) {
                FilterCheckboxRow(
                    title: String(localized: "All", comment: "Home › Filter transactions sheet: option, show every transaction. Keep it short."),
                    icon: .custom("image.filter.options"),
                    isChecked: allChecked,
                    onToggle: {
                        selectedFilters = Set(TransactionFilterCategory.allCases)
                    }
                )

                ForEach(filterOptions) { option in
                    FilterCheckboxRow(
                        title: option.title,
                        icon: option.icon,
                        isChecked: selectedFilters.contains(option.category),
                        onOnly: {
                            selectedFilters = [option.category]
                        },
                        onToggle: {
                            toggle(option.category)
                        }
                    )
                }
            }
            .padding(.vertical, 6)
            .background(Color.dash.secondaryBackground)
            .clipShape(RoundedShape(corners: .allCorners, radii: 12))
            .padding(.horizontal, 20)
            .padding(.top, 25)
        }
        .background(Color.dash.primaryBackground)
    }

    private func toggle(_ category: TransactionFilterCategory) {
        var selection = selectedFilters
        if selection.contains(category) {
            selection.remove(category)
            // Never allow an empty filter — the last checked box stays checked.
            if selection.intersection(offeredCategories).isEmpty {
                return
            }
        } else {
            selection.insert(category)
        }
        selectedFilters = selection
    }
}

private struct FilterCheckboxRow: View {
    let title: String
    let icon: IconName
    let isChecked: Bool
    var onOnly: (() -> Void)? = nil
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 16) {
                Icon(name: icon)
                    .frame(width: 30, height: 30)

                Text(title)
                    .font(.subhead)
                    .fontWeight(.medium)
                    .foregroundColor(.dash.primaryText)

                Spacer()

                if let onOnly = onOnly {
                    Button(action: onOnly) {
                        Text(String(localized: "Only",
                            comment: "Home › Filter transactions sheet: small button next to an option that selects only that option. Adverb, keep it short."))
                            .font(.subhead)
                            .fontWeight(.medium)
                            .foregroundColor(.dash.blue)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainButtonStyle())
                }

                Image(isChecked ? "icon_checkbox_square_checked" : "icon_checkbox_square")
                    .resizable()
                    .frame(width: 24, height: 24)
            }
            .padding(.horizontal, 16)
            .contentShape(Rectangle())
            .frame(minHeight: 54)
        }
        .buttonStyle(PlainButtonStyle())
    }
}

private struct FilterOption: Identifiable {
    let category: TransactionFilterCategory
    let title: String
    let icon: IconName

    var id: TransactionFilterCategory { category }
}
