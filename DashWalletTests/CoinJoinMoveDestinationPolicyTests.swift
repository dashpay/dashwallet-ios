//
//  CoinJoinMoveDestinationPolicyTests.swift
//  DashWalletTests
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

import XCTest
@testable import dashpay
import SwiftDashSDK

/// Pins the one policy that decides what all three "move mixed coins" surfaces
/// offer — the post-sync popup and the durable Settings / Tools rows. The
/// numbers it encodes (credits → duffs, the fee reserve, the ×2 headroom) are
/// invisible in the UI, and getting them wrong either hides the Shielded route
/// from a wallet that could use it or offers a drain that cannot pay its fee.
final class CoinJoinMoveDestinationPolicyTests: XCTestCase {

    /// 200 000 credits = 200 duffs of pool fee. With 3 coins the transaction is
    /// 10 + 3 × 148 + 2 × 34 = 522 bytes, 52 200 duffs at 100 duffs per byte,
    /// so the floor is (200 + 52 200) × 2 = 104 800 duffs.
    private let poolFeeCredits: UInt64 = 200_000
    private let inputCount = 3
    private var floorDuffs: UInt64 {
        (poolFeeCredits / 1000 + CoinJoinMoveDestinationPolicy.l1FeeAllowanceDuffs(inputCount: inputCount)) * 2
    }

    private func shieldedAvailable(
        hasShieldedAddress: Bool = true,
        poolFeeCredits: UInt64? = 200_000,
        inputCount: Int = 3,
        balanceDuffs: UInt64
    ) -> Bool {
        CoinJoinMoveDestinationPolicy.shieldedDestinationAvailable(
            hasShieldedAddress: hasShieldedAddress,
            poolFeeCredits: poolFeeCredits,
            inputCount: inputCount,
            balanceDuffs: balanceDuffs)
    }

    // MARK: - Shielded viability

    func testNoShieldedAddressIsNeverAvailableHoweverLargeTheBalance() {
        XCTAssertFalse(shieldedAvailable(hasShieldedAddress: false, balanceDuffs: 100 * 100_000_000))
    }

    func testMissingPoolFeeEstimateFailsClosed() {
        XCTAssertFalse(shieldedAvailable(poolFeeCredits: nil, balanceDuffs: 100 * 100_000_000))
    }

    func testFloorAtTheSDKRate() {
        XCTAssertEqual(floorDuffs, 104_800)
    }

    func testBalanceBelowTheEconomicFloorIsUnavailable() {
        XCTAssertFalse(shieldedAvailable(balanceDuffs: floorDuffs - 1))
    }

    func testBalanceExactlyAtTheEconomicFloorIsAvailable() {
        XCTAssertTrue(shieldedAvailable(balanceDuffs: floorDuffs))
    }

    func testBalanceAboveTheEconomicFloorIsAvailable() {
        XCTAssertTrue(shieldedAvailable(balanceDuffs: floorDuffs + 1))
    }

    func testZeroBalanceIsUnavailable() {
        XCTAssertFalse(shieldedAvailable(balanceDuffs: 0))
    }

    /// A single mixed coin of 0.1 DASH can be shielded: the floor follows the
    /// coins being spent, not a worst-case reserve.
    func testSingleSmallCoinCanBeShielded() {
        XCTAssertTrue(shieldedAvailable(inputCount: 1, balanceDuffs: 10_000_000))
    }

    /// More coins cost more to spend, so the same balance can fall below the floor.
    func testFloorGrowsWithTheCoinCount() {
        let balance: UInt64 = 1_000_000
        XCTAssertTrue(shieldedAvailable(inputCount: 3, balanceDuffs: balance))
        XCTAssertFalse(shieldedAvailable(inputCount: 40, balanceDuffs: balance))
    }

    /// Pins the conversion and the headroom factor against a second fee value,
    /// so a change to either arithmetic fails here rather than in the field.
    func testFloorTracksThePoolFeeInCreditsNotDuffs() {
        // 1 000 000 credits = 1 000 duffs → floor (1 000 + 52 200) × 2 = 106 400.
        let floor: UInt64 = (1_000_000 / 1000 + CoinJoinMoveDestinationPolicy.l1FeeAllowanceDuffs(inputCount: 3)) * 2
        XCTAssertEqual(floor, 106_400)
        XCTAssertFalse(shieldedAvailable(poolFeeCredits: 1_000_000, balanceDuffs: floor - 1))
        XCTAssertTrue(shieldedAvailable(poolFeeCredits: 1_000_000, balanceDuffs: floor))
    }

    // MARK: - Transparent move

    /// One output and one input per coin, at 100 duffs per byte: 3 coins are
    /// 10 + 3 × 148 + 34 = 488 bytes, 48 800 duffs.
    func testMoveSpendsEveryCoinThatPaysItsWay() {
        let plan = SwiftDashSDKTransactionSender.planCoinJoinMove(values: [500_000, 300_000, 200_000])
        XCTAssertEqual(plan.spent, [0, 1, 2])
        XCTAssertEqual(plan.feeDuffs, 48_800)
        XCTAssertEqual(plan.receivedDuffs, 951_200)
    }

    /// Coins whose transaction cannot pay its fee and a dust-free output are not
    /// moved at all, so no fee is shown that nobody pays.
    func testMoveOfCoinsWorthLessThanTheirFeeSpendsNothing() {
        let plan = SwiftDashSDKTransactionSender.planCoinJoinMove(values: Array(repeating: 10_000, count: 10))
        XCTAssertEqual(plan.spent, [])
        XCTAssertEqual(plan.feeDuffs, 0)
        XCTAssertEqual(plan.receivedDuffs, 0)
    }

    /// key-wallet's drain needs a payout above the dust threshold (546): a
    /// one-coin chunk worth its fee (19 200 duffs) plus 546 is not moved, one
    /// worth a duff more is.
    func testMoveNeedsAPayoutAboveTheDustThreshold() {
        let fee: UInt64 = 19_200
        let atDust = SwiftDashSDKTransactionSender.planCoinJoinMove(values: [fee + 546])
        XCTAssertEqual(atDust.spent, [])
        XCTAssertEqual(atDust.receivedDuffs, 0)
        let aboveDust = SwiftDashSDKTransactionSender.planCoinJoinMove(values: [fee + 547])
        XCTAssertEqual(aboveDust.spent, [0])
        XCTAssertEqual(aboveDust.feeDuffs, fee)
        XCTAssertEqual(aboveDust.receivedDuffs, 547)
    }

    /// Each sweep chunk pays its own fee: a chunk that cannot is left out, and
    /// the rest is chunked again as the sweep will chunk it.
    func testMoveLeavesOutAChunkThatCannotPayItsFee() {
        let values = Array(repeating: UInt64(1_000_000), count: 251) + Array(repeating: UInt64(100), count: 250)
        let plan = SwiftDashSDKTransactionSender.planCoinJoinMove(values: values)
        XCTAssertEqual(plan.spent, Array(0..<251))
        XCTAssertEqual(plan.feeDuffs, 3_719_200)
        XCTAssertEqual(plan.receivedDuffs, 251_000_000 - 3_719_200)
    }

    /// A move that cannot be priced, or cannot move anything, says so instead of
    /// showing figures.
    func testUnpricedOrEmptyMoveExplainsItself() {
        let unread = CoinJoinMoveDestinationPolicy.transparentMoveText(nil)
        let empty = CoinJoinMoveDestinationPolicy.transparentMoveText(
            .init(binding: .init(walletId: Data([1]), network: .testnet), outpoints: [],
                  feeDuffs: 0, receivedDuffs: 0, leftBehindDuffs: 100_000))
        XCTAssertNotEqual(unread, empty)
        XCTAssertFalse(unread.contains("≈"))
        XCTAssertFalse(empty.contains("≈"))
    }

    // MARK: - Durable menu rows

    func testMenuRowNeedsBothALeftoverAndAFinishedSync() {
        XCTAssertTrue(CoinJoinMoveDestinationPolicy.menuRowAvailable(hasLeftover: true, isChainSynced: true))
        XCTAssertFalse(CoinJoinMoveDestinationPolicy.menuRowAvailable(hasLeftover: true, isChainSynced: false))
        XCTAssertFalse(CoinJoinMoveDestinationPolicy.menuRowAvailable(hasLeftover: false, isChainSynced: true))
        XCTAssertFalse(CoinJoinMoveDestinationPolicy.menuRowAvailable(hasLeftover: false, isChainSynced: false))
    }

    func testEligibleBalanceOpensTheDestinationChoice() {
        XCTAssertEqual(
            CoinJoinMoveDestinationPolicy.menuRoute(isChainSynced: true, shieldedAvailable: true),
            .destinationChoice)
    }

    func testIneligibleBalanceOpensTheTransparentConfirmation() {
        XCTAssertEqual(
            CoinJoinMoveDestinationPolicy.menuRoute(isChainSynced: true, shieldedAvailable: false),
            .transparentConfirmation)
    }

    /// The regression that matters most: an unfinished sync must open nothing.
    /// Mapping it to the transparent confirmation would move mixed coins into
    /// the spendable balance — undoing the user's mixing — on the strength of a
    /// balance the scan is still discovering.
    func testUnfinishedSyncOpensNothingRatherThanTheTransparentFallback() {
        XCTAssertNil(CoinJoinMoveDestinationPolicy.menuRoute(isChainSynced: false, shieldedAvailable: false))
        XCTAssertNil(CoinJoinMoveDestinationPolicy.menuRoute(isChainSynced: false, shieldedAvailable: true))
    }
}

/// Pins the CoinJoin → Shielded input planning (ticket 32500): an asset lock
/// may spend at most 100 inputs, and its shield transition with an InstantSend
/// proof outgrows Platform's 20 480-byte limit from about 65, so an account
/// above 50 is consolidated onto one of its own addresses first, and the drain
/// waits for final inputs.
final class CoinJoinShieldPlannerTests: XCTestCase {

    // MARK: utxoReadIsUsable

    func testNoAccountsAtAllIsAFailedRead() {
        XCTAssertFalse(CoinJoinShieldPlanner.utxoReadIsUsable(accountCount: 0, accountBalanceIsZero: nil, utxoCount: 0))
    }

    func testWalletWithoutACoinJoinAccountReadsAsEmpty() {
        XCTAssertTrue(CoinJoinShieldPlanner.utxoReadIsUsable(accountCount: 3, accountBalanceIsZero: nil, utxoCount: 0))
    }

    func testNoUtxosBehindANonZeroBalanceIsAFailedRead() {
        XCTAssertFalse(CoinJoinShieldPlanner.utxoReadIsUsable(accountCount: 3, accountBalanceIsZero: false, utxoCount: 0))
    }

    func testEmptyAccountWithZeroBalanceIsUsable() {
        XCTAssertTrue(CoinJoinShieldPlanner.utxoReadIsUsable(accountCount: 3, accountBalanceIsZero: true, utxoCount: 0))
    }

    func testUtxosBehindABalanceAreUsable() {
        XCTAssertTrue(CoinJoinShieldPlanner.utxoReadIsUsable(accountCount: 3, accountBalanceIsZero: false, utxoCount: 104))
    }

    // MARK: nextStep

    func testEmptyAccountHasNothingToMove() {
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 0, finalCount: 0), .nothingToMove)
    }

    func testThresholdIsBelowBothLimits() {
        XCTAssertEqual(CoinJoinShieldPlanner.maxAssetLockInputs, 100)
        XCTAssertEqual(CoinJoinShieldPlanner.consolidationThreshold, 50)
        // Below ~65 inputs, where an IS-proof transition passes 20 480 bytes.
        XCTAssertLessThan(CoinJoinShieldPlanner.consolidationThreshold, 65)
    }

    func testAtTheThresholdDrainsDirectly() {
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 50, finalCount: 50), .drain)
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 1, finalCount: 1), .drain)
    }

    func testJustOverTheThresholdConsolidates() {
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 51, finalCount: 51), .consolidate)
    }

    /// 65–100 coins: Core would accept the asset lock, but its shield
    /// transition with an InstantSend proof is too large for Platform.
    func testCoreAcceptableButTransitionTooLargeConsolidates() {
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 65, finalCount: 65), .consolidate)
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 100, finalCount: 100), .consolidate)
    }

    /// The ticket's wallet: 104 mixed coins, one over-cap drain refused by
    /// Core as `assetlocktx-too-many-inputs`.
    func testOverTheCapConsolidates() {
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 101, finalCount: 101), .consolidate)
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 104, finalCount: 104), .consolidate)
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 2_000, finalCount: 2_000), .consolidate)
        // More than one round: 51 outputs, consolidated again next time.
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 25_100, finalCount: 25_100), .consolidate)
    }

    /// The consolidation spends final UTXOs only; it runs around up to 49
    /// pending ones, which plus one output fit under the threshold.
    func testOverTheThresholdConsolidatesAroundFewPendingCoins() {
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 104, finalCount: 55), .consolidate)
        // The smallest round: 2 final inputs into 1 output, 49 + 1 = 50.
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 51, finalCount: 2), .consolidate)
        // 600 final make 2 outputs, 49 + 2 = 51: the next attempt's round is
        // the smallest one above.
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 649, finalCount: 600), .consolidate)
        // A single pending coin does not block a multi-round consolidation.
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 25_001, finalCount: 25_000), .consolidate)
    }

    /// The outpoint set the consolidation hands the sweep holds only final
    /// rows, and the sweep's filter keeps exactly those.
    func testSweepInputsKeepOnlyTheFinalOutpoints() {
        typealias Sender = SwiftDashSDKTransactionSender
        let final = Sender.CoinJoinUtxoState.Entry(txid: Data([0xaa]), vout: 0, valueDuffs: 1_000, isFinal: true)
        let pending = Sender.CoinJoinUtxoState.Entry(txid: Data([0xaa]), vout: 1, valueDuffs: 1_000, isFinal: false)
        let state = Sender.CoinJoinUtxoState(
            binding: Sender.CoinJoinWalletBinding(walletId: Data([1]), network: .testnet),
            entries: [final, pending])
        let late = Sender.CoinJoinOutpoint(txid: Data([0xbb]), vout: 0)
        let rows = [final.outpoint, pending.outpoint, late]

        XCTAssertEqual(Sender.sweepInputs(rows, restrictedTo: state.finalOutpoints) { $0 }, [final.outpoint])
        XCTAssertEqual(Sender.sweepInputs(rows, restrictedTo: nil) { $0 }, rows)
    }

    func testOverTheThresholdWithTooManyPendingCoinsIsBlocked() {
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 104, finalCount: 54), .blockedByPending(pending: 50))
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 2_000, finalCount: 0), .blockedByPending(pending: 2_000))
        XCTAssertTrue(CoinJoinShieldPlanner.Step.blockedByPending(pending: 50).isBlockedByPending)
        XCTAssertFalse(CoinJoinShieldPlanner.Step.awaitFinality(pending: 50).isBlockedByPending)
    }

    /// After a consolidation the output is not final until InstantSend locks
    /// it; draining then would lock nothing (or only the final remainder).
    func testUnderTheCapWithPendingCoinsWaits() {
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 1, finalCount: 0), .awaitFinality(pending: 1))
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 3, finalCount: 1), .awaitFinality(pending: 2))
    }

    func testFinalCountAboveCountIsClamped() {
        XCTAssertEqual(CoinJoinShieldPlanner.nextStep(utxoCount: 2, finalCount: 5), .drain)
    }

    // MARK: isFinal

    func testMinedUtxoIsFinal() {
        XCTAssertTrue(CoinJoinShieldPlanner.isFinal(height: 2_556_386, txid: Data([1]), instantLockedTxids: []))
    }

    func testInstantLockedUtxoIsFinal() {
        XCTAssertTrue(CoinJoinShieldPlanner.isFinal(height: 0, txid: Data([1]), instantLockedTxids: [Data([1])]))
    }

    func testMempoolUtxoIsNotFinal() {
        XCTAssertFalse(CoinJoinShieldPlanner.isFinal(height: 0, txid: Data([1]), instantLockedTxids: [Data([2])]))
    }

    // MARK: consolidationSettled

    func testConsolidationSettledNeedsAFinalOutputPerTransaction() {
        let a = Data([0xaa]), b = Data([0xbb]), other = Data([0xcc])
        XCTAssertFalse(CoinJoinShieldPlanner.consolidationSettled(
            consolidationTxids: [a, b],
            utxos: [(a, true), (other, true)]))
        XCTAssertFalse(CoinJoinShieldPlanner.consolidationSettled(
            consolidationTxids: [a, b],
            utxos: [(a, true), (b, false)]))
        XCTAssertTrue(CoinJoinShieldPlanner.consolidationSettled(
            consolidationTxids: [a, b],
            utxos: [(a, true), (b, true), (other, false)]))
    }

    func testNoConsolidationIsTriviallySettled() {
        XCTAssertTrue(CoinJoinShieldPlanner.consolidationSettled(consolidationTxids: [], utxos: []))
    }

    // MARK: Chunk planning (the consolidation reuses the sweep's chunking)

    private func chunkSizes(_ n: Int) -> [Int] {
        SwiftDashSDKTransactionSender.balancedChunks(
            Array(0..<n), maxPerChunk: SwiftDashSDKTransactionSender.maxInputsPerSweep
        ).map(\.count)
    }

    func testChunkPlanning() {
        XCTAssertEqual(SwiftDashSDKTransactionSender.maxInputsPerSweep, 500)
        XCTAssertEqual(chunkSizes(0), [])
        XCTAssertEqual(chunkSizes(104), [104])
        XCTAssertEqual(chunkSizes(500), [500])
        XCTAssertEqual(chunkSizes(501), [251, 250])
        XCTAssertEqual(chunkSizes(1_000), [500, 500])
        XCTAssertEqual(chunkSizes(1_001), [334, 334, 333])
    }

    func testChunksPreserveOrderAndCoverEveryInput() {
        let chunks = SwiftDashSDKTransactionSender.balancedChunks(Array(0..<1_234), maxPerChunk: 500)
        XCTAssertEqual(chunks.flatMap { $0 }, Array(0..<1_234))
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 500 })
    }

    /// A consolidation produces one output per chunk; an all-final account of
    /// 25 000 lands at the direct-drain threshold after one pass (pending
    /// UTXOs count on top, see `testOverTheThresholdConsolidatesAroundFewPendingCoins`).
    func testOneConsolidationPassFitsUnderTheThreshold() {
        XCTAssertLessThanOrEqual(chunkSizes(25_000).count, CoinJoinShieldPlanner.consolidationThreshold)
    }

    // MARK: Checklist

    func testPreparedChecklistIndex() {
        typealias VM = CoinJoinMoveFundsViewModel
        XCTAssertNil(VM.preparedChecklistIndex(preparation: nil, phase: .idle))
        XCTAssertEqual(VM.preparedChecklistIndex(preparation: .authorizing, phase: .idle), 0)
        XCTAssertEqual(VM.preparedChecklistIndex(preparation: .preparingCoins, phase: .idle), 1)
        XCTAssertEqual(VM.preparedChecklistIndex(preparation: .done, phase: .signing), 2)
        XCTAssertEqual(VM.preparedChecklistIndex(preparation: .done, phase: .locking), 2)
        XCTAssertEqual(VM.preparedChecklistIndex(preparation: .done, phase: .proving), 3)
        XCTAssertEqual(VM.preparedChecklistIndex(preparation: .done, phase: .broadcasting), 4)
        XCTAssertEqual(VM.preparedChecklistIndex(preparation: .done, phase: .success), 5)
        XCTAssertNil(VM.preparedChecklistIndex(preparation: .done, phase: .failed("x")))
    }

    // MARK: Cancelled PIN prompt

    func testCancelledPromptReturnsToTheChoiceWithoutACommittedLock() {
        XCTAssertEqual(CoinJoinMoveFundsViewModel.stageAfterAuthCancel(committedLock: false), .choice)
    }

    /// A committed lock is finished by resuming it, so the sheet stays on the
    /// Shielded retry and never offers the wallet destination again.
    func testCancelledPromptKeepsTheShieldedRetryWhileALockIsCommitted() {
        // Looked up the way the app does, so it holds in any locale.
        let message = String(
            localized: "Your mixed coins are locked for the Shielded balance. Please try again to finish moving them.",
            comment: "CoinJoin")
        XCTAssertEqual(
            CoinJoinMoveFundsViewModel.stageAfterAuthCancel(committedLock: true),
            .failed(message: message, destination: .shielded))
    }

    // MARK: A fresh move after a failure

    /// With no committed lock to resume, a fresh drain follows only a failure
    /// that proved nothing was sent: any other may have moved the coins.
    func testAFreshMoveFollowsOnlyAProvenNoSend() {
        typealias Model = CoinJoinMoveFundsViewModel
        XCTAssertTrue(Model.mayMoveAfresh(phase: .failed("refused"), failureSentNothing: true))
        XCTAssertFalse(Model.mayMoveAfresh(phase: .failed("refused"), failureSentNothing: false))
        XCTAssertFalse(Model.mayMoveAfresh(phase: .submittedUnconfirmed, failureSentNothing: false))
        XCTAssertFalse(Model.mayMoveAfresh(phase: .success, failureSentNothing: false))
        XCTAssertFalse(Model.mayMoveAfresh(phase: .locking, failureSentNothing: false))
        XCTAssertTrue(Model.mayMoveAfresh(phase: .idle, failureSentNothing: false))
    }
}

/// How a CoinJoin sweep with failed chunks is reported.
final class CoinJoinSweepFailureTests: XCTestCase {

    private func failure(accepted: Int, failed: Int, unknown: Int) -> NSError? {
        WalletSendService.coinJoinSweepFailure(
            acceptedCount: accepted, failedChunkCount: failed, unknownChunkCount: unknown)
    }

    private func isPartial(_ error: NSError?) -> Bool {
        guard let error else { return false }
        return WalletSendService.isCoinJoinSweepRetryable(error)
            && WalletSendService.coinJoinSweepUserMessage(for: error)
            == WalletSendService.coinJoinSweepUserMessage(for: failure(accepted: 1, failed: 1, unknown: 0)!)
    }

    func testNoFailedChunkIsNoFailure() {
        XCTAssertNil(failure(accepted: 3, failed: 0, unknown: 0))
    }

    /// Everything that failed may still land: not offered again.
    func testEveryFailureUnknownIsBroadcastUnknown() throws {
        for error in [failure(accepted: 0, failed: 2, unknown: 2), failure(accepted: 1, failed: 1, unknown: 1)] {
            let error = try XCTUnwrap(error)
            XCTAssertTrue(WalletSendService.isBroadcastUnknownError(error))
            XCTAssertFalse(WalletSendService.isCoinJoinSweepRetryable(error))
            XCTAssertEqual(WalletSendService.coinJoinSweepUserMessage(for: error), error.localizedDescription)
        }
    }

    /// A plainly rejected chunk left coins to sweep again.
    func testRejectedNextToMovedIsPartial() throws {
        XCTAssertTrue(isPartial(failure(accepted: 1, failed: 2, unknown: 1)))
        XCTAssertTrue(isPartial(failure(accepted: 0, failed: 2, unknown: 1)))
        XCTAssertFalse(WalletSendService.isBroadcastUnknownError(try XCTUnwrap(failure(accepted: 0, failed: 2, unknown: 1))))
    }

    /// The diagnostic keeps the SDK's reason and drops the txid.
    func testDiagnosticCarriesTheReasonWithoutTheTxid() throws {
        let txid = String(repeating: "ab", count: 32)
        let reason = WalletSendService.sweepChunkFailureReason(
            SwiftDashSDKTransactionSender.SendError.transactionStatusUnknown(txid: txid, reason: "no peer echo"))
        XCTAssertEqual(reason, "unknown: no peer echo")
        let error = try XCTUnwrap(WalletSendService.coinJoinSweepFailure(
            acceptedCount: 0, failedChunkCount: 1, unknownChunkCount: 1, reason: reason))
        let diagnostic = try XCTUnwrap(error.userInfo[WalletSendService.diagnosticKey] as? String)
        XCTAssertTrue(diagnostic.contains("unknown: no peer echo"))
        XCTAssertFalse(diagnostic.contains(txid))
        XCTAssertFalse(error.localizedDescription.contains("no peer echo"))
    }

    /// The service's own error without a diagnostic is written as its code,
    /// not its localized description.
    func testSweepLogLineOmitsTheServiceDescription() {
        let error = NSError(
            domain: "org.dashfoundation.dash.wallet-send-service", code: 4,
            userInfo: [NSLocalizedDescriptionKey: "No CoinJoin balance to move"])
        let line = WalletSendService.coinJoinSweepLogLine(for: error)
        XCTAssertEqual(line, AppLogMessage.errorSummary(error))
        XCTAssertFalse(line.contains("No CoinJoin balance"))
    }

    /// Nothing left the wallet: the chunk's own error is reported.
    func testNothingMovedIsLeftToTheCaller() {
        XCTAssertNil(failure(accepted: 0, failed: 2, unknown: 0))
    }
}
