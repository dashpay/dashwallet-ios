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

import Foundation

enum GiftCardProvider: CaseIterable {
    case ctx
    #if PIGGYCARDS_ENABLED
    case piggyCards
    #endif
    case cardsRelay

    var displayName: String {
        switch self {
        case .ctx:
            return "CTX"
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return "PiggyCards"
        #endif
        case .cardsRelay:
            return "CardsRelay"
        }
    }

    var logoName: String {
        switch self {
        case .ctx:
            return "ctx.logo"
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return "piggycards.logo"
        #endif
        case .cardsRelay:
            return "cardsrelay.logo"
        }
    }

    /// The icon on a denomination row of the Enter amount list.
    var denominationIconName: String {
        switch self {
        case .ctx:
            return "ctx.logo"
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return "icon-gift_card-piggy_cards"
        #endif
        case .cardsRelay:
            return "icon-gift_card-cardsrelay"
        }
    }

    var termsUrl: String? {
        switch self {
        case .ctx:
            return CTXConstants.termsAndConditionsUrl
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return "https://piggy.cards/index.php?route=information/information&information_id=5"
        #endif
        case .cardsRelay:
            return CardsRelayConstants.termsUrl
        }
    }

    var supportEmail: String? {
        switch self {
        case .ctx:
            return CTXConstants.supportEmail
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return PiggyCardsConstants.supportEmail
        #endif
        case .cardsRelay:
            return nil
        }
    }

    /// PiggyCards' lowercased explore provider texts, outside the flag so a build without PiggyCards can still
    /// recognise (and hide) its merchants.
    static let piggyCardsExploreIds = ["piggycards", "piggy cards"]

    /// Lowercased provider texts the explore database uses for this provider.
    var exploreIds: [String] {
        switch self {
        case .ctx:
            return ["ctx"]
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return GiftCardProvider.piggyCardsExploreIds
        #endif
        case .cardsRelay:
            return [CardsRelayConstants.exploreProviderId.lowercased()]
        }
    }

    /// The one mapping of explore provider text to a provider; nil for unknown text.
    static func from(exploreId: String) -> GiftCardProvider? {
        let id = exploreId.lowercased()
        return allCases.first { $0.exploreIds.contains(id) }
    }
}
