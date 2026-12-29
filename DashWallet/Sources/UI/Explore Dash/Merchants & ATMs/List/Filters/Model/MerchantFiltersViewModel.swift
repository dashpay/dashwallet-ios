//
//  Created by Claude Code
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

import Foundation
import Combine

class MerchantFiltersViewModel: ObservableObject {
    
    // MARK: - Filter Options
    
    @Published var sortByDistance = false
    @Published var sortByName = false
    @Published var sortByDiscount = false
    
    @Published var payWithDash = false
    /// The checked provider options, a subset of `providerOptions`.
    @Published var checkedProviders: Set<PointOfUseListFilters.SpendingOptions> = [] {
        didSet {
            refreshSortOptions()
        }
    }

    @Published var sortOptions: [PointOfUseListFilters.SortBy]
    
    @Published var denominationFixed = false
    @Published var denominationFlexible = false

    @Published var selectedRadius: PointOfUseListFilters.Radius?
    @Published var selectedTerritory: Territory?

    @Published var isLocationServiceEnabled = DWLocationManager.shared.isAuthorized

    #if PIGGYCARDS_ENABLED
    /// Whether PiggyCards is available (not in a geo-restricted region)
    var isPiggyCardsAvailable: Bool {
        offeredProviders.contains(.piggyCards)
    }
    #endif

    /// The providers offered to this wallet user (build, network, region), in display order (ADR-0109).
    let providerOptions: [PointOfUseListFilters.SpendingOptions]
    private let offeredProviders: OfferedGiftCardProviders
    
    // MARK: - Provider Rows

    /// A «Spending options» row of a gift card provider.
    struct ProviderRow: Equatable {
        let option: PointOfUseListFilters.SpendingOptions
        let title: String
        let subtitle: String
        let iconName: String
        let isChecked: Bool
    }

    /// The rows after «Dash» in «Spending options», in `providerOptions` order.
    var providerRows: [ProviderRow] {
        guard showPaymentTypes else { return [] }

        return providerOptions.compactMap { option in
            let title: String
            let iconName: String
            let subtitle = String(localized: "Gift card", comment: "Explore › Where to Spend › Filters › Spending options: subtitle under a gift card provider name, saying the provider sells gift cards.")
            switch option {
            case .dash:
                return nil
            case .ctx:
                title = String(localized: "CTX", comment: "Explore › Where to Spend › Filters › Spending options: option title, a gift card provider name, shown with the subtitle Gift card.")
                iconName = "filters.card.ctx"
            #if PIGGYCARDS_ENABLED
            case .piggyCards:
                guard isPiggyCardsAvailable else { return nil }
                title = String(localized: "Piggy Cards", comment: "Explore › Where to Spend › Filters › Spending options: option title, a gift card provider name, shown with the subtitle Gift card.")
                iconName = "filters.card.piggycards"
            #endif
            case .cardsRelay:
                title = String(localized: "CardsRelay", comment: "Explore › Where to Spend › Filters › Spending options: option title, a gift card provider name, shown with the subtitle Gift card.")
                iconName = "filters.card.cardsrelay"
            }
            return ProviderRow(option: option, title: title, subtitle: subtitle, iconName: iconName,
                               isChecked: checkedProviders.contains(option))
        }
    }

    /// «Gift card types» is offered while any gift card provider is checked.
    var showsGiftCardTypes: Bool {
        showGiftCardTypes && !checkedProviders.isEmpty
    }

    // MARK: - Computed Properties
    
    var canApply: Bool {
        hasChanges
    }
    
    var canReset: Bool {
        !isAtDefaultSettings
    }

    private var isAtDefaultSettings: Bool {
        // Check if current settings match what resetFilters() would set
        let isNearbySegment = currentSegment?.tag == 1
        let defaultSortByDistance = isNearbySegment
        let defaultSortByName = !isNearbySegment
        let defaultSortByDiscount = false
        let defaultPayWithDash = true
        let defaultDenominationFixed = true
        let defaultDenominationFlexible = true
        let defaultRadius = PointOfUseListFilters.Radius.twenty
        let defaultTerritory: Territory? = nil

        return sortByDistance == defaultSortByDistance &&
            sortByName == defaultSortByName &&
            sortByDiscount == defaultSortByDiscount &&
            payWithDash == defaultPayWithDash &&
            checkedProviders == Set(providerOptions) &&
            denominationFixed == defaultDenominationFixed &&
            denominationFlexible == defaultDenominationFlexible &&
            selectedRadius == defaultRadius &&
            selectedTerritory == defaultTerritory
    }
    
    private var hasChanges: Bool {
        sortByDistance != initialSortByDistance ||
            sortByName != initialSortByName ||
            sortByDiscount != initialSortByDiscount ||
            payWithDash != initialPayWithDash ||
            checkedProviders != initialCheckedProviders ||
            denominationFixed != initialDenominationFixed ||
            denominationFlexible != initialDenominationFlexible ||
            selectedRadius != initialRadius ||
            selectedTerritory != initialTerritory
    }
    
    private var hasAnyFiltersApplied: Bool {
        sortByDistance || sortByName || sortByDiscount ||
            payWithDash || !checkedProviders.isEmpty ||
            denominationFixed || denominationFlexible ||
            selectedRadius != nil || selectedTerritory != nil
    }
    
    // MARK: - Initial State
    
    private let initialSortByDistance: Bool
    private let initialSortByName: Bool
    private let initialSortByDiscount: Bool
    private let initialPayWithDash: Bool
    private let initialCheckedProviders: Set<PointOfUseListFilters.SpendingOptions>
    private let initialDenominationFixed: Bool
    private let initialDenominationFlexible: Bool
    private let initialRadius: PointOfUseListFilters.Radius?
    private let initialTerritory: Territory?
    private let initialSortOptions: [PointOfUseListFilters.SortBy]
    
    // MARK: - Available Options
    
    let availableRadiusOptions: [PointOfUseListFilters.Radius] = [
        .one, .five, .twenty, .fifty
    ]
    
    let showLocationSettings: Bool
    let showRadius: Bool
    let showTerritory: Bool
    let showPaymentTypes: Bool
    let showGiftCardTypes: Bool
    
    // MARK: - Data Sources
    
    var territoriesDataSource: TerritoryDataSource?
    
    // MARK: - Initialization
    
    let currentSegment: PointOfUseListSegment?

    init(
        filters: PointOfUseListFilters?,
        filterGroups: [PointOfUseListFiltersGroup],
        territoriesDataSource: TerritoryDataSource? = nil,
        sortOptions: [PointOfUseListFilters.SortBy] = [.name, .distance],
        currentSegment: PointOfUseListSegment? = nil,
        offeredProviders: OfferedGiftCardProviders = .current()
    ) {
        self.offeredProviders = offeredProviders
        self.providerOptions = offeredProviders.filterProviderOptions
        self.currentSegment = currentSegment
        self.showLocationSettings = filterGroups.contains(.locationService)
        self.showRadius = filterGroups.contains(.radius) && DWLocationManager.shared.isAuthorized
        self.showTerritory = filterGroups.contains(.territory)
        self.showPaymentTypes = filterGroups.contains(.paymentType)
        self.showGiftCardTypes = filterGroups.contains(.denominationType)
        self.territoriesDataSource = territoriesDataSource
        self.initialSortOptions = sortOptions
        self.sortOptions = sortOptions
        
        if let filters = filters {
            self.initialSortByDistance = filters.sortBy == .distance
            self.initialSortByName = filters.sortBy == .name
            self.initialSortByDiscount = filters.sortBy == .discount
            
            let paymentTypes = filters.merchantPaymentTypes.map(offeredProviders.offeredPaymentTypes)
            // A filter that names no payment option or card type narrows nothing: every one of them reads as checked.
            self.initialPayWithDash = paymentTypes?.contains(.dash) ?? true
            let allProviders = Set(providerOptions)
            self.initialCheckedProviders = paymentTypes.map(allProviders.intersection) ?? allProviders
            
            // With no provider checked the gift card types read as both, the same as unchecking the last provider.
            let noProvider = initialCheckedProviders.isEmpty
            let denominationType = filters.denominationType ?? .both
            self.initialDenominationFixed = noProvider || denominationType == .fixed || denominationType == .both
            self.initialDenominationFlexible = noProvider || denominationType == .flexible || denominationType == .both
            
            // Convert PointOfUseListFilters.Radius to RadiusOption
            if let filtersRadius = filters.radius {
                switch filtersRadius {
                case .one: self.initialRadius = .one
                case .five: self.initialRadius = .five
                case .twenty: self.initialRadius = .twenty
                case .fifty: self.initialRadius = .fifty
                }
            } else {
                self.initialRadius = nil
            }
            
            self.initialTerritory = filters.territory

            // Set current values to match initial state (from existing filters)
            self.sortByDistance = initialSortByDistance
            self.sortByName = initialSortByName
            self.sortByDiscount = initialSortByDiscount
            self.payWithDash = initialPayWithDash
            self.checkedProviders = initialCheckedProviders
            self.denominationFixed = initialDenominationFixed
            self.denominationFlexible = initialDenominationFlexible
            self.selectedRadius = initialRadius
            self.selectedTerritory = initialTerritory
        } else {
            self.initialSortByDistance = false
            self.initialSortByName = true
            self.initialSortByDiscount = false
            self.initialPayWithDash = true
            self.initialCheckedProviders = Set(providerOptions)
            self.initialDenominationFixed = true
            self.initialDenominationFlexible = true
            self.initialRadius = .twenty
            self.initialTerritory = nil

            resetFilters()
        }

        // Ensure sort options are refreshed based on current gift card settings
        refreshSortOptions()
    }
    
    // MARK: - Actions
    
    func resetFilters() {
        // Set default sort based on current segment
        // Tag 1 = nearby (should default to distance), others = name
        let isNearbySegment = currentSegment?.tag == 1
        sortByDistance = isNearbySegment
        sortByName = !isNearbySegment
        sortByDiscount = false
        payWithDash = true
        checkedProviders = Set(providerOptions)
        denominationFixed = true
        denominationFlexible = true
        selectedRadius = .twenty
        selectedTerritory = nil
    }
    
    func toggleSortBy(_ option: PointOfUseListFilters.SortBy) {
        // Only one sort option can be selected at a time
        sortByDistance = (option == .distance)
        sortByName = (option == .name)
        sortByDiscount = (option == .discount)
    }
    
    func toggleRadius(_ option: PointOfUseListFilters.Radius) {
        // Don't allow unselecting the current radius - user must always have a radius selected
        if selectedRadius != option {
            selectedRadius = option
        }
        // If user tries to unselect current radius, keep it selected (do nothing)
    }
    
    func togglePaymentMethod(_ method: PointOfUseListFilters.SpendingOptions) {
        switch method {
        case .dash:
            if payWithDash && checkedProviders.isEmpty {
                // If unchecking the last option, check every offered provider
                payWithDash = false
                checkedProviders = Set(providerOptions)
            } else {
                payWithDash.toggle()
            }
        case .ctx, .cardsRelay:
            toggleProvider(method)
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            toggleProvider(method)
        #endif
        }

        // Reset denomination types when gift card is unchecked
        if checkedProviders.isEmpty {
            denominationFixed = true
            denominationFlexible = true
        }
    }

    private func toggleProvider(_ option: PointOfUseListFilters.SpendingOptions) {
        guard providerOptions.contains(option) else { return }

        if !checkedProviders.contains(option) {
            checkedProviders.insert(option)
        } else if checkedProviders == [option] && !payWithDash {
            // If unchecking the last option, check Dash instead
            checkedProviders = []
            payWithDash = true
        } else {
            checkedProviders.remove(option)
        }
    }
    
    func toggleDenominationType(_ type: PointOfUseListFilters.DenominationType) {
        switch type {
        case .flexible:
            if denominationFlexible && !denominationFixed {
                // If unchecking the last option, check the other one
                denominationFlexible = false
                denominationFixed = true
            } else {
                denominationFlexible.toggle()
            }
        case .fixed:
            if denominationFixed && !denominationFlexible {
                // If unchecking the last option, check the other one
                denominationFixed = false
                denominationFlexible = true
            } else {
                denominationFixed.toggle()
            }
        case .both:
            // Not used in toggle
            break
        }
    }
    
    func buildFilters() -> PointOfUseListFilters? {
        var filters = PointOfUseListFilters()
        var hasAnyFilters = false
        
        // Sort By
        if sortByDistance {
            filters.sortBy = .distance
            hasAnyFilters = true
        } else if sortByName {
            filters.sortBy = .name
            hasAnyFilters = true
        } else if sortByDiscount {
            filters.sortBy = .discount
            hasAnyFilters = true
        }
        
        // Payment Methods
        var paymentMethods: [PointOfUseListFilters.SpendingOptions] = []
        if payWithDash {
            paymentMethods.append(.dash)
        }
        paymentMethods += providerOptions.filter { checkedProviders.contains($0) }
        if showPaymentTypes && !paymentMethods.isEmpty {
            filters.merchantPaymentTypes = paymentMethods
            hasAnyFilters = true
        }
        
        // Denomination Type
        if !showGiftCardTypes {
            // The screen has no card type group.
        } else if denominationFixed && denominationFlexible {
            filters.denominationType = .both
            hasAnyFilters = true
        } else if denominationFixed {
            filters.denominationType = .fixed
            hasAnyFilters = true
        } else if denominationFlexible {
            filters.denominationType = .flexible
            hasAnyFilters = true
        }
        
        // Radius
        if let radius = selectedRadius {
            filters.radius = radius
            hasAnyFilters = true
        }
        
        // Territory
        if let territory = selectedTerritory {
            filters.territory = territory
            hasAnyFilters = true
        }
        
        return hasAnyFilters ? filters : nil
    }
    
    private func refreshSortOptions() {
        // Always show all initial sort options - discount is available regardless of gift card selection
        sortOptions = initialSortOptions
    }
}
