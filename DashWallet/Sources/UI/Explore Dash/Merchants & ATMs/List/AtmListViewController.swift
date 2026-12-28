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

import Foundation

// MARK: - AtmListSegmnets

enum AtmListSegmnets: Int {
    case all = 0
    case buy
    case sell
    case buyAndSell

    static func ==(lhs: PointOfUseListSegment, rhs: AtmListSegmnets) -> Bool {
        lhs.tag == rhs.rawValue
    }

    var pointOfUseListSegment: PointOfUseListSegment {
        var defaultFilters = PointOfUseListFilters()
        defaultFilters.radius = .twenty

        return .init(tag: rawValue, title: title, showMap: true, showLocationServiceSettings: false, showReversedLocation: true,
                     dataProvider: dataProvider, filterGroups: filterGroups, territoriesDataSource: territories, sortOptions: [.name, .distance])
    }
}

extension AtmListSegmnets {
    var title: String {
        switch self {
        case .all:
            return String(localized: "All", comment: "Explore › ATMs: segment tab, show every ATM. Keep it short.")
        case .buy:
            return String(localized: "Buy", comment: "Explore › ATMs: segment tab, ATMs where the user can buy Dash. Keep it short.")
        case .sell:
            return String(localized: "Sell", comment: "Explore › ATMs: segment tab, ATMs where the user can sell Dash. Keep it short.")
        case .buyAndSell:
            return String(localized: "Buy/Sell", comment: "Explore › ATMs: segment tab, ATMs where the user can both buy and sell Dash. Keep it short.")
        }
    }

    var dataProvider: PointOfUseDataProvider {
        switch self {
        case .all:
            return AllAtmsDataProvider()
        case .buy:
            return BuyAtmsDataProvider()
        case .sell:
            return SellAtmsDataProvider()
        case .buyAndSell:
            return BuyAndSellAtmsDataProvider()
        }
    }

    var filterGroups: [PointOfUseListFiltersGroup] {
        [.sortBy, .territory, .radius, .locationService]
    }

    var territories: TerritoryDataSource {
        ExploreDash.shared.fetchTerritoriesForAtms
    }
}

// MARK: - AtmListViewController

@objc
class AtmListViewController: ExplorePointOfUseListViewController {
    // `viewDidLoad` always sets `customNavBar`, but the navigation controller
    // asks before the view loads.
    override var usesCustomNavBar: Bool { true }

    override func viewDidLoad() {
        // Every entry point gets the DashUIKit bar: back when pushed from
        // Explore, close when presented from the Home shortcut.
        if customNavBar == nil {
            customNavBar = CustomNavBarConfiguration(
                title: String(localized: "ATMs", comment: "Explore › ATMs: screen title, the list of cash machines that buy or sell Dash."),
                leading: defaultCustomNavBarLeading,
                onBack: { [weak self] in self?.closeOrPop() },
                onInfo: nil)
        }
        super.viewDidLoad()
    }

    override func makeConfiguration() -> PointOfUseListConfiguration {
        .atms()
    }

    override func configureHierarchy() {
        title = String(localized: "ATMs", comment: "Explore › ATMs: screen title, the list of cash machines that buy or sell Dash.");

        super.configureHierarchy()
    }

}
