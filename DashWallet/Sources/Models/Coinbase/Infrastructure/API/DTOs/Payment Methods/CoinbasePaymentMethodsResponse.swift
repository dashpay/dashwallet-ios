//
//  CoinbasePaymentMethodsResponse.swift
//  Coinbase
//
//  Created by hadia on 31/05/2022.
//

import Foundation

// MARK: - CoinbasePaymentMethodsResponse

struct CoinbasePaymentMethodsResponse: Codable {
    let paymentMethods: [CoinbasePaymentMethod]
    
    enum CodingKeys: String, CodingKey {
        case paymentMethods = "payment_methods"
    }
}

// MARK: - CoinbasePaymentMethod + Equatable

extension CoinbasePaymentMethod: Equatable {
    static func == (lhs: CoinbasePaymentMethod, rhs: CoinbasePaymentMethod) -> Bool {
        lhs.id == rhs.id
    }
}

// MARK: - CoinbasePaymentMethod

struct CoinbasePaymentMethod: Codable {
    let id: String
    let name: String
    let type: PaymentMethodType
    let allowBuy: Bool
    let allowSell: Bool
    let allowDeposit: Bool
    let allowWithdraw: Bool
    let currency: String?
    let updatedAt: String?
    let createdAt: String?
    let verified: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case type
        case name
        case currency
        case updatedAt = "updated_at"
        case createdAt = "created_at"
        case allowBuy = "allow_buy"
        case allowSell = "allow_sell"
        case allowDeposit = "allow_deposit"
        case allowWithdraw = "allow_withdraw"
        case verified
    }
}

// MARK: - FiatAccount

struct FiatAccount: Codable {
    let id: String?
    let resource: String?
    let resourcePath: String?

    enum CodingKeys: String, CodingKey {
        case id
        case resource
        case resourcePath = "resource_path"
    }
}

// MARK: - MinimumPurchaseAmount

struct MinimumPurchaseAmount: Codable {
    let amount, currency: String?
}

// MARK: - PaymentMethodType

public enum PaymentMethodType: String, Codable {
    case achBankAccount = "ACH"
    case sepaBankAccount = "SEPA"
    case idealBankAccount = "IDEAL"
    case fiatAccount = "COINBASE_FIAT_ACCOUNT"
    case bankWire = "BANK_WIRE"
    case creditCard = "CREDIT_CARD"
    case secure3dCard = "SECURE3D_CARD"
    case eftBankAccount = "EFT"
    case interac = "INTERAC"
    case applePay = "APPLE_PAY"
    case googlePay = "GOOGLE_PAY"
    case payPal = "PAYPAL"

    var displayString: String {
        switch self {
        case .achBankAccount, .sepaBankAccount, .idealBankAccount, .eftBankAccount:
            return String(localized: "Bank Account", comment: "Coinbase › Buy Dash › payment methods: name of a payment type, a bank account linked to Coinbase.")
        case .fiatAccount:
            return String(localized: "Fiat Account",
                comment: "Coinbase › Buy Dash › payment methods: name of a payment type, a Coinbase account that holds money such as dollars or euros.")
        case .bankWire:
            return String(localized: "Bank Wire", comment: "Coinbase › Buy Dash › payment methods: name of a payment type, a bank wire transfer.")
        case .creditCard:
            return String(localized: "Credit Card", comment: "Coinbase › Buy Dash › payment methods: name of a payment type, a credit or debit card.")
        case .secure3dCard:
            return String(localized: "Credit Card", comment: "Coinbase › Buy Dash › payment methods: name of a payment type, a credit or debit card.")
        case .interac:
            return String(localized: "Interac", comment: "Coinbase › Buy Dash › payment methods: name of a payment type, Interac, a Canadian bank transfer brand.")
        case .applePay:
            return String(localized: "Apple Pay", comment: "Coinbase › Buy Dash › payment methods: name of a payment type, Apple's brand name Apple Pay.")
        case .googlePay:
            return String(localized: "Google Pay", comment: "Coinbase › Buy Dash › payment methods: name of a payment type, Google's brand name Google Pay.")
        case .payPal:
            return String(localized: "PayPal", comment: "Coinbase › Buy Dash › payment methods: name of a payment type, the brand name PayPal.")
        }
    }

    var showNameLabel: Bool {
        switch self {
        case .achBankAccount, .sepaBankAccount, .idealBankAccount, .eftBankAccount:
            return true
        case .fiatAccount:
            return true
        case .bankWire:
            return true
        case .creditCard:
            return true
        case .secure3dCard:
            return true
        case .interac, .applePay, .googlePay:
            return false
        case .payPal:
            return false
        }
    }
}

extension PaymentMethodType {
    var isBankAccount: Bool {
        get {
            switch self {
            case .achBankAccount, .sepaBankAccount, .idealBankAccount, .eftBankAccount:
                return true
            default:
                return false
            }
        }
    }
}
