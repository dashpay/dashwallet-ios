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

import SwiftDashSDK
import SwiftData
import XCTest
@testable import dashpay

/// A username's top-up of an existing identity from the shielded pool: what is
/// priced and confirmed, and when it must not run.
@MainActor
final class UsernameShieldedTopUpTests: XCTestCase {
    private typealias Coordinator = DWIdentityRegistrationCoordinator
    private typealias Refusal = DWIdentityRegistrationCoordinator.CoordinatorError
    private typealias PoolRefusal = ShieldedTransferCoordinator.CoordinatorError

    private let walletId = Data(repeating: 1, count: 32)
    private let identityId = Data(repeating: 7, count: 32)

    // MARK: - The coordinator's price

    func testTheTopUpIsPricedForWhatTheIdentityNeedsNow() async throws {
        let pool = RecordingPool(fee: 300)
        let quote = try await Coordinator.shieldedTopUpQuote(
            on: pool, walletId: walletId, neededDuffs: 50, confirmedFeeCredits: 300)
        XCTAssertEqual(quote.purpose, .identityTopUp)
        XCTAssertEqual(quote.walletId, walletId)
        XCTAssertEqual(quote.recipientCredits, 50_000)
        XCTAssertEqual(quote.feeCredits, 300)
        XCTAssertEqual(pool.priced.map(\.kind), [.identityTopUp])
        XCTAssertEqual(pool.ran, [])
    }

    func testACheaperTopUpThanConfirmedRuns() async throws {
        let quote = try await Coordinator.shieldedTopUpQuote(
            on: RecordingPool(fee: 200), walletId: walletId, neededDuffs: 50, confirmedFeeCredits: 300)
        XCTAssertEqual(quote.feeCredits, 200)
    }

    func testAFeeAboveTheConfirmedOneIsRefused() async {
        do {
            _ = try await Coordinator.shieldedTopUpQuote(
                on: RecordingPool(fee: 301), walletId: walletId, neededDuffs: 50, confirmedFeeCredits: 300)
            XCTFail("a higher fee than confirmed was accepted")
        } catch PoolRefusal.shieldedFeeChanged(let quote) {
            XCTAssertEqual(quote.feeCredits, 301)
        } catch {
            XCTFail("unexpected: \(error)")
        }
    }

    /// An identity the create path reuses, or a top-up nobody was shown.
    func testWithoutAConfirmedFeeNothingIsPriced() async {
        let pool = RecordingPool(fee: 300)
        do {
            _ = try await Coordinator.shieldedTopUpQuote(
                on: pool, walletId: walletId, neededDuffs: 50, confirmedFeeCredits: nil)
            XCTFail("a top-up nobody confirmed was priced")
        } catch Refusal.topUpNotConfirmed(let neededDuffs) {
            XCTAssertEqual(neededDuffs, 50)
        } catch {
            XCTFail("unexpected: \(error)")
        }
        XCTAssertEqual(pool.priced, [])
    }

    func testNotesThatCannotPayAreRefusedInPlainWords() async {
        let pool = RecordingPool(fee: 300)
        pool.pricingError = PoolRefusal.shieldedPoolFeeUnavailable
        do {
            _ = try await Coordinator.shieldedTopUpQuote(
                on: pool, walletId: walletId, neededDuffs: 50, confirmedFeeCredits: 300)
            XCTFail("an unpriced top-up was accepted")
        } catch let error as Refusal {
            guard case .shieldedTopUpNotPriced = error else { return XCTFail("unexpected: \(error)") }
            // What the Home row shows, through the top-up's own failure.
            XCTAssertEqual(
                Coordinator.identityTopUpFailure(error).errorDescription,
                PoolRefusal.shieldedPoolFeeUnavailable.localizedDescription)
        } catch {
            XCTFail("unexpected: \(error)")
        }
    }

    // MARK: - An earlier top-up with no known result

    private func addActivity(
        kind: ShieldedActivityItem.Kind = .identityTopUp, status: ShieldedActivityItem.Status,
        walletId: Data? = nil, identityId: Data? = nil, entry: UInt8, in container: ModelContainer
    ) throws {
        container.mainContext.insert(PersistentShieldedActivity(
            walletId: walletId ?? self.walletId, accountIndex: 0, entryId: Data(repeating: entry, count: 32),
            kindTag: kind.rawValue, direction: ShieldedActivityItem.Direction.outgoing.rawValue,
            status: status.rawValue, amount: 50_000, fee: 300, hasFee: true, blockHeight: 0,
            hasBlockHeight: false, createdAtMs: 1, identityId: identityId ?? self.identityId,
            counterparty: Data(), memo: Data(), noteCmxs: Data(), spentNullifiers: Data()))
        try container.mainContext.save()
    }

    private func isPending(in container: ModelContainer) -> Bool {
        Coordinator.hasPendingShieldedTopUp(
            walletId: walletId, identityId: identityId, context: container.mainContext)
    }

    func testAnUnresolvedTopUpStopsAnother() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        XCTAssertFalse(isPending(in: container))
        try addActivity(status: .pending, entry: 1, in: container)
        XCTAssertTrue(isPending(in: container))
    }

    func testOnlyThisIdentitysUnresolvedTopUpCounts() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        try addActivity(status: .confirmed, entry: 1, in: container)
        try addActivity(status: .failed, entry: 2, in: container)
        try addActivity(kind: .unshield, status: .pending, entry: 3, in: container)
        try addActivity(status: .pending, identityId: Data(repeating: 8, count: 32), entry: 4, in: container)
        try addActivity(status: .pending, walletId: Data(repeating: 2, count: 32), entry: 5, in: container)
        XCTAssertFalse(isPending(in: container))
    }

    // MARK: - The form's price

    /// A standard name on an identity that holds nothing.
    private func makeForm(pool: RecordingPool) throws -> (form: CreateUsernameViewModel, neededDuffs: UInt64) {
        let form = CreateUsernameViewModel.makeForPreview(
            existingIdentityCredits: 0, shieldedTopUpCapacity: .withoutFee(duffs: 1_000_000_000))
        let walletId = walletId
        form.makeShieldedQuote = {
            try await ShieldedSpendQuote.make(
                on: pool, walletId: walletId, purpose: .identityTopUp, recipientCredits: $0)
        }
        return (form, try XCTUnwrap(form.existingIdentityTopUpDuffs(isContested: false, nameCount: 1)))
    }

    func testTheAlertStatesTheAmountTheFeeAndWhatLeavesTheBalance() async throws {
        let (form, needed) = try makeForm(pool: RecordingPool(fee: 1_500))
        XCTAssertGreaterThan(needed, 0)
        guard case .priced(let price) = await form.priceShieldedTopUp(nameCount: 1) else {
            return XCTFail("not priced")
        }
        XCTAssertEqual(price.duffs, needed)
        XCTAssertEqual(price.feeCredits, 1_500)
        // 1.5 duffs of fee: the total is never below what leaves the pool.
        XCTAssertEqual(price.totalDuffs, needed + 2)
    }

    func testAnUnpricedTopUpSaysWhyInsteadOfAsking() async throws {
        let pool = RecordingPool(fee: 300)
        pool.pricingError = PoolRefusal.shieldedPoolFeeUnavailable
        let (form, _) = try makeForm(pool: pool)
        let pricing = await form.priceShieldedTopUp(nameCount: 1)
        XCTAssertEqual(pricing, .refused(PoolRefusal.shieldedPoolFeeUnavailable.localizedDescription))
    }

    func testOnlyAShieldedTopUpAsksForItsPrice() throws {
        let (short, _) = try makeForm(pool: RecordingPool(fee: 300))
        XCTAssertTrue(short.needsShieldedTopUp(source: .shielded, nameCount: 1))
        XCTAssertTrue(short.canPay(from: .shielded, nameCount: 1))
        XCTAssertFalse(short.needsShieldedTopUp(source: .core, nameCount: 1))
        XCTAssertFalse(short.needsShieldedTopUp(source: .platformPayment, nameCount: 1))

        let funded = CreateUsernameViewModel.makeForPreview(existingIdentityCredits: 100_000_000_000)
        XCTAssertFalse(funded.needsShieldedTopUp(source: .shielded, nameCount: 1))
        let new = CreateUsernameViewModel.makeForPreview()
        XCTAssertFalse(new.needsShieldedTopUp(source: .shielded, nameCount: 1))
    }

    func testShieldedPaysOnlyATopUpItCovers() throws {
        let (form, needed) = try makeForm(pool: RecordingPool(fee: 300))
        XCTAssertTrue(form.canPay(from: .shielded, nameCount: 1))
        let short = CreateUsernameViewModel.makeForPreview(
            existingIdentityCredits: 0, shieldedTopUpCapacity: .withoutFee(duffs: needed - 1))
        XCTAssertFalse(short.canPay(from: .shielded, nameCount: 1))
        XCTAssertEqual(short.shieldedTopUpShortfallDuffs, 1)
    }

    // MARK: - What Shielded can add, and what it lacks

    /// A pool fee that grows with the actions; for two it is the testnet one.
    private func fee(_ actions: Int) -> UInt64 { 49_980_000 + 32_190_000 * UInt64(actions) }

    private func capacity(_ notes: [UInt64]) -> ShieldedSpendCapacity {
        let best = ShieldedSweepPlanner.bestCandidate(noteValues: notes, feeForActions: fee)
        let plan = best.map {
            ShieldedSweepAvailability.ready(ShieldedSweepPlan(
                amountCredits: $0.amountCredits, feeCredits: $0.feeCredits, inputCredits: $0.inputCredits,
                remainingCredits: 0, followUpCredits: 0))
        }
        return ShieldedSpendCapacity(availability: plan ?? .unavailable, noteValues: notes, feeForActions: fee)
    }

    func testABalanceBelowTheFeeCanAddNothingAndTheShortfallHasTheFee() {
        XCTAssertEqual(fee(2), 114_360_000)
        let capacity = capacity([64_466_000])
        XCTAssertEqual(capacity.deliverableCredits, 0)
        XCTAssertFalse(CreateUsernameViewModel.shieldedPays(
            identityTopUpDuffs: 50_500, shieldedReady: true, topUpCapacity: capacity))
        // 0.00050500 + 0.00114360 - 0.00064466
        XCTAssertEqual(
            CreateUsernameViewModel.shieldedTopUpShortfallDuffs(identityTopUpDuffs: 50_500, topUpCapacity: capacity),
            100_394)
        // 0.00086356 + 0.00114360 - 0.00064466
        XCTAssertEqual(
            CreateUsernameViewModel.shieldedCostBlocker(
                source: .shielded, identityTopUpDuffs: 86_356, topUpCapacity: capacity, readiness: nil),
            .short(shortfallDuffs: 136_250))
    }

    func testAnEmptyBalanceLacksTheAmountAndTheFee() {
        XCTAssertEqual(capacity([]).missingCredits(toDeliver: 50_500_000), 50_500_000 + fee(2))
        XCTAssertNil(capacity([]).missingCredits(toDeliver: 0))
    }

    /// Shielding exactly the missing amount, as one note, covers the top-up,
    /// and one credit less does not.
    func testTheMissingAmountIsExactlyWhatCoversTheTopUp() throws {
        let sets: [[UInt64]] = [
            [], [64_466_000], [200_000_000], [90_000_000, 80_000_000],
            [300_000_000, 40_000_000, 10_000_000], Array(repeating: 60_000_000, count: 9),
        ]
        for notes in sets {
            for wanted: UInt64 in [300_000_000, 900_000_000] { // More than any set delivers.
                let missing = try XCTUnwrap(capacity(notes).missingCredits(toDeliver: wanted), "\(notes)")
                XCTAssertGreaterThanOrEqual(capacity(notes + [missing]).deliverableCredits, wanted, "\(notes)")
                XCTAssertLessThan(capacity(notes + [missing - 1]).deliverableCredits, wanted, "\(notes)")
            }
        }
    }

    /// While a spend settles the notes are not reliable: the balance stands
    /// for them, still less the fee.
    func testASettlingBalanceIsCountedLessTheFee() {
        func settling(_ balance: UInt64) -> ShieldedSpendCapacity {
            ShieldedSpendCapacity(
                availability: .waitingForConfirmation(balance), noteValues: [1], feeForActions: fee)
        }
        XCTAssertEqual(settling(200_000_000).deliverableCredits, 200_000_000 - fee(2))
        XCTAssertEqual(settling(64_466_000).deliverableCredits, 0)
        XCTAssertEqual(settling(64_466_000).missingCredits(toDeliver: 86_356_000), 136_250_000)
    }
}

extension ShieldedSpendCapacity {
    /// A balance of one note and no pool fee, for tests of the text around it.
    static func withoutFee(duffs: UInt64) -> Self {
        ShieldedSpendCapacity(deliverableCredits: duffs * 1_000, besideNewNoteCredits: Int64(duffs * 1_000))
    }
}
