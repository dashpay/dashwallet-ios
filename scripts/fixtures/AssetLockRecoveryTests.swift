import Foundation
import XCTest
@testable import RecoveryHarness

@MainActor
final class AssetLockRecoveryTests: XCTestCase {
    override func setUp() async throws {
        PlatformAddressSyncCoordinator.shared.resume = nil
        ShieldedTransferCoordinator.rowLookup = { .none as CoreShieldedDrainRowIdentity }
        ShieldedTransferCoordinator.recordedRecipient = nil
        CoreShieldedDrainService.marker = .unavailable
        CoreShieldedDrainService.context = nil
        CoreShieldedDrainService.operation = nil
        CoreShieldedDrainService.statusReads = []
        SwiftDashSDKTransactionSender.CoinJoinWalletBinding.selected = nil
    }

    func testDrainRunnerKeepsARecipientRefusalWhetherTheStatusStaysPendingOrCannotBeRead() async {
        for statusRead in [Result<WalletDrainOutcome, Error>.success(Self.pendingDrain(0x91)),
                           .failure(CoreShieldedDrainService.TestError.contextChanged)] {
            let (runner, manager) = drainRunner(
                recorded: Data(repeating: 7, count: 43), markerRecipient: Data(repeating: 8, count: 43),
                statusRead: statusRead)
            _ = await runner.resumeCoreDrain(context: Self.drainContext)
            XCTAssertEqual(manager.calls, 0)
            XCTAssertEqual(runner.phase, .failed("test failure"), "\(statusRead)")
            XCTAssertEqual(runner.notice, .failed("test failure"), "\(statusRead)")
        }
    }

    /// A drain resume refused for good keeps the failure: a missing row
    /// keeps `.failed` though the drain reads pending; a recipient mismatch
    /// Rust classed `.maybeSent` (consumption unknown) is an unknown result,
    /// reported as pending.
    func testDrainRunnerKeepsOnlyARefusalThatEndedFailed() async {
        let recipient = Data(repeating: 7, count: 43)
        let (missing, missingManager) = drainRunner(
            recorded: recipient, markerRecipient: recipient, statusRead: .success(Self.pendingDrain(0x94)))
        ShieldedTransferCoordinator.rowLookup = { nil }
        _ = await missing.resumeCoreDrain(context: Self.drainContext)
        XCTAssertEqual(missingManager.calls, 0)
        guard case .failed = missing.phase else { return XCTFail("missing row: \(missing.phase)") }

        let (unknown, unknownManager) = drainRunner(
            recorded: recipient, markerRecipient: recipient, statusRead: .success(Self.pendingDrain(0x95)))
        unknownManager.error = PlatformWalletError.assetLockRecipientMismatch("consumption unknown")
        _ = await unknown.resumeCoreDrain(context: Self.drainContext)
        XCTAssertEqual(unknownManager.calls, 1)
        XCTAssertEqual(unknown.coordinator.resumeNext, .refused)
        XCTAssertEqual(unknown.phase, .submittedUnconfirmed)
        XCTAssertEqual(unknown.notice, .drainPending)
    }

    /// A resume that may have gone out (no class from Rust) reports the
    /// pending drain as pending.
    func testDrainRunnerReportsAnUnknownResumeOfAPendingDrainAsPending() async {
        let recipient = Data(repeating: 7, count: 43)
        let (runner, manager) = drainRunner(
            recorded: recipient, markerRecipient: recipient, statusRead: .success(Self.pendingDrain(0x92)))
        manager.error = PlatformWalletError.walletOperation("operation failed")
        _ = await runner.resumeCoreDrain(context: Self.drainContext)
        XCTAssertEqual(manager.calls, 1)
        XCTAssertEqual(runner.phase, .submittedUnconfirmed)
        XCTAssertEqual(runner.notice, .drainPending)
    }

    /// A resume Rust refused with the lock still held leaves the pending
    /// drain pending: its own Resume is the way on.
    func testDrainRunnerLeavesAPendingDrainPendingAfterARefusalThatPasses() async {
        let recipient = Data(repeating: 7, count: 43)
        let (runner, manager) = drainRunner(
            recorded: recipient, markerRecipient: recipient, statusRead: .success(Self.pendingDrain(0x93)))
        manager.error = LockHeldRefusal(outPoint: .init(txid: Data(repeating: 0x93, count: 32), vout: 0))
        _ = await runner.resumeCoreDrain(context: Self.drainContext)
        XCTAssertEqual(manager.calls, 1)
        XCTAssertEqual(runner.phase, .submittedUnconfirmed)
        XCTAssertEqual(runner.notice, .drainPending)
    }

    private static let drainContext = CoreShieldedDrainContext(
        walletId: Data(repeating: 0x61, count: 32), networkScope: "testnet")

    private static func pendingDrain(_ txidByte: UInt8) -> WalletDrainOutcome {
        WalletDrainOutcome(state: .pending, outpoint: .init(txidWire: Data(repeating: txidByte, count: 32), vout: 0))
    }

    /// A pending external drain whose lock row records `recorded` and whose
    /// marker names `markerRecipient`; the status re-read after the resume
    /// returns `statusRead`.
    private func drainRunner(recorded: Data, markerRecipient: Data, statusRead: Result<WalletDrainOutcome, Error>)
        -> (InternalTransferRunner, TestManager) {
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: Self.drainContext.walletId, shieldedRecipient: Data(repeating: 1, count: 43)))
        let operation = CoreShieldedDrainOperation(
            id: UUID(), context: Self.drainContext, recipient: .external(raw43: markerRecipient))
        let outcome = (try? statusRead.get()) ?? Self.pendingDrain(0x90)
        ShieldedTransferCoordinator.rowLookup = { .operation(operation.id) }
        ShieldedTransferCoordinator.recordedRecipient = recorded
        CoreShieldedDrainService.marker = .loaded(operation)
        CoreShieldedDrainService.context = Self.drainContext
        CoreShieldedDrainService.resolveManager = { _ in manager }
        CoreShieldedDrainService.operation = (operation, outcome)
        CoreShieldedDrainService.statusReads = [statusRead]
        addTeardownBlock { @MainActor in CoreShieldedDrainService.resolveManager = nil }
        return (InternalTransferRunner(coordinator), manager)
    }

    func testResumePaysTheRecipientTheSDKRecordedNotTheWalletsOwn() async {
        let wallet = Data(repeating: 0x51, count: 32)
        let recorded = Data(repeating: 7, count: 43)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        ShieldedTransferCoordinator.recordedRecipient = recorded
        await coordinator.resumeAssetLock(outPointTxidWire: Data(repeating: 0x81, count: 32), outPointVout: 0)
        XCTAssertEqual(coordinator.authorizations, 1)
        XCTAssertEqual(manager.calls, 1)
        XCTAssertEqual(manager.receivedRecipients.map(\.recipientRaw43), [recorded])
        XCTAssertEqual(coordinator.phase, .success)
    }

    func testResumeWithNoRecordedRecipientPaysTheOwnAddressAndSaysSo() async {
        let wallet = Data(repeating: 0x53, count: 32)
        let own = Data(repeating: 1, count: 43)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: own))
        // No recorded recipient, no drain operation, no caller recipient: a
        // lock rebuilt from chain, or one from before the SDK recorded them.
        await coordinator.resumeAssetLock(outPointTxidWire: Data(repeating: 0x83, count: 32), outPointVout: 0)
        XCTAssertEqual(manager.receivedRecipients.map(\.recipientRaw43), [own])
        XCTAssertEqual(coordinator.phase, .success)
        XCTAssertEqual(coordinator.lastResumeRecipientSource, .ownLegacy)
        XCTAssertTrue(coordinator.resumePaidOwnBalanceWithoutRecord)

        coordinator.reset()
        XCTAssertNil(coordinator.lastResumeRecipientSource)
        XCTAssertFalse(coordinator.resumePaidOwnBalanceWithoutRecord)
    }

    func testResumeToARecordedOrCallerRecipientIsAnOrdinaryCompletion() async {
        let wallet = Data(repeating: 0x54, count: 32)
        let own = Data(repeating: 1, count: 43)
        let recorded = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: wallet, shieldedRecipient: own))
        // Recorded as the wallet's own address: an internal transfer on record.
        ShieldedTransferCoordinator.recordedRecipient = own
        await recorded.resumeAssetLock(outPointTxidWire: Data(repeating: 0x84, count: 32), outPointVout: 0)
        XCTAssertEqual(recorded.phase, .success)
        XCTAssertEqual(recorded.lastResumeRecipientSource, .recorded)
        XCTAssertFalse(recorded.resumePaidOwnBalanceWithoutRecord)

        ShieldedTransferCoordinator.recordedRecipient = nil
        let caller = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: wallet, shieldedRecipient: own))
        await caller.resumeAssetLock(
            outPointTxidWire: Data(repeating: 0x85, count: 32), outPointVout: 0,
            recipientRaw43: Data(repeating: 8, count: 43))
        XCTAssertEqual(caller.phase, .success)
        XCTAssertEqual(caller.lastResumeRecipientSource, .caller)
        XCTAssertFalse(caller.resumePaidOwnBalanceWithoutRecord)
    }

    func testResumeRefusesACallerRecipientThatDiffersFromTheRecordedOne() async {
        let wallet = Data(repeating: 0x52, count: 32)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        ShieldedTransferCoordinator.recordedRecipient = Data(repeating: 7, count: 43)
        await coordinator.resumeAssetLock(
            outPointTxidWire: Data(repeating: 0x82, count: 32), outPointVout: 0,
            recipientRaw43: Data(repeating: 8, count: 43))
        XCTAssertEqual(coordinator.authorizations, 0)
        XCTAssertEqual(manager.calls, 0)
        XCTAssertEqual(coordinator.phase, .failed("test failure"))
    }

    func testPlatformResumePreservesConsumedReportAndRequiresExplicitRecheck() async {
        let wallet = Data(repeating: 0x44, count: 32)
        let walletHex = wallet.map { String(format: "%02x", $0) }.joined()
        let txid = Data(repeating: 0x64, count: 32)
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: wallet, shieldedRecipient: Data()))
        defer {
            AssetLockProbeStore.shared.clearForWallet(walletIdHex: walletHex)
            WalletEnvironment.activeWalletIdHex = nil
        }
        let previous = coordinator.failureStore.record(txidWire: txid, vout: 2,
                                                       error: PlatformWalletError.walletOperation("earlier"))
        var calls = 0
        PlatformAddressSyncCoordinator.shared.resume = { receivedTxid, vout, amount in
            calls += 1
            XCTAssertEqual(receivedTxid, txid)
            XCTAssertEqual(vout, 2)
            XCTAssertEqual(amount, 100)
            WalletEnvironment.activeWalletIdHex = "other-wallet"
            throw PlatformWalletError.assetLockAlreadyConsumed
        }
        await coordinator.resumeFundPlatform(outPointTxidWire: txid, outPointVout: 2, recipientAmountDuffs: 100)
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
        XCTAssertEqual(coordinator.lastResumeReport, .alreadyConsumed)
        XCTAssertEqual(coordinator.failureStore.failure(txidWire: txid, vout: 2), previous)
        XCTAssertTrue(AssetLockProbeStore.shared.contains(txid, vout: 2, walletIdHex: walletHex))
        XCTAssertFalse(AssetLockProbeStore.shared.contains(txid, vout: 3, walletIdHex: walletHex))
        XCTAssertFalse(AssetLockProbeStore.shared.contains(txid, vout: 2, walletIdHex: "other-wallet"))
        XCTAssertFalse(ShieldedTxLookup.shared.consumed.contains(txid))
        coordinator.reset() // Each service retry starts with an idle coordinator.
        await coordinator.resumeFundPlatform(outPointTxidWire: txid, outPointVout: 2,
                                             recipientAmountDuffs: 100, retryUnverifiedConsumption: false)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(coordinator.authorizations, 1)
        XCTAssertEqual(coordinator.lastResumeReport, .alreadyConsumed)
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
        coordinator.reset() // Each service retry starts with an idle coordinator.
        await coordinator.resumeFundPlatform(outPointTxidWire: txid, outPointVout: 2,
                                             recipientAmountDuffs: 100, retryUnverifiedConsumption: true)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(coordinator.authorizations, 2)
    }

    func testPlatformRecheckCannotSubmitAfterCancelledAuthorizationOrWalletSwitch() async {
        for cancelled in [true, false] {
            let manager = TestManager()
            let coordinator = ShieldedTransferCoordinator(environment: .init(
                manager: manager, walletId: Data([1]), shieldedRecipient: Data()))
            if cancelled {
                coordinator.authorizationError = CancellationError()
            } else {
                coordinator.onAuthorize = {
                    coordinator.basicEnvironmentOverride = .init(manager: manager, walletId: Data([2]), shieldedRecipient: Data())
                }
            }
            PlatformAddressSyncCoordinator.shared.resume = { _, _, _ in XCTFail("Unauthorized resume") }
            await coordinator.resumeFundPlatform(outPointTxidWire: Data([3]), outPointVout: 0, recipientAmountDuffs: 100)
            guard case .failed = coordinator.phase else { return XCTFail("Expected pre-submit refusal") }
            XCTAssertEqual(coordinator.authorizations, 1)
        }
    }

    func testPlatformResumeUncertaintyAndDefiniteFailureRemainDistinct() async {
        // A resume Rust refused with the lock still held is a definite failure
        // of this attempt; one it classed `.maybeSent`, or gave no class, is
        // an unknown result.
        let errors: [Error] = [SDKError.stateTransitionResultUnconfirmed("unknown"),
                               PlatformWalletError.transactionBroadcastUnconfirmed("unknown"),
                               LockHeldRefusal(outPoint: .init(txid: Data(repeating: 3, count: 32), vout: 0))]
        for (index, error) in errors.enumerated() {
            let coordinator = ShieldedTransferCoordinator(environment: .init(
                manager: TestManager(), walletId: Data([5]), shieldedRecipient: Data()))
            let txid = Data(repeating: UInt8(index + 1), count: 32)
            let previous = coordinator.failureStore.record(txidWire: txid, vout: 0,
                                                           error: PlatformWalletError.walletOperation("earlier"))
            PlatformAddressSyncCoordinator.shared.resume = { _, _, _ in throw error }
            await coordinator.resumeFundPlatform(outPointTxidWire: txid, outPointVout: 0, recipientAmountDuffs: 100)
            XCTAssertNil(coordinator.lastResumeReport)
            if index < 2 {
                XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
                XCTAssertEqual(coordinator.failureStore.failure(txidWire: txid, vout: 0), previous)
            } else {
                guard case .failed = coordinator.phase else { return XCTFail("Expected definite failure") }
                XCTAssertNotEqual(coordinator.failureStore.failure(txidWire: txid, vout: 0), previous)
            }
        }
    }

    func testExplicitSendRetryAuthorizesRecordedProbeAndPreservesUnverifiedOutcome() async {
        await checkExplicitSendRetryWithRecordedProbe(cancelAuthorization: false)
    }

    func testExplicitSendRetryWithRecordedProbeCannotSubmitWithoutAuthorization() async {
        await checkExplicitSendRetryWithRecordedProbe(cancelAuthorization: true)
    }

    func testExplicitCoinJoinRetryRechecksRecordedProbeWithoutAnotherDrain() async {
        await checkExplicitSendRetryWithRecordedProbe(cancelAuthorization: false, coinJoin: true)
    }

    func testExplicitCoinJoinRetryCannotSubmitWithoutAuthorization() async {
        await checkExplicitSendRetryWithRecordedProbe(cancelAuthorization: true, coinJoin: true)
    }

    /// A CoinJoin move whose result is unknown keeps saying so when its
    /// Resume stops (a refusal that left the lock held, a cancelled PIN), and
    /// keeps offering the Resume of that lock.
    func testAStoppedCoinJoinResumeKeepsTheUnknownResult() async {
        let wallet = Data(repeating: 0x35, count: 32)
        let txid = Data(repeating: 0x7c, count: 32)
        let manager = TestManager()
        manager.error = LockHeldRefusal(outPoint: .init(txid: txid, vout: 2))
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .submittedUnconfirmed
        coordinator.lastAssetLockOutPoint = .init(txidWire: txid, vout: 2)
        coordinator.lastAssetLockContext = .init(walletId: wallet, networkScope: "testnet")
        coordinator.unconfirmedMayResume = true
        let caller = CoinJoinRetryHarness(coordinator)
        let binding = SwiftDashSDKTransactionSender.CoinJoinWalletBinding(walletId: wallet, network: "testnet")
        SwiftDashSDKTransactionSender.CoinJoinWalletBinding.selected = binding
        caller.binding = binding
        caller.stage = .submittedUnconfirmed
        XCTAssertTrue(caller.canResumeUnconfirmedMove)

        await caller.retryShielded()

        XCTAssertEqual(manager.calls, 1)
        XCTAssertEqual(caller.stage, .submittedUnconfirmed)
        XCTAssertTrue(caller.canResumeUnconfirmedMove, "the lock is still the way on")
        XCTAssertEqual(caller.newDrainCalls, 0)

        // No wallet bound for a moment: nothing is asked, and the Resume stays.
        SwiftDashSDKTransactionSender.CoinJoinWalletBinding.selected = nil
        await caller.retryShielded()
        XCTAssertEqual(manager.calls, 1)
        XCTAssertEqual(caller.stage, .submittedUnconfirmed)
        XCTAssertTrue(caller.canResumeUnconfirmedMove)

        // Another wallet is active: the sheet keeps the unknown result, asks
        // nothing, and withdraws the Resume (that wallet's recovery owns it).
        SwiftDashSDKTransactionSender.CoinJoinWalletBinding.selected = .init(walletId: Data([9]), network: "testnet")
        await caller.retryShielded()
        XCTAssertEqual(manager.calls, 1)
        XCTAssertEqual(caller.stage, .submittedUnconfirmed)
        XCTAssertFalse(caller.canResumeUnconfirmedMove)
    }

    /// A CoinJoin Resume Rust refused for good (the lock will not resume:
    /// `.maybeSent`) keeps the unknown result but withdraws the Resume.
    func testACoinJoinResumeRefusedForGoodWithdrawsTheResume() async {
        let wallet = Data(repeating: 0x36, count: 32)
        let txid = Data(repeating: 0x7d, count: 32)
        let manager = TestManager()
        manager.error = MaybeSentRefusal()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .submittedUnconfirmed
        coordinator.lastAssetLockOutPoint = .init(txidWire: txid, vout: 2)
        coordinator.lastAssetLockContext = .init(walletId: wallet, networkScope: "testnet")
        coordinator.unconfirmedMayResume = true
        let caller = CoinJoinRetryHarness(coordinator)
        let binding = SwiftDashSDKTransactionSender.CoinJoinWalletBinding(walletId: wallet, network: "testnet")
        SwiftDashSDKTransactionSender.CoinJoinWalletBinding.selected = binding
        caller.binding = binding
        caller.stage = .submittedUnconfirmed

        await caller.retryShielded()

        XCTAssertEqual(manager.calls, 1)
        XCTAssertEqual(caller.stage, .submittedUnconfirmed)
        XCTAssertFalse(caller.canResumeUnconfirmedMove)
    }

    /// After a `.failed` attempt, the Send sheet offers its recorded lock
    /// again only where resuming is still the way on.
    func testTheSendSheetRetriesARecordedLockOnlyWhereThatIsTheWayOn() {
        let cases: [(ShieldedTransferCoordinator.ResumeNext, Bool)] = [
            (.again, true), (.refused, false), (.unknown, false), (.contextGone, false),
        ]
        for (failure, offered) in cases {
            let coordinator = ShieldedTransferCoordinator(environment: .init(
                manager: TestManager(), walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43)))
            coordinator.phase = .failed("test failure")
            coordinator.resumeNext = failure
            coordinator.lastAssetLockOutPoint = .init(txidWire: Data(repeating: 2, count: 32), vout: 0)
            let caller = SendRetryHarness(coordinator)
            caller.route = .coreToShielded
            caller.destinationRaw43 = Data(repeating: 6, count: 43)
            XCTAssertEqual(caller.canTryAgain, offered, "\(failure)")
        }
    }

    /// `retryLastAssetLock` itself refuses a recorded lock that will not
    /// resume, whatever button called it: no PIN, no resume call.
    func testRetryLastAssetLockRefusesALockThatWillNotResume() async {
        let wallet = Data(repeating: 0x5a, count: 32)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .failed("test failure")
        coordinator.resumeNext = .refused
        coordinator.lastAssetLockOutPoint = .init(txidWire: Data(repeating: 0x5b, count: 32), vout: 0)
        coordinator.lastAssetLockContext = .init(walletId: wallet, networkScope: "testnet")
        CoreShieldedDrainService.resolveManager = { _ in manager }
        defer { CoreShieldedDrainService.resolveManager = nil }

        await coordinator.retryLastAssetLock(recipientRaw43: Data(repeating: 6, count: 43))

        XCTAssertEqual(coordinator.authorizations, 0)
        XCTAssertEqual(manager.calls, 0)
        XCTAssertEqual(coordinator.phase, .failed("test failure"))
    }

    /// A CoinJoin resume Rust refused with the lock still held says the move
    /// may have been submitted and offers the resume again; a recipient that
    /// will not match offers nothing.
    func testACoinJoinResumeRefusalFromTheFailedStage() async {
        for (refusal, offered) in [
            (LockHeldRefusal(outPoint: .init(txid: Data(repeating: 0x7e, count: 32), vout: 2)) as Error, true),
            (PlatformWalletError.assetLockRecipientMismatch("other") as Error, false),
        ] {
            let wallet = Data(repeating: 0x37, count: 32)
            let manager = TestManager()
            manager.error = refusal
            let coordinator = ShieldedTransferCoordinator(environment: .init(
                manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
            coordinator.phase = .failed("test failure")
            coordinator.lastAssetLockOutPoint = .init(txidWire: Data(repeating: 0x7e, count: 32), vout: 2)
            let caller = CoinJoinRetryHarness(coordinator)
            let binding = SwiftDashSDKTransactionSender.CoinJoinWalletBinding(walletId: wallet, network: "testnet")
            SwiftDashSDKTransactionSender.CoinJoinWalletBinding.selected = binding
            caller.binding = binding
            caller.stage = .failed(message: "test failure", destination: .shielded)

            await caller.retryShielded()

            XCTAssertEqual(manager.calls, 1, "\(refusal)")
            XCTAssertEqual(caller.stage, .failed(message: PossibleSendText.message,
                                                 destination: offered ? .shielded : nil), "\(refusal)")
        }
    }

    /// From the unknown-result screen, a CoinJoin resume refused because the
    /// recipient will not match keeps the unknown result and withdraws the
    /// Resume.
    func testACoinJoinResumeWithARecipientThatWillNotMatchWithdrawsTheResume() async {
        let wallet = Data(repeating: 0x38, count: 32)
        let txid = Data(repeating: 0x7f, count: 32)
        let manager = TestManager()
        manager.error = PlatformWalletError.assetLockRecipientMismatch("other")
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .submittedUnconfirmed
        coordinator.lastAssetLockOutPoint = .init(txidWire: txid, vout: 2)
        coordinator.lastAssetLockContext = .init(walletId: wallet, networkScope: "testnet")
        coordinator.unconfirmedMayResume = true
        let caller = CoinJoinRetryHarness(coordinator)
        let binding = SwiftDashSDKTransactionSender.CoinJoinWalletBinding(walletId: wallet, network: "testnet")
        SwiftDashSDKTransactionSender.CoinJoinWalletBinding.selected = binding
        caller.binding = binding
        caller.stage = .submittedUnconfirmed

        await caller.retryShielded()

        XCTAssertEqual(manager.calls, 1)
        XCTAssertEqual(caller.stage, .submittedUnconfirmed)
        XCTAssertFalse(caller.canResumeUnconfirmedMove)
    }

    /// A CoinJoin tap that outlived its button asks nothing: the screen no
    /// longer offers the resume.
    func testACoinJoinTapThatOutlivedItsButtonStartsNothing() async {
        let wallet = Data(repeating: 0x68, count: 32)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .failed("test failure")
        coordinator.lastAssetLockOutPoint = .init(txidWire: Data(repeating: 0x69, count: 32), vout: 1)
        let caller = CoinJoinRetryHarness(coordinator)
        let binding = SwiftDashSDKTransactionSender.CoinJoinWalletBinding(walletId: wallet, network: "testnet")
        SwiftDashSDKTransactionSender.CoinJoinWalletBinding.selected = binding
        caller.binding = binding
        caller.stage = .failed(message: "refused for good", destination: nil)
        await caller.retryShielded()
        XCTAssertEqual(coordinator.authorizations, 0)
        XCTAssertEqual(manager.calls, 0)
        XCTAssertEqual(caller.stage, .failed(message: "refused for good", destination: nil))
    }

    /// A stale Resume tap on the unknown-result screen after the Resume was
    /// withdrawn starts nothing; on the success screen nothing is left.
    func testACoinJoinResumeTapAfterItWasWithdrawnStartsNothing() {
        typealias Harness = CoinJoinRetryHarness
        XCTAssertFalse(Harness.offersRetry(stage: .submittedUnconfirmed, canResumeUnconfirmedMove: false))
        XCTAssertTrue(Harness.offersRetry(stage: .submittedUnconfirmed, canResumeUnconfirmedMove: true))
        XCTAssertFalse(Harness.offersRetry(stage: .success(.shielded), canResumeUnconfirmedMove: true))
        XCTAssertTrue(Harness.offersRetry(stage: .failed(message: "x", destination: .shielded),
                                          canResumeUnconfirmedMove: false))
    }

    /// No wallet bound for a moment leaves a CoinJoin failure as it is: its
    /// "may have been submitted" text and its Try again.
    func testACoinJoinRetryWithNoWalletBoundKeepsTheFailureText() async {
        let wallet = Data(repeating: 0x6a, count: 32)
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .failed("test failure")
        coordinator.lastAssetLockOutPoint = .init(txidWire: Data(repeating: 0x6b, count: 32), vout: 1)
        let caller = CoinJoinRetryHarness(coordinator)
        caller.binding = .init(walletId: wallet, network: "testnet")
        caller.stage = .failed(message: PossibleSendText.message, destination: .shielded)
        SwiftDashSDKTransactionSender.CoinJoinWalletBinding.selected = nil
        await caller.retryShielded()
        XCTAssertEqual(caller.stage, .failed(message: PossibleSendText.message, destination: .shielded))
    }

    /// With no committed lock, a failure Rust does not allow running again
    /// offers no Try again on the CoinJoin sheet.
    func testACoinJoinFailureRustDoesNotAllowAgainOffersNoRetry() {
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.spendCalled = true
        coordinator.handlePlatformSpendError(NotSentRefusal())
        let caller = CoinJoinRetryHarness(coordinator)
        caller.finishFromCoordinatorPhase()
        XCTAssertEqual(caller.stage, .failed(message: "test failure", destination: nil),
                       "nothing sent, but the stand-in is not retryable")
    }

    func testCoinJoinChoiceAfterCancelledRecoveryKeepsSameLock() async {
        await checkExplicitSendRetryWithRecordedProbe(cancelAuthorization: true, coinJoin: true, fromChoice: true)
    }

    private func checkExplicitSendRetryWithRecordedProbe(cancelAuthorization: Bool, coinJoin: Bool = false,
                                                         fromChoice: Bool = false) async {
        let wallet = Data(repeating: 0x33, count: 32)
        let walletHex = wallet.map { String(format: "%02x", $0) }.joined()
        let txid = Data(repeating: 0x7a, count: 32)
        let recipient = Data(repeating: 5, count: 43)
        defer {
            AssetLockProbeStore.shared.clearForWallet(walletIdHex: walletHex)
            CoreShieldedDrainService.resolveManager = nil
        }
        AssetLockProbeStore.shared.record(txid: txid, vout: 3, walletIdHex: walletHex)
        let manager = TestManager()
        manager.error = PlatformWalletError.assetLockAlreadyConsumed
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .failed("test failure")
        coordinator.lastAssetLockContext = .init(walletId: wallet, networkScope: "testnet")
        CoreShieldedDrainService.resolveManager = { context in
            XCTAssertEqual(context.walletId, wallet)
            return manager
        }
        coordinator.lastAssetLockOutPoint = .init(txidWire: txid, vout: 3)
        if cancelAuthorization { coordinator.authorizationError = CancellationError() }

        if coinJoin {
            let caller = CoinJoinRetryHarness(coordinator)
            let binding = SwiftDashSDKTransactionSender.CoinJoinWalletBinding(walletId: wallet, network: "testnet")
            caller.binding = binding
            SwiftDashSDKTransactionSender.CoinJoinWalletBinding.selected = binding
            await caller.retryShielded()
            XCTAssertEqual(caller.stage, cancelAuthorization ? CoinJoinRetryHarness.unresumedLockStage : .submittedUnconfirmed)
            if fromChoice {
                coordinator.authorizationError = nil
                await caller.moveToShielded()
                XCTAssertEqual(caller.stage, .submittedUnconfirmed)
            }
            XCTAssertEqual(caller.newDrainCalls, 0)
            if cancelAuthorization && !fromChoice {
                XCTAssertEqual(caller.committedLock?.txidWire, txid)
                XCTAssertEqual(caller.committedLock?.vout, 3)
            }
        } else {
            await coordinator.retryLastAssetLock(recipientRaw43: recipient)
        }

        XCTAssertEqual(coordinator.authorizations, fromChoice ? 2 : 1)
        if !coinJoin {
            XCTAssertEqual(coordinator.lastAssetLockOutPoint?.txidWire, txid)
            XCTAssertEqual(coordinator.lastAssetLockOutPoint?.vout, 3)
        }
        XCTAssertTrue(AssetLockProbeStore.shared.contains(txid, vout: 3, walletIdHex: walletHex))
        if cancelAuthorization && !fromChoice {
            XCTAssertEqual(manager.calls, 0)
            XCTAssertEqual(coordinator.phase, coinJoin ? .idle : .failed("Authentication cancelled"))
        } else {
            XCTAssertEqual(manager.calls, 1)
            XCTAssertEqual(manager.receivedTxid, txid)
            XCTAssertEqual(manager.receivedVout, 3)
            XCTAssertEqual(manager.receivedRecipients.map(\.recipientRaw43),
                           [coinJoin ? Data(repeating: 1, count: 43) : recipient])
            XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
        }
    }

    func testExplicitRetryCannotOverrideDrainMarkerRecipient() async {
        let wallet = Data(repeating: 0x34, count: 32)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        let operation = CoreShieldedDrainOperation(
            id: UUID(), context: .init(walletId: wallet, networkScope: "testnet"),
            recipient: .external(raw43: Data(repeating: 2, count: 43)))
        ShieldedTransferCoordinator.rowLookup = { .operation(operation.id) }
        CoreShieldedDrainService.marker = .loaded(operation)
        await coordinator.resumeAssetLock(
            outPointTxidWire: Data(repeating: 3, count: 32), outPointVout: 0,
            recipientRaw43: Data(repeating: 4, count: 43), retryUnverifiedConsumption: true)
        XCTAssertEqual(coordinator.authorizations, 0)
        XCTAssertEqual(manager.calls, 0)
        XCTAssertEqual(coordinator.phase, .failed("test failure"))
    }

    func testCoinJoinRetryRefusesChangedWalletWithoutNewDrain() async {
        let wallet = Data(repeating: 0x35, count: 32)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .failed("test failure")
        coordinator.lastAssetLockOutPoint = .init(txidWire: Data(repeating: 5, count: 32), vout: 1)
        let caller = CoinJoinRetryHarness(coordinator)
        caller.binding = .init(walletId: wallet, network: "testnet")
        SwiftDashSDKTransactionSender.CoinJoinWalletBinding.selected = .init(walletId: Data([9]), network: "testnet")
        await caller.retryShielded()
        // That wallet's recovery owns the lock: no Try again here, and the
        // lock may still pay from it.
        XCTAssertEqual(caller.stage, .failed(message: PossibleSendText.message, destination: nil))
        XCTAssertNotNil(caller.committedLock)
        XCTAssertEqual(coordinator.authorizations, 0)
        XCTAssertEqual(manager.calls, 0)
        XCTAssertEqual(caller.newDrainCalls, 0)
    }

    func testOtherSendFailureRetainsOrdinaryRetry() {
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .failed("test failure")
        coordinator.lastFailure = NSError(domain: "test", code: 1)
        coordinator.lastFailureMaySendAgain = true
        let caller = SendRetryHarness(coordinator)
        caller.tryAgain()
        XCTAssertEqual(caller.cancellations, 0)
        XCTAssertEqual(caller.confirmations, 1)
        XCTAssertEqual(coordinator.phase, .idle)
    }

    /// A tap that outlived its Try again button starts no fresh payment
    /// after a failure that does not allow one.
    func testTryAgainStartsNoPaymentTheFailureDoesNotAllow() {
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .failed("test failure")
        coordinator.lastFailureMaySendAgain = false
        let caller = SendRetryHarness(coordinator)
        caller.tryAgain()
        XCTAssertEqual(caller.confirmations, 0)
        XCTAssertEqual(coordinator.phase, .failed("test failure"))
    }

    func testFeeRefusalSubmitsAgainAtTheReportedFee() {
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .failed("test failure")
        coordinator.lastFailure = ShieldedTransferCoordinator.CoordinatorError.assetLockFeeRose(feeDuffs: 30_000)
        coordinator.lastFailureMaySendAgain = true
        let caller = SendRetryHarness(coordinator)
        caller.route = .coreToShielded
        caller.destinationRaw43 = Data(repeating: 2, count: 43)
        caller.confirmedLockMinerFeeDuffs = 22_600
        XCTAssertEqual(caller.coreLockMinerFeeDuffs, 30_000, "the sheet shows the fee the SDK reported")

        caller.tryAgain()

        XCTAssertEqual(caller.submittedCeilings, [30_000])
        XCTAssertEqual(coordinator.phase, .idle)
        XCTAssertNil(coordinator.lastFailure)
        XCTAssertEqual(caller.coreLockMinerFeeDuffs, 30_000, "the raised fee outlives the coordinator's reset")
        XCTAssertEqual(coordinator.authorizations, 0, "no recorded lock is resumed")
        XCTAssertEqual(manager.calls, 0)
    }

    func testOtherCoreToShieldedFailureSubmitsAgainAtTheConfirmedFee() {
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .failed("test failure")
        coordinator.lastFailure = NSError(domain: "test", code: 1)
        coordinator.lastFailureMaySendAgain = true
        let caller = SendRetryHarness(coordinator)
        caller.route = .coreToShielded
        caller.destinationRaw43 = Data(repeating: 2, count: 43)
        caller.confirmedLockMinerFeeDuffs = 22_600

        caller.tryAgain()

        XCTAssertEqual(caller.submittedCeilings, [22_600])
        XCTAssertEqual(manager.calls, 0)
    }

    func testDirectRecoverySheetRecordsSpentProbeUnderOriginatingWallet() async {
        let wallet = Data(repeating: 0x29, count: 32)
        let walletHex = wallet.map { String(format: "%02x", $0) }.joined()
        let txid = Data(repeating: 0x76, count: 32)
        defer {
            AssetLockProbeStore.shared.clearForWallet(walletIdHex: walletHex)
            WalletEnvironment.activeWalletIdHex = nil
        }
        AssetLockProbeStore.shared.clearForWallet(walletIdHex: walletHex)
        WalletEnvironment.activeWalletIdHex = walletHex
        let manager = TestManager()
        manager.error = PlatformWalletError.assetLockAlreadyConsumed
        let environment = ShieldedTransferCoordinator.Environment(manager: manager, walletId: wallet,
                                                                  shieldedRecipient: Data(repeating: 1, count: 43))
        let coordinator = ShieldedTransferCoordinator(environment: environment)
        coordinator.onAuthorize = { WalletEnvironment.activeWalletIdHex = "another-wallet" }
        await coordinator.resumeAssetLock(outPointTxidWire: txid, outPointVout: 0)
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
        XCTAssertEqual(manager.receivedTxid, txid)
        XCTAssertTrue(AssetLockProbeStore.shared.contains(txid, vout: 0, walletIdHex: walletHex))
        XCTAssertFalse(AssetLockProbeStore.shared.contains(txid, vout: 0))

        // A new presenter (or relaunch) must not authorize or submit again.
        let reopened = ShieldedTransferCoordinator(environment: environment)
        await reopened.resumeAssetLock(outPointTxidWire: txid, outPointVout: 0)
        XCTAssertEqual(reopened.phase, .submittedUnconfirmed)
        XCTAssertEqual(reopened.authorizations, 0)
        XCTAssertEqual(manager.calls, 1)
        let reloaded = AssetLockProbeStore()
        XCTAssertTrue(reloaded.contains(txid, vout: 0, walletIdHex: walletHex))
    }

    func testExplicitRetryRechecksSameOutpointAfterUnverifiedConsumptionReport() async {
        let wallet = Data(repeating: 0x32, count: 32)
        let walletHex = wallet.map { String(format: "%02x", $0) }.joined()
        let txid = Data(repeating: 0x79, count: 32)
        defer { AssetLockProbeStore.shared.clearForWallet(walletIdHex: walletHex) }
        AssetLockProbeStore.shared.record(txid: txid, vout: 2, walletIdHex: walletHex)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        await coordinator.resumeAssetLock(outPointTxidWire: txid, outPointVout: 2,
                                          retryUnverifiedConsumption: true)
        XCTAssertEqual(coordinator.authorizations, 1)
        XCTAssertEqual(manager.calls, 1)
        XCTAssertEqual(manager.receivedTxid, txid)
        XCTAssertEqual(coordinator.phase, .success)
    }

    func testLegacyTxidProbeCannotSuppressEveryCreditOutput() {
        let suite = "RecoveryHarness-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let txid = Data(repeating: 3, count: 32)
        defaults.set([txid], forKey: "assetLockProbe.v1.alreadySpentTxids_A")
        let store = AssetLockProbeStore(defaults: defaults)
        XCTAssertFalse(store.contains(txid, vout: 0, walletIdHex: "A"))
        XCTAssertFalse(store.contains(txid, vout: 1, walletIdHex: "A"))
        store.record(txid: txid, vout: 1, walletIdHex: "A")
        let reloaded = AssetLockProbeStore(defaults: defaults)
        XCTAssertTrue(reloaded.contains(txid, vout: 1, walletIdHex: "A"))
        XCTAssertFalse(reloaded.contains(txid, vout: 0, walletIdHex: "A"))
        store.resetForWipe()
        XCTAssertNil(defaults.object(forKey: "assetLockProbe.v1.alreadySpentTxids_A"))
        XCTAssertFalse(AssetLockProbeStore(defaults: defaults).contains(txid, vout: 1, walletIdHex: "A"))
    }

    func testTimeoutDoesNotInventAnAlreadySpentProbe() async {
        let wallet = Data(repeating: 0x30, count: 32)
        let walletHex = wallet.map { String(format: "%02x", $0) }.joined()
        defer { AssetLockProbeStore.shared.clearForWallet(walletIdHex: walletHex) }
        AssetLockProbeStore.shared.clearForWallet(walletIdHex: walletHex)
        let txid = Data(repeating: 0x77, count: 32)
        let manager = TestManager()
        manager.error = PlatformWalletError.shieldedSpendUnconfirmed
        let coordinator = ShieldedTransferCoordinator(environment: .init(manager: manager, walletId: wallet,
                                                                         shieldedRecipient: Data(repeating: 1, count: 43)))
        await coordinator.resumeAssetLock(outPointTxidWire: txid, outPointVout: 0)
        XCTAssertFalse(AssetLockProbeStore.shared.contains(txid, vout: 0, walletIdHex: walletHex))
        XCTAssertNil(coordinator.lastResumeReport)
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
    }

    func testDrainContextChangeAfterAuthorizationNeverResubmitsAssetLock() async {
        let wallet = Data(repeating: 0x31, count: 32)
        let txid = Data(repeating: 0x78, count: 32)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        CoreShieldedDrainService.resolveManager = { _ in manager }
        defer { CoreShieldedDrainService.resolveManager = nil }
        coordinator.onAuthorize = {
            CoreShieldedDrainService.resolveManager = { _ in
                throw CoreShieldedDrainService.TestError.contextChanged
            }
        }
        await coordinator.resumeAssetLock(
            outPointTxidWire: txid, outPointVout: 0,
            expectedDrainContext: .init(walletId: wallet, networkScope: "testnet"))
        XCTAssertEqual(coordinator.authorizations, 1)
        XCTAssertEqual(coordinator.phase, .failed("test failure"))
        XCTAssertEqual(manager.calls, 0)
        XCTAssertNil(manager.receivedTxid)
    }

    func testProbePersistenceIsWalletScopedAndNeverMarksAnotherOutpoint() {
        let suite = "RecoveryHarness-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AssetLockProbeStore(defaults: defaults)
        let txid = Data(repeating: 1, count: 32)
        store.record(txid: txid, vout: 0, walletIdHex: "A")
        let reloaded = AssetLockProbeStore(defaults: defaults)
        XCTAssertTrue(reloaded.contains(txid, vout: 0, walletIdHex: "A"))
        XCTAssertFalse(reloaded.contains(txid, vout: 0, walletIdHex: "B"))
        XCTAssertFalse(reloaded.contains(Data(repeating: 2, count: 32), vout: 0, walletIdHex: "A"))
        reloaded.clearForWallet(walletIdHex: "B")
        XCTAssertTrue(reloaded.contains(txid, vout: 0, walletIdHex: "A"))
        reloaded.clearForWallet(walletIdHex: "A")
        XCTAssertFalse(AssetLockProbeStore(defaults: defaults).contains(txid, vout: 0, walletIdHex: "A"))
    }
    func testAmbiguousBroadcastDoesNotBecomeFailureOrSpentProbe() async {
        let wallet = Data(repeating: 0x42, count: 32)
        let walletHex = wallet.map { String(format: "%02x", $0) }.joined()
        defer { AssetLockProbeStore.shared.clearForWallet(walletIdHex: walletHex) }
        let manager = TestManager()
        manager.error = PlatformWalletError.transactionBroadcastUnconfirmed("lost acknowledgement")
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        let txid = Data(repeating: 0x43, count: 32)
        let previousFailure = coordinator.failureStore.record(
            txidWire: txid, vout: 2, error: PlatformWalletError.walletOperation("earlier refusal"))
        await coordinator.resumeAssetLock(outPointTxidWire: txid, outPointVout: 2)
        XCTAssertEqual(coordinator.failureStore.failure(txidWire: txid, vout: 2), previousFailure)
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
        XCTAssertNil(coordinator.lastResumeReport)
        XCTAssertFalse(AssetLockProbeStore.shared.contains(txid, vout: 2, walletIdHex: walletHex))
    }

    func testSDKAmbiguousBroadcastDoesNotBecomeFailureOrSpentProbe() async {
        let wallet = Data(repeating: 0x42, count: 32)
        let walletHex = wallet.map { String(format: "%02x", $0) }.joined()
        defer { AssetLockProbeStore.shared.clearForWallet(walletIdHex: walletHex) }
        let manager = TestManager()
        manager.error = SDKError.stateTransitionResultUnconfirmed("lost acknowledgement")
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        let txid = Data(repeating: 0x43, count: 32)
        let previousFailure = coordinator.failureStore.record(
            txidWire: txid, vout: 2, error: PlatformWalletError.walletOperation("earlier refusal"))
        await coordinator.resumeAssetLock(outPointTxidWire: txid, outPointVout: 2)
        XCTAssertEqual(coordinator.failureStore.failure(txidWire: txid, vout: 2), previousFailure)
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
        XCTAssertNil(coordinator.lastResumeReport)
        XCTAssertFalse(AssetLockProbeStore.shared.contains(txid, vout: 2, walletIdHex: walletHex))
    }

    func testUnconfirmedSendResumesRecordedLockToSameRecipient() async {
        let wallet = Data(repeating: 0x44, count: 32)
        let txid = Data(repeating: 0x45, count: 32)
        let recipient = Data(repeating: 6, count: 43)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        // What a fresh send leaves after an unknown broadcast result.
        coordinator.phase = .submittedUnconfirmed
        coordinator.lastAssetLockOutPoint = .init(txidWire: txid, vout: 1)
        coordinator.lastAssetLockContext = .init(walletId: wallet, networkScope: "testnet")
        // Rust said the lock is held: resuming it is the way on.
        coordinator.unconfirmedMayResume = true
        CoreShieldedDrainService.resolveManager = { _ in manager }
        defer { CoreShieldedDrainService.resolveManager = nil }
        let caller = SendRetryHarness(coordinator)
        caller.route = .coreToShielded
        caller.destinationRaw43 = recipient
        XCTAssertTrue(caller.canResumeUnconfirmedLock)

        await coordinator.retryLastAssetLock(recipientRaw43: recipient)

        XCTAssertEqual(coordinator.authorizations, 1)
        XCTAssertEqual(manager.calls, 1)
        XCTAssertEqual(manager.receivedTxid, txid)
        XCTAssertEqual(manager.receivedVout, 1)
        XCTAssertEqual(manager.receivedRecipients.map(\.recipientRaw43), [recipient])
        XCTAssertEqual(coordinator.phase, .success)
        XCTAssertEqual(coordinator.newAssetLockCalls, 0)
        XCTAssertEqual(caller.confirmations, 0)
    }

    func testUnconfirmedResumeStaysAvailableUntilPlatformReportsTheLockConsumed() async {
        let wallet = Data(repeating: 0x46, count: 32)
        let walletHex = wallet.map { String(format: "%02x", $0) }.joined()
        let txid = Data(repeating: 0x47, count: 32)
        let recipient = Data(repeating: 6, count: 43)
        defer {
            AssetLockProbeStore.shared.clearForWallet(walletIdHex: walletHex)
            CoreShieldedDrainService.resolveManager = nil
        }
        let manager = TestManager()
        manager.error = LockHeldRefusal(outPoint: .init(txid: txid, vout: 1))
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .submittedUnconfirmed
        coordinator.lastAssetLockOutPoint = .init(txidWire: txid, vout: 1)
        coordinator.lastAssetLockContext = .init(walletId: wallet, networkScope: "testnet")
        // Rust said the lock is held: resuming it is the way on.
        coordinator.unconfirmedMayResume = true
        CoreShieldedDrainService.resolveManager = { _ in manager }
        let caller = SendRetryHarness(coordinator)
        caller.route = .coreToShielded
        caller.destinationRaw43 = recipient

        // Rust refused the resume with the lock still held: the first result
        // stays unknown, and the same lock stays resumable.
        await coordinator.retryLastAssetLock(recipientRaw43: recipient)
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
        XCTAssertEqual(coordinator.lastAssetLockOutPoint?.txidWire, txid)
        XCTAssertTrue(caller.canResumeUnconfirmedLock)

        // Reported consumed: nothing is left to resume.
        manager.error = PlatformWalletError.assetLockAlreadyConsumed
        await coordinator.retryLastAssetLock(recipientRaw43: recipient)
        XCTAssertEqual(manager.calls, 2)
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
        XCTAssertEqual(coordinator.lastResumeReport, .alreadyConsumed)
        XCTAssertFalse(caller.canResumeUnconfirmedLock)
        await coordinator.retryLastAssetLock(recipientRaw43: recipient)
        XCTAssertEqual(manager.calls, 2)
        XCTAssertEqual(coordinator.newAssetLockCalls, 0)
    }

    /// A resume that may have gone out offers no Resume on the payment
    /// screen: Rust allows running no `.maybeSent` call again.
    func testAMaybeSentResumeOffersNoResume() async {
        let wallet = Data(repeating: 0x4c, count: 32)
        let txid = Data(repeating: 0x4d, count: 32)
        let recipient = Data(repeating: 6, count: 43)
        let manager = TestManager()
        manager.error = PlatformWalletError.transactionBroadcastUnconfirmed("lost acknowledgement")
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .submittedUnconfirmed
        coordinator.lastAssetLockOutPoint = .init(txidWire: txid, vout: 1)
        coordinator.lastAssetLockContext = .init(walletId: wallet, networkScope: "testnet")
        coordinator.unconfirmedMayResume = true
        CoreShieldedDrainService.resolveManager = { _ in manager }
        defer { CoreShieldedDrainService.resolveManager = nil }
        let caller = SendRetryHarness(coordinator)
        caller.route = .coreToShielded
        caller.destinationRaw43 = recipient

        await coordinator.retryLastAssetLock(recipientRaw43: recipient)

        XCTAssertEqual(manager.calls, 1)
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
        XCTAssertFalse(caller.canResumeUnconfirmedLock, "after .maybeSent the Home recovery finishes the lock")
        await coordinator.retryLastAssetLock(recipientRaw43: recipient)
        XCTAssertEqual(manager.calls, 1)
    }

    /// A fresh payment Rust classed `.lockHeld` ends unknown with Rust's lock
    /// recorded and its Resume offered.
    func testAFreshPaymentWithAHeldLockOffersItsResume() {
        let wallet = Data(repeating: 0x4e, count: 32)
        let held = Data(repeating: 0x4f, count: 32)
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.lastAssetLockContext = .init(walletId: wallet, networkScope: "testnet")
        coordinator.spendCalled = true
        coordinator.handlePlatformSpendError(LockHeldRefusal(outPoint: .init(txid: held, vout: 3)))
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
        XCTAssertEqual(coordinator.lastAssetLockOutPoint, .init(txidWire: held, vout: 3))
        XCTAssertTrue(coordinator.canResumeUnconfirmedAssetLock)
        XCTAssertFalse(coordinator.lastFailureSentNothing)

        // Unclassified after the spend call: unknown, nothing to resume by.
        let other = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        other.spendCalled = true
        other.handlePlatformSpendError(PlatformWalletError.walletOperation("no class"))
        XCTAssertEqual(other.phase, .submittedUnconfirmed)
        XCTAssertFalse(other.canResumeUnconfirmedAssetLock)

        // Proven unsent: a failure, not an unknown result.
        let unsent = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        unsent.spendCalled = true
        unsent.handlePlatformSpendError(NotSentRefusal())
        XCTAssertEqual(unsent.phase, .failed("test failure"))
    }

    /// A Resume from the unknown-result screen of a lock Rust will not
    /// resume (no longer tracked, already consumed: Rust classes it
    /// `.maybeSent`) keeps the unknown result but offers no Resume: the
    /// refusal would repeat. A recipient that did not match will not match
    /// the next time either.
    func testAResumeRefusedForGoodOffersNoResumeAgain() async {
        for refusal in [MaybeSentRefusal() as Error,
                        PlatformWalletError.assetLockRecipientMismatch("other recipient")] {
            await checkResumeRefusedForGood(refusal)
        }
    }

    private func checkResumeRefusedForGood(_ refusal: Error) async {
        let wallet = Data(repeating: 0x52, count: 32)
        let txid = Data(repeating: 0x53, count: 32)
        let recipient = Data(repeating: 6, count: 43)
        let manager = TestManager()
        manager.error = refusal
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .submittedUnconfirmed
        coordinator.lastAssetLockOutPoint = .init(txidWire: txid, vout: 1)
        coordinator.lastAssetLockContext = .init(walletId: wallet, networkScope: "testnet")
        coordinator.unconfirmedMayResume = true
        CoreShieldedDrainService.resolveManager = { _ in manager }
        defer { CoreShieldedDrainService.resolveManager = nil }
        let caller = SendRetryHarness(coordinator)
        caller.route = .coreToShielded
        caller.destinationRaw43 = recipient

        await coordinator.retryLastAssetLock(recipientRaw43: recipient)

        XCTAssertEqual(manager.calls, 1, "\(refusal)")
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed, "\(refusal)")
        XCTAssertFalse(caller.canResumeUnconfirmedLock, "\(refusal)")
    }

    /// A lock whose row is missing is refused before the PIN, the same way
    /// on every tap: the Send sheet withdraws its Resume and leaves the lock
    /// to the Home recovery (Roman, 2026-12-19). A lock whose wallet is no
    /// longer active withdraws it too.
    func testAResumeThatCannotStartHereWithdrawsTheResume() async {
        for missingRow in [true, false] {
            let wallet = Data(repeating: 0x5c, count: 32)
            let manager = TestManager()
            let coordinator = ShieldedTransferCoordinator(environment: .init(
                manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
            coordinator.phase = .submittedUnconfirmed
            coordinator.lastAssetLockOutPoint = .init(txidWire: Data(repeating: 0x5d, count: 32), vout: 1)
            coordinator.lastAssetLockContext = .init(walletId: wallet, networkScope: "testnet")
            coordinator.unconfirmedMayResume = true
            if missingRow {
                ShieldedTransferCoordinator.rowLookup = { nil }
                CoreShieldedDrainService.resolveManager = { _ in manager }
            } else {
                CoreShieldedDrainService.resolveManager = { _ in throw CoreShieldedDrainService.TestError.contextChanged }
            }
            defer { CoreShieldedDrainService.resolveManager = nil }
            let caller = SendRetryHarness(coordinator)
            caller.route = .coreToShielded
            caller.destinationRaw43 = Data(repeating: 6, count: 43)
            XCTAssertTrue(caller.canResumeUnconfirmedLock)

            await coordinator.retryLastAssetLock(recipientRaw43: caller.destinationRaw43)

            XCTAssertEqual(manager.calls, 0, "missing row: \(missingRow)")
            XCTAssertEqual(coordinator.phase, .submittedUnconfirmed, "missing row: \(missingRow)")
            XCTAssertEqual(coordinator.resumeNext, missingRow ? .refused : .contextGone)
            if missingRow {
                guard case ShieldedTransferCoordinator.CoordinatorError.assetLockRowMissing? =
                    coordinator.lastFailure as? ShieldedTransferCoordinator.CoordinatorError else {
                    return XCTFail("a missing row fails as assetLockRowMissing: \(String(describing: coordinator.lastFailure))")
                }
            }
            XCTAssertFalse(caller.canResumeUnconfirmedLock, "missing row: \(missingRow)")
        }
    }

    /// Each exit of a resume names what comes next; checked where a reader
    /// would act on it.
    func testResumeExitsNameWhatComesNext() async {
        // Wallet no longer bound after the PIN: gone.
        let wallet = Data(repeating: 0x60, count: 32)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        let binding = SwiftDashSDKTransactionSender.CoinJoinWalletBinding(walletId: wallet, network: "testnet")
        coordinator.onAuthorize = {
            SwiftDashSDKTransactionSender.CoinJoinWalletBinding.selected = .init(walletId: Data([9]), network: "testnet")
        }
        await coordinator.resumeAssetLock(
            outPointTxidWire: Data(repeating: 0x61, count: 32), outPointVout: 0, expecting: binding)
        XCTAssertEqual(manager.calls, 0)
        XCTAssertEqual(coordinator.resumeNext, .contextGone)

        // A cancelled PIN passes: the same lock is still the way on.
        let cancelled = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        cancelled.authorizationError = CancellationError()
        await cancelled.resumeAssetLock(outPointTxidWire: Data(repeating: 0x62, count: 32), outPointVout: 0)
        XCTAssertEqual(cancelled.resumeNext, .again)

        // A recipient that will not match is refused before the PIN.
        ShieldedTransferCoordinator.recordedRecipient = Data(repeating: 7, count: 43)
        let mismatch = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        await mismatch.resumeAssetLock(outPointTxidWire: Data(repeating: 0x63, count: 32), outPointVout: 0,
                                       recipientRaw43: Data(repeating: 8, count: 43))
        XCTAssertEqual(mismatch.authorizations, 0)
        XCTAssertEqual(mismatch.resumeNext, .refused)
    }

    /// After the PIN, no wallet bound for a moment passes: the same lock is
    /// still the way on.
    func testNoWalletBoundAfterThePinKeepsTheResume() async {
        let wallet = Data(repeating: 0x64, count: 32)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        let binding = SwiftDashSDKTransactionSender.CoinJoinWalletBinding(walletId: wallet, network: "testnet")
        coordinator.onAuthorize = { SwiftDashSDKTransactionSender.CoinJoinWalletBinding.selected = nil }
        await coordinator.resumeAssetLock(
            outPointTxidWire: Data(repeating: 0x65, count: 32), outPointVout: 0, expecting: binding)
        XCTAssertEqual(manager.calls, 0)
        XCTAssertEqual(coordinator.resumeNext, .again)
    }

    /// A CoinJoin resume with no wallet bound for a moment asks nothing and
    /// leaves the screen as it was (the failed stage's case:
    /// `testACoinJoinRetryWithNoWalletBoundKeepsTheFailureText`).
    func testACoinJoinRetryWithNoWalletBoundLeavesTheScreen() async {
        let wallet = Data(repeating: 0x66, count: 32)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .failed("test failure")
        coordinator.lastAssetLockOutPoint = .init(txidWire: Data(repeating: 0x67, count: 32), vout: 1)
        let caller = CoinJoinRetryHarness(coordinator)
        caller.binding = .init(walletId: wallet, network: "testnet")
        SwiftDashSDKTransactionSender.CoinJoinWalletBinding.selected = nil
        await caller.retryShielded()
        XCTAssertEqual(caller.stage, .choice, "the screen is left as it was")
        XCTAssertEqual(manager.calls, 0)
    }

    /// More exits name what comes next: a lock another attempt holds passes
    /// (`.again`); a lock Platform already reported consumed is an unknown
    /// result (`.unknown`).
    func testMoreResumeExitsNameWhatComesNext() async {
        let wallet = Data(repeating: 0x6c, count: 32)
        let walletHex = wallet.map { String(format: "%02x", $0) }.joined()
        let held = ShieldedAssetLocksInFlight.OutPoint(txidWire: Data(repeating: 0x6d, count: 32), vout: 0)
        ShieldedAssetLocksInFlight.shared.claimBuiltLock(held)
        let claimed = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        await claimed.resumeAssetLock(outPointTxidWire: held.txidWire, outPointVout: held.vout)
        XCTAssertEqual(claimed.resumeNext, .again)
        ShieldedAssetLocksInFlight.shared.release(held)

        let consumedTxid = Data(repeating: 0x6e, count: 32)
        AssetLockProbeStore.shared.record(txid: consumedTxid, vout: 0, walletIdHex: walletHex)
        defer { AssetLockProbeStore.shared.clearForWallet(walletIdHex: walletHex) }
        let skipped = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        await skipped.resumeAssetLock(outPointTxidWire: consumedTxid, outPointVout: 0)
        XCTAssertEqual(skipped.phase, .submittedUnconfirmed)
        XCTAssertEqual(skipped.resumeNext, .unknown)
    }

    /// The lock's context check: gone only when another wallet or network is
    /// active; an unavailable wallet passes.
    func testTheContextCheckTellsAGoneWalletFromAnUnavailableOne() {
        XCTAssertEqual(ShieldedTransferCoordinator.resumeNext(
            afterContextCheckFailedWith: CoreShieldedDrainService.TestError.contextChanged), .contextGone)
        XCTAssertEqual(ShieldedTransferCoordinator.resumeNext(
            afterContextCheckFailedWith: CoreShieldedDrainService.TestError.unavailable), .again)
    }

    /// The fee-ceiling refusal applies only with Rust's proof and no lock
    /// held: with a lock held it is not a refusal that sent nothing.
    func testAFeeRefusalWithALockHeldIsNotAFeeRefusal() {
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.spendCalled = true
        coordinator.lockHeld = true
        XCTAssertFalse(coordinator.handleFeeAboveCeiling(NotSentRefusal(feeDuffs: 30_000), lockDuffs: 100_000))
        XCTAssertNil(coordinator.raisedAssetLockFeeDuffs)
    }

    func testStoppedResumeKeepsTheUnknownResultInsteadOfAFailure() async {
        let wallet = Data(repeating: 0x4a, count: 32)
        let txid = Data(repeating: 0x4b, count: 32)
        let recipient = Data(repeating: 6, count: 43)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .submittedUnconfirmed
        coordinator.lastAssetLockOutPoint = .init(txidWire: txid, vout: 1)
        coordinator.lastAssetLockContext = .init(walletId: wallet, networkScope: "testnet")
        // Rust said the lock is held: resuming it is the way on.
        coordinator.unconfirmedMayResume = true
        CoreShieldedDrainService.resolveManager = { _ in manager }
        defer { CoreShieldedDrainService.resolveManager = nil }
        let caller = SendRetryHarness(coordinator)
        caller.route = .coreToShielded
        caller.destinationRaw43 = recipient

        // Cancelled PIN prompt.
        coordinator.authorizationError = CancellationError()
        await coordinator.retryLastAssetLock(recipientRaw43: recipient)
        XCTAssertEqual(manager.calls, 0)
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
        XCTAssertEqual(coordinator.lastAssetLockOutPoint?.txidWire, txid)
        XCTAssertTrue(caller.canResumeUnconfirmedLock)

        // A definite refusal of the resume itself: Rust left the lock held.
        coordinator.authorizationError = nil
        manager.error = LockHeldRefusal(outPoint: .init(txid: txid, vout: 1))
        await coordinator.retryLastAssetLock(recipientRaw43: recipient)
        XCTAssertEqual(manager.calls, 1)
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
        XCTAssertTrue(caller.canResumeUnconfirmedLock)

        // The wallet changed: nothing is asked and the state is kept.
        CoreShieldedDrainService.resolveManager = { _ in throw CoreShieldedDrainService.TestError.contextChanged }
        await coordinator.retryLastAssetLock(recipientRaw43: recipient)
        XCTAssertEqual(coordinator.authorizations, 2)
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
        XCTAssertEqual(coordinator.newAssetLockCalls, 0)
    }

    func testUnconfirmedSendWithoutRecordedLockOffersNoResume() async {
        let wallet = Data(repeating: 0x48, count: 32)
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .submittedUnconfirmed
        coordinator.lastAssetLockContext = .init(walletId: wallet, networkScope: "testnet")
        let caller = SendRetryHarness(coordinator)
        caller.route = .coreToShielded
        caller.destinationRaw43 = Data(repeating: 6, count: 43)
        XCTAssertFalse(caller.canResumeUnconfirmedLock)

        await coordinator.retryLastAssetLock(recipientRaw43: caller.destinationRaw43)
        XCTAssertEqual(coordinator.authorizations, 0)
        XCTAssertEqual(manager.calls, 0)
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)

        // A Max drain and the other routes keep their own recovery.
        coordinator.lastAssetLockOutPoint = .init(txidWire: Data(repeating: 0x49, count: 32), vout: 0)
        coordinator.unconfirmedMayResume = true
        XCTAssertTrue(caller.canResumeUnconfirmedLock)
        caller.isCoreDrain = true
        XCTAssertFalse(caller.canResumeUnconfirmedLock)
        caller.isCoreDrain = false
        caller.route = .platformToShielded
        XCTAssertFalse(caller.canResumeUnconfirmedLock)
    }

    /// An SDK failure after the spend call with no class from Rust proves
    /// nothing: a resume ends as an unknown result, not a failure to retry.
    func testAResumeFailureWithNoClassIsAnUnknownResult() async {
        let manager = TestManager()
        manager.error = PlatformWalletError.walletOperation("no class")
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: Data([9]), shieldedRecipient: Data(repeating: 1, count: 43)))
        await coordinator.resumeAssetLock(outPointTxidWire: Data(repeating: 5, count: 32), outPointVout: 0)
        XCTAssertEqual(coordinator.phase, .submittedUnconfirmed)
        XCTAssertFalse(coordinator.lastFailureSentNothing)
    }

    func testDefiniteFailureRemainsFailure() async {
        let manager = TestManager()
        manager.error = LockHeldRefusal(outPoint: .init(txid: Data(repeating: 4, count: 32), vout: 0))
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: Data([9]), shieldedRecipient: Data(repeating: 1, count: 43)))
        await coordinator.resumeAssetLock(outPointTxidWire: Data(repeating: 4, count: 32), outPointVout: 0)
        XCTAssertEqual(coordinator.phase, .failed("test failure"))
        XCTAssertNil(coordinator.lastResumeReport)
    }

    func testChangedWalletRefusesRetryAndKeepsOriginalLock() async {
        let manager = TestManager()
        let wallet = Data([8])
        let txid = Data(repeating: 8, count: 32)
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: wallet, shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .failed("test failure")
        coordinator.lastAssetLockOutPoint = .init(txidWire: txid, vout: 2)
        coordinator.lastAssetLockContext = .init(walletId: wallet, networkScope: "testnet")
        CoreShieldedDrainService.resolveManager = { _ in throw CoreShieldedDrainService.TestError.contextChanged }
        defer { CoreShieldedDrainService.resolveManager = nil }
        await coordinator.retryLastAssetLock()
        XCTAssertEqual(coordinator.lastAssetLockOutPoint?.txidWire, txid)
        XCTAssertEqual(coordinator.lastAssetLockOutPoint?.vout, 2)
        XCTAssertEqual(coordinator.authorizations, 0)
        XCTAssertEqual(manager.calls, 0)
        XCTAssertEqual(coordinator.newAssetLockCalls, 0)
    }

    func testAResumeFailureNeverProvesNothingWasSent() async {
        let manager = TestManager()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: Data(repeating: 0x53, count: 32), shieldedRecipient: Data(repeating: 1, count: 43)))
        ShieldedTransferCoordinator.recordedRecipient = Data(repeating: 7, count: 43)
        await coordinator.resumeAssetLock(
            outPointTxidWire: Data(repeating: 0x83, count: 32), outPointVout: 0,
            recipientRaw43: Data(repeating: 8, count: 43))
        XCTAssertEqual(coordinator.phase, .failed("test failure"))
        XCTAssertFalse(coordinator.lastFailureSentNothing, "the lock it resumes already spent the coins")
    }

    func testTheRunnerSettlesARouteFailureWithTheCoordinatorsProof() {
        let runner = InternalTransferRunner(ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43))))
        runner.isCoreDrainRecovery = true
        runner.coordinator.handleFailure(NotSentRefusal())
        runner.coordinator.spendCalled = true
        runner.coordinator.handleFailure(NSError(domain: "test", code: 1))
        runner.coordinator.lockHeld = true
        runner.coordinator.handleFailure(NotSentRefusal())
        XCTAssertEqual(runner.settlements, [true, false, false])
    }

    /// Combining coins leads to another payment: the runner offers it only
    /// after a failure that proved nothing was sent.
    func testTheRunnerOffersCombiningCoinsOnlyAfterAProvenNoSend() {
        let runner = InternalTransferRunner(ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43))))
        runner.request = InternalTransferRequest(kind: .route(0))
        runner.coordinator.spendCalled = true
        runner.coordinator.handleFailure(NotSentRefusal(inputLimit: true))
        XCTAssertEqual(runner.notice, .needsCoinConsolidation(AssetLockInputLimit.Check()))
        runner.coordinator.handleFailure(UnclassifiedInputLimit())
        XCTAssertEqual(runner.notice, .failed(PossibleSendText.message), "may have sent: no Combine, and it says so")
        runner.coordinator.handleFailure(NotSentRefusal())
        XCTAssertEqual(runner.notice, .failed("test failure"), "a proven no-send keeps its own text")
    }

    /// A fresh build that reported its lock holds the payment's coins: a
    /// later failure may have sent, unless Rust classed it `.notSent` (a
    /// definite rejection, which removes the lock again).
    func testAFreshLockThatWasBuiltHoldsThePayment() {
        let outPoint = ShieldedAssetLocksInFlight.OutPoint(txidWire: Data(repeating: 7, count: 32), vout: 0)
        let cases: [(Error?, Bool)] = [
            (nil, true),
            (MaybeSentRefusal(), true),
            (UnclassifiedFeeRefusal(feeDuffs: 1), true),
            (NotSentRefusal(), false),
            (PlatformWalletError.transactionBroadcastRejected("rejected"), false),
        ]
        for (failure, held) in cases {
            let coordinator = ShieldedTransferCoordinator(environment: .init(
                manager: TestManager(), walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43)))
            coordinator.spendCalled = true
            coordinator.finishNewAssetLock(NewAssetLockCapture(initialState: outPoint), armingRetryAfter: failure)
            XCTAssertEqual(coordinator.lockHeld, held, "\(String(describing: failure))")
            coordinator.handleFailure(NotSentRefusal())
            XCTAssertEqual(coordinator.lastFailureSentNothing, !held, "\(String(describing: failure))")
            ShieldedAssetLocksInFlight.shared.release(outPoint)
        }
    }

    /// A drain recovery resumes a lock that already exists: its own text
    /// says why it stopped.
    func testADrainRecoveryKeepsItsOwnFailureText() {
        let runner = InternalTransferRunner(ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43))))
        runner.isCoreDrainRecovery = true
        runner.coordinator.lockHeld = true
        runner.coordinator.handleFailure(NSError(domain: "test", code: 1))
        XCTAssertEqual(runner.notice, .failed("test failure"))
    }

    /// A new shield capacity leads to another payment: reported only after a
    /// failure that proved nothing was sent.
    func testTheRunnerReportsAShieldCapacityChangeOnlyAfterAProvenNoSend() {
        for (spendCalled, reported) in [(false, true), (true, false)] {
            let runner = InternalTransferRunner(ShieldedTransferCoordinator(environment: .init(
                manager: TestManager(), walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43))))
            runner.request = InternalTransferRequest(kind: .route(0))
            runner.coordinator.spendCalled = spendCalled
            runner.coordinator.handleFailure(ShieldedTransferCoordinator.CoordinatorError.platformShieldCapacityChanged(
                maxShieldableCredits: 5))
            XCTAssertEqual(runner.platformShieldCapacityChange != nil, reported, "spend called: \(spendCalled)")
        }
    }

    /// `handleFailure` builds the text from the failure's own proof: an
    /// input-limit refusal on a held lock may have paid.
    func testTheFailureTextReadsTheFailuresProof() {
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.handleFailure(NotSentRefusal(inputLimit: true))
        XCTAssertEqual(coordinator.phase, .failed("test failure"))
        coordinator.lockHeld = true
        coordinator.handleFailure(NotSentRefusal(inputLimit: true))
        XCTAssertEqual(coordinator.phase, .failed(PossibleSendText.message))
    }

    func testAResumeRefusalRustClassedNotSentStillMayHaveSent() async {
        let manager = TestManager()
        manager.error = NotSentRefusal()
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: manager, walletId: Data([9]), shieldedRecipient: Data(repeating: 1, count: 43)))
        await coordinator.resumeAssetLock(outPointTxidWire: Data(repeating: 6, count: 32), outPointVout: 0)
        XCTAssertEqual(manager.calls, 1, "the resume reached the SDK")
        XCTAssertEqual(coordinator.phase, .failed("test failure"))
        XCTAssertFalse(coordinator.lastFailureSentNothing, "Rust's .notSent is about the call; the lock holds the coins")
    }

    func testAFailureThatMayHaveSentOffersNoFreshSend() {
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .failed("test failure")
        coordinator.lastFailure = NSError(domain: "test", code: 1)
        let caller = SendRetryHarness(coordinator)
        caller.route = .coreToShielded
        caller.destinationRaw43 = Data(repeating: 2, count: 43)
        XCTAssertFalse(caller.canTryAgain, "no recorded lock to resume, and the send may have gone out")
        coordinator.lastFailureSentNothing = true
        XCTAssertFalse(caller.canTryAgain, "sent nothing, but the SDK does not allow running it again")
        coordinator.lastFailureMaySendAgain = true
        XCTAssertTrue(caller.canTryAgain, "a refusal the SDK allows to run again may be sent afresh")
    }

    func testARecordedLockIsResumedEvenWhenTheFailureMayHaveSent() {
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43)))
        coordinator.phase = .failed("test failure")
        coordinator.lastAssetLockOutPoint = .init(txidWire: Data(repeating: 3, count: 32), vout: 0)
        let caller = SendRetryHarness(coordinator)
        caller.route = .coreToShielded
        caller.destinationRaw43 = Data(repeating: 2, count: 43)
        XCTAssertTrue(caller.canTryAgain)
        XCTAssertTrue(caller.retriesRecordedLock)
        caller.isCoreDrain = true
        XCTAssertFalse(caller.canTryAgain, "a drain resumes from its marker, not from this sheet")
    }

    func testAFeeRefusalAfterTheSpendCallSettlesAsSentNothingOnlyWithRustsProof() {
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43)))
        let runner = InternalTransferRunner(coordinator)
        runner.isCoreDrainRecovery = true
        coordinator.spendCalled = true

        XCTAssertTrue(coordinator.handleFeeAboveCeiling(NotSentRefusal(feeDuffs: 30_000), lockDuffs: 100_000))
        XCTAssertTrue(coordinator.lastFailureSentNothing)
        XCTAssertTrue(coordinator.lastFailureMaySendAgain, "a new confirmation at the raised fee")
        XCTAssertEqual(coordinator.raisedAssetLockFeeDuffs, 30_000)

        XCTAssertFalse(
            coordinator.handleFeeAboveCeiling(UnclassifiedFeeRefusal(feeDuffs: 30_000), lockDuffs: 100_000),
            "no class, no proof: not a fee refusal that sent nothing")
        XCTAssertEqual(runner.settlements, [true])
    }

    func testTheSendSheetLeavesAsASendAfterAFailureThatMayHaveSent() {
        let coordinator = ShieldedTransferCoordinator(environment: .init(
            manager: TestManager(), walletId: Data([1]), shieldedRecipient: Data(repeating: 1, count: 43)))
        let caller = SendRetryHarness(coordinator)
        coordinator.phase = .failed("test failure")

        coordinator.lastFailureSentNothing = false
        caller.closeAction()
        XCTAssertEqual(caller.completions, 1)
        XCTAssertFalse(caller.isSwipeDismissible)

        coordinator.lastFailureSentNothing = true
        caller.closeAction()
        XCTAssertEqual(caller.cancellations, 1)
        XCTAssertTrue(caller.isSwipeDismissible)

        coordinator.phase = .proving
        XCTAssertFalse(caller.isSwipeDismissible, "never while sending")
    }

}
