//
//  Created by Dash Core Group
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

import Combine
import CoreLocation
import Foundation

private let kSignificantLocationChange: CLLocationDistance = 500
private let kSyncedDatabaseReloadDelay: TimeInterval = 0.5

// MARK: - PointOfUseLocationService

/// The parts of `DWLocationManager` the list reads, so tests can stand in
/// for the device's location.
protocol PointOfUseLocationService: AnyObject {
    var isAuthorized: Bool { get }
    var needsAuthorization: Bool { get }
    var isPermissionDenied: Bool { get }
    var currentLocation: CLLocation? { get }
    func reverseGeocodeLocation(_ location: CLLocation, completion: @escaping ((String, CLPlacemark?) -> Void))
}

extension DWLocationManager: PointOfUseLocationService { }

// MARK: - PointOfUseDetailsRequest

/// What the details screen of a tapped row opens with.
struct PointOfUseDetailsRequest {
    let pointOfUse: ExplorePointOfUse
    let isShowAllHidden: Bool
    let searchRadius: Double?
    let searchCenterCoordinate: CLLocationCoordinate2D?
    let filters: PointOfUseListFilters?
    /// Opened from the Online list, whose row stands for no particular store: no distance to one is shown.
    var hidesDistance = false
}

// MARK: - PointOfUseRowModel

/// What one list row shows, worked out by the view model so the row only
/// draws it.
struct PointOfUseRowModel: Equatable {
    enum PaymentMethod: Equatable {
        case dash
        case giftCard
    }

    enum Accessory: Equatable {
        /// The best discount across the gift card providers ("~4%"), if any,
        /// and how the merchant is paid.
        case merchant(savings: String?, paymentMethod: PaymentMethod)
        /// Which operations the ATM supports.
        case atm(buy: Bool, sell: Bool)
        case none
    }

    let title: String
    let logoURL: URL?
    /// Distance for a physical merchant; distance and operator for an ATM.
    let subtitle: String?
    let accessory: Accessory
}

// MARK: - MerchantListSavings

/// The savings label of a merchant row. Savings are basis points (400 = 4%).
enum MerchantListSavings {
    /// The row label of a merchant, or nil when it shows none.
    /// For a merchant listed by a filter, the savings are those of its enabled entries of the filter's providers
    /// and, when a card type is checked, of that type. A merchant with no such entry, like the «Discount» sort,
    /// shows its merchant-level discount.
    static func text(for merchant: ExplorePointOfUse.Merchant) -> String? {
        var providers = merchant.giftCardProviders
        if let filterProviders = merchant.filterProviders {
            providers = providers.filter { $0.isEnabled == true && $0.provider.map(filterProviders.contains) == true }
        }
        if let cardTypes = merchant.filterCardTypes {
            // Each provider's shown entry, then its type: another row of the same provider does not stand in.
            providers = GiftCardProvider.allCases
                .filter { merchant.filterProviders?.contains($0) ?? true }
                .compactMap { merchant.entry(for: $0) }
                .filter { $0.isEnabled == true && cardTypes.contains($0.denominationsType) }
        }
        let basisPoints = basisPoints(providers: providers,
                                      merchantLevelBasisPoints: merchant.savingsBasisPoints)
        guard let basisPoints else { return nil }
        return text(basisPoints: basisPoints)
    }

    /// The best positive savings among the enabled provider entries, in basis points.
    /// Without provider entries, the merchant-level discount (legacy) is used.
    static func basisPoints(providers: [ExplorePointOfUse.Merchant.GiftCardProviderInfo],
                            merchantLevelBasisPoints: Int) -> Int? {
        let basisPoints = providers.isEmpty
            ? merchantLevelBasisPoints
            : providers.filter { $0.isEnabled == true }.map { $0.savingsPercentage }.max() ?? 0
        return basisPoints > 0 ? basisPoints : nil
    }

    /// Converts basis points to a percentage rounded to the nearest whole number (e.g., 400 -> ~4%).
    static func text(basisPoints: Int) -> String {
        let discountPercentage = (Double(basisPoints) / 100).rounded()
        return String(format: String(localized: "~%.0f%%", comment: "Explore › Where to Spend: discount on a merchant row. %.0f = the percentage number; ~ means about; %% is the percent sign."), discountPercentage)
    }
}

// MARK: - PointOfUseListViewModel

/// State and behaviour of a point-of-use list (ATMs, Where to Spend): the
/// segments, filters, search, paging, map pins and the database sync banner.
/// The screen owns the map view and the sheet; it hands map changes in and
/// draws what is published here.
@MainActor
final class PointOfUseListViewModel: ObservableObject {
    enum ListUpdate {
        /// A new result set replaced the rows.
        case replaced
        /// A page was added after the last row.
        case appended
    }

    struct SegmentSelection {
        /// The segment had no filters, so it got the defaults.
        let appliedDefaultFilters: Bool
        /// The segment wants location, which has not been asked for yet, and
        /// shows no map. A shown map asks on its own (`showMapIfNeeded()`), so
        /// asking here too would stack a second prompt over the first.
        let needsLocationPrompt: Bool
    }

    let configuration: PointOfUseListConfiguration

    @Published private(set) var items: [ExplorePointOfUse] = []
    /// What the map pins: the rows for ATMs, every physical location of the
    /// listed merchants for Where to Spend.
    @Published private(set) var mapItems: [ExplorePointOfUse] = []
    /// The filter row's title: the segment, or the place at the map's center
    /// for a segment that shows it.
    @Published private(set) var filterTitle: String
    @Published private(set) var isSyncBannerVisible = false

    var listUpdates: AnyPublisher<ListUpdate, Never> { listUpdatesSubject.eraseToAnyPublisher() }

    private let model: PointOfUseListModel
    private let location: PointOfUseLocationService
    private let databaseURL: URL
    private let listUpdatesSubject = PassthroughSubject<ListUpdate, Never>()
    private var lastLocationDrivenFetch: CLLocation?
    /// Whether the merchant pins came from the loaded rows (no location or
    /// a failed location query) rather than the area-wide query.
    private var merchantPinsFromRows = false
    /// Numbers `refreshFilterTitle(mapCenter:)` requests; only the latest one sets the title.
    private var geocodeGeneration = 0
    /// Numbers `updateMerchantLocations()` queries; only the latest one sets the pins.
    private var merchantLocationsGeneration = 0
    private var cancellables = Set<AnyCancellable>()

    init(configuration: PointOfUseListConfiguration,
         location: PointOfUseLocationService = DWLocationManager.shared,
         databaseURL: URL = FileManager.documentsDirectoryURL.appendingPathComponent(kExploreDashDatabaseName),
         notificationCenter: NotificationCenter = .default) {
        self.configuration = configuration
        self.location = location
        self.databaseURL = databaseURL

        let initialSegment = configuration.segments[configuration.initialSegmentIndex]
        filterTitle = initialSegment.title
        model = PointOfUseListModel(segments: configuration.segments,
                                    initialSegment: initialSegment,
                                    initialFilters: configuration.initialFilters)

        // The model calls back on the main queue.
        model.itemsDidChange = { [weak self] in
            MainActor.assumeIsolated { self?.modelDidReplaceItems() }
        }
        model.nextPageDidLoaded = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.modelDidAppendItems() }
        }

        notificationCenter.publisher(for: ExploreDatabaseSyncManager.databaseHasBeenUpdatedNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.databaseDidUpdate() }
            .store(in: &cancellables)
    }

    // MARK: Segments

    var segments: [PointOfUseListSegment] { model.segments }
    var segmentTitles: [String] { model.segmentTitles }
    var currentSegment: PointOfUseListSegment { model.currentSegment }

    /// Switches to the segment at `index` and fetches it once, with its
    /// filters and the map area `searchBounds` gives for its radius.
    func selectSegment(at index: Int,
                       searchBounds: (_ radius: CLLocationDistance) -> ExploreMapBounds) -> SegmentSelection {
        let segment = model.segments[index]

        // A segment keeps its filters once it has been shown; the first visit
        // gets the defaults. Both are in place before the switch, whose fetch
        // would otherwise run unfiltered and could land after the filtered one.
        let appliesDefaults = model.filters(for: segment) == nil
        if appliesDefaults {
            model.setFilters(defaultFilters(for: segment), for: segment)
        }

        // The previous segment's area may have another radius, or be unset.
        if segment.showMap {
            let radius = model.filters(for: segment)?.currentRadius ?? kDefaultRadius
            model.currentMapBounds = searchBounds(radius)
        }

        if model.currentSegment == segment {
            // Re-selecting the current segment does not fetch on its own.
            if appliesDefaults {
                model.refreshItems()
            }
        } else {
            model.currentSegment = segment
        }

        // TODO(atm-segments): tag 1 is Nearby for merchants but Buy for ATMs,
        // so the ATM Buy tab asks for location too.
        let needsLocationPrompt = segment.tag == MerchantsListSegment.nearby.rawValue
            && location.needsAuthorization
            && !model.showMap

        return SegmentSelection(appliedDefaultFilters: appliesDefaults, needsLocationPrompt: needsLocationPrompt)
    }

    // MARK: Filters

    var filters: PointOfUseListFilters? { model.filters }

    /// The search radius in meters.
    var searchRadius: Double { model.currentRadius }

    var appliedFiltersText: String {
        model.appliedFiltersLocalizedString ?? String(localized: "Default filters applied",
            comment: "Explore › Where to Spend and ATMs: text under Filtered by when the user chose no filters.")
    }

    /// The filters the filter screen opens with: the current ones, with a sort
    /// this segment offers.
    var filtersForEditing: PointOfUseListFilters {
        let segment = model.currentSegment
        var filters = model.filters ?? defaultFilters(for: segment)

        if let sortBy = filters.sortBy, segment.sortOptions.contains(sortBy) {
            return filters
        }
        filters.sortBy = defaultSortBy(for: segment)
        return filters
    }

    /// The filters the current segment starts with and resets to.
    var defaultFilters: PointOfUseListFilters { defaultFilters(for: model.currentSegment) }

    private func defaultFilters(for segment: PointOfUseListSegment) -> PointOfUseListFilters {
        .defaults(sortBy: defaultSortBy(for: segment), groups: segment.filterGroups)
    }

    /// Applies filters and searches `bounds`, the map area the new radius
    /// covers.
    func apply(filters: PointOfUseListFilters?, searchBounds bounds: ExploreMapBounds) {
        model.currentMapBounds = bounds
        model.apply(filters: filters)
    }

    // MARK: Results

    var showsMap: Bool { model.showMap }
    var hasNextPage: Bool { model.hasNextPage }
    var showsEmptyResults: Bool { model.showEmptyResults }
    var searchCenterCoordinate: CLLocationCoordinate2D? { model.searchCenterCoordinate }

    /// The count under the filter row's title, "12 ATM(s) in 20 miles", when
    /// the results are bounded by the map.
    var resultsSubtitle: String? {
        guard location.isAuthorized else { return nil }

        let format: String
        switch configuration.kind {
        case .atms:
            guard model.currentSegment.showMap else { return nil }
            format = String(localized: "%d ATM(s) in %@",
                comment: "Explore › ATMs: count above the list on the map. %d = the number of ATMs, %@ = the search radius (e.g. 20 miles).")
        case .merchants:
            guard model.showMap,
                  model.currentSegment != MerchantsListSegment.all,
                  items.contains(where: { $0.isPhysical })
            else { return nil }
            format = String(localized: "%d merchant(s) in %@",
                comment: "Explore › Where to Spend: count above the list on the map. %d = the number of merchants, %@ = the search radius (e.g. 20 miles).")
        }

        return String.localizedStringWithFormat(format, items.count, formattedSearchRadius)
    }

    func fetchNextPage() {
        model.fetchNextPage()
    }

    // MARK: Search

    func search(query: String?) {
        model.fetch(query: query)
    }

    /// Searches around `bounds` with no query, the way the screen opens.
    func searchAround(bounds: ExploreMapBounds) {
        model.currentMapBounds = bounds
        model.fetch(query: nil)
    }

    // MARK: Map and location

    /// The user moved the map: search around its new center.
    func mapDidMove(center: CLLocationCoordinate2D, bounds: ExploreMapBounds) {
        model.searchCenterCoordinate = center
        model.currentMapBounds = bounds
        model.refreshItems()
    }

    /// A new GPS fix: the search follows the device again. Fixes can arrive
    /// every ~100 m, which is too chatty to requery for, so the list is
    /// fetched again only after a significant move, or when the rows are for
    /// a place the user panned to, which the map has now left.
    func locationDidChange(to newLocation: CLLocation, bounds: ExploreMapBounds) {
        let leavesPannedCenter = model.searchCenterCoordinate != nil
        model.searchCenterCoordinate = nil
        guard model.showMap else { return }

        model.currentMapBounds = bounds
        let movedSignificantly = lastLocationDrivenFetch
            .map { newLocation.distance(from: $0) > kSignificantLocationChange } ?? true
        if movedSignificantly || leavesPannedCenter {
            lastLocationDrivenFetch = newLocation
            model.fetch(query: nil)
        }
    }

    /// Location was turned on or off. Without a fix yet, the next
    /// `locationDidChange` fetches instead.
    func locationAvailabilityDidChange() {
        guard model.showMap else { return }

        if !location.isAuthorized || location.currentLocation != nil {
            model.fetch(query: nil)
        }
    }

    /// Leaving the screen, not pushing details over it: the next visit starts
    /// from the device's location again.
    func screenDidClose() {
        model.searchCenterCoordinate = nil
    }

    func refreshFilterTitle(mapCenter: CLLocationCoordinate2D) {
        filterTitle = model.currentSegment.title
        // Before the guard: a refresh that asks for no place still supersedes
        // a lookup already in flight.
        geocodeGeneration += 1

        guard location.isAuthorized, model.currentSegment.showReversedLocation else { return }

        let request = geocodeGeneration
        let segment = model.currentSegment
        let center = CLLocation(latitude: mapCenter.latitude, longitude: mapCenter.longitude)
        location.reverseGeocodeLocation(center) { [weak self] place, _ in
            DispatchQueue.main.async {
                // A newer title request, or another segment, supersedes this place.
                guard let self, self.model.showMap, request == self.geocodeGeneration,
                      self.model.currentSegment == segment else { return }
                self.filterTitle = place
            }
        }
    }

    // MARK: Rows

    func rowModel(for pointOfUse: ExplorePointOfUse) -> PointOfUseRowModel {
        let logoURL = pointOfUse.logoLocation.flatMap(URL.init(string:))

        if let atm = pointOfUse.atm {
            // ATMs measure from the device, not a panned map center.
            let distance = location.isAuthorized ? distanceText(to: pointOfUse, from: location.currentLocation) : nil
            let subtitle = [distance, pointOfUse.source].compactMap { $0 }.joined(separator: " • ")
            return PointOfUseRowModel(title: pointOfUse.name, logoURL: logoURL,
                                      subtitle: subtitle.isEmpty ? nil : subtitle,
                                      accessory: .atm(buy: atm.type != .sell,
                                                      sell: atm.type == .sell || atm.type == .buySell))
        }

        guard let merchant = pointOfUse.merchant else {
            return PointOfUseRowModel(title: pointOfUse.name, logoURL: logoURL, subtitle: nil, accessory: .none)
        }

        var subtitle: String?
        // Online is where to buy online: how far a store is plays no part there.
        if merchant.type != .online && !isOnlineList {
            // From the panned map center when there is one, else the device.
            let origin = searchCenterCoordinate.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
                ?? (location.isAuthorized ? location.currentLocation : nil)
            subtitle = distanceText(to: pointOfUse, from: origin)
        }

        let savings = MerchantListSavings.text(for: merchant)

        return PointOfUseRowModel(title: pointOfUse.name, logoURL: logoURL, subtitle: subtitle,
                                  accessory: .merchant(savings: savings,
                                                       paymentMethod: merchant.paymentMethod == .giftCard ? .giftCard : .dash))
    }

    private func distanceText(to pointOfUse: ExplorePointOfUse, from origin: CLLocation?) -> String? {
        guard let origin, let latitude = pointOfUse.latitude, let longitude = pointOfUse.longitude else { return nil }
        let distance = CLLocation(latitude: latitude, longitude: longitude).distance(from: origin)
        return ExploreDash.distanceFormatter.string(from: Measurement(value: floor(distance), unit: UnitLength.meters))
    }

    // MARK: Details

    /// `nil` for a Where to Spend row that is not a merchant.
    func detailsRequest(for pointOfUse: ExplorePointOfUse) -> PointOfUseDetailsRequest? {
        switch configuration.kind {
        case .atms:
            return PointOfUseDetailsRequest(
                pointOfUse: pointOfUse,
                isShowAllHidden: true,
                searchRadius: model.filters?.currentRadius ?? kDefaultRadius,
                searchCenterCoordinate: model.searchCenterCoordinate,
                filters: model.filters)
        case .merchants:
            guard let merchant = pointOfUse.merchant else { return nil }

            // Only Nearby lists within a radius. Online and All list merchants
            // from anywhere, so their locations are not limited to it.
            let searchRadius = model.currentSegment == MerchantsListSegment.nearby
                ? model.filters?.currentRadius
                : Double.greatestFiniteMagnitude
            return PointOfUseDetailsRequest(
                pointOfUse: pointOfUse,
                isShowAllHidden: merchant.type == .online,
                searchRadius: searchRadius,
                searchCenterCoordinate: isOnlineList ? nil : model.searchCenterCoordinate,
                filters: model.filters,
                hidesDistance: isOnlineList)
        }
    }

    /// Whether the merchants' Online list is shown. A point the user panned to on another list does not apply to it.
    private var isOnlineList: Bool {
        guard case .merchants = configuration.kind else { return false }
        return model.currentSegment == MerchantsListSegment.online
    }

    // MARK: Database sync

    /// Shows the banner while the explore database is missing or still has
    /// the old schema.
    func refreshSyncBanner() {
        let fileExists = FileManager.default.fileExists(atPath: databaseURL.path)
        isSyncBannerVisible = !fileExists || ExploreDatabaseConnection.hasOutdatedSchema(at: databaseURL)
    }

    private func databaseDidUpdate() {
        // From the file on disk: an install that failed announces the update too, to reopen the connection.
        refreshSyncBanner()

        // The database connection is reopened after an update; refetch once
        // it has been.
        DispatchQueue.main.asyncAfter(deadline: .now() + kSyncedDatabaseReloadDelay) { [weak self] in
            guard let self else { return }

            self.model.items = []
            // Every segment, not only the current one: a provider returns its
            // cached rows for an unchanged query, which came from the old
            // database.
            self.model.dataProviders.values.forEach { $0.clearCache() }
            self.items = []
            // Fetching starts first, so the cleared list is not taken for an
            // empty result.
            self.model.refreshItems()
            self.listUpdatesSubject.send(.replaced)
        }
    }

    // MARK: Model callbacks

    private func modelDidReplaceItems() {
        items = model.items
        updateMapItems()
        listUpdatesSubject.send(.replaced)
    }

    private func modelDidAppendItems() {
        items = model.items
        if model.showMap {
            switch configuration.kind {
            case .atms:
                mapItems = model.items
            case .merchants:
                // Pins from the area-wide location query already cover every
                // page; pins built from the loaded rows gain the new page's.
                if merchantPinsFromRows {
                    mapItems = physicalRows
                }
            }
        }
        listUpdatesSubject.send(.appended)
    }

    private func updateMapItems() {
        guard model.showMap else { return }

        switch configuration.kind {
        case .atms:
            mapItems = model.items
        case .merchants:
            updateMerchantLocations()
        }
    }

    /// The map shows every physical location inside the search area (the
    /// closest to the search center), while the list keeps one row per
    /// merchant.
    private func updateMerchantLocations() {
        // Every call supersedes the query in flight, including one that asks
        // for none: new filters or a database refresh can change the pins
        // with the bounds unchanged.
        merchantLocationsGeneration += 1
        let request = merchantLocationsGeneration

        guard let bounds = model.currentMapBounds, let center = model.userCoordinates else {
            merchantPinsFromRows = true
            mapItems = physicalRows
            return
        }

        ExploreDash.shared.merchantPhysicalLocations(in: bounds, center: center,
                                                     paymentMethods: model.filters?.merchantPaymentTypes,
                                                     denominationType: model.filters?.denominationType) { [weak self] result in
            DispatchQueue.main.async {
                guard let self, self.model.showMap, request == self.merchantLocationsGeneration else { return }

                switch result {
                case .success(let locations):
                    self.merchantPinsFromRows = false
                    self.mapItems = locations
                case .failure:
                    self.merchantPinsFromRows = true
                    self.mapItems = self.physicalRows
                }
            }
        }
    }

    /// The loaded rows a merchant map pins when the location query cannot
    /// run. The All list also has online merchants from anywhere; only
    /// physical rows belong on the map.
    private var physicalRows: [ExplorePointOfUse] {
        model.items.filter { $0.isPhysical }
    }

    // MARK: Helpers

    // TODO(atm-segments): keyed on tag 1, which is Nearby for merchants but
    // Buy for ATMs, so the ATM Buy tab defaults to distance.
    private func defaultSortBy(for segment: PointOfUseListSegment) -> PointOfUseListFilters.SortBy {
        segment.tag == MerchantsListSegment.nearby.rawValue ? .distance : .name
    }

    private var formattedSearchRadius: String {
        if Locale.current.usesMetricSystem {
            return ExploreDash.distanceFormatter
                .string(from: Measurement(value: model.currentRadius, unit: UnitLength.meters))
        } else {
            return ExploreDash.distanceFormatter
                .string(from: Measurement(value: model.currentRadiusMiles, unit: UnitLength.miles))
        }
    }
}
