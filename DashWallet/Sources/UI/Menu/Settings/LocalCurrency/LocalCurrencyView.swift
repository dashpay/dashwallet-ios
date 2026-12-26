//
//  Created by Roman Chornyi
//  Copyright © 2024 Dash Core Group. All rights reserved.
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

// MARK: - LocalCurrencyView

struct LocalCurrencyView: View {
    /// The bar's leading control: back when pushed (Settings), close when
    /// presented modally (amount screens, the Home shortcut). `nil` inside a
    /// `BottomSheet`, which draws its own chrome: only the title is shown.
    enum LeadingAction {
        case back(() -> Void)
        case close(() -> Void)
    }

    @StateObject private var viewModel: LocalCurrencyViewModel

    @State private var scrollViewOffcet: CGFloat = 0

    var onSelect: (String) -> Void
    var leadingAction: LeadingAction?

    init(
        currencyCode: String? = nil,
        changesAppCurrency: Bool = true,
        leadingAction: LeadingAction? = nil,
        onSelect: @escaping (String) -> Void
    ) {
        self._viewModel = StateObject(wrappedValue: LocalCurrencyViewModel(
            currencyCode: currencyCode,
            changesAppCurrency: changesAppCurrency))
        self.onSelect = onSelect
        self.leadingAction = leadingAction
    }

    var body: some View {
        ZStack(alignment: .top) {
            background

            LocalCurrencyScrollContentView(
                onScrollChanged: { offset in
                    scrollViewOffcet = min(offset.y, 0)
                },
                filteredItems: viewModel.filteredItems,
                selectedCurrencyCode: viewModel.selectedCurrencyCode,
                searchQuery: viewModel.searchQuery,
                select: viewModel.select(currencyCode:),
                onSelect: onSelect
            )
            .padding(.horizontal, 20)
            // The header is a top inset, so the list starts right under the
            // search bar and scrolls beneath it. A measured spacer sometimes
            // took the header's height with the status bar in it and left a
            // gap that tall above the list.
            .safeAreaInset(edge: .top, spacing: 0) {
                LocalCurrencyTopOverlayView(
                    scrollOffset: scrollViewOffcet,
                    leadingAction: leadingAction,
                    searchQuery: $viewModel.searchQuery
                )
            }
        }
    }

    /// Runs under the home indicator too; stopping at the safe area let the
    /// host controller's lighter background show as a band at the bottom.
    private var background: some View {
        Color.dash.primaryBackground
            .ignoresSafeArea()
    }
}

// MARK: - Modal presentation

/// `LocalCurrencyView` presented modally (the amount screens, the Home
/// shortcut): a close circle, and picking a currency hands it to `onSelect`
/// and dismisses.
final class LocalCurrencyModalController: UIHostingController<LocalCurrencyView> {
    init(currencyCode: String?, changesAppCurrency: Bool, onSelect: @escaping (String) -> Void) {
        super.init(rootView: LocalCurrencyView(leadingAction: .close {}, onSelect: { _ in }))
        rootView = LocalCurrencyView(
            currencyCode: currencyCode,
            changesAppCurrency: changesAppCurrency,
            leadingAction: .close { [weak self] in self?.dismiss(animated: true) },
            onSelect: { [weak self] code in
                onSelect(code)
                self?.dismiss(animated: true)
            })
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private struct LocalCurrencyScrollContentView: View {
    private enum Layout {
        static let containerCornerRadius: CGFloat = 20
        static let noResultsMinHeight: CGFloat = 150
    }

    private static let topID = "LocalCurrencyScrollContentView.top"
    /// Rows that fit on the smallest supported screen under the search bar.
    private static let rowsShownAtTop = 6

    let onScrollChanged: (CGPoint) -> Void
    var filteredItems: [CurrencyItem]
    var selectedCurrencyCode: String
    var searchQuery: String
    var select: (String) -> Void
    var onSelect: (String) -> Void

    private var trimmedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var shouldShowNoResults: Bool {
        filteredItems.isEmpty && !trimmedSearchQuery.isEmpty
    }

    private var noResultsText: String {
        String(localized: "No matches for \"\(trimmedSearchQuery)\"", comment: "Settings › Local Currency: shown when the search finds no currency. %@ = the text the user typed.")
    }

    @ViewBuilder private var noResultsView: some View {
        VStack {
            Text(noResultsText)
                .font(.footnote)
                .foregroundColor(Color.dash.secondaryText)
        }
        .frame(maxWidth: .infinity, minHeight: Layout.noResultsMinHeight, alignment: .center)
        .background(
            RoundedRectangle(cornerRadius: Layout.containerCornerRadius)
                .fill(Color.dash.secondaryBackground)
        )
    }

    @ViewBuilder private var currencyContent: some View {
        if shouldShowNoResults {
            noResultsView
        } else {
            LazyVStack(spacing: 2) {
                ForEach(filteredItems) { item in
                    let isSelected = item.code == selectedCurrencyCode
                    Button {
                        select(item.code)
                        onSelect(item.code)
                    } label: {
                        LocalCurrencyCellView(
                            item: item,
                            isSelected: isSelected,
                            searchQuery: searchQuery
                        )
                    }
                    .buttonStyle(.plain)
                    // One VoiceOver element per row, read as "US Dollar, USD",
                    // its price, and whether it is the current currency.
                    .accessibilityElement(children: .ignore)
                    // Name and code come from the rates data, not app copy.
                    .accessibilityLabel(Text(verbatim: "\(item.name), \(item.code)"))
                    .accessibilityValue(Text(item.priceString ?? ""))
                    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                    .id(item.code)
                }
            }
            .padding(filteredItems.isEmpty ? 0 : 6)
            .background(
                RoundedRectangle(cornerRadius: Layout.containerCornerRadius)
                    .fill(Color.dash.secondaryBackground)
            )
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollViewWithOnScrollChanged(.vertical, showsIndicators: false) {
                VStack {
                    // Anchor for scrolling back to the top on a new search.
                    Color.clear
                        .frame(height: 0)
                        .id(Self.topID)

                    // Currency list
                    currencyContent
                }
            } onScrollChanged: { offset in
                onScrollChanged(offset)
            }
            .onAppear {
                // Open on the current currency, as the list is ~160 rows long.
                // A currency in the first rows is already on screen: centring
                // it overshot the top of the lazy list and left an empty band
                // above the first row, so the list stays at the top then.
                guard let index = filteredItems.firstIndex(where: { $0.code == selectedCurrencyCode }),
                      index >= Self.rowsShownAtTop
                else { return }
                // Deferred a runloop so the rows exist before scrolling to one.
                DispatchQueue.main.async {
                    proxy.scrollTo(selectedCurrencyCode, anchor: .center)
                }
            }
            .onChange(of: searchQuery) { _ in
                // Results start at the top; left scrolled down to the
                // selected currency they would sit out of view.
                proxy.scrollTo(Self.topID, anchor: .top)
            }
        }
    }
}

private struct LocalCurrencyTopOverlayView: View {
    let scrollOffset: CGFloat
    let leadingAction: LocalCurrencyView.LeadingAction?
    @Binding var searchQuery: String

    var body: some View {
        VStack {
            header

            // Pinned, not hidden on scroll: the list opens scrolled to the
            // selected currency, and search must be there from the start.
            DashUIKit.SearchBar(text: $searchQuery)
                .padding(.horizontal, 20)
        }
        .padding(.bottom, 6)
        .background(toolbarBackground)
        .animation(.easeInOut(duration: 0.2), value: scrollOffset)
    }

    @ViewBuilder
    private var header: some View {
        switch leadingAction {
        case .back(let action):
            DashUIKit.NavigationBar(
                leading: { DashUIKit.NavigationBarElement.back.button(action: action) },
                central: { title })
        case .close(let action):
            DashUIKit.NavigationBar(
                leading: { DashUIKit.NavigationBarElement.close.button(action: action) },
                central: { title })
        case nil:
            title
        }
    }

    private var title: some View {
        Text(String(localized: "Local Currency", comment: "Settings › Local Currency: screen title; the screen chooses the money such as USD or EUR used to show values."))
            .font(.system(.subheadline, weight: .medium))
            .foregroundColor(.dash.primaryText)
    }

    @ViewBuilder private var toolbarBackground: some View {
        ZStack(alignment: .bottom) {
            Rectangle()
                .fill(.clear)
                .background(Color.dash.primaryBackground)
                .ignoresSafeArea()

            Divider()
                .background(Color.dash.gray400Alpha13)
                .opacity(scrollOffset < -20 ? 1 : 0)
        }
    }
}

// MARK: - Preview

#if DEBUG
fileprivate extension LocalCurrencyView {
    init(
        viewModel: LocalCurrencyViewModel,
        leadingAction: LeadingAction?,
        onSelect: @escaping (String) -> Void
    ) {
        self._viewModel = StateObject(wrappedValue: viewModel)
        self.onSelect = onSelect
        self.leadingAction = leadingAction
    }
}

fileprivate extension LocalCurrencyViewModel {
    convenience init(items: [CurrencyItem], selectedCode: String) {
        self.init(allItems: items, selectedCurrencyCode: selectedCode)
    }
}

#Preview {
    LocalCurrencyView(
        viewModel: LocalCurrencyViewModel(
            items: [
                CurrencyItem(
                    code: "USD",
                    name: "US Dollar",
                    flagName: "united states",
                    priceString: "42.50"
                ),
                CurrencyItem(
                    code: "EUR",
                    name: "Euro",
                    flagName: "european union",
                    priceString: "39.20"
                ),
                CurrencyItem(
                    code: "GBP",
                    name: "British Pound",
                    flagName: "united kingdom",
                    priceString: "33.80"
                ),
                CurrencyItem(
                    code: "JPY",
                    name: "Japanese Yen",
                    flagName: "japan",
                    priceString: "6380.00"
                ),
                CurrencyItem(
                    code: "UAH",
                    name: "Ukrainian Hryvnia",
                    flagName: "ukraine",
                    priceString: "1750.00"
                ),
                CurrencyItem(
                    code: "PLN",
                    name: "Polish Zloty",
                    flagName: "poland",
                    priceString: "168.00"
                ),
                CurrencyItem(
                    code: "CHF",
                    name: "Swiss Franc",
                    flagName: "switzerland",
                    priceString: "37.10"
                )
            ],
            selectedCode: "USD"
        ),
        leadingAction: .back {},
        onSelect: { _ in }
    )
}
#endif
