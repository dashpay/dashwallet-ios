//
//  AssetLockInputPolicy.swift
//  DashWallet
//
//  An asset lock (Core DASH → Platform credits) may carry at most 100 inputs
//  (`max_asset_lock_transaction_inputs`). Dash Core v23.1.7+ drops a larger
//  one as non-standard without a reject, so it never gets InstantSend-locked,
//  and Platform refuses it if an older node mines it (dashpay/platform#5513).
//  The SDK refuses to build such a lock — a drain or a fixed amount — before
//  broadcast (`PlatformWalletError.assetLockTooManyInputs`, dashpay/platform#5712),
//  and every Core-funded asset-lock route shows that refusal as an offer to
//  combine the coins (`CoreCoinConsolidationSheet`). Where the amount is known
//  up front, the route also checks the coins itself first, so a lock no
//  selection could fit is refused before the PIN prompt.
//
//  The policy is pure — its inputs are passed in — so
//  `AssetLockInputPolicyTests` can pin it without a wallet. `AssetLockInputLimit`
//  reads those inputs off the SDK and recognises the SDK's own refusal.
//

import Foundation
import SwiftDashSDK

/// Whether a Core-funded asset lock of a given amount fits in one transaction.
///
/// A pre-flight approximation of key-wallet's selection: asset locks are built
/// with `require_final_inputs()` and BranchAndBound, which sorts coins largest
/// first and, when no change-free match exists, accumulates them largest
/// first. So only final coins (confirmed or InstantSend-locked) are counted,
/// largest first, until they cover the amount plus the lowest fee any
/// selection of that many inputs could pay (`minimumFeeDuffs`). Then no
/// selection within the budget exists when the count is over it, so a refusal
/// is never one the SDK would have built within the cap. A lock it lets
/// through can still need more inputs — BranchAndBound may pick a change-free
/// set of many small coins — and the SDK's own refusal
/// (`PlatformWalletError.assetLockTooManyInputs`) catches that.
enum AssetLockInputPolicy {

    enum Verdict: Equatable {
        /// Few enough of the largest final coins cover the lock.
        case fits
        /// The lock needs more inputs than `inputBudget`: combine the coins first.
        case needsConsolidation
        /// The final coins cannot cover the lock at all. Left to the SDK's
        /// own insufficient-funds error, as before this check existed.
        case insufficientFunds
    }

    /// Input budget for every Core-funded asset lock: the network's hard cap
    /// (`CoinJoinShieldPlanner.maxAssetLockInputs`). A shielded lock gets the
    /// same budget: when its InstantSend proof makes the transition too large,
    /// the SDK resubmits it with a ChainLock proof (dashpay/platform#5460).
    static let platformInputBudget = CoinJoinShieldPlanner.maxAssetLockInputs

    /// Room for the asset-lock special payload (version, one credit output
    /// and its length prefix) on top of a regular two-output transaction.
    static let payloadAllowanceBytes: UInt64 = 40

    /// A Core lock's Max ceiling over `inputCount` inputs: the lock's own size (`noChangeBaseBytes` plus 148 bytes an
    /// input) and one P2PKH change output (34 bytes), at the SDK's Core fee rate. The SDK builds the lock from these
    /// inputs with or without change, so it never pays more; what it does not spend returns as change.
    static func maxLockFeeDuffs(inputCount: Int) -> UInt64 {
        SwiftDashSDKTransactionSender.fee(forBytes: noChangeBaseBytes + UInt64(inputCount) * 148 + 34)
    }

    /// The size of a one-credit asset lock without inputs and without change:
    /// key-wallet's base (version, type, locktime, counts, the burn output)
    /// plus the payload. A selection that needs no change pays only this and
    /// its inputs; any other pays more.
    static let noChangeBaseBytes: UInt64 = 81

    /// The fee of an asset lock spending `inputCount` inputs with a change
    /// output: the size model of a regular send plus the payload, at the SDK's
    /// Core fee rate. An upper estimate, used where a shortfall would cost the
    /// user a fee.
    static func estimatedFeeDuffs(inputCount: Int) -> UInt64 {
        SwiftDashSDKTransactionSender.fee(
            forBytes: SwiftDashSDKTransactionSender.estimatedSizeBytes(inputCount: inputCount)
                + payloadAllowanceBytes)
    }

    /// The lowest fee an asset lock spending `inputCount` inputs can pay at the
    /// SDK's Core fee rate: no change output (`noChangeBaseBytes`).
    static func minimumFeeDuffs(inputCount: Int) -> UInt64 {
        SwiftDashSDKTransactionSender.fee(forBytes: noChangeBaseBytes + UInt64(inputCount) * 148)
    }

    /// The verdict for locking `amountDuffs` from coins worth `utxoValues`,
    /// with the lowest fee (`minimumFeeDuffs`): the input count it finds is
    /// the fewest any selection could use.
    ///
    /// - Parameter utxoValues: the values of the FINAL coins only; the
    ///   builder never spends one that is not.
    static func verdict(utxoValues: [UInt64], amountDuffs: UInt64, inputBudget: Int) -> Verdict {
        verdict(utxoValues: utxoValues, amountDuffs: amountDuffs, inputBudget: inputBudget, fee: minimumFeeDuffs)
    }

    private static func verdict(
        utxoValues: [UInt64], amountDuffs: UInt64, inputBudget: Int, fee: (Int) -> UInt64
    ) -> Verdict {
        var total: UInt64 = 0
        for (index, value) in utxoValues.sorted(by: >).enumerated() {
            let (sum, overflow) = total.addingReportingOverflow(value)
            total = overflow ? .max : sum
            let inputCount = index + 1
            let (needed, neededOverflow) = amountDuffs.addingReportingOverflow(fee(inputCount))
            guard !neededOverflow else { return .insufficientFunds }
            if total >= needed {
                return inputCount > inputBudget ? .needsConsolidation : .fits
            }
        }
        return .insufficientFunds
    }

    /// The Core miner fee of an asset lock of `amountDuffs` funded from coins
    /// worth `utxoValues`, priced the way key-wallet's selection falls back to
    /// accumulating: the fewest of the largest coins that cover the lock
    /// without change. With a change output (`estimatedFeeDuffs`) when the
    /// change would clear dust; otherwise the whole surplus goes to miners.
    /// Nil when the coins cannot cover the lock.
    ///
    /// An estimate: a change-free match of other coins can pay a different
    /// fee. The SDK refuses a build whose fee is above the one confirmed.
    static func lockFeeDuffs(utxoValues: [UInt64], amountDuffs: UInt64) -> UInt64? {
        var total: UInt64 = 0
        for (index, value) in utxoValues.sorted(by: >).enumerated() {
            let (sum, overflow) = total.addingReportingOverflow(value)
            total = overflow ? .max : sum
            let inputCount = index + 1
            let (needed, neededOverflow) = amountDuffs.addingReportingOverflow(minimumFeeDuffs(inputCount: inputCount))
            guard !neededOverflow else { return nil }
            guard total >= needed else { continue }
            let surplus = total - amountDuffs
            let changeFee = estimatedFeeDuffs(inputCount: inputCount)
            if surplus > changeFee, surplus - changeFee > dustThresholdDuffs { return changeFee }
            return surplus
        }
        return nil
    }

    /// The largest asset lock coins worth `utxoValues` can fund, with no
    /// change output: the best of the largest-first selections `lockFeeDuffs`
    /// prices, so a lock has a fee quote exactly when it is at most this. A
    /// coin worth less than its own input fee lowers the sum of all coins, so
    /// it is left out.
    static func maxLockDuffs(utxoValues: [UInt64]) -> UInt64 {
        var total: UInt64 = 0
        var best: UInt64 = 0
        for (index, value) in utxoValues.sorted(by: >).enumerated() {
            let (sum, overflow) = total.addingReportingOverflow(value)
            total = overflow ? .max : sum
            let fee = minimumFeeDuffs(inputCount: index + 1)
            if total > fee { best = max(best, total - fee) }
        }
        return best
    }

    /// Change at or below this is not created: key-wallet gives it to miners.
    static let dustThresholdDuffs: UInt64 = 546

    /// The verdict for a whole-balance drain, which spends every final coin.
    static func drainVerdict(finalCount: Int, inputBudget: Int) -> Verdict {
        guard finalCount > 0 else { return .insufficientFunds }
        return finalCount > inputBudget ? .needsConsolidation : .fits
    }

    /// The verdict for a lock of `amountDuffs` (nil: a whole-balance drain)
    /// once the Core consolidation has combined the `combinable` coins — the
    /// final coins of BIP44 account 0, the only account it spends. The other
    /// final coins (`other`) stay as they are. The lock is priced with a
    /// change output (`estimatedFeeDuffs`): the combined coin is usually
    /// larger than the amount, and Combine must not be offered for a lock
    /// that would then fall short.
    static func verdictAfterCombining(
        combinable: [UInt64], other: [UInt64], amountDuffs: UInt64?, inputBudget: Int
    ) -> Verdict {
        let values = other + combinedValues(combinable)
        guard let amountDuffs else {
            return drainVerdict(finalCount: values.count, inputBudget: inputBudget)
        }
        return verdict(utxoValues: values, amountDuffs: amountDuffs, inputBudget: inputBudget, fee: estimatedFeeDuffs)
    }

    /// The fee of combining `coinCount` coins: one transaction per chunk
    /// (`combinedValues`), each priced like a regular send. An upper estimate:
    /// the consolidation has one output, not two.
    static func consolidationFeeDuffs(coinCount: Int) -> UInt64 {
        guard coinCount >= 2 else { return 0 }
        return SwiftDashSDKTransactionSender.balancedChunks(
            Array(repeating: 0, count: coinCount), maxPerChunk: SwiftDashSDKTransactionSender.maxInputsPerSweep
        ).reduce(0) { $0 + SwiftDashSDKTransactionSender.estimatedFee(inputCount: $1.count) }
    }

    /// The coins the consolidation leaves for `values`: one per transaction
    /// (`SwiftDashSDKTransactionSender.maxInputsPerSweep` inputs at most),
    /// each worth its inputs less the transaction's fee. Fewer than two coins
    /// are not combined.
    static func combinedValues(_ values: [UInt64]) -> [UInt64] {
        guard values.count >= 2 else { return values }
        return SwiftDashSDKTransactionSender.balancedChunks(
            values, maxPerChunk: SwiftDashSDKTransactionSender.maxInputsPerSweep
        ).map { chunk in
            let total = chunk.reduce(UInt64(0)) { sum, value in
                let (next, overflow) = sum.addingReportingOverflow(value)
                return overflow ? .max : next
            }
            let fee = SwiftDashSDKTransactionSender.estimatedFee(inputCount: chunk.count)
            return total > fee ? total - fee : 0
        }
    }
}

/// The asset-lock input limit as the app meets it: the pre-check over the
/// wallet's coins, and the SDK's refusal of a lock over the cap.
enum AssetLockInputLimit {

    /// One lock to check: `amountDuffs` is what coin selection must cover
    /// (nil for a whole-balance drain), within `inputBudget` inputs.
    struct Check: Equatable {
        let amountDuffs: UInt64?
        let inputBudget: Int

        static func drain(inputBudget: Int) -> Check {
            Check(amountDuffs: nil, inputBudget: inputBudget)
        }
    }

    /// The input limit, as the pre-check or a route that caught the SDK's
    /// refusal reports it. `check` is the refused lock, re-checked once the
    /// coins are combined. `delivery` is the class Rust gave the SDK's
    /// refusal (a resumed lock over the cap may have been sent); nil for the
    /// app's own pre-check and for a refusal reported without one.
    struct TooManyInputsError: LocalizedError {
        let check: Check
        var delivery: PlatformPaymentDelivery?

        var errorDescription: String? { AssetLockInputLimit.message }
    }

    static var title: String {
        String(localized: "Too many coins for one transfer",
            comment: "Internal transfer and Send: alert title when a transfer to Platform would use more coins (separate wallet inputs) than the network allows.")
    }

    static var message: String {
        String(
            localized: "This transfer needs more separate coins than the network accepts in one transfer. Combine your coins first (a small network fee applies), then try again.",
            comment: "Internal transfer and Send: alert when a transfer to Platform needs too many coins (wallet inputs). Combine = merge small coins into one.")
    }

    /// Whether `error` is the asset-lock input limit — the SDK's typed refusal
    /// (FFI code 60) or `TooManyInputsError` — directly or wrapped by one of
    /// the coordinators that report it. An SDK refusal the wallet classes as a
    /// payment that may have left (a resumed tracked lock) is not: combining
    /// coins and trying again could fund a second lock, and neither is one it
    /// does not class (it proves nothing sent: `SpendFailureProof`).
    static func isTooManyInputs(_ error: Error) -> Bool {
        let inner = innermost(error)
        if inner is TooManyInputsError { return true }
        guard case PlatformWalletError.assetLockTooManyInputs = inner, let refusal = inner as? PlatformWalletError else {
            return false
        }
        return refusal.delivery == .notSent
    }

    /// The lock to re-check once the coins are combined, when `error` is the
    /// input limit: the one the refusal carries, else — an SDK refusal no
    /// route mapped — a whole-balance drain within the network's cap.
    static func check(for error: Error) -> Check? {
        guard isTooManyInputs(error) else { return nil }
        return (innermost(error) as? TooManyInputsError)?.check
            ?? .drain(inputBudget: AssetLockInputPolicy.platformInputBudget)
    }

    /// The error the coordinators' wrappers carry, unwrapped all the way.
    /// `ShieldedTransferCoordinator.failureMessage(for:sentNothing:)` unwraps the
    /// recipient-mismatch refusal through it too.
    static func innermost(_ error: Error) -> Error {
        switch error {
        case ShieldedTransferCoordinator.CoordinatorError.transferFailed(let underlying):
            return innermost(underlying)
        case let wrapped as DWIdentityRegistrationCoordinator.CoordinatorError:
            switch wrapped {
            case .identityRegistration(let underlying), .identityTopUp(let underlying), .purchase(let underlying):
                return innermost(underlying)
            default:
                return wrapped
            }
        default:
            return error
        }
    }

    /// Runs `work`, the SDK call that builds the lock `check` describes, and
    /// reports the SDK's input-limit refusal as `TooManyInputsError`, so the
    /// surface can re-check that lock after combining coins.
    /// A refusal the wallet classes as a payment that may have left is thrown
    /// as it came, so its class reaches the caller.
    static func mappingRefusal<T>(_ check: Check, _ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch let refusal as PlatformWalletError {
            guard case .assetLockTooManyInputs = refusal, refusal.delivery == .notSent else { throw refusal }
            throw TooManyInputsError(check: check, delivery: refusal.delivery)
        }
    }

    /// `error`'s text, with the shared explanation for the input limit.
    static func userMessage(for error: Error) -> String {
        isTooManyInputs(error) ? message : error.localizedDescription
    }

    /// The verdict for `check` over the wallet's pooled Core coins, or nil
    /// when no wallet is bound or its coins cannot be read — then the caller
    /// goes ahead and the SDK decides, as before this check existed.
    @MainActor
    static func verdict(for check: Check) -> AssetLockInputPolicy.Verdict? {
        guard let utxos = SwiftDashSDKTransactionSender.pooledSpendableUtxos() else { return nil }
        let finalValues = utxos.filter(\.isFinal).map(\.valueDuffs)
        let verdict: AssetLockInputPolicy.Verdict
        if let amountDuffs = check.amountDuffs {
            verdict = AssetLockInputPolicy.verdict(
                utxoValues: finalValues, amountDuffs: amountDuffs, inputBudget: check.inputBudget)
        } else {
            verdict = AssetLockInputPolicy.drainVerdict(finalCount: finalValues.count, inputBudget: check.inputBudget)
        }
        DWLogger.log(
            "🔒 ASSET-LOCK-INPUTS :: amount=\(check.amountDuffs == nil ? "drain" : "<private>") budget=\(check.inputBudget) "
                + "coins=\(utxos.count) final=\(finalValues.count) verdict=\(verdict)",
            className: "AssetLockInputLimit")
        return verdict
    }

    /// The estimated fee of combining the coins (`CoreCoinConsolidationSheet`)
    /// when that would let `check` fit: the BIP44 account has at least two
    /// final coins, and the lock fits once they are one
    /// (`verdictAfterCombining`). Nil when it would not, or when the wallet's
    /// coins cannot be read.
    @MainActor
    static func combiningFeeToFit(_ check: Check) -> UInt64? {
        guard let utxos = SwiftDashSDKTransactionSender.pooledSpendableUtxos() else { return nil }
        let finals = utxos.filter(\.isFinal)
        let combinable = finals.filter(\.isCombinable).map(\.valueDuffs)
        guard combinable.count >= 2 else { return nil }
        let verdict = AssetLockInputPolicy.verdictAfterCombining(
            combinable: combinable,
            other: finals.filter { !$0.isCombinable }.map(\.valueDuffs),
            amountDuffs: check.amountDuffs,
            inputBudget: check.inputBudget)
        DWLogger.log(
            "🔒 ASSET-LOCK-INPUTS :: after combining \(combinable.count) BIP44 coin(s): verdict=\(verdict)",
            className: "AssetLockInputLimit")
        guard verdict == .fits else { return nil }
        return AssetLockInputPolicy.consolidationFeeDuffs(coinCount: combinable.count)
    }

    /// Throws `TooManyInputsError` when `check` needs more inputs than its
    /// budget. Any other verdict goes ahead: the SDK reports a shortfall itself.
    @MainActor
    static func requireFits(_ check: Check) throws {
        if verdict(for: check) == .needsConsolidation {
            throw TooManyInputsError(check: check)
        }
    }
}

/// The Core miner fee a confirmation shows for a Core-funded asset lock, and
/// passes to the SDK as the lock's fee ceiling.
///
/// `AssetLockInputPolicy.lockFeeDuffs` estimates it. When the SDK refuses a
/// lock because its own selection pays more
/// (`PlatformWalletError.assetLockFeeAboveCeiling`), the fee it reported is
/// kept for that lock value over the same coins, so the next confirmation
/// shows it and a build at that ceiling goes through.
@MainActor
enum AssetLockFeeQuote {

    private struct Reported: Equatable {
        let lockDuffs: UInt64
        let finalCoinValues: [UInt64]
        let feeDuffs: UInt64
    }

    private static var reported: Reported?

    /// The fee to confirm for a lock of `lockDuffs` from the final pooled
    /// coins. Nil when the coins cannot be read or cannot cover the lock.
    static func feeDuffs(lockDuffs: UInt64) -> UInt64? {
        guard let values = finalPooledCoinValues() else { return nil }
        return feeDuffs(lockDuffs: lockDuffs, finalCoinValues: values)
    }

    static func feeDuffs(lockDuffs: UInt64, finalCoinValues: [UInt64]) -> UInt64? {
        if let reported, reported.lockDuffs == lockDuffs,
           reported.finalCoinValues == finalCoinValues.sorted(by: >) {
            return reported.feeDuffs
        }
        return AssetLockInputPolicy.lockFeeDuffs(utxoValues: finalCoinValues, amountDuffs: lockDuffs)
    }

    /// Keeps the fee the SDK reported when it refused a lock of `lockDuffs`
    /// built from the coins the wallet holds now.
    static func recordRefusal(lockDuffs: UInt64, feeDuffs: UInt64) {
        guard let values = finalPooledCoinValues() else {
            reported = nil
            return
        }
        recordRefusal(lockDuffs: lockDuffs, feeDuffs: feeDuffs, finalCoinValues: values)
    }

    static func recordRefusal(lockDuffs: UInt64, feeDuffs: UInt64, finalCoinValues: [UInt64]) {
        reported = Reported(lockDuffs: lockDuffs, finalCoinValues: finalCoinValues.sorted(by: >), feeDuffs: feeDuffs)
    }

    /// What a lock costs on the pooled coins now: the one answer Confirm and Send's Max read for a Core lock.
    enum Answer: Equatable {
        case priced(feeDuffs: UInt64)
        /// No coins, final or not, fund the lock.
        case cannotCover
        /// Only coins still waiting for their confirmations would fund it: `confirmingDuffs` of them.
        case coversOnceFinal(confirmingDuffs: UInt64)
        /// The coins could not be read.
        case unreadable
    }

    static func quote(lockDuffs: UInt64) -> Answer {
        guard let coins = pooledCoins() else { return .unreadable }
        if let fee = feeDuffs(lockDuffs: lockDuffs, finalCoinValues: coins.finalValues) { return .priced(feeDuffs: fee) }
        guard coins.fundsOnceFinal(lockDuffs: lockDuffs) else { return .cannotCover }
        return .coversOnceFinal(confirmingDuffs: coins.confirmingDuffs)
    }

    /// A Core lock's Max after `platformFeeDuffs`, by one model for Send, Confirm and the ceiling: every final coin,
    /// less the Platform fee and `AssetLockInputPolicy.maxLockFeeDuffs` for that many inputs.
    enum MaxAnswer: Equatable {
        case max(amountDuffs: UInt64, feeDuffs: UInt64)
        /// Coins still confirming would fund a larger Max (or the only one): no Max until they are final.
        case coversOnceFinal(confirmingDuffs: UInt64, nothingUsableYet: Bool)
        case cannotCover
        case unreadable
        /// The Max would spend more final coins than one asset lock may (`AssetLockInputPolicy.platformInputBudget`),
        /// which the send refuses (`AssetLockInputLimit.requireFits`): no Max.
        case tooManyInputs
    }

    nonisolated static func maxLock(coins: PooledCoins?, platformFeeDuffs: UInt64) -> MaxAnswer {
        guard let coins else { return .unreadable }
        func amount(_ values: [UInt64]) -> (amount: UInt64, fee: UInt64)? {
            let fee = AssetLockInputPolicy.maxLockFeeDuffs(inputCount: values.count)
            let total = values.reduce(UInt64(0)) { $0.addingReportingOverflow($1).partialValue }
            let (cost, overflow) = fee.addingReportingOverflow(platformFeeDuffs)
            guard !values.isEmpty, !overflow, total > cost else { return nil }
            return (total - cost, fee)
        }
        let final = amount(coins.finalValues)
        // While coins still confirming would make the Max larger, no Max is offered: waiting is why, as on the old
        // Send. A Max counts final coins only when every coin that adds to it is final.
        if let all = amount(coins.allValues), all.amount > final?.amount ?? 0 {
            // Waiting is no answer when the Max once every coin is final would be over the input budget.
            guard coins.allValues.count <= AssetLockInputPolicy.platformInputBudget else { return .tooManyInputs }
            return .coversOnceFinal(
                confirmingDuffs: coins.confirmingDuffs,
                nothingUsableYet: final == nil)
        }
        guard let final else { return .cannotCover }
        // The Max spends every final coin, so it is a lock the send would refuse once they are over the input budget.
        guard coins.finalValues.count <= AssetLockInputPolicy.platformInputBudget else { return .tooManyInputs }
        return .max(amountDuffs: final.amount, feeDuffs: final.fee)
    }

    /// The fee the SDK reported in a fee-ceiling refusal, or nil for any other error.
    nonisolated static func refusedFeeDuffs(_ error: Error) -> UInt64? {
        guard case PlatformWalletError.assetLockFeeAboveCeiling(let feeDuffs, _, _) = error else { return nil }
        return feeDuffs
    }

    /// The values of the pooled coins an asset lock may spend (final only).
    static func finalPooledCoinValues() -> [UInt64]? {
        pooledCoins()?.finalValues
    }

    /// One read of the pooled coins: the final ones an asset lock spends now,
    /// and all of them, which it can spend once they are final.
    struct PooledCoins: Equatable {
        let finalValues: [UInt64]
        let allValues: [UInt64]

        /// Whether these coins fund a lock of `lockDuffs`, miner fee
        /// included, once every one of them is final: what waiting for
        /// confirmations can make possible.
        func fundsOnceFinal(lockDuffs: UInt64) -> Bool {
            lockDuffs <= AssetLockInputPolicy.maxLockDuffs(utxoValues: allValues)
        }

        /// The coins still waiting for their confirmations.
        var confirmingDuffs: UInt64 { allValues.reduce(0, +) - finalValues.reduce(0, +) }
    }

    /// The pooled coins, or nil when they cannot be read.
    static func pooledCoins() -> PooledCoins? {
        guard let coins = SwiftDashSDKTransactionSender.pooledSpendableUtxos() else { return nil }
        return PooledCoins(finalValues: coins.filter(\.isFinal).map(\.valueDuffs), allValues: coins.map(\.valueDuffs))
    }

    #if DEBUG
    static func resetForTesting() { reported = nil }
    #endif
}

/// Whether a failed spend proves that nothing left the wallet. A failure Rust
/// classes as a payment that may have left or a lock it holds
/// (`PlatformPaymentDelivery` other than `.notSent`) never does, whenever it
/// came: Rust's class outranks the app's own reading of where the attempt was.
/// Otherwise, before the spend call nothing can have. After it, only the class
/// Rust gave the failure proves it (`.notSent`), never a list of error cases,
/// or the app's own refusal raised before its SDK call
/// (`PlatformAddressSyncCoordinator.SendError.isRaisedBeforeItsSDKCall`);
/// an unclassified failure may have sent. Neither does a not-sent refusal that
/// another payment may have caused (`PlatformWalletError.mayBeBlockedByAnotherPayment`):
/// that payment may be this same one and may still pay the recipient, so every
/// screen shows it in progress (ADR-0040). One such refusal is exact and proves it: a registration or top-up refused
/// beside an earlier unfinished asset lock (`UnfinishedLocksRefusal`) names that lock, so it is read before the class,
/// which may be the earlier lock's `.lockHeld`.
enum SpendFailureProof {
    static func sentNothing(_ error: Error, afterSpendCall: Bool) -> Bool {
        if UnfinishedLocksRefusal.isRefusal(error) { return true }
        if let delivery = rustClass(of: error)?.delivery, delivery != .notSent { return false }
        guard afterSpendCall else { return true }
        switch AssetLockInputLimit.innermost(error) {
        case let refusal as PlatformWalletError:
            return refusal.delivery == .notSent && !refusal.mayBeBlockedByAnotherPayment
        case let refusal as AssetLockInputLimit.TooManyInputsError:
            return refusal.delivery == .notSent
        // The app's own refusal, raised before its SDK call (an unready coordinator, an address it cannot resolve).
        case let refusal as PlatformAddressSyncCoordinator.SendError:
            return refusal.isRaisedBeforeItsSDKCall
        // The app's refusals of a Platform address by the network's version, raised before their SDK call; the network's
        // own refusal of a retired type, which moved no credits, reads as the same `Refusal`.
        case is PlatformRecipientPolicy.OwnFundingRefusal, is PlatformRecipientPolicy.Refusal:
            return true
        default:
            return false
        }
    }

    /// What Rust says about a failed payment, and nothing about which refusal it is: readers of the class use this,
    /// readers of the case use `AssetLockInputLimit.innermost`.
    struct RustClass {
        /// nil when Rust gave no class.
        let delivery: PlatformPaymentDelivery?
        let isRetryable: Bool
        let mayBeBlockedByAnotherPayment: Bool
    }

    /// The class of the SDK failure `error` carries, through every wrapper of the coordinators: the ones `innermost`
    /// unwraps and the failed reads the coordinator wraps (a drain preview, a Platform shield preflight), whose case
    /// readers keep the wrapper. nil for a failure that is not the SDK's.
    static func rustClass(of error: Error) -> RustClass? {
        switch AssetLockInputLimit.innermost(error) {
        case let refusal as PlatformWalletError:
            return RustClass(delivery: refusal.delivery, isRetryable: refusal.isRetryable,
                             mayBeBlockedByAnotherPayment: refusal.mayBeBlockedByAnotherPayment)
        case let refusal as AssetLockInputLimit.TooManyInputsError:
            return RustClass(delivery: refusal.delivery, isRetryable: false, mayBeBlockedByAnotherPayment: false)
        case ShieldedTransferCoordinator.CoordinatorError.drainPreviewUnreadable(let underlying),
             ShieldedTransferCoordinator.CoordinatorError.platformShieldPreflightFailed(let underlying):
            return rustClass(of: underlying)
        default:
            return nil
        }
    }
}

/// What a payment screen says after a failure that did not prove nothing was
/// sent: the payment may have gone out. The failure's own text can say that
/// nothing was sent or invite another try, so it gives way here.
enum PossibleSendText {
    static var message: String {
        String(
            localized: "The transfer may have been submitted, but its result could not be confirmed. Wait for the wallet to sync and check your balances and history before making another transfer.",
            comment: "A payment's result is unknown: it may have been sent")
    }

    /// `isHeldRefusal`: the network refused the payment and `text` says that
    /// its funds stay held.
    static func failure(_ text: String, sentNothing: Bool, isHeldRefusal: Bool = false) -> String {
        sentNothing || isHeldRefusal ? text : message
    }
}
