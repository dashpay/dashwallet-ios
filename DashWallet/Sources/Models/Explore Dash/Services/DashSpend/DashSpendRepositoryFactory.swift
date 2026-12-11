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

@MainActor
class DashSpendRepositoryFactory {
    static let shared = DashSpendRepositoryFactory()
    
    /// The one CardsRelay API of this run, built on the first request for it. Internal so the sign-out cleanup
    /// reaches the same client and store the repository uses.
    private(set) lazy var cardsRelayAPI = CardsRelayAPI(
        callContext: LiveCardsRelayCallContextSource(),
        coordinators: CardsRelaySessionCoordinators(store: cardsRelayStore))

    /// The one Keychain-backed CardsRelay session store of this run, built on the first request for it.
    private(set) lazy var cardsRelayStore = KeychainCardsRelaySessionStore()

    /// The one CardsRelay repository of this run. Nothing of CardsRelay, Keychain included, is touched
    /// until a caller asks for it.
    private(set) lazy var cardsRelayRepository = CardsRelayRepository(
        api: cardsRelayAPI, store: cardsRelayStore, callContext: cardsRelayAPI.callContext)

    /// The one cleanup of this run, on the same client and store as the repository.
    private(set) lazy var cardsRelaySessionCleanup = CardsRelaySessionCleanup(
        api: cardsRelayAPI, store: cardsRelayStore)

    private init() {}
    
    func create(provider: GiftCardProvider) -> any DashSpendRepository {
        switch provider {
        case .ctx:
            return createCTXSpendRepository()
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            return createPiggyCardsRepository()
        #endif
        case .cardsRelay:
            return cardsRelayRepository
        }
    }

    private func createCTXSpendRepository() -> CTXSpendRepository {
        return CTXSpendRepository.shared
    }

    #if PIGGYCARDS_ENABLED
    private func createPiggyCardsRepository() -> PiggyCardsRepository {
        return PiggyCardsRepository.shared
    }
    #endif
}
