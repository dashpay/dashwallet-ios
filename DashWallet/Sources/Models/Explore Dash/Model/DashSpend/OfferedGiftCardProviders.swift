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

import Foundation

/// The gift card providers a wallet user can be offered, decided once from the network and the
/// PiggyCards region restriction.
struct OfferedGiftCardProviders {
    let providers: Set<GiftCardProvider>

    init(network: WalletEnvironment.NetworkKind, piggyCardsRestricted: Bool) {
        providers = Set(GiftCardProvider.allCases.filter { provider in
            switch provider {
            case .ctx:
                return true
            #if PIGGYCARDS_ENABLED
            case .piggyCards:
                return !piggyCardsRestricted
            #endif
            case .cardsRelay:
                switch network {
                case .testnet, .mainnet:
                    return true
                case .devnet, .local:
                    return false
                }
            }
        })
    }

    /// The snapshot of this device now: the wallet's network and the PiggyCards region restriction.
    static func current() -> OfferedGiftCardProviders {
        OfferedGiftCardProviders(network: WalletEnvironment.networkKind,
                                 piggyCardsRestricted: isPiggyCardsGeoRestricted())
    }

    func contains(_ provider: GiftCardProvider) -> Bool {
        providers.contains(provider)
    }

    var offeredExploreIds: Set<String> {
        Set(providers.flatMap { $0.exploreIds })
    }

    var notOfferedExploreIds: Set<String> {
        var ids = Set(GiftCardProvider.allCases.filter { !providers.contains($0) }.flatMap { $0.exploreIds })
        #if !PIGGYCARDS_ENABLED
        // No `.piggyCards` case in this build, yet the explore data still carries PiggyCards rows: never offered.
        ids.formUnion(GiftCardProvider.piggyCardsExploreIds)
        #endif
        return ids
    }
}
