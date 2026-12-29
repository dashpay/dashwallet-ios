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

// MARK: - ConfirmOrderItem

enum ConfirmOrderItem: CaseIterable {
    case paymentMethod
    case purchaseAmount
    case feeAmount
    case totalAmount
    case amountInDash

    var localizedTitle: String {
        switch self {
        case .paymentMethod:
            return String(localized: "Payment method", comment: "Coinbase › Buy Dash › Confirm order: row title, the payment method used.")
        case .purchaseAmount:
            return String(localized: "Purchase", comment: "Order preview (Coinbase, Dash DEX): row title, the amount being bought. Noun.")
        case .feeAmount:
            return String(localized: "Coinbase Fee", comment: "Coinbase › Buy Dash order preview: row title, the fee Coinbase charges for the order.")
        case .totalAmount:
            return String(localized: "Total", comment: "Coinbase › Buy Dash › Confirm order: row title, the total amount to pay, fees included.")
        case .amountInDash:
            return String(localized: "Amount in Dash", comment: "Coinbase › Buy Dash › Confirm order: row title, the amount of Dash being bought.")
        }
    }

    /// The fee row has an info button that explains Coinbase fees.
    var hasInfo: Bool { self == .feeAmount }

    var isEmphasized: Bool { self == .totalAmount }
}

// MARK: - ConfirmOrderViewModel

/// "Order Preview" of a Coinbase buy. Placing the order and the transfer to
/// this wallet stay in `ConfirmOrderModel`; its result goes to the model's
/// `transactionDelegate` (the hosting controller), which owns 2FA and the
/// result screens.
@MainActor
final class ConfirmOrderViewModel: ObservableObject, NetworkReachabilityHandling {
    struct Row: Identifiable {
        let item: ConfirmOrderItem
        let value: String
        var id: String { item.localizedTitle }
    }

    @Published private(set) var isPlacingOrder = false
    @Published private(set) var isNetworkOnline: Bool

    let model: ConfirmOrderModel

    /// Placing the order threw before any transfer started.
    var onPlaceOrderFailed: ((Error) -> Void)?

    // MARK: NetworkReachabilityHandling

    var networkStatusDidChange: ((NetworkStatus) -> ())?
    var reachabilityObserver: Any!

    init(paymentMethod: CoinbasePaymentMethod, plainAmount: UInt64) {
        model = ConfirmOrderModel(paymentMethod: paymentMethod, plainAmount: plainAmount)
        isNetworkOnline = NetworkReachability.shared.networkStatus == .online

        networkStatusDidChange = { [weak self] status in
            Task { @MainActor [weak self] in
                self?.isNetworkOnline = (status == .online)
            }
        }
        startNetworkMonitoring()
        isNetworkOnline = networkStatus == .online
    }

    deinit {
        stopNetworkMonitoring()
    }

    var title: String { String(localized: "Order Preview", comment: "Coinbase › Buy Dash: title of the screen that shows the purchase before it is confirmed. Order = a purchase.") }

    var orderRows: [Row] {
        [ConfirmOrderItem.paymentMethod, .purchaseAmount, .feeAmount, .totalAmount].map {
            Row(item: $0, value: model.formattedValue(for: $0))
        }
    }

    /// Plain text: the Dash symbol glyph of `formattedDashAmount` only renders
    /// as an attributed image in UIKit labels.
    private var dashAmountText: String {
        model.amountToTransfer.formattedDashAmountWithoutCurrencySymbol
    }

    var amountInDash: Row {
        Row(item: .amountInDash, value: "\(dashAmountText) DASH")
    }

    /// "You will receive … Dash on your Dash Wallet on this device. …"
    var amountInDashNote: String {
        String(format: String(localized: "You will receive %@ Dash on your Dash Wallet on this device. Please note that it can take up to 2-3 minutes to complete a transfer.",
                              comment: "Coinbase › Buy Dash › Confirm order: note under the Dash amount. %@ = the Dash amount, shown with the Dash symbol (e.g. 0.5)."),
               dashAmountText)
    }

    func confirm() {
        guard !isPlacingOrder else { return }
        isPlacingOrder = true

        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.model.placeOrder()
            } catch {
                self.onPlaceOrderFailed?(error)
            }
        }
    }

    /// The flow left this screen's control (2FA cancelled, error shown, …).
    func stopPlacingOrder() {
        isPlacingOrder = false
    }
}
