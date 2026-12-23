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

import Foundation
import SwiftData
import SwiftDashSDK
import XCTest
@testable import dashpay

/// Paying for an identity from the wallet's own Platform addresses of both
/// types, and the address a failed registration from the Shielded balance
/// returns its funds to.
@MainActor
final class IdentityFundingFromOwnAddressesTests: XCTestCase {
    private typealias Policy = PlatformPaymentIdentityFundingPolicy
    private typealias Coordinator = DWIdentityRegistrationCoordinator

    private let walletId = Data(repeating: 1, count: 32)
    private let classicalHash = Data(repeating: 7, count: 20)
    private let postQuantumHash = Data(repeating: 9, count: 32)
    private let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)

    private func container(classical: UInt64, postQuantum: UInt64?, on network: Network = .testnet) throws -> ModelContainer {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        let wallet = PersistentWallet(walletId: walletId, network: .testnet)
        container.mainContext.insert(wallet)
        let account = PersistentAccount(
            wallet: wallet, accountType: 14, accountIndex: 0, accountTypeName: "PlatformPayment")
        container.mainContext.insert(account)
        wallet.accounts = [account]
        let address = PersistentPlatformAddress(
            address: "test", addressType: 0, addressHash: classicalHash, accountIndex: 0, addressIndex: 0,
            derivationPath: "test", balance: classical, walletId: walletId)
        address.account = account
        container.mainContext.insert(address)
        container.mainContext.insert(PersistentPlatformP2pqkhAddress(
            networkRaw: network.rawValue, walletId: walletId, accountIndex: 0, keyClass: 0, keyType: 0,
            addressIndex: 0, addressHash: postQuantumHash, balance: postQuantum))
        try container.mainContext.save()
        return container
    }

    private func candidates(in container: ModelContainer) throws -> [Policy.Candidate] {
        try Policy.candidates(walletId: walletId, modelContainer: container)
    }

    // MARK: - What the Platform balance can pay for

    func testShouldCountPostQuantumCreditsTowardsAnIdentity() throws {
        let both = try candidates(in: container(classical: 1_000_000_000, postQuantum: 3_000_000_000))
        XCTAssertEqual(Set(both.map(\.storageBytes)), [Data([0]) + classicalHash, Data([2]) + postQuantumHash])
        XCTAssertEqual(Policy.maxFundableDuffs(candidates: both), 3_800_000)

        let postQuantumOnly = try candidates(in: container(classical: 0, postQuantum: 3_200_000_000))
        XCTAssertTrue(Policy.canFund(candidates: postQuantumOnly, fundingDuffs: 3_000_000))
        XCTAssertFalse(Policy.canFund(candidates: postQuantumOnly, fundingDuffs: 3_000_001))
    }

    func testShouldNotCountAPostQuantumBalanceNoProofHasSpokenFor() throws {
        XCTAssertEqual(try candidates(in: container(classical: 5, postQuantum: nil)).map(\.balance), [5])
    }

    func testShouldNotCountPostQuantumCreditsOfAnotherNetwork() throws {
        XCTAssertEqual(
            try candidates(in: container(classical: 5, postQuantum: 7, on: .mainnet)).map(\.balance), [5])
    }

    func testShouldTakeTheFeeFromAClassicalAddressBeforeAPostQuantumOne() {
        // The classical address sorts first and holds less than the reserve,
        // so it pays nothing and only the post-quantum credits count.
        let candidates = [
            Policy.Candidate(addressType: 2, hash: Data(repeating: 0, count: 32), balance: 1_000_000_000),
            Policy.Candidate(addressType: 0, hash: Data(repeating: 255, count: 20), balance: 100_000_000)
        ]
        XCTAssertEqual(Policy.maxFundableDuffs(candidates: candidates), 800_000)
    }

    func testShouldCountOnlyTheAccountThePaymentSpendsFrom() {
        let candidates = [
            Policy.Candidate(addressType: 0, hash: classicalHash, balance: 1_000_000_000, accountIndex: 0),
            Policy.Candidate(addressType: 2, hash: postQuantumHash, balance: 1_500_000_000, accountIndex: 1)
        ]
        XCTAssertEqual(Policy.fundingAccountCredits(candidates: candidates), 1_500_000_000)
        XCTAssertEqual(Policy.maxFundableDuffs(candidates: candidates), 1_300_000)
        XCTAssertFalse(Policy.canFund(candidates: candidates, fundingDuffs: 2_000_000))
        XCTAssertEqual(
            Policy.amountToAddDuffs(
                candidates: candidates, nextReceive: candidates[1], fundingDuffs: 2_000_000),
            700_000)
    }

    func testShouldCountBothAddressTypesInTheWalletsPlatformCredits() throws {
        let container = try container(classical: 5, postQuantum: 7)
        func total(_ network: Network?) throws -> UInt64 {
            try PlatformBalanceReader.totalCredits(
                context: ModelContext(container), walletId: walletId, networkRaw: network?.rawValue)
        }
        XCTAssertEqual(try total(.testnet), 12)
        XCTAssertEqual(try total(nil), 12)
        XCTAssertEqual(try total(.mainnet), 5)
    }

    // MARK: - A top-up from Shielded in the history

    func testShouldNameATopUpFromShieldedAndItsIdentity() {
        let identityId = Data(repeating: 0xAB, count: 32)
        let row = PersistentShieldedActivity(
            walletId: walletId, accountIndex: 0, entryId: Data([1]), kindTag: 9, direction: 1, status: 1,
            amount: 1_000_000_000, fee: 0, hasFee: false, blockHeight: 0, hasBlockHeight: false, createdAtMs: 0,
            identityId: identityId, counterparty: Data(), memo: Data(), noteCmxs: Data(), spentNullifiers: Data())
        let item = ShieldedActivityItem(row: row)
        XCTAssertEqual(item.kind, .identityTopUp)
        XCTAssertNotEqual(item.title, String(localized: "Shielded Spend"))
        XCTAssertEqual(item.identityIdHex, String(repeating: "ab", count: 32))
    }

    // MARK: - A top-up the SDK refused

    private func topUpFailure(_ error: Error, balance: UInt64) -> Error {
        Coordinator.addressFundedTopUpFailure(
            error,
            candidates: [Policy.Candidate(addressType: 2, hash: postQuantumHash, balance: balance)],
            targetCredits: 1_000_000_000)
    }

    func testShouldReportATopUpRefusedOverALowBalanceAsAShortfall() {
        let refused = PlatformWalletError.unknown("Insufficient balance", payment: notSent)
        guard case Coordinator.CoordinatorError.insufficientPlatformCredits(let required, let available) =
            topUpFailure(refused, balance: 900_000_000)
        else { return XCTFail("Expected a shortfall") }
        XCTAssertEqual(required, 1_200_000_000)
        XCTAssertEqual(available, 900_000_000)
    }

    func testShouldKeepAnyOtherTopUpFailureAsItIs() {
        let failures: [(Error, UInt64)] = [
            (PlatformWalletError.unknown("another refusal", payment: notSent), 5_000_000_000),
            (PlatformWalletError.unknown("lost", payment: .maybeSent), 0),
            (PlatformWalletError.unknown("unclassified"), 0)
        ]
        for (failure, balance) in failures {
            XCTAssertTrue(topUpFailure(failure, balance: balance) is PlatformWalletError, "\(failure)")
        }
    }

    func testShouldTreatATopUpThatMayHaveBeenSentAsAnUnknownOutcome() {
        XCTAssertTrue(IdentityTopUpViewModel.isOutcomeUnknown(PlatformWalletError.unknown("lost", payment: .maybeSent)))
        XCTAssertTrue(IdentityTopUpViewModel.isOutcomeUnknown(PlatformWalletError.unknown("not classified")))
        XCTAssertTrue(IdentityTopUpViewModel.isOutcomeUnknown(CancellationError()))
        XCTAssertFalse(IdentityTopUpViewModel.isOutcomeUnknown(PlatformWalletError.unknown("refused", payment: notSent)))
        XCTAssertFalse(IdentityTopUpViewModel.isOutcomeUnknown(IdentityTopUpViewModel.TopUpError.walletChanged))
    }

    // MARK: - The Shielded registration's fallback address

    func testShouldReturnAFailedShieldedRegistrationToAnAddressTheNetworkCredits() throws {
        let classical = Data([0]) + classicalHash
        let postQuantum = Data([2]) + postQuantumHash
        XCTAssertEqual(
            try Coordinator.shieldedFallbackAddress(type: .classical, classical: classical, postQuantum: postQuantum),
            classical)
        XCTAssertEqual(
            try Coordinator.shieldedFallbackAddress(type: .postQuantum, classical: classical, postQuantum: postQuantum),
            postQuantum)
    }

    func testShouldRefuseAShieldedRegistrationWithoutAFallbackOfTheNetworksType() {
        let classical = Data([0]) + classicalHash
        XCTAssertThrowsError(
            try Coordinator.shieldedFallbackAddress(type: .postQuantum, classical: classical, postQuantum: nil)
        ) { error in
            guard case Coordinator.CoordinatorError.noShieldedFallbackAddress = error else {
                return XCTFail("Unexpected error \(error)")
            }
        }
    }

    func testShouldReadTheFallbackBalanceOfEitherAddressType() throws {
        let container = try container(classical: 11, postQuantum: 22)
        func balance(_ storageBytes: Data) -> UInt64? {
            Coordinator.savedBalance(
                ofAddress: storageBytes, walletId: walletId, context: ModelContext(container))
        }
        XCTAssertEqual(balance(Data([0]) + classicalHash), 11)
        XCTAssertEqual(balance(Data([2]) + postQuantumHash), 22)
        XCTAssertNil(balance(Data([2]) + Data(repeating: 3, count: 32)))
        XCTAssertNil(balance(Data()))
    }

    func testShouldNotReadAnUnprovenFallbackBalanceAsZero() throws {
        let container = try container(classical: 0, postQuantum: nil)
        XCTAssertNil(Coordinator.savedBalance(
            ofAddress: Data([2]) + postQuantumHash, walletId: walletId, context: ModelContext(container)))
        XCTAssertEqual(Coordinator.savedBalance(
            ofAddress: Data([0]) + classicalHash, walletId: walletId, context: ModelContext(container)), 0)
    }

    // MARK: - The explanation of a charged Shielded registration

    func testShouldFixTheReturnedAmountFromAPostQuantumFallbackAddress() throws {
        let suite = "IdentityFundingFromOwnAddressesTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ShieldedChargedFailureStore(defaults: defaults)
        let fallback = Policy.Candidate(addressType: 2, hash: postQuantumHash, balance: 2_850_000_000)
        store.save(
            .charged(
                username: "alice", isContested: false, denominationCredits: 3_000_000_000,
                fallbackAddress: fallback.storageBytes, snapshotCredits: 0),
            networkRawValue: 1, walletIdHex: "aa")
        let model = ShieldedChargedFailureExplanationModel(
            store: store, networkRawValue: 1, walletIdHex: "aa",
            candidates: { [fallback] },
            nextReceive: { fallback },
            fundingDuffs: { _ in 3_000_000 },
            holdsName: { false },
            boundScope: { .init(networkRawValue: 1, walletIdHex: "aa") })
        model.refresh()
        XCTAssertEqual(store.record(networkRawValue: 1, walletIdHex: "aa")?.returnedDuffs, 2_850_000)
        XCTAssertFalse(model.needsBalanceUpdates)
    }

    func testShouldKeepANewReceivingAddressAsACandidateWithoutCredits() {
        let known = Policy.Candidate(addressType: 2, hash: postQuantumHash, balance: 5)
        XCTAssertEqual(Policy.Candidate.of(storageBytes: known.storageBytes, among: [known]), known)
        let fresh = Data([2]) + Data(repeating: 4, count: 32)
        XCTAssertEqual(
            Policy.Candidate.of(storageBytes: fresh, among: [known]),
            Policy.Candidate(addressType: 2, hash: Data(repeating: 4, count: 32), balance: 0))
        XCTAssertNil(Policy.Candidate.of(storageBytes: Data(), among: [known]))
    }
}
