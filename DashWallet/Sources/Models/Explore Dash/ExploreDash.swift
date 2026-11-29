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

typealias TerritoryDataSource = (@escaping (Result<[Territory], any Error>) -> Void) -> ()

// In meters
let kDefaultRadius: Double = 32000

extension ExploreDatabaseSyncManager.State {
    var objcState: ExploreDashObjcWrapper.SyncState {
        switch self {
        case .inititialing: return .inititialing
        case .syncing: return .syncing
        case .fetchingInfo: return .fetchingInfo
        case .synced: return .synced
        case .error: return .error
        }
    }
}

// MARK: - ExploreDashObjcWrapper

@objc
public class ExploreDashObjcWrapper: NSObject {
    @objc
    public enum SyncState: Int {
        case inititialing
        case fetchingInfo
        case syncing
        case synced
        case error
    }

    @objc
    public class func configure() {
        do {
            try ExploreDash.configure()

            #if PIGGYCARDS_ENABLED
            // Initialize GeoRestrictionService to detect user's country early
            // This enables filtering PiggyCards for users in restricted regions (Russia/Cuba)
            Task { @MainActor in
                await GeoRestrictionService.shared.checkRestriction()
            }
            #endif
        } catch {
            print(error)
            // Do something
        }
    }

    @objc public class var syncState: ExploreDashObjcWrapper.SyncState {
        ExploreDash.shared.syncState.objcState
    }

    @objc public class var lastServerUpdateDate: Date {
        ExploreDash.shared.lastServerUpdateDate
    }

    @objc public class var lastSyncTryDate: Date? {
        ExploreDash.shared.lastSyncTryDate
    }

    @objc public class var lastFailedSyncDate: Date? {
        ExploreDash.shared.lastFailedSyncDate
    }

    #if PIGGYCARDS_ENABLED
    /// Check geo-restriction status. Call this when the app becomes active to log location info.
    @objc public class func checkGeoRestriction() {
        Task { @MainActor in
            await GeoRestrictionService.shared.checkRestriction()
        }
    }
    #endif
}

// MARK: - ExploreDash

public class ExploreDash {
    static var distanceFormatter: Foundation.MeasurementFormatter = {
        var formatter = MeasurementFormatter()
        formatter.locale = Locale.current
        formatter.unitOptions = .naturalScale
        formatter.numberFormatter.maximumFractionDigits = 1
        formatter.numberFormatter.minimumFractionDigits = 1
        return formatter
    }()

    private var isConfigured = false

    private var databaseSyncManager: ExploreDatabaseSyncManager!
    private var databaseConnection: ExploreDatabaseConnection!

    var merchantDAO: MerchantDAO!
    var atmDAO: AtmDAO!

    private func configure() throws {
        guard !isConfigured else { return }

        try prepareDatabase()

        databaseConnection = ExploreDatabaseConnection()
        try databaseConnection.connect()

        databaseSyncManager = ExploreDatabaseSyncManager.share
        databaseSyncManager.start()

        merchantDAO = MerchantDAO(dbConnection: databaseConnection)
        atmDAO = AtmDAO(dbConnection: databaseConnection)

        isConfigured = true
    }

    private func prepareDatabase() throws {
        let destinationPath = FileManager.documentsDirectoryURL
            .appendingPathComponent(kExploreDashDatabaseName)

        removeCurrentDatabaseIfNeeded()

        let isFileExists = FileManager.default.fileExists(atPath: destinationPath.path)
        guard !isFileExists else { 
            // Check if existing database has old schema and remove it
            if ExploreDatabaseConnection.hasOldMerchantIdSchema(at: destinationPath) {
                try? FileManager.default.removeItem(at: destinationPath)
                // Don't copy bundled database as it also has old schema
                // Wait for new database to be downloaded
                return
            }
            return 
        }

        guard let dbURL = Bundle.main.url(forResource: "explore", withExtension: "db") else {
            throw ExploreDatabaseConnectionError.fileNotFound
        }
        
        // Check if bundled database has old schema before copying
        if ExploreDatabaseConnection.hasOldMerchantIdSchema(at: dbURL) {
            // Don't copy bundled database with old schema
            // Wait for new database to be downloaded
            return
        }

        try FileManager.default.copyItem(at: dbURL, to: destinationPath)

        ExploreDatabaseSyncManager.share.exploreDatabaseLastVersion = bundleExploreDatabaseSyncTime
        ExploreDatabaseSyncManager.share.exploreDatabaseLastSyncTimestamp = bundleExploreDatabaseSyncTime
    }

    private func removeCurrentDatabaseIfNeeded() {
        let destinationPath = FileManager.documentsDirectoryURL.appendingPathComponent(kExploreDashDatabaseName)
        var isDirectory: ObjCBool = true

        guard FileManager.default.fileExists(atPath: destinationPath.path, isDirectory: &isDirectory) else { return }

        /// Remove if it's a dirrectory
        if isDirectory.boolValue {
            try? FileManager.default.removeItem(at: destinationPath)
        }

        /// Remove if bundled version is newer than last downloaded
        if ExploreDatabaseSyncManager.share.exploreDatabaseLastVersion < bundleExploreDatabaseSyncTime {
            try? FileManager.default.removeItem(at: destinationPath)
        }
    }

    public static let shared = ExploreDash()
}

extension ExploreDash {
    func onlineMerchants(query: String?, onlineOnly: Bool, paymentMethods: [PointOfUseListFilters.SpendingOptions]?,
                         sortBy: PointOfUseListFilters.SortBy?, userPoint: CLLocationCoordinate2D?, country: String? = nil,
                         denominationType: PointOfUseListFilters.DenominationType?, offset: Int = 0,
                         completion: @escaping (Swift.Result<PaginationResult<ExplorePointOfUse>, Error>) -> Void) {
        merchantDAO.onlineMerchants(query: query, onlineOnly: onlineOnly, userPoint: userPoint, sortBy: sortBy, paymentMethods: paymentMethods, country: country, denominationType: denominationType, offset: offset, completion: completion)
    }

    func nearbyMerchants(by query: String?, in bounds: ExploreMapBounds?, userPoint: CLLocationCoordinate2D?,
                         paymentMethods: [PointOfUseListFilters.SpendingOptions]?, sortBy: PointOfUseListFilters.SortBy?, territory: Territory?, denominationType: PointOfUseListFilters.DenominationType?, offset: Int = 0,
                         completion: @escaping (Swift.Result<PaginationResult<ExplorePointOfUse>, Error>) -> Void) {
        merchantDAO.nearbyMerchants(by: query, in: bounds, userPoint: userPoint, paymentMethods: paymentMethods, sortBy: sortBy, territory: territory, denominationType: denominationType, offset: offset, completion: completion)
    }

    func allMerchants(by query: String?, in bounds: ExploreMapBounds?, userPoint: CLLocationCoordinate2D?,
                      paymentMethods: [PointOfUseListFilters.SpendingOptions]?,
                      sortBy: PointOfUseListFilters.SortBy?,
                      territory: Territory?, country: String? = nil,
                      denominationType: PointOfUseListFilters.DenominationType?, offset: Int = 0,
                      completion: @escaping (Swift.Result<PaginationResult<ExplorePointOfUse>, Error>) -> Void) {
        merchantDAO.allMerchants(by: query, in: bounds, userPoint: userPoint, paymentMethods: paymentMethods, sortBy: sortBy, territory: territory, country: country, denominationType: denominationType, offset: offset, completion: completion)
    }

    func merchantPhysicalLocations(in bounds: ExploreMapBounds, center: CLLocationCoordinate2D,
                                   paymentMethods: [PointOfUseListFilters.SpendingOptions]?,
                                   denominationType: PointOfUseListFilters.DenominationType?,
                                   country: String? = nil,
                                   completion: @escaping (Swift.Result<[ExplorePointOfUse], Error>) -> Void) {
        merchantDAO.physicalLocations(in: bounds, center: center, paymentMethods: paymentMethods,
                                      denominationType: denominationType, country: country, completion: completion)
    }

    func allLocations(for merchantId: String, in bounds: ExploreMapBounds?, userPoint: CLLocationCoordinate2D?, offset: Int = 0,
                      completion: @escaping (Swift.Result<PaginationResult<ExplorePointOfUse>, Error>) -> Void) {
        merchantDAO.allLocations(for: merchantId, in: bounds, userPoint: userPoint, offset: offset, completion: completion)
    }

    func allLocationsCount(for merchantId: String, in bounds: ExploreMapBounds?, userPoint: CLLocationCoordinate2D?,
                           completion: @escaping (Swift.Result<Int, Error>) -> Void) {
        merchantDAO.allLocationsCount(for: merchantId, in: bounds, userPoint: userPoint, completion: completion)
    }

    func fetchCountriesForMerchants(completion: @escaping (Swift.Result<[String], Error>) -> Void) {
        merchantDAO.countries(completion: completion)
    }

    func fetchTerritoriesForMerchants(completion: @escaping (Swift.Result<[Territory], Error>) -> Void) {
        merchantDAO.territories(completion: completion)
    }

    func fetchTerritoriesForAtms(completion: @escaping (Swift.Result<[Territory], Error>) -> Void) {
        atmDAO.territories(completion: completion)
    }
}

extension ExploreDash {
    func atms(query: String?, in types: [ExplorePointOfUse.Atm.`Type`]?, in bounds: ExploreMapBounds?,
              userPoint: CLLocationCoordinate2D?, with filters: PointOfUseListFilters?, offset: Int = 0,
              completion: @escaping (Swift.Result<PaginationResult<ExplorePointOfUse>, Error>) -> Void) {
        let filters: [PointOfUseDAOFilterKey: Any?] = [
            .query: query,
            .types: types,
            .bounds: bounds,
            .userLocation: userPoint,
            .territory: filters?.territory
        ]

        atmDAO.items(filters: filters, offset: offset, completion: completion)
    }
}

extension ExploreDash {
    var lastServerUpdateDate: Date {
        ExploreDatabaseSyncManager.share.lastServerUpdateDate
    }

    var syncState: ExploreDatabaseSyncManager.State {
        ExploreDatabaseSyncManager.share.syncState
    }

    var lastSyncTryDate: Date? {
        switch syncState {
        case .synced(let date):
            return date
        default:
            return nil
        }
    }

    var lastFailedSyncDate: Date? {
        switch syncState {
        case .error(let date, _):
            return date
        default:
            return nil
        }
    }
}

extension ExploreDash {
    public class func configure() throws {
        try ExploreDash.shared.configure()
    }
}

extension BinaryInteger {
    var degreesToRadians: CGFloat { CGFloat(self) * .pi / 180 }
}

extension FloatingPoint {
    var degreesToRadians: Self { self * .pi / 180 }
    var radiansToDegrees: Self { self * 180 / .pi }
}
