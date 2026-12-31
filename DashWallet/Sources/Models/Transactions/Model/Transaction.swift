//
//  Created by tkhp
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
import SwiftDashSDK

// MARK: - Transaction

/// The app-side transaction wrapper for every tx-history surface, backed by an
/// immutable `SDKSnapshot` value — NOT the live `PersistentTransaction` @Model.
/// A `Transaction` is held by the home tx list across the wallet runtime's
/// stop/start (e.g. an SPV restart), which tears down the `ModelContainer` and
/// resets its context; reading any model property afterwards traps ("instance
/// was destroyed by calling ModelContext.reset"). Snapshotting every UI-read
/// field at wrap time — on the fetch thread, while the model is alive — makes
/// the wrapper immune to that teardown (and thread-safe to hand around).
class Transaction: TransactionDataItem, Identifiable {
    enum State {
        case ok
        case invalid
        case locked
        case processing
        case confirming
    }

    enum `Type`: UInt {
        case classic
        case reward
        case masternodeRegistration
        case masternodeUpdate
        case masternodeRevoke
        case blockchainIdentityRegistration
    }

    /// Frozen copy of the `PersistentTransaction` fields the UI reads, captured
    /// once at wrap time. Holding values (not the SwiftData model) is what keeps
    /// a `Transaction` valid after the model's context is reset/rebuilt.
    private struct SDKSnapshot {
        let walletId: Data?
        let txid: Data
        /// FFI direction encoding: 0=incoming, 1=outgoing, 2=internal, 3=coinjoin.
        let direction: UInt32?
        let netAmount: Int64?
        let fee: UInt64?
        /// 0=mempool, 1=instantSend, 2=inBlock, 3=chainLocked.
        let context: UInt32
        /// Block height the tx was mined at (0 when unconfirmed). Drives
        /// coinbase-reward maturity (locked until COINBASE_MATURITY deep).
        let blockHeight: UInt32
        /// The Rust transaction router's typed discriminant
        /// (`SwiftDashSDK.TransactionTypeKind` raw value; 0xFF = pre-feature
        /// sentinel for rows not yet re-persisted by SPV).
        let typeKind: UInt8
        /// Owned output addresses (non-empty), pre-deduped.
        let outputAddresses: [String]
        /// Spent-input addresses (non-empty), pre-deduped.
        let inputAddresses: [String]
        /// Raw number of inputs (UTXOs consumed) — NOT deduped by address.
        let inputCount: Int
        /// Wallet-owned input/output totals used only to preserve the legacy
        /// Apple Watch amount for an internal move. The phone transaction UI
        /// intentionally keeps its existing net-change presentation.
        let ownedInputAmount: UInt64
        let ownedOutputAmount: UInt64
        /// What each of the wallet's own output addresses received, in duffs.
        let ownedAmountByAddress: [String: UInt64]
        /// External recipient addresses of a *sent* tx. Persisted rows can't
        /// recover these (persistence stores owned outputs only), so this is
        /// always empty for them; only synthetic snapshots populate it, from
        /// the send intent (see the synthetic initializer).
        let externalSentAddresses: [String]

        /// Must be called on the thread that owns `p`'s `ModelContext` (the
        /// fetch thread) — reads `p`'s relationships (`outputs`/`inputs`),
        /// which are bound to that context.
        init(_ p: PersistentTransaction, walletId: Data) {
            self.walletId = walletId
            txid = p.txid
            let view = WalletTransaction(record: p, walletId: walletId)
            direction = view?.direction
            netAmount = view?.netAmount
            fee = view?.fee
            context = p.context
            blockHeight = p.blockHeight
            typeKind = p.transactionTypeKind
            let ownedInputs = p.inputs.filter { $0.walletId == walletId }
            let ownedOutputs = p.outputs.filter { $0.walletId == walletId }
            outputAddresses = Array(Set(ownedOutputs.map { $0.address }.filter { !$0.isEmpty }))
            inputAddresses = Array(Set(ownedInputs.map { $0.address }.filter { !$0.isEmpty }))
            inputCount = ownedInputs.count
            ownedInputAmount = Self.totalAmount(ownedInputs)
            ownedOutputAmount = Self.totalAmount(ownedOutputs)
            ownedAmountByAddress = Dictionary(grouping: ownedOutputs.filter { !$0.address.isEmpty }, by: \.address)
                .mapValues(Self.totalAmount)
            externalSentAddresses = []
        }

        /// Snapshot for a transaction that has no persisted row: the
        /// onboarding demo list and the post-broadcast fallback (the Rust
        /// persister writes the row asynchronously). Display-only; never
        /// persisted.
        init(syntheticTxid: Data, direction: UInt32, netAmount: Int64,
             fee: UInt64?, context: UInt32, externalSentAddresses: [String], outputAddresses: [String], typeKind: UInt8) {
            walletId = nil
            txid = syntheticTxid
            self.direction = direction
            self.netAmount = netAmount
            self.fee = fee
            self.context = context
            // Synthetics have no mined block yet (demo rows / just-broadcast sends).
            blockHeight = 0
            self.typeKind = typeKind
            self.outputAddresses = outputAddresses
            inputAddresses = []
            inputCount = 0
            ownedInputAmount = 0
            ownedOutputAmount = 0
            ownedAmountByAddress = [:]
            self.externalSentAddresses = externalSentAddresses
        }

        private static func totalAmount(_ txos: [PersistentTxo]) -> UInt64 {
            txos.reduce(0) { total, txo in
                let (sum, overflow) = total.addingReportingOverflow(txo.amount)
                return overflow ? UInt64.max : sum
            }
        }
    }

    private let snapshot: SDKSnapshot
    var snapshotWalletId: Data? { snapshot.walletId }
    /// Available even before accounting establishes the direction.
    var ownedOutputAddresses: [String] { snapshot.outputAddresses }

    /// Number of inputs (UTXOs consumed) in this transaction. For a CoinJoin
    /// sweep this is the count of mixed coins the tx moved. Raw count — not
    /// deduped by address.
    var inputCount: Int { snapshot.inputCount }

    /// CoinJoin "mixing operation" flag — drives grouping into the single
    /// "Mixing Transactions" home-screen row.
    ///
    /// Computed and cached at wrap time on the fetch thread
    /// (`SwiftDashSDKWalletSource.fetchAndWrap`), because deciding membership
    /// traverses SwiftData relationships (outputs → coreAddress → account)
    /// that are bound to the fetching `ModelContext` and must not be read
    /// after the wrap. Defaults to false; the home tx source is the sole
    /// producer of home-list wrappers and always populates it.
    var sdkCoinJoinMixing: Bool = false

    /// True only for CoinJoin mixing transactions. The flag is computed via
    /// CoinJoin-account *role* (a tx that deposits into the CoinJoin account,
    /// or spends a fee/collateral from it without depositing to a Standard
    /// account — see `SwiftDashSDKWalletSource.isCoinJoinMixingTx`), NOT just
    /// the SDK's structural `typedKind`, which only tags the mixing *rounds*
    /// and misses create-denomination / collateral / mixing-fee txs.
    ///
    /// Asset-lock funding transfers (Shielded / Platform / identity) are
    /// excluded even when they draw on the CoinJoin account: draining mixed
    /// funds is a transfer *out of* mixing, not a mixing operation, and must
    /// render as its own Internal Transfer row instead of folding into the
    /// "Mixing Transactions" group.
    var isCoinJoinMixing: Bool { sdkCoinJoinMixing && !isCoinJoinFundedTransfer }

    /// True when this asset-lock funding transfer drew on the CoinJoin
    /// account (mixed funds moving out) rather than the Standard account.
    /// Rides the role-computed mixing flag: for an asset-lock funding tx that
    /// flag is set exactly when its inputs or change touch the CoinJoin
    /// account — a BIP44/BIP32-funded transfer never sets it.
    var isCoinJoinFundedTransfer: Bool {
        sdkCoinJoinMixing
            && (isShieldedTransfer || isPlatformFundingTransfer || isIdentityFundingTransfer)
    }

    /// Raw signed wallet net change (duffs). Used to total a CoinJoin mixing
    /// group's cost: summing this across the group yields the net wallet
    /// change (mixing rounds net ~0; denomination / fee txs net `-fee`),
    /// i.e. the total mixing fee paid (negative).
    var sdkNetAmount: Int64? { snapshot.netAmount }

    /// True when this tx is the app's CoinJoin offload (sweep) tx — tagged on
    /// sweep success in `CoinJoinWithdrawalStore`. Drives grouping into the
    /// single "CoinJoin Withdrawals" home cell. Cheap, thread-safe txid lookup
    /// (no SwiftData traversal — unlike `isCoinJoinMixing`).
    var isCoinJoinWithdrawal: Bool {
        CoinJoinWithdrawalStore.shared.contains(txHashData)
    }

    var id: String { Self.displayHex(snapshot.txid) }

    /// Live DashPay payment record for this tx (`PersistentDashpayPayment`
    /// via `DashPayPaymentTxLookup`) — the authoritative direction/amount
    /// for a DIP-15 contact payment. dash-spv's net-change view misreads an
    /// outgoing contact payment as an incoming +amount (the jointly-derived
    /// payment address is watched by our wallet while the spent inputs
    /// aren't attributed), so the Rust payment history — which records the
    /// true direction at send/sync time — wins.
    var dashPayPayment: DashPayPaymentTxLookup.PaymentInfo? {
        DashPayPaymentTxLookup.shared.info(forTxidHex: shieldedDisplayTxid)
    }

    /// True when this tx is a recorded DashPay contact payment.
    var isDashPayPayment: Bool { dashPayPayment != nil }

    /// The counterparty's profile name for the row's gray details line —
    /// only when the title used the owner-set alias, so both render
    /// (alias on top, their actual name underneath). `nil` when the title
    /// already shows the profile name (or nothing is cached).
    var dashPayPaymentDetailsName: String? {
        guard let payment = dashPayPayment,
              payment.counterpartyAlias?.isEmpty == false,
              let name = payment.counterpartyName,
              name != payment.counterpartyAlias else { return nil }
        return name
    }

    var direction: TransactionDirection {
        if let payment = dashPayPayment {
            return payment.isOutgoing ? .sent : .received
        }
        // The net-change view reads an asset lock as a move of own funds; one
        // paying someone else's Shielded or Platform address or identity,
        // proven, is money leaving the Transparent balance. An undecided owner
        // reads as an own lock.
        // A payment to someone else whose lock is neither paid nor pending (`isUnsettledExternalLock`) left the Core
        // balance all the same: never an own move.
        if assetLockRecipientAddress != nil { return .sent }
        return _direction
    }
    private lazy var _direction: TransactionDirection = {
        // FFI direction encoding: 0=incoming, 1=outgoing, 2=internal,
        // 3=coinjoin. Promote outgoing→moved when the wallet's net
        // change equals just the fee (self-send) — mirrors DashSync's
        // `received + fee == sent` check so the legacy code path that
        // still relies on `.moved` (e.g. "Internal Transfer" labelling)
        // keeps working uniformly.
        guard let direction = snapshot.direction, let netAmount = snapshot.netAmount else {
            return .notAccountFunds
        }
        switch direction {
        case 0: return .received
        case 2: return .moved
        case 3: return .sent
        case 1:
            let fee = Int64(snapshot.fee ?? 0)
            if fee > 0 && netAmount == -fee {
                return .moved
            }
            return .sent
        default:
            return netAmount >= 0 ? .received : .sent
        }
    }()

    /// What each of the wallet's own addresses received in this transaction, in duffs.
    var receivedAmountByAddress: [String: UInt64] { snapshot.ownedAmountByAddress }

    var outputReceiveAddresses: [String] { _outputReceiveAddresses }
    private lazy var _outputReceiveAddresses: [String] = {
        // Persistence only stores owned outputs (the FFI emits
        // `acc.utxos*` arrays — wallet UTXOs only — and external
        // recipient outputs aren't surfaced). For received txs that
        // matches "addresses receiving in this tx" semantics; for sent
        // txs the external destination is unrecoverable from the row
        // alone — only synthetic post-send snapshots carry it, from
        // the send intent.
        if direction == .received || direction == .moved {
            return snapshot.outputAddresses
        }
        return snapshot.externalSentAddresses
    }()

    var inputSendAddresses: [String] { _inputSendAddresses }
    private lazy var _inputSendAddresses: [String] = {
        // Populated only when the FFI links spent UTXOs back to the
        // spending tx. Today the spent-utxo notification carries only
        // the outpoint, so `inputs` is usually empty — fine, callers
        // already tolerate empty arrays.
        snapshot.inputAddresses
    }()

    var specialInfoAddresses: [String: Int]?

    /// Locked amount (duffs) when this L1 transaction is the funding tx of a
    /// "to Shielded" internal transfer — a Type-18 asset lock that tops up
    /// the private shielded balance. Sourced from the SDK's
    /// `PersistentAssetLock` store (funding type 5): the net-change view
    /// doesn't model the lock, so it reports a self-directed move of 0.
    /// `nil` for every other transaction.
    ///
    /// Joined by the display-order txid (reversed `txHashData`) to match the
    /// txid component of `PersistentAssetLock.outPointHex`. Drives both the
    /// "Shielded transfer" label (`stateTitle`) and the on-screen amount
    /// (`_dashAmount`).
    /// Display-order txid (reversed wire bytes) — the `ShieldedTxLookup` key.
    /// Stable for this tx, so cache it; the lookup itself is read live.
    private lazy var shieldedDisplayTxid: String = Self.displayHex(txHashData)

    /// Live shielded-funding info for this tx. Computed (not cached) so a row
    /// reflects pending → consumed transitions as soon as `ShieldedTxLookup`
    /// refreshes, without waiting for the `Transaction` instance to be rebuilt.
    private var shieldedLockInfo: ShieldedTxLookup.ShieldedLockInfo? {
        ShieldedTxLookup.shared.info(forTxidHex: shieldedDisplayTxid)
    }

    private var shieldedTransferAmountDuffs: UInt64? { shieldedLockInfo?.amountDuffs }

    /// True when this is the funding tx of a "to Shielded" asset lock: a
    /// transfer to the wallet's own Shielded balance, or a send to someone
    /// else's Shielded address (`shieldedRecipientAddress`).
    var isShieldedTransfer: Bool { shieldedLockInfo != nil }

    /// The recorded recipient of a "to Shielded" asset lock, in its display
    /// form, when it is proven someone else's (`assetLockRecipientAddress` of a
    /// Shielded lock). Drives the Shielded route and the details' To row.
    var shieldedRecipientAddress: String? {
        isShieldedTransfer ? assetLockRecipientAddress : nil
    }

    /// Whose the recorded recipient of this tx's asset lock is: a Shielded
    /// address, a Platform address (type 4) or an identity (type 2), resolved
    /// by `ShieldedTxLookup`; nil for a lock without a recorded recipient and
    /// for every other transaction.
    var assetLockRecipient: ShieldedTxLookup.ShieldedLockInfo.Recipient? {
        shieldedLockInfo?.recipient ?? platformFundingLockInfo?.recipient ?? identityFundingLockInfo?.recipient
    }

    /// The recorded recipient of an asset lock, in its display form, when it
    /// is proven someone else's ("Someone else" when this app's record says so
    /// and the recipient cannot be read now). Nil for an own recipient, one whose
    /// owner cannot be told now (it reads as an own lock), a lock that recorded
    /// none, and every other transaction. The one read that takes any asset
    /// lock out of its own-transfer reading: the direction, the route, the
    /// title, the recipient pill, the details' To row and the tax report.
    var assetLockRecipientAddress: String? {
        switch assetLockRecipient {
        case .external(let address)?: return address
        case .externalUnnamed?: return Self.unnamedRecipientText
        case .own?, .undecided?, nil: return nil
        }
    }

    /// The recipient of a lock this app built to pay someone else, whose address cannot be read now.
    static var unnamedRecipientText: String {
        String(localized: "Someone else", comment: "Recipient of a payment whose address cannot be read now")
    }

    /// The lock pays someone else, proven: what makes it a send in
    /// `direction` and a payment in `TaxReportGenerator.isReported`.
    var isExternalAssetLockSend: Bool { assetLockRecipientAddress != nil && !isUnsettledExternalLock }

    /// A Core payment to someone else's identity or Platform address whose lock is neither paid nor pending, as the
    /// SDK reads such a lock: RecoveredFromChain, or reported already spent whatever status its row still shows
    /// (`AssetLockRecoveryService.reading`), or a lock that records no recipient, which no resume can finish. Every reader takes it the same way: titled "Completion unknown" (the
    /// details' status of a RecoveredFromChain lock), never an own transfer (no own route, a Core debit in the direction
    /// and the sign, the Transfer Out tax default), left out of the tax report as a payment, its recipient still named
    /// in the pill and the details' To row.
    var isUnsettledExternalLock: Bool {
        guard assetLockRecipientAddress != nil,
              let lock = platformFundingLockInfo ?? identityFundingLockInfo else { return false }
        switch assetLockRecipient {
        case .externalUnnamed(true)?: return true
        case .externalUnnamed?, .external?, .own?, .undecided?, nil: break
        }
        return AssetLockRecoveryService.reading(
            statusRaw: lock.statusRaw, walletId: lock.walletId, txidWire: txHashData, vout: lock.vout) == .unsettled
    }

    static var completionUnknownText: String {
        String(localized: "Completion unknown", comment: "Status of a chain-locked asset lock whose Platform-side consumption cannot be authenticated")
    }

    /// Live info for this tx as a Core → Platform address funding (a Type-8
    /// asset lock with funding type 4). Same live-read rationale as
    /// `shieldedLockInfo`.
    var platformFundingLockInfo: ShieldedTxLookup.ShieldedLockInfo? {
        ShieldedTxLookup.shared.platformFundingInfo(forTxidHex: shieldedDisplayTxid)
    }

    private var platformFundingAmountDuffs: UInt64? { platformFundingLockInfo?.amountDuffs }

    /// True when this is the funding tx of a Core → Platform transfer.
    var isPlatformFundingTransfer: Bool { platformFundingLockInfo != nil }

    /// Live info for this tx as an identity funding asset lock (types 0…3 —
    /// registration / top-up / invitation). Same live-read rationale as
    /// `shieldedLockInfo`.
    var identityFundingLockInfo: ShieldedTxLookup.ShieldedLockInfo? {
        ShieldedTxLookup.shared.identityFundingInfo(forTxidHex: shieldedDisplayTxid)
    }

    private var identityFundingAmountDuffs: UInt64? { identityFundingLockInfo?.amountDuffs }

    /// True when this is the funding tx of an identity registration/top-up/
    /// invitation.
    var isIdentityFundingTransfer: Bool { identityFundingLockInfo != nil }

    /// Identity sibling of `isPendingShieldedTransfer` — drives the home
    /// row's "Pending" pill.
    var isPendingIdentityFunding: Bool {
        guard let status = identityFundingLockInfo?.statusRaw else { return false }
        return (1...3).contains(status)
    }

    /// A pending identity or Platform-address funding of the wallet's own
    /// balances: the home row's "Pending" pill. A pending lock paying someone
    /// else (`assetLockRecipientAddress`) shows its recipient instead.
    var isPendingOwnFunding: Bool {
        (isPendingIdentityFunding || isPendingPlatformFunding) && assetLockRecipientAddress == nil
    }

    /// The subset of pending identity fundings whose recovery lives in the
    /// Join DashPay registration flow (types 0 registration / 3 invitation —
    /// the ones `AssetLockRecoveryService` deliberately does NOT handle).
    /// Only these get the home row's "tap to finish" routing into that flow;
    /// a pending top-up (1/2) recovers from the tx detail sheet instead.
    var isPendingIdentityRegistration: Bool {
        guard isPendingIdentityFunding,
              let type = identityFundingLockInfo?.fundingTypeRaw else { return false }
        return type == 0 || type == 3
    }

    /// True when this incoming tx is the L1 payout of a Shielded → Core
    /// withdrawal the app performed — matched by destination address via
    /// `ShieldedWithdrawalStore` (the SDK's opaque withdraw call returns no
    /// txid, so the app tags the receive address it handed the withdraw).
    /// Drives the "Shielded received" home filter category.
    var isShieldedWithdrawalReceipt: Bool {
        direction == .received
            && snapshot.outputAddresses.contains { ShieldedWithdrawalStore.shared.contains($0) }
    }

    /// An asset unlock: the transaction in which Platform pays a withdrawal out
    /// on Core. A row whose kind is not known is none.
    var isAssetUnlock: Bool {
        TransactionTypeKind(rawValue: snapshot.typeKind) == .assetUnlock
    }

    /// True when this incoming tx is the L1 payout of a withdrawal from the
    /// wallet's identity that an app asked for (`AppSignArrivals`).
    var isIdentityWithdrawalReceipt: Bool {
        direction == .received && AppSignArrivals.isPayout(txHashData)
    }

    var outputAddresses: [String] { snapshot.outputAddresses }

    /// The balance-to-balance route of an internal transfer, driving the
    /// route-specific icon pair on the tx row (source icon + destination
    /// badge). `nil` for anything that isn't a transfer of own funds.
    ///
    /// Only Core-side legs exist as L1 transactions, so these are the only
    /// routes a tx-list row can represent; Platform ↔ Shielded transfers
    /// happen entirely on Platform and never appear in this list.
    enum InternalTransferRoute {
        /// "To Shielded" funding asset lock (Core → Shielded).
        case coreToShielded
        /// L1 payout of a shielded withdrawal (Shielded → Core).
        case shieldedToCore
        /// "To Platform" address-funding asset lock (Core → Platform).
        case coreToPlatform
        /// Identity registration / top-up / invitation asset lock.
        case coreToIdentity
        /// L1 payout of an identity withdrawal an app asked for (Identity → Core).
        case identityToCore
        /// Self-send within the transparent wallet.
        case coreToCore
    }

    var internalTransferRoute: InternalTransferRoute? {
        if isShieldedTransfer { return shieldedRecipientAddress != nil ? nil : .coreToShielded }
        if isShieldedWithdrawalReceipt { return .shieldedToCore }
        if isIdentityWithdrawalReceipt { return .identityToCore }
        // A lock paying someone else, settled or not (`isUnsettledExternalLock`), is never an own route.
        if isPlatformFundingTransfer { return assetLockRecipientAddress != nil ? nil : .coreToPlatform }
        if isIdentityFundingTransfer { return assetLockRecipientAddress != nil ? nil : .coreToIdentity }
        if direction == .moved { return .coreToCore }
        return nil
    }

    /// True when the shielded transfer is still pending / stuck — its asset
    /// lock is broadcast/IS-locked/CL-locked (`statusRaw` 1…3) but the shield
    /// state transition hasn't consumed it yet (4 = consumed = success). Drives
    /// the "pending" history treatment and the tap-to-recover entry point.
    var isPendingShieldedTransfer: Bool {
        guard let status = shieldedLockInfo?.statusRaw else { return false }
        return (1...3).contains(status)
    }

    /// Platform-funding sibling of `isPendingShieldedTransfer`: the type-4
    /// lock is committed but the address-funding transition hasn't consumed
    /// it. Drives the home row's "Pending" pill (no tap-to-recover surface
    /// yet — retry lives in the transfer confirm sheet).
    var isPendingPlatformFunding: Bool {
        guard let status = platformFundingLockInfo?.statusRaw else { return false }
        return (1...3).contains(status)
    }

    /// Outpoint (wire-order txid + vout) of this transfer's shielded asset
    /// lock, for a recovery resume. `txHashData` is already wire order, so it
    /// is returned verbatim (the display↔wire reversal only happens when
    /// keying `ShieldedTxLookup`). `nil` for non-shielded-transfer txs.
    var shieldedOutPoint: (txidWire: Data, vout: UInt32)? {
        guard let info = shieldedLockInfo else { return nil }
        return (txHashData, info.vout)
    }

    /// The Max drain that built this transfer's shielded asset lock, if one
    /// did; see `ShieldedAssetLocksInFlight`.
    var shieldedDrainOperation: UUID? {
        shieldedLockInfo?.drainOperation
    }

    /// Whether a running transfer, or the Max drain that built it while it
    /// holds its claim, is consuming this transfer's shielded asset lock.
    /// Reads the lock's snapshot once.
    func isShieldedLockInFlight(in registry: ShieldedAssetLocksInFlight) -> Bool {
        guard let info = shieldedLockInfo else { return false }
        return registry.contains(.init(txidWire: txHashData, vout: info.vout), drainOperation: info.drainOperation)
    }

    private lazy var _dashAmount: UInt64 = {
        // A "to Shielded" / "to Platform" transfer's L1 funding tx is an
        // asset lock; surface the real locked amount the SDK recorded
        // instead of the 0 the generic logic below derives for a
        // self-directed move.
        if let locked = shieldedTransferAmountDuffs ?? platformFundingAmountDuffs ?? identityFundingAmountDuffs { return locked }
        guard let netAmount = snapshot.netAmount else { return 0 }
        switch direction {
        case .received:
            return UInt64(clamping: netAmount)
        case .sent:
            // Gross amount paid to external recipients. For an
            // external send `netAmount = -(amount + fee)`, so the
            // user-visible amount = `-netAmount - fee`. abs(netAmount)
            // (the previous fallback) double-counted the fee and
            // collapsed self-sends to a fee-sized number on screen.
            let fee = snapshot.fee ?? 0
            return netAmount < 0 && netAmount.magnitude > fee ? netAmount.magnitude - fee : 0
        case .moved:
            return 0
        case .notAccountFunds:
            return 0
        }
    }()

    /// Prefer the live shielded amount (computed from `ShieldedTxLookup`) over
    /// the lazily-cached generic `_dashAmount`, so a row that became a shielded
    /// transfer after its first render still shows the locked amount — matching
    /// the now-live `stateTitle` / `isPendingShieldedTransfer`. A DashPay
    /// contact payment likewise shows the recorded payment amount (the
    /// net-change view reads the wrong number for those — see `dashPayPayment`).
    var dashAmount: UInt64 {
        dashPayPayment?.amountDuffs
            ?? shieldedTransferAmountDuffs
            ?? platformFundingAmountDuffs
            ?? identityFundingAmountDuffs
            ?? movedAmountDuffs
            ?? _dashAmount
    }

    /// The amount an UNTRACKED asset lock moved out of the transparent
    /// UTXO set — the net-change model derives 0 for it (the credit
    /// outputs live in the lock payload, not in the wallet's TXOs, so
    /// everything visible is self change), which read as "0 DASH" on
    /// the history row. The locked amount is exactly what left the
    /// regular outputs: Σ(owned inputs) − Σ(owned outputs) − fee.
    /// (Tracked funding locks — shielded / platform / identity — were
    /// already overridden with their recorded amounts above.)
    ///
    /// Deliberately NOT applied to plain `.moved` self-sends: their
    /// destination-vs-change split is not derivable from the owned
    /// totals (change is owned too — reconstructing from owned outputs
    /// showed a 1.2 DASH lock as its ~825 DASH change), so they keep
    /// the honest net-change 0. CoinJoin mixing rows likewise keep
    /// their net semantics.
    private var movedAmountDuffs: UInt64? {
        guard direction == .moved, !isCoinJoinMixing, _dashAmount == 0,
              TransactionTypeKind(rawValue: snapshot.typeKind) == .assetLock,
              snapshot.ownedInputAmount > 0 else { return nil }
        let (nonLock, overflow) = snapshot.ownedOutputAmount
            .addingReportingOverflow(snapshot.fee ?? 0)
        guard !overflow, snapshot.ownedInputAmount > nonLock else { return nil }
        return snapshot.ownedInputAmount - nonLock
    }
    var signedDashAmount: Int64 {
        if dashAmount == UInt64.max {
            return Int64.max
        }

        return direction == .sent ? -Int64(dashAmount) : Int64(dashAmount)
    }

    /// Legacy Watch payload semantics for internal moves: DashSync displayed
    /// the account-owned amount sent, while the phone's net-change model
    /// deliberately renders a plain move as zero. Prefer the wallet-scoped
    /// input total; if the input relationship has not reconciled yet, owned
    /// outputs plus fee reconstruct the same self-send gross amount.
    var appleWatchSignedAmount: Int64 {
        guard direction == .moved, dashAmount == 0 else {
            return signedDashAmount
        }

        let movedAmount: UInt64
        if snapshot.ownedInputAmount > 0 {
            movedAmount = snapshot.ownedInputAmount
        } else {
            let (fallback, overflow) = snapshot.ownedOutputAmount
                .addingReportingOverflow(snapshot.fee ?? 0)
            movedAmount = overflow ? UInt64.max : fallback
        }
        return Int64(clamping: movedAmount)
    }

    /// Synthetic rows and independently recorded transfers already have an amount.
    var isAwaitingAccounting: Bool {
        snapshot.netAmount == nil && dashPayPayment == nil && shieldedTransferAmountDuffs == nil
            && platformFundingAmountDuffs == nil && identityFundingAmountDuffs == nil
    }

    var fiatAmount: String {
        if let fixedFiatAmount {
            return fixedFiatAmount
        }
        if isAwaitingAccounting { return String(localized: "Not available", comment: "") }
        // The shielded / DashPay-payment amount is read live (see
        // `dashAmount`), so compute its fiat live too; other rows keep the
        // lazily-cached value.
        if dashPayPayment != nil || shieldedTransferAmountDuffs != nil || platformFundingAmountDuffs != nil || identityFundingAmountDuffs != nil {
            return userInfo?.fiatAmountString(from: dashAmount) ?? String(localized: "Not available",
                comment: "Shown instead of an amount, usually its value in local currency, when it cannot be calculated (e.g. no exchange rate). Adjective phrase.")
        }
        return storedFiatAmount
    }

    /// `fiatAmount` from metadata the caller read itself, off the main
    /// thread, so showing it needs no database read here.
    func fiatAmount(using metadata: TransactionMetadata?) -> String {
        if isAwaitingAccounting {
            return String(localized: "Not available",
                comment: "Shown instead of an amount, usually its value in local currency, when it cannot be calculated (e.g. no exchange rate). Adjective phrase.")
        }
        let isReadLive = dashPayPayment != nil || shieldedTransferAmountDuffs != nil || platformFundingAmountDuffs != nil || identityFundingAmountDuffs != nil
        let amount = isReadLive ? dashAmount : _dashAmount
        return metadata?.fiatAmountString(from: amount) ?? String(localized: "Not available",
            comment: "Shown instead of an amount, usually its value in local currency, when it cannot be calculated (e.g. no exchange rate). Adjective phrase.")
    }

    var iconName: String {
        state == .invalid ? "tx.invalid.icon" : direction.iconName
    }

    private lazy var storedFiatAmount = userInfo?.fiatAmountString(from: _dashAmount) ?? String(localized: "Not available",
        comment: "Shown instead of an amount, usually its value in local currency, when it cannot be calculated (e.g. no exchange rate). Adjective phrase.");

    lazy var userInfo: TransactionMetadata? = TransactionMetadataDAOImpl.shared.get(by: txHashData)

    var transactionType: `Type` { _transactionType }
    private lazy var _transactionType: `Type` = {
        switch TransactionTypeKind(rawValue: snapshot.typeKind) {
        case .coinbase: return .reward
        case .providerRegistration: return .masternodeRegistration
        case .providerUpdateRegistrar, .providerUpdateService: return .masternodeUpdate
        case .providerUpdateRevocation: return .masternodeRevoke
        // assetLock/assetUnlock: a shielded transfer's label comes live
        // from ShieldedTxLookup (stateTitle checks it before this type
        // switch); other locks keep the classic label rather than guess
        // identity registration. TODO(dashpay-e2e): map identity-funding
        // locks to .blockchainIdentityRegistration once the DashPay
        // migration models them.
        case .assetLock, .assetUnlock: return .classic
        // standard / coinJoin (mixing rows label via isCoinJoinMixing) /
        // ignored / nil (0xFF pre-feature sentinel or future variants).
        case .standard, .coinJoin, .ignored, .none: return .classic
        }
    }()

    var state: State! { _state }
    private lazy var _state: State! = {
        // PersistentTransaction.context: 0=mempool, 1=instantSend,
        // 2=inBlock, 3=chainLocked. Anything past mempool counts as
        // "ok" — instant-send is a strong-enough confirmation for
        // home-screen UX (matches the legacy DSTransaction codepath
        // which exited `.processing` once `instantSendReceived` flipped).
        if snapshot.context == 0 { return .processing }
        // Coinbase rewards are unspendable until COINBASE_MATURITY blocks sit
        // on top of the minting block; surface that window as `.locked`
        // (mirrors the legacy DSTransaction.getBlocksToMaturity rule).
        if isCoinbaseTransaction, isCoinbaseRewardLocked { return .locked }
        return .ok
    }()

    /// Coinbase maturity in blocks — a coinbase output becomes spendable only
    /// once this many blocks sit on top of the one that minted it (network rule).
    private static let coinbaseMaturity: UInt32 = 100

    /// A confirmed coinbase reward that hasn't reached maturity yet. False when
    /// the block height or chain tip is unknown, so an unresolved state never
    /// gets stuck showing "Locked"; recomputed each time the home feed rebuilds
    /// its `Transaction` wrappers, so it clears once the reward matures.
    private var isCoinbaseRewardLocked: Bool {
        let height = snapshot.blockHeight
        guard height > 0 else { return false }
        let tip = SwiftDashSDKSPVCoordinator.shared.tipHeight
        guard tip >= height else { return false }
        return (tip - height) < Self.coinbaseMaturity
    }

    /// Display-order txid hex from wire-order bytes (block explorers, copy-to-
    /// pasteboard convention). The wire-order `Data` itself stays the
    /// storage/metadata key — only the human-facing hex string is byte-reversed.
    /// Internal: also the log/UI formatter for the wire-order txids the send
    /// boundary returns (WalletSendService/SendCoinsService).
    static func displayHex(_ wireTxid: Data) -> String {
        wireTxid.reversed().map { String(format: "%02x", $0) }.joined()
    }

    private lazy var _shortDateString: String =
        DWDateFormatter.sharedInstance.shortStringFromDate(date)

    var date: Date

    /// When the wallet's store first held the transaction (the row's `createdAt`); nil
    /// for a transaction with no row. Unlike `date` it does not move when the transaction
    /// is mined. A row written anew — the wallet restored, the transaction dropped and
    /// seen again — carries the time of that instead.
    let firstStored: Date?
    /// Fiat text fixed at construction, read before any lookup: only the
    /// onboarding demo's synthetic rows carry one.
    private let fixedFiatAmount: String?

    var shortDateString: String {
        _shortDateString
    }

    private lazy var _shortTimeString: String =
        DWDateFormatter.sharedInstance.timeOnly(from: date)

    var shortTimeString: String {
        _shortTimeString
    }

    var stateTitle: String {
        // A payment to someone else that is neither paid nor pending says so, never Sent or Sending.
        if isUnsettledExternalLock { return Self.completionUnknownText }
        // Identity funding locks name their purpose — they buy identity
        // credits rather than moving between the wallet's balances.
        // A top-up of someone else's identity is a payment, not a purchase of
        // the wallet's own credits.
        if let identityType = identityFundingLockInfo?.fundingTypeRaw, !isExternalAssetLockSend {
            switch identityType {
            case 0:
                return String(localized: "Identity registration", comment: "Asset lock funding a DashPay identity registration")
            case 3:
                return String(localized: "Invitation",
                    comment: "Transaction list and details: name of a transaction that funds a DashPay invitation (an invite for a new user). A noun.")
            default:
                if AppSignCoreTopUps.shared.contains(txHashData, walletIdHex: WalletEnvironment.activeWalletIdHex as String? ?? "") {
                    return String(localized: "Internal Transfer", comment: "Transaction within the wallet, transfer of own funds")
                }
                return String(localized: "Identity top-up", comment: "Asset lock topping up a DashPay identity's credits")
            }
        }
        // A DashPay contact payment names the counterparty — the owner-set
        // alias when one exists, else their profile display name (their
        // name then moves to the gray details line). No cached
        // name at all falls through to the generic Sent/Received (the
        // overlaid `direction` already points the right way).
        if let payment = dashPayPayment, let name = payment.titleName {
            return payment.isOutgoing
                ? String(localized: "Sent to \(name)",
                    comment: "Home › transaction list and details: title of a DashPay payment the user sent to a contact. %@ = the contact's name.")
                : String(localized: "Received from \(name)",
                    comment: "Home › transaction list and details: title of a DashPay payment the user received from a contact. %@ = the contact's name.")
        }
        // Every balance-to-balance transfer reads "Internal Transfer"; the
        // route is carried visually (source icon → destination badge), by
        // the home row's route pill, and by the detail sheet's From/To rows.
        // Covers the asset-lock fundings (which the generic .moved logic
        // would also label "Internal Transfer", but with a 0 amount) and the
        // Shielded → Transparent payout (which would read "Received").
        // A lock paying someone else's Shielded or Platform address or
        // identity, proven: Core confirms the lock before Platform credits the
        // recipient, so "Sent" waits for the lock to be complete. An undecided
        // owner reads as an own lock.
        switch assetLockRecipient {
        case .external?, .externalUnnamed?:
            // The one terminal predicate: consumed, or a proven Max drain (DrainCompleted).
            let lock = shieldedLockInfo ?? platformFundingLockInfo ?? identityFundingLockInfo
            return lock.flatMap { AssetLockStatus(rawValue: $0.statusRaw) }?.isComplete == true
                ? String(localized: "Sent", comment: "")
                : String(localized: "Sending", comment: "")
        case .own?, .undecided?, nil:
            break
        }
        if let route = internalTransferRoute, route != .coreToCore {
            return String(localized: "Internal Transfer", comment: "Transaction within the wallet, transfer of own funds")
        }
        switch transactionType {
        case .classic:
            if isAwaitingAccounting { return String(localized: "Amount unavailable", comment: "Transaction details: shown instead of the amount until the wallet has read the transaction's direction.") }
            switch direction {
            case .sent:
                if state == .processing {
                    return String(localized: "Sending",
                        comment: "Home › transaction list and details: title of an outgoing transaction that is still being sent. Adjective: in progress, not yet sent.")
                } else if state == .invalid {
                    return String(localized: "Invalid", comment: "Transaction list and Apple Watch: status of a transaction the network rejected. Adjective.")
                } else {
                    return String(localized: "Sent", comment: "Transaction list, filters and Apple Watch: type of a transaction that sent Dash from this wallet. Past participle.")
                }
            case .received, .notAccountFunds:
                return String(localized: "Received",
                    comment: "Home › transaction list and details: title of an incoming transaction. Adjective, past tense: money that was received.")
            case .moved:
                return String(localized: "Internal Transfer", comment:"Transaction within the wallet, transfer of own funds");
            }
        case .reward:
            return String(localized: "Mining Reward", comment: "Transaction type: coinbase/masternode mining reward")
        case .masternodeRegistration:
            return String(localized: "Masternode Registration",
                comment: "Home › transaction list and details: title of a special transaction that registers a masternode on the network.")
        case .masternodeUpdate:
            return String(localized: "Masternode Update", comment: "Home › transaction list and details: title of a special transaction that updates a masternode's registration.")
        case .masternodeRevoke:
            return String(localized: "Masternode Revocation",
                comment: "Home › transaction list and details: title of a special transaction that revokes (ends) a masternode's registration.")
        case .blockchainIdentityRegistration:
            return String(localized: "DashPay Upgrade Fee",
                comment: "Home › transaction list and details: title of the transaction that paid for upgrading the wallet to DashPay (creating its DashPay identity).")
        }
    }

    init(persistentTransaction p: PersistentTransaction, walletId: Data) {
        // Freeze every UI-read field now, on the thread where `p`'s model
        // context is alive. After this the wrapper never dereferences `p`
        // again, so it stays valid after a ModelContext reset (see SDKSnapshot).
        self.snapshot = SDKSnapshot(p, walletId: walletId)
        // PersistentTransaction.blockTimestamp is 0 until mined; firstSeen
        // is set when the tx is first observed (mempool entry). Use it as
        // the mempool fallback so the home screen doesn't group these
        // into a 1970 section. Re-evaluates on relaunch — acceptable for
        // typical mainnet confirmation latency.
        let ts: UInt64 = p.blockTimestamp == 0 ? p.firstSeen : UInt64(p.blockTimestamp)
        self.date = ts == 0
            ? Date()
            : Date(timeIntervalSince1970: TimeInterval(ts))
        self.firstStored = p.createdAt
        self.fixedFiatAmount = nil
    }

    /// Synthetic wrapper for a transaction that has no persisted row: the
    /// onboarding demo list and the post-send success screen's fallback while
    /// the Rust persister hasn't written the row yet. Display-only — never
    /// stored, never fed back into persistence.
    ///
    /// - Parameters:
    ///   - txid: wire-order txid (same byte order as `txHashData`).
    ///   - directionRaw: FFI direction encoding (0=incoming, 1=outgoing,
    ///     2=internal, 3=coinjoin).
    ///   - contextRaw: 0=mempool, 1=instantSend, 2=inBlock, 3=chainLocked.
    ///   - outputAddresses: the wallet's own addresses it pays.
    ///   - typeKind: a `TransactionTypeKind` raw value; 0xFF = not known.
    ///   - fixedFiatAmount: the fiat text to show instead of looking one
    ///     up — for the onboarding demo, which has no rates or metadata.
    init(syntheticTxid txid: Data, directionRaw: UInt32, netAmount: Int64,
         fee: UInt64?, contextRaw: UInt32, date: Date,
         externalSentAddresses: [String] = [], outputAddresses: [String] = [],
         typeKind: UInt8 = TransactionTypeKind.standard.rawValue,
         fixedFiatAmount: String? = nil) {
        self.fixedFiatAmount = fixedFiatAmount
        self.snapshot = SDKSnapshot(
            syntheticTxid: txid,
            direction: directionRaw,
            netAmount: netAmount,
            fee: fee,
            context: contextRaw,
            externalSentAddresses: externalSentAddresses,
            outputAddresses: outputAddresses,
            typeKind: typeKind)
        self.date = date
        self.firstStored = nil
    }
}

extension Transaction {
    var feeUsed: UInt64 { snapshot.fee ?? 0 }

    var dashAmountTintColor: UIColor {
        direction.dashAmountTintColor
    }

    var txHashHexString: String { Self.displayHex(snapshot.txid) }

    var txHashData: Data { snapshot.txid }

    /// True for any masternode special transaction: provider registration
    /// (proRegTx), update registrar/service, or revocation. Drives the
    /// "Masternode" home filter category.
    var isMasternodeTransaction: Bool {
        switch transactionType {
        case .masternodeRegistration, .masternodeUpdate, .masternodeRevoke:
            return true
        default:
            return false
        }
    }

    var isCoinbaseTransaction: Bool {
        TransactionTypeKind(rawValue: snapshot.typeKind) == .coinbase
    }
}

extension Transaction: Hashable {
    // MARK: - Equatable
    static func == (lhs: Transaction, rhs: Transaction) -> Bool {
        return lhs.txHashData == rhs.txHashData
    }

    // MARK: - Hashable
    func hash(into hasher: inout Hasher) {
        hasher.combine(dashAmount)
        hasher.combine(direction)
        hasher.combine(transactionType)
        hasher.combine(date)
    }
}
