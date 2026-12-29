//
//  Created by PT
//  Copyright © 2023 Dash Core Group. All rights reserved.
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
import Combine
import AuthenticationServices

private let logger = AppLogger(category: "uphold-portal-model")

private let kWithdrawalsCapability = "crypto_withdrawals"
private let kProfileUrl = "https://wallet.uphold.com/dashboard/settings/profile"

// MARK: IntegrationEntryPointItem

struct UpholdEntryPointItem: IntegrationEntryPointItem {
    let type: IntegrationItemType
    static let supportedCases = [.buyDash, .transferDash].map { UpholdEntryPointItem(type: $0) }
    
    var title: String { type.title }
    var icon: String { type.icon }
    var alwaysEnabled: Bool { type == .buyDash }
    var hasAdditionalInfo: Bool { type == .buyDash }

    var description: String {
        switch type {
        case .buyDash:
            return String(localized: "Receive directly into Dash Wallet", comment: "Coinbase and Uphold screens: subtitle of Buy Dash; the Dash arrives in this wallet.")
        case .transferDash:
            return String(localized: "From Uphold to Dash Wallet", comment: "Uphold screen: subtitle of the Transfer Dash item, Dash moves from Uphold into this wallet.")
        default:
            return ""
        }
    }
}

// MARK: - UpholdPortalModel

final class UpholdPortalModel: BaseIntegrationModel {
    private let upholdClient = UpholdClient()
    private var authenticationSession: Any?
    private var requirements: [String: [String]] = [:]
    
    override var items: [IntegrationEntryPointItem] {
        UpholdEntryPointItem.supportedCases
    }

    private(set) var dashCard: DWUpholdCardObject?
    private var fiatCards: [DWUpholdCardObject]?
    
    override var mainAmountString: String {
        if let dashCard = dashCard {
            return dashCard.formattedDashAmount
        }
        
        if let lastKnownBalance = DWUpholdClient.sharedInstance().lastKnownBalance {
            return lastKnownBalance.formattedDashAmount
        }
        
        return (0 as UInt64).formattedDashAmount
    }

    override var supplementaryAmountString: String {
        if let dashCard = dashCard {
            return dashCard.fiatBalanceFormatted(App.fiatCurrency)
        }
        
        if let lastKnownBalance = DWUpholdClient.sharedInstance().lastKnownBalance {
            if let fiatAmount = try? CurrencyExchanger.shared.convertDash(amount: lastKnownBalance as Decimal, to: App.fiatCurrency) {
                return NumberFormatter.fiatFormatter.string(from: fiatAmount as NSNumber)!
            }
        }
        
        return String(localized: "Syncing...", comment: "Shown instead of an amount, a price or a status while the data is still syncing. Present participle.")
    }
    
    override var balanceTitle: String {
        String(localized: "Dash balance on Uphold", comment: "Uphold screen: title above the Dash balance of the linked Uphold account.")
    }
    
    override var signInTitle: String {
        String(localized: "Link Uphold Account",
            comment: "Button on a service screen, a verb phrase: connect the user's Uphold account to this wallet (the Uphold screen; the Coinbase screen has the same text).")
    }
    
    override var signOutTitle: String {
        String(localized: "Disconnect Uphold Account", comment: "Uphold screen: button, a verb phrase: unlink the Uphold account from this wallet.")
    }
    
    override var authenticationUrl: URL? {
        DWUpholdClient.sharedInstance().startAuthRoutineByURL()
    }
    
    override var logoutUrl: URL? {
        URL(string: "https://wallet.uphold.com/dashboard/more")
    }
    
    init() {
        super.init(service: .uphold)
        isLoggedIn = DWUpholdClient.sharedInstance().isAuthorized
        
        NotificationCenter.default.publisher(for: NSNotification.Name.DWUpholdClientUserDidLogout)
            .sink { [weak self] _ in
                self?.isLoggedIn = false
            }
            .store(in: &cancellableBag)
    }

    override func refresh() {
        guard isLoggedIn else { return }
        
        state = .loading

        DWUpholdClient.sharedInstance().getCards { [weak self] dashCard, fiatCards in
            guard let self else { return }

            self.dashCard = dashCard
            self.fiatCards = fiatCards

            let success = dashCard != nil
            self.state = success ? .ready : .failed
        }
        checkCapabilities()
    }

    override func logIn(callbackUrl: URL?) {
        guard let url = callbackUrl else { return }
        
        DWUpholdClient.sharedInstance().completeAuthRoutine(with: url) { [weak self] success in
            self?.isLoggedIn = success
            self?.refresh()
        }
    }

    override func logOut() {
        DWUpholdClient.sharedInstance().logOut()
    }
    
    override func isValidCallbackUrl(url: URL) -> Bool {
        url.absoluteString.contains("uphold")
    }
    
    override func validate(operation type: IntegrationItemType) -> LocalizedError? {
        switch type {
        case .transferDash:
            let reqs = requirements[kWithdrawalsCapability] ?? []
            
            if reqs.isEmpty {
                return nil
            }
            
            return UpholdError.errorCodeToError(code: reqs[0])
        default:
            return super.validate(operation: type)
        }
    }
    
    override func handle(error: Swift.Error) {
        super.handle(error: error)
        UIApplication.shared.open(URL(string: kProfileUrl)!)
    }

    func transactionURL(for transaction: DWUpholdTransactionObject) -> URL? {
        DWUpholdClient.sharedInstance().transactionURL(forTransaction: transaction)
    }

    var successMessageText: String {
        String(localized: "Your transaction was sent and the amount should appear in your wallet in a few minutes.",
            comment: "Uphold › Transfer: message of the alert after a transfer from Uphold to this wallet was sent.")
    }
    
    private func checkCapabilities() {
        Task {
            do {
                guard let capability = try await upholdClient.getCapabilities(capability: kWithdrawalsCapability) else {
                    return
                }
                
                if (capability.key == kWithdrawalsCapability) {
                    requirements[capability.key] = capability.requirements
                }
            } catch {
                logger.warning("Error obtaining capabilities: \(error)")
            }
        }
    }
}
