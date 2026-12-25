//
//  Created by tkhp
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
import Combine
import CoreData
import Foundation

let kDashAccount = "DASH"

let kCoinbaseContactURL = URL(string: "https://help.coinbase.com/en/contact-us")!
let kCoinbaseAddPaymentMethodsURL = URL(string: "https://www.coinbase.com/settings/linked-accounts")!
let kCoinbaseFeeInfoURL = URL(string: "https://help.coinbase.com/en/coinbase/trading-and-funding/pricing-and-fees/fees")!
let kMaxDashAmountToTransfer: UInt64 = kOneDash
let kMinUSDAmountOrder: Decimal = 1.99
let kMinDashAmountToTransfer: UInt64 = 10_000

// MARK: - CoinbaseObjcWrapper

@objc
class CoinbaseObjcWrapper: NSObject {
    private static var wrapped = Coinbase.shared

    @objc
    static func start() {
        wrapped.initialize()
    }

    @objc
    static func reset() {
        wrapped.reset()
    }
}

// MARK: - Coinbase

class Coinbase {
    public var currencyExchanger: CurrencyExchanger = .init(dataProvider: CoinbaseRatesProvider())

    private lazy var coinbaseService = CoinbaseService()

    private var auth: CBAuth!
    private var accountService: AccountService!
    private var paymentMethodsService: PaymentMethods!

    func initialize() {
        CoinbaseAPI.initialize(with: self)

        auth = CBAuth()
        accountService = AccountService(authInterop: auth)
        paymentMethodsService = PaymentMethods(authInterop: auth)

        currencyExchanger.startExchangeRateFetching()
        prefetchData()
    }

    func reset() {
        Task {
            try await signOut()
        }
    }

    private func prefetchData() {
        Task {
            try await accountService.refreshAccount(kDashAccount)
            _ = try await paymentMethodsService.fetchPaymentMethods()
        }
    }

    static func initialize() {
        shared.initialize()
    }

    public static let shared = Coinbase()
}

extension Coinbase {
    var isAuthorized: Bool { auth.currentUser != nil }

    var currentUserAddressCacheScope: String? {
        guard let accountId = accountService?.dashAccount?.accountId.trimmingCharacters(in: .whitespacesAndNewlines),
              !accountId.isEmpty else {
            return nil
        }

        return accountId
    }

    var paymentMethods: [CoinbasePaymentMethod] {
        get async throws {
            try await paymentMethodsService.fetchPaymentMethods()
        }
    }

    var lastKnownBalance: UInt64? {
        dashAccount?.balance
    }

    var sendLimit: Decimal {
        auth.currentUser?.sendLimit ?? Coinbase.sendLimitAmount
    }

    var dashAccount: CBAccount? {
        accountService.dashAccount
    }
    
    public func getUsdAccount() async -> CBAccount? {
        do {
            return try await accountService.account(by: Coinbase.defaultFiat)
        } catch {
            return nil
        }
    }
}

extension Coinbase {
    @MainActor
    public func signIn(with presentationContext: ASWebAuthenticationPresentationContextProviding) async throws {
        try await auth.signIn(with: presentationContext)
        try await accountService.refreshAccount(kDashAccount)
    }

    public func createNewCoinbaseDashAddress() async throws -> String {
        do {
            let address = try await accountService.retrieveAddress(for: kDashAccount)
            Taxes.shared.mark(address: address, with: .transferOut)
            return address
        } catch Coinbase.Error.userSessionRevoked {
            try await signOut()
            throw Coinbase.Error.userSessionRevoked
        } catch {
            throw error
        }
    }

    public func getDashExchangeRate() async throws -> CoinbaseExchangeRate? {
        do {
            return try await coinbaseService.getCoinbaseExchangeRates(currency: kDashCurrency)
        } catch Coinbase.Error.userSessionRevoked {
            try await signOut()
            throw Coinbase.Error.userSessionRevoked
        } catch {
            throw error
        }
    }

    public func transferFromCoinbaseToDashWallet(amount: UInt64,
                                                 verificationCode: String?,
                                                 idem: UUID?) async throws -> CoinbaseTransaction {
        do {
            let (tx, walletId) = try await accountService.send(
                from: kDashAccount,
                amount: amount,
                verificationCode: verificationCode,
                idem: idem)

            CoinbaseTransactionMetadataTagger.shared.track(
                receivedTransfer: tx,
                walletId: walletId)

            if let address = tx.to?.address {
                Taxes.shared.mark(address: address, with: .transferIn)
            }
            return tx
        } catch Coinbase.Error.userSessionRevoked {
            try await signOut()
            throw Coinbase.Error.userSessionRevoked
        } catch {
            throw error
        }
    }

    /// Place Buy Order
    ///
    /// - Parameters:
    ///   - amount: Plain amount in Dash
    ///
    /// - Returns: CoinbasePlaceBuyOrder
    ///
    /// - Throws: Coinbase.Error
    ///
    func placeCoinbaseBuyOrder(amount: UInt64) async throws -> CoinbasePlaceBuyOrder {
        do {
            return try await accountService.placeBuyOrder(for: kDashAccount, amount: amount)
        } catch Coinbase.Error.userSessionRevoked {
            try await signOut()
            throw Coinbase.Error.userSessionRevoked
        }
    }
    
    /// Deposit to the fiat account
    ///
    /// - Parameters:
    ///   - paymentMethodId: Id of the payment method with which to make the deposit
    ///   - amount: Plain amount in Dash
    ///
    /// - Throws: Coinbase.Error
    ///
    func depositToFiatAccount(from paymentMethodId: String, amount: UInt64) async throws {
        do {
            try await accountService.deposit(to: Coinbase.defaultFiat, from: paymentMethodId, amount: amount)
        } catch Coinbase.Error.userSessionRevoked {
            try await signOut()
            throw Coinbase.Error.userSessionRevoked
        }
    }

    /// Place trade order
    ///
    /// This method creates an on order to trade between accounts
    ///
    /// - Parameters:
    ///   - origin: Account we use to covert from
    ///   - destination: Account we use to convert to
    ///   - amount: Plain amount in crypto. The amount should be in the same currency as origin's account currency
    ///
    /// - Returns: Order `CoinbaseSwapeTrade`
    ///
    /// - Throws: `Coinbase.Error`
    ///
    ///
    func placeTradeOrder(from origin: CBAccount, to destination: CBAccount, amount: String) async throws -> CoinbaseSwapeTrade {
        do {
            return try await accountService.placeTradeOrder(from: origin, to: destination, amount: amount)
        } catch Coinbase.Error.userSessionRevoked {
            try await signOut()
            throw Coinbase.Error.userSessionRevoked
        } catch {
            throw error
        }
    }

    /// Commit Trade Order
    ///
    /// - Parameters:
    ///   - origin: Instance of `CBAccount` you used in `placeTradeOrder` method to convert from
    ///   - orderID: Order id from `CoinbaseSwapeTrade` you receive by calling `placeTradeOrder`
    ///
    /// - Returns: CoinbasePlaceBuyOrder
    ///
    /// - Throws: Coinbase.Error
    ///
    func commitTradeOrder(origin: CBAccount, orderID: String) async throws -> CoinbaseSwapeTrade {
        do {
            return try await accountService.commitTradeOrder(origin: origin, orderID: orderID)
        } catch Coinbase.Error.userSessionRevoked {
            try await signOut()
            throw Coinbase.Error.userSessionRevoked
        } catch {
            throw error
        }
    }

    public func signOut() async throws {
        guard isAuthorized else {
            return
        }

        try await auth.signOut()
        accountService.removeStoredAccount()
        await MainActor.run {
            ExchangeAddressProvider.clearCoinbaseCache()
        }
    }

    public func accounts() async throws -> [CBAccount] {
        try await accountService.allAccounts()
    }

    /// Returns all crypto accounts regardless of balance.
    /// Used by Maya to find accounts for currencies with zero balance.
    public func accountsIncludingEmpty() async throws -> [CBAccount] {
        try await accountService.allAccountsIncludingEmpty()
    }

    /// Fetches a specific account by currency code (e.g., "BTC", "ETH").
    /// Uses direct `GET /v2/accounts/{currencyCode}` lookup which is more reliable
    /// than listing all accounts when you know the currency you need.
    public func account(byCurrencyCode currencyCode: String) async throws -> CBAccount {
        try await accountService.account(by: currencyCode)
    }

    public func addUserDidChangeListener(_ listener: @escaping UserDidChangeListenerBlock) -> UserDidChangeListenerHandle {
        auth.addUserDidChangeListener(listener)
    }

    public func removeUserDidChangeListener(handle: UserDidChangeListenerHandle) {
        auth.removeUserDidChangeListener(handle: handle)
    }
}

// MARK: - CoinbaseTransactionMetadataTagger

enum CoinbaseWalletTransactionDirection: Equatable {
    case received
    case sent
    case other
}

struct CoinbaseWalletTransactionRecord: Equatable {
    let txHashData: Data
    let txHashHexString: String
    let direction: CoinbaseWalletTransactionDirection
    let timestamp: TimeInterval
    let outputReceiveAddresses: [String]
    let dashAmount: UInt64

    init(txHashData: Data,
         txHashHexString: String,
         direction: CoinbaseWalletTransactionDirection,
         timestamp: TimeInterval,
         outputReceiveAddresses: [String],
         dashAmount: UInt64) {
        self.txHashData = txHashData
        self.txHashHexString = txHashHexString
        self.direction = direction
        self.timestamp = timestamp
        self.outputReceiveAddresses = outputReceiveAddresses
        self.dashAmount = dashAmount
    }

    init(transaction: Transaction) {
        let direction: CoinbaseWalletTransactionDirection
        switch transaction.direction {
        case .received:
            direction = .received
        case .sent:
            direction = .sent
        case .moved, .notAccountFunds:
            direction = .other
        }

        self.init(
            txHashData: transaction.txHashData,
            txHashHexString: transaction.txHashHexString,
            direction: direction,
            timestamp: transaction.date.timeIntervalSince1970,
            outputReceiveAddresses: transaction.outputReceiveAddresses,
            dashAmount: transaction.dashAmount)
    }
}

struct CoinbaseWalletTransactionSnapshot {
    let walletId: Data
    let transactions: [CoinbaseWalletTransactionRecord]

    /// Only the wallet transactions whose wire-order txid is in `txids`
    /// (the `TransactionMetadata.txHash` key convention) — point lookups,
    /// so resolving stored metadata never materializes the whole wallet.
    static func matching(txids: Set<Data>) -> CoinbaseWalletTransactionSnapshot? {
        SwiftDashSDKWalletSource.fetch(txids: txids).map(Self.init(snapshot:))
    }

    /// Only the wallet transactions first seen at/after `cutoff`, for
    /// matchers that are time-bounded anyway (the pending-receive resolver
    /// requires `timestamp >= minimumTimestamp`). Callers pad the cutoff
    /// for the firstSeen-vs-display-date skew.
    static func recent(since cutoff: Date) -> CoinbaseWalletTransactionSnapshot? {
        SwiftDashSDKWalletSource.fetchRecent(firstSeenSince: cutoff).map(Self.init(snapshot:))
    }
}

// The projection init lives in an extension so the struct keeps its
// synthesized memberwise initializer (the resolver tests build snapshots
// with it directly).
extension CoinbaseWalletTransactionSnapshot {
    fileprivate init(snapshot: SwiftDashSDKWalletTransactionSnapshot) {
        self.init(
            walletId: snapshot.walletId,
            transactions: snapshot.transactions.map(CoinbaseWalletTransactionRecord.init(transaction:)))
    }
}

struct CoinbasePendingReceiveTransfer: Equatable {
    let walletId: Data
    let address: String
    let amount: UInt64
    let minimumTimestamp: TimeInterval
}

struct CoinbaseReceiveMatchResolution: Equatable {
    let matchedTxHashes: [Data]
    let unresolved: [CoinbasePendingReceiveTransfer]
}

enum CoinbaseTransactionMetadataResolver {
    static func resolve(
        pendingTransfers: [CoinbasePendingReceiveTransfer],
        against snapshot: CoinbaseWalletTransactionSnapshot
    ) -> CoinbaseReceiveMatchResolution {
        var availableTransactions = snapshot.transactions
        var matchedTxHashes: [Data] = []
        var unresolved: [CoinbasePendingReceiveTransfer] = []

        for pending in pendingTransfers {
            guard pending.walletId == snapshot.walletId,
                  let match = matchingTransaction(for: pending, in: availableTransactions) else {
                unresolved.append(pending)
                continue
            }

            matchedTxHashes.append(match.txHashData)
            availableTransactions.removeAll { $0.txHashData == match.txHashData }
        }

        return CoinbaseReceiveMatchResolution(
            matchedTxHashes: matchedTxHashes,
            unresolved: unresolved)
    }

    static func matchingTransaction(
        for pending: CoinbasePendingReceiveTransfer,
        in transactions: [CoinbaseWalletTransactionRecord]
    ) -> CoinbaseWalletTransactionRecord? {
        transactions
            .filter { transaction in
                transaction.direction == .received
                    && transaction.timestamp >= pending.minimumTimestamp
                    && transaction.outputReceiveAddresses.contains(pending.address)
                    && transaction.dashAmount == pending.amount
            }
            .min { lhs, rhs in
                if lhs.timestamp != rhs.timestamp {
                    return lhs.timestamp < rhs.timestamp
                }

                return lhs.txHashHexString < rhs.txHashHexString
            }
    }
}

final class CoinbaseTransactionMetadataTagger {
    static let shared = CoinbaseTransactionMetadataTagger()

    private let metadataDao = TransactionMetadataDAOImpl.shared
    private let queue = DispatchQueue(label: "CoinbaseTransactionMetadataTagger.queue", qos: .utility)
    // A wallet receive can land before Coinbase's response completes; if createdAt is missing,
    // look back a bounded window so we do not permanently miss the matching transaction.
    private static let receiveLookbackWindow: TimeInterval = 15 * 60
    private var pendingReceiveTransfers: [CoinbasePendingReceiveTransfer] = []
    private var cancellables = Set<AnyCancellable>()

    private init() {
        NotificationCenter.default.publisher(for: .NSManagedObjectContextDidSave)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.resolvePendingReceiveTransfers()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(
            for: SwiftDashSDKWalletState.activeWalletDidChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.resolvePendingReceiveTransfers()
            }
            .store(in: &cancellables)
    }

    func track(receivedTransfer transaction: CoinbaseTransaction, walletId: Data) {
        if let walletTxHash = Self.walletTxHashData(from: transaction.network?.hash) {
            markCoinbaseTransaction(txHash: walletTxHash, walletId: walletId)
            return
        }

        guard let pendingTransfer = Self.pendingReceiveTransfer(
            from: transaction,
            walletId: walletId) else {
            return
        }

        queue.async { [weak self] in
            guard let self else { return }
            self.pendingReceiveTransfers.append(pendingTransfer)
            self.resolvePendingReceiveTransfersOnQueue()
        }
    }

    static func pendingReceiveTransfer(
        from transaction: CoinbaseTransaction,
        walletId: Data,
        now: Date = Date()
    ) -> CoinbasePendingReceiveTransfer? {
        guard let address = transaction.to?.address?.trimmingCharacters(in: .whitespacesAndNewlines),
              !address.isEmpty,
              let amount = coinbaseDashAmount(from: transaction.amount),
              amount > 0 else {
            return nil
        }

        let minimumTimestamp = coinbaseTimestamp(from: transaction.createdAt)
            ?? (now.timeIntervalSince1970 - Self.receiveLookbackWindow)

        return CoinbasePendingReceiveTransfer(
            walletId: walletId,
            address: address,
            amount: amount,
            minimumTimestamp: minimumTimestamp)
    }

    // txidWire follows the `Transaction.txHashData` convention (wire-order txid),
    // which is exactly what markCoinbaseTransaction keys on.
    // Called when the send ends, and only the active wallet can send.
    func track(sentTransactionTxidWire txidWire: Data) {
        markCoinbaseTransaction(
            txHash: txidWire, walletId: WalletEnvironment.activeWalletId(for: WalletEnvironment.networkKind))
    }

    private func resolvePendingReceiveTransfers() {
        queue.async { [weak self] in
            guard let self else { return }
            self.resolvePendingReceiveTransfersOnQueue()
        }
    }

    private func resolvePendingReceiveTransfersOnQueue() {
        guard !pendingReceiveTransfers.isEmpty else { return }
        // The resolver only accepts rows at/after each transfer's
        // `minimumTimestamp`; fetch from the oldest one, padded a day for
        // the firstSeen-vs-display-date skew, instead of the whole wallet.
        let oldestMinimum = pendingReceiveTransfers.map(\.minimumTimestamp).min() ?? 0
        let cutoff = Date(timeIntervalSince1970: max(0, oldestMinimum - 86_400))
        guard let snapshot = CoinbaseWalletTransactionSnapshot.recent(since: cutoff) else {
            return
        }

        let resolution = CoinbaseTransactionMetadataResolver.resolve(
            pendingTransfers: pendingReceiveTransfers,
            against: snapshot)
        for txHash in resolution.matchedTxHashes {
            markCoinbaseTransaction(txHash: txHash, walletId: snapshot.walletId)
        }
        pendingReceiveTransfers = resolution.unresolved
    }

    private func markCoinbaseTransaction(txHash: Data, walletId: Data?) {
        var metadata = TransactionMetadata(txHash: txHash, walletId: walletId)
        metadata.service = ServiceName.coinbase.rawValue
        metadataDao.update(dto: metadata)
    }

    static func walletTxHashData(from hash: String?) -> Data? {
        guard let hash = hash?.trimmingCharacters(in: .whitespacesAndNewlines),
              !hash.isEmpty,
              let data = Data(hex: hash) else {
            return nil
        }

        return Data(data.reversed())
    }

    private static func coinbaseDashAmount(from amount: Amount?) -> UInt64? {
        guard let amountString = amount?.amount,
              let decimal = Decimal(string: amountString, locale: Locale(identifier: "en_US_POSIX")) else {
            return nil
        }

        return decimal.plainDashAmount
    }

    private static func coinbaseTimestamp(from createdAt: String?) -> TimeInterval? {
        guard let createdAt = createdAt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !createdAt.isEmpty else {
            return nil
        }

        if let date = Self.iso8601Formatter.date(from: createdAt) {
            return date.timeIntervalSince1970
        }

        return Self.iso8601FractionalFormatter.date(from: createdAt)?.timeIntervalSince1970
    }

    private static let iso8601Formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withDashSeparatorInDate, .withColonSeparatorInTime]
        return formatter
    }()

    private static let iso8601FractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}

extension String {
    func coinbaseAmount() -> String {
        let locale = Locale(identifier: "en_US")

        guard locale.decimalSeparator != Locale.current.decimalSeparator else {
            return self
        }

        return localizedAmount(locale: locale)
    }
}

// MARK: - Coinbase + CoinbaseAPIAccessTokenProvider

extension Coinbase: CoinbaseAPIAccessTokenProvider {
    var accessToken: String? {
        auth.accessToken
    }

    func refreshTokenIfNeeded() async throws {
        try await auth.refreshTokenIfNeeded()
    }
}
