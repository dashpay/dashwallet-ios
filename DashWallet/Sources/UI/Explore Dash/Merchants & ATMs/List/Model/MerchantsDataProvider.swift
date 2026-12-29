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

// MARK: - AllMerchantsDataProvider

class AllMerchantsDataProvider: NearbyMerchantsDataProvider {
    /// The result set ignores bounds entirely, and userPoint only picks each merchant's
    /// representative closest location — movement below this threshold can't meaningfully
    /// change the outcome, so it isn't worth a full-catalog refetch.
    fileprivate static let significantMoveDistance: CLLocationDistance = 500

    override func items(query: String?, in bounds: ExploreMapBounds?, userPoint: CLLocationCoordinate2D?,
                        with filters: PointOfUseListFilters?,
                        completion: @escaping (Result<[ExplorePointOfUse], Error>) -> Void) {
        let request = beginRequest()
        // Guarding on !items.isEmpty (like the sibling providers) keeps the cache honest:
        // callers that invalidate by emptying `items` force a refetch, and an empty
        // result is never sticky.
        if lastQuery == query && !items.isEmpty && lastFilters == filters &&
            !Self.movedSignificantly(from: lastUserPoint, to: userPoint) {
            answerFromCache(request: request, completion: completion)
            return
        }

        // ALL TAB: Never filter by bounds - show ALL merchants regardless of location.
        // userPoint is still passed so each merchant is represented by its closest location.
        fetch(by: query, in: nil, userPoint: userPoint, with: filters, offset: 0) { [weak self] result in
            // The All rows ignore the map, so no bounds are recorded.
            self?.handleFirstPage(request: request, result: result, query: query, bounds: nil, userPoint: userPoint, filters: filters,
                                  completion: completion)
        }
    }

    fileprivate static func movedSignificantly(from old: CLLocationCoordinate2D?, to new: CLLocationCoordinate2D?) -> Bool {
        switch (old, new) {
        case (nil, nil):
            return false
        case (nil, .some), (.some, nil):
            return true
        case (.some(let old), .some(let new)):
            return CLLocation(latitude: old.latitude, longitude: old.longitude)
                .distance(from: CLLocation(latitude: new.latitude, longitude: new.longitude)) > significantMoveDistance
        }
    }

    override func nextPage(completion: @escaping (Result<[ExplorePointOfUse], Error>) -> Void) {
        let request = beginRequest()
        // ALL TAB: Never filter by bounds - show ALL merchants regardless of location.
        // userPoint is still passed so each merchant is represented by its closest location.
        fetch(by: lastQuery, in: nil, userPoint: lastUserPoint, with: lastFilters, offset: nextOffset) { [weak self] result in
            self?.handle(request: request, result: result, appending: true, completion: completion)
        }
    }

    override func fetch(by query: String?, in bounds: ExploreMapBounds?, userPoint: CLLocationCoordinate2D?,
                        with filters: PointOfUseListFilters?, offset: Int,
                        completion: @escaping (Swift.Result<PaginationResult<ExplorePointOfUse>, Error>) -> Void) {
        dataSource.allMerchants(by: query, in: bounds, userPoint: userPoint, paymentMethods: filters?.merchantPaymentTypes,
                                sortBy: filters?.sortBy, territory: filters?.territory, denominationType: filters?.denominationType,
                                offset: offset) { result in
            completion(result)
        }
    }
}

// MARK: - NearbyMerchantsDataProvider

class NearbyMerchantsDataProvider: PointOfUseDataProvider {
    override func items(query: String?, in bounds: ExploreMapBounds?, userPoint: CLLocationCoordinate2D?,
                        with filters: PointOfUseListFilters?,
                        completion: @escaping (Swift.Result<[ExplorePointOfUse], Error>) -> Void) {
        let request = beginRequest()
        guard let bounds, let userLocation = userPoint, DWLocationManager.shared.isAuthorized else {
            answerEmpty(request: request, completion: completion)
            return
        }


        if lastBounds == bounds && lastQuery == query && !items.isEmpty && lastFilters == filters {
            answerFromCache(request: request, completion: completion)
            return
        }

        fetch(by: query, in: bounds, userPoint: userLocation, with: filters, offset: 0) { [weak self] result in
            self?.handleFirstPage(request: request, result: result, query: query, bounds: bounds, userPoint: userPoint, filters: filters,
                                  completion: completion)
        }
    }

    override func nextPage(completion: @escaping (Swift.Result<[ExplorePointOfUse], Error>) -> Void) {
        let request = beginRequest()
        fetch(by: lastQuery, in: lastBounds!, userPoint: lastUserPoint, with: lastFilters,
              offset: nextOffset) { [weak self] result in
            self?.handle(request: request, result: result, appending: true, completion: completion)
        }
    }

    internal func fetch(by query: String?, in bounds: ExploreMapBounds?, userPoint: CLLocationCoordinate2D?,
                        with filters: PointOfUseListFilters?, offset: Int,
                        completion: @escaping (Swift.Result<PaginationResult<ExplorePointOfUse>, Error>) -> Void) {
        dataSource.nearbyMerchants(by: query, in: bounds, userPoint: userPoint, paymentMethods: filters?.merchantPaymentTypes, sortBy: filters?.sortBy, territory: filters?.territory, denominationType: filters?.denominationType, offset: offset) { result in
            completion(result)
        }
    }
}

// MARK: - OnlineMerchantsDataProvider

class OnlineMerchantsDataProvider: PointOfUseDataProvider {
    override func items(query: String?, in bounds: ExploreMapBounds?, userPoint: CLLocationCoordinate2D?,
                        with filters: PointOfUseListFilters?,
                        completion: @escaping (Swift.Result<[ExplorePointOfUse], Error>) -> Void) {
        let request = beginRequest()
        // A merchant with stores is listed with the one closest to the user, so a move makes the rows old.
        if lastQuery == query && !items.isEmpty && lastFilters == filters &&
            !AllMerchantsDataProvider.movedSignificantly(from: lastUserPoint, to: userPoint) {
            answerFromCache(request: request, completion: completion)
            return
        }

        fetch(by: query, userPoint: userPoint, with: filters, offset: 0) { [weak self] result in
            // Online rows ignore the map, so no bounds are recorded.
            self?.handleFirstPage(request: request, result: result, query: query, bounds: nil, userPoint: userPoint, filters: filters,
                                  completion: completion)
        }
    }

    override func nextPage(completion: @escaping (Swift.Result<[ExplorePointOfUse], Error>) -> Void) {
        let request = beginRequest()
        fetch(by: lastQuery, userPoint: lastUserPoint, with: lastFilters,
              offset: nextOffset) { [weak self] result in
            self?.handle(request: request, result: result, appending: true, completion: completion)
        }
    }

    private func fetch(by query: String?, userPoint: CLLocationCoordinate2D?,
                       with filters: PointOfUseListFilters?, offset: Int,
                       completion: @escaping (Swift.Result<PaginationResult<ExplorePointOfUse>, Error>) -> Void) {
        dataSource.onlineMerchants(query: query, paymentMethods: filters?.merchantPaymentTypes,
                                   sortBy: filters?.sortBy, userPoint: userPoint, denominationType: filters?.denominationType, offset: offset) { result in
            completion(result)
        }
    }
}
