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
import XCTest
@testable import dashpay

/// Pure rules behind the charged-failure explanation: the returned amount and the
/// amount to add. The amount-to-add boundary is asserted through `canFund` itself.
final class ShieldedChargedFailureFiguresTests: XCTestCase {
    private typealias Policy = PlatformPaymentIdentityFundingPolicy

    private let standardDenomination: UInt64 = 3_000_000
    private let contestedDenomination: UInt64 = 25_000_000
    private let standardFundingDuffs: UInt64 = 3_000_000
    private let contestedFundingDuffs = ContestedUsernameFee.Amounts.legacy.fundingDuffs

    private func candidate(hashByte: UInt8, balance: UInt64) -> Policy.Candidate {
        Policy.Candidate(addressType: 0, hash: Data(repeating: hashByte, count: 20), balance: balance)
    }

    /// `candidates` with `addedCredits` put on the `nextReceive` address, built
    /// independently of the function under test.
    private func adding(
        _ addedCredits: UInt64,
        to nextReceive: Policy.Candidate,
        in candidates: [Policy.Candidate]
    ) -> [Policy.Candidate] {
        var result = candidates
        if let index = result.firstIndex(where: {
            $0.addressType == nextReceive.addressType && $0.hash == nextReceive.hash
        }) {
            result[index] = Policy.Candidate(
                addressType: nextReceive.addressType,
                hash: nextReceive.hash,
                balance: result[index].balance + addedCredits)
        } else {
            result.append(Policy.Candidate(
                addressType: nextReceive.addressType,
                hash: nextReceive.hash,
                balance: nextReceive.balance + addedCredits))
        }
        return result
    }

    /// Asserts `x` is the smallest whole-duff top-up the policy accepts.
    private func assertMinimal(
        _ x: UInt64,
        candidates: [Policy.Candidate],
        nextReceive: Policy.Candidate,
        fundingDuffs: UInt64,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertGreaterThan(x, 0, file: file, line: line)
        XCTAssertTrue(
            Policy.canFund(candidates: adding(x * 1000, to: nextReceive, in: candidates), fundingDuffs: fundingDuffs),
            "X = \(x) must be accepted", file: file, line: line)
        XCTAssertFalse(
            Policy.canFund(
                candidates: adding((x - 1) * 1000, to: nextReceive, in: candidates), fundingDuffs: fundingDuffs),
            "X - 1 = \(x - 1) must be rejected", file: file, line: line)
    }

    // MARK: - returnedDuffs

    /// The standard exit is 3_000_000_000 credits: a return lies between the denomination minus
    /// the largest penalty (2_500_000_000) and minus the smallest (2_868_000_000).
    private let standardHighest: UInt64 = 2_868_000_000
    private let standardLowest: UInt64 = 2_500_000_000

    func test_returned_zeroIncreaseIsNil() {
        XCTAssertNil(Policy.returnedDuffs(
            snapshotCredits: 5_000, currentCredits: 5_000, exitDenominationDuffs: standardDenomination))
    }

    func test_returned_decreaseIsNil() {
        XCTAssertNil(Policy.returnedDuffs(
            snapshotCredits: 5_000_000_000, currentCredits: 4_000_000_000, exitDenominationDuffs: standardDenomination))
    }

    func test_returned_theWindowBoundsAreIncluded() {
        XCTAssertEqual(
            Policy.returnedDuffs(
                snapshotCredits: 1_000, currentCredits: 1_000 + standardHighest,
                exitDenominationDuffs: standardDenomination),
            2_868_000)
        XCTAssertEqual(
            Policy.returnedDuffs(
                snapshotCredits: 1_000, currentCredits: 1_000 + standardLowest,
                exitDenominationDuffs: standardDenomination),
            2_500_000)
    }

    /// More than the denomination minus the smallest penalty cannot be the return: the whole
    /// denomination, or a return plus a payment that reached the address before it.
    func test_returned_aboveTheSmallestPenaltyIsNil() {
        XCTAssertNil(Policy.returnedDuffs(
            snapshotCredits: 0, currentCredits: standardHighest + 1, exitDenominationDuffs: standardDenomination))
        XCTAssertNil(Policy.returnedDuffs(
            snapshotCredits: 0, currentCredits: 3_000_000_000, exitDenominationDuffs: standardDenomination))
    }

    /// A payment from elsewhere that syncs before the return is not taken for it.
    func test_returned_anUnrelatedPaymentAloneIsNil() {
        XCTAssertNil(Policy.returnedDuffs(
            snapshotCredits: 0, currentCredits: 100_000_000, exitDenominationDuffs: standardDenomination),
            "0.001 DASH")
        XCTAssertNil(Policy.returnedDuffs(
            snapshotCredits: 0, currentCredits: standardLowest - 1, exitDenominationDuffs: standardDenomination))
    }

    func test_returned_roundsDownToWholeDuffs() {
        XCTAssertEqual(
            Policy.returnedDuffs(
                snapshotCredits: 7_000, currentCredits: 7_000 + 2_850_000_500,
                exitDenominationDuffs: standardDenomination),
            2_850_000)
    }

    func test_returned_contestedDenomination() {
        XCTAssertEqual(
            Policy.returnedDuffs(
                snapshotCredits: 0, currentCredits: 24_868_000_000, exitDenominationDuffs: contestedDenomination),
            24_868_000)
        XCTAssertEqual(
            Policy.returnedDuffs(
                snapshotCredits: 0, currentCredits: 24_500_000_000, exitDenominationDuffs: contestedDenomination),
            24_500_000)
        XCTAssertNil(Policy.returnedDuffs(
            snapshotCredits: 0, currentCredits: 24_868_000_001, exitDenominationDuffs: contestedDenomination))
        XCTAssertNil(Policy.returnedDuffs(
            snapshotCredits: 0, currentCredits: 24_499_999_999, exitDenominationDuffs: contestedDenomination))
    }

    // MARK: - amountToAddDuffs

    func test_amountToAdd_zeroWhenAlreadyFundable() {
        let a = candidate(hashByte: 1, balance: 4_000_000_000)
        XCTAssertTrue(Policy.canFund(candidates: [a], fundingDuffs: standardFundingDuffs))
        XCTAssertEqual(
            Policy.amountToAddDuffs(candidates: [a], nextReceive: a, fundingDuffs: standardFundingDuffs), 0)
    }

    func test_amountToAdd_singleAddressShort_isMinimal() {
        let a = candidate(hashByte: 1, balance: 2_500_000_000)
        let x = Policy.amountToAddDuffs(candidates: [a], nextReceive: a, fundingDuffs: standardFundingDuffs)
        assertMinimal(x, candidates: [a], nextReceive: a, fundingDuffs: standardFundingDuffs)
    }

    func test_amountToAdd_freshNextReceiveAddress_isMinimal() {
        let existing = candidate(hashByte: 1, balance: 2_500_000_000)
        let fresh = candidate(hashByte: 9, balance: 0)
        let x = Policy.amountToAddDuffs(candidates: [existing], nextReceive: fresh, fundingDuffs: standardFundingDuffs)
        assertMinimal(x, candidates: [existing], nextReceive: fresh, fundingDuffs: standardFundingDuffs)
    }

    func test_amountToAdd_emptyWallet_isMinimal() {
        let fresh = candidate(hashByte: 9, balance: 0)
        let x = Policy.amountToAddDuffs(candidates: [], nextReceive: fresh, fundingDuffs: standardFundingDuffs)
        assertMinimal(x, candidates: [], nextReceive: fresh, fundingDuffs: standardFundingDuffs)
    }

    func test_amountToAdd_splitBalanceWithStrandedLeadingNextReceive() {
        // The next receive address (smaller hash) holds 0.001 DASH, below the fee reserve, so it is skipped
        // and the usable suffix (3.0e9) is short. It only counts once it exceeds the reserve (strictly), so the
        // minimum is not the plain shortfall: 200_000_000 credits is still rejected, 200_001_000 accepted.
        let stranded = candidate(hashByte: 1, balance: 100_000_000)
        let big = candidate(hashByte: 2, balance: 3_000_000_000)
        let x = Policy.amountToAddDuffs(
            candidates: [stranded, big], nextReceive: stranded, fundingDuffs: standardFundingDuffs)
        assertMinimal(x, candidates: [stranded, big], nextReceive: stranded, fundingDuffs: standardFundingDuffs)
        XCTAssertEqual(x, 100_001)
    }

    func test_amountToAdd_splitBalanceNextReceiveIsLaterAddress() {
        let first = candidate(hashByte: 1, balance: 1_000_000_000)
        let next = candidate(hashByte: 2, balance: 500_000_000)
        let x = Policy.amountToAddDuffs(
            candidates: [first, next], nextReceive: next, fundingDuffs: standardFundingDuffs)
        assertMinimal(x, candidates: [first, next], nextReceive: next, fundingDuffs: standardFundingDuffs)
    }

    func test_amountToAdd_contestedFunding_isMinimal() {
        let a = candidate(hashByte: 1, balance: 5_000_000_000)
        let b = candidate(hashByte: 2, balance: 1_000_000_000)
        let x = Policy.amountToAddDuffs(
            candidates: [a, b], nextReceive: b, fundingDuffs: contestedFundingDuffs)
        assertMinimal(x, candidates: [a, b], nextReceive: b, fundingDuffs: contestedFundingDuffs)
    }

    // MARK: - Explanation model

    private let network = 1
    private let walletHex = "aa11"
    private let snapshot: UInt64 = 1_000
    private let fallbackHash = Data(repeating: 0xFA, count: 20)

    private var fallbackKey: Data { Data([0]) + fallbackHash }

    private func fallbackCandidate(balance: UInt64) -> Policy.Candidate {
        Policy.Candidate(addressType: 0, hash: fallbackHash, balance: balance)
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "ShieldedChargedFailureExplanationModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func saveRecord(
        _ store: ShieldedChargedFailureStore, isContested: Bool = false, returnedDuffs: UInt64? = nil
    ) {
        var record = ShieldedChargedFailureStore.Record.charged(
            username: "alice", isContested: isContested,
            denominationCredits: (isContested ? contestedDenomination : standardDenomination) * 1_000,
            fallbackAddress: fallbackKey, snapshotCredits: snapshot)
        record.returnedDuffs = returnedDuffs
        store.save(record, networkRawValue: network, walletIdHex: walletHex)
    }

    /// Mutable fakes the model reads through its closures.
    private final class Fakes {
        var candidates: [Policy.Candidate]
        var nextReceive: Policy.Candidate?
        /// The Platform balance read fails: the model gets no list, not an empty one.
        var readFails = false
        /// The wallet's identity holds a registered username.
        var holdsName = false
        /// The host is bound to another wallet (a switch in progress): its reads are not the model's.
        var boundToOtherWallet = false
        var fundingRequests: [Bool] = []
        init(candidates: [Policy.Candidate], nextReceive: Policy.Candidate?) {
            self.candidates = candidates
            self.nextReceive = nextReceive
        }
    }

    @MainActor
    private func makeModel(
        _ store: ShieldedChargedFailureStore, _ fakes: Fakes, network: Int? = nil, wallet: String? = nil
    ) -> ShieldedChargedFailureExplanationModel {
        let standard = standardFundingDuffs
        let contested = contestedFundingDuffs
        return ShieldedChargedFailureExplanationModel(
            store: store,
            networkRawValue: network ?? self.network,
            walletIdHex: wallet ?? walletHex,
            candidates: { fakes.readFails ? nil : fakes.candidates },
            nextReceive: { fakes.nextReceive },
            fundingDuffs: { isContested in
                fakes.fundingRequests.append(isContested)
                return isContested ? contested : standard
            },
            holdsName: { fakes.holdsName },
            boundScope: { [network = network ?? self.network, wallet = wallet ?? walletHex] in
                .init(networkRawValue: network, walletIdHex: fakes.boundToOtherWallet ? "ffee" : wallet)
            })
    }

    /// Fallback at the snapshot balance, another empty address as the next receive address.
    private func freshFakes(fallbackBalance: UInt64? = nil) -> Fakes {
        Fakes(
            candidates: [fallbackCandidate(balance: fallbackBalance ?? snapshot)],
            nextReceive: candidate(hashByte: 9, balance: 0))
    }

    /// `toAdd` comes with `fakes`, whose balances the expected Platform balance is summed from.
    private func assertText(
        _ actual: (block1: String, block2: String?)?,
        returned: UInt64?, toAdd: UInt64?, fakes: Fakes? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let retry = toAdd.map { toAdd in
            ShieldedChargedFailureExplanation.Retry(
                platformBalanceDuffs: (fakes?.candidates ?? []).reduce(0) { $0 + $1.balance } / 1_000,
                amountToAddDuffs: toAdd)
        }
        if toAdd != nil { XCTAssertNotNil(fakes, "The expected balance needs the fakes", file: file, line: line) }
        let expected = ShieldedChargedFailureExplanation.text(returnedDuffs: returned, retry: retry)
        XCTAssertEqual(actual?.block1, expected.block1, file: file, line: line)
        XCTAssertEqual(actual?.block2, expected.block2, file: file, line: line)
    }

    /// 2_850_000_500 credits come back: 2_850_000 duffs, rounded down.
    private let returnedCredits: UInt64 = 2_850_000_500
    private let returnedFixed: UInt64 = 2_850_000

    @MainActor
    func test_model_noRecord_textIsNil() {
        let model = makeModel(ShieldedChargedFailureStore(defaults: makeDefaults()), freshFakes())
        model.refresh()
        XCTAssertNil(model.text)
        XCTAssertFalse(model.needsBalanceUpdates)
    }

    /// A username the wallet owns ends the failure's explanation however it was found (identity
    /// recovery, a sync, the relaunch ownership check): the record is dropped, so the row and
    /// the menu banner stop reporting it, and it does not come back once the name is out of view.
    @MainActor
    func test_model_ownedUsername_dropsTheRecord() {
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        saveRecord(store, returnedDuffs: returnedFixed)
        let fakes = freshFakes()

        let before = makeModel(store, fakes)
        before.refresh()
        XCTAssertNotNil(before.text)

        fakes.holdsName = true
        let owned = makeModel(store, fakes)
        owned.refresh()
        XCTAssertNil(owned.text)
        XCTAssertFalse(owned.hasRecord)
        XCTAssertNil(owned.username)
        XCTAssertNil(store.record(networkRawValue: network, walletIdHex: walletHex))

        fakes.holdsName = false
        let after = makeModel(store, fakes)
        after.refresh()
        XCTAssertNil(after.text, "Dropped, not hidden")
    }

    /// During a wallet switch the host is bound to the incoming wallet before the outgoing row
    /// rebuilds: that wallet's username and balances never touch the outgoing wallet's record.
    @MainActor
    func test_model_hostBoundToAnotherWallet_appliesNoneOfItsReads() {
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        saveRecord(store)
        let fakes = freshFakes(fallbackBalance: snapshot + returnedCredits)
        fakes.boundToOtherWallet = true
        fakes.holdsName = true

        let switching = makeModel(store, fakes)
        switching.refresh()
        assertText(switching.text, returned: nil, toAdd: nil)
        let kept = store.record(networkRawValue: network, walletIdHex: walletHex)
        XCTAssertNotNil(kept, "Not dropped by another wallet's username")
        XCTAssertNil(kept?.returnedDuffs, "Not fixed from another wallet's balance")

        fakes.boundToOtherWallet = false
        fakes.holdsName = false
        let back = makeModel(store, fakes)
        back.refresh()
        XCTAssertEqual(store.record(networkRawValue: network, walletIdHex: walletHex)?.returnedDuffs, returnedFixed)
        XCTAssertNotNil(back.text)
    }

    func test_store_aNameInAVoteEndsTheRecordLikeAnOwnedOne() {
        XCTAssertFalse(ShieldedChargedFailureStore.holdsName(ownsUsername: false, pendingContestedLabel: nil))
        XCTAssertTrue(ShieldedChargedFailureStore.holdsName(ownsUsername: true, pendingContestedLabel: nil))
        XCTAssertTrue(ShieldedChargedFailureStore.holdsName(ownsUsername: false, pendingContestedLabel: "alice"))
    }

    /// A running registration's provisional marker is set before its availability lookup; a
    /// refusal there pays nothing, so the marker must not end the explanation. A confirmed
    /// request does.
    @MainActor
    func test_store_onlyAConfirmedVoteRequestCountsAsANameInAVote() {
        let service = DWContestedNameStatusService.shared
        let voteWallet = Data([0x7a])
        let identity = Data([1])
        let key = "DWPendingContestedDPNSEntries.\(Network.testnet.persistenceScope).7a"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }

        XCTAssertTrue(service.recordSubmission(
            label: "alice", network: .testnet, identityId: identity, walletId: voteWallet,
            promoteOnWin: true, provisional: true))
        XCTAssertNil(ShieldedChargedFailureStore.confirmedVoteLabel(
            network: .testnet, identityId: identity, walletId: voteWallet))

        service.recordSubmission(label: "alice", network: .testnet, identityId: identity, walletId: voteWallet)
        XCTAssertEqual(ShieldedChargedFailureStore.confirmedVoteLabel(
            network: .testnet, identityId: identity, walletId: voteWallet), "alice")
        XCTAssertNil(ShieldedChargedFailureStore.confirmedVoteLabel(
            network: nil, identityId: identity, walletId: voteWallet))
    }

    /// Clearing by the attempt's wallet and network drops that record only.
    func test_store_clearByWalletAndNetworkDropsThatRecordOnly() {
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        let testnet = WalletEnvironment.networkKind(for: .testnet).rawValue
        let mainnet = WalletEnvironment.networkKind(for: .mainnet).rawValue
        let record = ShieldedChargedFailureStore.Record.charged(
            username: "alice", isContested: false, denominationCredits: 3_000_000_000,
            fallbackAddress: Data([0, 1]), snapshotCredits: 0)
        store.save(record, networkRawValue: testnet, walletIdHex: "0a")
        store.save(record, networkRawValue: testnet, walletIdHex: "0b")
        store.save(record, networkRawValue: mainnet, walletIdHex: "0a")

        store.clear(walletId: Data([0x0a]), network: .testnet)

        XCTAssertNil(store.record(networkRawValue: testnet, walletIdHex: "0a"))
        XCTAssertNotNil(store.record(networkRawValue: testnet, walletIdHex: "0b"))
        XCTAssertNotNil(store.record(networkRawValue: mainnet, walletIdHex: "0a"))
    }

    /// The row's model and the profile's check read the same fact.
    func test_everyLiveRecordReadUsesTheOneHoldsNameRead() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for path in [
            "DashWallet/Sources/UI/DashPay/Setup/CreateUsername/ShieldedChargedFailureExplanationModel.swift",
            "DashWallet/Sources/Models/Usernames/CurrentUserProfileModel.swift",
        ] {
            let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            XCTAssertTrue(source.contains("ShieldedChargedFailureStore.activeWalletHoldsName()"), path)
            XCTAssertFalse(source.contains("refreshedSnapshot().ownsUsername"), path)
        }
    }

    func test_store_liveRecord_keepsTheRecordWithoutAUsernameAndDropsItWithOne() {
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        saveRecord(store)
        XCTAssertNotNil(store.liveRecord(networkRawValue: network, walletIdHex: walletHex, holdsName: false))
        XCTAssertNotNil(store.record(networkRawValue: network, walletIdHex: walletHex))
        XCTAssertNil(store.liveRecord(networkRawValue: network, walletIdHex: walletHex, holdsName: true))
        XCTAssertNil(store.record(networkRawValue: network, walletIdHex: walletHex))
    }

    /// Every reader outside the store and its model reads the record through `liveRecord`, so
    /// none reports a failure for a wallet that owns a username.
    func test_store_everyAppReaderGoesThroughLiveRecord() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("DashWallet/Sources")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertGreaterThan(files.count, 100)
        var direct: [String] = []
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            let isOwner = file.lastPathComponent == "DWUsernameRegistrationRecovery.swift"
                || file.lastPathComponent == "ShieldedChargedFailureExplanationModel.swift"
            if !isOwner, text.contains("ShieldedChargedFailureStore().record(") { direct.append(file.lastPathComponent) }
        }
        XCTAssertEqual(direct, [])
    }

    @MainActor
    func test_model_otherWalletOrNetwork_textIsNil_switchingBackShowsIt() {
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        saveRecord(store)
        let fakes = freshFakes()

        let otherWallet = makeModel(store, fakes, wallet: "bb22")
        otherWallet.refresh()
        XCTAssertNil(otherWallet.text)
        XCTAssertFalse(otherWallet.needsBalanceUpdates)

        let otherNetwork = makeModel(store, fakes, network: 2)
        otherNetwork.refresh()
        XCTAssertNil(otherNetwork.text)

        let back = makeModel(store, fakes)
        back.refresh()
        assertText(back.text, returned: nil, toAdd: nil)
    }

    @MainActor
    func test_model_balanceUnchanged_isChecking() {
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        saveRecord(store)
        let model = makeModel(store, freshFakes())
        model.refresh()
        assertText(model.text, returned: nil, toAdd: nil)
        XCTAssertNotNil(model.text?.block2)
        XCTAssertTrue(model.needsBalanceUpdates)
        XCTAssertNil(store.record(networkRawValue: network, walletIdHex: walletHex)?.returnedDuffs)
    }

    @MainActor
    func test_model_balanceRisesWithinDenomination_fixesAmountAndExplains() {
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        saveRecord(store)
        let fakes = freshFakes()
        let model = makeModel(store, fakes)
        model.refresh()

        fakes.candidates = [fallbackCandidate(balance: snapshot + returnedCredits)]
        model.refresh()

        XCTAssertEqual(
            store.record(networkRawValue: network, walletIdHex: walletHex)?.returnedDuffs, returnedFixed)
        let toAdd = Policy.amountToAddDuffs(
            candidates: fakes.candidates, nextReceive: fakes.nextReceive!, fundingDuffs: standardFundingDuffs)
        XCTAssertGreaterThan(toAdd, 0)
        assertText(model.text, returned: returnedFixed, toAdd: toAdd, fakes: fakes)
        XCTAssertFalse(model.needsBalanceUpdates)
    }

    @MainActor
    func test_model_amountIsFixedOnce_furtherRiseKeepsIt() {
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        saveRecord(store)
        let fakes = freshFakes(fallbackBalance: snapshot + returnedCredits)
        let model = makeModel(store, fakes)
        model.refresh()

        fakes.candidates = [fallbackCandidate(balance: snapshot + returnedCredits + 500_000_000)]
        model.refresh()

        XCTAssertEqual(
            store.record(networkRawValue: network, walletIdHex: walletHex)?.returnedDuffs, returnedFixed)
        let toAdd = Policy.amountToAddDuffs(
            candidates: fakes.candidates, nextReceive: fakes.nextReceive!, fundingDuffs: standardFundingDuffs)
        assertText(model.text, returned: returnedFixed, toAdd: toAdd, fakes: fakes)
    }

    @MainActor
    func test_model_amountToAddFollowsBalanceNow() {
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        saveRecord(store)
        let fakes = freshFakes(fallbackBalance: snapshot + returnedCredits)
        let model = makeModel(store, fakes)
        model.refresh()

        let before = Policy.amountToAddDuffs(
            candidates: fakes.candidates, nextReceive: fakes.nextReceive!, fundingDuffs: standardFundingDuffs)
        assertText(model.text, returned: returnedFixed, toAdd: before, fakes: fakes)

        // Another address gets some funds: the amount to add shrinks.
        let other = candidate(hashByte: 9, balance: 500_000_000)
        fakes.candidates.append(other)
        fakes.nextReceive = other
        model.refresh()
        let smaller = Policy.amountToAddDuffs(
            candidates: fakes.candidates, nextReceive: other, fundingDuffs: standardFundingDuffs)
        XCTAssertLessThan(smaller, before)
        assertText(model.text, returned: returnedFixed, toAdd: smaller, fakes: fakes)

        // Enough now: nothing to add.
        let rich = candidate(hashByte: 9, balance: 5_000_000_000)
        fakes.candidates = [fallbackCandidate(balance: snapshot + returnedCredits), rich]
        fakes.nextReceive = rich
        model.refresh()
        XCTAssertEqual(
            Policy.amountToAddDuffs(
                candidates: fakes.candidates, nextReceive: rich, fundingDuffs: standardFundingDuffs),
            0)
        assertText(model.text, returned: returnedFixed, toAdd: 0, fakes: fakes)
        XCTAssertEqual(
            store.record(networkRawValue: network, walletIdHex: walletHex)?.returnedDuffs, returnedFixed)
    }

    @MainActor
    func test_model_riseAboveDenomination_staysChecking() {
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        saveRecord(store)
        let model = makeModel(store, freshFakes(fallbackBalance: snapshot + standardDenomination * 1_000 + 1))
        model.refresh()
        assertText(model.text, returned: nil, toAdd: nil)
        XCTAssertTrue(model.needsBalanceUpdates)
        XCTAssertNil(store.record(networkRawValue: network, walletIdHex: walletHex)?.returnedDuffs)
    }

    @MainActor
    func test_model_contestedRecord_usesContestedFundingAndNoContestFeeWording() {
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        saveRecord(store, isContested: true)
        let fakes = freshFakes(fallbackBalance: snapshot + 24_700_000_000)
        let model = makeModel(store, fakes)
        model.refresh()

        XCTAssertTrue(fakes.fundingRequests.contains(true))
        XCTAssertFalse(fakes.fundingRequests.contains(false))
        let toAdd = Policy.amountToAddDuffs(
            candidates: fakes.candidates, nextReceive: fakes.nextReceive!, fundingDuffs: contestedFundingDuffs)
        XCTAssertGreaterThan(toAdd, 0)
        assertText(model.text, returned: 24_700_000, toAdd: toAdd, fakes: fakes)
        XCTAssertFalse(model.text?.block2?.lowercased().contains("contest fee") ?? false)
    }

    @MainActor
    func test_model_amountFixed_nextReceiveNotDerivedYet_statesReturnedAmountWithoutAdvice() {
        // A relaunch before the Platform addresses are derived again.
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        saveRecord(store, returnedDuffs: returnedFixed)
        let fakes = freshFakes()
        fakes.nextReceive = nil
        let model = makeModel(store, fakes)
        model.refresh()
        assertText(model.text, returned: returnedFixed, toAdd: nil)
        XCTAssertNotEqual(
            model.text?.block2,
            ShieldedChargedFailureExplanation.text(returnedDuffs: nil, retry: nil).block2)
        XCTAssertFalse(model.needsBalanceUpdates)
    }

    @MainActor
    func test_model_amountFixed_balanceReadFails_statesReturnedAmountWithoutAdvice() {
        // A failed read is not an empty wallet: no amount to add until a read succeeds.
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        saveRecord(store, returnedDuffs: returnedFixed)
        let fakes = freshFakes()
        fakes.readFails = true
        let model = makeModel(store, fakes)
        model.refresh()
        assertText(model.text, returned: returnedFixed, toAdd: nil)
        XCTAssertFalse(model.needsBalanceUpdates)

        fakes.readFails = false
        model.refresh()
        let toAdd = Policy.amountToAddDuffs(
            candidates: fakes.candidates, nextReceive: fakes.nextReceive!, fundingDuffs: standardFundingDuffs)
        assertText(model.text, returned: returnedFixed, toAdd: toAdd, fakes: fakes)
    }

    @MainActor
    func test_model_amountNotFixed_balanceReadFails_staysCheckingAndFixesNothing() {
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        saveRecord(store)
        let fakes = freshFakes(fallbackBalance: snapshot + returnedCredits)
        fakes.readFails = true
        let model = makeModel(store, fakes)
        model.refresh()
        assertText(model.text, returned: nil, toAdd: nil)
        XCTAssertTrue(model.needsBalanceUpdates)
        XCTAssertNil(store.record(networkRawValue: network, walletIdHex: walletHex)?.returnedDuffs)
    }

    /// The sync before the create failed: no baseline, so no balance is ever taken as the return.
    @MainActor
    func test_model_noSnapshot_staysCheckingAndWaitsForNoBalance() {
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        store.save(
            .charged(
                username: "alice", isContested: false, denominationCredits: standardDenomination * 1_000,
                fallbackAddress: fallbackKey, snapshotCredits: nil),
            networkRawValue: network, walletIdHex: walletHex)
        let model = makeModel(store, freshFakes(fallbackBalance: returnedCredits))
        model.refresh()
        assertText(model.text, returned: nil, toAdd: nil)
        XCTAssertFalse(model.needsBalanceUpdates)
        XCTAssertNil(store.record(networkRawValue: network, walletIdHex: walletHex)?.returnedDuffs)
    }

    /// The baseline comes from a Platform address sync made right before the create, never from
    /// the cached row the fallback address was chosen from.
    func test_theSnapshotIsReadAfterASyncNotFromTheCachedRow() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent(
                "DashWallet/Sources/Infrastructure/SwiftDashSDK/Identity/DWIdentityRegistrationCoordinator.swift"),
            encoding: .utf8)
        XCTAssertTrue(source.contains("let snapshotCredits = await syncedFallbackBalance("))
        XCTAssertFalse(source.contains("snapshotCredits = fallbackRow.balance"))
        let helper = try XCTUnwrap(source.range(of: "private func syncedFallbackBalance("))
        let body = source[helper.upperBound...].prefix(900)
        let sync = try XCTUnwrap(body.range(of: "syncPlatformAddressNow()"))
        let read = try XCTUnwrap(body.range(of: "context: ModelContext(modelContainer)"))
        XCTAssertLessThan(sync.lowerBound, read.lowerBound, "Sync first, then read the saved rows")
    }

    @MainActor
    func test_model_amountAlreadyFixedElsewhere_isReadFromStore() {
        let store = ShieldedChargedFailureStore(defaults: makeDefaults())
        saveRecord(store, returnedDuffs: 1_234_000)
        // The balance now would give another figure; the stored one wins.
        let fakes = freshFakes(fallbackBalance: snapshot + returnedCredits)
        let model = makeModel(store, fakes)
        model.refresh()

        XCTAssertEqual(
            store.record(networkRawValue: network, walletIdHex: walletHex)?.returnedDuffs, 1_234_000)
        let toAdd = Policy.amountToAddDuffs(
            candidates: fakes.candidates, nextReceive: fakes.nextReceive!, fundingDuffs: standardFundingDuffs)
        assertText(model.text, returned: 1_234_000, toAdd: toAdd, fakes: fakes)
        XCTAssertFalse(model.needsBalanceUpdates)
    }
}
