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
import SQLite

private let logger = AppLogger(category: "merchant-dao")

private typealias Expression = SQLite.Expression

// MARK: - MerchantDAO

class MerchantDAO: PointOfUseDAO {
    typealias Item = ExplorePointOfUse

    private let connection: ExploreDatabaseConnection

    let serialQueue = DispatchQueue(label: "org.dashfoundation.dashpaytnt.explore.serial.queue")

    private var cachedTerritories: [Territory] = []

    /// The providers offered on this network and in this region; read once per public call. Injectable so a
    /// test does not race the geo check that writes the PiggyCards restriction.
    private let offeredProviders: () -> OfferedGiftCardProviders

    init(dbConnection: ExploreDatabaseConnection,
         offeredProviders: @escaping () -> OfferedGiftCardProviders = OfferedGiftCardProviders.current) {
        connection = dbConnection
        self.offeredProviders = offeredProviders
    }

    /// Extracts sourceId from a database row, handling String, Int64, Int types and nil/empty values
    /// - Parameters:
    ///   - row: The database row (Statement.Element)
    ///   - index: The column index for sourceId
    /// - Returns: The sourceId as a String, or nil if missing/empty/invalid
    private func extractSourceId(from row: Statement.Element, at index: Int) -> String? {
        guard row.count > index else { return nil }

        if let sourceId = row[index] as? String, !sourceId.isEmpty {
            return sourceId
        } else if let sourceId = row[index] as? Int64 {
            return String(sourceId)
        } else if let sourceId = row[index] as? Int {
            return String(sourceId)
        } else if let sourceId = row[index] {
            let stringValue = String(describing: sourceId)
            if stringValue == "<null>" || stringValue == "nil" {
                return nil
            }
            return stringValue
        }

        return nil
    }

    func items(filters: PointOfUseDAOFilters, offset: Int?,
               completion: @escaping (Swift.Result<PaginationResult<Item>, Error>) -> Void) { }

    // TODO: Refactor: Use a data struct for filters and sorting
    func items(query: String?,
               bounds: ExploreMapBounds?,
               userLocation: CLLocationCoordinate2D?,
               types: [ExplorePointOfUse.Merchant.`Type`],
               paymentMethods: [PointOfUseListFilters.SpendingOptions]?,
               sortBy: PointOfUseListFilters.SortBy?,
               territory: Territory?,
               denominationType: PointOfUseListFilters.DenominationType?,
               offset: Int,
               completion: @escaping (Swift.Result<PaginationResult<Item>, Error>) -> Void) {
        serialQueue.async { [weak self] in
            guard let wSelf = self else { return }

            let merchantTable = Table("merchant")
            let name = ExplorePointOfUse.name
            let offered = wSelf.offeredProviders()
            let queryFilter = wSelf.merchantQueryFilter(query: query, bounds: bounds, types: types,
                                                        paymentMethods: paymentMethods,
                                                        denominationType: denominationType,
                                                        territory: territory, offered: offered)

            var query = merchantTable
                .select(merchantTable[*])
                .filter(queryFilter)

            // Collapse the location rows to one row per merchant. When the user's location is
            // known, SQLite picks the location closest to the user: in an aggregate query with a
            // single MIN() in the result set, bare columns take their values from the row where
            // the minimum occurs. WARNING: that guarantee requires exactly ONE aggregate function
            // in the query — adding another (e.g. a COUNT(*) location counter) silently reverts
            // bare columns to arbitrary rows per merchant. The distance is an equirectangular
            // approximation in meters — accurate enough for ranking and radius filtering at the
            // app's search scales.
            var hasDistanceColumn = false

            if let anchorLatitude = userLocation?.latitude, let anchorLongitude = userLocation?.longitude {
                let metersPerLatitudeDegree = 111_111.0
                let metersPerLongitudeDegree = 111_111.0 * cos(anchorLatitude * .pi / 180)
                let distanceSq =
                    "((latitude - \(anchorLatitude)) * \(metersPerLatitudeDegree) * (latitude - \(anchorLatitude)) * \(metersPerLatitudeDegree) + " +
                    "(longitude - \(anchorLongitude)) * \(metersPerLongitudeDegree) * (longitude - \(anchorLongitude)) * \(metersPerLongitudeDegree))"

                query = merchantTable
                    .select(merchantTable[*], Expression<Double?>(literal: "MIN(\(distanceSq)) AS minDistanceSq"))
                    .filter(queryFilter)
                hasDistanceColumn = true

                if let bounds {
                    // The WHERE clause only pre-filters with a generous rectangle; enforce the real
                    // circular radius on each merchant's closest location here. Groups with a NULL
                    // distance are online merchants without coordinates — keep them, the bounds
                    // filter above already decided whether online rows belong in the result.
                    let radius = wSelf.circularFilterRadius(for: bounds)
                    let having = Expression<Bool>(literal: "(minDistanceSq IS NULL OR minDistanceSq <= \(radius * radius))")
                    query = query.group([ExplorePointOfUse.merchantId], having: having)
                } else {
                    query = query.group([ExplorePointOfUse.merchantId])
                }
            } else {
                query = query.group([ExplorePointOfUse.merchantId])
            }

            // Closest locations first; merchants without coordinates (online) go last.
            let distanceOrdering = Expression<Bool>(literal: "minDistanceSq IS NULL, minDistanceSq ASC")
            let nameOrdering = name.collate(.nocase).asc
            // The best discount among the shown entries of the providers in the filter; a merchant with none of
            // those (a Dash merchant, no provider row) keeps its merchant-level one. The inner MAX belongs to the
            // subquery, so the outer query still has its single MIN.
            // With one card type checked, only the shown entries of that type count.
            let filterProviders = Self.providersInFilter(paymentMethods, offered: offered)
            let filterCardTypes = Self.cardTypesInFilter(denominationType)
            let ofCheckedType = filterCardTypes.map { " AND shown.denominationsType IN (\(Self.sqlList($0)))" } ?? ""
            let discountOrdering = Expression<Int?>(literal: "COALESCE((SELECT MAX(shown.savingsPercentage) FROM gift_card_providers shown WHERE shown.merchantId = merchant.merchantId AND shown.rowid IN (\(Self.shownEntryRowIds(of: filterProviders)))\(ofCheckedType)), merchant.savingsPercentage)").desc

            if let sortBy {
                switch sortBy {
                case .name:
                    query = query.order(nameOrdering)
                case .distance:
                    if hasDistanceColumn {
                        query = query.order([distanceOrdering, nameOrdering])
                    } else {
                        query = query.order(nameOrdering)
                    }
                case .discount:
                    query = query.order([discountOrdering, nameOrdering])
                }
            } else if bounds == nil && types.count == 3 {
                // "All" tab default: online merchants first, then mixed, then physical — by name.
                // The grouping above still represents each merchant by its closest location.
                let typeOrdering = Expression<Void>(literal: """
                    CASE
                        WHEN type = 'online' THEN 1
                        WHEN type = 'physical' THEN 3
                        WHEN type = 'both' THEN 2
                    END
                    ASC
                    """)

                query = query.order([typeOrdering, nameOrdering])
            } else if hasDistanceColumn {
                query = query.order([distanceOrdering, nameOrdering])
            } else {
                query = query.order(nameOrdering)
            }

            query = query.limit(pageLimit, offset: offset)

            do {
                var items: [ExplorePointOfUse] = try wSelf.connection.execute(query: query, operation: "merchant items")

                items = wSelf.enrichedWithGiftCardProviders(items, offered: offered, filterProviders: filterProviders,
                                                            filterCardTypes: filterCardTypes)

                completion(.success(PaginationResult(items: items, offset: offset)))
            } catch {
                logger.error("MerchantDAO: items failed: \(error)")
                completion(.failure(error))
            }
        }
    }

    /// Explore provider ids as a quoted SQL list.
    private static func sqlList<Ids: Sequence>(_ ids: Ids) -> String where Ids.Element == String {
        ids.sorted().map { "'" + $0.replacingOccurrences(of: "'", with: "''") + "'" }.joined(separator: ", ")
    }

    /// The providers whose entries answer the discount and card type questions: those checked in the filter, or every
    /// offered one when none is checked or there is no payment filter.
    private static func providersInFilter(_ paymentMethods: [PointOfUseListFilters.SpendingOptions]?,
                                          offered: OfferedGiftCardProviders) -> Set<GiftCardProvider> {
        let checked = Set((paymentMethods.map(offered.offeredPaymentTypes) ?? []).compactMap { $0.giftCardProvider })
        return checked.isEmpty ? offered.providers : checked
    }

    /// A provider row an entry can be shown from: a merchant's, enabled, with the savings and card type the
    /// enrichment needs. The merchant check keeps a NULL out of the lists read by `NOT IN`, where it would match
    /// no merchant at all.
    private static let usableEntry = "merchantId IS NOT NULL AND active = 1 AND savingsPercentage IS NOT NULL AND denominationsType IS NOT NULL"

    /// The row ids of the entries the merchants are shown with: one usable row per merchant and provider of
    /// `providers`, the one `CardsRelayEntryPicker` keeps for CardsRelay and `Merchant.entry(for:)` returns for
    /// the others. The bare `rowid` beside `MIN` is the one of the row with the smallest key. No window function:
    /// it made the discount sort and the card type filter half as slow again.
    /// The key packs the fields into one integer: the savings weigh `* 1000000`, so a `rowid` of 1,000,000 or more
    /// would let a lower-savings row win. `gift_card_providers` holds a few hundred rows per network.
    private static func shownEntryRowIds(of providers: Set<GiftCardProvider>) -> String {
        providers.map { provider -> String in
            let bestSavings = "-savingsPercentage * 1000000"
            let key: String
            switch provider {
            case .cardsRelay:
                key = "(denominationsType NOT IN (\(sqlList(DenominationType.rangeValues)))) * 100000000000 + savingsPercentage * 1000000"
            case .ctx:
                key = bestSavings
            #if PIGGYCARDS_ENABLED
            case .piggyCards:
                key = bestSavings
            #endif
            }
            return "SELECT id FROM (SELECT rowid AS id, MIN(\(key) + rowid) FROM gift_card_providers WHERE lower(provider) IN (\(sqlList(provider.exploreIds))) AND \(usableEntry) GROUP BY merchantId)"
        }
        .sorted()
        .joined(separator: " UNION ALL ")
    }

    /// The card types the filter narrows to; nil when it does not narrow by type.
    private static func cardTypesInFilter(_ type: PointOfUseListFilters.DenominationType?) -> [String]? {
        switch type {
        case .fixed: return [DenominationType.Fixed.rawValue]
        case .flexible: return DenominationType.rangeValues
        case .both, nil: return nil
        }
    }

    /// Dash merchants, and gift card merchants with a shown entry of `providers` of this card type. A merchant
    /// with no such entry at all (no provider row, unknown provider text) is read by its merchant-level type.
    private static func denominationFilter(_ types: [String], providers: Set<GiftCardProvider>) -> Expression<Bool> {
        let list = sqlList(types)
        let shown = "SELECT merchantId FROM gift_card_providers WHERE rowid IN (\(shownEntryRowIds(of: providers)))"
        return Expression<Bool>(literal: "(paymentMethod = 'dash' OR merchantId IN (\(shown) AND denominationsType IN (\(list))) OR (merchantId NOT IN (\(shown)) AND denominationsType IN (\(list))))")
    }

    /// Builds the shared WHERE clause for merchant queries: name search, merchant types,
    /// payment/provider filters, nothing-to-buy exclusions, denomination type and
    /// the territory-or-bounds region filter.
    private func merchantQueryFilter(query: String?,
                                     bounds: ExploreMapBounds?,
                                     types: [ExplorePointOfUse.Merchant.`Type`],
                                     paymentMethods: [PointOfUseListFilters.SpendingOptions]?,
                                     denominationType: PointOfUseListFilters.DenominationType?,
                                     territory: Territory?,
                                     offered: OfferedGiftCardProviders) -> Expression<Bool> {
        let name = ExplorePointOfUse.name
        let typeColumn = ExplorePointOfUse.type
        let paymentMethodColumn = ExplorePointOfUse.paymentMethod
        let territoryColumn = ExplorePointOfUse.territory

        var queryFilter = Expression<Bool>(value: true)

        // Add query
        if let query {
            queryFilter = queryFilter && name.like("%\(query)%")
        }

        queryFilter = queryFilter && types.map { $0.rawValue }.contains(typeColumn) // Add types

        // Add payment methods
        if let methods = paymentMethods.map(offered.offeredPaymentTypes) {
            var tempMethods: [ExplorePointOfUse.Merchant.PaymentMethod] = []

            if methods.contains(PointOfUseListFilters.SpendingOptions.dash) {
                tempMethods.append(ExplorePointOfUse.Merchant.PaymentMethod.dash)
            }

            // The provider options checked in the filter, and all the options offered to this wallet user
            // (build, network and region): a provider not offered has no option (ADR-0109).
            let providerOptions = offered.filterProviderOptions
            let checkedOptions = providerOptions.filter { methods.contains($0) }

            if !checkedOptions.isEmpty {
                tempMethods.append(ExplorePointOfUse.Merchant.PaymentMethod.giftCard)
            }

            queryFilter = queryFilter && tempMethods.map { $0.rawValue }.contains(paymentMethodColumn)

            // With only some of the gift card providers selected, a gift card merchant needs an active entry of one
            // of them; «Pay with Dash» adds its own merchants and does not widen the gift card ones (MO-1183).
            let isSubset = checkedOptions.count < providerOptions.count
            if isSubset && !checkedOptions.isEmpty {
                let providerList = Self.sqlList(checkedOptions.compactMap { $0.giftCardProvider }.flatMap { $0.exploreIds })
                var providerFilter = Expression<Bool>(literal: "merchantId IN (SELECT merchantId FROM gift_card_providers WHERE lower(provider) IN (\(providerList)) AND \(Self.usableEntry))")
                if methods.contains(PointOfUseListFilters.SpendingOptions.dash) {
                    providerFilter = paymentMethodColumn == "dash" || providerFilter
                }
                queryFilter = queryFilter && providerFilter
            }
        }

        // Hide a gift card merchant that nothing can be bought from here: its rows name known providers, and none
        // of them is an active entry of an offered one (CardsRelay on mainnet, PiggyCards in a restricted region or
        // in a build without it, a disabled entry). A merchant with no provider row, or with a row of unknown text,
        // stays. The ids are app constants, quoted as literals.
        let offeredList = Self.sqlList(offered.offeredExploreIds)
        let knownList = Self.sqlList(offered.offeredExploreIds.union(offered.notOfferedExploreIds))
        queryFilter = queryFilter && Expression<Bool>(literal: "(paymentMethod = 'dash' OR merchantId NOT IN (SELECT merchantId FROM gift_card_providers WHERE merchantId IS NOT NULL AND lower(provider) IN (\(knownList))) OR merchantId IN (SELECT merchantId FROM gift_card_providers WHERE lower(provider) NOT IN (\(knownList)) OR (lower(provider) IN (\(offeredList)) AND \(Self.usableEntry))))")

        // Add denomination type filter (only applies to gift card merchants)
        if let cardTypes = Self.cardTypesInFilter(denominationType) {
            let filterProviders = Self.providersInFilter(paymentMethods, offered: offered)
            queryFilter = queryFilter && Self.denominationFilter(cardTypes, providers: filterProviders)
        }

        if let territory {
            queryFilter = queryFilter && territoryColumn.like(territory)
        } else if let bounds {
            // Make the rectangular bounds more generous to ensure we don't exclude locations
            // that should be within the circular radius. Add 50% buffer to each dimension.
            let latBuffer = (bounds.neCoordinate.latitude - bounds.swCoordinate.latitude) * 0.5
            let lonBuffer = (bounds.neCoordinate.longitude - bounds.swCoordinate.longitude) * 0.5

            let expandedSWLat = bounds.swCoordinate.latitude - latBuffer
            let expandedNELat = bounds.neCoordinate.latitude + latBuffer
            let expandedSWLon = bounds.swCoordinate.longitude - lonBuffer
            let expandedNELon = bounds.neCoordinate.longitude + lonBuffer

            // Build the bounds filter for physical locations
            let physicalBoundsFilter = Expression<Bool>(literal: "latitude > \(expandedSWLat)") &&
                Expression<Bool>(literal: "latitude < \(expandedNELat)") &&
                Expression<Bool>(literal: "longitude > \(expandedSWLon)") &&
                Expression<Bool>(literal: "longitude < \(expandedNELon)")

            // If we're querying for online merchants (e.g., "All" tab), include them regardless of bounds
            // Online merchants don't have physical locations so they shouldn't be filtered by bounds
            if types.contains(.online) {
                let boundsFilter = physicalBoundsFilter || Expression<Bool>(literal: "type = 'online'")
                queryFilter = queryFilter && boundsFilter
            } else {
                // For nearby tab (physical only), just use the bounds filter
                queryFilter = queryFilter && physicalBoundsFilter
            }
        }

        return queryFilter
    }

    /// Attaches gift card provider info to every gift-card merchant in `items`, using a fresh offered snapshot.
    func enrichedWithGiftCardProviders(_ items: [ExplorePointOfUse]) -> [ExplorePointOfUse] {
        enrichedWithGiftCardProviders(items, offered: offeredProviders())
    }

    /// Attaches the entries of the offered providers to every gift-card merchant in `items`, in explore row
    /// order, with one CardsRelay entry per merchant.
    func enrichedWithGiftCardProviders(_ items: [ExplorePointOfUse],
                                       offered: OfferedGiftCardProviders,
                                       filterProviders: Set<GiftCardProvider>? = nil,
                                       filterCardTypes: [String]? = nil) -> [ExplorePointOfUse] {
        var items = items

        let offeredIds = offered.offeredExploreIds.sorted()
        let placeholders = offeredIds.map { _ in "?" }.joined(separator: ", ")
        let providersQuery = """
            SELECT provider, savingsPercentage, denominationsType, sourceId, active FROM gift_card_providers
            WHERE merchantId = ? AND lower(provider) IN (\(placeholders))
            ORDER BY rowid
        """
        // Logged once after the loop: a failure here repeats for every merchant on the page.
        var databaseMissing = false
        var failedMerchants = 0
        var firstError: Error?
        for (index, item) in items.enumerated() {
            if let merchant = item.merchant, merchant.paymentMethod == .giftCard {
                do {
                    guard let db = self.connection.db else {
                        databaseMissing = true
                        continue
                    }

                    let bindings: [Binding?] = [merchant.merchantId] + offeredIds
                    let statement = try db.prepare(providersQuery, bindings)
                    var rows: [ExplorePointOfUse.Merchant.GiftCardProviderInfo] = []

                    while let row = try statement.failableNext() {
                        // Access columns by index
                        let providerId = row[0] as? String
                        let savingsPercentage = row[1] as? Int64
                        let denominationsType = row[2] as? String

                        if let providerId = providerId,
                           let savingsPercentage = savingsPercentage,
                           let denominationsType = denominationsType {
                            // 1 / 0 mark the entry enabled / disabled; NULL or any other value is unreadable.
                            let isEnabled: Bool?
                            switch row[4] as? Int64 {
                            case 1: isEnabled = true
                            case 0: isEnabled = false
                            default: isEnabled = nil
                            }

                            rows.append(ExplorePointOfUse.Merchant.GiftCardProviderInfo(
                                providerId: providerId,
                                savingsPercentage: Int(savingsPercentage),
                                denominationsType: denominationsType,
                                sourceId: self.extractSourceId(from: row, at: 3),
                                isEnabled: isEnabled
                            ))
                        }
                    }

                    let (providers, duplicateNote) = Self.keepingOneCardsRelayEntry(rows)

                    if !providers.isEmpty {
                        // Create updated merchant with providers
                        var updatedMerchant = ExplorePointOfUse.Merchant(
                            merchantId: merchant.merchantId,
                            paymentMethod: merchant.paymentMethod,
                            type: merchant.type,
                            deeplink: merchant.deeplink,
                            savingsBasisPoints: merchant.savingsBasisPoints,
                            denominationsType: merchant.denominationsType,
                            denominations: merchant.denominations,
                            redeemType: merchant.redeemType,
                            giftCardProviders: providers
                        )
                        updatedMerchant.duplicateNote = duplicateNote
                        updatedMerchant.filterProviders = filterProviders
                        updatedMerchant.filterCardTypes = filterCardTypes

                        // Create updated ExplorePointOfUse
                        let updatedItem = ExplorePointOfUse(
                            id: item.id,
                            name: item.name,
                            category: .merchant(updatedMerchant),
                            active: item.active,
                            city: item.city,
                            territory: item.territory,
                            address1: item.address1,
                            address2: item.address2,
                            address3: item.address3,
                            address4: item.address4,
                            latitude: item.latitude,
                            longitude: item.longitude,
                            website: item.website,
                            phone: item.phone,
                            logoLocation: item.logoLocation,
                            coverImage: item.coverImage,
                            source: item.source
                        )

                        items[index] = updatedItem
                    }
                } catch {
                    // If we can't fetch providers, just continue with empty providers
                    failedMerchants += 1
                    if firstError == nil { firstError = error }
                }
            }
        }

        if databaseMissing {
            logger.warning("MerchantDAO: database connection is nil; gift card providers not attached")
        }
        if let firstError {
            logger.warning(
                "MerchantDAO: gift card providers not fetched for \(failedMerchants) merchant(s); first: \(firstError)")
        }

        return items
    }

    /// Keeps the entry `CardsRelayEntryPicker` chooses among the CardsRelay entries, at its own position among
    /// the rows, and drops the other CardsRelay entries; entries of other providers stay as they are.
    private static func keepingOneCardsRelayEntry(
        _ rows: [ExplorePointOfUse.Merchant.GiftCardProviderInfo]
    ) -> ([ExplorePointOfUse.Merchant.GiftCardProviderInfo], CardsRelayEntryPicker.DuplicateNote?) {
        func isCardsRelay(_ info: ExplorePointOfUse.Merchant.GiftCardProviderInfo) -> Bool {
            info.providerId.lowercased() == CardsRelayConstants.exploreProviderId.lowercased()
        }

        let cardsRelayRows = rows.filter(isCardsRelay)
        guard cardsRelayRows.count > 1, let picked = CardsRelayEntryPicker.pick(from: cardsRelayRows) else {
            return (rows, nil)
        }

        // Rows equal in every field are interchangeable, and the picker keeps the earlier of a tie, so the
        // first equal row is the kept one.
        let keptIndex = rows.firstIndex { row in
            isCardsRelay(row) && row.savingsPercentage == picked.kept.savingsPercentage
                && row.denominationsType == picked.kept.denominationsType && row.sourceId == picked.kept.sourceId
                && row.isEnabled == picked.kept.isEnabled
        }
        let kept = rows.enumerated().filter { offset, row in !isCardsRelay(row) || offset == keptIndex }.map { $0.element }
        return (kept, picked.note)
    }
}

extension MerchantDAO {
    private struct ExpandedBounds {
        let swLat: Double
        let neLat: Double
        let swLon: Double
        let neLon: Double
    }

    private func expandedCoordinates(for bounds: ExploreMapBounds) -> ExpandedBounds {
        let latBuffer = (bounds.neCoordinate.latitude - bounds.swCoordinate.latitude) * 0.5
        let lonBuffer = (bounds.neCoordinate.longitude - bounds.swCoordinate.longitude) * 0.5

        return ExpandedBounds(
            swLat: bounds.swCoordinate.latitude - latBuffer,
            neLat: bounds.neCoordinate.latitude + latBuffer,
            swLon: bounds.swCoordinate.longitude - lonBuffer,
            neLon: bounds.neCoordinate.longitude + lonBuffer
        )
    }

    private func circularFilterRadius(for bounds: ExploreMapBounds) -> Double {
        let latDiff = bounds.neCoordinate.latitude - bounds.swCoordinate.latitude
        let lonDiff = bounds.neCoordinate.longitude - bounds.swCoordinate.longitude
        return min(latDiff, lonDiff) * 111000 / 2
    }

    private func coordinateValue(from rawValue: Any?) -> Double? {
        if let value = rawValue as? Double {
            return value
        }

        if let value = rawValue as? Int64 {
            return Double(value)
        }

        return nil
    }

    func onlineMerchants(query: String?, onlineOnly: Bool, userPoint: CLLocationCoordinate2D?, sortBy: PointOfUseListFilters.SortBy?,
                         paymentMethods: [PointOfUseListFilters.SpendingOptions]?, denominationType: PointOfUseListFilters.DenominationType?, offset: Int = 0,
                         completion: @escaping (Swift.Result<PaginationResult<ExplorePointOfUse>, Error>) -> Void) {
        // When onlineOnly is true, only include pure online merchants
        // When onlineOnly is false, include both online and onlineAndPhysical merchants
        let types: [ExplorePointOfUse.Merchant.`Type`] = onlineOnly ? [.online] : [.online, .onlineAndPhysical]

        items(query: query, bounds: nil, userLocation: userPoint, types: types,
              paymentMethods: paymentMethods, sortBy: sortBy, territory: nil, denominationType: denominationType, offset: offset, completion: completion)
    }

    func nearbyMerchants(by query: String?, in bounds: ExploreMapBounds?, userPoint: CLLocationCoordinate2D?,
                         paymentMethods: [PointOfUseListFilters.SpendingOptions]?, sortBy: PointOfUseListFilters.SortBy?, territory: Territory?, denominationType: PointOfUseListFilters.DenominationType?, offset: Int = 0,
                         completion: @escaping (Swift.Result<PaginationResult<ExplorePointOfUse>, Error>) -> Void) {
        items(query: query, bounds: bounds, userLocation: userPoint, types: [.physical, .onlineAndPhysical],
              paymentMethods: paymentMethods, sortBy: sortBy, territory: territory, denominationType: denominationType, offset: offset, completion: completion)
    }

    func allMerchants(by query: String?, in bounds: ExploreMapBounds?, userPoint: CLLocationCoordinate2D?,
                      paymentMethods: [PointOfUseListFilters.SpendingOptions]?, sortBy: PointOfUseListFilters.SortBy?, territory: Territory?, denominationType: PointOfUseListFilters.DenominationType?, offset: Int = 0,
                      completion: @escaping (Swift.Result<PaginationResult<ExplorePointOfUse>, Error>) -> Void) {
        items(query: query, bounds: bounds, userLocation: userPoint, types: [.online, .onlineAndPhysical, .physical], paymentMethods: paymentMethods, sortBy: sortBy, territory: territory, denominationType: denominationType, offset: offset,
              completion: completion)
    }

    func allLocations(for merchantId: String, in bounds: ExploreMapBounds?, userPoint: CLLocationCoordinate2D?, offset: Int = 0,
                      completion: @escaping (Swift.Result<PaginationResult<ExplorePointOfUse>, Error>) -> Void) {
        serialQueue.async { [weak self] in
            guard let wSelf = self else { return }

            let merchantTable = Table("merchant")
            let merchantIdColumn = ExplorePointOfUse.merchantId

            var queryFilter = Expression<Bool>(value: true)

            queryFilter = queryFilter && Expression<Bool>(merchantIdColumn == merchantId)

            if let bounds {
                let expandedBounds = wSelf.expandedCoordinates(for: bounds)

                let boundsFilter = Expression<Bool>(literal: "latitude > \(expandedBounds.swLat)") &&
                    Expression<Bool>(literal: "latitude < \(expandedBounds.neLat)") &&
                    Expression<Bool>(literal: "longitude > \(expandedBounds.swLon)") &&
                    Expression<Bool>(literal: "longitude < \(expandedBounds.neLon)")

                queryFilter = queryFilter && boundsFilter
            }

            var query = merchantTable
                .select(merchantTable[*])
                .filter(queryFilter)

            var distanceSorting = Expression<Bool>(value: true)

            if let userLocation = userPoint {
                let anchorLatitude = userLocation.latitude
                let anchorLongitude = userLocation.longitude

                distanceSorting =
                    Expression<Bool>(literal: "ABS(latitude-\(anchorLatitude)) + ABS(longitude - \(anchorLongitude)) ASC")
            }

            // Stable secondary sort (id) so offset pagination is deterministic across pages.
            query = query.order([distanceSorting, ExplorePointOfUse.id])
            query = query.limit(pageLimit, offset: offset)

            do {
                var items: [ExplorePointOfUse] = try wSelf.connection.execute(query: query, operation: "merchant allLocations")

                // Apply circular distance filtering if we have bounds and a user location
                // This ensures that "Show all locations" respects radius filtering from the Nearby tab
                if let bounds = bounds, let userLocation = userPoint {
                    let userCLLocation = CLLocation(latitude: userLocation.latitude, longitude: userLocation.longitude)

                    let filterRadius = wSelf.circularFilterRadius(for: bounds)

                    items = items.filter { item in
                        guard let lat = item.latitude, let lon = item.longitude else { return false }
                        let distance = userCLLocation.distance(from: CLLocation(latitude: lat, longitude: lon))
                        return distance <= filterRadius
                    }
                }

                items = wSelf.enrichedWithGiftCardProviders(items, offered: wSelf.offeredProviders())

                completion(.success(PaginationResult(items: items, offset: offset)))
            } catch {
                logger.error("MerchantDAO: allLocations failed: \(error)")
                completion(.failure(error))
            }
        }
    }

    /// Feeds the map: every physical location inside `bounds`, closest `limit` to `center`
    /// first — mirroring Android, where the map shows individual locations while the list
    /// shows one row per merchant.
    func physicalLocations(in bounds: ExploreMapBounds,
                           center: CLLocationCoordinate2D,
                           paymentMethods: [PointOfUseListFilters.SpendingOptions]?,
                           denominationType: PointOfUseListFilters.DenominationType?,
                           limit: Int = 100,
                           completion: @escaping (Swift.Result<[ExplorePointOfUse], Error>) -> Void) {
        serialQueue.async { [weak self] in
            guard let wSelf = self else { return }

            let merchantTable = Table("merchant")
            let offered = wSelf.offeredProviders()
            let queryFilter = wSelf.merchantQueryFilter(query: nil, bounds: bounds,
                                                        types: [.physical, .onlineAndPhysical],
                                                        paymentMethods: paymentMethods,
                                                        denominationType: denominationType,
                                                        territory: nil, offered: offered)

            let metersPerLatitudeDegree = 111_111.0
            let metersPerLongitudeDegree = 111_111.0 * cos(center.latitude * .pi / 180)
            let distanceSq =
                "((latitude - \(center.latitude)) * \(metersPerLatitudeDegree) * (latitude - \(center.latitude)) * \(metersPerLatitudeDegree) + " +
                "(longitude - \(center.longitude)) * \(metersPerLongitudeDegree) * (longitude - \(center.longitude)) * \(metersPerLongitudeDegree))"

            let query = merchantTable
                .select(merchantTable[*])
                .filter(queryFilter)
                .order([Expression<Bool>(literal: "\(distanceSq) ASC")])
                .limit(limit)

            do {
                var items: [ExplorePointOfUse] = try wSelf.connection.execute(query: query, operation: "merchant physicalLocations")
                items = wSelf.enrichedWithGiftCardProviders(items, offered: offered)
                completion(.success(items))
            } catch {
                logger.error("MerchantDAO: physicalLocations failed: \(error)")
                completion(.failure(error))
            }
        }
    }

    func allLocationsCount(for merchantId: String, in bounds: ExploreMapBounds?, userPoint: CLLocationCoordinate2D?,
                           completion: @escaping (Swift.Result<Int, Error>) -> Void) {
        serialQueue.async { [weak self] in
            guard let self else { return }
            guard let db = self.connection.db else {
                self.connection.logNoConnection(operation: "merchant location count")
                completion(.failure(NSError(domain: "MerchantDAO", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: String(localized: "Database connection is unavailable.",
                        comment: "Explore › Where to Spend and ATMs: error message when the local list of places cannot be read."),
                ])))
                return
            }

            do {
                if let bounds, let userPoint {
                    let expandedBounds = self.expandedCoordinates(for: bounds)
                    let radius = self.circularFilterRadius(for: bounds)
                    let centerLocation = CLLocation(latitude: userPoint.latitude, longitude: userPoint.longitude)
                    let query = """
                        SELECT latitude, longitude
                        FROM merchant
                        WHERE merchantId = ?
                          AND latitude > ?
                          AND latitude < ?
                          AND longitude > ?
                          AND longitude < ?
                    """

                    let rows = try db.prepare(
                        query,
                        merchantId,
                        expandedBounds.swLat,
                        expandedBounds.neLat,
                        expandedBounds.swLon,
                        expandedBounds.neLon
                    )

                    var count = 0
                    while let row = try rows.failableNext() {
                        guard let latitude = self.coordinateValue(from: row[0]),
                              let longitude = self.coordinateValue(from: row[1]) else {
                            continue
                        }

                        let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
                        guard CLLocationCoordinate2DIsValid(coordinate) else { continue }

                        let distance = centerLocation.distance(from: CLLocation(latitude: latitude, longitude: longitude))
                        if distance <= radius {
                            count += 1
                        }
                    }

                    completion(.success(count))
                } else if let bounds {
                    let expandedBounds = self.expandedCoordinates(for: bounds)
                    let query = """
                        SELECT COUNT(*)
                        FROM merchant
                        WHERE merchantId = ?
                          AND latitude > ?
                          AND latitude < ?
                          AND longitude > ?
                          AND longitude < ?
                    """

                    let rows = try db.prepare(
                        query,
                        merchantId,
                        expandedBounds.swLat,
                        expandedBounds.neLat,
                        expandedBounds.swLon,
                        expandedBounds.neLon
                    )

                    let count = Int((try rows.failableNext()?[0] as? Int64) ?? 0)
                    completion(.success(count))
                } else {
                    let query = "SELECT COUNT(*) FROM merchant WHERE merchantId = ?"
                    let rows = try db.prepare(query, merchantId)
                    let count = Int((try rows.failableNext()?[0] as? Int64) ?? 0)
                    completion(.success(count))
                }
            } catch {
                self.connection.logQueryFailure(error, operation: "merchant location count")
                completion(.failure(error))
            }
        }
    }

    func territories(completion: @escaping (Swift.Result<[Territory], Error>) -> Void) {
        if !cachedTerritories.isEmpty {
            completion(.success(cachedTerritories))
            return
        }

        let query = "SELECT DISTINCT territory from merchant WHERE territory != '' ORDER BY territory"

        serialQueue.async { [weak self] in
            guard let wSelf = self else { return }
            do {
                let items: [Territory] = try wSelf.connection.execute(query: query, operation: "merchant territories")
                self?.cachedTerritories = items
                completion(.success(items))
            } catch {
                logger.error("MerchantDAO: territories failed: \(error)")
                completion(.failure(error))
            }
        }
    }
}
