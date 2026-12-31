//
//  CardsRelayModels.swift
//  DashWallet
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

// MARK: - Amount

/// A money amount kept as the exact decimal text CardsRelay sent; no rounding.
struct CardsRelayAmount: Hashable {
    let text: String

    /// The amount as a `Decimal`, read on demand; `nil` unless the whole text is an optional `-`, digits and an
    /// optional fractional part (`Decimal(string:)` alone would read a numeric prefix and ignore the rest), at most
    /// 30 bytes after the sign (`Decimal` would round a longer one; the limit of `GiftCardPaymentGuard`). A premium
    /// card's discount is negative.
    var decimal: Decimal? {
        guard Self.isPlainDecimal(text) else { return nil }
        return Decimal(string: text, locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func isPlainDecimal(_ text: String) -> Bool {
        let unsigned = text.utf8.first == UInt8(ascii: "-") ? text.utf8.dropFirst() : text.utf8[...]
        guard unsigned.count <= 30 else { return false }
        let parts = unsigned.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        return (1...2).contains(parts.count)
            && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") } }
    }
}

// MARK: - Merchant

enum CardsRelayRedeemType: Equatable {
    case number, pin, barcode, url
    case unrecognised(String)

    /// The string CardsRelay sends.
    var wire: String {
        switch self {
        case .number: return "number"
        case .pin: return "pin"
        case .barcode: return "barcode"
        case .url: return "url"
        case .unrecognised(let text): return text
        }
    }

    init(wire text: String) {
        switch text {
        case "number": self = .number
        case "pin": self = .pin
        case "barcode": self = .barcode
        case "url": self = .url
        default: self = .unrecognised(text)
        }
    }
}

struct CardsRelayFixedDenomination: Equatable {
    let amount: CardsRelayAmount
    /// 0 = sold out but still listed; `nil` = not sent.
    let stock: Int?
    /// `nil` when CardsRelay sends none (a sold-out denomination), never 0.
    let savingsBasisPoints: Int?
}

struct CardsRelaySavingsBand: Equatable {
    let min: CardsRelayAmount
    let max: CardsRelayAmount
    let basisPoints: Int
}

enum CardsRelayDenominations: Equatable {
    case fixed([CardsRelayFixedDenomination])
    case range(min: CardsRelayAmount, max: CardsRelayAmount, bands: [CardsRelaySavingsBand])
    /// A `denominationsType` the client does not know.
    case unrecognised(String)
}

struct CardsRelayMerchant: Equatable {
    let id: String
    /// `false`: retired, sold out, switched off, or not orderable by this client.
    let isEnabled: Bool
    /// `nil`: CardsRelay does not know it yet (sent as null for some real merchants).
    let redeemType: CardsRelayRedeemType?
    /// `savingsPercentage` in basis points; signed, negative for a premium card.
    let lowestSavingsBasisPoints: Int
    let denominations: CardsRelayDenominations
}

extension CardsRelayMerchant: Decodable {
    private enum CodingKeys: String, CodingKey {
        case id, enabled, denominationsType, denominations, savingsPercentage
        case savingsByDenomination, savingsByRange, redeemType, stock
    }

    private struct Band: Decodable {
        let min: String
        let max: String
        let bps: Int
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        isEnabled = try container.decode(Bool.self, forKey: .enabled)
        redeemType = try container.decodeIfPresent(String.self, forKey: .redeemType).map {
            CardsRelayRedeemType(wire: $0)
        }
        lowestSavingsBasisPoints = try container.decode(Int.self, forKey: .savingsPercentage)

        let type = try container.decode(String.self, forKey: .denominationsType)
        switch type {
        case "fixed":
            let amounts = try container.decode([String].self, forKey: .denominations)
            // A null for one denomination reads as not known for that one, never fails the merchant.
            let savings = try container.decodeIfPresent([String: Int?].self, forKey: .savingsByDenomination) ?? [:]
            let stock = try container.decodeIfPresent([String: Int?].self, forKey: .stock) ?? [:]
            denominations = .fixed(amounts.map {
                CardsRelayFixedDenomination(amount: CardsRelayAmount(text: $0),
                                            stock: stock[$0].flatMap { $0 },
                                            savingsBasisPoints: savings[$0].flatMap { $0 })
            })
        case "range":
            let limits = try container.decode([String].self, forKey: .denominations)
            guard limits.count == 2 else {
                throw DecodingError.dataCorruptedError(forKey: .denominations, in: container,
                                                       debugDescription: "a range needs exactly [min, max]")
            }
            let bands = try container.decodeIfPresent([Band].self, forKey: .savingsByRange) ?? []
            denominations = .range(min: CardsRelayAmount(text: limits[0]),
                                   max: CardsRelayAmount(text: limits[1]),
                                   bands: bands.map {
                                       CardsRelaySavingsBand(min: CardsRelayAmount(text: $0.min),
                                                             max: CardsRelayAmount(text: $0.max),
                                                             basisPoints: $0.bps)
                                   })
        default:
            denominations = .unrecognised(type)
        }
    }
}

// MARK: - Order request

enum CardsRelayOrderAmount: Equatable {
    /// A fixed card, sent as items `[{denomination, quantity: 1}]`.
    case denomination(CardsRelayAmount)
    /// A range card, sent as `fiatAmount` with at most 2 decimals.
    case range(CardsRelayAmount)

    /// The same kind and value, however the value is spelled (`25`, `25.00`).
    func asksFor(_ other: CardsRelayOrderAmount) -> Bool {
        switch self {
        case .denomination(let amount):
            guard case .denomination(let others) = other else { return false }
            return amount.decimal == others.decimal
        case .range(let amount):
            guard case .range(let others) = other else { return false }
            return amount.decimal == others.decimal
        }
    }
}

struct CardsRelayOrderRequest: Equatable {
    /// Catalogue id `"{productId}-fixed|-range"`.
    let merchantId: String
    let amount: CardsRelayOrderAmount
    /// Regular Dash address; never logged.
    let refundAddress: String
    /// Purchase attempt key, 1–255 printable ASCII (`isAttemptKey`); `placeOrder` refuses any other before sending.
    let attemptKey: String
    /// How the order is to be paid; every send of the attempt names the same one.
    let paymentNetwork: CardsRelayPaymentNetwork

    static func isAttemptKey(_ key: String) -> Bool {
        (1...255).contains(key.utf8.count) && key.utf8.allSatisfy { (0x21...0x7E).contains($0) }
    }
}

extension CardsRelayOrderRequest: CustomStringConvertible, CustomReflectable {
    var description: String {
        "CardsRelayOrderRequest(merchantId: \(CardsRelayLog.clean(merchantId)), "
            + "paymentNetwork: \(CardsRelayLog.name(of: paymentNetwork)))"
    }

    var customMirror: Mirror {
        Mirror(self, children: ["merchantId": CardsRelayLog.clean(merchantId),
                                "paymentNetwork": CardsRelayLog.name(of: paymentNetwork)])
    }
}

// MARK: - Order

enum CardsRelayOrderStatus: Equatable {
    case unpaid, paid, fulfilled, rejected
    case unrecognised(String)

    /// The string CardsRelay sends.
    var wire: String {
        switch self {
        case .unpaid: return "unpaid"
        case .paid: return "paid"
        case .fulfilled: return "fulfilled"
        case .rejected: return "rejected"
        case .unrecognised(let text): return text
        }
    }

    init(wire text: String) {
        switch text {
        case "unpaid": self = .unpaid
        case "paid": self = .paid
        case "fulfilled": self = .fulfilled
        case "rejected": self = .rejected
        default: self = .unrecognised(text)
        }
    }
}

enum CardsRelayOrderProgress: Equatable {
    case awaitingPayment
    /// Paid, and every unrecognised status: reported as paid, never as rejected.
    case inProgress
    case fulfilled
    case rejected
}

enum CardsRelayOrderReason: Equatable {
    case quoteExpired, underpaid, cancelled, refundPending, refunded
    /// Retired by CardsRelay, still read as known.
    case fulfilmentFailed
    case unrecognised(String)

    /// The string CardsRelay sends.
    var wire: String {
        switch self {
        case .quoteExpired: return "QUOTE_EXPIRED"
        case .underpaid: return "UNDERPAID"
        case .cancelled: return "CANCELLED"
        case .refundPending: return "REFUND_PENDING"
        case .refunded: return "REFUNDED"
        case .fulfilmentFailed: return "FULFILMENT_FAILED"
        case .unrecognised(let text): return text
        }
    }

    init(wire text: String) {
        switch text {
        case "QUOTE_EXPIRED": self = .quoteExpired
        case "UNDERPAID": self = .underpaid
        case "CANCELLED": self = .cancelled
        case "REFUND_PENDING": self = .refundPending
        case "REFUNDED": self = .refunded
        case "FULFILMENT_FAILED": self = .fulfilmentFailed
        default: self = .unrecognised(text)
        }
    }
}

enum CardsRelayPartialRefundStatus: Equatable {
    case refundPending, refunded
    case unrecognised(String)

    init(wire text: String) {
        switch text {
        case "REFUND_PENDING": self = .refundPending
        case "REFUNDED": self = .refunded
        default: self = .unrecognised(text)
        }
    }
}

/// How a card's barcode is drawn.
enum CardsRelayBarcodeFormat: Equatable {
    case code128, code128a, itf, code39, pdf417, ean13, upca, qr
    case unrecognised(String)

    /// The string CardsRelay sends.
    var wire: String {
        switch self {
        case .code128: return "code128"
        case .code128a: return "code128a"
        case .itf: return "itf"
        case .code39: return "code39"
        case .pdf417: return "pdf417"
        case .ean13: return "ean13"
        case .upca: return "upca"
        case .qr: return "qr"
        case .unrecognised(let text): return text
        }
    }

    init(wire text: String) {
        switch text {
        case "code128": self = .code128
        case "code128a": self = .code128a
        case "itf": self = .itf
        case "code39": self = .code39
        case "pdf417": self = .pdf417
        case "ean13": self = .ean13
        case "upca": self = .upca
        case "qr": self = .qr
        default: self = .unrecognised(text)
        }
    }
}

/// A value that holds a secret (a card secret, a session credential, a refund address, an email or a login code):
/// its description, debug description, `dump` and `Mirror` name the type only.
protocol CardsRelaySecretHolder: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

extension CardsRelaySecretHolder {
    var description: String { "\(Self.self)(secrets hidden)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Card secrets: never logged; the descriptions name none of them.
struct CardsRelayCard: Equatable {
    /// `nil`: CardsRelay sent none.
    let redeemType: CardsRelayRedeemType?
    let number: String?
    let pin: String?
    /// The data a barcode encodes; any redeem type can carry one. `nil`: show `number`.
    let barcodeValue: String?
    /// `nil`: CardsRelay does not know the format; show `barcodeValue` as text.
    let barcodeFormat: CardsRelayBarcodeFormat?
    /// CardsRelay's sample picture, sent on mock cards only; it encodes nothing and is never shown for a real card.
    let barcodeURL: String?
    let redeemURL: String?
    let redeemURLChallenge: String?
}

extension CardsRelayCard: CardsRelaySecretHolder {}

extension CardsRelayCard: Decodable {
    private enum CodingKeys: String, CodingKey {
        case redeemType, number, pin, barcodeValue, barcodeFormat, barcodeUrl, redeemUrl, redeemUrlChallenge
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        redeemType = try container.decodeIfPresent(String.self, forKey: .redeemType)
            .map(CardsRelayRedeemType.init(wire:))
        number = try container.decodeIfPresent(String.self, forKey: .number)
        pin = try container.decodeIfPresent(String.self, forKey: .pin)
        // A barcode field or the redeem challenge of any JSON type but string reads as nil;
        // the rest of the order still decodes.
        barcodeValue = try? container.decodeIfPresent(String.self, forKey: .barcodeValue)
        barcodeFormat = (try? container.decodeIfPresent(String.self, forKey: .barcodeFormat))
            .map(CardsRelayBarcodeFormat.init(wire:))
        redeemURLChallenge = try? container.decodeIfPresent(String.self, forKey: .redeemUrlChallenge)
        barcodeURL = try container.decodeIfPresent(String.self, forKey: .barcodeUrl)
        redeemURL = try container.decodeIfPresent(String.self, forKey: .redeemUrl)
    }
}

/// All four details or the whole value is `nil`. `address` counts as the refund address: never logged.
struct CardsRelayRefund: Equatable {
    let txId: String
    let cryptoAmount: CardsRelayAmount
    let address: String
    let sentAt: Date
}

extension CardsRelayRefund: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String { "CardsRelayRefund(txId: \(CardsRelayLog.cleanTxId(txId)), address hidden)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: ["txId": CardsRelayLog.cleanTxId(txId)]) }
}

struct CardsRelayPartialRefund: Equatable {
    let cardsRefunded: Int
    let status: CardsRelayPartialRefundStatus
    /// `nil` unless all four details were sent; count and status are kept.
    let details: CardsRelayRefund?
}

/// How an order is asked to be paid. Not `PaymentNetwork`, which is the Dash network (mainnet, testnet).
enum CardsRelayPaymentNetwork: Equatable {
    case core, shielded
}

/// What an answer says about an order's payment network. Not `PaymentNetwork`, which is the Dash network.
enum CardsRelayOrderNetwork: Equatable {
    case core, shielded
    /// `network` is missing or null.
    case notNamed
    /// Any other value; its text is not kept.
    case unrecognised

    init(wire text: String) {
        switch text {
        case "core": self = .core
        case "shielded": self = .shielded
        default: self = .unrecognised
        }
    }

    /// Whether this is the payment network asked for. An order that names none counts as Core.
    func matches(_ asked: CardsRelayPaymentNetwork) -> Bool {
        switch (self, asked) {
        case (.core, .core), (.notNamed, .core), (.shielded, .shielded):
            return true
        case (.core, .shielded), (.notNamed, .shielded), (.shielded, .core),
             (.unrecognised, .core), (.unrecognised, .shielded):
            return false
        }
    }
}

struct CardsRelayOrder: Equatable {
    let id: String
    let status: CardsRelayOrderStatus
    let network: CardsRelayOrderNetwork
    /// Set when rejected, absent otherwise.
    let reason: CardsRelayOrderReason?
    let paymentCryptoAmount: CardsRelayAmount
    let paymentCryptoCurrency: String
    let paymentFiatAmount: CardsRelayAmount
    let paymentFiatCurrency: String
    let rate: CardsRelayAmount
    /// Negative for a premium card.
    let percentDiscount: CardsRelayAmount
    /// `savings`: the same saving in signed basis points; `nil` when not sent, never 0.
    let savingsBasisPoints: Int?
    /// `paymentUrls["DASH.DASH"]`, a BIP21 URI.
    let paymentURI: String?
    /// `paymentUrls["DASH.SHIELDED"]`, the link of a shielded order; `nil` when missing or no text.
    let shieldedPaymentURI: String?
    let expiresAt: Date
    /// `nil` only for older orders.
    let refundAddress: String?
    /// `nil` = not in this response ("not known"), never "no cards".
    let cards: [CardsRelayCard]?
    let refund: CardsRelayRefund?
    let partialRefund: CardsRelayPartialRefund?
    /// The refund's transaction id as CardsRelay sent it, also when the rest of the refund is missing or unreadable.
    var refundTxId: String?

    /// The one refund transaction id CardsRelay gave: the whole refund's, else the id alone.
    var givenRefundTxId: String? { refund?.txId ?? refundTxId }

    var progress: CardsRelayOrderProgress {
        switch status {
        case .unpaid: return .awaitingPayment
        case .paid, .unrecognised: return .inProgress
        case .fulfilled: return .fulfilled
        case .rejected: return .rejected
        }
    }
}

extension CardsRelayPartialRefund: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String {
        "CardsRelayPartialRefund(cardsRefunded: \(cardsRefunded), status: \(statusName), "
            + "details: \(details?.description ?? "nil"))"
    }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: ["cardsRefunded": cardsRefunded, "status": statusName,
                                "details": details?.description ?? "nil"])
    }

    private var statusName: String {
        switch status {
        case .refundPending: return "refundPending"
        case .refunded: return "refunded"
        case .unrecognised: return "unrecognised"
        }
    }
}

extension CardsRelayOrder: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    var description: String {
        "CardsRelayOrder(id: \(CardsRelayLog.clean(id)), status: \(CardsRelayLog.name(of: status)), "
            + "network: \(CardsRelayLog.name(of: network)), "
            + "reason: \(reason.map { CardsRelayLog.name(of: $0) } ?? "nil"), "
            + "refund: \(refund?.description ?? "nil"), partialRefund: \(partialRefund?.description ?? "nil"), "
            + "payment URI, refund address and cards hidden)"
    }

    var debugDescription: String { description }

    var customMirror: Mirror {
        Mirror(self, children: [
            "id": CardsRelayLog.clean(id),
            "status": CardsRelayLog.name(of: status),
            "network": CardsRelayLog.name(of: network),
            "reason": reason.map { CardsRelayLog.name(of: $0) } ?? "nil",
            "refund": refund?.description ?? "nil",
            "partialRefund": partialRefund?.description ?? "nil",
        ])
    }
}

extension CardsRelayOrder: Decodable {
    private enum CodingKeys: String, CodingKey {
        case id, status, network, reason, paymentCryptoAmount, paymentCryptoCurrency, paymentFiatAmount
        case paymentFiatCurrency, rate, percentDiscount, savings, paymentUrls, expiresAt, refundAddress
        case cards, refund, partialRefund
    }

    private enum PaymentURLKey: String, CodingKey {
        case dash = "DASH.DASH"
        case shielded = "DASH.SHIELDED"
    }

    private struct RefundDetails: Decodable, CardsRelaySecretHolder {
        let txId: String?
        let cryptoAmount: String?
        let address: String?
        let sentAt: String?

        private enum CodingKeys: String, CodingKey { case txId, cryptoAmount, address, sentAt }

        /// Each field on its own: one of the wrong type is missing, and the others are kept.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            txId = (try? container.decodeIfPresent(String.self, forKey: .txId)).flatMap { $0 }
            cryptoAmount = (try? container.decodeIfPresent(String.self, forKey: .cryptoAmount)).flatMap { $0 }
            address = (try? container.decodeIfPresent(String.self, forKey: .address)).flatMap { $0 }
            sentAt = (try? container.decodeIfPresent(String.self, forKey: .sentAt)).flatMap { $0 }
        }

        var refund: CardsRelayRefund? {
            guard let txId, let cryptoAmount, let address, let sentAt,
                  let date = CardsRelayOrder.parseDate(sentAt) else { return nil }
            return CardsRelayRefund(txId: txId, cryptoAmount: CardsRelayAmount(text: cryptoAmount),
                                    address: address, sentAt: date)
        }
    }

    private struct PartialRefundWire: Decodable {
        let cardsRefunded: Int?
        let status: String?
        let details: RefundDetails

        private enum CodingKeys: String, CodingKey { case cardsRefunded, status }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            cardsRefunded = try container.decodeIfPresent(Int.self, forKey: .cardsRefunded)
            status = try container.decodeIfPresent(String.self, forKey: .status)
            details = try RefundDetails(from: decoder)
        }
    }

    fileprivate static func parseDate(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return plain.date(from: text) ?? fractional.date(from: text)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        status = CardsRelayOrderStatus(wire: try container.decode(String.self, forKey: .status))
        // Missing and null are «not named»; a value of any other type but string is «unrecognised», never a failure.
        if (try? container.decodeNil(forKey: .network)) ?? true {
            network = .notNamed
        } else {
            network = (try? container.decode(String.self, forKey: .network))
                .map(CardsRelayOrderNetwork.init(wire:)) ?? .unrecognised
        }
        reason = try container.decodeIfPresent(String.self, forKey: .reason).map(CardsRelayOrderReason.init(wire:))
        paymentCryptoAmount = CardsRelayAmount(text: try container.decode(String.self, forKey: .paymentCryptoAmount))
        paymentCryptoCurrency = try container.decode(String.self, forKey: .paymentCryptoCurrency)
        paymentFiatAmount = CardsRelayAmount(text: try container.decode(String.self, forKey: .paymentFiatAmount))
        paymentFiatCurrency = try container.decode(String.self, forKey: .paymentFiatCurrency)
        rate = CardsRelayAmount(text: try container.decode(String.self, forKey: .rate))
        percentDiscount = CardsRelayAmount(text: try container.decode(String.self, forKey: .percentDiscount))
        savingsBasisPoints = try container.decodeIfPresent(Int.self, forKey: .savings)
        // Only the two Dash URIs are read: another currency's null or odd value never fails the order or hides it.
        let paymentUrls = try? container.nestedContainer(keyedBy: PaymentURLKey.self, forKey: .paymentUrls)
        paymentURI = (try? paymentUrls?.decodeIfPresent(String.self, forKey: .dash)).flatMap { $0 }
        shieldedPaymentURI = (try? paymentUrls?.decodeIfPresent(String.self, forKey: .shielded)).flatMap { $0 }

        let expiresText = try container.decode(String.self, forKey: .expiresAt)
        guard let expires = Self.parseDate(expiresText) else {
            throw DecodingError.dataCorruptedError(forKey: .expiresAt, in: container,
                                                   debugDescription: "expiresAt is not an ISO-8601 date")
        }
        expiresAt = expires

        refundAddress = try container.decodeIfPresent(String.self, forKey: .refundAddress)
        cards = try container.decodeIfPresent([CardsRelayCard].self, forKey: .cards)
        let refundDetails = (try? container.decodeIfPresent(RefundDetails.self, forKey: .refund)).flatMap { $0 }
        refund = refundDetails?.refund
        refundTxId = refundDetails?.txId

        if let wire = try container.decodeIfPresent(PartialRefundWire.self, forKey: .partialRefund),
           let count = wire.cardsRefunded, let statusText = wire.status {
            partialRefund = CardsRelayPartialRefund(cardsRefunded: count,
                                                    status: CardsRelayPartialRefundStatus(wire: statusText),
                                                    details: wire.details.refund)
        } else {
            partialRefund = nil
        }
    }
}

/// What `CardsRelayAPI.checkSession()` found for the call's wallet and network.
enum CardsRelaySessionState: Equatable {
    /// No session for the wallet and network (also: no active wallet, a retired item, an earlier install's item).
    case none
    /// A session whose access credential is valid now, after a renewal if one was needed.
    case active
}
