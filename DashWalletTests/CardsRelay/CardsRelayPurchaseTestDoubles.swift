//
//  CardsRelayPurchaseTestDoubles.swift
//  DashWalletTests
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

@testable import dashpay
import Foundation
import SQLite
import SwiftDashSDK

/// Everything around a CardsRelay purchase, scripted: what CardsRelay answers, what the wallet and the network do. The
/// store and its database are real, and so is the send service from the PIN on; only the SDK's broadcast is a script.
@MainActor
final class CardsRelayPurchaseWorld {
    /// `slotTaken` and `walletStopping` are develop's refusals of the send (`SendInFlight`), thrown before anything is handed over.
    enum Broadcast { case accepted, rejected, unknown, throwsUnclassified, slotTaken, walletStopping }
    enum PIN { case entered, cancelled, failed }

    static let wallet = Data(repeating: 0xA1, count: 32)
    static let otherWallet = Data(repeating: 0xB2, count: 32)
    static let paymentAddress = CardsRelaySavedOrder.fixturePaymentAddress
    static let refundAddress = "yRefundMarked"
    /// $23.70 at $40 per Dash.
    static let confirmedDuffs: UInt64 = 59_250_000
    static let fee: UInt64 = 226

    final class Orders: CardsRelayOrdering {
        struct Sent: Equatable {
            let request: CardsRelayOrderRequest
            let session: CardsRelaySessionKey
        }

        /// The answers in turn; the last one repeats.
        var answers: [Swift.Result<CardsRelayOrder, Error>] = []
        /// Runs while an order is being placed.
        var whilePlacing: () -> Void = {}
        /// How long CardsRelay takes to answer, in nanoseconds.
        var answerDelay: UInt64 = 0
        /// Runs while the sign-in is being read.
        var whileReadingSignIn: () -> Void = {}
        /// The sign-in the wallet has now; `nil` when the session ended.
        var signIn: Int? = 1
        /// Thrown when the session cannot be read.
        var signInFailure: CardsRelayError?
        private(set) var sent: [Sent] = []

        func placeOrder(_ request: CardsRelayOrderRequest,
                        expecting: CardsRelaySessionKey) async throws -> CardsRelayOrder {
            sent.append(Sent(request: request, session: expecting))
            whilePlacing()
            if answerDelay > 0 { try? await Task.sleep(nanoseconds: answerDelay) }
            return try (answers.count > 1 ? answers.removeFirst() : answers[0]).get()
        }

        func signIn(for session: CardsRelaySessionKey) async throws -> Int {
            whileReadingSignIn()
            if let signInFailure { throw signInFailure }
            guard let signIn else { throw CardsRelayError.noSession }
            return signIn
        }
    }

    /// Every transaction handed to the network; the send broadcasts off the main actor.
    final class Network: @unchecked Sendable {
        struct Payment {
            let address: String
            let amount: UInt64
            let txId: Data
        }

        private let lock = NSLock()
        private var handedOver: [Payment] = []

        var payments: [Payment] { lock.withLock { handedOver } }

        /// Runs right before a payment is handed over: its txid is written, nothing is sent yet.
        var beforeHandOver: () -> Void = {}

        func handOver(_ payment: Payment) {
            beforeHandOver()
            lock.withLock { handedOver.append(payment) }
        }
    }

    let orders = Orders()
    let db: Connection
    let store: CardsRelayOrderStore
    let wait: CardsRelayOrderWait
    /// The clock of the order wait.
    var uptime: Duration = .zero
    /// The device's clock.
    var time = Date(timeIntervalSince1970: 1_800_000_000)

    var context = CardsRelayCallContext(walletId: wallet, network: .testnet)
    var destination: (address: String, walletId: Data)? = (refundAddress, wallet)
    var startRefusal: SendAmountError?
    var coversQuote = true
    var priceAnswer = CardsRelayPurchase.PriceAnswer.goOn
    var whilePriceIsAsked: () -> Void = {}
    var pin = PIN.entered
    var whilePINIsOpen: () -> Void = {}
    /// Runs before each reading of the device's clock.
    var whenClockIsRead: () -> Void = {}
    var broadcast = Broadcast.accepted

    var whenLogged: (CardsRelayPurchaseLog.Step) -> Void = { _ in }
    /// Runs while the payment's transaction is built, before the PIN prompt.
    var whileTransactionIsBuilt: () -> Void = {}

    private(set) var keysMade = 0
    private(set) var addressesRead = 0
    private(set) var priceQuestions: [UInt64] = []
    private(set) var debitsAsked: [UInt64] = []
    let network = Network()
    var broadcasts: [Network.Payment] { network.payments }
    private(set) var records: [GiftCardPurchaseRecord] = []
    private(set) var steps: [CardsRelayPurchaseLog.Step] = []

    init(database: Connection? = nil) throws {
        let db = try database ?? CardsRelayTestDatabase.migrated()
        self.db = db
        store = CardsRelayOrderStore(connection: db, purchaseRowsDeleted: { _ in })
        var read: () -> Duration = { .zero }
        wait = CardsRelayOrderWait(now: { read() }, sleep: { _ in try? await Task.sleep(for: .seconds(3_600)) })
        orders.answers = [.success(try Self.order())]
        read = { [unowned self] in self.uptime }
    }

    func makePurchase(record: ((GiftCardPurchaseRecord) async -> Bool)? = nil,
                      store: CardsRelayOrderStore? = nil) -> CardsRelayPurchase {
        CardsRelayPurchase(CardsRelayPurchase.Dependencies(
            context: { [unowned self] in context },
            orders: orders,
            startRefusal: { [unowned self] _ in startRefusal },
            coversQuote: { [unowned self] _ in coversQuote },
            receiveDestination: { [unowned self] in
                addressesRead += 1
                return destination
            },
            wait: wait,
            store: store ?? self.store,
            payments: SendCoinsService(sendToAddress: { [unowned self] address, amount, sessionAuthSufficient, check in
                precondition(!sessionAuthSufficient, "every payment asks for the PIN")
                return try await send(to: address, amount: amount, lastCheck: check)
            }),
            record: record ?? { [unowned self] in
                records.append($0)
                return true
            },
            now: { [unowned self] in
                whenClockIsRead()
                return time
            },
            makeKey: { [unowned self] in
                keysMade += 1
                return "key-\(keysMade)"
            },
            log: { [unowned self] in
                steps.append($0)
                whenLogged($0)
            }))
    }

    func card(_ price: String = "25", range: Bool = false) -> CardsRelayPurchase.Card {
        let amount = CardsRelayAmount(text: price)
        return CardsRelayPurchase.Card(
            merchantId: "mock-number-fixed", amount: range ? .range(amount) : .denomination(amount),
            price: Decimal(string: price) ?? 0, merchantName: "Mock Number", merchantUrl: "https://mock.example",
            merchantIconUrl: "https://mock.example/icon.png")
    }

    var approval: GiftCardPaymentGuard.Approval {
        GiftCardPaymentGuard.Approval(amount: Self.confirmedDuffs, fiatAmount: Decimal(string: "23.70") ?? 0, rate: 40,
                                      rateRetrievedAt: Int(time.timeIntervalSince1970))
    }

    var isScreenGone = false

    @discardableResult
    func buy(_ purchase: CardsRelayPurchase,
             _ card: CardsRelayPurchase.Card? = nil,
             onlyRepeats: Bool = false) async -> CardsRelayPurchase.Result {
        await purchase.buy(card ?? self.card(), approval: approval, onlyRepeats: onlyRepeats,
                           isScreenGone: { [unowned self] in isScreenGone }, askPrice: { [unowned self] quoted in
            priceQuestions.append(quoted)
            whilePriceIsAsked()
            return priceAnswer
        })
    }

    func savedOrders() async throws -> [CardsRelaySavedOrder] {
        try await store.unlinkedOrders(walletId: Self.wallet, network: .testnet).map(\.order)
    }

    func passOrderWait() { uptime += .seconds(10) }

    // MARK: - CardsRelay's order

    /// An order that can be paid and expires 30 minutes after the world's first time, unless told otherwise.
    static func order(id: String = "order-1", duffs: UInt64 = confirmedDuffs, status: String = "unpaid",
                      refund: String? = refundAddress, network: String? = nil,
                      expiresAt: String = "2027-01-15T08:30:00Z") throws -> CardsRelayOrder {
        let dash = "\(Decimal(duffs) / 100_000_000)"
        var object: [String: Any] = [
            "id": id, "status": status, "paymentCryptoAmount": dash, "paymentCryptoCurrency": "DASH",
            "paymentFiatAmount": "23.70", "paymentFiatCurrency": "USD", "rate": "40", "percentDiscount": "5.2", "savings": 525,
            "paymentUrls": ["DASH.DASH": "dash:\(paymentAddress)?amount=\(dash)"], "expiresAt": expiresAt,
        ]
        object["refundAddress"] = refund
        object["network"] = network
        return try JSONDecoder().decode(CardsRelayOrder.self, from: JSONSerialization.data(withJSONObject: object))
    }

    // MARK: - The send

    private func send(to address: String, amount: UInt64,
                      lastCheck: WalletSendService.LastSendCheck?) async throws -> Data {
        let number = UInt8(debitsAsked.count + 1)
        let txHash = Data(repeating: number, count: 32)
        let network = network
        let outcome = broadcast
        let prepared = PreparedStandardSend(
            txData: Data([number]), txHash: txHash, fee: Self.fee, address: address, amount: amount,
            broadcastAction: {
                switch outcome {
                case .slotTaken: throw Self.sendError(WalletSendService.ErrorCode.sendInFlight.rawValue)
                case .walletStopping: throw Self.sendError(WalletSendService.ErrorCode.walletStopping.rawValue)
                case .accepted, .rejected, .unknown, .throwsUnclassified: break
                }
                network.handOver(Network.Payment(address: address, amount: amount, txId: Data(txHash.reversed())))
                let txid = txHash.hexEncodedString()
                switch outcome {
                case .accepted: return .accepted(txid: txid)
                case .rejected: return .rejected(txid: txid, reason: "not started")
                case .unknown: return .unknown(txid: txid, reason: "timeout")
                case .throwsUnclassified: throw PlatformWalletError.deserialization("", payment: .maybeSent)
                case .slotTaken, .walletStopping: preconditionFailure("thrown before the hand-over")
                }
            })
        whileTransactionIsBuilt()
        return try await WalletSendService.finish(prepared, lastCheck: lastCheck, authorize: { [unowned self] in
            debitsAsked.append(prepared.debit)
            whilePINIsOpen()
            switch pin {
            case .entered: break
            case .cancelled: throw Self.sendError(1)
            case .failed: throw Self.sendError(2)
            }
        })
    }

    /// An error of `WalletSendService` by its stable code: 1 the PIN was cancelled, 2 it failed, 13 and 14 the send slot and a stopping wallet.
    private static func sendError(_ code: Int) -> NSError {
        NSError(domain: "org.dashfoundation.dash.wallet-send-service", code: code)
    }
}
