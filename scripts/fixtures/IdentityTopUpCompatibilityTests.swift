import XCTest
@testable import IdentityTopUpHarness

private extension IdentityTopUpViewModel {
    /// The app's order: a Shielded top-up is priced for its confirmation, then
    /// run with the quote that showed. The other sources carry none.
    func topUp(identityId: Data, amountDuffs: UInt64, source: FundingSource) async -> UInt64? {
        let quote = source == .shielded ? await confirmedQuote(amountDuffs: amountDuffs) : nil
        return await topUp(identityId: identityId, amountDuffs: amountDuffs, source: source, shieldedQuote: quote)
    }
}
@MainActor private func confirmedQuote(amountDuffs: UInt64) async -> ShieldedSpendQuote? {
    try? await .current(
        purpose: .identityTopUp,
        recipientCredits: amountDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
}

@MainActor final class IdentityTopUpCompatibilityTests: XCTestCase {
    let host = SwiftDashSDKHost.shared
    let coordinator = PlatformAddressSyncCoordinator.shared

    override func setUp() async throws {
        host.wallet = ManagedPlatformWallet()
        host.manager = NativeManager()
        host.modelContainer = ModelContainer()
        host.runningNetwork = .testnet
        coordinator.fundingAccountIndex = nil
        coordinator.platformSyncs = 0
        coordinator.shieldedRefreshes = 0
        SwiftDashSDKTransactionSender.coins = nil
    }

    /// Unknown outcomes the SDK reports, whichever balance pays.
    let unknowns: [Error] = [
        SDKError.stateTransitionResultUnconfirmed("result unavailable"),
        PlatformWalletError.transactionBroadcastUnconfirmed("may be sent"),
        PlatformWalletError.shieldedSpendUnconfirmed("may be spent"),
        PlatformWalletError.unknown("lost", payment: PlatformPaymentClass(delivery: .maybeSent)),
        PlatformWalletError.walletOperation("not classified"),
        CancellationError(),
    ]

    func testShouldTopUpFromThePoolInOneCallForTheWholeAmount() async {
        host.manager!.afterTopUp = { [host] in host.wallet!.identityBalance = 90 }
        let model = IdentityTopUpViewModel()
        let balance = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertEqual(balance, 90)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(host.manager!.poolTopUpCredits, [100_000])
        XCTAssertEqual(host.manager!.poolTopUpPlans, [ShieldedSpendPlan(amount: 100_000, fee: 10)])
        XCTAssertEqual(host.wallet!.topUpCalls, 0)
        XCTAssertEqual(coordinator.shieldedRefreshes, 1)
    }

    /// A Shielded top-up runs only at the total its confirmation showed: a fee
    /// that changed before the PIN or while it was up sends nothing.
    func testAShieldedTopUpWhoseTotalChangedSendsNothing() async {
        for changesDuringThePrompt in [false, true] {
            host.manager = NativeManager()
            let quote = await confirmedQuote(amountDuffs: 100)
            XCTAssertEqual(quote?.feeCredits, 10)
            let model = IdentityTopUpViewModel()
            let changeTheFee: () -> Void = { [host] in host.manager!.poolFeeCredits = 20 }
            if changesDuringThePrompt { model.authorizer.whilePrompted = changeTheFee } else { changeTheFee() }
            let balance = await model.topUp(
                identityId: Data([2]), amountDuffs: 100, source: .shielded, shieldedQuote: quote)
            XCTAssertNil(balance)
            XCTAssertNotNil(model.errorMessage)
            XCTAssertTrue(model.failureSentNothing)
            XCTAssertTrue(model.canTopUp)
            XCTAssertTrue(host.manager!.poolTopUpCredits.isEmpty)
        }
    }

    func testAShieldedTopUpWithoutItsConfirmedQuoteSendsNothing() async {
        let otherAmount = await confirmedQuote(amountDuffs: 99)
        XCTAssertNotNil(otherAmount)
        for quote in [nil, otherAmount] {
            let model = IdentityTopUpViewModel()
            let balance = await model.topUp(
                identityId: Data([2]), amountDuffs: 100, source: .shielded, shieldedQuote: quote)
            XCTAssertNil(balance)
            XCTAssertTrue(model.failureSentNothing)
        }
        XCTAssertTrue(host.manager!.poolTopUpCredits.isEmpty)
    }

    func testShouldReadTheBalanceFromPlatformWhenTheSDKLeftTheIdentityBalanceAlone() async {
        host.wallet!.networkBalance = 70
        let balance = await IdentityTopUpViewModel().topUp(
            identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertEqual(balance, 70)
    }

    func testShouldExpectTheAmountWhenNoReadShowsTheTopUpYet() async {
        let balance = await IdentityTopUpViewModel().topUp(
            identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertEqual(balance, 40 + 100_000)
    }

    func testShouldTopUpFromTheAccountThatHoldsTheCreditsAndSyncAfterwards() async {
        coordinator.fundingAccountIndex = 3
        let balance = await IdentityTopUpViewModel().topUp(
            identityId: Data([2]), amountDuffs: 100, source: .platform)
        XCTAssertEqual(balance, 97)
        XCTAssertEqual(host.wallet!.topUpAccounts, [3])
        XCTAssertEqual(host.wallet!.topUpCredits, [100_000])
        XCTAssertEqual(host.wallet!.topUpReserves, [PlatformPaymentIdentityFundingPolicy.feeHeadroomCredits])
        XCTAssertEqual(coordinator.platformSyncs, 1)
        XCTAssertTrue(host.manager!.poolTopUpCredits.isEmpty)
    }

    func testShouldNotOfferARetryAfterAnUnknownOutcome() async {
        for source in [IdentityTopUpViewModel.FundingSource.shielded, .platform] {
            for unknown in unknowns {
                host.wallet = ManagedPlatformWallet()
                host.manager = NativeManager()
                host.wallet!.failure = unknown
                host.manager!.failure = unknown
                let model = IdentityTopUpViewModel()
                for _ in 0..<2 {
                    let result = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: source)
                    XCTAssertNil(result)
                }
                XCTAssertTrue(model.submittedUnconfirmed, "\(source) \(unknown)")
                XCTAssertFalse(model.canTopUp, "\(source) \(unknown)")
                XCTAssertFalse(model.isProcessing)
                XCTAssertTrue(model.errorMessage?.contains("may have been submitted") == true)
                XCTAssertEqual(host.manager!.poolTopUpCredits.count + host.wallet!.topUpCalls, 1)
            }
        }
    }

    func testShouldAllowAnotherTryAfterARefusal() async {
        host.manager!.failure = PlatformWalletError.unknown(
            "rejected", payment: PlatformPaymentClass(delivery: .notSent))
        let model = IdentityTopUpViewModel()
        let refused = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertNil(refused)
        XCTAssertFalse(model.submittedUnconfirmed)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.canTopUp)
        XCTAssertEqual(coordinator.shieldedRefreshes, 1)
        host.manager!.failure = nil
        let balance = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertNotNil(balance)
        XCTAssertEqual(host.manager!.poolTopUpCredits.count, 2)
    }

    func testShouldNameTheShortfallWhenThePlatformBalanceCannotPay() async {
        host.wallet!.failure = PlatformWalletError.unknown(
            "Insufficient balance", payment: PlatformPaymentClass(delivery: .notSent))
        let model = IdentityTopUpViewModel()
        let result = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .platform)
        XCTAssertNil(result)
        XCTAssertTrue(model.errorMessage?.hasPrefix("Not enough funds in this balance") == true)
        XCTAssertFalse(model.submittedUnconfirmed)
        XCTAssertEqual(coordinator.platformSyncs, 0)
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
        let request = InternalTransferRequest(
            amountDuffsUnsigned: 100, shieldedQuote: await confirmedQuote(amountDuffs: 100))
        host.manager!.failure = PlatformWalletError.shieldedSpendUnconfirmed("unknown")
        await runner.runTopUp(.init(identityId: Data([2]), source: .shielded), request)
        XCTAssertEqual(runner.phase, .submittedUnconfirmed)
        // A new reviewed request can target another identity/runtime.
        host.manager = NativeManager()
        host.wallet = ManagedPlatformWallet()
        host.wallet!.managedIdentityIds = [Data([3])]
        await runner.runTopUp(.init(identityId: Data([3]), source: .shielded), request)
        XCTAssertEqual(runner.phase, .success)
        XCTAssertEqual(runner.notice, .succeeded)
        XCTAssertEqual(host.manager!.poolTopUpCredits.count, 1)
    }

    /// The Top Up sheet proved the identity is the wallet's (`requireActiveWallet`), and hands History that proof
    /// with the wallet's id. A top-up from Shielded has its record in the SDK's activity.
    func testTheSheetHandsHistoryItsOwnIdentityProof() async {
        IdentityTopUpFromAddresses.owners = []
        _ = await IdentityTopUpViewModel().topUp(identityId: Data([2]), amountDuffs: 100, source: .shielded)
        XCTAssertEqual(IdentityTopUpFromAddresses.owners, [])
        _ = await IdentityTopUpViewModel().topUp(identityId: Data([2]), amountDuffs: 100, source: .platform)
        XCTAssertEqual(IdentityTopUpFromAddresses.owners, [.spendingWallet(host.wallet!.walletId)])
    }

    func testCompletedTopUpAnnouncesSuppliedCreditsAndLeavesNothingInFlight() async {
        for source in [IdentityTopUpViewModel.FundingSource.shielded, .platform] {
            var events: [IdentityTopUpDidComplete] = []
            let observer = NotificationCenter.default.addObserver(
                forName: IdentityTopUpDidComplete.name, object: nil, queue: nil
            ) { notification in
                if let event = IdentityTopUpDidComplete(notification: notification) { events.append(event) }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            let result = await IdentityTopUpViewModel().topUp(identityId: Data([2]), amountDuffs: 100, source: source)
            XCTAssertEqual(events.map(\.balanceAfter), [result])
            XCTAssertEqual(events.map(\.suppliedCredits), [100 * 1_000])
            XCTAssertFalse(IdentityTopUpsInFlight.shared.contains(
                .init(walletId: host.wallet!.walletId, network: .testnet, identityId: Data([2]))))
        }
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
            XCTAssertFalse(model.submittedUnconfirmed, "\(source)")
            XCTAssertTrue(host.manager!.poolTopUpCredits.isEmpty, "\(source)")
            XCTAssertEqual(host.wallet!.topUpCalls, 0, "\(source)")
        }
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

    func testARefusedTopUpProvesNothingSentOnlyWhenRustClassedItSo() async {
        let cases: [(PlatformWalletError, Bool)] = [
            (.unknown("refused", payment: .init(delivery: .notSent)), true),
            (.unknown("lost", payment: .init(delivery: .maybeSent)), false),
            (.walletOperation("unclassified"), false),
        ]
        for source in [IdentityTopUpViewModel.FundingSource.shielded, .platform] {
            for (failure, sentNothing) in cases {
                host.wallet = ManagedPlatformWallet()
                host.manager = NativeManager()
                host.wallet!.failure = failure
                host.manager!.failure = failure
                let model = IdentityTopUpViewModel()
                _ = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: source)
                XCTAssertEqual(host.manager!.poolTopUpCredits.count + host.wallet!.topUpCalls, 1)
                XCTAssertEqual(model.failureSentNothing, sentNothing, "\(source) \(failure)")
                XCTAssertEqual(model.canTopUp, sentNothing, "\(source) \(failure)")
            }
        }
    }

    func testTheRunnerSettlesATopUpWithItsExecutorsProof() async {
        let runner = InternalTransferRunner()
        let request = InternalTransferRequest(
            amountDuffsUnsigned: 100, shieldedQuote: await confirmedQuote(amountDuffs: 100))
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
            (.unknown("refused", payment: .init(delivery: .notSent)), true),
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
            (.unknown("lost", payment: .init(delivery: .maybeSent)), false),
            (.walletOperation("unclassified"), false),
            (.unknown("refused", payment: .init(delivery: .notSent)), true),
        ]
        for (failure, open) in cases {
            host.wallet = ManagedPlatformWallet()
            host.wallet!.fundingFailure = failure
            let model = IdentityTopUpViewModel()
            _ = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .transparent)
            XCTAssertEqual(model.errorMessage == PossibleSendText.message, !open, "\(failure)")
            XCTAssertEqual(model.mayHaveSent, !open, "\(failure)")
            XCTAssertEqual(model.canTopUp, open, "\(failure)")
        }
    }

    /// A top-up refused beside an earlier unfinished one sent nothing, whatever
    /// class the SDK gives it, so every source stays open and the warning about
    /// the earlier one takes the place of an error.
    func testATopUpRefusedBesideAnUnfinishedOneLeavesTheSourcesOpen() async {
        for delivery in [PlatformPaymentDelivery.notSent, .lockHeld] {
            host.wallet = ManagedPlatformWallet()
            host.wallet!.fundingFailure = PlatformWalletError.unfinishedAssetLocks(
                outPoints: ["aa:0"], payment: .init(delivery: delivery))
            let model = IdentityTopUpViewModel()
            let result = await model.topUp(identityId: Data([2]), amountDuffs: 100, source: .transparent)
            XCTAssertNil(result)
            XCTAssertNil(model.errorMessage)
            XCTAssertEqual(model.unfinishedLocksRefusal, UnfinishedLocksRefusal(
                payment: .topUp(identityId: Data([2])), walletId: host.wallet!.walletId,
                outPoints: [AssetLockBuiltOutPoint(outPointHex: "aa:0")!]))
            XCTAssertTrue(model.failureSentNothing, "\(delivery)")
            XCTAssertFalse(model.submittedUnconfirmed, "\(delivery)")
            XCTAssertTrue(model.canTopUp, "\(delivery)")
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

    func testThePlatformRouteSignsOnTheRunningNetwork() async {
        for network in [Network.mainnet, .testnet] {
            host.wallet = ManagedPlatformWallet()
            host.runningNetwork = network
            _ = await IdentityTopUpViewModel().topUp(identityId: Data([2]), amountDuffs: 100, source: .platform)
            XCTAssertEqual(host.wallet!.signerNetworks, [network])
        }
    }
}
