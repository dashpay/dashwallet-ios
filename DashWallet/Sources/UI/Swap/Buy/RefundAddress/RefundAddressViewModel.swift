//
//  RefundAddressViewModel.swift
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

import Combine
import Foundation
import UIKit

private let logger = AppLogger(category: "refund-address-view-model")

@MainActor
final class RefundAddressViewModel: ObservableObject {
    let coin: SwapCryptoCurrency
    let sellAmount: String
    let swapProvider: SwapProvider
    private let swapOrdersDAO: SwapOrdersDAO
    private let networkStatus: NetworkStatusProviding
    private var cancellables = Set<AnyCancellable>()

    @Published var addressText: String = ""
    /// What the field held before the edit `onAddressChanged` looks at.
    private var previousAddressText = ""
    @Published var hasClipboardCandidate: Bool = false
    @Published var clipboardContent: String?
    @Published private(set) var shouldShowAddressValidationError: Bool = false
    @Published private(set) var isSubmitting: Bool = false
    @Published private(set) var orderError: String?
    @Published private(set) var isOnline: Bool

    var addressLabel: String {
        String(localized: "Refund address", comment: "Dash DEX › Buy Dash › Refund address: label of the field for the address that gets the coins back if the swap fails.")
    }

    var subtitle: String {
        return String(localized: "If the swap fails, your \(coin.code) will be returned to this address. Make sure it's a \(coin.code) address from a wallet you control.\n\nYour swap cannot be processed without a refund address.",
            comment: "Dash DEX › Buy Dash › Refund address: description under the title. First %@ = the coin's ticker (e.g. BTC), second %@ = the same ticker.")
    }

    var placeholderText: String {
        String(localized: "Enter refund address",
            comment: "Dash DEX › Buy Dash › Refund address: placeholder of the field for the address that gets the coins back if the swap fails.")
    }

    var isContinueEnabled: Bool {
        !addressText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var showAddressError: Bool {
        shouldShowAddressValidationError && !isAddressValid
    }

    var addressValidationErrorMessage: String? {
        guard showAddressError else { return nil }
        return String(localized: "That refund address isn't a valid \(coin.code) address.",
            comment: "Dash DEX › Buy Dash › Refund address: error under the address field. %@ = the coin's ticker (e.g. BTC).")
    }

    init(
        coin: SwapCryptoCurrency,
        sellAmount: String,
        swapProvider: SwapProvider,
        swapOrdersDAO: SwapOrdersDAO = SwapOrdersDAOImpl.shared,
        networkStatus: NetworkStatusProviding = NetworkStatusService.shared
    ) {
        self.coin = coin
        self.sellAmount = sellAmount
        self.swapProvider = swapProvider
        self.swapOrdersDAO = swapOrdersDAO
        self.networkStatus = networkStatus
        self.isOnline = networkStatus.isOnline
        subscribeToNetworkStatus()
    }

    private func subscribeToNetworkStatus() {
        networkStatus.statusPublisher
            .sink { [weak self] status in
                self?.isOnline = status == .online
            }
            .store(in: &cancellables)
    }

    func refreshClipboardAddress() {
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" { return }
        #endif

        let hasCandidate = UIPasteboard.general.hasStrings || UIPasteboard.general.hasURLs

        guard hasRevealedClipboard else {
            hasClipboardCandidate = hasCandidate
            clipboardContent = nil
            return
        }

        clipboardContent = validClipboardAddress()
        hasClipboardCandidate = clipboardContent != nil
    }

    func setAddress(_ address: String) {
        addressText = Self.extractAddressFromURI(address)
        clearValidationError()
    }

    func pasteFromClipboard() {
        if !hasRevealedClipboard {
            hasRevealedClipboard = true
            refreshClipboardAddress()
        }
        guard let content = currentClipboardContent(), !DashConnectInbox.takesPasted(content, replacing: nil) else { return }
        addressText = Self.extractAddressFromURI(content)
        clearValidationError()
    }

    func onAddressChanged() {
        let previous = previousAddressText
        previousAddressText = addressText
        if DashConnectInbox.takesPasted(addressText, replacing: previous) {
            addressText = ""
            return
        }
        clearValidationError()
        orderError = nil
    }

    /// Validates address locally, then calls `createBuyOrder`. Returns the created order on
    /// success; sets `orderError` and returns nil on failure so the view stays put.
    func submitOrder() async -> BuyOrder? {
        guard isOnline, !isSubmitting else { return nil }

        let trimmed = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = Self.extractAddressFromURI(trimmed)

        guard !candidate.isEmpty else {
            shouldShowAddressValidationError = true
            return nil
        }

        shouldShowAddressValidationError = true
        guard SwapAddressValidator.isValid(address: candidate, for: coin) else { return nil }

        // SwiftDashSDK receive address — the frozen DashSync account's receiveAddress reads
        // stale post-migration.
        guard let destination = SwiftDashSDKReceiveAddressReader.receiveAddress(),
              !destination.isEmpty else {
            logger.error("Swap: buy order not created for \(coin.code, privacy: .public): no receive address")
            orderError = String(localized: "Unable to determine your Dash receive address.",
                comment: "Dash DEX › Buy Dash › Refund address: error when the wallet's address to receive the Dash could not be read.")
            return nil
        }

        // Captured together with the destination, before the network round-trip: the order
        // belongs to the wallet whose address it pays out to, whatever is active afterwards.
        let ownerWalletId = SwapOrder.currentOwnerWalletId
        let ownerNetwork = SwapOrder.currentOwnerNetwork

        isSubmitting = true
        orderError = nil
        defer { isSubmitting = false }

        do {
            let order = try await swapProvider.createBuyOrder(
                sellAsset: coin.swapAsset,
                sellAmount: sellAmount,
                destination: destination,
                refundAddress: candidate
            )
            try await persistBuyOrder(
                order,
                dashDestination: destination,
                ownerWalletId: ownerWalletId,
                ownerNetwork: ownerNetwork)
            return order
        } catch {
            let raw = (error as NSError).localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            logger.error(
                "Swap: buy order failed for \(coin.code, privacy: .public): \(error) — code: \(SwapKitErrorCopy.logCode(of: raw), privacy: .public)")
            orderError = raw.isEmpty
                ? String(localized: "We couldn't save this swap order. Please try again.",
                    comment: "Dash DEX › Buy Dash › Refund address: error when the swap order could not be created. Order = a swap request.")
                : raw
            return nil
        }
    }

    // MARK: - Private: Order persistence

    private func persistBuyOrder(
        _ order: BuyOrder,
        dashDestination: String,
        ownerWalletId: String?,
        ownerNetwork: String?
    ) async throws {
        // Buy orders always use SwapKit (Maya doesn't support Buy).
        let swapOrder = SwapOrder(
            id: order.depositAddress,
            direction: "buy",
            service: "swapkit",
            fromAsset: coin.swapAsset,
            toAsset: "DASH",
            toAddress: dashDestination,
            depositAddress: order.depositAddress,
            expectedToAmount: "\(order.expectedDashAmount)",
            status: .notStarted,
            fromAmount: order.sellAmount,
            depositDeadline: order.depositDeadline.map { Int64($0.timeIntervalSince1970) },
            // "" (known: no memo) only when the provider opened a deposit channel; with
            // no channel the address may be shared, so a missing memo stays unknown.
            // (`order.memo` is nil for an empty memo — `createBuyOrder` normalises it.)
            depositMemo: order.memo ?? (order.hasDepositChannel ? "" : nil),
            ownerWalletId: ownerWalletId,
            ownerNetwork: ownerNetwork
        )
        try await swapOrdersDAO.save(dto: swapOrder)
    }

    private var isAddressValid: Bool {
        let trimmed = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = Self.extractAddressFromURI(trimmed)
        guard !candidate.isEmpty else { return false }
        return SwapAddressValidator.isValid(address: candidate, for: coin)
    }

    private func clearValidationError() {
        shouldShowAddressValidationError = false
    }

    private func currentClipboardContent() -> String? {
        let rawContent = UIPasteboard.general.url?.absoluteString ?? UIPasteboard.general.string
        guard let rawContent else { return nil }
        let trimmed = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func validClipboardAddress() -> String? {
        guard let raw = currentClipboardContent() else { return nil }
        let address = Self.extractAddressFromURI(raw)
        guard !address.isEmpty,
              address.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        return raw
    }

    private var hasRevealedClipboard = false

    // TODO: de-dup with EnterAddressViewModel once both screens share the same helper.
    private static func extractAddressFromURI(_ input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.hasPrefix("http://"), !trimmed.hasPrefix("https://") else {
            return trimmed
        }

        guard let colonIndex = trimmed.firstIndex(of: ":") else {
            return trimmed
        }

        let scheme = String(trimmed[..<colonIndex])
        guard let firstChar = scheme.first, firstChar.isLetter,
              scheme.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }),
              scheme.count <= 30 else {
            return trimmed
        }

        var address = String(trimmed[trimmed.index(after: colonIndex)...])

        if let atIndex = address.firstIndex(of: "@") {
            address = String(address[..<atIndex])
        }

        if let queryIndex = address.firstIndex(of: "?") {
            address = String(address[..<queryIndex])
        }

        return address
    }
}
