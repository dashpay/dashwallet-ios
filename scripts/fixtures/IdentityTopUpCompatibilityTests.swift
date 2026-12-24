import XCTest
@testable import IdentityTopUpHarness

@MainActor final class IdentityTopUpCompatibilityTests: XCTestCase {
    let host = SwiftDashSDKHost.shared

    override func setUp() async throws {
        host.wallet = ManagedPlatformWallet()
        host.manager = NativeManager()
        host.modelContainer = ModelContainer()
        host.runningNetwork = .testnet
        SwiftDashSDKTransactionSender.coins = nil
    }

    func topUp() async throws -> UInt64 {
        try await IdentityCreditsTopUp().fromShielded(
            identityId: Data([2]), amountDuffs: 100,
            wallet: host.wallet!, modelContainer: host.modelContainer!)
    }

    func testAmbiguousSecondLegRetainsUnknownOutcome() async {
        let unknowns: [Error] = [
            SDKError.stateTransitionResultUnconfirmed("result unavailable"),
            PlatformWalletError.transactionBroadcastUnconfirmed("may be sent"),
            PlatformWalletError.shieldedSpendUnconfirmed("may be spent"),
        ]
        for unknown in unknowns {
            host.wallet = ManagedPlatformWallet()
            host.manager = NativeManager()
            host.wallet!.failure = unknown
            do {
                _ = try await topUp()
                XCTFail("Expected unknown broadcast outcome")
            } catch SDKError.stateTransitionResultUnconfirmed, PlatformWalletError.transactionBroadcastUnconfirmed,
                    PlatformWalletError.shieldedSpendUnconfirmed {
            } catch {
                XCTFail("Unknown outcome mislabeled as safe top-up from Platform: \(error)")
            }
            XCTAssertEqual(host.manager!.unshieldCalls, 1)
            XCTAssertEqual(host.wallet!.topUpCalls, 1)
        }
    }

    func testAmbiguousSecondLegSetsNonRetryablePresentationState() async {
        host.wallet!.failure = PlatformWalletError.transactionBroadcastUnconfirmed("proof unavailable after dispatch")
        let model = IdentityTopUpViewModel()
        let result = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertNil(result)
        XCTAssertTrue(model.submittedUnconfirmed)
        XCTAssertFalse(model.isProcessing)
        XCTAssertTrue(model.errorMessage?.contains("may have been submitted") == true)
        XCTAssertFalse(model.errorMessage?.contains("Finish the top-up from Platform") == true)
        XCTAssertEqual(host.manager!.unshieldCalls, 1)
        XCTAssertEqual(host.wallet!.topUpCalls, 1)
    }

    func testSettledFirstLegCannotUnshieldAgainAfterWarningDismissal() async {
        host.wallet!.failure = PlatformWalletError.walletOperation("rejected")
        let model = IdentityTopUpViewModel()
        let result = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertNil(result)
        XCTAssertTrue(model.movedToPlatform)
        XCTAssertFalse(model.submittedUnconfirmed)
        model.errorMessage = nil // Dismiss the warning, then try the same action.
        XCTAssertFalse(model.canTopUp(from: .shielded))
        XCTAssertFalse(model.canTopUp(from: .platform), "an unclassified second leg may have credited the identity")
        let retry = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertNil(retry)
        XCTAssertEqual(host.manager!.unshieldCalls, 1)
        XCTAssertEqual(host.wallet!.topUpCalls, 1)
    }

    /// The top-up is finished from Platform only after a second leg that
    /// proved it sent nothing; any other second-leg failure says the top-up
    /// may have gone out and closes every source.
    func testOnlyAProvenSecondLegRefusalLeavesPlatformToFinishFrom() async {
        let cases: [(PlatformWalletError, Bool)] = [
            (.classified(.init(delivery: .notSent)), true),
            (.classified(.init(delivery: .maybeSent)), false),
            (.walletOperation("unclassified"), false),
        ]
        for (failure, finishable) in cases {
            host.wallet = ManagedPlatformWallet()
            host.manager = NativeManager()
            host.wallet!.failure = failure
            let model = IdentityTopUpViewModel()
            _ = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
            XCTAssertTrue(model.movedToPlatform, "\(failure)")
            XCTAssertFalse(model.canTopUp(from: .shielded), "\(failure)")
            XCTAssertEqual(model.canTopUp(from: .platform), finishable, "\(failure)")
            XCTAssertEqual(model.mayHaveSent, !finishable, "\(failure)")
            XCTAssertEqual(model.errorMessage == PossibleSendText.message, !finishable, "\(failure)")
        }
    }

    func testSecondLegRefusalKeepsSettledFirstLeg() async {
        host.wallet!.failure = PlatformWalletError.walletOperation("rejected")
        do {
            _ = try await topUp()
            XCTFail("Expected second-leg refusal")
        } catch IdentityTopUpViewModel.TopUpError.movedToPlatform(let cause) {
            guard case PlatformWalletError.walletOperation = cause else {
                return XCTFail("Lost original refusal: \(cause)")
            }
        } catch {
            XCTFail("Lost settled first leg: \(error)")
        }
        XCTAssertEqual(host.manager!.unshieldCalls, 1)
        XCTAssertEqual(host.wallet!.topUpCalls, 1)
    }

    func testCancelledSecondLegRetainsUnknownOutcome() async {
        host.wallet!.failure = CancellationError()
        do {
            _ = try await topUp()
            XCTFail("Expected cancellation")
        } catch IdentityTopUpViewModel.TopUpError.secondLegCancelled {
        } catch {
            XCTFail("Cancellation was misclassified: \(error)")
        }
        XCTAssertEqual(host.manager!.unshieldCalls, 1)
        XCTAssertEqual(host.wallet!.topUpCalls, 1)
    }

    func testAmbiguousUnshieldDoesNotStartIdentityTopUp() async {
        host.manager!.failure = PlatformWalletError.shieldedSpendUnconfirmed("may be sent")
        do {
            _ = try await topUp()
            XCTFail("Expected unknown unshield outcome")
        } catch PlatformWalletError.shieldedSpendUnconfirmed {
        } catch {
            XCTFail("Unshield outcome was misclassified: \(error)")
        }
        XCTAssertEqual(host.manager!.unshieldCalls, 1)
        XCTAssertEqual(host.wallet!.topUpCalls, 0)
    }

    func testCancelledSecondLegBlocksFreshTopUpPresentation() async {
        host.wallet!.failure = CancellationError()
        let model = IdentityTopUpViewModel()
        let result = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertNil(result)
        XCTAssertTrue(model.submittedUnconfirmed)
        XCTAssertFalse(model.isProcessing)
        XCTAssertTrue(model.errorMessage?.contains("may have been submitted") == true)
        XCTAssertEqual(host.manager!.unshieldCalls, 1)
        XCTAssertEqual(host.wallet!.topUpCalls, 1)
    }

    func testFirstLegFailureNeverClaimsFundsLanded() async {
        host.manager!.failure = PlatformWalletError.walletOperation("rejected")
        do {
            _ = try await topUp()
            XCTFail("Expected first-leg refusal")
        } catch PlatformWalletError.walletOperation {
        } catch {
            XCTFail("First-leg failure was misclassified: \(error)")
        }
        XCTAssertEqual(host.wallet!.topUpCalls, 0)
    }

    func testTransparentInputLimitPreservesConsolidationPresentation() async {
        SwiftDashSDKTransactionSender.coins = (0..<101).map { _ in
            .init(isFinal: true, valueDuffs: 1_000_000, isCombinable: true)
        }
        let model = IdentityTopUpViewModel()
        let result = await model.topUp(identityId: Data([2]), amountDuffs: 99_000_000, source: .transparent)
        XCTAssertNil(result)
        XCTAssertNotNil(model.inputLimitCheck)
        XCTAssertFalse(model.submittedUnconfirmed)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(host.wallet!.topUpCalls, 0)
    }

    func testInputLimitPolicyDoesNotReclassifyUnknownSubmission() async {
        let check = AssetLockInputLimit.Check(amountDuffs: 100, inputBudget: 100)
        do {
            let _: UInt64 = try await AssetLockInputLimit.mappingRefusal(check) {
                throw PlatformWalletError.transactionBroadcastUnconfirmed("unknown")
            }
            XCTFail("Expected unknown submission")
        } catch PlatformWalletError.transactionBroadcastUnconfirmed {
        } catch {
            XCTFail("Unknown submission reclassified: \(error)")
        }
    }

    func testRunnerDoesNotCarryUnknownOutcomeIntoNextAuthorizedRequest() async {
        let runner = InternalTransferRunner()
        let request = InternalTransferRequest(amountDuffsUnsigned: 100)
        let firstWallet = host.wallet!
        firstWallet.failure = PlatformWalletError.transactionBroadcastUnconfirmed("unknown")
        await runner.runTopUp(.init(identityId: Data([2]), source: .shielded), request)
        XCTAssertEqual(runner.phase, .submittedUnconfirmed)
        XCTAssertEqual(firstWallet.topUpCalls, 1)
        // A new reviewed request can target another identity/runtime.
        host.wallet = ManagedPlatformWallet()
        host.wallet!.managedIdentityIds = [Data([3])]
        await runner.runTopUp(.init(identityId: Data([3]), source: .shielded), request)
        XCTAssertEqual(runner.phase, .success)
        XCTAssertEqual(runner.notice, .succeeded)
        XCTAssertEqual(host.wallet!.topUpCalls, 1)
        XCTAssertEqual(host.manager!.unshieldCalls, 2)
    }

    func testRunnerDoesNotCarryMovedFundsIntoNextAuthorizedRequest() async {
        let runner = InternalTransferRunner()
        let request = InternalTransferRequest(amountDuffsUnsigned: 100)
        let transfer = IdentityTopUpTransfer(identityId: Data([2]), source: .shielded)
        host.wallet!.failure = PlatformWalletError.walletOperation("refused")
        await runner.runTopUp(transfer, request)
        guard case .failed = runner.phase else { return XCTFail("Expected second-leg refusal") }
        XCTAssertEqual(host.manager!.unshieldCalls, 1)
        host.wallet!.failure = nil
        await runner.runTopUp(transfer, request)
        XCTAssertEqual(runner.phase, .success)
        XCTAssertEqual(runner.notice, .succeeded)
        XCTAssertEqual(host.manager!.unshieldCalls, 2)
        XCTAssertEqual(host.wallet!.topUpCalls, 2)
    }

    /// The Top Up sheet proved the identity is the wallet's (`requireActiveWallet`) on both credit routes, and hands
    /// History that proof with the wallet's id.
    func testTheSheetHandsHistoryItsOwnIdentityProof() async {
        for source in [IdentityTopUpViewModel.FundingSource.platform, .shielded] {
            host.wallet = ManagedPlatformWallet()
            host.manager = NativeManager()
            IdentityTopUpFromAddresses.owners = []
            _ = await IdentityTopUpViewModel().topUp(identityId: Data([2]), amountDuffs: 100, source: source)
            XCTAssertEqual(IdentityTopUpFromAddresses.owners, [.spendingWallet(host.wallet!.walletId)], "\(source)")
        }
    }

    func testSuccessfulTopUpCompletesBothLegs() async throws {
        let balance = try await topUp()
        XCTAssertEqual(balance, 97)
        XCTAssertEqual(host.manager!.unshieldCalls, 1)
        XCTAssertEqual(host.wallet!.topUpCalls, 1)
    }

    func testCompletedTopUpAnnouncesSuppliedCreditsAndLeavesNothingInFlight() async {
        var events: [IdentityTopUpDidComplete] = []
        let observer = NotificationCenter.default.addObserver(
            forName: IdentityTopUpDidComplete.name, object: nil, queue: nil
        ) { notification in
            if let event = IdentityTopUpDidComplete(notification: notification) { events.append(event) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let result = await IdentityTopUpViewModel().topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertEqual(result, 97)
        XCTAssertEqual(events.map(\.balanceAfter), [97])
        XCTAssertEqual(events.map(\.suppliedCredits), [100 * 1_000 - 5])
        XCTAssertFalse(IdentityTopUpsInFlight.shared.contains(
            .init(walletId: host.wallet!.walletId, network: .testnet, identityId: Data([2]))))
    }

    func testAnIdentityTheWalletDoesNotManageStopsEveryRouteBeforeAnyCall() async {
        let sources: [IdentityTopUpViewModel.FundingSource] = [.shielded, .platform, .transparent]
        for source in sources {
            host.wallet = ManagedPlatformWallet()
            host.manager = NativeManager()
            host.wallet!.managedIdentityIds = []
            let model = IdentityTopUpViewModel()
            let result = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: source)
            XCTAssertNil(result, "\(source)")
            XCTAssertEqual(model.errorMessage, IdentityTopUpViewModel.TopUpError.walletChanged.errorDescription, "\(source)")
            XCTAssertFalse(model.movedToPlatform, "\(source)")
            XCTAssertFalse(model.submittedUnconfirmed, "\(source)")
            XCTAssertEqual(host.manager!.unshieldCalls, 0, "\(source)")
            XCTAssertEqual(host.wallet!.topUpCalls, 0, "\(source)")
        }
    }

    func testAWalletSwitchDuringTheUnshieldStopsTheSecondLeg() async {
        let original = host.wallet!
        host.manager!.afterUnshield = { [host] in
            let other = ManagedPlatformWallet()
            other.walletId = Data([9])
            host.wallet = other
        }
        let model = IdentityTopUpViewModel()
        let result = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertNil(result)
        XCTAssertTrue(model.movedToPlatform)
        XCTAssertFalse(model.submittedUnconfirmed)
        XCTAssertTrue(model.errorMessage?.contains(
            IdentityTopUpViewModel.TopUpError.walletChanged.errorDescription!) == true)
        XCTAssertEqual(host.manager!.unshieldCalls, 1)
        XCTAssertEqual(original.topUpCalls, 0)
        XCTAssertEqual(host.wallet!.topUpCalls, 0)
        XCTAssertTrue(model.canTopUp(from: .platform), "the second leg was refused before its call: finish from Platform")
        XCTAssertFalse(model.mayHaveSent)
    }

    func testARefusalBeforeAnySpendCallProvesNothingWasSent() async {
        for source in [IdentityTopUpViewModel.FundingSource.shielded, .platform, .transparent] {
            host.wallet = ManagedPlatformWallet()
            host.manager = NativeManager()
            host.wallet!.managedIdentityIds = []
            let model = IdentityTopUpViewModel()
            _ = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: source)
            XCTAssertTrue(model.failureSentNothing, "\(source)")
        }
        host.wallet = nil
        let unready = IdentityTopUpViewModel()
        _ = await unready.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertNotNil(unready.errorMessage)
        XCTAssertTrue(unready.failureSentNothing)
    }

    func testAnUnshieldRefusalProvesNothingSentOnlyWhenRustClassedItSo() async {
        let cases: [(PlatformWalletError, Bool)] = [
            (.classified(.init(delivery: .notSent)), true),
            (.classified(.init(delivery: .maybeSent)), false),
            (.walletOperation("unclassified"), false),
        ]
        for (failure, sentNothing) in cases {
            host.wallet = ManagedPlatformWallet()
            host.manager = NativeManager()
            host.manager!.failure = failure
            let model = IdentityTopUpViewModel()
            _ = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
            XCTAssertEqual(host.manager!.unshieldCalls, 1)
            XCTAssertEqual(model.failureSentNothing, sentNothing, "\(failure)")
        }
    }

    func testASecondLegRefusalNeverProvesNothingWasSent() async {
        host.wallet!.failure = PlatformWalletError.classified(.init(delivery: .notSent))
        let model = IdentityTopUpViewModel()
        _ = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertTrue(model.movedToPlatform)
        XCTAssertFalse(model.failureSentNothing, "the unshield already moved the funds")
    }

    func testTheRunnerSettlesATopUpWithItsExecutorsProof() async {
        let runner = InternalTransferRunner()
        let request = InternalTransferRequest(amountDuffsUnsigned: 100)
        host.wallet!.managedIdentityIds = []
        await runner.runTopUp(.init(identityId: Data([2]), source: .shielded), request)
        host.wallet = ManagedPlatformWallet()
        host.manager!.failure = PlatformWalletError.walletOperation("unclassified")
        await runner.runTopUp(.init(identityId: Data([2]), source: .shielded), request)
        XCTAssertEqual(runner.settlements, [true, false])
    }

    func testTheInputLimitPreCheckProvesNothingWasSent() async {
        SwiftDashSDKTransactionSender.coins = (0..<101).map { _ in
            .init(isFinal: true, valueDuffs: 1_000_000, isCombinable: true)
        }
        let model = IdentityTopUpViewModel()
        _ = await model.topUp(identityId: Data([2]), amountDuffs: 99_000_000, source: .transparent)
        XCTAssertNotNil(model.inputLimitCheck)
        XCTAssertTrue(model.failureSentNothing)
    }

    func testAnInputLimitRefusalThatMayHaveSentOffersNoCombine() async {
        let cases: [(PlatformWalletError, Bool)] = [
            (.assetLockTooManyInputs, false),
            (.classified(.init(delivery: .notSent)), true),
        ]
        for (refusal, combines) in cases {
            host.wallet = ManagedPlatformWallet()
            host.wallet!.fundingFailure = AssetLockInputLimit.TooManyInputsError(
                check: .drain(inputBudget: 100), delivery: refusal.delivery)
            let model = IdentityTopUpViewModel()
            _ = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .transparent)
            XCTAssertEqual(model.inputLimitCheck != nil, combines, "\(refusal)")
            XCTAssertEqual(model.failureSentNothing, combines, "\(refusal)")
        }
    }

    /// The sheet never offers the same top-up again after a failure that may
    /// have sent, from any source; a proven no-send leaves it open.
    func testAFailureThatMayHaveSentClosesEverySource() async {
        let cases: [(PlatformWalletError, Bool)] = [
            (.classified(.init(delivery: .maybeSent)), false),
            (.walletOperation("unclassified"), false),
            (.classified(.init(delivery: .notSent)), true),
        ]
        for (failure, open) in cases {
            host.wallet = ManagedPlatformWallet()
            host.wallet!.fundingFailure = failure
            let model = IdentityTopUpViewModel()
            _ = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .transparent)
            XCTAssertEqual(model.errorMessage == PossibleSendText.message, !open, "\(failure)")
            XCTAssertEqual(model.mayHaveSent, !open, "\(failure)")
            for source in [IdentityTopUpViewModel.FundingSource.transparent, .platform, .shielded] {
                XCTAssertEqual(model.canTopUp(from: source), open, "\(failure) \(source)")
            }
        }
    }

    /// The input limit's advice to combine coins and try again only after a
    /// proven no-send.
    func testAnInputLimitRefusalThatMayHaveSentDoesNotAdviseTryingAgain() async {
        host.wallet = ManagedPlatformWallet()
        host.wallet!.fundingFailure = AssetLockInputLimit.TooManyInputsError(
            check: .drain(inputBudget: 100), delivery: .maybeSent)
        let model = IdentityTopUpViewModel()
        _ = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .transparent)
        XCTAssertEqual(model.errorMessage, PossibleSendText.message)
    }

    func testTheSecondLegSignsOnTheRunningNetwork() async throws {
        for network in [Network.mainnet, .testnet] {
            host.wallet = ManagedPlatformWallet()
            host.runningNetwork = network
            _ = try await topUp()
            XCTAssertEqual(host.wallet!.signerNetworks, [network])
        }
    }

    func testAStoreSwitchDuringTheUnshieldStopsTheSecondLeg() async {
        host.manager!.afterUnshield = { [host] in host.modelContainer = ModelContainer() }
        let model = IdentityTopUpViewModel()
        let result = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertNil(result)
        XCTAssertTrue(model.movedToPlatform)
        XCTAssertFalse(model.submittedUnconfirmed)
        XCTAssertTrue(model.errorMessage?.contains(
            IdentityTopUpViewModel.TopUpError.walletChanged.errorDescription!) == true)
        XCTAssertEqual(host.manager!.unshieldCalls, 1)
        XCTAssertEqual(host.wallet!.topUpCalls, 0)
    }

    func testASpendTheSyncOwnerRefusesSendsNothingAndProvesIt() async {
        harnessShieldedSpendRefusal = .held(.pending)
        defer { harnessShieldedSpendRefusal = nil }
        let model = IdentityTopUpViewModel()
        let result = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertNil(result)
        XCTAssertEqual(host.manager!.unshieldCalls, 0)
        XCTAssertFalse(model.spendCalled)
        XCTAssertTrue(model.failureSentNothing)
        XCTAssertFalse(model.failedAfterPossibleSend)
    }

    func testATopUpFromAShieldedHeldAfterTheCheckSaysWhyAndSendsNothing() async {
        let model = IdentityTopUpViewModel()
        model.shieldedHoldReason = { .pending }
        let result = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertNil(result)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.failureSentNothing)
        XCTAssertEqual(host.manager!.unshieldCalls, 0)
    }
}
