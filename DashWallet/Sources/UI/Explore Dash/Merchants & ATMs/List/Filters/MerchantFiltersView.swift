//
//  Created by Andrei Ashikhmin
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

import DashUIKit
import SwiftUI

struct MerchantFiltersView: View {
    @StateObject private var viewModel: MerchantFiltersViewModel
    @Environment(\.presentationMode) private var presentationMode
    @State private var showTerritories: Bool = false
    
    let onApplyFilters: (PointOfUseListFilters?) -> Void
    
    init(
        currentFilters: PointOfUseListFilters?,
        filterGroups: [PointOfUseListFiltersGroup],
        territoriesDataSource: TerritoryDataSource? = nil,
        sortOptions: [PointOfUseListFilters.SortBy] = [.name, .distance],
        currentSegment: PointOfUseListSegment? = nil,
        offeredProviders: OfferedGiftCardProviders = .current(),
        onApplyFilters: @escaping (PointOfUseListFilters?) -> Void
    ) {
        self._viewModel = StateObject(wrappedValue: MerchantFiltersViewModel(
            filters: currentFilters,
            filterGroups: filterGroups,
            territoriesDataSource: territoriesDataSource,
            sortOptions: sortOptions,
            currentSegment: currentSegment,
            offeredProviders: offeredProviders
        ))
        self.onApplyFilters = onApplyFilters
    }

    // Helper computed properties for conditional compilation
    private var shouldShowSortOptions: Bool {
        // Show sort options if there are multiple options available
        return viewModel.sortOptions.count > 1
    }

    var body: some View {
        VStack(spacing: 0) {
            DashUIKit.NavigationBar(
                leading: {
                    DashUIKit.NavigationBarElement.close.button {
                        presentationMode.wrappedValue.dismiss()
                    }
                },
                central: {
                    Text(String(localized: "Filters", comment: "Explore › Merchants and ATMs › Filters: screen title; the screen filters the list of places. A noun, plural."))
                        .dashFont(.subheadMedium)
                        .foregroundColor(.dash.primaryText)
                },
                trailing: {
                    DashUIKit.DashButton(
                        text: String(localized: "Apply",
                            comment: "Explore Dash › Merchants and ATMs › Filters: button, a verb: apply the chosen filters. Keep it short: a small bar button."),
                        isEnabled: viewModel.canApply,
                        size: .small,
                        style: .plainBlue
                    ) {
                        let filters = viewModel.buildFilters()
                        onApplyFilters(filters)
                        presentationMode.wrappedValue.dismiss()
                    }
                })

            ScrollView {
                VStack(spacing: 0) {
                    // Sort By Section - Only show if there are multipele options
                    if shouldShowSortOptions {
                        FilterSection(title: String(localized: "Sort by",
                            comment: "Explore Dash › Merchants and ATMs › Filters: title of the section with the list's sort order.")) {
                            RadioButtonRow(
                                title: String(localized: "Name", comment: "Explore Dash › Merchants › Filters › Sort by: option, a noun: sort the merchants by their name."),
                                isSelected: viewModel.sortByName
                            ) {
                                viewModel.toggleSortBy(.name)
                            }
                            
                            if viewModel.sortOptions.contains(.distance) {
                                RadioButtonRow(
                                    title: String(localized: "Distance", comment: "Explore › Where to Spend › Filters › Sort by: option, a noun: sort by distance from the user."),
                                    isSelected: viewModel.sortByDistance
                                ) {
                                    viewModel.toggleSortBy(.distance)
                                }
                            }
                                
                            if viewModel.sortOptions.contains(.discount) {
                                RadioButtonRow(
                                    title: String(localized: "Discount", comment: "Explore › Where to Spend › Filters › Sort by: option, a noun: sort by the gift card discount."),
                                    isSelected: viewModel.sortByDiscount
                                ) {
                                    viewModel.toggleSortBy(.discount)
                                }
                            }
                        }
                    }
                    
                    if viewModel.showPaymentTypes {
                        // Payment Type Section
                        FilterSection(title: String(localized: "Spending options", comment: "Explore › Where to Spend › Filters: section title, the ways to pay at a merchant.")) {
                            RadioButtonRow(
                                title: String(localized: "Dash",
                                    comment: "Explore › Merchants › Filters: option of the payment type filter, merchants that accept Dash. Name of the currency, keep as is."),
                                icon: .custom("dashCurrency"),
                                isSelected: viewModel.payWithDash,
                                style: .checkbox
                            ) {
                                viewModel.togglePaymentMethod(.dash)
                            }
                            
                            ForEach(viewModel.providerRows, id: \.option) { row in
                                RadioButtonRow(
                                    title: row.title,
                                    subtitle: row.subtitle,
                                    icon: .custom(row.iconName),
                                    isSelected: row.isChecked,
                                    style: .checkbox
                                ) {
                                    viewModel.togglePaymentMethod(row.option)
                                }
                            }
                        }
                    }
                        
                    // Gift Card Types Section - Only show if Gift Card is selected
                    if viewModel.showsGiftCardTypes {
                        FilterSection(title: String(localized: "Gift card types", comment: "Explore › Where to Spend › Filters: section title, the kinds of gift card amounts.")) {
                            RadioButtonRow(
                                title: String(localized: "Flexible amounts", comment: "Explore › Where to Spend › Filters › Gift card types: option, gift cards of any amount."),
                                isSelected: viewModel.denominationFlexible,
                                style: .checkbox
                            ) {
                                viewModel.toggleDenominationType(.flexible)
                            }
                                
                            RadioButtonRow(
                                title: String(localized: "Fixed denominated amounts",
                                    comment: "Explore › Where to Spend › Filters › Gift card types: option, gift cards of set values only (e.g. $25, $50)."),
                                isSelected: viewModel.denominationFixed,
                                style: .checkbox
                            ) {
                                viewModel.toggleDenominationType(.fixed)
                            }
                        }
                    }
                        
                    // Location Section
                    if viewModel.showTerritory {
                        FilterSection(title: String(localized: "Location",
                            comment: "Explore › Merchants filters: section title for choosing the region or state to search in. A noun.")) {
                            FilterDisclosureItem(
                                title: viewModel.selectedTerritory ?? String(localized: "Current location",
                                    comment: "Explore › Where to Spend › Filters: option to search around the user's current location instead of a chosen region."),
                                action: {
                                    showTerritories = true
                                }
                            )
                        }
                    }
                    
                    // Radius Section
                    if viewModel.showRadius {
                        FilterSection(title: String(localized: "Radius",
                            comment: "Explore › Where to Spend › Filters: section title, a noun: how far from the location to search.")) {
                            ForEach(viewModel.availableRadiusOptions) { option in
                                RadioButtonRow(
                                    title: option.displayText,
                                    isSelected: viewModel.selectedRadius == option
                                ) {
                                    viewModel.toggleRadius(option)
                                }
                            }
                        }
                    }
                    
                    // Location Service Settings
                    if viewModel.showLocationSettings && !DWLocationManager.shared.isAuthorized {
                        FilterSection(title: String(localized: "Current Location Settings",
                            comment: "Explore › Where to Spend › Filters: section title above the status of the app's location permission.")) {
                            FilterDisclosureItem(
                                title: DWLocationManager.shared.localizedStatus
                            ) {
                                if let settingsUrl = URL(string: UIApplication.openSettingsURLString) {
                                    UIApplication.shared.open(settingsUrl)
                                }
                            }
                        }
                    }
                        
                    // Reset Filters
                    FilterSection(title: nil) {
                        Button(action: {
                            viewModel.resetFilters()
                        }) {
                            Text(String(localized: "Reset Filters", comment: "Explore › Where to Spend and ATMs: button, a verb phrase: clear all chosen filters."))
                                .font(.subheadline)
                                .fontWeight(.medium)
                                .foregroundColor(viewModel.canReset ? .red : Color.dash.tertiaryText)
                                .padding()
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                        .disabled(!viewModel.canReset)
                    }
                }
                .padding(.horizontal, 20)
                .animation(.easeInOut(duration: 0.3), value: viewModel.showsGiftCardTypes)
                .animation(.easeInOut(duration: 0.3), value: viewModel.sortOptions)
            }
            
            NavigationLink(destination: TerritoryPickerView(
                selectedTerritory: viewModel.selectedTerritory,
                territoriesDataSource: viewModel.territoriesDataSource
            ) { territory in
                viewModel.selectedTerritory = territory
            }, isActive: $showTerritories) {
                EmptyView()
            }
        }
        .background(Color.dash.primaryBackground)
        .navigationBarHidden(true)
    }
}

// MARK: - Supporting Views

private struct FilterSection<Content: View>: View {
    let title: String?
    @ViewBuilder let content: () -> Content
    
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title = title {
                Text(title)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .foregroundColor(.dash.secondaryText)
                    .padding(.leading, 15)
                    .padding(.vertical, 12)
            }
            
            VStack(spacing: 0) {
                content()
            }
            .padding(.vertical, 6)
            .background(Color.dash.secondaryBackground)
            .clipShape(RoundedShape(corners: .allCorners, radii: 12))
            .padding(.bottom, 20)
        }
    }
}


private struct FilterDisclosureItem: View {
    let title: String
    let action: (() -> Void)?
    
    init(title: String, action: (() -> Void)? = nil) {
        self.title = title
        self.action = action
    }
    
    var body: some View {
        HStack {
            Text(title)
                .font(.subhead)
                .fontWeight(.medium)
                .foregroundColor(.dash.primaryText)
            
            Spacer()
            
            Image(systemName: "chevron.right")
                .foregroundColor(Color.dash.tertiaryText)
                .imageScale(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
        .contentShape(Rectangle())
        .onTapGesture {
            action?()
        }
    }
}

// MARK: - Previews

#if DEBUG
private func previewFilters(_ types: [PointOfUseListFilters.SpendingOptions]) -> PointOfUseListFilters {
    PointOfUseListFilters(sortBy: .name, merchantPaymentTypes: types, radius: .twenty, territory: nil,
                          denominationType: .both)
}

private let previewGroups: [PointOfUseListFiltersGroup] = [.paymentType, .denominationType]

#Preview("Default (testnet, all checked)") {
    MerchantFiltersView(
        currentFilters: nil,
        filterGroups: previewGroups,
        offeredProviders: OfferedGiftCardProviders(network: .testnet, piggyCardsRestricted: false)
    ) { _ in }
}

#Preview("CardsRelay only") {
    MerchantFiltersView(
        currentFilters: previewFilters([.cardsRelay]),
        filterGroups: previewGroups,
        offeredProviders: OfferedGiftCardProviders(network: .testnet, piggyCardsRestricted: false)
    ) { _ in }
}

#Preview("PiggyCards restricted") {
    MerchantFiltersView(
        currentFilters: nil,
        filterGroups: previewGroups,
        offeredProviders: OfferedGiftCardProviders(network: .testnet, piggyCardsRestricted: true)
    ) { _ in }
}

#Preview("Mainnet (no CardsRelay row)") {
    MerchantFiltersView(
        currentFilters: nil,
        filterGroups: previewGroups,
        offeredProviders: OfferedGiftCardProviders(network: .mainnet, piggyCardsRestricted: false)
    ) { _ in }
}
#endif
