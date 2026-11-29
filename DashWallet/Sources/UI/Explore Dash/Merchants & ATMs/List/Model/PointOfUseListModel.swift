//
//  Created by Pavel Tikhonenko
//  Copyright © 2022 Dash Core Group. All rights reserved.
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

import CoreLocation
import Foundation

// MARK: - PointOfUseDataProvider

class PointOfUseDataProvider {
    var items: [ExplorePointOfUse] = []
    var currentPage: PaginationResult<ExplorePointOfUse>?
    var hasFilters = false

    var hasNextPage: Bool {
        // TODO: get total amount first from data base
        !items.isEmpty && currentPage?.items.count == pageLimit
    }

    var nextOffset: Int {
        let offset: Int

        if let pageOffset = currentPage?.offset {
            offset = pageOffset + pageLimit
        } else {
            offset = 0
        }

        return offset
    }

    internal let dataSource: ExploreDash

    // To support paging we need to keep query and last user point
    internal var lastQuery: String?
    internal var lastUserPoint: CLLocationCoordinate2D?
    internal var lastBounds: ExploreMapBounds?
    internal var lastFilters: PointOfUseListFilters?

    func clearCache() {
        items = []
        currentPage = nil
        lastQuery = nil
        lastUserPoint = nil
        lastBounds = nil
        lastFilters = nil
    }

    init() {
        dataSource = ExploreDash.shared
    }

    func items(query: String?, in bounds: ExploreMapBounds?, userPoint: CLLocationCoordinate2D?,
               with filters: PointOfUseListFilters?, completion: @escaping (Swift.Result<[ExplorePointOfUse], Error>) -> Void) {
        // NOTE: must be overriden
    }


    func nextPage(completion: @escaping (Swift.Result<[ExplorePointOfUse], Error>) -> Void) {
        // NOTE: must be overriden
    }

    internal func handle(result: Swift.Result<PaginationResult<ExplorePointOfUse>, Error>, appending: Bool = false,
                         completion: (Result<[ExplorePointOfUse], Error>) -> Void) {
        switch result {
        case .success(let page):
            currentPage = page

            if appending {
                items += page.items
            } else {
                items = page.items
            }

            completion(.success(page.items))
        case .failure(let error):
            completion(.failure(error))
        }
    }
}

// MARK: - PointOfUseListSegment

struct PointOfUseListSegment: Hashable {
    func hash(into hasher: inout Hasher) {
        hasher.combine(tag)
    }

    static func == (lhs: PointOfUseListSegment, rhs: PointOfUseListSegment) -> Bool {
        lhs.tag == rhs.tag
    }

    var tag: Int
    var title: String
    var showMap: Bool
    var showLocationServiceSettings: Bool
    var showReversedLocation: Bool
    var dataProvider: PointOfUseDataProvider
    var filterGroups: [PointOfUseListFiltersGroup]
    var territoriesDataSource: TerritoryDataSource?
    var countriesDataSource: TerritoryDataSource?
    var sortOptions: [PointOfUseListFilters.SortBy]
}

// MARK: - PointOfUseListModel

final class PointOfUseListModel {
    internal var lastQuery: String?
    internal var isFetching = false

    var items: [ExplorePointOfUse] = []
    var itemsDidChange: (() -> Void)?
    var nextPageDidLoaded: ((_ offset: Int, _ count: Int) -> Void)?
    var fetchingStateDidChange: (() -> Void)?

    var segments: [PointOfUseListSegment] = []
    var segmentTitles: [String] { segments.map { $0.title } }

    internal var dataProviders: [PointOfUseListSegment: PointOfUseDataProvider] = [:]
    private var segmentFilters: [PointOfUseListSegment: PointOfUseListFilters] = [:]

    var filters: PointOfUseListFilters? {
        get {
            return segmentFilters[currentSegment]
        }
        set {
            setFilters(newValue, for: currentSegment)
        }
    }

    /// Stores filters for a segment without fetching. Lets callers configure a segment's
    /// filters before making it current, so the fetch triggered by the segment switch
    /// already runs with them.
    func filters(for segment: PointOfUseListSegment) -> PointOfUseListFilters? {
        segmentFilters[segment]
    }

    func setFilters(_ newFilters: PointOfUseListFilters?, for segment: PointOfUseListSegment) {
        if let newFilters {
            segmentFilters[segment] = newFilters
        } else {
            segmentFilters.removeValue(forKey: segment)
        }
    }

    var currentSegment: PointOfUseListSegment {
        didSet {
            if oldValue != currentSegment {
                segmentDidUpdate()
            }
        }
    }

    var currentMapBounds: ExploreMapBounds?

    // The center coordinate for searching - typically the map center
    var searchCenterCoordinate: CLLocationCoordinate2D?

    var userCoordinates: CLLocationCoordinate2D? {
        // Use the search center if available (map center when panning)
        // Otherwise fall back to device's GPS location
        if let searchCenter = searchCenterCoordinate {
            return searchCenter
        }
        let location = DWLocationManager.shared.currentLocation
        return location?.coordinate
    }

    var hasNextPage: Bool {
        !isFetching && (currentDataProvider?.hasNextPage ?? false)
    }

    var currentDataProvider: PointOfUseDataProvider? {
        dataProviders[currentSegment]
    }

    var hasFilters: Bool {
        filters != nil
    }

    var appliedFiltersLocalizedString: String? {
        filters?.appliedFiltersLocalizedString
    }

    var showMap: Bool {
        lastQuery == nil && filters?.territory == nil && currentSegment.showMap
    }

    var showEmptyResults: Bool {
        !isFetching && filters != nil && items.isEmpty
    }

    // In meters
    var currentRadius: Double {
        filters?.currentRadius ?? 32000
    }

    var currentRadiusMiles: Double {
        Double(filters?.radius?.rawValue ?? 20)
    }

    var territories: [Territory] = []

    init(segments: [PointOfUseListSegment], initialSegment: PointOfUseListSegment? = nil,
         initialFilters: PointOfUseListFilters? = nil) {
        self.segments = segments
        for segment in segments {
            dataProviders[segment] = segment.dataProvider
        }

        currentSegment = initialSegment ?? segments.first!
        setFilters(initialFilters, for: currentSegment)
        setCountry(ExploreCountry.saved)
        segmentDidUpdate()
    }

    func apply(filters: PointOfUseListFilters?) {
        self.filters = filters
        saveCountry(filters?.country)
        refreshItems()
    }

    func resetFilters() {
        filters = nil
        saveCountry(nil)
        refreshItems()
    }

    /// The country is one choice for every tab that offers it, and outlives the screen.
    private func saveCountry(_ country: String?) {
        guard currentSegment.filterGroups.contains(.country) else { return }

        ExploreCountry.saved = country
        setCountry(country)
    }

    private func setCountry(_ country: String?) {
        for segment in segments where segment.filterGroups.contains(.country) {
            var filters = segmentFilters[segment]
            guard filters?.country != country else { continue }

            if filters == nil {
                let sortBy = segment.sortOptions.contains(.name) ? PointOfUseListFilters.SortBy.name : segment.sortOptions.first
                filters = sortBy.map { .defaults(sortBy: $0) } ?? PointOfUseListFilters()
            }
            filters?.country = country
            segmentFilters[segment] = filters
        }
    }

    func segmentDidUpdate() {
        _fetch(query: lastQuery)
    }
}

extension PointOfUseListModel {
    public func refreshItems() {
        _fetch(query: lastQuery)
    }

    public func fetch(query: String?) {
        lastQuery = query
        _fetch(query: query)
    }

    internal func _fetch(query: String?) {
        let segment = currentSegment
        isFetching = true
        DispatchQueue.main.async { [weak self] in
            self?.fetchingStateDidChange?()
        }
        currentDataProvider?
            .items(query: query, in: currentMapBounds, userPoint: userCoordinates, with: filters) { [weak self] result in
                guard self?.currentSegment == segment else { return }

                switch result {
                case .success(let items):
                    DispatchQueue.main.async {
                        self?.items = items
                        self?.isFetching = false
                        self?.fetchingStateDidChange?()
                        self?.itemsDidChange?()
                    }
                    break
                case .failure:
                    DispatchQueue.main.async {
                        self?.isFetching = false
                        self?.fetchingStateDidChange?()
                    }
                    break // TODO: handler failure
                }
            }
    }

    public func fetchNextPage() {
        let segment = currentSegment
        isFetching = true
        DispatchQueue.main.async { [weak self] in
            self?.fetchingStateDidChange?()
        }
        currentDataProvider?.nextPage { [weak self] result in
            guard self?.currentSegment == segment else { return }

            switch result {
            case .success(let items):
                let offset = self?.items.count ?? 0
                let count = items.count

                DispatchQueue.main.async {
                    self?.items += items
                    self?.isFetching = false
                    self?.fetchingStateDidChange?()
                    self?.nextPageDidLoaded?(offset, count)
                }
                break
            case .failure:
                DispatchQueue.main.async {
                    self?.isFetching = false
                    self?.fetchingStateDidChange?()
                }
                break // TODO: handler failure
            }
        }
    }
}
