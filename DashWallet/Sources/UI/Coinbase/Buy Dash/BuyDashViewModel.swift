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
import DashUIKit
import Foundation

// MARK: - BuyDashViewModel

/// "Buy Dash" amount screen. The amount maths and the buy validation stay in
/// `BuyDashModel`; this exposes them to SwiftUI and reports the outcome of
/// Continue to the hosting controller, which owns navigation and alerts.
@MainActor
final class BuyDashViewModel: ObservableObject, NetworkReachabilityHandling {

    // MARK: Published State

    @Published private(set) var inputValue = ""
    @Published var selectedCurrency: DashUIKit.CurrencyOption = .dash
    @Published private(set) var canContinue = false
    @Published private(set) var isProcessing = false
    @Published private(set) var isNetworkOnline: Bool
    @Published private(set) var errorMessage: String?
    @Published private(set) var receiveAmount: String?
    @Published private(set) var receiveFiat: String?

    // MARK: Callbacks (wired by the hosting controller)

    /// Validation passed: open the order preview for this payment method and amount (duffs).
    var onConfirmOrder: ((CoinbasePaymentMethod, UInt64) -> Void)?
    /// Validation failed; `retryWithDeposit` is what the "Confirm" of a
    /// not-enough-balance alert should pass back to `buy(retryWithDeposit:)`.
    var onBuyFailed: ((Coinbase.Error) -> Void)?

    // MARK: NetworkReachabilityHandling

    var networkStatusDidChange: ((NetworkStatus) -> ())?
    var reachabilityObserver: Any!

    // MARK: Private

    private let model: BuyDashModel
    private var cancellables = Set<AnyCancellable>()
    private var isSwitchingCurrency = false

    init(model: BuyDashModel = BuyDashModel()) {
        self.model = model
        isNetworkOnline = NetworkReachability.shared.networkStatus == .online

        networkStatusDidChange = { [weak self] status in
            Task { @MainActor [weak self] in
                self?.isNetworkOnline = (status == .online)
            }
        }
        startNetworkMonitoring()
        isNetworkOnline = networkStatus == .online

        observeCurrencySwitch()
        observeModel()
        sync()
    }

    deinit {
        stopNetworkMonitoring()
    }

    // MARK: Display

    var title: String { String(localized: "Buy Dash", comment: "A verb phrase, buy Dash: a menu item and screen title on the Coinbase, Uphold and Dash DEX screens, and a button on an ATM's details in Explore.") }

    /// "1 DASH ≈ $…", or "Syncing..." until the Coinbase rate is known.
    var dashPrice: String { model.dashPriceDisplayString }

    var currencyOptions: [DashUIKit.CurrencyOption] { [.dash, .fiat(model.localCurrencyCode)] }

    // MARK: Intents

    func setInput(_ raw: String) {
        guard !isProcessing else { return }
        let sanitized = TransferAmountViewModel.sanitize(raw, currency: selectedCurrency)
        guard inputValue != sanitized else { return }
        inputValue = sanitized
        model.updateAmountObjects(with: sanitized.isEmpty ? "0" : sanitized)
        sync()
    }

    /// Continue: checks the Coinbase cash balance (or, after the user agreed
    /// to a deposit, a linked bank account) and picks the payment method.
    func buy(retryWithDeposit: Bool = false) {
        guard canContinue || retryWithDeposit, !isProcessing else { return }
        isProcessing = true

        Task { [weak self] in
            guard let self else { return }
            let error = await self.model.validateBuyDash(retryWithDeposit: retryWithDeposit)
            self.isProcessing = false

            // `validateBuyDash` reports success as `.unknownError`.
            if case .unknownError = error {
                guard let paymentMethod = self.model.activePaymentMethod else { return }
                self.onConfirmOrder?(paymentMethod, UInt64(self.model.amount.plainAmount))
            } else {
                self.onBuyFailed?(error)
            }
        }
    }

    // MARK: Private

    private func observeCurrencySwitch() {
        $selectedCurrency
            .dropFirst()
            .sink { [weak self] newCurrency in
                guard let self, !self.isSwitchingCurrency else { return }
                self.isSwitchingCurrency = true
                switch newCurrency {
                case .dash:
                    self.model.select(inputItem: .dash)
                case .fiat(let code):
                    self.model.select(inputItem: .custom(currencyName: code, currencyCode: code))
                case .coin:
                    break
                }
                let rep = self.model.amount?.amountInternalRepresentation ?? "0"
                self.inputValue = (rep == "0") ? "" : rep
                self.sync()
                self.isSwitchingCurrency = false
            }
            .store(in: &cancellables)
    }

    private func observeModel() {
        model.$amount
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.sync() }
            .store(in: &cancellables)

        model.$error
            .receive(on: DispatchQueue.main)
            .sink { [weak self] error in self?.errorMessage = error?.localizedDescription }
            .store(in: &cancellables)
    }

    private func sync() {
        canContinue = model.isAllowedToContinue
        errorMessage = model.error?.localizedDescription

        let duffs = model.amount?.plainAmount ?? 0
        guard duffs != 0 else {
            receiveAmount = nil
            receiveFiat = nil
            return
        }
        receiveAmount = "\(UInt64(duffs).formattedDashAmountWithoutCurrencySymbol) DASH"
        receiveFiat = BaseAmountModel.fiatFormatted(duffs: UInt64(duffs),
                                                    currencyCode: model.localCurrencyCode,
                                                    exchanger: Coinbase.shared.currencyExchanger,
                                                    formatter: model.supplementaryNumberFormatter)
    }
}
