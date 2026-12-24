//
//  ShieldedBalanceHoldWiringTests.swift
//  DashWalletTests
//
//  The sync owner publishes the one hold read (identity-shielded T70, AC-06, AC-10, AC-17): it evaluates
//  the hold predicate at launch, at each completed shielded sync pass and when asked at an outcome; a pass
//  that finds the notes ends the hold; wipe, network and wallet switches reset it; a hold's start, end
//  (with its age) and presence at launch are logged with no amount, address or note data.
//

@testable import dashpay
import Combine
import Foundation
import SwiftDashSDK
import SwiftData
import XCTest

@MainActor
private final class HoldFakeIdentityCalls: IdentityShieldedSDKCalling {
    func prepare(scope: IdentityShieldedScope) async throws {}
    func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading { .noHistory }
    func isTransientReadError(_ error: Error) -> Bool { false }
    func mayBeLastingFailure(_ error: Error) -> Bool { false }
}

@MainActor
final class ShieldedBalanceHoldWiringTests: XCTestCase {
    private final class ManagerToken {}

    private let manager = ManagerToken()
    private let walletId = Data(repeating: 0x71, count: 32)
    private let otherWalletId = Data(repeating: 0x72, count: 32)
    private let otherAddress = Data(repeating: 0xB0, count: 43)
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var now = Date(timeIntervalSince1970: 1_800_000_090)
    private var lines: [String] = []
    private var container: ModelContainer?
    private var context: ModelContext {
        get throws { try XCTUnwrap(container).mainContext }
    }
    private var readWallet: Data?
    /// While set, the hold read fails as a failed fetch does: every candidate held since now.
    private var failRead = false
    /// What the hold read answers for a paid address, and the accounts it may belong to.
    private var holdOwner: ShieldedAddressOwner = .notOwn
    private var holdCandidates: [UInt32] = [0]

    override func setUp() async throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        container = try ModelContainer(for: DashModelContainer.schema, configurations: [configuration])
        readWallet = walletId
        lines = []
    }

    private func scope(_ wallet: Data) -> ShieldedOwnershipScope {
        ShieldedOwnershipScope(walletId: wallet, network: "testnet", managerInstance: ObjectIdentifier(manager))
    }

    private var passRequests = 0
    /// What the coordinator reads as «a shielded pass is running now».
    private var passRunning = false
    private var sleeps: [TimeInterval] = []
    /// While set, each outcome sleep waits until `releaseSleeps()`.
    private var holdSleeps = false
    private var heldSleeps: [CheckedContinuation<Void, Never>] = []
    /// What the SDK's local store answers for Shielded's spendable credits; nil: the read fails.
    private var localCredits: UInt64? = 4_000
    private var localReads = 0
    /// While set, each local read waits until `releaseRead(_:with:)`.
    private var holdReads = false
    private var heldReads: [CheckedContinuation<UInt64?, Never>] = []

    private func releaseRead(_ index: Int, with credits: UInt64?) {
        heldReads[index].resume(returning: credits)
    }

    private func releaseSleeps() {
        let held = heldSleeps
        heldSleeps = []
        held.forEach { $0.resume() }
    }

    private func makeCoordinator() -> PlatformAddressSyncCoordinator {
        PlatformAddressSyncCoordinator(
            identityShieldedStore: IdentityShieldedAccountStore(sdk: HoldFakeIdentityCalls()),
            notificationCenter: NotificationCenter(),
            identityShieldedScopeInputs: { _ in nil },
            shieldedHoldReading: { [unowned self] _ in
                guard let wallet = self.readWallet else { return nil }
                if self.failRead {
                    return ShieldedHoldRead(
                        scope: self.scope(wallet),
                        held: [0: ShieldedBalanceHold(reason: .awaitingScan, since: self.now)],
                        readFailed: true)
                }
                guard let context = try? self.context else { return nil }
                guard let held = ShieldedBalanceHoldPredicate.read(
                    in: context, walletId: wallet, candidates: self.holdCandidates, owner: { _ in self.holdOwner })
                else { return nil }
                return ShieldedHoldRead(scope: self.scope(wallet), held: held)
            },
            holdClock: { [unowned self] in self.now },
            holdLog: { [unowned self] in self.lines.append($0) },
            isShieldedPassRunning: { [unowned self] _ in self.passRunning },
            shieldedPassRequest: { [unowned self] _ in self.passRequests += 1 },
            outcomeSleep: { [unowned self] seconds in
                self.sleeps.append(seconds)
                if self.holdSleeps { await withCheckedContinuation { self.heldSleeps.append($0) } }
                try Task.checkCancellation()
            },
            shieldedLocalCredits: { [unowned self] _, _ in
                self.localReads += 1
                if self.holdReads { return await withCheckedContinuation { self.heldReads.append($0) } }
                return self.localCredits
            })
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0 ..< 400 where !condition() { await Task.yield() }
    }

    /// A settled payment to someone else from Shielded with change still to be found.
    private func insertHeldPayment(wallet: Data? = nil, status: Int = 1) throws {
        let wallet = wallet ?? walletId
        try context.insert(PersistentShieldedActivity(
            walletId: wallet, accountIndex: 0, entryId: Data(repeating: 1, count: 32), kindTag: 3, direction: 1,
            status: status, amount: 600, fee: 100, hasFee: true, blockHeight: 0, hasBlockHeight: false,
            createdAtMs: 1_800_000_000_000, identityId: Data(), counterparty: otherAddress, memo: Data(),
            noteCmxs: Data(repeating: 0xC1, count: 32) + Data(repeating: 0xC2, count: 32),
            spentNullifiers: Data(repeating: 0xE1, count: 32)))
        try context.insert(PersistentShieldedNote(
            walletId: wallet, accountIndex: 0, position: 1, cmx: Data(repeating: 0xD1, count: 32),
            nullifier: Data(repeating: 0xE1, count: 32), blockHeight: 1, isSpent: true, value: 1000, noteData: Data()))
        try context.save()
    }

    private func insertChangeNote() throws {
        try context.insert(PersistentShieldedNote(
            walletId: walletId, accountIndex: 0, position: 2, cmx: Data(repeating: 0xC2, count: 32),
            nullifier: Data(repeating: 0xF2, count: 32), blockHeight: 2, isSpent: false, value: 300, noteData: Data()))
        try context.save()
    }

    /// A completed pass, and the store read it issues: it ends holds and counts marks beside that read.
    private func completedPass(
        _ coordinator: PlatformAddressSyncCoordinator, current: Bool = true, second: UInt64? = nil
    ) async {
        let reads = localReads
        coordinator.handleShieldedSyncEvent(
            .init(isCurrent: current, result: .init(success: true, skipped: false, cooldownSkip: false),
                  completedSecond: second),
            applyBalance: {})
        // The pass's store read was asked for (when there is a balance to read), then its callback ran.
        await waitUntil { self.localReads > reads || coordinator.shieldedBalances.scope == nil || !current }
        for _ in 0 ..< 10 { await Task.yield() }
    }

    // MARK: Launch, passes and outcomes

    func testLaunchWithAStoredHeldRowPublishesItAndLogsItsAge() async throws {
        try insertHeldPayment()
        let coordinator = makeCoordinator()

        coordinator.evaluateShieldedHolds(trigger: "launch")

        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))
        XCTAssertEqual(coordinator.shieldedHolds.held[0]?.reason, .awaitingScan)
        XCTAssertEqual(lines, ["SHIELDED-HOLD present source=shielded reason=awaitingScan age_s=90 trigger=launch"])
    }

    func testAPassThatFindsTheNotesEndsTheHoldAndLogsItsAge() async throws {
        try insertHeldPayment()
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")
        try insertChangeNote()
        now = start.addingTimeInterval(150)

        await completedPass(coordinator)

        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
        XCTAssertEqual(lines.last, "SHIELDED-HOLD end source=shielded age_s=150")
    }

    func testAPassThatDoesNotFindTheNotesKeepsTheHold() async throws {
        try insertHeldPayment()
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")

        await completedPass(coordinator)

        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))
        XCTAssertEqual(lines.count, 1, "no start or end line while the hold stays")
    }

    func testAnOutcomeEvaluatesAndLogsTheStartOfAPendingHold() async throws {
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")
        try insertHeldPayment(status: 0)

        coordinator.evaluateShieldedHolds(trigger: "outcome")

        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))
        XCTAssertEqual(coordinator.shieldedHolds.held[0]?.reason, .pending)
        XCTAssertEqual(lines, ["SHIELDED-HOLD start source=shielded reason=pending trigger=outcome"])
    }

    func testAPassOfAnotherWalletOrManagerIsDropped() async throws {
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")
        try insertHeldPayment()

        await completedPass(coordinator, current: false)

        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), "an old scope's pass evaluates nothing")
        await completedPass(coordinator)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "the current scope's pass does")
    }

    // MARK: The expected figure

    private func insertSecondHeldPayment() throws {
        try context.insert(PersistentShieldedActivity(
            walletId: walletId, accountIndex: 0, entryId: Data(repeating: 2, count: 32), kindTag: 3, direction: 1,
            status: 1, amount: 600, fee: 100, hasFee: true, blockHeight: 0, hasBlockHeight: false,
            createdAtMs: 1_800_000_060_000, identityId: Data(), counterparty: otherAddress, memo: Data(),
            noteCmxs: Data(repeating: 0xC3, count: 32) + Data(repeating: 0xC4, count: 32),
            spentNullifiers: Data(repeating: 0xE3, count: 32)))
        try context.insert(PersistentShieldedNote(
            walletId: walletId, accountIndex: 0, position: 3, cmx: Data(repeating: 0xD3, count: 32),
            nullifier: Data(repeating: 0xE3, count: 32), blockHeight: 1, isSpent: true, value: 1000, noteData: Data()))
        try context.save()
    }

    /// Shielded's read changes only at a pass, and the first pass after a transfer may have started before it: the
    /// figure waits for the second.
    func testTheFigureIsPublishedOnlyAfterTwoPassesSinceTheTransferWasSeen() async throws {
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")
        try insertHeldPayment()

        coordinator.evaluateShieldedHolds(trigger: "outcome")
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))
        XCTAssertNil(coordinator.shieldedHolds.held[0]?.missingCredits, "the read is from before the transfer")
        await completedPass(coordinator)
        XCTAssertNil(coordinator.shieldedHolds.held[0]?.missingCredits, "this pass may have started before it")
        await completedPass(coordinator)
        XCTAssertEqual(coordinator.shieldedHolds.held[0]?.missingCredits, 300)
    }

    func testChecksBetweenPassesNeverCountTheFigureAgain() async throws {
        try insertHeldPayment()
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")
        await completedPass(coordinator)
        await completedPass(coordinator)

        for trigger in ["identity-change", "outcome", "sync-start", "wallet-change", "shielded-recovery"] {
            coordinator.evaluateShieldedHolds(trigger: trigger)
            XCTAssertEqual(coordinator.shieldedHolds.held[0]?.missingCredits, 300, trigger)
        }
    }

    func testAnotherTransferHidesTheFigureUntilTwoMorePasses() async throws {
        try insertHeldPayment()
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")
        await completedPass(coordinator)
        await completedPass(coordinator)
        try insertSecondHeldPayment()

        coordinator.evaluateShieldedHolds(trigger: "outcome")
        XCTAssertNil(coordinator.shieldedHolds.held[0]?.missingCredits, "the read still counts its spent note")
        await completedPass(coordinator)
        XCTAssertNil(coordinator.shieldedHolds.held[0]?.missingCredits)
        await completedPass(coordinator)
        XCTAssertEqual(coordinator.shieldedHolds.held[0]?.missingCredits, 600, "each transfer's change once")
    }

    /// Failed reads publish one state, re-trigger no reader, and do not start the figure's wait again once the read
    /// recovers.
    func testRepeatedFailedReadsPublishOnceAndTheFigureComesBackWithThePassAfterThem() async throws {
        try insertHeldPayment()
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")
        await completedPass(coordinator)
        await completedPass(coordinator)
        XCTAssertEqual(coordinator.shieldedHolds.held[0]?.missingCredits, 300)

        var publishes = 0
        let watch = coordinator.$shieldedHolds.dropFirst().sink { _ in publishes += 1 }
        failRead = true
        for _ in 0 ..< 3 {
            now = now.addingTimeInterval(10)
            await completedPass(coordinator)
        }
        XCTAssertEqual(publishes, 1, "a pass that cannot read drops the figure once, the same state after that")
        XCTAssertNil(coordinator.shieldedHolds.held[0]?.missingCredits)
        now = now.addingTimeInterval(10)
        coordinator.evaluateShieldedHolds(trigger: "identity-change")
        XCTAssertEqual(publishes, 1, "a failed check between passes changes nothing")

        failRead = false
        await completedPass(coordinator)
        XCTAssertEqual(coordinator.shieldedHolds.held[0]?.missingCredits, 300, "no newer transfer: no new wait")
        watch.cancel()
    }

    /// A check that cannot read cannot tell the figure, whatever asked for it: at a transfer's outcome the newest row
    /// may be that transfer, so the figure from before it is not put back.
    func testAFailedCheckAtAnOutcomePublishesNoFigure() async throws {
        try insertHeldPayment()
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")
        await completedPass(coordinator)
        await completedPass(coordinator)
        XCTAssertEqual(coordinator.shieldedHolds.held[0]?.missingCredits, 300)

        failRead = true
        holdSleeps = true
        coordinator.shieldedSpendOutcome()

        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "a failed check ends no hold")
        XCTAssertNil(coordinator.shieldedHolds.held[0]?.missingCredits, "no figure from before the outcome")
        coordinator.evaluateShieldedHolds(trigger: "identity-change")
        XCTAssertNil(coordinator.shieldedHolds.held[0]?.missingCredits, "nor at any other trigger")
        coordinator.prepareForNetworkSwitch()
        holdSleeps = false
        releaseSleeps()
    }

    // MARK: Outcome (T75)

    func testAnOutcomeEvaluatesNowAndAsksForPassesNowAndAt4And12And24Seconds() async throws {
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")
        try insertHeldPayment()

        coordinator.shieldedSpendOutcome()

        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "the hold is evaluated at the outcome")
        await waitUntil { passRequests == 4 }
        XCTAssertEqual(passRequests, 4, "one pass now, then one after each wait")
        XCTAssertEqual(sleeps, [4, 8, 12], "passes 4, 12 and 24 s after the outcome")
    }

    func testANetworkSwitchCancelsTheOutcomesPasses() async throws {
        holdSleeps = true
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")
        coordinator.shieldedSpendOutcome()
        await waitUntil { heldSleeps.count == 1 }

        coordinator.prepareForNetworkSwitch()
        holdSleeps = false
        releaseSleeps()
        for _ in 0 ..< 50 { await Task.yield() }

        XCTAssertEqual(passRequests, 1, "only the pass asked at the outcome itself")
    }

    func testAWalletSwitchCancelsTheOutcomesPasses() async throws {
        holdSleeps = true
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")
        coordinator.shieldedSpendOutcome()
        await waitUntil { heldSleeps.count == 1 }

        readWallet = otherWalletId
        coordinator.refreshIdentityShieldedScope(trigger: "wallet-change")
        holdSleeps = false
        releaseSleeps()
        for _ in 0 ..< 50 { await Task.yield() }

        XCTAssertEqual(passRequests, 1)
    }

    // MARK: Boundaries

    func testAWipeClearsTheBalanceAndWithItThePublishedRead() async throws {
        try insertHeldPayment()
        let coordinator = await readCoordinator()
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))

        coordinator.clearDisplay(preservingShieldedBalance: false)

        XCTAssertEqual(coordinator.shieldedHolds.held, [:])
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
    }

    func testANetworkSwitchClearsThePublishedRead() async throws {
        try insertHeldPayment()
        let coordinator = await readCoordinator()
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))

        coordinator.prepareForNetworkSwitch()

        XCTAssertEqual(coordinator.shieldedHolds.held, [:])
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
    }

    func testAnIdentityChangeWithNoIdentityKeepsTheWalletsHoldWithoutLoggingItAgain() async throws {
        try insertHeldPayment()
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")

        coordinator.refreshIdentityShieldedScope(trigger: "identity-change")

        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "Shielded's hold needs no identity")
        XCTAssertEqual(lines.count, 1)
    }

    func testAWalletSwitchReadsTheNewScopeAndDropsTheOldOneWithoutAnEndLine() async throws {
        try insertHeldPayment()
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))

        readWallet = otherWalletId
        coordinator.refreshIdentityShieldedScope(trigger: "wallet-change")

        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
        XCTAssertFalse(lines.contains { $0.hasPrefix("SHIELDED-HOLD end") }, "the old wallet's hold did not end")
    }

    func testNoWalletToReadKeepsThePublishedHolds() async throws {
        try insertHeldPayment()
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))

        // A runtime rebuilt for the same wallet: nothing to read for a moment, no note found.
        readWallet = nil
        coordinator.evaluateShieldedHolds(trigger: "wallet-change")
        coordinator.evaluateShieldedHolds(trigger: "sync-start")

        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "only a read that finds the notes ends a hold")
    }

    // MARK: Develop's transient zero through the one read

    func testTheTransientZeroFlagHoldsShieldedThroughTheOneRead() async {
        let reconciling = ShieldedHoldState(held: [:], shieldedReconciling: true)
        XCTAssertTrue(reconciling.isHeld(0))
        XCTAssertFalse(reconciling.isHeld(IdentityShieldedAccountStore.accountBase), "only Shielded")
        XCTAssertFalse(ShieldedHoldState.none.isHeld(0))
    }

    // MARK: Log lines

    func testNoLogLineCarriesAnAmountAddressOrNoteData() async throws {
        try insertHeldPayment()
        let coordinator = makeCoordinator()
        coordinator.evaluateShieldedHolds(trigger: "launch")
        try insertChangeNote()
        await completedPass(coordinator)

        XCTAssertEqual(lines.count, 2)
        for line in lines {
            for secret in ["600", "1000", "300", "b0b0", "c2c2", "e1e1"] {
                XCTAssertFalse(line.contains(secret), "\(line) carries \(secret)")
            }
        }
    }

    // MARK: One spend gate: every outcome path, marks, the balance's scope (T91, EF7; Fable 2026-12-20)

    private struct SpendFailure: Error {}

    @MainActor
    private final class FakeGate: ShieldedSpendGate {
        var refusal: ShieldedSpendRefusal?
        var begun: [UInt32] = []
        var ended: [Bool] = []
        func checkShieldedSpendNow(account: UInt32, walletId: Data) throws {
            if let refusal { throw refusal }
        }
        func beginShieldedSpend(account: UInt32, walletId: Data) throws -> ShieldedSpendTicket {
            if let refusal { throw refusal }
            begun.append(account)
            return ShieldedSpendTicket(id: UUID(), account: account)
        }
        func endShieldedSpend(_ ticket: ShieldedSpendTicket, sentNothing: Bool) { ended.append(sentNothing) }
    }

    func testEverySpendEndsOnceWithItsProofOnSuccessAndOnEveryError() async throws {
        let gate = FakeGate()
        let value = try await runShieldedSpend(walletId: walletId, gate: gate) { 7 }
        XCTAssertEqual(value, 7)
        XCTAssertEqual(gate.ended, [false], "a success may have sent")

        for error: Error in [
            PlatformWalletError.shieldedSpendUnconfirmed("not known"),
            PlatformWalletError.shieldedBroadcastFailed("refused"),
            SpendFailure(),
        ] {
            gate.ended = []
            do {
                _ = try await runShieldedSpend(walletId: walletId, gate: gate) { () -> Int in throw error }
                XCTFail("the error is rethrown")
            } catch {}
            XCTAssertEqual(gate.ended, [SpendFailureProof.sentNothing(error, afterSpendCall: true)], "\(error)")
        }
    }

    func testARefusedSpendNeverCallsTheSDKAndEndsNothing() async {
        let gate = FakeGate()
        gate.refusal = .held(.pending)
        var called = false
        do {
            _ = try await runShieldedSpend(walletId: walletId, gate: gate) { called = true }
            XCTFail("refused")
        } catch let refusal as ShieldedSpendRefusal {
            XCTAssertEqual(refusal, .held(.pending))
        } catch {
            XCTFail("\(error)")
        }
        XCTAssertFalse(called)
        XCTAssertEqual(gate.ended, [])
    }

    private func restoreBalance(
        _ coordinator: PlatformAddressSyncCoordinator, wallet: Data? = nil, state: dashpay.ShieldedBalanceState = .refreshed(1_000)
    ) async {
        await coordinator.shieldedBalances.restore(
            scope: .init(walletId: wallet ?? walletId, network: "testnet"), owner: ObjectIdentifier(manager),
            load: { state })
    }

    /// A coordinator whose balance and holds are read for `walletId`.
    private func readCoordinator() async -> PlatformAddressSyncCoordinator {
        let coordinator = makeCoordinator()
        await restoreBalance(coordinator)
        coordinator.evaluateShieldedHolds(trigger: "restore")
        return coordinator
    }

    private func begin(_ coordinator: PlatformAddressSyncCoordinator) -> Result<ShieldedSpendTicket, Error> {
        Result { try coordinator.beginShieldedSpend(account: 0, walletId: walletId) }
    }

    func testASecondSpendIsRefusedWhileOneRunsAndUntilAPassAfterItsOutcome() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "held from the spend's start")
        XCTAssertEqual(coordinator.shieldedHolds.reason(of: 0), .pending)
        XCTAssertThrowsError(try coordinator.beginShieldedSpend(account: 0, walletId: walletId)) {
            XCTAssertEqual($0 as? ShieldedSpendRefusal, .held(.pending))
        }

        coordinator.endShieldedSpend(ticket, sentNothing: false)
        XCTAssertThrowsError(try coordinator.beginShieldedSpend(account: 0, walletId: walletId), "sent: held until a pass after it")

        await completedPass(coordinator)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "the first pass after it may have started before it")
        await completedPass(coordinator)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), "no row holds it: the second pass releases the mark")
        XCTAssertNoThrow(try coordinator.beginShieldedSpend(account: 0, walletId: walletId))
    }

    func testOnlyAPassOfTheSpendsOwnWalletReleasesItsMark() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        coordinator.endShieldedSpend(ticket, sentNothing: false)

        await restoreBalance(coordinator, wallet: otherWalletId)
        readWallet = otherWalletId
        await completedPass(coordinator)
        await completedPass(coordinator)

        await restoreBalance(coordinator)
        readWallet = walletId
        coordinator.evaluateShieldedHolds(trigger: "restore")
        XCTAssertEqual(coordinator.shieldedHolds.spending, [0], "the other wallet's passes looked for nothing of it")
        await completedPass(coordinator)
        await completedPass(coordinator)
        XCTAssertEqual(coordinator.shieldedHolds.spending, [])
    }

    func testASpendOnAnotherWalletThanTheBalancesIsRefusedAsNotRead() async {
        let coordinator = await readCoordinator()
        XCTAssertThrowsError(try coordinator.beginShieldedSpend(account: 0, walletId: otherWalletId)) {
            XCTAssertEqual($0 as? ShieldedSpendRefusal, .balanceNotRead)
        }
        XCTAssertEqual(coordinator.shieldedHolds.spending, [], "nothing marked")
    }

    func testASpendThatSentNothingReleasesThePendingHoldItsRowStartedWithNoPass() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        try insertHeldPayment(status: 0)
        coordinator.evaluateShieldedHolds(trigger: "identity-change")
        XCTAssertEqual(coordinator.shieldedHolds.held[0]?.reason, .pending)

        // The SDK refused it for certain: the row is Failed.
        let rows = try context.fetch(FetchDescriptor<PersistentShieldedActivity>())
        rows.forEach { $0.status = 2 }
        try context.save()
        coordinator.endShieldedSpend(ticket, sentNothing: true)
        await waitUntil { !coordinator.shieldedHolds.isHeld(0) }

        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), "offline, no pass: nothing sent holds nothing")
    }

    func testASpendThatSentNothingForCertainIsReleasedWithNoPass() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        coordinator.endShieldedSpend(ticket, sentNothing: true)
        await waitUntil { !coordinator.shieldedHolds.isHeld(0) }
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
        XCTAssertNoThrow(try coordinator.beginShieldedSpend(account: 0, walletId: walletId))
    }

    // A pass during a spend that sent nothing read Shielded without the notes the spend reserved: no pass's figure is
    // applied, and the mark goes with Shielded's balance read again from the SDK's store.
    func testASpendThatSentNothingShowsShieldedReadAgainBeforeItsMarkGoes() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        holdReads = true
        coordinator.endShieldedSpend(ticket, sentNothing: true)
        await waitUntil { self.heldReads.count == 1 }
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "the mark stays until the read")
        releaseRead(0, with: 4_000)
        await waitUntil { !coordinator.shieldedHolds.isHeld(0) }
        XCTAssertEqual(coordinator.shieldedBalanceState.credits, 4_000)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
    }

    func testASpendThatSentNothingWhoseReadFailsIsReleasedByTheNextRead() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        localCredits = nil
        coordinator.endShieldedSpend(ticket, sentNothing: true)
        await waitUntil { self.localReads == 1 }
        for _ in 0 ..< 20 { await Task.yield() }
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "no read applied: the reserved balance may be on screen")
        localCredits = 4_000
        await completedPass(coordinator)
        await waitUntil { !coordinator.shieldedHolds.isHeld(0) }
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), "the pass's read releases it")
        XCTAssertEqual(coordinator.shieldedBalanceState.credits, 4_000)
    }

    // Reads apply in the order they were issued: one issued earlier that lands later replaces nothing.
    func testAnOlderReadLandingLaterDoesNotReplaceANewerOne() async throws {
        let coordinator = await readCoordinator()
        holdReads = true
        coordinator.readShieldedBalanceLocally()
        coordinator.readShieldedBalanceLocally()
        await waitUntil { self.heldReads.count == 2 }
        releaseRead(1, with: 9_000)
        await waitUntil { coordinator.shieldedBalanceState.credits == 9_000 }
        releaseRead(0, with: 4_000)
        for _ in 0 ..< 40 { await Task.yield() }
        XCTAssertEqual(coordinator.shieldedBalanceState.credits, 9_000)
    }

    // Another end of the same spend handed the mark to the passes: the read that lands after it releases nothing.
    func testALateSentNothingReadLeavesAMarkHandedToThePasses() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        coordinator.endShieldedSpend(ticket, sentNothing: true)
        coordinator.endShieldedSpend(ticket, sentNothing: false)
        for _ in 0 ..< 40 { await Task.yield() }
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))
        await completedPass(coordinator)
        await completedPass(coordinator)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
    }

    // A pass ends holds only beside its own balance: one whose read of the store fails leaves the hold to a later pass.
    // A hold that starts while a pass reads its balance (a transfer's outcome) is not in the evidence the pass read
    // before: that pass ends no hold. The next pass, which reads after it, ends it once the notes are found.
    func testAPassWhoseEvidenceIsOlderThanAHoldThatStartedDuringItsReadEndsNoHold() async throws {
        let coordinator = await readCoordinator()
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
        holdReads = true
        let reads = localReads
        coordinator.handleShieldedSyncEvent(
            .init(isCurrent: true, result: .init(success: true, skipped: false, cooldownSkip: false),
                  completedSecond: nil),
            applyBalance: {})
        await waitUntil { self.localReads > reads }
        try insertHeldPayment(status: 0)
        coordinator.evaluateShieldedHolds(trigger: "outcome")
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))

        releaseRead(heldReads.count - 1, with: 4_000)
        for _ in 0 ..< 20 { await Task.yield() }
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "the pass read its evidence before the hold started")

        holdReads = false
        try context.delete(model: PersistentShieldedActivity.self)
        try context.save()
        await completedPass(coordinator)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), "a pass that read after the hold started ends it")
    }

    // Another transfer on an account already held is newer evidence too, whatever its row's timestamp (a clock moved
    // back, or a row stored after a later-started one): a pass that read before its row ends no hold.
    func testAPassWhoseEvidenceIsOlderThanANewerRowOnAHeldAccountEndsNoHold() async throws {
        try await assertAnotherRowOnAHeldAccountKeepsTheHold(createdAtMs: 1_800_000_060_000)
    }

    func testAPassWhoseEvidenceIsOlderThanARowWithAnEarlierTimestampOnAHeldAccountEndsNoHold() async throws {
        try await assertAnotherRowOnAHeldAccountKeepsTheHold(createdAtMs: 1_799_999_000_000)
    }

    private func assertAnotherRowOnAHeldAccountKeepsTheHold(createdAtMs: UInt64) async throws {
        let coordinator = await readCoordinator()
        try insertHeldPayment()
        coordinator.evaluateShieldedHolds(trigger: "outcome")
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))
        try insertChangeNote()
        holdReads = true
        let reads = localReads
        coordinator.handleShieldedSyncEvent(
            .init(isCurrent: true, result: .init(success: true, skipped: false, cooldownSkip: false),
                  completedSecond: nil),
            applyBalance: {})
        await waitUntil { self.localReads > reads }
        try context.insert(PersistentShieldedActivity(
            walletId: walletId, accountIndex: 0, entryId: Data(repeating: 2, count: 32), kindTag: 3, direction: 1,
            status: 0, amount: 200, fee: 100, hasFee: true, blockHeight: 0, hasBlockHeight: false,
            createdAtMs: createdAtMs, identityId: Data(), counterparty: otherAddress, memo: Data(),
            noteCmxs: Data(), spentNullifiers: Data(repeating: 0xF2, count: 32)))
        try context.save()
        coordinator.evaluateShieldedHolds(trigger: "outcome")

        releaseRead(heldReads.count - 1, with: 4_000)
        for _ in 0 ..< 20 { await Task.yield() }
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "the pass read its evidence before the newer transfer")
    }

    func testAPassWhoseBalanceReadFailsEndsNoHold() async throws {
        let coordinator = await readCoordinator()
        try insertHeldPayment()
        coordinator.evaluateShieldedHolds(trigger: "outcome")
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))
        try insertChangeNote()
        localCredits = nil
        await completedPass(coordinator)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "the balance on screen is not the pass's: still held")
        localCredits = 4_000
        await completedPass(coordinator)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
        XCTAssertEqual(coordinator.shieldedBalanceState.credits, 4_000)
    }

    // MARK: Which evaluations overtake a pass's evidence (C1–C3)

    /// A completed pass whose store read waits until `finishPass`; returns that read's index. The pass's hold evidence
    /// is read now.
    private func startPass(_ coordinator: PlatformAddressSyncCoordinator, second: UInt64? = nil) async -> Int {
        holdReads = true
        let index = heldReads.count
        coordinator.handleShieldedSyncEvent(
            .init(isCurrent: true, result: .init(success: true, skipped: false, cooldownSkip: false),
                  completedSecond: second),
            applyBalance: {})
        await waitUntil { self.heldReads.count > index }
        return index
    }

    /// The store read of the pass `startPass` returned lands (`nil`: it fails), then the pass's callback runs.
    private func finishPass(_ index: Int, with credits: UInt64? = 4_000) async {
        releaseRead(index, with: credits)
        for _ in 0 ..< 20 { await Task.yield() }
    }

    /// A coordinator holding Shielded for `insertHeldPayment`'s row, whose change is in the store now.
    private func settledHoldCoordinator() async throws -> PlatformAddressSyncCoordinator {
        let coordinator = await readCoordinator()
        try insertHeldPayment()
        coordinator.evaluateShieldedHolds(trigger: "outcome")
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))
        try insertChangeNote()
        return coordinator
    }

    // Send's check before the PIN re-publishes the same holds: the pass that found the notes still ends the hold.
    func testChecksBeforeThePINDuringAPassReadLeaveThePassToEndTheHold() async throws {
        let coordinator = try await settledHoldCoordinator()
        let pass = await startPass(coordinator)
        for _ in 0 ..< 3 { _ = try? coordinator.checkShieldedSpendNow(account: 0, walletId: walletId) }
        let requests = passRequests

        await finishPass(pass)

        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), "the same rows again are no newer evidence")
        XCTAssertEqual(passRequests, requests, "a pass that ends the hold asks for no other")
    }

    func testASpendStartRestoreOrScopeRefreshDuringAPassReadLeavesThePassToEndTheHold() async throws {
        let triggers: [(String, (PlatformAddressSyncCoordinator) -> Void)] = [
            ("spend-start", { _ = try? $0.beginShieldedSpend(account: 0, walletId: self.walletId) }),
            ("restore", { $0.evaluateShieldedHolds(trigger: "restore") }),
            ("scope refresh", { $0.refreshIdentityShieldedScope(trigger: "identity-change") }),
        ]
        for (name, trigger) in triggers {
            try context.delete(model: PersistentShieldedActivity.self)
            try context.delete(model: PersistentShieldedNote.self)
            try context.save()
            let coordinator = try await settledHoldCoordinator()
            let pass = await startPass(coordinator)
            trigger(coordinator)
            let requests = passRequests

            await finishPass(pass)

            XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), name)
            XCTAssertEqual(passRequests, requests, name)
        }
    }

    // Two passes overlap and no new row is published while they read: the older one completes first and ends the hold,
    // the newer one changes nothing after it.
    func testOverlappingPassesWithNoNewRowBothMayEndTheHold() async throws {
        let coordinator = try await settledHoldCoordinator()
        let older = await startPass(coordinator)
        let newer = await startPass(coordinator)
        _ = try? coordinator.checkShieldedSpendNow(account: 0, walletId: walletId)

        await finishPass(older)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), "the older pass is not overtaken by the newer one")
        await finishPass(newer)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
        XCTAssertEqual(passRequests, 0)
    }

    // P1 read before a new row, P2 after it: P1, refused, publishes without growth of its own, so P2 ends the hold.
    func testARefusedPassLeavesANewerPassThatReadAfterTheRowToEndTheHold() async throws {
        let coordinator = try await settledHoldCoordinator()
        let first = await startPass(coordinator)
        try insertSecondHeldPayment()
        coordinator.evaluateShieldedHolds(trigger: "outcome")
        try context.insert(PersistentShieldedNote(
            walletId: walletId, accountIndex: 0, position: 4, cmx: Data(repeating: 0xC4, count: 32),
            nullifier: Data(repeating: 0xF4, count: 32), blockHeight: 3, isSpent: false, value: 300, noteData: Data()))
        try context.save()
        let second = await startPass(coordinator)

        await finishPass(first)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "the first pass read before the second transfer")
        XCTAssertEqual(passRequests, 1, "and asks for one more")
        await finishPass(second)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), "the second pass read after it and found every note")
        XCTAssertEqual(passRequests, 1)
    }

    // A pass read the spend's pending row; the SDK then refused the spend for certain and its hold was released: the
    // pass's evidence still holds the row, so it publishes nothing from it (AC-17). The outcome's own passes are asked
    // here too, so the count of requests says nothing about this pass.
    func testAPassThatReadBeforeASentNothingReleaseDoesNotHoldAgain() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        try insertHeldPayment(status: 0)
        coordinator.evaluateShieldedHolds(trigger: "identity-change")
        XCTAssertEqual(coordinator.shieldedHolds.held[0]?.reason, .pending)
        let pass = await startPass(coordinator)

        let rows = try context.fetch(FetchDescriptor<PersistentShieldedActivity>())
        rows.forEach { $0.status = 2 }
        try context.save()
        coordinator.endShieldedSpend(ticket, sentNothing: true)
        await waitUntil { self.heldReads.count == pass + 2 }
        releaseRead(pass + 1, with: 4_000)
        await waitUntil { !coordinator.shieldedHolds.isHeld(0) }

        await finishPass(pass)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), "the older evidence still held the refused row")
    }

    // A newer pass whose hold read failed ended nothing: the older pass, completing after it, still ends the hold.
    func testANewerPassWhoseReadFailedLeavesAnOlderPassToEndTheHold() async throws {
        let coordinator = try await settledHoldCoordinator()
        let older = await startPass(coordinator)
        failRead = true
        let newer = await startPass(coordinator)
        failRead = false

        await finishPass(newer)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "a failed read ends no hold")
        await finishPass(older)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), "the older pass read the change note")
    }

    // A newer pass whose hold read failed holds a candidate the older pass's evidence did not: the older pass, completing
    // after it, ends no hold from that evidence.
    func testAnOlderPassDoesNotEndAHoldANewerFailedReadStarted() async throws {
        let coordinator = await readCoordinator()
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
        let older = await startPass(coordinator)
        failRead = true
        let newer = await startPass(coordinator)
        failRead = false

        await finishPass(newer)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "a failed read holds its candidate")
        await finishPass(older)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "the older evidence was read before that hold")
    }

    // The same, with the rejected row never published: only the pass's evidence holds it.
    func testAPassThatReadAnUnpublishedRowBeforeASentNothingReleaseDoesNotHoldAgain() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        try insertHeldPayment(status: 0)
        let pass = await startPass(coordinator)

        let rows = try context.fetch(FetchDescriptor<PersistentShieldedActivity>())
        rows.forEach { $0.status = 2 }
        try context.save()
        coordinator.endShieldedSpend(ticket, sentNothing: true)
        await waitUntil { self.heldReads.count == pass + 2 }
        releaseRead(pass + 1, with: 4_000)
        await waitUntil { !coordinator.shieldedHolds.isHeld(0) }

        await finishPass(pass)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), "the pass's evidence held the rejected row")
    }

    // The pass completes before the rejection's own read of the balance: its evidence, read before the rejection,
    // publishes no hold from the rejected row (the mark still holds the account until that read).
    func testARejectionOvertakesAPassThatCompletesBeforeTheRejectionsRead() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        try insertHeldPayment(status: 0)
        let pass = await startPass(coordinator)

        let rows = try context.fetch(FetchDescriptor<PersistentShieldedActivity>())
        rows.forEach { $0.status = 2 }
        try context.save()
        coordinator.endShieldedSpend(ticket, sentNothing: true)
        await waitUntil { self.heldReads.count == pass + 2 }
        await finishPass(pass)
        XCTAssertNil(coordinator.shieldedHolds.held[0], "the rejected row holds nothing")
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "the mark holds until the rejection's read")

        releaseRead(pass + 1, with: 4_000)
        await waitUntil { !coordinator.shieldedHolds.isHeld(0) }
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
    }

    // A transfer from Shielded to the identity's own account, rejected for certain: neither account stays held (AC-17).
    func testARejectedTransferToTheIdentitysAccountReleasesBothAccounts() async throws {
        let base = IdentityShieldedAccountStore.accountBase
        holdOwner = .own(base)
        holdCandidates = [0, base]
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        try insertHeldPayment(status: 0)
        coordinator.evaluateShieldedHolds(trigger: "identity-change")
        XCTAssertEqual(coordinator.shieldedHolds.held[0]?.reason, .pending)
        XCTAssertEqual(coordinator.shieldedHolds.held[base]?.reason, .pending)

        let rows = try context.fetch(FetchDescriptor<PersistentShieldedActivity>())
        rows.forEach { $0.status = 2 }
        try context.save()
        coordinator.endShieldedSpend(ticket, sentNothing: true)
        await waitUntil { !coordinator.shieldedHolds.isHeld(0) && !coordinator.shieldedHolds.isHeld(base) }

        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(base), "the paid own account is not held by a failed row")
    }

    // An older pass completing after a newer one ended the hold publishes nothing from its older evidence.
    func testAnOlderPassCompletingAfterANewerOneThatEndedTheHoldPublishesNothing() async throws {
        let coordinator = await readCoordinator()
        try insertHeldPayment()
        coordinator.evaluateShieldedHolds(trigger: "outcome")
        let older = await startPass(coordinator)
        try insertChangeNote()
        let newer = await startPass(coordinator)

        await finishPass(newer)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
        let logged = lines.count
        await finishPass(older)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), "the older evidence still held the row: no hold again")
        XCTAssertEqual(lines.count, logged, "no start line")
        XCTAssertEqual(passRequests, 0)
    }

    // The newer pass refused first: the older one, read even earlier, is refused too.
    func testAnOlderPassCompletingAfterANewerRefusedOneIsRefusedToo() async throws {
        let coordinator = try await settledHoldCoordinator()
        let older = await startPass(coordinator)
        let newer = await startPass(coordinator)
        try insertSecondHeldPayment()
        coordinator.evaluateShieldedHolds(trigger: "outcome")
        try context.delete(model: PersistentShieldedActivity.self)
        try context.save()

        await finishPass(newer)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))
        await finishPass(older)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))
        XCTAssertEqual(passRequests, 2, "each refused pass asks for one more")
    }

    // With no outcome's passes to come, a refused pass asks for the pass that ends the hold; a pass that ends it asks
    // for none.
    func testARefusedPassAsksForExactlyOneMorePass() async throws {
        let coordinator = await readCoordinator()
        let pass = await startPass(coordinator)
        try insertHeldPayment()
        coordinator.evaluateShieldedHolds(trigger: "outcome")

        await finishPass(pass)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))
        XCTAssertEqual(passRequests, 1)

        holdReads = false
        try insertChangeNote()
        await completedPass(coordinator)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
        XCTAssertEqual(passRequests, 1, "a pass that is not refused asks for nothing")
    }

    // The paid output turns out to be own, or a new candidate may own it, while a pass reads: the pass's evidence did
    // not hold that account, so it ends nothing and asks again.
    func testAnOwnershipAnswerOrANewCandidateDuringAPassReadKeepsTheHold() async throws {
        let base = IdentityShieldedAccountStore.accountBase
        for (name, before, after): (String, () -> Void, () -> Void) in [
            ("ownership", { self.holdOwner = .notOwn }, { self.holdOwner = .own(base) }),
            ("candidate", { self.holdOwner = .unknown; self.holdCandidates = [0] }, { self.holdCandidates = [0, base] }),
        ] {
            try context.delete(model: PersistentShieldedActivity.self)
            try context.delete(model: PersistentShieldedNote.self)
            try context.save()
            passRequests = 0
            before()
            let coordinator = await readCoordinator()
            try insertHeldPayment()
            try insertChangeNote()
            coordinator.evaluateShieldedHolds(trigger: "outcome")
            let pass = await startPass(coordinator)
            after()
            coordinator.evaluateShieldedHolds(trigger: "identity-prepared")
            XCTAssertTrue(coordinator.shieldedHolds.isHeld(base), name)

            await finishPass(pass)

            XCTAssertTrue(coordinator.shieldedHolds.isHeld(base), "\(name): the pass's evidence did not hold it")
            XCTAssertEqual(passRequests, 1, name)
            holdOwner = .notOwn
            holdCandidates = [0]
        }
    }

    // A pass whose balance read fails publishes no growth of its own and asks for nothing: an overlapping pass still
    // ends the hold.
    func testAnUnreadPassNeitherBlocksAnOverlappingPassNorAsksForOne() async throws {
        let coordinator = try await settledHoldCoordinator()
        let first = await startPass(coordinator)
        let second = await startPass(coordinator)

        await finishPass(first, with: nil)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "no balance read: left to the next pass")
        await finishPass(second)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
        XCTAssertEqual(passRequests, 0)
    }

    // A check that cannot fetch the rows holds every candidate: a candidate it newly holds is growth once, and failed
    // checks after it are not.
    func testAFailedCheckDuringAPassReadIsGrowthOnceAndRepeatedOnesAreNot() async throws {
        let coordinator = await readCoordinator()
        let first = await startPass(coordinator)
        failRead = true
        coordinator.evaluateShieldedHolds(trigger: "outcome")
        failRead = false
        await finishPass(first)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "the pass read before the failed check held Shielded")
        XCTAssertEqual(passRequests, 1)

        let second = await startPass(coordinator)
        failRead = true
        for trigger in ["outcome", "identity-change"] { coordinator.evaluateShieldedHolds(trigger: trigger) }
        failRead = false
        await finishPass(second)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0), "the same failed check again is no newer evidence")
        XCTAssertEqual(passRequests, 1)
    }

    // A pass's own evidence that adds a held row is not growth: an overlapping newer pass still ends the hold.
    func testAPairAPassItselfPublishesDoesNotOvertakeAnotherPass() async throws {
        let coordinator = await readCoordinator()
        try insertHeldPayment()
        let first = await startPass(coordinator)
        try insertChangeNote()
        let second = await startPass(coordinator)

        await finishPass(first)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "the first pass saw the row without its change")
        await finishPass(second)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
        XCTAssertEqual(passRequests, 0)
    }

    // A refused pass still counts the spend marks as any pass does: not one completed by the outcome's second.
    func testARefusedPassCompletedByTheOutcomesSecondCountsNoMark() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        coordinator.endShieldedSpend(ticket, sentNothing: false)
        let outcome = UInt64(now.timeIntervalSince1970)
        let pass = await startPass(coordinator, second: outcome)
        try insertHeldPayment()
        coordinator.evaluateShieldedHolds(trigger: "outcome")
        await finishPass(pass)
        XCTAssertEqual(coordinator.shieldedHolds.spending, [0])

        holdReads = false
        await completedPass(coordinator, second: outcome + 1)
        XCTAssertEqual(coordinator.shieldedHolds.spending, [0], "one pass after the outcome so far")
        await completedPass(coordinator, second: outcome + 2)
        XCTAssertEqual(coordinator.shieldedHolds.spending, [])
    }

    // A pass that completed by the outcome's second may have read the balance before the spend landed: it is not
    // counted, however late it is delivered.
    func testAPassCompletedByTheOutcomesSecondIsNotCounted() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        coordinator.endShieldedSpend(ticket, sentNothing: false)
        let outcome = UInt64(now.timeIntervalSince1970)
        for second in [outcome - 1, outcome] { await completedPass(coordinator, second: second) }
        await completedPass(coordinator, second: outcome + 1)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "one pass after it so far")
        await completedPass(coordinator, second: outcome + 5)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
    }

    // A stop and start on the same manager subscribes again: the event the manager already holds is not a new pass.
    func testTheSyncEventTheManagerAlreadyHoldsIsNotANewPass() async {
        let events = CurrentValueSubject<Int?, Never>(1)
        var delivered: [Int?] = []
        let subscription = PlatformAddressSyncCoordinator.newShieldedSyncEvents(events).sink { delivered.append($0) }
        XCTAssertEqual(delivered, [], "the cached event is not delivered")
        events.send(2)
        XCTAssertEqual(delivered, [2])
        subscription.cancel()
    }

    // The first pass completed after the outcome may have started before it: only the second, serialized behind it,
    // releases the mark, and its own read is on screen when it does.
    func testASentMarkWaitsForTheSecondPassAfterItsOutcome() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        coordinator.endShieldedSpend(ticket, sentNothing: false)

        localCredits = 3_000
        await completedPass(coordinator)
        XCTAssertEqual(coordinator.shieldedBalanceState.credits, 3_000, "the first pass's read landed")
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "that pass may have started before the spend landed")
        localCredits = 5_000
        await completedPass(coordinator)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
        XCTAssertEqual(coordinator.shieldedBalanceState.credits, 5_000, "released beside the second pass's own read")
    }

    func testASpendBeforeTheBalancesHoldsAreReadIsRefusedAsNotRead() async {
        readWallet = nil
        let coordinator = makeCoordinator()
        XCTAssertThrowsError(try coordinator.beginShieldedSpend(account: 0, walletId: walletId)) {
            XCTAssertEqual($0 as? ShieldedSpendRefusal, .balanceNotRead, "no balance yet")
        }
        await restoreBalance(coordinator)
        XCTAssertThrowsError(try coordinator.beginShieldedSpend(account: 0, walletId: walletId)) {
            XCTAssertEqual($0 as? ShieldedSpendRefusal, .balanceNotRead, "a balance with no hold read of its own")
        }
    }

    func testAStopKeepsTheHoldsOfTheBalanceItKeeps() async throws {
        try insertHeldPayment()
        let coordinator = await readCoordinator()
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))

        coordinator.resetIdentityShieldedScopeForWipe()
        coordinator.evaluateShieldedHolds(trigger: "sync-start")

        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "the same wallet: only a pass that finds the notes ends it")
    }

    func testABalanceOfAnotherWalletDropsTheHoldsAndAMarkHoldsOnlyItsOwnWallet() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        try insertHeldPayment()
        coordinator.evaluateShieldedHolds(trigger: "outcome")
        XCTAssertNotNil(coordinator.shieldedHolds.held[0])
        XCTAssertEqual(coordinator.shieldedHolds.spending, [0])

        await restoreBalance(coordinator, wallet: otherWalletId, state: .unavailable)

        XCTAssertEqual(coordinator.shieldedHolds.held, [:])
        XCTAssertEqual(coordinator.shieldedHolds.spending, [], "the other wallet's spend does not hold this one")

        // Back to the first wallet while its spend still runs: the spend holds it again.
        await restoreBalance(coordinator)
        coordinator.evaluateShieldedHolds(trigger: "restore")
        XCTAssertEqual(coordinator.shieldedHolds.spending, [0])
        coordinator.endShieldedSpend(ticket, sentNothing: true)
        await waitUntil { coordinator.shieldedHolds.spending.isEmpty }
        XCTAssertEqual(coordinator.shieldedHolds.spending, [])
    }

    func testABalanceShownBeforeItsHoldsAreReadIsHeldAndOneNotShownIsNot() async {
        let coordinator = makeCoordinator()
        await restoreBalance(coordinator, state: .unavailable)
        XCTAssertFalse(coordinator.shieldedHolds.unread, "no balance shown")

        await restoreBalance(coordinator, wallet: otherWalletId)
        XCTAssertTrue(coordinator.shieldedHolds.unread)
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))
        XCTAssertNil(coordinator.shieldedHolds.expectedCredits(of: 0, read: 1_000))

        readWallet = otherWalletId
        coordinator.evaluateShieldedHolds(trigger: "restore")
        XCTAssertFalse(coordinator.shieldedHolds.unread)
        XCTAssertFalse(coordinator.shieldedHolds.isHeld(0))
    }

    func testAMarkReleasedWithNothingToReadIsStillPublished() async throws {
        let coordinator = await readCoordinator()
        let ticket = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        readWallet = nil
        coordinator.endShieldedSpend(ticket, sentNothing: true)
        await waitUntil { coordinator.shieldedHolds.spending.isEmpty }
        XCTAssertEqual(coordinator.shieldedHolds.spending, [], "the mark's release does not wait for a hold read")

        readWallet = walletId
        let sent = try coordinator.beginShieldedSpend(account: 0, walletId: walletId)
        coordinator.endShieldedSpend(sent, sentNothing: false)
        readWallet = nil
        await completedPass(coordinator)
        await completedPass(coordinator)
        XCTAssertEqual(coordinator.shieldedHolds.spending, [])
    }

    func testTheCheckBeforeThePINReadsTheHoldsFirst() async throws {
        readWallet = nil
        let coordinator = makeCoordinator()
        await restoreBalance(coordinator)
        XCTAssertThrowsError(try coordinator.checkShieldedSpend(account: 0, walletId: walletId), "the restore's read found nothing")

        readWallet = walletId
        XCTAssertNoThrow(try coordinator.checkShieldedSpendNow(account: 0, walletId: walletId), "a read now answers")
    }

    // MARK: The one-transaction ceiling, apart from Max

    func testTheCeilingIsReadFromTheNotesAloneAndFailsClosedWithoutThem() async {
        XCTAssertEqual(
            ShieldedTransferCoordinator.oneTransactionCeiling(noteValues: [], feeKind: .transfer) { _ in 1 }, .noNotes)
        XCTAssertEqual(
            ShieldedTransferCoordinator.oneTransactionCeiling(noteValues: [5_000], feeKind: .transfer) { _ in nil },
            .unreadable)
        XCTAssertEqual(
            ShieldedTransferCoordinator.oneTransactionCeiling(noteValues: [5_000], feeKind: .transfer) { _ in 1_000 },
            .known(4_000))
        XCTAssertEqual(
            ShieldedTransferCoordinator.oneTransactionCeiling(noteValues: [500], feeKind: .transfer) { _ in 1_000 },
            .known(0), "notes below their fee carry nothing: the amount is refused as too large, not as a retry")
        XCTAssertEqual(
            ShieldedTransferCoordinator.oneTransactionCeiling(noteValues: [5_000], feeKind: .transfer) {
                $0 == 1 ? 1_000 : nil
            },
            .unreadable, "a fee the planner asks for and cannot read is not «nothing fits»")
        XCTAssertEqual(
            ShieldedTransferCoordinator.oneTransactionCeiling(noteValues: [5_000, 5_000, 5_000], feeKind: .transfer) {
                $0 == 3 ? nil : 1_000
            },
            .atLeast(9_000), "a prefix skipped for its unread fee may carry more than the best one read")
    }

    // MARK: Only accounts that can answer this session; only an SDK error is unknown (T94, EG1)

    @MainActor
    private final class OwnershipSDK: ShieldedAddressOwnershipSDKCalling {
        var activePrepared = false
        var failing = false
        var asked: [UInt32] = []
        /// An identity account that is bound and owns every address asked.
        var owning: UInt32?

        struct Failure: Error {}

        func isOwn(scope: ShieldedOwnershipScope, account: UInt32, address: Data) throws -> Bool? {
            asked.append(account)
            if failing { throw Failure() }
            if account == owning { return true }
            switch account {
            case 0: return false
            case IdentityShieldedAccountStore.accountBase: return activePrepared ? false : nil
            default: return nil // a registered identity that is not the active one: never bound this session
            }
        }
    }

    private func answeringCoordinator(_ sdk: OwnershipSDK) -> PlatformAddressSyncCoordinator {
        answeringCoordinator(sdk, ownership: ShieldedAddressOwnership(sdk: sdk))
    }

    private func answeringCoordinator(
        _ sdk: OwnershipSDK, ownership: ShieldedAddressOwnership
    ) -> PlatformAddressSyncCoordinator {
        let main = IdentityShieldedIdentityCandidate(
            identityId: Data(repeating: 1, count: 32), identityIndex: 0, isRegistered: true, isMain: true)
        let other = IdentityShieldedIdentityCandidate(
            identityId: Data(repeating: 2, count: 32), identityIndex: 1, isRegistered: true, isMain: false)
        let inputs = PlatformAddressSyncCoordinator.IdentityShieldedScopeInputs(
            walletId: walletId, network: "testnet", managerInstance: ObjectIdentifier(manager),
            candidates: [main, other])
        return PlatformAddressSyncCoordinator(
            identityShieldedStore: IdentityShieldedAccountStore(sdk: HoldFakeIdentityCalls()),
            notificationCenter: NotificationCenter(),
            identityShieldedScopeInputs: { _ in inputs },
            shieldedHoldReading: { [unowned self] coordinator in
                guard let context = try? self.context else { return nil }
                let scope = self.scope(self.walletId)
                return coordinator.shieldedHoldRead(in: context, scope: scope) { address, accounts in
                    ownership.owner(of: address, accounts: accounts, scope: scope)
                }
            },
            holdClock: { [unowned self] in self.now },
            holdLog: { [unowned self] in self.lines.append($0) },
            shieldedPassRequest: { _ in })
    }

    /// A payment to someone else whose change is already found: only an own paid output could still hold it.
    private func insertSettledPaymentWithItsChangeFound() throws {
        try insertHeldPayment()
        try insertChangeNote()
    }

    func testAnUnboundNonActiveIdentityIsAskedAndHoldsNothing() async throws {
        try insertSettledPaymentWithItsChangeFound()
        let sdk = OwnershipSDK()
        sdk.activePrepared = true
        let coordinator = answeringCoordinator(sdk)
        coordinator.refreshIdentityShieldedScope(trigger: "sync-start")
        await coordinator.identityShielded.preparation()

        coordinator.evaluateShieldedHolds(trigger: "test")

        XCTAssertEqual(coordinator.shieldedHolds.held, [:])
        XCTAssertTrue(sdk.asked.contains(IdentityShieldedAccountStore.accountBase + 1), "every registered identity is asked")
    }

    // A payment to a registered identity that is not the main one: the SDK binds and scans its account, so its paid
    // output is waited for.
    func testAPaymentToABoundNonMainIdentityHoldsUntilItsNoteIsFound() async throws {
        try insertSettledPaymentWithItsChangeFound()
        let sdk = OwnershipSDK()
        sdk.activePrepared = true
        sdk.owning = IdentityShieldedAccountStore.accountBase + 1
        let coordinator = answeringCoordinator(sdk)
        coordinator.refreshIdentityShieldedScope(trigger: "sync-start")
        await coordinator.identityShielded.preparation()

        coordinator.evaluateShieldedHolds(trigger: "test")

        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0))
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(IdentityShieldedAccountStore.accountBase + 1))
    }

    func testTheHoldCandidatesAreEveryRegisteredIdentityOfTheWalletWhicheverIsMain() async throws {
        let coordinator = answeringCoordinator(OwnershipSDK())
        coordinator.refreshIdentityShieldedScope(trigger: "sync-start")
        let base = IdentityShieldedAccountStore.accountBase
        XCTAssertEqual(coordinator.shieldedHoldCandidates(walletId: walletId), [0, base, base + 1])
        XCTAssertEqual(coordinator.shieldedHoldCandidates(walletId: otherWalletId), [0], "another wallet's are not")
    }

    func testALaunchEvaluationBeforePreparationThenThePreparationLeavesNoHold() async throws {
        try insertSettledPaymentWithItsChangeFound()
        let sdk = OwnershipSDK()
        let coordinator = answeringCoordinator(sdk)

        coordinator.refreshIdentityShieldedScope(trigger: "sync-start")
        XCTAssertEqual(coordinator.shieldedHolds.held, [:], "before preparation the active account is not own")

        sdk.activePrepared = true
        await coordinator.identityShielded.preparation()
        await waitUntil { sdk.asked.contains(IdentityShieldedAccountStore.accountBase) }
        XCTAssertEqual(coordinator.shieldedHolds.held, [:])
        XCTAssertTrue(sdk.asked.contains(IdentityShieldedAccountStore.accountBase), "evaluated again once prepared")
    }

    func testAnSDKErrorStillHoldsAndThePassAfterItRechecksIt() async throws {
        try insertSettledPaymentWithItsChangeFound()
        let sdk = OwnershipSDK()
        sdk.activePrepared = true
        sdk.failing = true
        let ownership = ShieldedAddressOwnership(sdk: sdk)
        let coordinator = answeringCoordinator(sdk, ownership: ownership)
        // The app's wiring: History's cache rechecks its held questions at each completed pass's count, before
        // the pass evaluates the hold.
        let reloads = HomeViewModel.ownershipReloads(
            store: coordinator.identityShielded,
            events: .init(
                passes: coordinator.$shieldedPassCount.eraseToAnyPublisher(),
                binds: coordinator.$shieldedBindCount.eraseToAnyPublisher(),
                walletAccounts: coordinator.$identityShieldedWalletAccounts.eraseToAnyPublisher()),
            cache: ownership,
            liveScope: { [unowned self] in self.scope($0) })
            .sink { _ in }
        defer { reloads.cancel() }
        coordinator.refreshIdentityShieldedScope(trigger: "sync-start")
        await coordinator.identityShielded.preparation()
        coordinator.evaluateShieldedHolds(trigger: "test")
        XCTAssertTrue(coordinator.shieldedHolds.isHeld(0), "an SDK error leaves ownership unknown: the hold stays")

        sdk.failing = false
        await completedPass(coordinator)

        XCTAssertEqual(coordinator.shieldedHolds.held, [:], "the new pass asks again and the payment is not own")
    }
}
