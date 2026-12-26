//
//  Created by Pavel Tikhonenko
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

import Combine
import DashUIKit
import Foundation

// MARK: - TxDetailModel

@objc(DWTxDetailModel)
class TxDetailModel: NSObject {
    var transaction: Transaction
    private var recoverySubmittedUnconfirmed = false

    /// A result-unknown retry cannot offer another attempt on this details screen.
    func recordRecoveryOutcome(_ outcome: AssetLockRecoveryService.Outcome) {
        if case .submittedAwaitingSync = outcome { recoverySubmittedUnconfirmed = true }
    }

    var transactionId: String
    var txTaxCategory: TxMetadataTaxCategory

    /// Memoization for `computedRawFee` (extensions can't store properties).
    /// Two flags so a nil result isn't recomputed on every table reload.
    private var didComputeRawFee = false
    fileprivate var rawFeeCache: UInt64?

    /// Fee recovered from the block explorer, once `resolveExplorerFee` has
    /// landed one. Nil while unresolved and when the explorer had no answer.
    fileprivate(set) var explorerFeeDuffs: UInt64?

    /// True while `resolveExplorerFee` waits for the explorer. The fee row
    /// reads a placeholder meanwhile, so it never says "Paid by sender" and
    /// then turns into an amount (MO-1214).
    fileprivate(set) var isResolvingExplorerFee = false

    /// The Buy swap order this screen was opened for, when its Dash transaction does not exist
    /// yet. The model then runs on a placeholder `transaction`: what the order knows (where the
    /// Dash will arrive, when, its status) is shown, everything only a real transaction has
    /// reads as `missingValue`, and what acts on a transaction — tax category, raw
    /// transaction, block explorer — is not offered.
    private(set) var swapOrderPlaceholder: BuySwapOrderItem?
    private var swapOrderObservation: AnyCancellable?
    private var swapAssignmentObservation: AnyCancellable?
    private var swapLinkOrderObservation: AnyCancellable?
    private var swapExplorerLinkResolution = 0
    /// The Buy order the transaction was assigned to when `swapExplorerLink` was last set
    /// from that assignment.
    private var linkedBuyOrder: LinkedBuyOrder?

    /// Header icon of a placeholder screen. Nothing has been received yet, so not the
    /// "received" arrow: the swap glyph the order's history row carries, drawn once at the
    /// size of the direction icons (the header shows its icon at natural size, and the row
    /// glyph is smaller).
    private lazy var placeholderIcon: UIImage? = {
        guard swapOrderPlaceholder != nil,
              let convert = UIImage(named: DashIcon.Transaction.convert.assetName, in: .dashUIKit, compatibleWith: nil)
        else { return nil }
        let size = transaction.direction.icon.size
        return UIGraphicsImageRenderer(size: size).image { _ in
            convert.draw(in: CGRect(origin: .zero, size: size))
        }
    }()

    /// Stands in for a value that does not exist yet.
    static let missingValue = "—"

    var title: String {
        if let swapOrderPlaceholder {
            return swapOrderPlaceholder.title
        }
        // Identity fundings and balance transfers carry their own identity —
        // the generic direction titles ("Moved to Address") hide what
        // actually happened. Identity fundings name their purpose (matching
        // the home row); other transfer routes read "Internal Transfer" with
        // the From/To/Status rows naming the route.
        if transaction.isIdentityFundingTransfer && transaction.assetLockRecipientAddress == nil
            || transaction.isUnsettledExternalLock {
            return transaction.stateTitle
        }
        if let route = transaction.internalTransferRoute, route != .coreToCore {
            return String(localized: "Internal Transfer", comment: "Transaction within the wallet, transfer of own funds")
        }
        // The amount is the Core lock, which also carries the Platform fee
        // (the Shielded pool fee, an identity top-up's or an address
        // funding's reserve) Platform takes before it credits the recipient:
        // it is what was locked, not what the recipient received. The same
        // read as the tax report's (`isExternalAssetLockSend`).
        if transaction.assetLockRecipientAddress != nil {
            return String(localized: "Amount locked", comment: "Transaction details: the Core asset lock of a send to someone else, Platform fee included")
        }
        // No direction is known before the selected wallet's accounting
        // arrives; the direction title of that case names a masternode.
        if transaction.isAwaitingAccounting {
            return String(localized: "Amount unavailable", comment: "Transaction details: shown instead of the amount until the wallet has read the transaction's direction.")
        }
        // A DashPay contact payment keeps the plain "Amount Sent" heading: the
        // counterparty is carried by the header avatar and named in full by
        // the Sent to / Received from row, so repeating it here would say the
        // same thing three times.
        return direction.title
    }

    /// The DashPay counterparty of this transaction, when it is a recorded
    /// contact payment. Drives the header avatar and the contact row that
    /// stands in for the counterparty's raw address.
    lazy var contactParty: ContactParty? = swapOrderPlaceholder == nil
        ? ContactParty(payment: transaction.dashPayPayment ?? recentContactPayment)
        : nil

    /// A just-sent contact payment's contact, from the recent-sends registry:
    /// the payment projection may not list the transaction yet when the
    /// success screen opens. Only for a transaction that reads as sent —
    /// without the projection a persisted row can read as received, and the
    /// header would then contradict a "Sent to" contact row.
    private var recentContactPayment: DashPayPaymentTxLookup.PaymentInfo?

    /// Display model for the contact on the other end of a DashPay payment.
    struct ContactParty: Hashable {
        let identityId: Data
        /// Primary line: owner-set alias, else profile display name, else
        /// the DPNS username.
        let name: String
        /// Secondary line: whichever of the profile name / username the
        /// primary line did not already use. Nil when there is nothing to add.
        let secondaryName: String?
        let avatarURL: String?
        let isOutgoing: Bool

        init?(payment: DashPayPaymentTxLookup.PaymentInfo?) {
            guard let payment else { return nil }
            // No cached name at all: an avatar over a truncated identity id
            // says less than the plain address rows already do, so this stays
            // a regular transaction until the profile sync catches up.
            guard let name = payment.titleName else { return nil }

            identityId = payment.counterpartyIdentityId
            self.name = name
            // Prefer their real profile name under an owner-set alias, then
            // the username — never repeat what the primary line says.
            let candidates = [payment.counterpartyName, payment.counterpartyUsername]
            secondaryName = candidates
                .compactMap { $0 }
                .first { !$0.isEmpty && $0 != name }
            avatarURL = payment.counterpartyAvatarURL
            isOutgoing = payment.isOutgoing
        }
    }

    var direction: TransactionDirection {
        transaction.direction
    }

    var dashAmountString: String {
        swapOrderPlaceholder == nil && !transaction.isAwaitingAccounting ? transaction.formattedDashAmountWithDirectionalSymbol : Self.missingValue
    }

    var fiatAmountString: String {
        swapOrderPlaceholder == nil ? transaction.fiatAmount : Self.missingValue
    }

    /// Send-success resolver: the delegate chain hands over the broadcast
    /// transaction's wire-order txid; resolve it to an SDK-backed
    /// `Transaction` — the persisted row when it exists, else the recent-sends
    /// registry (a just-broadcast send the Rust persister hasn't written yet).
    @objc(initWithTxidWire:)
    convenience init(txidWire: Data) {
        self.init(transaction: Self.resolve(txidWire: txidWire))
        if transaction.direction == .sent {
            recentContactPayment = WalletSendService.shared.recentSends
                .entry(forTxidWire: txidWire)?.contactPayment
        }
    }

    private static func resolve(txidWire: Data) -> Transaction {
        if let row = SwiftDashSDKWalletSource.fetch(txid: txidWire) {
            return row
        }
        if let sent = WalletSendService.shared.recentSends.entry(forTxidWire: txidWire) {
            return Transaction(
                syntheticTxid: txidWire,
                directionRaw: 1, // outgoing — the registry records only our own sends
                netAmount: -Int64(sent.amount + sent.fee),
                fee: sent.fee,
                contextRaw: 0, // mempool — just broadcast
                date: sent.date,
                externalSentAddresses: sent.address.map { [$0] } ?? [])
        }
        // Last resort — in practice unreachable: every synced tx has a row and
        // every fresh send has a registry entry. Render the txid honestly; the
        // unknown amount is modeled as 0/mempool rather than fabricated.
        return Transaction(
            syntheticTxid: txidWire,
            directionRaw: 1,
            netAmount: 0,
            fee: nil,
            contextRaw: 0,
            date: Date())
    }

    init(transaction: Transaction) {
        self.transaction = transaction

        transactionId = transaction.txHashHexString
        txTaxCategory = Taxes.shared.taxCategory(for: transaction)
    }

    /// A shared txid alone cannot identify the wallet whose details are open.
    @discardableResult
    func applyAccounting(_ refreshed: Transaction) -> Bool {
        guard swapOrderPlaceholder == nil, transaction.sdkNetAmount == nil,
              let walletId = transaction.snapshotWalletId, refreshed.snapshotWalletId == walletId,
              refreshed.txHashData == transaction.txHashData, refreshed.sdkNetAmount != nil else { return false }
        transaction = refreshed
        didComputeRawFee = false
        rawFeeCache = nil
        contactParty = ContactParty(payment: refreshed.dashPayPayment ?? recentContactPayment)
        txTaxCategory = Taxes.shared.taxCategory(for: refreshed)
        return true
    }

    /// The standard screen for a Buy swap order that has no Dash transaction yet.
    init(swapOrder item: BuySwapOrderItem) {
        transaction = Self.placeholderTransaction(for: item)
        transactionId = ""
        txTaxCategory = .unknown
        swapOrderPlaceholder = item
        super.init()
        swapExplorerLink = Self.link(for: item.order, dashTxId: "")
    }

    /// An incoming, amount-less placeholder dated like the order row. Its all-zero txid is
    /// never shown, sent anywhere, or written under.
    private static func placeholderTransaction(for item: BuySwapOrderItem) -> Transaction {
        Transaction(
            syntheticTxid: Data(repeating: 0, count: 32),
            directionRaw: 0,
            netAmount: 0,
            fee: nil,
            contextRaw: 0,
            date: item.date)
    }

    /// Keeps a placeholder screen current while it is open: the tracker moves the order on
    /// (the provider picks the deposit up, denies it, refunds it) with no transaction event
    /// to rebuild the rows. No-op for a real transaction.
    func observeSwapOrderPlaceholder(onChange: @escaping () -> Void) {
        guard let orderID = swapOrderPlaceholder?.order.id else { return }
        // No `dropFirst`: the order may have moved on between the Home rebuild that built
        // the row and the tap that opened this screen, and the current value corrects that.
        swapOrderObservation = SwapOrdersDAOImpl.shared.observeAll()
            .compactMap { orders in orders.first { $0.id == orderID } }
            // The DAO re-emits the whole table on any order's write; rebuild only when this
            // order's shown fields moved.
            .removeDuplicates { lhs, rhs in
                lhs.status == rhs.status
                    && lhs.depositSeenAt == rhs.depositSeenAt
                    && lhs.providerDeniedAt == rhs.providerDeniedAt
            }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] order in
                guard let self else { return }
                let item = BuySwapOrderItem(order: order)
                self.swapOrderPlaceholder = item
                // The row's date moves when the deposit is first put on record.
                self.transaction = Self.placeholderTransaction(for: item)
                onChange()
            }
    }

    func toggleTaxCategoryOnCurrentTransaction() {
        guard swapOrderPlaceholder == nil else { return }
        if txTaxCategory == .unknown {
            txTaxCategory = transaction.defaultTaxCategory
        }

        txTaxCategory = nextTaxCategory(after: txTaxCategory)
        let txHash = transaction.txHashData

        var txUserInfo = transaction.userInfo ?? TransactionMetadata(txHash: txHash, taxCategory: txTaxCategory)
        txUserInfo.taxCategory = txTaxCategory

        // TODO: Move it to Domain layer
        TransactionMetadataDAOImpl.shared.update(dto: txUserInfo)
    }

    /// The category a tap on the Tax Category row moves to. Regular
    /// transactions keep the two-state direction pair (Income ↔ Transfer In,
    /// Expense ↔ Transfer Out); an internal transfer cycles through its
    /// direction pair plus the Internal Transfer default, so a reclassified
    /// transfer can be put back.
    private func nextTaxCategory(after category: TxMetadataTaxCategory) -> TxMetadataTaxCategory {
        guard transaction.internalTransferRoute != nil else {
            // A stored Internal Transfer on a transaction no longer detected
            // as one steps back to its direction default.
            return category == .internalTransfer
                ? transaction.direction.defaultTaxCategory
                : category.nextTaxCategory
        }
        // Only the Shielded → Core payout leg is `.received`; every other
        // route is an outgoing/moved leg.
        let cycle: [TxMetadataTaxCategory] = transaction.direction == .received
            ? [.internalTransfer, .transferIn, .income]
            : [.internalTransfer, .transferOut, .expense]
        guard let index = cycle.firstIndex(of: category) else {
            return .internalTransfer
        }
        return cycle[(index + 1) % cycle.count]
    }

    func copyTransactionIdToPasteboard() -> Bool {
        guard swapOrderPlaceholder == nil else { return false }
        UIPasteboard.general.string = transactionId
        return true
    }

    // MARK: - Dash DEX (swap) explorer

    /// A "View NEAR/Maya Explorer" action for a transaction that belongs to a Dash DEX swap.
    struct SwapExplorerLink: Equatable {
        let title: String
        let url: URL
    }

    /// Resolved on demand (see `resolveSwapExplorerLink`); nil until resolved or when this
    /// transaction is not part of a swap order.
    private(set) var swapExplorerLink: SwapExplorerLink?

    /// Looks up whether this transaction is the on-chain leg of a stored swap order and, if so,
    /// builds the provider explorer link. Runs off the main actor (DAO reads), then calls
    /// `completion` on the main actor so the caller can rebuild its rows.
    ///
    /// A Buy payout's order comes from the row labeller's assignment, which is worked out
    /// in the background and can change — the screen may be opened before it is there, or
    /// the transaction may turn out to be another order's. The link follows it: it is
    /// looked up again on every change, and `completion` is called when it differs. The
    /// link is taken away when the wallet was read and the transaction is no order's, or
    /// when the order the link was built from has given the transaction up
    /// (`SwapLinkLookup.unassigned`, `hasGivenUpItsPayout`), but not when the lookup
    /// merely finds nothing: the assignment is also empty while the wallet cannot be
    /// read. An order ending changes no assignment when nothing is assigned at that
    /// moment, so the orders are followed as well while a Buy order's link is shown.
    func resolveSwapExplorerLink(completion: @escaping () -> Void) {
        // A placeholder carries its order's link from init; there is no transaction to match.
        guard swapOrderPlaceholder == nil else { return }
        refreshSwapExplorerLink(completion: completion)
        swapAssignmentObservation = SwapOrderMetadataProvider.shared.assignmentsChanged
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.refreshSwapExplorerLink(completion: completion)
            }
        // The DAO re-emits the whole table on any order's write; look again only when the
        // order the link was built from has given the transaction up.
        swapLinkOrderObservation = SwapOrdersDAOImpl.shared.observeAll()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] orders in
                guard let self, let linked = self.linkedBuyOrder,
                      Self.hasGivenUpItsPayout(linked, current: orders.first { $0.id == linked.id })
                else { return }
                self.refreshSwapExplorerLink(completion: completion)
            }
    }

    private func refreshSwapExplorerLink(completion: @escaping () -> Void) {
        let transaction = self.transaction
        let transactionId = self.transactionId
        swapExplorerLinkResolution += 1
        let resolution = swapExplorerLinkResolution
        let linkedBuyOrder = self.linkedBuyOrder
        Task {
            let lookup = await Self.swapExplorerLink(
                transaction: transaction, transactionId: transactionId, linkedBuyOrder: linkedBuyOrder)
            await MainActor.run {
                // A later lookup has started: its answer is the one that counts.
                guard resolution == self.swapExplorerLinkResolution else { return }
                let link: SwapExplorerLink?
                switch lookup {
                case .link(let found, let buyOrder):
                    link = found
                    self.linkedBuyOrder = buyOrder
                case .unassigned:
                    link = nil
                    self.linkedBuyOrder = nil
                case .unknown: return
                }
                guard link != self.swapExplorerLink else { return }
                self.swapExplorerLink = link
                completion()
            }
        }
    }

    /// What a lookup of this transaction's swap order established.
    private enum SwapLinkLookup {
        /// `buyOrder`: the Buy order the transaction is assigned to; nil for a Sell order.
        case link(SwapExplorerLink, buyOrder: LinkedBuyOrder?)
        /// The transaction was looked at and is no order's — or not settled whose — or
        /// the order it was assigned to has given it up.
        case unassigned
        /// Nothing is known: no order was found, which a wallet that could not be read
        /// looks like as well.
        case unknown
    }

    /// A Buy order as a link was built from it. Its id is the deposit address, which a
    /// later order can have again; the creation time tells the two apart.
    struct LinkedBuyOrder: Equatable {
        let id: String
        let timestamp: Int64

        init(_ order: SwapOrder) {
            id = order.id
            timestamp = order.timestamp
        }
    }

    /// Whether the order a transaction's link was built from has given the transaction
    /// up for good, as far as the stored row `current` tells: the provider ended it
    /// without a payout (`SwapOrder.mayStillBePaidOut`), or its id now belongs to a newer
    /// order. Such an order claims nothing when the wallet is read next — and with no
    /// claimant left the wallet is not read at all — so no reading has to report the
    /// transaction as looked at. A row that cannot be read tells nothing.
    static func hasGivenUpItsPayout(_ linked: LinkedBuyOrder, current: SwapOrder?) -> Bool {
        guard let current else { return false }
        return LinkedBuyOrder(current) != linked || !current.mayStillBePaidOut
    }

    private static func swapExplorerLink(
        transaction: Transaction,
        transactionId: String,
        linkedBuyOrder: LinkedBuyOrder?
    ) async -> SwapLinkLookup {
        let dao = SwapOrdersDAOImpl.shared

        // Sell: the swap order id IS the Dash deposit tx id (display-order hex == transactionId).
        if let order = await dao.get(byId: transactionId), order.direction == "sell" {
            return link(for: order, dashTxId: transactionId).map { .link($0, buyOrder: nil) } ?? .unknown
        }

        // Buy: the incoming Dash tx belongs to the order the row label assigned it to —
        // the same assignment, so the link opens the order the row shows.
        let assignments = SwapOrderMetadataProvider.shared
        if let orderID = assignments.orderID(forTxHashData: transaction.txHashData) {
            // Assigned: to this order, or — its row not readable right now — not known.
            guard let order = await dao.get(byId: orderID), order.isBuy else { return .unknown }
            // The assignment is worked out after the orders are written: for a moment it
            // can still name an id that a newer order has taken. The order first linked
            // under that id stays the one the link is judged by.
            let linked = linkedBuyOrder.flatMap { $0.id == order.id ? $0 : nil } ?? LinkedBuyOrder(order)
            return link(for: order, dashTxId: transactionId).map { .link($0, buyOrder: linked) } ?? .unknown
        }

        if assignments.isUnassigned(txHashData: transaction.txHashData) { return .unassigned }
        if let linkedBuyOrder,
           hasGivenUpItsPayout(linkedBuyOrder, current: await dao.get(byId: linkedBuyOrder.id)) {
            return .unassigned
        }
        return .unknown
    }

    private static func link(for order: SwapOrder, dashTxId: String) -> SwapExplorerLink? {
        let provider = order.provider?.lowercased() ?? ""

        // Maya-routed legacy orders (retired for new swaps) link to the Maya explorer by Dash txid.
        if provider.contains("maya") || order.service == "maya" {
            return SwapExplorerLink(
                title: String(localized: "View Maya Explorer", comment: "Dash DEX / tx details action"),
                url: MayaConstants.mayaScanTransactionURL(txHash: dashTxId.uppercased()))
        }

        // NEAR intents: tracked by the deposit address, not the Dash txid.
        let title = String(localized: "View NEAR Explorer", comment: "Dash DEX / tx details action")
        if let deposit = order.depositAddress?.trimmingCharacters(in: .whitespacesAndNewlines), !deposit.isEmpty {
            return SwapExplorerLink(title: title, url: NearConstants.explorerTransactionURL(depositAddress: deposit))
        }
        return SwapExplorerLink(title: title, url: NearConstants.explorerHomeURL)
    }
}

extension TxDetailModel {
    func dashAmountString(with font: UIFont) -> NSAttributedString {
        if swapOrderPlaceholder != nil || transaction.isAwaitingAccounting {
            return NSAttributedString(string: Self.missingValue, attributes: [.font: font])
        }
        return NSAttributedString.dashAttributedString(for: transaction.formattedDashAmountWithDirectionalSymbol,
                                                       tintColor: transaction.dashAmountTintColor,
                                                       font: font)
    }

    func getExplorerURL(explorer: BlockExplorer) -> URL? {
        guard swapOrderPlaceholder == nil else { return nil }
        switch explorer {
        case .insight:
            if WalletEnvironment.isTestnet {
                return URL(string: "https://insight.testnet.networks.dash.org:3002/insight/tx/\(transactionId)")
            } else if WalletEnvironment.isMainnet {
                return URL(string: "https://insight.dash.org/insight/tx/\(transactionId)")
            }
        case .blockchair:
            return URL(string: "https://blockchair.com/dash/transaction/\(transactionId)?from=dash")
        }
        
        return nil
    }
}

extension TxDetailModel {
    /// Contact attribution comes from the SDK's DashPay payment history
    /// (`DashPayPaymentTxLookup`), which records the counterparty identity
    /// and the true direction at send/sync time — or, on a success screen
    /// opened before that history lists the payment, from the recent-sends
    /// registry (see `contactParty`).
    var hasSourceUser: Bool {
        contactParty?.isOutgoing == false
    }

    var hasDestinationUser: Bool {
        contactParty?.isOutgoing == true
    }

    /// A recorded fee on this row. Not gated on direction: the SDK stores a
    /// fee whenever it could derive one, and an incoming transaction that
    /// happens to carry one should show it rather than hide it.
    var hasFee: Bool {
        transaction.feeUsed != 0 && transaction.feeUsed != UInt64.max
    }

    var hasDate: Bool {
        true
    }

    var shouldDisplayInputAddresses: Bool {
        if hasSourceUser {
            // Don't show item "Sent from <my username>"
            if direction == .sent {
                return false
            }
            else {
                return true
            }
        }
        return direction != .received || transaction.isCoinbaseTransaction
    }

    var shouldDisplayOutputAddresses: Bool {
        // An asset-lock funding's owned outputs are only its change —
        // labeling them "Internally moved to" reads like the transfer's
        // destination. The From/To route rows carry that instead, and the
        // raw transaction inspector shows every output for the curious.
        if transaction.isShieldedTransfer || transaction.isPlatformFundingTransfer
            || transaction.isIdentityFundingTransfer {
            return false
        }
        if direction == .received && hasDestinationUser {
            return false
        }
        return true
    }

    private func plainInputAddresses(with title: String, font: UIFont) -> [DWTitleDetailItem] {
        var models: [DWTitleDetailItem] = []

        var addresses = transaction.inputSendAddresses
        addresses.sort()

        let firstAddress = addresses.first
        for address in addresses {
            let detail = NSAttributedString.dashAddressAttributedString(address, with: font, showingLogo: false)
            let hasTitle = address == firstAddress

            let model = DWTitleDetailCellModel(style: .truncatedSingleLine, title: hasTitle ? title : "",
                                               attributedDetail: detail, copyableData: address)
            models.append(model)
        }

        return models
    }

    private func plainOutputAddresses(with title: String, font: UIFont) -> [DWTitleDetailItem] {
        var models: [DWTitleDetailItem] = []

        var addresses = Array(Set(transaction.outputReceiveAddresses))
        addresses.sort()

        let firstAddress = addresses.first
        for address in addresses {
            let detail = NSAttributedString.dashAddressAttributedString(address, with: font, showingLogo: false)
            let hasTitle = address == firstAddress

            let model = DWTitleDetailCellModel(style: .truncatedSingleLine, title: hasTitle ? title : "",
                                               attributedDetail: detail, copyableData: address)
            models.append(model)
        }

        return models
    }

    // The contact itself is not a `DWTitleDetailItem` row: it renders as a
    // dedicated row (`TxDetailContactRow`) built straight from
    // `contactParty`, so these deliberately return nothing and the address
    // group they would have replaced is simply dropped.
    private func sourceUsers(with title: String, font: UIFont) -> [DWTitleDetailItem] {
        []
    }

    private func destinationUsers(with title: String, font: UIFont) -> [DWTitleDetailItem] {
        []
    }


    /// Row title for the contact row — the same wording the address group
    /// it replaces would have used.
    var contactRowTitle: String {
        contactParty?.isOutgoing == true
            ? String(localized: "Sent to", comment: "Transaction details: row title before the DashPay contact who got this payment.")
            : String(localized: "Received from", comment: "Transaction details: row title before the DashPay contact or addresses the received payment came from.")
    }

    func inputAddresses(with font: UIFont) -> [DWTitleDetailItem] {
        if !shouldDisplayInputAddresses {
            return []
        }

        let title: String
        switch transaction.direction {
        case .sent:
            title = String(localized: "Sent from", comment: "Transaction details: row title before the wallet's addresses this payment was sent from.");
        case .received:
            title = String(localized: "Received from", comment: "Transaction details: row title before the DashPay contact or addresses the received payment came from.");
        case .moved:
            title = String(localized: "Moved from", comment: "Transaction details: row title before the addresses a transfer between the wallet's own addresses came from.");
        case .notAccountFunds:
            title = String(localized: "Registered from",
                comment: "Transaction details: row title before the addresses that paid for a masternode registration, a verb in the past: registered.");
        }

        if hasSourceUser {
            return sourceUsers(with: title, font: font)
        }
        else {
            return plainInputAddresses(with: title, font: font)
        }
    }

    func outputAddresses(with font: UIFont) -> [DWTitleDetailItem] {
        if let swapOrderPlaceholder {
            // The order knows where the Dash is going even though nothing has arrived.
            let address = swapOrderPlaceholder.order.toAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !address.isEmpty else { return [] }
            let detail = NSAttributedString.dashAddressAttributedString(address, with: font, showingLogo: false)
            return [DWTitleDetailCellModel(style: .truncatedSingleLine,
                                           title: String(localized: "Received at",
                                               comment: "Transaction details: row title before the wallet's address where the Dash arrived or will arrive."),
                                           attributedDetail: detail, copyableData: address)]
        }
        if !shouldDisplayOutputAddresses {
            return []
        }

        let title: String
        switch transaction.direction {
        case .sent:
            title = String(localized: "Sent to", comment: "Transaction details: row title before the addresses this payment was sent to.")
        case .received:
            title = String(localized: "Received at", comment: "Transaction details: row title before the wallet's address where the Dash arrived or will arrive.")
        case .moved:
            title = String(localized: "Internally moved to", comment: "Transaction details: row title before the wallet's own address the funds were moved to.")
        case .notAccountFunds: // this should not be possible
            title = ""
        }

        if hasDestinationUser {
            return destinationUsers(with: title, font: font)
        }
        else {
            return plainOutputAddresses(with: title, font: font)
        }
    }

    func specialInfo(with font: UIFont) -> [DWTitleDetailItem] {
        var models: [DWTitleDetailItem] = []
        guard let addresses = transaction.specialInfoAddresses else { return [] }

        for address in addresses.keys {
            let detail = NSAttributedString.dashAddressAttributedString(address, with: font)
            let type = addresses[address]
            var title: String;
            switch type {
            case 0:
                title = String(localized: "Owner Address", comment: "Transaction details › Masternode registration: row title of the masternode's owner address.")
            case 1:
                title = String(localized: "Provider Address", comment: "Transaction details › Masternode registration: row title of the masternode's provider (payout) address.")
            case 2:
                title = String(localized: "Voting Address", comment: "Transaction details › Masternode registration: row title of the address that casts the masternode's votes.")
            default:
                title = ""
            }
            let model = DWTitleDetailCellModel(style: .truncatedSingleLine, title: title, attributedDetail: detail,
                                               copyableData: address)
            models.append(model)
        }

        return models
    }

    /// Extra rows for shielded transfers: the balance-to-balance route and,
    /// for a Core → Shielded funding, the live on-chain asset-lock status.
    /// For a swap-order placeholder: the order's status. Empty otherwise.
    func shieldedInfo() -> [DWTitleDetailItem] {
        if let swapOrderPlaceholder {
            return [DWTitleDetailCellModel(
                style: .default,
                title: String(localized: "Status", comment: "Transaction details: row title of the transaction's or swap order's current status, a noun."),
                plainDetail: swapOrderPlaceholder.statusText)]
        }
        let transparent = String(localized: "Core balance", comment: "The transparent (Core) balance of the Dash Wallet")
        let shielded = String(localized: "Shielded balance",
            comment: "Transaction details: name of the private (shielded) balance, shown as the source or destination of a transfer.")
        if transaction.isShieldedTransfer {
            let source = transaction.isCoinJoinFundedTransfer
                ? String(localized: "CoinJoin balance", comment: "The wallet's mixed (CoinJoin) funds as the source of an internal transfer")
                : transparent
            // A lock paying someone else's Shielded address, proven, names the
            // recorded recipient; an own or undecided recipient reads as the
            // wallet's own Shielded balance.
            var rows: [DWTitleDetailItem] = [
                DWTitleDetailCellModel(style: .default, title: String(localized: "From",
                    comment: "Transaction details: row title before the balance the transfer came from, a preposition."), plainDetail: source),
                DWTitleDetailCellModel(style: .default, title: String(localized: "To",
                    comment: "Transaction details: row title before the balance the transfer went to, a preposition."),
                                       plainDetail: transaction.shieldedRecipientAddress ?? shielded),
            ]
            if let status = shieldedStatusText {
                rows.append(DWTitleDetailCellModel(
                    style: .default,
                    title: String(localized: "Status", comment: "Transaction details: row title of the transaction's or swap order's current status, a noun."),
                    plainDetail: status))
            }
            return rows
        }
        if transaction.isShieldedWithdrawalReceipt {
            return [
                DWTitleDetailCellModel(style: .default, title: String(localized: "From",
                    comment: "Transaction details: row title before the balance the transfer came from, a preposition."), plainDetail: shielded),
                DWTitleDetailCellModel(style: .default, title: String(localized: "To",
                    comment: "Transaction details: row title before the balance the transfer went to, a preposition."), plainDetail: transparent),
            ]
        }
        if transaction.isIdentityWithdrawalReceipt {
            return [
                DWTitleDetailCellModel(
                    style: .default, title: String(localized: "From", comment: ""),
                    plainDetail: String(
                        localized: "Your identity",
                        comment: "Home › details of a payment: the user's own identity on Dash Platform, as where the money came from or went to")),
                DWTitleDetailCellModel(style: .default, title: String(localized: "To", comment: ""), plainDetail: transparent),
            ]
        }
        if transaction.isPlatformFundingTransfer {
            var rows: [DWTitleDetailItem] = [
                DWTitleDetailCellModel(style: .default, title: String(localized: "From",
                    comment: "Transaction details: row title before the balance the transfer came from, a preposition."), plainDetail: transparent),
                DWTitleDetailCellModel(
                    style: .default,
                    title: String(localized: "To", comment: "Transaction details: row title before the balance the transfer went to, a preposition."),
                    plainDetail: transaction.assetLockRecipientAddress
                        ?? String(localized: "Platform balance",
                            comment: "Transaction details: name of the Dash Platform balance (Platform credits), shown as the destination of a transfer.")),
            ]
            if let statusRaw = transaction.platformFundingLockInfo?.statusRaw,
               let status = fundingLockStatusText(statusRaw) {
                rows.append(DWTitleDetailCellModel(
                    style: .default,
                    title: String(localized: "Status", comment: "Transaction details: row title of the transaction's or swap order's current status, a noun."),
                    plainDetail: status))
            }
            return rows
        }
        if transaction.isIdentityFundingTransfer {
            var rows: [DWTitleDetailItem] = [
                DWTitleDetailCellModel(style: .default, title: String(localized: "From",
                    comment: "Transaction details: row title before the balance the transfer came from, a preposition."), plainDetail: transparent),
                DWTitleDetailCellModel(
                    style: .default,
                    title: String(localized: "To", comment: "Transaction details: row title before the balance the transfer went to, a preposition."),
                    plainDetail: transaction.assetLockRecipientAddress ?? String(
                        localized: "Identity credits", comment: "Destination of an identity funding asset lock")),
            ]
            if let statusRaw = transaction.identityFundingLockInfo?.statusRaw,
               let status = fundingLockStatusText(statusRaw) {
                rows.append(DWTitleDetailCellModel(
                    style: .default,
                    title: String(localized: "Status", comment: "Transaction details: row title of the transaction's or swap order's current status, a noun."),
                    plainDetail: status))
            }
            return rows
        }
        return []
    }

    /// The Status row of an identity or Platform-address funding lock. A payment to someone else that is neither paid
    /// nor pending (`Transaction.isUnsettledExternalLock`) reads as a RecoveredFromChain lock does, whatever status
    /// its row still shows: "Already spent — not verified" once Platform reported it spent, else "Completion
    /// unknown". An own lock keeps its row's status.
    private func fundingLockStatusText(_ statusRaw: Int) -> String? {
        guard transaction.isUnsettledExternalLock else { return Self.lockStatusText(statusRaw) }
        // The report is filed under the lock's own wallet, as `AssetLockRecoveryService.reading` reads it.
        let lock = transaction.platformFundingLockInfo ?? transaction.identityFundingLockInfo
        let reportedSpent = lock.map {
            AssetLockProbeStore.shared.contains(
                transaction.txHashData, vout: $0.vout,
                walletIdHex: $0.walletId.map { String(format: "%02x", $0) }.joined())
        } ?? false
        if reportedSpent {
            return String(localized: "Already spent — not verified", comment: "A restored asset lock the network reports spent, without a verifiable proof")
        }
        return Self.lockStatusText(Self.recoveredFromChainStatus)
    }

    /// User-facing name of the funding asset lock's live status
    /// (`PersistentAssetLock.statusRaw` via `ShieldedTxLookup`): 0/1 =
    /// built/broadcast, 2/3 = IS/CL-locked awaiting the shield transition,
    /// 4 = consumed (transfer complete), 5 = recovered from chain after a
    /// restore, 6 = Max drain completed. Nil when the lookup has no entry.
    private var shieldedStatusText: String? {
        guard let statusRaw = ShieldedTxLookup.shared.info(forTxidHex: transactionId)?.statusRaw else {
            return nil
        }
        // A restored lock we already probed reads as the weaker claim it earns:
        // the network says spent, we could not verify that, and there is
        // a user can retry that same outpoint. "Completion unknown" is for locks
        // nobody has asked about yet.
        if statusRaw == Self.recoveredFromChainStatus, wasProbedAlreadySpent {
            // "Already spent", not "Completed": the network reported the
            // outpoint spent, which is not the same claim as this transfer
            // having completed — and it is the claim the toast and the bulk
            // summary already make. All three surfaces now say one thing.
            return String(localized: "Already spent — not verified", comment: "A restored asset lock the network reports spent, without a verifiable proof")
        }
        return Self.lockStatusText(statusRaw)
    }

    /// Whether this transaction's funding lock has already been probed and
    /// answered "already spent" (see `AssetLockProbeStore`).
    private var wasProbedAlreadySpent: Bool {
        let info = transaction.identityFundingLockInfo
            ?? transaction.platformFundingLockInfo
            ?? ShieldedTxLookup.shared.info(forTxidHex: transactionId)
        guard let info else { return false }
        return AssetLockProbeStore.shared.contains(transaction.txHashData, vout: info.vout)
    }

    /// `AssetLockStatus::RecoveredFromChain` as it crosses the FFI. Owned by
    /// `AssetLockRecoveryService` — the layer that acts on it — so the rule and
    /// its tests live together.
    static var recoveredFromChainStatus: Int { AssetLockRecoveryService.recoveredFromChainStatus }

    /// User-facing name of an asset-lock status (shared by the shielded and
    /// platform funding routes).
    static func lockStatusText(_ statusRaw: Int) -> String? {
        // Consumed, or a Max drain recorded as completed: the one terminal predicate.
        if AssetLockStatus(rawValue: statusRaw)?.isComplete == true {
            return String(localized: "Completed",
                comment: "Transaction details: status of a finished transfer to the Shielded or Platform balance or to identity credits. Adjective (past participle).")
        }
        switch statusRaw {
        case 0, 1:
            return String(localized: "Broadcasting", comment: "Transaction details: status of an internal transfer while its transaction is being sent to the Dash network.")
        case 2, 3:
            return String(localized: "Funds locked — finishing transfer",
                comment: "Transaction details: status of an internal transfer whose funds are locked on the Core chain while the transfer finishes.")
        case 5:
            // RecoveredFromChain: the lock is final on Core, but whether it
            // completed on Platform is unknown after a restore or an
            // unauthenticated already-consumed report. Claiming neither
            // "Pending" nor "Completed" is deliberate — the "Complete
            // Transfer" action below is what resolves the unknown, by asking
            // Platform rather than by guessing here.
            return String(localized: "Completion unknown", comment: "Status of a chain-locked asset lock whose Platform-side consumption cannot be authenticated")
        default:
            return nil
        }
    }

    // MARK: Stuck asset-lock retry

    /// Asset-lock statuses that still deserve a retry action. Defined by
    /// `AssetLockRecoveryService`, which performs the retry; this view model
    /// asks rather than mirrors, so the two cannot drift.
    static func statusAllowsRetry(_ statusRaw: Int) -> Bool {
        AssetLockRecoveryService.statusAllowsRetry(statusRaw)
    }

    struct StuckAssetLockRetry {
        let fundingTypeRaw: Int
        let statusRaw: Int
        let vout: UInt32

        /// Button title matching what actually remains: an unlocked
        /// transaction is re-broadcast; a locked one — including a restored
        /// one, which is chain-final by construction — only needs the
        /// Platform side finished.
        var actionTitle: String {
            statusRaw <= 1
                ? String(localized: "Rebroadcast", comment: "Retry a stuck balance transfer whose transaction never confirmed")
                : String(localized: "Complete Transfer", comment: "Retry a stuck balance transfer whose transaction confirmed but whose Platform side never finished")
        }

        /// Local removal is offered only while the network has shown no
        /// acceptance at all (built/broadcast). An IS/CL-locked lock is
        /// proven on-chain — removing it locally could only corrupt state,
        /// and so is a restored one, which only ever enters that status
        /// alongside a chain proof.
        var supportsRemoval: Bool { statusRaw <= 1 }
    }

    /// True when the "Remove if Not on Network" action applies. A funding
    /// asset lock parked mid-transfer qualifies while the network has shown
    /// no acceptance (`StuckAssetLockRetry.supportsRemoval`). Any other
    /// transaction qualifies while the local store still has it in mempool
    /// context (`.processing` — never IS-locked, never mined), which is
    /// exactly the state a network-dropped send (e.g. a stalled CoinJoin
    /// sweep chunk) is stuck in: there is no retry route for it, but deleting
    /// the local row frees its inputs. `UnconfirmedTransactionRemover`
    /// re-verifies the local state and checks a block explorer before
    /// touching anything. Not offered while any transfer builds or consumes
    /// an asset lock, which the remover refuses: its runtime reload would
    /// stop that transfer.
    static func offersUnconfirmedRemoval(retry: StuckAssetLockRetry?,
                                         transferActive: Bool,
                                         isInMempool: Bool) -> Bool {
        !transferActive && (retry.map(\.supportsRemoval) ?? isInMempool)
    }

    /// `stuckAssetLockRetry`, except while a removal reloads the wallet, when
    /// a retry would only be refused.
    var currentRetry: StuckAssetLockRetry? {
        ShieldedAssetLocksInFlight.shared.isRemovalInProgress ? nil : stuckAssetLockRetry
    }

    /// The recovery actions for this transaction now: `stuckAssetLockRetry`
    /// and `offersUnconfirmedRemoval(retry:transferActive:isInMempool:)`,
    /// both from one read of the retry and of the removal state, and neither
    /// while a removal reloads the wallet.
    var recoveryActions: (retry: StuckAssetLockRetry?, offersRemoval: Bool) {
        guard !recoverySubmittedUnconfirmed else { return (nil, false) }
        // While a removal reloads the wallet a retry or a removal would only
        // be refused, so neither is offered; the registry publishes when the
        // reload ends.
        guard !ShieldedAssetLocksInFlight.shared.isRemovalInProgress else { return (nil, false) }
        let retry = stuckAssetLockRetry
        let offersRemoval = Self.offersUnconfirmedRemoval(
            retry: retry,
            transferActive: ShieldedAssetLocksInFlight.shared.hasActivity,
            // A Buy swap placeholder's stand-in transaction reads as
            // `.processing` but is no transaction to remove.
            isInMempool: swapOrderPlaceholder == nil && transaction.state == .processing)
        return (retry, offersRemoval)
    }

    /// Which input of the recovery rows changed.
    enum RecoveryInput {
        /// What the registry reports changed: an outpoint's or a Max drain's
        /// first claim or last release, the first funding call starting or the last one
        /// ending, or a removal's reload starting or ending.
        case inFlightLocks
        /// The lock lookup published a changed snapshot or a new consumed
        /// mark.
        case lockLookup
        /// The transaction projection changed (e.g. a shielded transfer
        /// finished).
        case projection
        /// The probe store recorded or cleared an already-spent lock.
        case probes
    }

    /// Emits whenever the recovery rows may need a rebuild. The retry and
    /// removal rows depend on whether a running transfer is consuming this
    /// transaction's asset lock or any transfer is active, and on the lock
    /// status `lookup` reports and `probes` holds; every change `registry`,
    /// `lookup` or `probes` publishes emits (see `RecoveryInput` for what
    /// each publishes). The
    /// registry publishes once the change has landed. The defaults are the
    /// shared instances the rows read; tests pass their own. Each emission
    /// names its source so a test can tell its own trigger from app-wide
    /// projection changes.
    static func recoveryInputChanges(lookup: ShieldedTxLookup = .shared,
                                     registry: ShieldedAssetLocksInFlight = .shared,
                                     probes: AssetLockProbeStore = .shared)
        -> AnyPublisher<RecoveryInput, Never> {
        let lookupChanged = NotificationCenter.default
            .publisher(for: .shieldedTxLookupDidChange, object: lookup)
            .map { _ in RecoveryInput.lockLookup }
        let projectionChanged = NotificationCenter.default
            .publisher(for: .swiftDashSDKTransactionProjectionDidChange)
            .map { _ in RecoveryInput.projection }
        let probesChanged = NotificationCenter.default
            .publisher(for: AssetLockProbeStore.didChangeNotification, object: probes)
            .map { _ in RecoveryInput.probes }
        return registry.objectWillChange
            .map { _ in RecoveryInput.inFlightLocks }
            .merge(with: lookupChanged, projectionChanged, probesChanged)
            .eraseToAnyPublisher()
    }

    /// True while a running transfer has claimed an output of this
    /// transaction — for a new lock from the moment the SDK builds it, before
    /// the lock's row exists or appears in `ShieldedTxLookup` — or while the
    /// Max drain that built its lock holds its claim.
    var isConsumedByRunningTransfer: Bool {
        ShieldedAssetLocksInFlight.shared.containsTransaction(
            txidWire: transaction.txHashData,
            drainOperation: transaction.shieldedDrainOperation)
    }

    /// Non-nil when this transaction is a funding asset lock whose transfer
    /// has not been shown to be finished, on a route
    /// `AssetLockRecoveryService` can retry: 0…3 (built/broadcast/IS-locked/
    /// CL-locked but never consumed) and 5 (RecoveredFromChain).
    ///
    /// 5 qualifies because "completion unknown" is not "completed". A lock
    /// rebuilt from chain after a restore keeps its outpoint and its proof,
    /// which is everything `resume_asset_lock` needs — its `RecoveredFromChain`
    /// arm exists precisely to try consuming such a lock, and Platform answers
    /// an already-spent outpoint with a typed error rather than a double
    /// spend. Leaving 5 out stranded the value of every shield interrupted
    /// before the app was reinstalled (ticket 32104).
    ///
    /// Only 4 (consumed) never qualifies — that one is done.
    private var stuckAssetLockRetry: StuckAssetLockRetry? {
        guard !recoverySubmittedUnconfirmed else { return nil }
        // A transfer still consuming its lock (e.g. waiting for the
        // ChainLock) is not stuck, and a retry would only be refused.
        guard !isConsumedByRunningTransfer else { return nil }
        return assetLockRetryCandidate
    }

    /// True when this transaction's lock would be offered a retry but a
    /// running transfer is still consuming it.
    var isAssetLockRetryInFlight: Bool {
        isConsumedByRunningTransfer && assetLockRetryCandidate != nil
    }

    private var assetLockRetryCandidate: StuckAssetLockRetry? {
        // A Buy swap order shown before its Dash transaction exists has no
        // asset lock to retry.
        guard swapOrderPlaceholder == nil else { return nil }
        let info = transaction.identityFundingLockInfo
            ?? transaction.platformFundingLockInfo
            ?? ShieldedTxLookup.shared.info(forTxidHex: transactionId)
        guard let info,
              Self.statusAllowsRetry(info.statusRaw),
              AssetLockRecoveryService.supportsRetry(fundingTypeRaw: info.fundingTypeRaw)
        else { return nil }
        return StuckAssetLockRetry(
            fundingTypeRaw: info.fundingTypeRaw,
            statusRaw: info.statusRaw,
            vout: info.vout)
    }

    /// Fee this wallet can establish from its own data: the value the SDK
    /// recorded, else the one computed from the stored raw transaction when
    /// every input's value is known. Incoming rows go through the computed
    /// path too — their inputs aren't ours, but the wallet may hold the
    /// parent transactions those inputs spend, which is exactly when the fee
    /// becomes computable (and is how Android's dashj, through its
    /// input-to-known-transaction connection, gets one).
    ///
    /// Optional on purpose: a fee of zero is a fact about the transaction,
    /// and conflating it with "we could not work the fee out" is what turns
    /// an answer into a shrug.
    private var localFeeDuffs: UInt64? {
        if hasFee { return transaction.feeUsed }
        return computedRawFee
    }

    func fee(with font: UIFont, tintColor: UIColor) -> DWTitleDetailItem {
        let title = String(localized: "Network fee", comment: "Transaction details: row title of the fee paid to the Dash network for this transaction.")
        if swapOrderPlaceholder != nil || transaction.isAwaitingAccounting {
            return DWTitleDetailCellModel(style: .default, title: title, plainDetail: Self.missingValue)
        }
        let feeValue = localFeeDuffs ?? explorerFeeDuffs

        // Nothing local and nothing from the explorer (yet, or at all): the
        // sender spent outputs of transactions this wallet has never seen, so
        // their values — and with them the fee — are not recoverable here.
        // Say whose fee it was instead of printing a fabricated zero.
        if feeValue == nil, direction == .received, isResolvingExplorerFee {
            return DWTitleDetailCellModel(style: .default, title: title, plainDetail: Self.missingValue)
        }
        if feeValue == nil, direction == .received {
            let detail = String(localized: "Paid by sender", comment: "Network fee on a received transaction")
            return DWTitleDetailCellModel(style: .default, title: title, plainDetail: detail)
        }

        // No fee from any source on a row this wallet did not simply receive
        // (it funded only part of the inputs, say): unknown, not zero.
        guard let feeValue else {
            return DWTitleDetailCellModel(style: .default, title: title, plainDetail: Self.missingValue)
        }

        // Always DASH, never duffs: the Dash formatter carries all 8 fraction
        // digits, so a 226-duff fee reads as 0.00000226 rather than rounding
        // to zero — and every amount on this screen is then in one unit.
        let detail = NSAttributedString.dashAttributedString(for: feeValue, tintColor: tintColor, font: font)

        return DWTitleDetailCellModel(style: .default, title: title, attributedDetail: detail)
    }

    // MARK: - Block-explorer fee fallback

    /// Looks the fee up on the network's Insight API for the one case local
    /// data cannot answer: a received transaction whose inputs spend outputs
    /// of transactions this wallet does not hold.
    ///
    /// This sends the transaction id to a third-party explorer, so it is
    /// deliberately narrow — nothing is requested for a transaction whose fee
    /// is already known, for an outgoing row (whose inputs are ours), or on a
    /// second call. `completion` runs once the lookup is over, with or
    /// without a fee, so the row leaves its placeholder either way.
    func resolveExplorerFee(completion: @escaping () -> Void) {
        guard swapOrderPlaceholder == nil, direction == .received, localFeeDuffs == nil, explorerFeeDuffs == nil,
              !isResolvingExplorerFee,
              let network = WalletEnvironment.network else { return }
        let displayTxid = transactionId
        isResolvingExplorerFee = true
        Task {
            var duffs: UInt64?
            if let result = await InsightExplorerAPI.transaction(displayTxid: displayTxid, network: network),
               result.statusCode == 200, let body = result.body {
                duffs = InsightExplorerAPI.feeDuffs(fromTransactionBody: body)
            }
            await MainActor.run {
                self.explorerFeeDuffs = duffs
                self.isResolvingExplorerFee = false
                completion()
            }
        }
    }

    /// Fee derived from the stored raw transaction as Σ(input values) −
    /// Σ(output values) — the consensus definition, computable exactly when
    /// every input value is known: the input is one of the wallet's own TXOs,
    /// or the wallet holds the parent transaction it spends (see
    /// `RawTransactionInspector.parentOutputValue`). Nil when any input value
    /// is unknown, the bytes are unavailable, or the difference is negative
    /// (mis-matched data — never guessed). Memoized: the detail sheet
    /// reloads on tax-category toggles and the parse isn't free.
    private var computedRawFee: UInt64? {
        if !didComputeRawFee {
            didComputeRawFee = true
            rawFeeCache = Self.computeRawFee(txidWire: transaction.txHashData)
        }
        return rawFeeCache
    }

    private static func computeRawFee(txidWire: Data) -> UInt64? {
        let details = MainActor.assumeIsolated {
            RawTransactionInspector.load(txidWire: txidWire)
        }
        guard let details, !details.inputs.isEmpty else { return nil }
        let inputAmounts = details.inputs.compactMap(\.amountDuffs)
        guard inputAmounts.count == details.inputs.count else { return nil }
        let inSum = inputAmounts.reduce(0, +)
        let outSum = details.outputs.reduce(UInt64(0)) { $0 + $1.valueDuffs }
        return inSum >= outSum ? inSum - outSum : nil
    }

    var date: DWTitleDetailCellModel {
        let title = String(localized: "Date", comment: "Transaction details: row title, the date and time of the transaction. Noun.")
        let detail = DWDateFormatter.sharedInstance.longDateAndTime(from: transaction.date)
        let model = DWTitleDetailCellModel(style: .default, title: title, plainDetail: detail)
        return model
    }

    /// The row's title. The reclassify help names this row in words, so both
    /// read it here and always show the same, translated, label.
    static var taxCategoryRowTitle: String {
        String(localized: "Tax Category", comment: "Transaction details: row title of the category this transaction is counted as for taxes (e.g. income, expense).")
    }

    var taxCategory: DWTitleDetailCellModel {
        let title = Self.taxCategoryRowTitle
        let detail = txTaxCategory.stringValue
        let model = DWTitleDetailCellModel(style: .default, title: title, plainDetail: detail)
        return model
    }
}

// MARK: Header

extension TxDetailModel {
    var fiatAmount: String {
        swapOrderPlaceholder == nil ? transaction.fiatAmount : Self.missingValue
    }

    var icon: UIImage {
        placeholderIcon ?? transaction.direction.icon
    }

    var tintColor: UIColor {
        transaction.direction.tintColor
    }
}
