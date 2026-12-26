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

import AuthenticationServices
import Foundation

// MARK: - Service

enum Service: CaseIterable {
    case coinbase
    case uphold
    case topper
    case maya
    case swapKit
}

// MARK: - BuySellPortalModel.Section

extension BuySellPortalModel {
    enum Section: Int {
        case main
    }
}

extension Service {
    var title: String {
        switch self {
        case .coinbase: return String(localized: "Coinbase", comment: "Buy & Sell Dash and the Home shortcut bar: name of the Coinbase exchange service. Brand name, keep as is.")
        case .uphold: return String(localized: "Uphold",
            comment: "Uphold, an exchange: Buy & Sell Dash item, alert title and Home shortcut label. Brand name, keep as is. 24 characters max.")
        case .topper: return String(localized: "Topper",
            comment: "Topper, a service for buying Dash: Buy & Sell Dash item and Home shortcut label. Brand name, keep as is. 24 characters max.")
        case .maya: return String(localized: "Maya",
            comment: "Name of the Maya swap service, a brand name: a screen title, a service in Buy & Sell Dash, and the network shown next to a coin in the Dash DEX coin list.")
        // The product's name, not the provider's. "Dash DEX" is what the Home
        // shortcut and the portal's own title already call it; SwapKit is the
        // service behind it and stays in `SwapKitSwapProvider.displayName`.
        case .swapKit: return String(localized: "Dash DEX",
            comment: "Name of the in-app coin swap service: portal title and Home shortcut label. Product name, usually kept as is. Keep it short: 24 characters max.")
        }
    }

    var subtitle: String {
        switch self {
        case .coinbase: return String(localized: "Link your account", comment: "Buy & Sell Dash: subtitle under Coinbase or Uphold when no account of that service is linked yet.")
        case .uphold: return String(localized: "Link your account", comment: "Buy & Sell Dash: subtitle under Coinbase or Uphold when no account of that service is linked yet.")
        case .topper: return String(localized: "Buy Dash · No account needed",
            comment: "Buy & Sell Dash screen: subtitle of the Topper service, which sells Dash without an account. Keep the middle dot as a separator.")
        case .maya: return String(localized: "Swap Dash · No account needed",
            comment: "Buy & Sell Dash screen: subtitle of the Maya service, which swaps Dash without an account. Keep the middle dot as a separator.")
        case .swapKit: return String(localized: "Sell Dash · Best price across networks",
            comment: "Buy & Sell Dash screen: subtitle of the Dash DEX service, which compares prices across swap networks. Keep the middle dot as a separator.")
        }
    }

    var icon: String {
        switch self {
        case .coinbase: return "menu-coinbase"
        case .uphold: return "menu-uphold"
        case .topper: return "menu-topper"
        case .maya: return "menu-maya"
        case .swapKit: return "menu-swapkit"
        }
    }

    var status: Bool {
        switch self {
        case .coinbase: return false
        case .uphold: return true
        case .topper: return true
        case .maya: return true
        case .swapKit: return SwapKitConstants.isConfigured
        }
    }

    var usageCount: Int {
        UserDefaults.standard.integer(forKey: kServiceUsageCount)
    }

    func increaseUsageCount() {
        UserDefaults.standard.set(usageCount + 1, forKey: kServiceUsageCount)
    }
}

// MARK: - BuySellPortalModel

class BuySellPortalModel: ObservableObject, NetworkReachabilityHandling {
    var networkStatusDidChange: ((NetworkStatus) -> ())?
    internal var reachabilityObserver: Any!

    @Published var items: [ServiceItem] = []

    private var upholdDashCard: DWUpholdCardObject?

    private var serviceItemDataProvider: ServiceDataProvider

    init() {
        serviceItemDataProvider = ServiceDataProviderImpl()
        serviceItemDataProvider.listenForData { [weak self] items in
            DispatchQueue.main.async {
                self?.items = items
            }
        }

        networkStatusDidChange = { [weak self] _ in
            self?.refreshData()
        }
        startNetworkMonitoring()
    }

    public func refreshData() {
        serviceItemDataProvider.refresh()
    }

    deinit {
        stopNetworkMonitoring()
    }
}
