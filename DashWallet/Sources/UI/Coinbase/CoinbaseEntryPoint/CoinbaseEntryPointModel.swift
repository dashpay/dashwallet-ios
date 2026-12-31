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

import Foundation

// MARK: IntegrationEntryPointItem

struct CoinbaseEntryPointItem: IntegrationEntryPointItem {
    let type: IntegrationItemType
    static let supportedCases = [.buyDash, .transferDash].map { CoinbaseEntryPointItem(type: $0) }

    var title: String { type.title }
    var icon: String { type.icon }
    var alwaysEnabled: Bool { false }
    var hasAdditionalInfo: Bool { false }

    var description: String {
        switch type {
        case .buyDash:
            return String(localized: "Receive directly into Dash Wallet", comment: "Coinbase and Uphold screens: subtitle of Buy Dash; the Dash arrives in this wallet.")
        case .sellDash:
            return String(localized: "Receive directly into Coinbase", comment: "Coinbase screen: subtitle of Sell Dash; the money goes into the Coinbase account.")
        case .transferDash:
            return String(localized: "Between Dash Wallet and Coinbase",
                comment: "Coinbase screen: subtitle of the Transfer Dash item, Dash moves between this wallet and the Coinbase account.")
        }
    }
}

// MARK: - CoinbaseEntryPointModel

final class CoinbaseEntryPointModel: BaseIntegrationModel {
    override var items: [IntegrationEntryPointItem] {
        CoinbaseEntryPointItem.supportedCases
    }

    var hasPaymentMethods = false

    var balance: UInt64 {
        guard let amount = Coinbase.shared.lastKnownBalance else { return 0 }

        return amount
    }
    
    override var mainAmountString: String {
        balance.formattedDashAmount
    }

    override var supplementaryAmountString: String {
        let fiat: String

        if let fiatAmount = try? CurrencyExchanger.shared.convertDash(amount: balance.dashAmount, to: App.fiatCurrency) {
            fiat = NumberFormatter.fiatFormatter.string(from: fiatAmount as NSNumber)!
        } else {
            fiat = String(localized: "Syncing...", comment: "Shown instead of an amount, a price or a status while the data is still syncing. Present participle.")
        }

        return fiat
    }
    
    override var balanceTitle: String {
        String(localized: "Dash balance on Coinbase", comment: "Coinbase screen: title above the Dash balance of the linked Coinbase account.")
    }
    
    override var signInTitle: String {
        String(localized: "Link Uphold Account",
            comment: "Button on a service screen, a verb phrase: connect the user's Uphold account to this wallet (the Uphold screen; the Coinbase screen has the same text).")
    }
    
    override var signOutTitle: String {
        String(localized: "Disconnect Coinbase Account", comment: "Coinbase screen: button, a verb phrase: unlink the Coinbase account from this wallet.")
    }
    
    override var shouldPopOnLogout: Bool { true }

    private var userDidChangeListenerHandle: UserDidChangeListenerHandle!
    private var accountDidChangeHandle: AnyObject?

    init() {
        super.init(service: .coinbase)

        // The screen leaves when this turns false, so it must not start false.
        isLoggedIn = Coinbase.shared.isAuthorized
    
        userDidChangeListenerHandle = Coinbase.shared.addUserDidChangeListener { [weak self] user in
            self?.isLoggedIn = user != nil
            
            if user != nil {
                self?.userDidChange?()
            }
        }

        accountDidChangeHandle = NotificationCenter.default.addObserver(forName: .accountDidChangeNotification, object: nil, queue: .main, using: { [weak self] _ in
            self?.userDidChange?()
        })

        Task {
            let paymentMethods = try await Coinbase.shared.paymentMethods
            hasPaymentMethods = !paymentMethods.isEmpty
        }
    }

    override func refresh() {
        super.refresh()
        Coinbase.shared.restoreDashAccountIfMissing()
    }

    override func logOut() {
        Task {
            try await Coinbase.shared.signOut()
        }
    }
    
    override func validate(operation type: IntegrationItemType) -> LocalizedError? {
        switch type {
        case .buyDash:
            return hasPaymentMethods ? nil : Coinbase.Error.GeneralFailureReason.noPaymentMethods
        default:
            return super.validate(operation: type)
        }
    }
    
    override func handle(error: Swift.Error) {
        super.handle(error: error)
        
        if case Coinbase.Error.GeneralFailureReason.noPaymentMethods = error {
            addPaymentMethod()
        }
    }
    
    private func addPaymentMethod() {
        UIApplication.shared.open(kCoinbaseAddPaymentMethodsURL)
    }

    deinit {
        NotificationCenter.default.removeObserver(accountDidChangeHandle!)
        Coinbase.shared.removeUserDidChangeListener(handle: userDidChangeListenerHandle)
    }
}
