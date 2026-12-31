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

import Combine
import Foundation
import SwiftDashSDK

@MainActor
class DashSpendRepositoryFactory {
    static let shared = DashSpendRepositoryFactory()
    
    /// The one CardsRelay API of this run, built on the first request for it. Internal so the sign-out cleanup
    /// reaches the same client and store the repository uses.
    private(set) lazy var cardsRelayAPI = CardsRelayAPI(
        callContext: LiveCardsRelayCallContextSource(),
        coordinators: cardsRelayCoordinators)

    /// Shared by every client of this run, so that a session is renewed once at a time.
    private(set) lazy var cardsRelayCoordinators = CardsRelaySessionCoordinators(store: cardsRelayStore)

    /// The one wait CardsRelay asked for between order checks: it holds for every card screen.
    private(set) lazy var cardsRelayCheckWait = CardsRelayCheckWait()

    /// The one Keychain-backed CardsRelay session store of this run, built on the first request for it.
    private(set) lazy var cardsRelayStore = KeychainCardsRelaySessionStore()

    /// The one CardsRelay repository of this run. Nothing of CardsRelay, Keychain included, is touched
    /// until a caller asks for it.
    private(set) lazy var cardsRelayRepository = CardsRelayRepository(
        api: cardsRelayAPI, store: cardsRelayStore, callContext: cardsRelayAPI.callContext)

    /// The one cleanup of this run, on the same client and store as the repository.
    private(set) lazy var cardsRelaySessionCleanup = CardsRelaySessionCleanup(
        api: cardsRelayAPI, store: cardsRelayStore)

    /// The one store of saved CardsRelay orders of this run, over the app's database.
    private(set) lazy var cardsRelayOrderStore = CardsRelayOrderStore.onSharedDatabase()

    /// The one wait between new CardsRelay orders of this run: it holds for every purchase screen, wallet and network.
    private(set) lazy var cardsRelayOrderWait = CardsRelayOrderWait()

    /// The one reconciler of this run. `DWCardsRelayLaunch` starts it.
    private(set) lazy var cardsRelayOrderReconciler: CardsRelayOrderReconciler = {
        let callContext = cardsRelayAPI.callContext
        let purchases = GiftCardPurchaseStore()
        return CardsRelayOrderReconciler(CardsRelayOrderReconciler.Dependencies(
            context: { callContext.current() },
            store: { [unowned self] in cardsRelayOrderStore },
            record: { await purchases.recordAndWait($0) },
            knowsTransaction: { txId, walletId in
                await Task.detached { SwiftDashSDKWalletSource.hasTransaction(txid: txId, walletId: walletId) }.value
            },
            repairMetadata: { await purchases.repairMetadata(of: $0) },
            walletsOnDevice: { Set(try SwiftDashSDKHost.persistedWalletIds()) },
            newTransactions: {
                // SwiftData saves come in bursts while the wallet syncs.
                NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave)
                    .map { _ in () }
                    .throttle(for: .seconds(2), scheduler: DispatchQueue.main, latest: true)
                    .eraseToAnyPublisher()
            }))
    }()

    /// The one matcher of shielded payments and saved orders of this run.
    private(set) lazy var cardsRelayShieldedPayments: CardsRelayShieldedPayments = {
        let callContext = cardsRelayAPI.callContext
        return CardsRelayShieldedPayments(
            context: { callContext.current() }, store: cardsRelayOrderStore,
            rows: { session in
                await Task.detached {
                    SwiftDashSDKWalletSource.sentShieldedPayments(walletId: session.walletId, network: session.network)
                }.value
            })
    }()

    /// The way in for the part that pays a CardsRelay order from the shielded balance.
    private(set) lazy var cardsRelayShieldedOrders = CardsRelayShieldedOrders(
        store: cardsRelayOrderStore, payments: cardsRelayShieldedPayments)

    /// The one question about possibly paid shielded orders of this run. `DWCardsRelayLaunch` starts it.
    private(set) lazy var cardsRelayLaunchCheck = CardsRelayLaunchCheck(
        context: cardsRelayAPI.callContext, store: cardsRelayOrderStore, orders: cardsRelayAPI,
        wait: cardsRelayCheckWait, isWalletWiped: { CardsRelayWipeRecord().walletIds.contains($0) })

    private init() {}

    /// A purchase of its own for one purchase screen, over the shared client, wait and store.
    func makeCardsRelayPurchase() -> CardsRelayPurchase {
        let callContext = cardsRelayAPI.callContext
        let purchases = GiftCardPurchaseStore()
        return CardsRelayPurchase(CardsRelayPurchase.Dependencies(
            context: { callContext.current() },
            orders: cardsRelayAPI,
            startRefusal: DashSpendPayViewModel.walletRefusal(sending:),
            coversQuote: { DashSpendPayViewModel.fundsRefusal(sending: $0) == nil },
            receiveDestination: { SwiftDashSDKReceiveAddressReader.receiveDestination() },
            wait: cardsRelayOrderWait,
            store: cardsRelayOrderStore,
            payments: SendCoinsService(),
            record: { await purchases.recordAndWait($0) }))
    }

    /// The CardsRelay branch of one card screen. Its checks go through a client of their own, whose log line is
    /// written when it changes and not at every check.
    @MainActor
    func cardsRelayCardScreen(purchase key: GiftCardPurchaseKey,
                              openedUnder: CardsRelayCallContext) -> CardsRelayCardScreen {
        let callContext = cardsRelayAPI.callContext
        let store = cardsRelayOrderStore
        let lines = CardsRelayChangedLines { DWLogger.log(CardsRelayLog.prefix + $0) }
        let client = CardsRelayAPI(callContext: callContext, coordinators: cardsRelayCoordinators,
                                   log: { lines.write($0) })
        let wait = cardsRelayCheckWait
        let repository = cardsRelayRepository
        let payments = cardsRelayShieldedPayments
        return CardsRelayCardScreen(
            key: key, store: store, callContext: callContext, openedUnder: openedUnder,
            paymentRow: { await payments.row(of: $0) }, changes: CardsRelayShieldedPayments.historyAndWalletChanges(),
            email: { repository.signInEmail }, openURL: { await UIApplication.shared.open($0) },
            makeWatch: { purchase in
                CardsRelayOrderWatch(
                    purchase: purchase, orders: client, store: store, wait: wait, callContext: callContext,
                    isWalletWiped: { CardsRelayWipeRecord().walletIds.contains(purchase.walletId) })
            })
    }

    /// What starts a pass of the reconciler besides the launch and new transactions.
    static var cardsRelayOrderTriggers: AnyPublisher<CardsRelayOrderReconciler.Trigger, Never> {
        let center = NotificationCenter.default
        let switches = Publishers.Merge(
            center.publisher(for: SwiftDashSDKWalletState.activeWalletDidChangeNotification),
            center.publisher(for: NSNotification.Name.DWCurrentNetworkDidChange))
            .map { _ in CardsRelayOrderReconciler.Trigger.walletOrNetworkChanged }
        let syncs = center.publisher(for: .syncStateChangedNotification)
            .receive(on: DispatchQueue.main)
            .filter { _ in
                // Only a sync of the wallet that is active counts for its orders.
                MainActor.assumeIsolated {
                    let network = WalletEnvironment.networkKind
                    return SyncingActivityMonitor.shared.state == .syncDone
                        && SwiftDashSDKHost.shared.wallet?.walletId == WalletEnvironment.activeWalletId(for: network)
                }
            }
            .map { _ in CardsRelayOrderReconciler.Trigger.syncDone }
        return switches.merge(with: syncs).eraseToAnyPublisher()
    }
    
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
