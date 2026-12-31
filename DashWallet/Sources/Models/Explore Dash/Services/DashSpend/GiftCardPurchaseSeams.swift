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

// What `DashSpendPayViewModel` asks of the provider repositories, the send service and the
// stores a purchase is written to. The view model holds these instead of the shared
// instances, so a test can run a purchase with a provider answer it controls.

/// Whether the buyer is signed in to a gift card provider.
@MainActor
protocol GiftCardProviderSession: AnyObject {
    var isUserSignedIn: Bool { get }
    var isUserSignedInPublisher: AnyPublisher<Bool, Never> { get }
}

/// The CTX calls the purchase screen makes.
@MainActor
protocol CTXGiftCardOrdering: GiftCardProviderSession {
    func getMerchant(merchantId: String) async throws -> MerchantResponse
    func purchaseGiftCard(merchantId: String, fiatAmount: String, fiatCurrency: String,
                          cryptoCurrency: String) async throws -> GiftCardResponse
}

extension CTXSpendRepository: CTXGiftCardOrdering {}

extension CardsRelayRepository: GiftCardProviderSession {}

/// Reads one CardsRelay card's live merchant details.
protocol CardsRelayCatalogueReading {
    func merchant(id: String) async throws -> CardsRelayMerchant
}

extension CardsRelayAPI: CardsRelayCatalogueReading {}

/// The PiggyCards calls the purchase screen makes.
@MainActor
protocol PiggyCardsGiftCardOrdering: GiftCardProviderSession {
    func getGiftCards(country: String, sourceId: String, merchantId: String) async throws -> [PiggyCardsGiftcard]
    func orderGiftCards(merchantId: String, lineItems: [PiggyCardsRepository.OrderLineItem],
                        fiatCurrency: String, cryptoCurrency: String) async throws -> GiftCardInfo
}

extension PiggyCardsRepository: PiggyCardsGiftCardOrdering {}

/// The two ways a gift card order is paid: a payment request URL (CTX) and a plain address
/// with an amount (PiggyCards, CardsRelay). Both return the wire-order txid of the payment, and both
/// throw `DashSpendError.paymentStatusUnknown` with the txid when the payment was handed to
/// the network and its outcome is unknown.
protocol GiftCardPaying {
    func payWithDashUrl(url paymentUrlString: String, awaitAcceptance: Bool,
                        validate: @escaping (Confirmation) async throws -> Void) async throws -> Data
    /// `lastCheck` runs between the PIN and the broadcast; `nil` for none.
    func payGiftCardOrder(address: String, amount: UInt64,
                          lastCheck: WalletSendService.LastSendCheck?) async throws -> Data
}

extension SendCoinsService: GiftCardPaying {}

/// Everything that ties a paid order to its transaction.
struct GiftCardPurchaseRecord: Equatable {
    /// Wire-order txid (`Transaction.txHashData` convention): the key of every row written.
    let txidWire: Data
    /// The wallet that paid.
    let walletId: Data?
    let provider: GiftCardProvider
    let merchantName: String
    let merchantUrl: String?
    let merchantIconUrl: String
    /// The card value the buyer confirmed, stored as the card's price.
    let price: Decimal
    /// The order id, or the order metadata, the details poller reads. `nil` for CardsRelay: the poller asks CTX or
    /// PiggyCards about a row with a note, and the CardsRelay order id is kept in `cardsrelay_orders`.
    let note: String?
}

@MainActor
protocol GiftCardPurchaseRecording {
    func record(_ purchase: GiftCardPurchaseRecord)
}

/// Sets the merchant icon a purchase's transaction shows.
protocol GiftCardIconUpdating {
    func updateIcon(txId: Data, walletId: Data?, iconUrl: String)
}

extension CustomIconMetadataProvider: GiftCardIconUpdating {}

/// Writes a purchase to the app's stores: the tax and service metadata of the transaction,
/// the merchant icon, and the `gift_cards` row whose `note` carries the order id of CTX and PiggyCards.
@MainActor
final class GiftCardPurchaseStore: GiftCardPurchaseRecording {
    private let makeTxMetadataDao: () -> TransactionMetadataDAO
    private let makeIconProvider: () -> GiftCardIconUpdating
    private let makeGiftCardsDao: () -> GiftCardsDAO
    private lazy var txMetadataDao = makeTxMetadataDao()
    private lazy var customIconProvider = makeIconProvider()
    private lazy var giftCardsDao = makeGiftCardsDao()

    /// Each store is made on the first purchase; by default, the app's shared one.
    init(txMetadata: @escaping () -> TransactionMetadataDAO = { TransactionMetadataDAOImpl.shared },
         icons: @escaping () -> GiftCardIconUpdating = { CustomIconMetadataProvider.shared },
         giftCards: @escaping () -> GiftCardsDAO = { GiftCardsDAOImpl.shared }) {
        makeTxMetadataDao = txMetadata
        makeIconProvider = icons
        makeGiftCardsDao = giftCards
    }

    func record(_ purchase: GiftCardPurchaseRecord) {
        txMetadataDao.update(dto: Self.metadata(of: purchase))
        customIconProvider.updateIcon(
            txId: purchase.txidWire, walletId: purchase.walletId, iconUrl: purchase.merchantIconUrl)
        Self.logSaved(purchase)
        let giftCard = Self.giftCard(of: purchase)
        let giftCardsDao = giftCardsDao
        Task {
            await giftCardsDao.create(dto: giftCard)
        }
    }

    /// `record`, for a caller that goes on only once everything was written. It writes off the main thread and keeps
    /// what `repairMetadata` keeps.
    /// - Returns: whether the `gift_cards` row is there.
    @discardableResult
    func recordAndWait(_ purchase: GiftCardPurchaseRecord) async -> Bool {
        await repairMetadata(of: purchase)
        await giftCardsDao.create(dto: Self.giftCard(of: purchase))
        // `create` logs its error and does not report it.
        guard await giftCardsDao.get(byTxId: purchase.txidWire) != nil else { return false }
        Self.logSaved(purchase)
        return true
    }

    /// Writes the service, the category and the icon of a purchase as far as the database lacks them; a
    /// category the wallet user chose stays.
    func repairMetadata(of purchase: GiftCardPurchaseRecord) async {
        let txMetadataDao = txMetadataDao
        let lacksIcon = await Task.detached {
            // Not from the cache: it also keeps a row whose write failed.
            guard let stored = txMetadataDao.get(by: purchase.txidWire, walletId: purchase.walletId, ignoreCache: true) else {
                txMetadataDao.createIfMissing(dto: Self.metadata(of: purchase))
                return true
            }
            if stored.service == nil {
                var missing = Self.metadata(of: purchase)
                if stored.taxCategory != .unknown { missing.taxCategory = stored.taxCategory }
                txMetadataDao.update(dto: missing)
            } else if stored.taxCategory == .unknown {
                var categorised = stored
                // Not the shared row, which other wallets read too.
                categorised.walletId = purchase.walletId
                categorised.taxCategory = .expense
                txMetadataDao.update(dto: categorised)
            }
            return stored.customIconId == nil
        }.value
        if lacksIcon, !purchase.merchantIconUrl.isEmpty {
            customIconProvider.updateIcon(
                txId: purchase.txidWire, walletId: purchase.walletId, iconUrl: purchase.merchantIconUrl)
        }
    }

    private nonisolated static func metadata(of purchase: GiftCardPurchaseRecord) -> TransactionMetadata {
        var txMetadata = TransactionMetadata(txHash: purchase.txidWire, walletId: purchase.walletId)
        txMetadata.taxCategory = TxMetadataTaxCategory.expense
        switch purchase.provider {
        case .ctx:
            txMetadata.service = ServiceName.ctxSpend.rawValue
        #if PIGGYCARDS_ENABLED
        case .piggyCards:
            txMetadata.service = ServiceName.piggyCards.rawValue
        #endif
        case .cardsRelay:
            txMetadata.service = ServiceName.cardsRelay.rawValue
        }
        return txMetadata
    }

    private static func giftCard(of purchase: GiftCardPurchaseRecord) -> GiftCard {
        GiftCard(
            txId: purchase.txidWire,
            merchantName: purchase.merchantName,
            merchantUrl: purchase.merchantUrl,
            price: purchase.price,
            note: purchase.note,
            provider: purchase.provider.displayName)
    }

    private static func logSaved(_ purchase: GiftCardPurchaseRecord) {
        DWLogger.log("Gift card saved - txId: \(purchase.txidWire.hexEncodedString())")
    }
}
