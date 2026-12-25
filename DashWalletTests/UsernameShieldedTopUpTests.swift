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
            existingIdentityCredits: 0, shieldedTopUpCeilingDuffs: .max)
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
            existingIdentityCredits: 0, shieldedTopUpCeilingDuffs: needed - 1)
        XCTAssertFalse(short.canPay(from: .shielded, nameCount: 1))
        XCTAssertEqual(short.shieldedTopUpShortfallDuffs, 1)
    }
}
