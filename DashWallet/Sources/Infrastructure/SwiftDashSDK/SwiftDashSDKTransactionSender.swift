//
//  SwiftDashSDKTransactionSender.swift
//  DashWallet
//
//  Adapter around the SwiftDashSDK Core send path. Standard sends are a real
//  two-step: `buildAndSign` builds + signs via the core `CoreTransactionBuilder`
//  (addOutput → finalizeAtomic) and returns the held `FinalizedCoreTransaction`;
//  nothing is broadcast until the explicit `broadcast(_:)` call — made when the
//  user confirms on the payment sheet, or immediately after build for
//  programmatic sends. The atomic finalize selects AND reserves the funding
//  UTXOs in one native operation (no funding/signing race with a concurrent
//  build), so discarding a built-but-unconfirmed transaction is still safe:
//  releasing the handle abandons it Rust-side and returns the reserved inputs
//  to spendable. The build runs without a PIN prompt: `WalletSendService`
//  asks for the PIN after the build, for the whole debit, before the
//  broadcast (the confirmation's Send, or right after the build for
//  programmatic sends).
//
//  The CoinJoin-sweep path below broadcasts inline — a post-auth
//  programmatic flow with no confirmation UI.
//
//  This file intentionally does NOT import DashSync.
//

import CommonCrypto
import Foundation
import SwiftDashSDK

@objc(DWSwiftDashSDKTransactionSender)
final class SwiftDashSDKTransactionSender: NSObject {

    // MARK: - Logging

    private static let logger = AppLogger(category: "swift-sdk-migration.transaction-sender")

    // MARK: - CoinJoin sweep constants (documented mirrors; core is the backstop)

    /// Max inputs per sweep transaction. 500 matches key-wallet's
    /// `MAX_STANDARD_TX_INPUTS`, which the builder hard-rejects if exceeded — so
    /// this cap is a proactive split, and a drifted value still fails safe (an
    /// error) rather than mis-signing.
    static let maxInputsPerSweep = 500
    /// The Core fee rate, in duffs per kB, that the SDK's builders start at.
    /// Every fee the app estimates, reserves or sets is priced at it.
    static var feeRateSatPerKb: UInt64 { CoreTransactionBuilder.defaultFeeRateSatPerKb }

    /// The fee of a transaction of `bytes` bytes at `feeRateSatPerKb`, priced
    /// by the SDK as its builder prices it.
    static func fee(forBytes bytes: UInt64) -> UInt64 {
        CoreTransactionBuilder.defaultFee(forSizeBytes: bytes)
    }
    /// `AccountBalance.typeTag` discriminant for CoinJoin (matches
    /// `SwiftDashSDKCoinJoinBalanceReader`).
    private static let coinJoinTypeTag: UInt8 = 1
    /// Only CoinJoin account 0 is created and swept (matches the balance reader).
    private static let coinJoinAccountIndex: UInt32 = 0
    /// MAYACHAIN memo standardness limit for OP_RETURN payloads.
    private static let maxSwapMemoBytes = 80

    // MARK: - Selected-input send constants

    /// `AccountBalance.typeTag` discriminant for the Standard account family.
    private static let bip44TypeTag: UInt8 = 0
    /// `AccountBalance.standardTag` discriminant for BIP44 within Standard.
    private static let bip44StandardTag: UInt8 = 0
    /// `StandardAccountTypeTagFFI.Bip32` — the other half of the Standard
    /// family that `.allSpendable` pools.
    private static let bip32StandardTag: UInt8 = 1
    /// `AccountTypeTagFFI.DashpayReceivingFunds`. Its sibling tag 13
    /// (`DashpayExternalAccount`) is a contact's watch-only coins and is NOT
    /// pooled — the local seed cannot sign them.
    private static let dashpayReceivingTypeTag: UInt8 = 12
    /// The primary BIP44 account, the one Core sends fund from.
    private static let bip44AccountIndex: UInt32 = 0

    // MARK: - Build & Sign

    /// Build and sign a transaction that sends `amount` duffs to `address` via
    /// the core `CoreTransactionBuilder`. Nothing is broadcast — pass the
    /// returned `FinalizedCoreTransaction` to `broadcast(_:)` once the send is
    /// confirmed; discarding it abandons the build and releases its reserved
    /// inputs.
    ///
    /// - Parameters:
    ///   - address: Destination Dash address (Base58Check).
    ///   - amount: Amount to send in duffs (1 DASH = 100_000_000 duffs).
    /// - Returns: Tuple of (the finalized transaction handle — exposes the
    ///   serialized bytes via `serializedData()` and the exact FFI fee in
    ///   `.fee`, 32-byte display-order txHash, the wallet and network it was
    ///   signed with, for `broadcast(_:signedBy:)`).
    static func buildAndSign(address: String, amount: UInt64) throws -> (tx: FinalizedCoreTransaction, txHash: Data, signer: SendSigner) {
        try buildAndSign(recipients: [(address: address, amountDuffs: amount)])
    }

    /// Multi-recipient variant — used by the app-side BIP70 send, where a merchant request may
    /// carry several outputs. Build + sign via the same `CoreTransactionBuilder`
    /// path as the single-recipient variant; broadcast is deferred to `broadcast(_:)`.
    static func buildAndSign(recipients: [(address: String, amountDuffs: UInt64)]) throws -> (tx: FinalizedCoreTransaction, txHash: Data, signer: SendSigner) {
        logger.info("💸 TXSEND :: building+signing \(recipients.count, privacy: .public) recipient(s) via PlatformWalletManager.coreWallet")

        let build = { @MainActor () throws -> (tx: FinalizedCoreTransaction, signer: SendSigner) in
            guard let wallet = SwiftDashSDKHost.shared.wallet,
                  let network = SwiftDashSDKHost.shared.runningNetwork else {
                throw SendError.walletNotReady("PlatformWalletManager wallet is not available")
            }
            // Build + sign a standard payment via the core
            // TransactionBuilder. `finalizeAtomic` selects + reserves the
            // inputs and routes change to the account's next internal address
            // in one native operation (single tx — normal sends don't need
            // chunking).
            let builder = try CoreTransactionBuilder(network: network)
            for recipient in recipients {
                try builder.addOutput(address: recipient.address, amountDuffs: recipient.amountDuffs)
            }
            // `.allSpendable` pools BIP44 + BIP32 + every DashPay
            // contact-receiving account — the same set the home balance
            // already totals, so a send can spend everything the user is
            // shown. CoinJoin is excluded by construction (spending mixed
            // outputs beside transparent ones would undo the mixing), as are
            // a contact's watch-only external coins. Change returns to BIP44,
            // the first pooled source.
            let tx = try builder.finalizeAtomic(wallet: wallet, accountType: .allSpendable)
            return (tx, SendSigner(wallet: wallet, network: network))
        }

        let built: (tx: FinalizedCoreTransaction, signer: SendSigner)
        if Thread.isMainThread {
            built = try MainActor.assumeIsolated { try build() }
        } else {
            var captured: Result<(tx: FinalizedCoreTransaction, signer: SendSigner), Error> =
                .failure(SendError.walletNotReady("uninitialized result"))
            DispatchQueue.main.sync {
                captured = Result { try MainActor.assumeIsolated { try build() } }
            }
            built = try captured.get()
        }
        let tx = built.tx

        let txData = try tx.serializedData()
        let txHash = computeTxHash(from: txData)
        logger.info("💸 TXSEND :: built+signed — txHash=\(txHash.map { String(format: "%02x", $0) }.joined(), privacy: .public) fee=\(tx.fee, privacy: .public) duffs size=\(txData.count, privacy: .public) bytes")
        return (tx, txHash, built.signer)
    }

    /// Build + sign a MAYACHAIN-style swap deposit: vault payment at VOUT0, a zero-value
    /// OP_RETURN memo at VOUT1, and change returned to VIN0 when change exists.
    /// Nothing is broadcast — pass the result to `broadcast(_:)`.
    static func buildAndSignSwapDeposit(
        vaultAddress: String,
        amountDuffs: UInt64,
        memo: String
    ) throws -> (tx: FinalizedCoreTransaction, txHash: Data, signer: SendSigner) {
        let memoData = Data(memo.utf8)
        guard memoData.count <= Self.maxSwapMemoBytes else {
            throw SendError.invalidSwapMemo("Swap memo is too long. Please refresh and try again.")
        }

        logger.info("💸 TXSEND :: building+signing MAYA swap deposit via PlatformWalletManager.coreWallet")

        let build = { @MainActor () throws -> (tx: FinalizedCoreTransaction, network: Network, signer: SendSigner) in
            guard let wallet = SwiftDashSDKHost.shared.wallet,
                  let network = SwiftDashSDKHost.shared.runningNetwork else {
                throw SendError.walletNotReady("PlatformWalletManager wallet is not available")
            }

            let builder = try CoreTransactionBuilder(network: network)
            try builder.addOutput(address: vaultAddress, amountDuffs: amountDuffs)
            try builder.addOpReturn(memoData)
            try builder.preserveOutputOrder()
            try builder.changeToFirstInput()
            // Same pooled funding as a plain send — see `buildAndSign`.
            // `changeToFirstInput` stays correct under pooling: it routes to
            // whichever input BIP-69 puts at VIN0, whatever account it came
            // from, and the builder sizes the change output for the largest
            // eligible routing script.
            let tx = try builder.finalizeAtomic(wallet: wallet, accountType: .allSpendable)
            return (tx, network, SendSigner(wallet: wallet, network: network))
        }

        let built: (tx: FinalizedCoreTransaction, network: Network, signer: SendSigner)
        if Thread.isMainThread {
            built = try MainActor.assumeIsolated { try build() }
        } else {
            var captured: Result<(tx: FinalizedCoreTransaction, network: Network, signer: SendSigner), Error> =
                .failure(SendError.walletNotReady("uninitialized result"))
            DispatchQueue.main.sync {
                captured = Result { try MainActor.assumeIsolated { try build() } }
            }
            built = try captured.get()
        }

        let txData = try built.tx.serializedData()
        try assertSwapDepositShape(
            txData: txData,
            feeDuffs: built.tx.fee,
            network: built.network,
            vaultAddress: vaultAddress,
            amountDuffs: amountDuffs,
            memoData: memoData
        )

        let txHash = computeTxHash(from: txData)
        logger.info("💸 TXSEND :: built+signed MAYA swap deposit — txHash=\(txHash.map { String(format: "%02x", $0) }.joined(), privacy: .public) fee=\(built.tx.fee, privacy: .public) duffs size=\(txData.count, privacy: .public) bytes")
        return (built.tx, txHash, built.signer)
    }

    // MARK: - CoinJoin Sweep

    /// Outcome of a chunked sweep (the CoinJoin sweep, or the Core
    /// consolidation that shares its chunk loop).
    ///
    /// Each chunk is an independent transaction, so a sweep can end up partly
    /// done: some chunks broadcast while another fails to build, sign or
    /// broadcast. The txids alone cannot express that — a caller that only sees
    /// a non-empty array reports "your mixed coins were moved" while the failed
    /// chunks are still sitting in the CoinJoin account. So the failure travels
    /// with them, and the caller records the accepted transactions *and* still
    /// surfaces the partial state.
    struct SweepOutcome {
        /// Wire-order txids of the chunks that broadcast, in chunk order
        /// (matches `Transaction.txHashData`). The CoinJoin sweep records them
        /// in `CoinJoinWithdrawalStore`; the Core consolidation never does.
        let txids: [Data]
        /// How many chunks were not accepted, including the unknown ones.
        let failedChunkCount: Int
        /// The first failed chunk's error, preferring one that was not unknown
        /// (it says why coins are left); nil when every chunk broadcast.
        let firstFailure: Error?
        /// Wire-order txids of the chunks whose broadcast ended
        /// `transactionStatusUnknown`: they may have reached peers.
        let unknownTxids: [Data]

        /// Some chunks broadcast and some did not. A rejected chunk's coins
        /// remain in the CoinJoin account; an unknown chunk's were applied to
        /// the wallet before the broadcast waited for peers (see
        /// `WalletSendService.coinJoinSweepFailure`).
        var isPartial: Bool { !txids.isEmpty && failedChunkCount > 0 }
    }

    typealias CoinJoinSweepOutcome = SweepOutcome

    /// Thrown by `sweepCoinJoin` when no chunk was accepted and at least one
    /// ended `transactionStatusUnknown`; carries every such chunk's txid.
    struct CoinJoinSweepUnknownError: LocalizedError {
        /// Wire-order txids of the chunks whose outcome is unknown.
        let unknownTxids: [Data]
        /// The first unknown chunk's error.
        let underlying: Error
        /// Every chunk that was not accepted, unknown or not.
        let failedChunkCount: Int
        /// The first failed chunk's error that was not unknown, if any.
        let otherFailure: Error?

        var errorDescription: String? { underlying.localizedDescription }
    }

    /// Sweep the entire CoinJoin-account balance to `address` (the user's own
    /// BIP44 receive address), fully emptying the CoinJoin account across one or
    /// more transactions.
    ///
    /// Orchestrated app-side over the core `CoreTransactionBuilder`: enumerate the
    /// CoinJoin account's UTXOs, split them into balanced ≤500-input chunks, and
    /// drain each chunk with `SelectionStrategy.all` (core computes
    /// output = Σinputs − fee with no change; `finalizeAtomic` resolves both the
    /// external `/0/` and internal `/1/` signing paths), then broadcast. A heavy
    /// mixer therefore produces several transactions.
    ///
    /// Used by the post-migration "move your mixed coins" flow: CoinJoin is no
    /// longer supported, so we move the user's mixed coins into their normal
    /// spendable balance.
    ///
    /// - Parameters:
    ///   - address: Destination Dash address (the user's own BIP44 receive
    ///     address, resolved via `SwiftDashSDKReceiveAddressReader`, or a fresh
    ///     CoinJoin address for the Shielded consolidation).
    ///   - binding: When set, the sweep refuses to run unless this is still the
    ///     active wallet and network.
    ///   - outpoints: When set, only these UTXOs are spent (the ones still
    ///     unspent), and fewer than two of them are not swept: one input
    ///     would only pay a fee. The Shielded consolidation passes the final
    ///     ones it planned from: an unconfirmed input that never locks would
    ///     leave every coin swept with it behind a transaction that cannot
    ///     confirm.
    /// - Returns: A `CoinJoinSweepOutcome` carrying the broadcast chunks' txids
    ///   and any chunk failure. Throws only when nothing broadcast at all.
    static func sweepCoinJoin(
        to address: String, expecting binding: CoinJoinWalletBinding? = nil,
        outpoints: Set<CoinJoinOutpoint>? = nil
    ) throws -> CoinJoinSweepOutcome {
        try sweepCoinJoin(to: address, expecting: binding, outpoints: outpoints, exactly: false)
    }

    /// Moves exactly the coins `quote` priced to `address`. Throws
    /// `coinJoinMoveQuoteStale`, before anything is built, when any of them is
    /// no longer spendable: the user saw figures for a different set.
    static func sweepCoinJoin(to address: String, quote: CoinJoinMoveQuote) throws -> CoinJoinSweepOutcome {
        try sweepCoinJoin(to: address, expecting: quote.binding, outpoints: quote.outpoints, exactly: true)
    }

    private static func sweepCoinJoin(
        to address: String, expecting binding: CoinJoinWalletBinding?,
        outpoints: Set<CoinJoinOutpoint>?, exactly: Bool
    ) throws -> CoinJoinSweepOutcome {
        logger.info("💸 TXSEND :: sweeping CoinJoin account → spendable balance")

        let plan = { @MainActor () throws -> SweepPlan? in
            let host = SwiftDashSDKHost.shared
            guard let wallet = host.wallet, let manager = host.manager,
                  let network = host.runningNetwork else {
                throw SendError.walletNotReady("PlatformWalletManager wallet is not available")
            }
            if let binding, binding != CoinJoinWalletBinding.current() {
                throw SendError.walletNotReady("the active wallet changed")
            }
            let core = try wallet.coreWallet()
            let utxos = Self.sweepUtxos(
                manager: manager, walletId: wallet.walletId, restrictedTo: outpoints, exactly: exactly)
            if exactly, utxos.count != outpoints?.count {
                throw SendError.coinJoinMoveQuoteStale
            }
            guard !utxos.isEmpty else { return nil }
            // In the same main-actor step as the binding check.
            try Self.admitCoreBroadcast()
            return SweepPlan(utxos: utxos, wallet: wallet, core: core, network: network)
        }

        guard let sweep = try onMain(plan) else {
            return SweepOutcome(txids: [], failedChunkCount: 0, firstFailure: nil, unknownTxids: [])
        }
        defer { endCoreBroadcast() }
        let outcome = try Self.sweepChunks(
            sweep, accountType: .coinJoin, accountIndex: Self.coinJoinAccountIndex,
            to: address, label: "coinjoin sweep")
        logSweepBroadcast(outcome, label: "coinjoin sweep")
        return outcome
    }

    /// Spend `utxos` of one account to `address` in balanced ≤500-input
    /// chunks, one transaction each, and broadcast them.
    ///
    /// `useOnlyAddedInputs` is what makes the chunk the transaction's input
    /// set — the finalizer otherwise funds from the whole account regardless
    /// of what was seeded. `SelectionStrategy.all` makes core compute
    /// output = Σinputs − fee with no change (the addOutput amount is
    /// ignored); `finalizeAtomic` resolves dual-chain `/0/`+`/1/` signing.
    /// Partial-failure tolerant: keep the txs that broadcast, log the rest,
    /// and throw only if none was accepted (`CoinJoinSweepUnknownError` when
    /// one may still land). A mixed outcome is reported through
    /// `SweepOutcome`, not swallowed.
    ///
    /// Runs with the sweep admitted as a Core broadcast (`admitCoreBroadcast`), so the wallet
    /// cannot be switched under it: each chunk is built on the main actor and waits for the
    /// network on the calling thread.
    private static func sweepChunks(
        _ plan: SweepPlan,
        accountType: CoreTransactionBuilder.AccountType,
        accountIndex: UInt32,
        to address: String,
        label: String
    ) throws -> SweepOutcome {
        let (utxos, wallet, core, network) = (plan.utxos, plan.wallet, plan.core, plan.network)
        var txids: [Data] = []
        var failedChunkCount = 0
        var firstOther: Error?
        // An unconfirmed broadcast may have reached peers: when nothing was
        // accepted it is the error reported, ahead of a rejection, so a
        // caller can tell it apart from "nothing moved".
        var firstUnknown: Error?
        var unknownTxids: [Data] = []
        for (index, chunk) in Self.balancedChunks(utxos, maxPerChunk: Self.maxInputsPerSweep).enumerated() {
            var chunkTxid: Data?
            do {
                let (tx, txid) = try onMain { () throws -> (FinalizedCoreTransaction, Data) in
                    let builder = try CoreTransactionBuilder(network: network)
                    try builder.addInputs(
                        wallet: wallet, accountType: accountType,
                        accountIndex: accountIndex, utxos: chunk)
                    // Without this the finalizer adds every unreserved UTXO of
                    // the account on top of the chunk and `.all` takes the lot,
                    // so the chunking below has no effect and an account over
                    // the input cap fails on every chunk and every retry.
                    try builder.useOnlyAddedInputs()
                    try builder.setSelectionStrategy(.all)
                    try builder.setFeeRate(satPerKb: Self.feeRateSatPerKb)
                    // No setCurrentHeight: the finalizer sets the height from the
                    // wallet's last_processed_height, overriding anything set here.
                    try builder.addOutput(address: address, amountDuffs: 0)
                    let tx = try builder.finalizeAtomic(
                        wallet: wallet, accountType: accountType,
                        accountIndex: accountIndex)
                    // Serialize BEFORE broadcast — broadcasting consumes the handle.
                    let txData = try tx.serializedData()
                    // Wire (internal) byte order to match `Transaction.txHashData` /
                    // `CoinJoinWithdrawalStore`: `computeTxHash` yields display order,
                    // so reverse it back to wire order.
                    return (tx, Data(Self.computeTxHash(from: txData).reversed()))
                }
                chunkTxid = txid
                let outcome = try core.broadcastTransactionWithOutcome(tx)
                _ = try Self.requireAccepted(outcome)
                txids.append(txid)
            } catch {
                failedChunkCount += 1
                if case SendError.transactionStatusUnknown = error {
                    firstUnknown = firstUnknown ?? error
                    if let chunkTxid { unknownTxids.append(chunkTxid) }
                } else {
                    firstOther = firstOther ?? error
                }
                Self.logger.error(Self.sweepChunkFailureLine(label: label, index: index, error: error))
            }
        }
        if txids.isEmpty, let firstUnknown {
            throw CoinJoinSweepUnknownError(
                unknownTxids: unknownTxids, underlying: firstUnknown,
                failedChunkCount: failedChunkCount, otherFailure: firstOther)
        }
        if txids.isEmpty, let firstOther { throw firstOther }
        return SweepOutcome(
            txids: txids, failedChunkCount: failedChunkCount, firstFailure: firstOther ?? firstUnknown,
            unknownTxids: unknownTxids)
    }

    /// What a sweep spends, resolved on the main actor with its admission.
    private struct SweepPlan {
        let utxos: [PlatformWalletManager.AccountUtxo]
        let wallet: ManagedPlatformWallet
        let core: ManagedCoreWallet
        let network: Network
    }

    /// Runs `work` on the main actor: inline when already on main, else by a
    /// synchronous hop.
    private static func onMain<T>(_ work: @MainActor () throws -> T) throws -> T {
        if Thread.isMainThread {
            return try MainActor.assumeIsolated { try work() }
        }
        var captured: Result<T, Error> = .failure(SendError.walletNotReady("uninitialized result"))
        DispatchQueue.main.sync {
            captured = Result { try MainActor.assumeIsolated { try work() } }
        }
        return try captured.get()
    }

    /// Logs a sweep's broadcast txids in display order (byte-reversed wire
    /// order), to match explorers.
    private static func logSweepBroadcast(_ outcome: SweepOutcome, label: String) {
        let hexes = outcome.txids.map { txid -> String in
            Data(txid.reversed()).map { String(format: "%02x", $0) }.joined()
        }
        logger.info("💸 TXSEND :: \(label, privacy: .public) broadcast — \(outcome.txids.count, privacy: .public) tx(s), \(outcome.failedChunkCount, privacy: .public) chunk(s) failed: \(hexes.joined(separator: ","), privacy: .public)")
    }

    // MARK: - Core consolidation (asset-lock input limit)

    /// Combine the BIP44 account-0 coins in `outpoints` onto `address` (a
    /// fresh BIP44 receive address of this wallet), so an asset lock can
    /// cover its amount with fewer inputs (`AssetLockInputPolicy`).
    ///
    /// Same chunk loop as `sweepCoinJoin`: ≤500 inputs per transaction,
    /// `useOnlyAddedInputs`, `.all`, `feeRateSatPerKb`. The txids are not CoinJoin
    /// withdrawals and must never be recorded as such
    /// (`CoinJoinWithdrawalStore`): they are the wallet paying itself.
    ///
    /// - Parameters:
    ///   - binding: the sweep refuses to run unless this is still the active
    ///     wallet and network.
    ///   - outpoints: the coins to spend — the final ones the caller planned
    ///     from (an unconfirmed input that never locks would strand every coin
    ///     combined with it). Fewer than two still unspent are not combined.
    /// - Returns: the broadcast chunks' txids and any chunk failure. Throws
    ///   only when nothing broadcast at all.
    static func consolidateCoreAccount(
        to address: String, expecting binding: CoinJoinWalletBinding, outpoints: Set<CoinJoinOutpoint>
    ) throws -> SweepOutcome {
        logger.info("💸 TXSEND :: combining BIP44 coins for an asset lock")

        let plan = { @MainActor () throws -> SweepPlan? in
            let host = SwiftDashSDKHost.shared
            guard let wallet = host.wallet, let manager = host.manager,
                  let network = host.runningNetwork else {
                throw SendError.walletNotReady("PlatformWalletManager wallet is not available")
            }
            guard binding == CoinJoinWalletBinding.current() else {
                throw SendError.walletNotReady("the active wallet changed")
            }
            let core = try wallet.coreWallet()
            guard let bip44 = Self.bip44AccountBalance(in: manager.accountBalances(for: wallet.walletId)) else {
                return nil
            }
            let utxos = Self.sweepInputs(
                manager.accountUtxos(for: wallet.walletId, balance: bip44).filter { !$0.isLocked },
                restrictedTo: outpoints
            ) { CoinJoinOutpoint(txid: $0.outpointTxid, vout: $0.outpointVout) }
            guard utxos.count >= 2 else {
                Self.logger.info(
                    "💸 TXSEND :: core consolidation — \(utxos.count, privacy: .public) of \(outpoints.count, privacy: .public) planned UTXO(s) still spendable, not combining")
                return nil
            }
            // In the same main-actor step as the binding check.
            try Self.admitCoreBroadcast()
            return SweepPlan(utxos: utxos, wallet: wallet, core: core, network: network)
        }

        guard let consolidation = try onMain(plan) else {
            return SweepOutcome(txids: [], failedChunkCount: 0, firstFailure: nil, unknownTxids: [])
        }
        defer { endCoreBroadcast() }
        let outcome = try Self.sweepChunks(
            consolidation, accountType: .bip44, accountIndex: Self.bip44AccountIndex,
            to: address, label: "core consolidation")
        logSweepBroadcast(outcome, label: "core consolidation")
        return outcome
    }

    /// The BIP44 account-0 balance descriptor among a wallet's
    /// `accountBalances`, which addresses the account for UTXO enumeration.
    private static func bip44AccountBalance(
        in balances: [PlatformWalletManager.AccountBalance]
    ) -> PlatformWalletManager.AccountBalance? {
        balances.first(where: isBip44Account0)
    }

    /// Whether `balance` describes BIP44 account 0, the account the Core
    /// consolidation spends.
    private static func isBip44Account0(_ balance: PlatformWalletManager.AccountBalance) -> Bool {
        balance.typeTag == Self.bip44TypeTag
            && balance.standardTag == Self.bip44StandardTag
            && balance.index == Self.bip44AccountIndex
    }

    /// Snapshot of the BIP44 account-0 spendable UTXOs with their finality —
    /// the same shape as `coinJoinUtxoState(expecting:)`, read off the
    /// account the Core consolidation spends and pays back into. Nil when the
    /// active wallet is not `binding`, no manager is bound, or the read can't
    /// be told apart from a failed one (`CoinJoinShieldPlanner.utxoReadIsUsable`:
    /// every wallet has this account, and one with a balance has UTXOs);
    /// `isLocked` rows are left out, as coin selection never spends them.
    @MainActor
    static func bip44UtxoState(expecting binding: CoinJoinWalletBinding) -> CoinJoinUtxoState? {
        let host = SwiftDashSDKHost.shared
        guard let manager = host.manager, CoinJoinWalletBinding.current() == binding else { return nil }
        let walletId = binding.walletId
        let balances = manager.accountBalances(for: walletId)
        guard let bip44 = bip44AccountBalance(in: balances) else { return nil }
        let utxos = manager.accountUtxos(for: walletId, balance: bip44)
        let balanceIsZero = bip44.confirmed == 0 && bip44.unconfirmed == 0 && bip44.immature == 0 && bip44.locked == 0
        guard CoinJoinShieldPlanner.utxoReadIsUsable(
            accountCount: balances.count, accountBalanceIsZero: balanceIsZero, utxoCount: utxos.count)
        else { return nil }
        let instantLocked = Set(manager.instantSendLockTxids(for: walletId))
        let entries = utxos
            .filter { !$0.isLocked }
            .map { utxo in
                CoinJoinUtxoState.Entry(
                    txid: utxo.outpointTxid,
                    vout: utxo.outpointVout,
                    valueDuffs: utxo.valueDuffs,
                    isFinal: CoinJoinShieldPlanner.isFinal(
                        height: utxo.height,
                        txid: utxo.outpointTxid,
                        instantLockedTxids: instantLocked))
            }
        return CoinJoinUtxoState(binding: binding, entries: entries)
    }

    /// `waitForCoinJoinUtxoState` over the BIP44 account-0 snapshot
    /// (`bip44UtxoState(expecting:)`), with the same contract.
    static func waitForBip44UtxoState(
        binding: CoinJoinWalletBinding,
        timeout: TimeInterval,
        pollInterval: TimeInterval = 1,
        until isDone: @escaping (CoinJoinUtxoState) -> Bool
    ) async throws -> (state: CoinJoinUtxoState, satisfied: Bool)? {
        try await waitForUtxoState(
            binding: binding, timeout: timeout, pollInterval: pollInterval,
            read: { bip44UtxoState(expecting: $0) }, until: isDone)
    }

    // MARK: - CoinJoin consolidation (CoinJoin → Shielded over the asset-lock input cap)

    /// The CoinJoin account-0 balance descriptor (typeTag 1, index 0 — mirrors
    /// `SwiftDashSDKCoinJoinBalanceReader`) among a wallet's `accountBalances`,
    /// which addresses the account for UTXO and address-pool enumeration. Nil
    /// when the wallet has no CoinJoin account.
    private static func coinJoinAccountBalance(
        in balances: [PlatformWalletManager.AccountBalance]
    ) -> PlatformWalletManager.AccountBalance? {
        balances.first(where: {
            $0.typeTag == Self.coinJoinTypeTag && $0.index == Self.coinJoinAccountIndex
        })
    }

    /// The CoinJoin rows a sweep spends: the unlocked ones, only those in
    /// `outpoints` when it is set. None when there is nothing worth sweeping:
    /// no CoinJoin account, or fewer than two of the planned rows left.
    @MainActor
    private static func sweepUtxos(
        manager: PlatformWalletManager, walletId: Data, restrictedTo outpoints: Set<CoinJoinOutpoint>?,
        exactly: Bool = false
    ) -> [PlatformWalletManager.AccountUtxo] {
        // CoinJoin account-0 balance descriptor (mirrors
        // SwiftDashSDKCoinJoinBalanceReader: typeTag 1, index 0). Used only to
        // address the account for UTXO enumeration.
        guard let cjBalance = coinJoinAccountBalance(in: manager.accountBalances(for: walletId)) else { return [] }
        // Snapshot the account's spendable UTXOs (after the recovery scan has
        // materialized deep `/0/` + `/1/` addresses). `isLocked` rows are
        // left out, matching `coinJoinUtxoState(expecting:)`: coin
        // selection never spends them.
        let utxos = sweepInputs(
            manager.accountUtxos(for: walletId, balance: cjBalance).filter { !$0.isLocked },
            restrictedTo: outpoints
        ) { CoinJoinOutpoint(txid: $0.outpointTxid, vout: $0.outpointVout) }
        if let outpoints, !exactly, utxos.count < 2 {
            logger.info(
                "💸 TXSEND :: coinjoin sweep — \(utxos.count, privacy: .public) of \(outpoints.count, privacy: .public) planned UTXO(s) still spendable, not sweeping")
            return []
        }
        return utxos
    }

    /// The CoinJoin account's descriptor and UTXO rows (locked ones included),
    /// or nil when the read can't be told apart from a failed one (see
    /// `CoinJoinShieldPlanner.utxoReadIsUsable`). An account that does not
    /// exist reads as no descriptor and no rows.
    @MainActor
    private static func coinJoinUtxoRows(
        manager: PlatformWalletManager, walletId: Data
    ) -> (balance: PlatformWalletManager.AccountBalance?, utxos: [PlatformWalletManager.AccountUtxo])? {
        let balances = manager.accountBalances(for: walletId)
        let cjBalance = coinJoinAccountBalance(in: balances)
        let utxos = cjBalance.map { manager.accountUtxos(for: walletId, balance: $0) } ?? []
        let balanceIsZero = cjBalance.map {
            $0.confirmed == 0 && $0.unconfirmed == 0 && $0.immature == 0 && $0.locked == 0
        }
        guard CoinJoinShieldPlanner.utxoReadIsUsable(
            accountCount: balances.count, accountBalanceIsZero: balanceIsZero, utxoCount: utxos.count)
        else { return nil }
        return (cjBalance, utxos)
    }

    /// The wallet and network a CoinJoin → Shielded move was authorized for.
    /// Each step of the move re-checks it, so a wallet or network switch while
    /// it runs stops the move instead of carrying it over to another wallet.
    struct CoinJoinWalletBinding: Equatable {
        let walletId: Data
        let network: Network

        /// The host's active wallet and network; nil when none is bound.
        @MainActor
        static func current() -> CoinJoinWalletBinding? {
            let host = SwiftDashSDKHost.shared
            guard let wallet = host.wallet, let network = host.runningNetwork else { return nil }
            return CoinJoinWalletBinding(walletId: wallet.walletId, network: network)
        }
    }

    /// A CoinJoin UTXO's outpoint; the txid is in wire order.
    struct CoinJoinOutpoint: Hashable {
        let txid: Data
        let vout: UInt32
    }

    /// The `rows` a sweep spends: those whose outpoint is in `outpoints`, or
    /// all of them when it is nil.
    static func sweepInputs<Row>(
        _ rows: [Row], restrictedTo outpoints: Set<CoinJoinOutpoint>?, outpoint: (Row) -> CoinJoinOutpoint
    ) -> [Row] {
        guard let outpoints else { return rows }
        return rows.filter { outpoints.contains(outpoint($0)) }
    }

    /// The CoinJoin account's spendable UTXO set, as `CoinJoinShieldPlanner`
    /// reads it.
    struct CoinJoinUtxoState {
        struct Entry {
            /// Wire-order txid (`AccountUtxo.outpointTxid`, the same order as
            /// `CoinJoinSweepOutcome.txids`).
            let txid: Data
            let vout: UInt32
            let valueDuffs: UInt64
            /// Confirmed or InstantSend-locked — what the drain builder
            /// accepts as an input (see `CoinJoinShieldPlanner.isFinal`).
            let isFinal: Bool

            var outpoint: CoinJoinOutpoint { CoinJoinOutpoint(txid: txid, vout: vout) }
        }

        let binding: CoinJoinWalletBinding
        let entries: [Entry]

        var count: Int { entries.count }
        var finalCount: Int { entries.reduce(0) { $0 + ($1.isFinal ? 1 : 0) } }
        var totalDuffs: UInt64 { entries.reduce(0) { $0 + $1.valueDuffs } }
        var txidFinality: [(txid: Data, isFinal: Bool)] { entries.map { ($0.txid, $0.isFinal) } }
        var finalOutpoints: Set<CoinJoinOutpoint> {
            Set(entries.lazy.filter(\.isFinal).map(\.outpoint))
        }
    }

    /// Snapshot of the CoinJoin account's spendable UTXOs with their finality.
    /// Nil when it can't be read: the host has no wallet or manager bound, the
    /// active wallet is not `binding`, or the SDK read looks failed (see
    /// `coinJoinUtxoRows`). An account that does not exist reads as empty.
    ///
    /// `isLocked` rows are left out: coin selection never spends them, so
    /// counting them would ask for a consolidation that has nothing to
    /// consolidate.
    @MainActor
    static func coinJoinUtxoState(expecting binding: CoinJoinWalletBinding) -> CoinJoinUtxoState? {
        let host = SwiftDashSDKHost.shared
        guard let manager = host.manager, CoinJoinWalletBinding.current() == binding else { return nil }
        let walletId = binding.walletId
        guard let rows = coinJoinUtxoRows(manager: manager, walletId: walletId) else { return nil }
        let instantLocked = Set(manager.instantSendLockTxids(for: walletId))
        let entries = rows.utxos
            .filter { !$0.isLocked }
            .map { utxo in
                CoinJoinUtxoState.Entry(
                    txid: utxo.outpointTxid,
                    vout: utxo.outpointVout,
                    valueDuffs: utxo.valueDuffs,
                    isFinal: CoinJoinShieldPlanner.isFinal(
                        height: utxo.height,
                        txid: utxo.outpointTxid,
                        instantLockedTxids: instantLocked))
            }
        return CoinJoinUtxoState(binding: binding, entries: entries)
    }

    /// A fresh receive address of this wallet's own CoinJoin account — the
    /// consolidation destination, so the mixed coins stay in the CoinJoin
    /// account until the drain asset lock spends them.
    ///
    /// Picked from the account's external (`.../0/index`) address pool: the
    /// lowest-index address the pool has not seen used and that holds no UTXO
    /// right now. Pool addresses are exactly what the SPV client watches —
    /// `monitored_script_pubkeys` walks every account's pool — so an output
    /// paid here is detected and lands back in the CoinJoin account, and its
    /// use moves the pool's gap forward like any other receive.
    @MainActor
    static func unusedCoinJoinAddress(for binding: CoinJoinWalletBinding) -> String? {
        let host = SwiftDashSDKHost.shared
        guard let manager = host.manager, CoinJoinWalletBinding.current() == binding else { return nil }
        let walletId = binding.walletId
        // A failed UTXO read would leave funded addresses looking unused.
        guard let rows = coinJoinUtxoRows(manager: manager, walletId: walletId),
              let cjBalance = rows.balance,
              let network = try? PaymentNetworkResolver.current()
        else { return nil }
        // Pool type 0 = External (see `AccountAddressPoolSnapshot.pool_type`).
        guard let external = manager.accountAddressPools(for: walletId, balance: cjBalance)
            .first(where: { $0.poolType == 0 })
        else { return nil }
        let fundedScripts = Set(rows.utxos.map(\.scriptPubkey))
        let candidates = external.addresses
            .filter { !$0.isUsed && !$0.address.isEmpty }
            .sorted { $0.addressIndex < $1.addressIndex }
        for candidate in candidates {
            guard let script = ScriptAddressCodec.scriptPubKey(forAddress: candidate.address, network: network),
                  !fundedScripts.contains(script)
            else { continue }
            let watched = external.addresses.count, gap = external.gapLimit
            logger.info(
                "💸 TXSEND :: coinjoin consolidation address index=\(candidate.addressIndex, privacy: .public) of \(watched, privacy: .public) watched (gap \(gap, privacy: .public))")
            return candidate.address
        }
        return nil
    }

    /// Poll `binding`'s CoinJoin UTXO state until `isDone` holds or `timeout`
    /// elapses. Returns the last snapshot and whether `isDone` held for it;
    /// nil when the active wallet is no longer `binding`, or when the last
    /// poll before the deadline could not read the state (a read that looks
    /// failed is retried, never taken as the answer, and an older snapshot is
    /// never returned in its place). Sleeps off the main actor between polls.
    ///
    /// - Throws: `CancellationError` when the calling task is cancelled, even
    ///   if the last snapshot satisfied `isDone`.
    static func waitForCoinJoinUtxoState(
        binding: CoinJoinWalletBinding,
        timeout: TimeInterval,
        pollInterval: TimeInterval = 1,
        until isDone: @escaping (CoinJoinUtxoState) -> Bool
    ) async throws -> (state: CoinJoinUtxoState, satisfied: Bool)? {
        try await waitForUtxoState(
            binding: binding, timeout: timeout, pollInterval: pollInterval,
            read: { coinJoinUtxoState(expecting: $0) }, until: isDone)
    }

    /// The poll behind `waitForCoinJoinUtxoState` and `waitForBip44UtxoState`:
    /// `read` is the snapshot to poll.
    private static func waitForUtxoState(
        binding: CoinJoinWalletBinding,
        timeout: TimeInterval,
        pollInterval: TimeInterval,
        read readState: @escaping @MainActor (CoinJoinWalletBinding) -> CoinJoinUtxoState?,
        until isDone: @escaping (CoinJoinUtxoState) -> Bool
    ) async throws -> (state: CoinJoinUtxoState, satisfied: Bool)? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            try Task.checkCancellation()
            let read = await MainActor.run { () -> (bound: Bool, state: CoinJoinUtxoState?) in
                if let state = readState(binding) { return (true, state) }
                return (CoinJoinWalletBinding.current() == binding, nil)
            }
            try Task.checkCancellation()
            guard read.bound else { return nil }
            if let state = read.state, isDone(state) { return (state, true) }
            if Date() >= deadline { return read.state.map { ($0, false) } }
            try await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
    }

    /// Size estimate of a P2PKH send: base 10 + 148/input + 34 × 2 outputs
    /// (dest + change). Also the base of `AssetLockInputPolicy.estimatedFeeDuffs`.
    static func estimatedSizeBytes(inputCount: Int) -> UInt64 {
        UInt64(10 + inputCount * 148 + 2 * 34)
    }

    /// Fee estimate of a P2PKH send spending `inputCount` inputs, at
    /// `feeRateSatPerKb`.
    static func estimatedFee(inputCount: Int) -> UInt64 {
        fee(forBytes: estimatedSizeBytes(inputCount: inputCount))
    }

    /// `estimatedFee` for `inputCount` inputs plus a +50 % margin, so the
    /// Max reserve never under-reserves.
    static func maxSendFeeReserve(forInputCount inputCount: Int) -> UInt64 {
        let base = estimatedFee(inputCount: inputCount)
        return base + base / 2
    }

    /// Fee reserve for a "Max" / all-funds core send: what spending the whole
    /// send pool costs, so Max offers exactly what the build can pay out.
    ///
    /// The SDK prices it (`pooledMaxSendable`, at the rate builds use, off the
    /// inputs a send-all spends): a reserve above the real fee leaves a
    /// remainder too small to return as change, which the build gives to the
    /// miner. When the SDK cannot answer, the reserve falls back to the size
    /// model plus a margin (`maxSendFeeReserve(forInputCount:)`), then to the
    /// flat `WalletBalance.sendFeeReserveDuffs`.
    static func maxSendFeeReserveDuffs() -> UInt64 {
        let exact = readSendPool { _, _, _ -> UInt64? in
            guard let core = try? SwiftDashSDKHost.shared.wallet?.coreWallet(),
                  let spendable = try? core.pooledSpendableBalance(),
                  let maxSendable = try? core.pooledMaxSendable()
            else { return nil }
            return sendAllFee(spendable: spendable, maxSendable: maxSendable)
        }
        if let exact { return exact }
        let dynamic = readSendPool { manager, walletId, pooled -> UInt64? in
            let count = pooled.reduce(0) { total, balance in
                total + manager.accountUtxos(for: walletId, balance: balance).count
            }
            guard count > 0 else { return nil }
            return maxSendFeeReserve(forInputCount: count)
        }
        return dynamic ?? WalletBalance.sendFeeReserveDuffs
    }

    /// The fee a send-all pays: the pool's spendable sum less what it can pay
    /// out. Nil for an empty pool, which has nothing to price.
    static func sendAllFee(spendable: UInt64, maxSendable: UInt64) -> UInt64? {
        guard spendable > 0 else { return nil }
        return spendable - min(maxSendable, spendable)
    }

    /// The send pool's `confirmed` and `unconfirmed` sums over the same
    /// accounts `maxSendFeeReserveDuffs` enumerates, from one read. Immature
    /// coinbase and locked coins are left out — waiting a few minutes does not
    /// free them.
    ///
    /// `nil` when the accounts cannot be enumerated (no wallet/manager yet).
    static func sendPoolConfirmationSnapshot() -> SendPoolConfirmationSnapshot? {
        readSendPool { _, _, pooled in
            SendPoolConfirmationSnapshot(
                confirmedDuffs: pooled.reduce(0) { $0 + $1.confirmed },
                unconfirmedDuffs: pooled.reduce(0) { $0 + $1.unconfirmed })
        }
    }

    /// Runs `read` on the main actor over the accounts `.allSpendable` funds a
    /// send from, from any thread. `nil` when there is no wallet/manager or
    /// none of those accounts exists.
    ///
    /// Enumerates exactly what `.allSpendable` spends — BIP44 + BIP32 at the
    /// funding index, plus every DashPay receiving account. Sizing the fee
    /// reserve off BIP44 alone would under-reserve whenever the other sources
    /// contribute inputs, and Max would then price itself above what the
    /// builder can actually fund.
    private static func readSendPool<T: Sendable>(
        _ read: @escaping @MainActor (PlatformWalletManager, Data, [PlatformWalletManager.AccountBalance]) -> T?
    ) -> T? {
        let body = { @MainActor () -> T? in
            let host = SwiftDashSDKHost.shared
            guard let manager = host.manager, let wallet = host.wallet else { return nil }
            let walletId = wallet.walletId
            guard let pooled = Self.pooledAccountBalances(manager: manager, walletId: walletId) else { return nil }
            return read(manager, walletId, pooled)
        }

        if Thread.isMainThread {
            return MainActor.assumeIsolated { body() }
        }
        var captured: T?
        DispatchQueue.main.sync { captured = MainActor.assumeIsolated { body() } }
        return captured
    }

    // MARK: - Pooled Core UTXOs

    /// The accounts `.allSpendable` spends from — BIP44 + BIP32 at the
    /// funding index, plus every DashPay receiving account. Also the
    /// asset-lock funding set (`ASSET_LOCK_FUNDING_SOURCES` equals the send
    /// set SDK-side). Nil when the wallet has none of those accounts.
    @MainActor
    private static func pooledAccountBalances(
        manager: PlatformWalletManager, walletId: Data
    ) -> [PlatformWalletManager.AccountBalance]? {
        let pooled = manager.accountBalances(for: walletId).filter { balance in
            if balance.typeTag == Self.bip44TypeTag {
                // Standard family: BIP44 and BIP32 both resolve to the
                // single account at the funding index.
                let isStandardPooled = balance.standardTag == Self.bip44StandardTag
                    || balance.standardTag == Self.bip32StandardTag
                return isStandardPooled && balance.index == Self.bip44AccountIndex
            }
            // Every DashPay receiving account, whatever its index.
            return balance.typeTag == Self.dashpayReceivingTypeTag
        }
        return pooled.isEmpty ? nil : pooled
    }

    /// A pooled Core coin as `AssetLockInputPolicy` counts it.
    struct PooledUtxo: Equatable {
        let valueDuffs: UInt64
        /// Confirmed or InstantSend-locked — the only coins an asset lock
        /// spends (`require_final_inputs()`).
        let isFinal: Bool
        /// In BIP44 account 0, the only account the Core consolidation
        /// (`consolidateCoreAccount`) spends.
        let isCombinable: Bool
    }

    /// The coins a Core-funded asset lock may spend: the UTXO rows of the
    /// pooled accounts (`pooledAccountBalances`) without the `isLocked` ones
    /// coin selection never spends. Nil when no wallet or manager is bound,
    /// or when the read can't be told apart from a failed one
    /// (`CoinJoinShieldPlanner.utxoReadIsUsable`): every wallet has its BIP44
    /// account, and an account with a balance has UTXOs.
    @MainActor
    static func pooledSpendableUtxos() -> [PooledUtxo]? {
        let host = SwiftDashSDKHost.shared
        guard let manager = host.manager, let wallet = host.wallet else { return nil }
        let walletId = wallet.walletId
        guard let pooled = pooledAccountBalances(manager: manager, walletId: walletId) else {
            logger.error("💸 TXSEND :: pooled UTXO read — no pooled account, treating the read as failed")
            return nil
        }
        let instantLocked = Set(manager.instantSendLockTxids(for: walletId))
        var coins: [PooledUtxo] = []
        for balance in pooled {
            let rows = manager.accountUtxos(for: walletId, balance: balance)
            let balanceIsZero = balance.confirmed == 0 && balance.unconfirmed == 0
                && balance.immature == 0 && balance.locked == 0
            guard CoinJoinShieldPlanner.utxoReadIsUsable(
                accountCount: pooled.count, accountBalanceIsZero: balanceIsZero, utxoCount: rows.count)
            else {
                logger.error("💸 TXSEND :: pooled UTXO read — an account with a balance returned no UTXOs, treating the read as failed")
                return nil
            }
            let isCombinable = isBip44Account0(balance)
            coins += rows
                .filter { !$0.isLocked }
                .map { utxo in
                    PooledUtxo(
                        valueDuffs: utxo.valueDuffs,
                        isFinal: CoinJoinShieldPlanner.isFinal(
                            height: utxo.height, txid: utxo.outpointTxid, instantLockedTxids: instantLocked),
                        isCombinable: isCombinable)
                }
        }
        return coins
    }

    // MARK: - Broadcast

    /// The wallet instance and network a transaction was built and signed with, as
    /// `buildAndSign` and `buildAndSignSwapDeposit` return it, or the active ones a flow
    /// captured before its PIN prompt (`activeSigner()`). `broadcast(_:signedBy:)` and
    /// `ensureSignerActive` refuse the transaction once it is no longer the active one.
    struct SendSigner {
        let walletId: Data
        let network: Network
        /// Why the signer is no longer the active wallet and network, or nil while it is.
        private let mismatch: @MainActor () -> String?

        init(wallet: ManagedPlatformWallet, network: Network) {
            // Weak: a prepared send does not keep a torn-down wallet alive; once it is gone
            // the signer no longer matches.
            weak var signerWallet = wallet
            let walletId = wallet.walletId
            self.init(walletId: walletId, network: network) {
                let host = SwiftDashSDKHost.shared
                return SwiftDashSDKTransactionSender.signerMismatch(
                    signerWallet: signerWallet, signerWalletId: walletId, signerNetwork: network,
                    selectedNetwork: WalletEnvironment.network,
                    runningNetwork: host.runningNetwork,
                    hostWallet: host.wallet,
                    activeWalletId: WalletEnvironment.activeWalletId(for: WalletEnvironment.networkKind))
            }
        }

        /// Test seam: a `ManagedPlatformWallet` cannot be built outside the SDK, so tests give
        /// the answer of the live check directly.
        init(walletId: Data, network: Network, mismatch: @escaping @MainActor () -> String?) {
            self.walletId = walletId
            self.network = network
            self.mismatch = mismatch
        }

        @MainActor
        func currentMismatch() -> String? { mismatch() }
    }

    /// The host's wallet and running network now, as a signer: for a flow that reads the wallet
    /// before its PIN prompt and has the SDK build after it. nil when no wallet is bound.
    @MainActor
    static func activeSigner() -> SendSigner? {
        let host = SwiftDashSDKHost.shared
        guard let wallet = host.wallet, let network = host.runningNetwork else { return nil }
        return SendSigner(wallet: wallet, network: network)
    }

    /// Refuses with `SendError.signerChanged` when `signer` is no longer the active wallet and
    /// network: the check `broadcast(_:signedBy:)` makes, for a caller to run before the PIN prompt.
    static func ensureSignerActive(_ signer: SendSigner) throws {
        try onMain { try refuseIfSignerChanged(signer) }
    }

    @MainActor
    private static func refuseIfSignerChanged(_ signer: SendSigner) throws {
        if let mismatch = signer.currentMismatch() {
            logger.info("💸 TXSEND :: send refused — signer check failed: \(mismatch, privacy: .public)")
            throw SendError.signerChanged
        }
    }

    /// Why a transaction signed by `signerWallet` on `signerNetwork` may no longer be sent, or
    /// nil when it may. On a switch the app's selection (network, active wallet id) moves first
    /// and the host rebinds after its teardown, so both sides are compared. The wallet is
    /// compared as an instance: a runtime rebuild reopens the same wallet id as a new instance,
    /// and the SDK refuses a transaction signed by the old one.
    static func signerMismatch(
        signerWallet: AnyObject?, signerWalletId: Data, signerNetwork: Network,
        selectedNetwork: Network?, runningNetwork: Network?,
        hostWallet: AnyObject?, activeWalletId: Data?
    ) -> String? {
        guard selectedNetwork == signerNetwork, runningNetwork == signerNetwork else {
            return "network changed"
        }
        guard let signerWallet, hostWallet === signerWallet, activeWalletId == signerWalletId else {
            return "wallet changed"
        }
        return nil
    }

    /// Broadcast a transaction previously built by `buildAndSign`. Resolves the
    /// core wallet fresh at call time (never cached in the prepared object) and
    /// submits the held `FinalizedCoreTransaction` to the network.
    ///
    /// Consumes the handle on every attempt (the SDK's single-shot ownership
    /// token — no accidental rebroadcast): after a non-accepted outcome or a
    /// throw, rebuild via `buildAndSign` rather than retrying the same object;
    /// the reservation is reconciled Rust-side.
    ///
    /// - Parameters:
    ///   - tx: The finalized transaction returned by `buildAndSign`.
    ///   - signer: The wallet and network `buildAndSign` returned with it. The
    ///     transaction is refused with `SendError.signerChanged`, before it is submitted, if the
    ///     host's wallet instance, the running or selected network or the app's active wallet is
    ///     no longer the one it was signed with (a wallet or network switch while the confirmation or the PIN prompt
    ///     was up). The check admits the broadcast in the same main-actor step
    ///     (`admitBroadcast`), and no wallet or network switch begins until it ends.
    /// - Returns: The SDK's authoritative network-acceptance outcome. The network wait runs on
    ///   the calling thread, not on the main thread.
    @discardableResult
    static func broadcast(_ tx: FinalizedCoreTransaction, signedBy signer: SendSigner) throws -> CoreTransactionBroadcastOutcome {
        let (core, displayHash) = try onMain {
            try admitBroadcast(signedBy: signer) {
                // After the signer check: removing the signing wallet frees its handles, so a
                // serialize first would fail with the SDK's error instead of `signerChanged`.
                // Serialize for logging BEFORE submit — broadcasting consumes the handle.
                let displayHash = computeTxHash(from: try tx.serializedData())
                    .map { String(format: "%02x", $0) }.joined()
                guard let wallet = SwiftDashSDKHost.shared.wallet else {
                    throw SendError.walletNotReady("PlatformWalletManager wallet is not available")
                }
                return (try wallet.coreWallet(), displayHash)
            }
        }
        defer { endCoreBroadcast() }
        let outcome = try core.broadcastTransactionWithOutcome(tx)

        if case .accepted = outcome {
            logger.info(broadcastLine(outcome, displayHash: displayHash))
        } else {
            logger.error(broadcastLine(outcome, displayHash: displayHash))
        }
        return outcome
    }

    /// The signer check and the broadcast's admission as one main-actor step: `prepare` runs,
    /// and the broadcast is counted in flight, only while `signer` is still the active wallet
    /// and network. While it is counted, `WalletLifecycleTransitionState.tryBegin` refuses a
    /// wallet or network switch, so the submit may then wait for the network off the main
    /// thread; the caller ends it with `endCoreBroadcast()`. The check comes before the wallet
    /// guard, so a torn-down host refuses a signed send as `signerChanged`, the same answer
    /// `ensureSignerActive` gives before the prompt.
    @MainActor
    static func admitBroadcast<T>(
        signedBy signer: SendSigner,
        lifecycle: WalletLifecycleTransitionState = .shared,
        _ prepare: @MainActor () throws -> T
    ) throws -> T {
        try refuseIfSignerChanged(signer)
        try admitCoreBroadcast(lifecycle)
        do {
            return try prepare()
        } catch {
            lifecycle.endCoreBroadcast()
            throw error
        }
    }

    /// Counts a Core broadcast in flight, or refuses it while a wallet is opened, replaced or
    /// failed (`beginCoreBroadcast`).
    @MainActor
    private static func admitCoreBroadcast(_ lifecycle: WalletLifecycleTransitionState = .shared) throws {
        guard lifecycle.beginCoreBroadcast() else {
            throw SendError.walletNotReady("a wallet operation is in progress")
        }
    }

    /// Ends a broadcast `admitBroadcast` admitted, from any thread.
    private static func endCoreBroadcast() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { WalletLifecycleTransitionState.shared.endCoreBroadcast() }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { WalletLifecycleTransitionState.shared.endCoreBroadcast() }
            }
        }
    }

    /// The TXSEND line for a broadcast outcome: the full txid and hash, and
    /// the network's reason as returned (owner decision, spec §1).
    static func broadcastLine(_ outcome: CoreTransactionBroadcastOutcome, displayHash: String) -> AppLogMessage {
        switch outcome {
        case .accepted(let txid):
            "💸 TXSEND :: broadcast accepted — sdkTxid=\(txid, privacy: .public) txHash=\(displayHash, privacy: .public)"
        case .rejected(let txid, let reason, _):
            "💸 TXSEND :: broadcast rejected — sdkTxid=\(txid, privacy: .public) txHash=\(displayHash, privacy: .public) reason=\(reason, privacy: .public)"
        case .unknown(let txid, let reason, _):
            "💸 TXSEND :: broadcast unknown — sdkTxid=\(txid, privacy: .public) txHash=\(displayHash, privacy: .public) reason=\(reason, privacy: .public)"
        }
    }

    /// The sweep loop's line for one failed part.
    /// A refused or unconfirmed part keeps its txid and the network's reason
    /// (ADR-0061, like `broadcastLine`); any other failure is its Error summary.
    static func sweepChunkFailureLine(label: String, index: Int, error: Error) -> AppLogMessage {
        switch error {
        case let SendError.transactionRejected(txid, reason):
            "💸 TXSEND :: \(label, privacy: .public) chunk \(index + 1, privacy: .public) rejected — txid=\(txid, privacy: .public) reason=\(reason, privacy: .public)"
        case let SendError.transactionStatusUnknown(txid, reason):
            "💸 TXSEND :: \(label, privacy: .public) chunk \(index + 1, privacy: .public) unknown — txid=\(txid, privacy: .public) reason=\(reason, privacy: .public)"
        default:
            "💸 TXSEND :: \(label, privacy: .public) chunk \(index + 1, privacy: .public) failed to broadcast, continuing: \(error)"
        }
    }

    /// Require a positive Core acceptance verdict for programmatic send paths
    /// that do not expose the outcome enum directly. Rejected and unknown are
    /// deliberately different errors: rejected may be retried (by rebuilding —
    /// the finalized handle is consumed), while unknown must not be
    /// automatically broadcast again.
    static func requireAccepted(_ outcome: CoreTransactionBroadcastOutcome) throws -> String {
        switch outcome {
        case .accepted(let txid):
            return txid
        case .rejected(let txid, let reason, _):
            throw SendError.transactionRejected(txid: txid, reason: reason)
        case .unknown(let txid, let reason, _):
            throw SendError.transactionStatusUnknown(txid: txid, reason: reason)
        }
    }

    // MARK: - Helpers

    /// What moving the CoinJoin coins to the spendable balance spends and
    /// delivers, from one read of the account. The move spends exactly
    /// `outpoints` (`sweepCoinJoin(to:quote:)`).
    struct CoinJoinMoveQuote: Equatable {
        let binding: CoinJoinWalletBinding
        let outpoints: Set<CoinJoinOutpoint>
        let feeDuffs: UInt64
        let receivedDuffs: UInt64
        /// Coins the move leaves in the CoinJoin account: their transaction
        /// could not pay its own fee and a non-dust output.
        let leftBehindDuffs: UInt64

        var canMove: Bool { !outpoints.isEmpty }
    }

    /// The coins a move to the spendable balance spends, as indexes into
    /// `values` in sweep order, and its fee and payout. The sweep builds
    /// balanced chunks and each one pays its own fee, so a chunk worth less
    /// than its fee plus a dust-free output is left out, and the rest is
    /// chunked again as the sweep will chunk it. The payout must be above
    /// the dust threshold, as key-wallet's drain selection requires
    /// (`deliverable > 546`).
    static func planCoinJoinMove(values: [UInt64]) -> (spent: [Int], feeDuffs: UInt64, receivedDuffs: UInt64) {
        var kept = Array(values.indices)
        while true {
            var dropped = Set<Int>()
            var fee: UInt64 = 0
            var received: UInt64 = 0
            for chunk in balancedChunks(kept, maxPerChunk: maxInputsPerSweep) {
                let value = chunk.reduce(UInt64(0)) { $0 + values[$1] }
                let chunkFee = Self.fee(forBytes: UInt64(10 + chunk.count * 148 + 34))
                if value > chunkFee + CoreTxConstants.minOutputAmount {
                    fee += chunkFee
                    received += value - chunkFee
                } else {
                    dropped.formUnion(chunk)
                }
            }
            if dropped.isEmpty { return (kept, fee, received) }
            kept.removeAll { dropped.contains($0) }
        }
    }

    /// The move's quote for `binding`'s CoinJoin coins, or nil when they
    /// cannot be read or `binding` is no longer the active wallet.
    @MainActor
    static func coinJoinMoveQuote(expecting binding: CoinJoinWalletBinding) -> CoinJoinMoveQuote? {
        guard let manager = SwiftDashSDKHost.shared.manager, CoinJoinWalletBinding.current() == binding,
              let rows = coinJoinUtxoRows(manager: manager, walletId: binding.walletId)
        else { return nil }
        let utxos = rows.utxos.filter { !$0.isLocked }
        let plan = planCoinJoinMove(values: utxos.map(\.valueDuffs))
        let total = utxos.reduce(UInt64(0)) { $0 + $1.valueDuffs }
        let spentValue = plan.spent.reduce(UInt64(0)) { $0 + utxos[$1].valueDuffs }
        return CoinJoinMoveQuote(
            binding: binding,
            outpoints: Set(plan.spent.map { CoinJoinOutpoint(txid: utxos[$0].outpointTxid, vout: utxos[$0].outpointVout) }),
            feeDuffs: plan.feeDuffs, receivedDuffs: plan.receivedDuffs, leftBehindDuffs: total - spentValue)
    }

    /// Partition `utxos` into balanced chunks each ≤ `maxPerChunk`
    /// (`maxInputsPerSweep` in production), preserving order — app-side
    /// chunking (no upstream key-wallet counterpart): `ceil(n / 500)`
    /// near-equal chunks, so no chunk is a lone sub-fee input.
    /// Examples: 500 → [500]; 501 → [251, 250]; 1000 → [500, 500].
    static func balancedChunks<T>(_ utxos: [T], maxPerChunk: Int) -> [[T]] {
        let n = utxos.count
        guard n > 0, maxPerChunk > 0 else { return [] }
        let numChunks = (n + maxPerChunk - 1) / maxPerChunk // ceil(n / max)
        let chunkSize = (n + numChunks - 1) / numChunks     // ceil(n / numChunks)
        var chunks: [[T]] = []
        var start = 0
        while start < n {
            let end = min(start + chunkSize, n)
            chunks.append(Array(utxos[start..<end]))
            start = end
        }
        return chunks
    }

    /// Compute txHash from raw transaction bytes.
    ///
    /// Standard Bitcoin/Dash txid: double SHA-256, byte-reversed.
    /// Matches `SendViewModel.computeTxid` in the SwiftDashSDK example app.
    private static func computeTxHash(from txData: Data) -> Data {
        var hash1 = Data(count: Int(CC_SHA256_DIGEST_LENGTH))
        var hash2 = Data(count: Int(CC_SHA256_DIGEST_LENGTH))
        txData.withUnsafeBytes { ptr in
            hash1.withUnsafeMutableBytes { out in
                _ = CC_SHA256(ptr.baseAddress, CC_LONG(txData.count), out.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        hash1.withUnsafeBytes { ptr in
            hash2.withUnsafeMutableBytes { out in
                _ = CC_SHA256(ptr.baseAddress, CC_LONG(hash1.count), out.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        return Data(hash2.reversed())
    }

    private static func assertSwapDepositShape(
        txData: Data,
        feeDuffs: UInt64,
        network: Network,
        vaultAddress: String,
        amountDuffs: UInt64,
        memoData: Data
    ) throws {
        let decoded = try TransactionDecoder.decode(txData, network: network)
        guard decoded.outputs.count >= 2, decoded.outputs.count <= 3 else {
            throw SendError.invalidInput("swap deposit must have 2 or 3 outputs")
        }

        let vaultOutput = decoded.outputs[0]
        guard vaultOutput.address == vaultAddress, vaultOutput.valueDuffs == amountDuffs else {
            throw SendError.invalidInput("swap deposit VOUT0 does not match the requested vault payment")
        }

        let memoOutput = decoded.outputs[1]
        guard memoOutput.valueDuffs == 0,
              memoOutput.scriptPubkey.first == 0x6a,
              RawTransactionInspector.opReturnData(script: memoOutput.scriptPubkey) == memoData
        else {
            throw SendError.invalidInput("swap deposit VOUT1 does not contain the requested OP_RETURN memo")
        }

        if decoded.outputs.count == 3 {
            // `DecodedTransaction.Input.address` is recovered from a P2PKH-shaped scriptSig
            // and is nil for anything else. Every UTXO the pooled funding set can spend —
            // BIP44, BIP32, and DashPay contact-receiving — is P2PKH, so nil here means the
            // transaction is not the shape we asked for: refuse rather than skip the check.
            // Note VIN0 decides where MAYA sends a refund, so under pooling that can be a
            // DashPay receiving address rather than a BIP44 one. Still this wallet's own
            // seed-signable address, and still counted in its balance.
            guard let inputAddress = decoded.inputs.first?.address else {
                throw SendError.invalidInput("swap deposit VIN0 address could not be recovered")
            }
            let paymentNetwork = try PaymentNetworkResolver.current()
            guard let inputScript = ScriptAddressCodec.scriptPubKey(forAddress: inputAddress, network: paymentNetwork),
                  decoded.outputs[2].scriptPubkey == inputScript
            else {
                throw SendError.invalidInput("swap deposit VOUT2 does not return change to VIN0")
            }
        }

        guard feeDuffs >= UInt64(txData.count) else {
            throw SendError.invalidInput("swap deposit fee rate fell below the 1 duff/byte relay minimum")
        }
    }

    // MARK: - Errors

    enum SendError: LocalizedError {
        case invalidInput(String)
        case invalidSwapMemo(String)
        case walletNotReady(String)
        case transactionRejected(txid: String, reason: String)
        case transactionStatusUnknown(txid: String, reason: String)
        /// The coins a CoinJoin move was priced for changed before it was built.
        case coinJoinMoveQuoteStale
        /// The wallet or network the transaction was signed with is no longer the active one.
        case signerChanged

        var errorDescription: String? {
            switch self {
            case .invalidInput(let reason):
                return String(localized: "Invalid transaction input: \(reason)", comment: "Send failed on malformed input; the argument is the reason")
            case .invalidSwapMemo(let reason):
                return reason
            case .walletNotReady(let reason):
                return String(localized: "Wallet not ready: \(reason)", comment: "Send failed because the wallet is not ready; the argument is the reason")
            case .transactionRejected(_, let reason):
                return String(localized: "The transaction wasn't sent. You can try again. \(reason)", comment: "Send: broadcast rejected; the argument is the SDK's reason")
            case .transactionStatusUnknown(_, let reason):
                return String(localized: "We couldn't confirm whether the transaction was accepted. Don't send it again; wait for wallet synchronization. \(reason)", comment: "Send: broadcast outcome unknown; the argument is the SDK's reason")
            case .coinJoinMoveQuoteStale:
                return String(localized: "Your mixed coins changed. Review the move again.", comment: "CoinJoin move: the coins changed after the fee was shown")
            case .signerChanged:
                return String(
                    localized: "The active wallet or network changed after this payment was prepared. Nothing was sent; start the payment again.",
                    comment: "Send refused: another wallet or network became active between the confirmation and the broadcast")
            }
        }
    }
}
