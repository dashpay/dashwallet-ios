//
//  ShieldedPoolSpendTests.swift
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

@testable import SwiftDashSDK
import XCTest
@testable import dashpay

private typealias Failure = ShieldedTransferCoordinator.CoordinatorError

/// Prices every spend at `fee` on the notes named by `notes`, and records
/// what was priced and which plan a spend ran.
@MainActor
final class RecordingPool: ShieldedPoolSpending {
    struct Priced: Equatable {
        let kind: ShieldedSpendKind
        let amount: ShieldedSpendAmount
        let coreAddress: String?
        let coreFeePerByte: UInt32?
    }

    enum Ran: Equatable {
        case transfer(raw43: Data, amount: UInt64, plan: ShieldedSpendPlan)
        case unshield(address: String, amount: UInt64, plan: ShieldedSpendPlan)
        case withdraw(address: String, amount: UInt64, coreFeePerByte: UInt32, plan: ShieldedSpendPlan)
        case topUp(identityId: Data, amount: UInt64, plan: ShieldedSpendPlan)
    }

    var fee: UInt64
    var notes: UInt8 = 1
    var pricingError: Error?
    private(set) var priced: [Priced] = []
    private(set) var ran: [Ran] = []
    /// The account of every call, in order.
    private(set) var accounts: [UInt32] = []
    /// What a spend of everything can take, nil when the test asks for no such spend.
    var sweepCredits: UInt64?

    init(fee: UInt64) { self.fee = fee }

    private func plan(_ kind: ShieldedSpendKind, _ amount: ShieldedSpendAmount, _ coreFeePerByte: UInt32) throws -> ShieldedSpendPlan {
        if let pricingError { throw pricingError }
        let credits: UInt64
        switch amount {
        case .exact(let exact): credits = exact
        case .sweepAll:
            guard let sweepCredits else { throw CocoaError(.featureUnsupported) }
            credits = sweepCredits
        }
        return ShieldedSpendPlan(
            kind: kind, coreFeePerByte: coreFeePerByte, amount: credits, recipientAmount: credits, fee: fee,
            totalInput: credits + fee, totalDebited: credits + fee, noteCount: 1,
            digest: Data(repeating: notes, count: 32), nullifiers: [Data(repeating: notes, count: 32)])
    }

    func shieldedPlanSpend(
        walletId: Data, account: UInt32, kind: ShieldedSpendKind,
        amount: ShieldedSpendAmount, coreFeePerByte: UInt32?
    ) async throws -> ShieldedSpendPlan {
        accounts.append(account)
        priced.append(Priced(kind: kind, amount: amount, coreAddress: nil, coreFeePerByte: coreFeePerByte))
        return try plan(kind, amount, coreFeePerByte ?? 0)
    }

    func shieldedPlanWithdrawal(
        walletId: Data, account: UInt32, toCoreAddress: String,
        amount: ShieldedSpendAmount, coreFeePerByte: UInt32
    ) async throws -> ShieldedSpendPlan {
        accounts.append(account)
        priced.append(Priced(kind: .withdrawal, amount: amount, coreAddress: toCoreAddress, coreFeePerByte: coreFeePerByte))
        return try plan(.withdrawal, amount, coreFeePerByte)
    }

    func shieldedTransfer(
        walletId: Data, resolver: MnemonicResolver, account: UInt32, recipientRaw43: Data,
        amount: UInt64, memo: String?, plan: ShieldedSpendPlan
    ) async throws {
        accounts.append(account)
        ran.append(.transfer(raw43: recipientRaw43, amount: amount, plan: plan))
    }

    func shieldedUnshield(
        walletId: Data, resolver: MnemonicResolver, account: UInt32, toPlatformAddress: String,
        amount: UInt64, plan: ShieldedSpendPlan
    ) async throws {
        accounts.append(account)
        ran.append(.unshield(address: toPlatformAddress, amount: amount, plan: plan))
    }

    func shieldedWithdraw(
        walletId: Data, resolver: MnemonicResolver, account: UInt32, toCoreAddress: String,
        amount: UInt64, coreFeePerByte: UInt32, plan: ShieldedSpendPlan
    ) async throws {
        accounts.append(account)
        ran.append(.withdraw(address: toCoreAddress, amount: amount, coreFeePerByte: coreFeePerByte, plan: plan))
    }

    func shieldedIdentityTopUpFromPool(
        walletId: Data, resolver: MnemonicResolver, account: UInt32, identityId: Data,
        amount: UInt64, plan: ShieldedSpendPlan
    ) async throws {
        accounts.append(account)
        ran.append(.topUp(identityId: identityId, amount: amount, plan: plan))
    }
}

private let walletId = Data(repeating: 7, count: 32)
private let coreAddress = "yP8A3cbdxRtLRduy5mXDsBnJtMzHWs6ZXr"

@MainActor
private func quote(
    _ purpose: ShieldedSpendQuote.Purpose, credits: UInt64, fee: UInt64, notes: UInt8 = 1
) async throws -> ShieldedSpendQuote {
    let pool = RecordingPool(fee: fee)
    pool.notes = notes
    return try await ShieldedSpendQuote.make(on: pool, walletId: walletId, purpose: purpose, recipientCredits: credits)
}

// MARK: - Pricing and running

@MainActor
final class ShieldedPoolSpendTests: XCTestCase {
    private let credits: UInt64 = 5_000_000_000

    func testEveryPurposeIsPricedAsItsOwnKindOfSpend() async throws {
        let pool = RecordingPool(fee: 1_000)
        for purpose in [ShieldedSpendQuote.Purpose.transfer, .unshield, .identityTopUp] {
            _ = try await ShieldedSpendQuote.make(on: pool, walletId: walletId, purpose: purpose, recipientCredits: credits)
        }
        XCTAssertEqual(pool.priced, [ShieldedSpendKind.transfer, .unshield, .identityTopUp].map {
            .init(kind: $0, amount: .exact(credits), coreAddress: nil, coreFeePerByte: nil)
        })
    }

    /// The recipient of a withdrawal receives the entered amount, so the spend
    /// carries the Core fee on top of it.
    func testAWithdrawalIsPricedForItsAddressWithTheCoreFeeOnTop() async throws {
        let pool = RecordingPool(fee: 1_000)
        let quote = try await ShieldedSpendQuote.make(
            on: pool, walletId: walletId, purpose: .withdrawal(coreAddress: coreAddress), recipientCredits: credits)
        XCTAssertEqual(pool.priced, [.init(
            kind: .withdrawal, amount: .exact(credits + WithdrawalCoreFee.feeCredits),
            coreAddress: coreAddress, coreFeePerByte: WithdrawalCoreFee.ratePerByte)])
        XCTAssertEqual(quote.feeCredits, 1_000 + WithdrawalCoreFee.feeCredits)
        XCTAssertEqual(quote.plan.totalDebited, credits + quote.feeCredits)
    }

    func testEverySpendRunsThePlanItWasPricedWith() async throws {
        let pool = RecordingPool(fee: 2_000)
        let raw43 = Data(repeating: 3, count: 43)
        let identityId = Data(repeating: 9, count: 32)
        let recipients: [(ShieldedSpendQuote.Purpose, ShieldedPoolSpend.Recipient)] = [
            (.transfer, .shielded(raw43: raw43)),
            (.unshield, .platform(address: "tdash1qexample")),
            (.withdrawal(coreAddress: coreAddress), .core(address: coreAddress)),
            (.identityTopUp, .identity(id: identityId)),
        ]
        var plans: [ShieldedSpendPlan] = []
        for (purpose, recipient) in recipients {
            let quote = try await ShieldedSpendQuote.make(
                on: pool, walletId: walletId, purpose: purpose, recipientCredits: credits)
            plans.append(quote.plan)
            try await ShieldedPoolSpend.run(on: pool, quote: quote, recipient: recipient)
        }
        XCTAssertEqual(pool.ran, [
            .transfer(raw43: raw43, amount: credits, plan: plans[0]),
            .unshield(address: "tdash1qexample", amount: credits, plan: plans[1]),
            .withdraw(
                address: coreAddress, amount: credits + WithdrawalCoreFee.feeCredits,
                coreFeePerByte: WithdrawalCoreFee.ratePerByte, plan: plans[2]),
            .topUp(identityId: identityId, amount: credits, plan: plans[3]),
        ])
    }

    func testASpendIsPricedAndRunFromItsAccount() async throws {
        let account: UInt32 = 0x4000_0000
        let spends: [(ShieldedSpendQuote.Purpose, ShieldedPoolSpend.Recipient)] = [
            (.transfer, .shielded(raw43: Data(repeating: 3, count: 43))),
            (.unshield, .platform(address: "tdash1qexample")),
            (.withdrawal(coreAddress: coreAddress), .core(address: coreAddress)),
            (.identityTopUp, .identity(id: Data(repeating: 9, count: 32))),
        ]
        for (purpose, recipient) in spends {
            let pool = RecordingPool(fee: 2_000)
            let quote = try await ShieldedSpendQuote.make(
                on: pool, walletId: walletId, account: account, purpose: purpose, recipientCredits: credits)
            try await ShieldedPoolSpend.run(on: pool, quote: quote, recipient: recipient)
            XCTAssertEqual(pool.accounts, [account, account], "\(purpose)")

            let shielded = RecordingPool(fee: 2_000)
            _ = try await ShieldedSpendQuote.make(
                on: shielded, walletId: walletId, purpose: purpose, recipientCredits: credits)
            XCTAssertEqual(shielded.accounts, [0], "the Shielded balance unless an account is named")
        }
    }

    // MARK: Pricing again before the spend

    /// Other notes for the same total are what the user confirmed: the spend
    /// runs the plan the SDK would select now.
    func testOtherNotesForTheSameTotalAreTakenOver() async throws {
        let confirmed = try await quote(.unshield, credits: credits, fee: 1_000)
        let pool = RecordingPool(fee: 1_000)
        pool.notes = 2
        let now = try await ShieldedPoolSpend.renewed(confirmed, on: pool)
        XCTAssertNotEqual(now.plan, confirmed.plan)
        XCTAssertEqual(now.plan.digest, Data(repeating: 2, count: 32))
    }

    func testAnotherTotalIsRefusedWithTheNewFigures() async throws {
        let confirmed = try await quote(.unshield, credits: credits, fee: 1_000)
        let pool = RecordingPool(fee: 3_000)
        do {
            _ = try await ShieldedPoolSpend.renewed(confirmed, on: pool)
            XCTFail("the higher total was taken over")
        } catch Failure.shieldedFeeChanged(let now) {
            XCTAssertEqual(now.feeCredits, 3_000)
            XCTAssertEqual(now.recipientCredits, credits)
        }
        XCTAssertTrue(pool.ran.isEmpty)
    }

    /// An SDK error while pricing never reads as a payment that may have left.
    func testAPricingErrorIsAFailureThatSentNothing() async throws {
        let confirmed = try await quote(.unshield, credits: credits, fee: 1_000)
        let pool = RecordingPool(fee: 1_000)
        pool.pricingError = PlatformWalletError.unknown("store is busy")
        do {
            _ = try await ShieldedPoolSpend.renewed(confirmed, on: pool)
            XCTFail("the error was swallowed")
        } catch {
            guard case Failure.transferFailed = error else { return XCTFail("changed on the way: \(error)") }
            XCTAssertFalse(IdentityTopUpViewModel.isOutcomeUnknown(error))
            XCTAssertTrue(SpendFailureProof.sentNothing(error, afterSpendCall: false))
        }
    }

    func testAPlanTheSDKRefusedIsReportedWithTheNewFiguresWhereTheyDiffer() async throws {
        let confirmed = try await quote(.transfer, credits: credits, fee: 1_000)

        guard case .shieldedFeeChanged(let now) = await confirmed.refusalAfterPlanChange(on: RecordingPool(fee: 4_000))
        else { return XCTFail("the new fee is not reported") }
        XCTAssertEqual(now.feeCredits, 4_000)

        guard case .shieldedPlanChanged = await confirmed.refusalAfterPlanChange(on: RecordingPool(fee: 1_000))
        else { return XCTFail("the same fee is reported as a change") }

        let empty = RecordingPool(fee: 1_000)
        empty.pricingError = PlatformWalletError.shieldedInsufficientBalance("none")
        guard case .shieldedPlanChanged = await confirmed.refusalAfterPlanChange(on: empty)
        else { return XCTFail("the refusal is lost") }
    }

    // MARK: What was confirmed

    private func confirm(_ quote: ShieldedSpendQuote?, credits: UInt64, walletId: Data = walletId) throws -> ShieldedSpendQuote {
        try ShieldedPoolSpend.confirmed(quote, walletId: walletId, recipientCredits: credits) { $0 == .unshield }
    }

    func testOnlyTheQuoteOfThisVerySpendIsTaken() async throws {
        let unshield = try await quote(.unshield, credits: credits, fee: 1_000)
        XCTAssertEqual(try confirm(unshield, credits: credits), unshield)

        let transfer = try await quote(.transfer, credits: credits, fee: 1_000)
        for (candidate, amount) in [(nil, credits), (unshield, credits + 1), (transfer, credits)] {
            XCTAssertThrowsError(try confirm(candidate, credits: amount)) {
                guard case Failure.shieldedPoolFeeUnavailable = $0 else { return XCTFail("\($0)") }
            }
        }
        XCTAssertThrowsError(try confirm(unshield, credits: credits, walletId: Data(repeating: 8, count: 32))) {
            guard case Failure.shieldedPlanChanged = $0 else { return XCTFail("\($0)") }
        }
    }

    func testAShortBalanceIsNamed() {
        let text = ShieldedSpendQuote.pricingFailureText(
            PlatformWalletError.shieldedInsufficientBalance("raw SDK text"), purpose: .unshield)
        XCTAssertFalse(text.contains("raw SDK text"))
        XCTAssertNotEqual(text, Failure.shieldedPoolFeeUnavailable.localizedDescription)
    }

    func testABalanceAnEarlierPaymentHoldsIsNotCalledShort() {
        let text = ShieldedSpendQuote.pricingFailureText(
            PlatformWalletError.shieldedBalanceHeld("raw SDK text"), purpose: .unshield)
        XCTAssertEqual(text, NotSentReason.earlierPaymentPending.localizedMessage)
    }
}

// MARK: - The figures on the confirmations

@MainActor
final class TransferCostTests: XCTestCase {
    private let duffs: UInt64 = 5_000_000
    private var credits: UInt64 { duffs * 1_000 }

    private func total(_ duffs: Int64) -> String { duffs.formattedDashAmount }

    private func assertCost(
        _ cost: TransferCost, fee: UInt64?, _ feePrecision: TransferCost.Precision,
        total: Int64?, _ totalPrecision: TransferCost.Precision, line: UInt = #line
    ) {
        XCTAssertEqual(cost, TransferCost(
            feeCredits: fee, feePrecision: feePrecision, totalDuffs: total, totalPrecision: totalPrecision), line: line)
    }

    // MARK: Internal transfer

    /// The total is what leaves the pool, the rest of a duff rounded up, and
    /// neither figure carries a mark.
    func testASpendFromShieldedShowsItsExactFeeAndTotal() async throws {
        let quote = try await quote(.unshield, credits: credits, fee: 123_456_789)
        let summary = TransferConfirmSummary(
            route: .shieldedToPlatform, identityTopUp: nil, identityWithdrawal: nil, cost: .shieldedPool(quote))
        XCTAssertEqual(summary.total, total(5_123_457))
        XCTAssertFalse(summary.networkFee.hasPrefix("~"), summary.networkFee)
        XCTAssertNotEqual(summary.networkFee, TransferConfirmSummary.unavailable)
    }

    /// A fee that is not a whole number of duffs reads the same afterwards.
    func testTheTransactionDetailsShowTheFeeAsTheConfirmationDid() {
        for (fee, duffs): (UInt64, UInt64) in [(120_222_800, 120_223), (114_140_000, 114_140)] {
            let row = PersistentShieldedActivity(
                walletId: Data(repeating: 1, count: 32), accountIndex: 0, entryId: Data([1]), kindTag: 4, direction: 1,
                status: 1, amount: 1_000_000_000, fee: fee, hasFee: true, blockHeight: 0, hasBlockHeight: false,
                createdAtMs: 1, identityId: Data(), counterparty: Data(), memo: Data(), noteCmxs: Data(),
                spentNullifiers: Data())
            XCTAssertEqual(ShieldedActivityItem(row: row).feeDuffs, duffs)
        }
    }

    func testEveryInternalSpendFromShieldedIsPricedByItsPlan() async throws {
        let models: [(InternalTransferViewModel, ShieldedSpendQuote.Purpose)] = [
            (.makeForPreview(source: .shielded, target: .platform, amountText: "0.05"), .unshield),
            (.makeForPreview(source: .shielded, target: .core, amountText: "0.05"), .withdrawal(coreAddress: coreAddress)),
            (.makeForPreview(source: .shielded, identityDestination: true, amountText: "0.05"), .identityTopUp),
        ]
        for (model, purpose) in models {
            XCTAssertTrue(model.spendsShieldedPool, "\(purpose)")
            let quote = try await quote(purpose, credits: credits, fee: 200_000)
            let coreFee = purpose == .withdrawal(coreAddress: coreAddress) ? WithdrawalCoreFee.feeDuffs : 0
            assertCost(
                model.confirmCost(shieldedQuote: quote), fee: 200_000 + coreFee * 1_000, .exact,
                total: Int64(duffs + 200 + coreFee), .exact)
            XCTAssertEqual(model.confirmCost(shieldedQuote: nil), .unavailable, "\(purpose)")
        }
    }

    /// Identity transfers without an SDK estimate count the fee in and mark
    /// both figures as estimates.
    func testTheOtherIdentityTransfersShowMarkedTotals() {
        let topUpFee = IdentityTopUpViewModel.observedTopUpTransitionFeeCredits

        let fromPlatform = InternalTransferViewModel.makeForPreview(
            source: .platform, identityDestination: true, amountText: "0.05")
        XCTAssertFalse(fromPlatform.spendsShieldedPool)
        assertCost(
            fromPlatform.confirmCost(shieldedQuote: nil), fee: topUpFee, .estimate,
            total: Int64(duffs + topUpFee / 1_000), .estimate)

        let fromCore = InternalTransferViewModel.makeForPreview(
            source: .core, identityDestination: true, amountText: "0.05")
        assertCost(
            fromCore.confirmCost(shieldedQuote: nil), fee: topUpFee, .estimate, total: Int64(duffs), .estimate)

        let withdrawal = InternalTransferViewModel.makeForPreview(target: .core, identitySource: true, amountText: "0.05")
        XCTAssertFalse(withdrawal.spendsShieldedPool)
        let fee = IdentityWithdrawViewModel.estimatedWithdrawalFeeCredits
        let cost = withdrawal.confirmCost(shieldedQuote: nil)
        assertCost(
            cost, fee: fee, .estimate,
            total: Int64(PlatformWithdrawalAmountPolicy.minimumDuffs(credits + fee)), .estimate)
        XCTAssertEqual(cost.totalText?.hasPrefix("~ "), true)
    }

    func testAShieldShowsLimits() {
        let cost = TransferCost.platformAddresses(amountDuffs: duffs, feeCredits: 337_231_750)
        let summary = TransferConfirmSummary(
            route: .platformToShielded, identityTopUp: nil, identityWithdrawal: nil, cost: cost)
        XCTAssertEqual(summary.total, TransferCost.marked(total(5_337_232), .limit))
        XCTAssertNotEqual(summary.total, total(5_337_232))
        XCTAssertFalse(summary.networkFee.hasPrefix("~"), summary.networkFee)
    }

    func testAnUnknownFeeShowsNoFigures() {
        for cost in [
            TransferCost.shieldedPool(nil),
            .platformAddresses(amountDuffs: duffs, feeCredits: nil),
            .coreLock(lockDuffs: duffs, feeDuffs: nil, minerFeeDuffs: 226),
            .coreLock(lockDuffs: duffs, feeDuffs: 10, minerFeeDuffs: nil),
            .coreLock(lockDuffs: .max, feeDuffs: .max, minerFeeDuffs: 1),
        ] {
            XCTAssertNil(cost.feeText)
            XCTAssertNil(cost.totalText)
        }
    }

    // MARK: Send

    private func sendCost(
        _ route: SendViewModel.Route, lock: SendViewModel.CoreLockSubmission? = nil, minerFee: UInt64? = nil,
        platformFee: UInt64? = nil, quote: ShieldedSpendQuote? = nil
    ) -> TransferCost {
        SendViewModel.confirmCost(
            route: route, amountDuffs: duffs, drain: nil, coreLock: lock, minerFeeDuffs: minerFee,
            platformFeeLimitCredits: platformFee, shieldedQuote: quote)
    }

    func testEverySendFromShieldedShowsItsExactFeeAndTotal() async throws {
        let routes: [(SendViewModel.Route, ShieldedSpendQuote.Purpose, UInt64)] = [
            (.shieldedToCore, .withdrawal(coreAddress: coreAddress), WithdrawalCoreFee.feeDuffs),
            (.shieldedToPlatform, .unshield, 0),
            (.shieldedToShielded, .transfer, 0),
        ]
        for (route, purpose, coreFee) in routes {
            let quote = try await quote(purpose, credits: credits, fee: 200_000)
            assertCost(
                sendCost(route, quote: quote), fee: 200_000 + coreFee * 1_000, .exact,
                total: Int64(duffs + 200 + coreFee), .exact)
            XCTAssertEqual(sendCost(route), .unavailable, "\(route)")
        }
    }

    func testTheOtherSendRoutesKeepTheirMarks() {
        let lock = SendViewModel.CoreLockSubmission(lockDuffs: duffs + 300, poolFeeDuffs: 300, minerFeeDuffs: 226)
        // The fee the SDK reported on a refusal replaces the frozen one.
        assertCost(
            sendCost(.coreToShielded, lock: lock, minerFee: 400), fee: 700_000, .estimate,
            total: Int64(duffs + 300 + 400), .exact)
        assertCost(
            sendCost(.platformToPlatform, platformFee: 400_000), fee: 400_000, .limit, total: Int64(duffs + 400), .limit)
        assertCost(
            sendCost(.platformToShielded, platformFee: 400_000), fee: 400_000, .limit, total: Int64(duffs + 400), .limit)
        let withdrawalFee = PlatformWithdrawalAmountPolicy.shownFeeCredits(feeLimitCredits: 400_000, subject: .withdrawal)
        XCTAssertEqual(sendCost(.platformToCore, platformFee: 400_000).feeCredits, withdrawalFee)
    }
}

// MARK: - Pricing before the confirmation opens

@MainActor
final class ShieldedPricingTests: XCTestCase {
    private let credits: UInt64 = 5_000_000_000

    private func confirmViewModel(quote: ShieldedSpendQuote?) -> InternalTransferConfirmViewModel {
        InternalTransferConfirmViewModel(
            route: .shieldedToPlatform, identityTopUp: nil, identityWithdrawal: nil,
            amountDuffsUnsigned: 5_000_000, creditsAmount: credits, fiatText: "", cost: .shieldedPool(quote),
            coreToPlatformLockDuffs: nil, shieldedQuote: quote, isFullShieldedSweep: false,
            platformShieldAmountWasMax: false)
    }

    func testASpendFromShieldedIsConfirmedOnlyWithItsPlan() async throws {
        let unpriced = confirmViewModel(quote: nil)
        XCTAssertFalse(unpriced.canConfirm)
        let result = await unpriced.confirm()
        XCTAssertEqual(result, .staysOpen)
        let priced = confirmViewModel(quote: try await quote(.unshield, credits: credits, fee: 1_000))
        XCTAssertTrue(priced.canConfirm)
    }

    func testTheInternalTransferPricesTheAmountOnScreen() async throws {
        let model = InternalTransferViewModel.makeForPreview(source: .shielded, target: .platform, amountText: "0.05")
        var asked: [UInt64] = []
        model.makeShieldedQuote = { purpose, credits in
            asked.append(credits)
            XCTAssertTrue(model.isPricingShieldedSpend)
            return try await quote(purpose, credits: credits, fee: 1_000)
        }
        let priced = await model.priceShieldedSpend()
        XCTAssertEqual(asked, [credits])
        XCTAssertEqual(priced?.recipientCredits, credits)
        XCTAssertFalse(model.isPricingShieldedSpend)
    }

    func testAnAmountChangedWhileItWasPricedOpensNoConfirmation() async {
        let model = InternalTransferViewModel.makeForPreview(source: .shielded, target: .platform, amountText: "0.05")
        model.makeShieldedQuote = { purpose, credits in
            model.amountText = "0.06"
            return try await quote(purpose, credits: credits, fee: 1_000)
        }
        let priced = await model.priceShieldedSpend()
        XCTAssertNil(priced)
        XCTAssertNil(model.maxNotice)
    }

    func testAnInternalTransferThatCannotBePricedSaysWhy() async {
        let model = InternalTransferViewModel.makeForPreview(source: .shielded, target: .platform, amountText: "0.05")
        model.makeShieldedQuote = { _, _ in throw PlatformWalletError.shieldedInsufficientBalance("none") }
        let priced = await model.priceShieldedSpend()
        XCTAssertNil(priced)
        XCTAssertEqual(model.maxNotice, ShieldedSpendQuote.pricingFailureText(
            PlatformWalletError.shieldedInsufficientBalance("none"), purpose: .unshield))
    }

    // MARK: Send

    private func sendModel() -> SendViewModel {
        let model = SendViewModel(pinnedSource: .shielded)
        model.addressText = WalletEnvironment.isMainnet ? "XpESxaUmonkq8RaLLp46Brx2K39ggQe226" : coreAddress
        model.amountText = "0.05"
        return model
    }

    func testSendFreezesThePlanWithTheAmount() async throws {
        let model = sendModel()
        XCTAssertEqual(model.route, .shieldedToCore, "precondition")
        model.makeShieldedQuote = { try await quote($0, credits: $1, fee: 1_000) }
        let ready = await model.freezeShieldedSpend()
        XCTAssertTrue(ready)
        let frozen = try XCTUnwrap(model.frozenShieldedSpend)
        XCTAssertEqual(frozen.quote.purpose, .withdrawal(coreAddress: model.addressText))
        XCTAssertEqual(frozen.quote.recipientCredits, credits)
        XCTAssertEqual(frozen.creditsAmount, credits)
        XCTAssertEqual(frozen.dashDuffs, 5_000_000)
    }

    func testSendOpensNoConfirmationForAnAmountChangedMeanwhile() async {
        let model = sendModel()
        model.makeShieldedQuote = { purpose, credits in
            model.amountText = "0.06"
            return try await quote(purpose, credits: credits, fee: 1_000)
        }
        let ready = await model.freezeShieldedSpend()
        XCTAssertFalse(ready)
        XCTAssertNil(model.frozenShieldedSpend)
    }

    func testSendThatCannotBePricedSaysWhy() async {
        let model = sendModel()
        model.makeShieldedQuote = { _, _ in throw PlatformWalletError.shieldedInsufficientBalance("none") }
        let ready = await model.freezeShieldedSpend()
        XCTAssertFalse(ready)
        XCTAssertNil(model.frozenShieldedSpend)
        XCTAssertNotNil(model.shieldedMaxNotice)
    }

    /// No other route waits for a plan, and none keeps an old one.
    func testTheOtherSendRoutesArePricedElsewhere() async {
        let model = sendModel()
        model.makeShieldedQuote = { try await quote($0, credits: $1, fee: 1_000) }
        _ = await model.freezeShieldedSpend()
        model.makeShieldedQuote = { _, _ in throw CocoaError(.featureUnsupported) }
        model.source = .core
        XCTAssertEqual(model.route, .coreToCore, "precondition")
        let ready = await model.freezeShieldedSpend()
        XCTAssertTrue(ready)
        XCTAssertNil(model.frozenShieldedSpend)
    }

    // MARK: Identity top-up sheet

    func testTheTopUpStartsOnlyWithTheFeeOfItsAmount() async {
        let model = IdentityTopUpViewModel()
        model.makeShieldedQuote = { try await quote(.identityTopUp, credits: $0, fee: 1_000) }
        XCTAssertFalse(model.canStart(amountDuffs: 5_000_000, source: .shielded))
        XCTAssertTrue(model.canStart(amountDuffs: 5_000_000, source: .platform))

        await model.priceShieldedTopUp(amountDuffs: 5_000_000)
        XCTAssertTrue(model.canStart(amountDuffs: 5_000_000, source: .shielded))
        XCTAssertFalse(model.canStart(amountDuffs: 10_000_000, source: .shielded))
        XCTAssertFalse(model.canStart(amountDuffs: nil, source: .shielded))

        await model.priceShieldedTopUp(amountDuffs: nil)
        XCTAssertNil(model.shieldedQuote)
    }

    /// The slower answer for an amount no longer on screen is dropped.
    func testAnEarlierPricingDoesNotReplaceTheLatest() async {
        let model = IdentityTopUpViewModel()
        model.makeShieldedQuote = { credits in
            if credits == 5_000_000_000 {
                // While the first is priced, the user picks the second.
                await model.priceShieldedTopUp(amountDuffs: 10_000_000)
            }
            return try await quote(.identityTopUp, credits: credits, fee: 1_000)
        }
        await model.priceShieldedTopUp(amountDuffs: 5_000_000)
        XCTAssertEqual(model.shieldedQuote?.recipientCredits, 10_000_000_000)
    }

    func testATopUpThatCannotBePricedSaysWhyAndStaysOff() async {
        let model = IdentityTopUpViewModel()
        model.makeShieldedQuote = { _ in throw PlatformWalletError.shieldedInsufficientBalance("none") }
        await model.priceShieldedTopUp(amountDuffs: 5_000_000)
        XCTAssertNotNil(model.shieldedQuoteFailure)
        XCTAssertFalse(model.canStart(amountDuffs: 5_000_000, source: .shielded))
    }
}
