//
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
import Foundation

enum GovernanceMenuNavigationDestination {
    case masternodes
}

@MainActor
final class GovernanceMenuViewModel: ObservableObject {
    @Published var items: [MenuItemModel] = []
    @Published var navigationDestination: GovernanceMenuNavigationDestination?

    init() {
        setupMenuItems()
    }

    private func setupMenuItems() {
        var allItems: [MenuItemModel] = []

        // Masternodes — not DashPay-gated: masternode ownership is a Core
        // concern and this screen is reachable in every build configuration
        // (it previously lived under Tools with no gate).
        allItems.append(MenuItemModel(
            title: String(localized: "Masternodes",
                comment: "Menu › Governance: row that opens the Masternodes screen, the list of the wallet's masternodes and evonodes (Dash network servers)."),
            subtitle: String(
                localized: "Masternodes and evonodes using this wallet's keys",
                    comment: "Governance: subtitle of the Masternodes row, the masternodes and evonodes whose keys come from this wallet."),
            icon: .system("server.rack"),
            action: { [weak self] in
                self?.navigationDestination = .masternodes
            }
        ))

        items = allItems
    }

    func resetNavigation() {
        navigationDestination = nil
    }
}
