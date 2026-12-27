//
//  CardsRelaySessionStoreTests.swift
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

@testable import dashpay
import XCTest

final class CardsRelaySessionStoreTests: XCTestCase {
    private let walletA = Data(repeating: 0xA1, count: 32)
    private let walletB = Data(repeating: 0xB2, count: 32)

    private func key(_ wallet: Data, _ network: WalletEnvironment.NetworkKind) -> CardsRelaySessionKey {
        CardsRelaySessionKey(walletId: wallet, network: network)
    }

    private func pair(_ n: Int) -> CardsRelaySessionPair {
        CardsRelaySessionPair(accessToken: "test-access-\(n)", refreshToken: "test-refresh-\(n)")
    }

    // MARK: - Keying (AC-25)

    func testLoadOfUnknownKeyIsNil() async {
        let store = InMemoryCardsRelaySessionStore()
        let loaded = await store.load(key(walletA, .testnet))
        XCTAssertNil(loaded)
    }

    // MARK: - A missing record is not a failure (T43, AC-11b, AC-02)

    func testMarkAndClearOfAMissingRecordDoNothingAndDoNotThrow() async throws {
        let store: any CardsRelaySessionStore = InMemoryCardsRelaySessionStore()
        try await store.markRenewalStarted(for: key(walletA, .testnet))
        try await store.clearRenewalMark(for: key(walletA, .testnet))
        let loaded = try await store.load(key(walletA, .testnet))
        XCTAssertNil(loaded, "a mark call on a missing record created one")
    }

    func testSaveThenLoadReturnsPairWithoutMark() async throws {
        let store = InMemoryCardsRelaySessionStore()
        try await store.save(pair(1), for: key(walletA, .testnet))
        let loaded = await store.load(key(walletA, .testnet))
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))
    }

    func testSameWalletOnTestnetAndMainnetAreIndependent() async throws {
        let store = InMemoryCardsRelaySessionStore()
        try await store.save(pair(1), for: key(walletA, .testnet))
        try await store.save(pair(2), for: key(walletA, .mainnet))
        try await store.markRenewalStarted(for: key(walletA, .testnet))
        try await store.end(key(walletA, .mainnet))

        let testnet = await store.load(key(walletA, .testnet))
        let mainnet = await store.load(key(walletA, .mainnet))
        XCTAssertEqual(testnet, CardsRelayStoredSession(pair: pair(1), renewalStarted: true))
        XCTAssertNil(mainnet)
    }

    func testTwoWalletsOnTestnetAreIndependent() async throws {
        let store = InMemoryCardsRelaySessionStore()
        try await store.save(pair(1), for: key(walletA, .testnet))
        try await store.save(pair(2), for: key(walletB, .testnet))
        try await store.clearRenewalMark(for: key(walletB, .testnet))
        try await store.markRenewalStarted(for: key(walletA, .testnet))
        try await store.end(key(walletB, .testnet))

        let a = await store.load(key(walletA, .testnet))
        let b = await store.load(key(walletB, .testnet))
        XCTAssertEqual(a, CardsRelayStoredSession(pair: pair(1), renewalStarted: true))
        XCTAssertNil(b)
    }

    func testKeyEqualityNeedsWalletAndNetwork() {
        XCTAssertEqual(key(walletA, .testnet), key(walletA, .testnet))
        XCTAssertNotEqual(key(walletA, .testnet), key(walletA, .mainnet))
        XCTAssertNotEqual(key(walletA, .testnet), key(walletB, .testnet))
    }

    // MARK: - Renewal-started mark

    func testMarkRenewalStartedKeepsThePair() async throws {
        let store = InMemoryCardsRelaySessionStore()
        try await store.save(pair(1), for: key(walletA, .testnet))
        try await store.markRenewalStarted(for: key(walletA, .testnet))
        let loaded = await store.load(key(walletA, .testnet))
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(1), renewalStarted: true))
    }

    func testSaveAfterMarkWritesPairAndClearsMarkTogether() async throws {
        let store = InMemoryCardsRelaySessionStore()
        try await store.save(pair(1), for: key(walletA, .testnet))
        try await store.markRenewalStarted(for: key(walletA, .testnet))
        try await store.save(pair(2), for: key(walletA, .testnet))
        let loaded = await store.load(key(walletA, .testnet))
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(2), renewalStarted: false))
    }

    func testClearRenewalMarkKeepsThePair() async throws {
        let store = InMemoryCardsRelaySessionStore()
        try await store.save(pair(1), for: key(walletA, .testnet))
        try await store.markRenewalStarted(for: key(walletA, .testnet))
        try await store.clearRenewalMark(for: key(walletA, .testnet))
        let loaded = await store.load(key(walletA, .testnet))
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))
    }

    func testEndDeletesTheRecordAndItsMark() async throws {
        let store = InMemoryCardsRelaySessionStore()
        try await store.save(pair(1), for: key(walletA, .testnet))
        try await store.markRenewalStarted(for: key(walletA, .testnet))
        try await store.end(key(walletA, .testnet))
        let afterEnd = await store.load(key(walletA, .testnet))
        XCTAssertNil(afterEnd)

        try await store.save(pair(3), for: key(walletA, .testnet))
        let afterSave = await store.load(key(walletA, .testnet))
        XCTAssertEqual(afterSave, CardsRelayStoredSession(pair: pair(3), renewalStarted: false))
    }

    // MARK: - Failure switches

    func testFailingSaveThrowsAndLeavesOldRecordUnchanged() async throws {
        let store = FailingCardsRelaySessionStore()
        try await store.save(pair(1), for: key(walletA, .testnet))
        try await store.markRenewalStarted(for: key(walletA, .testnet))
        await store.setFailing(.save, true)

        await assertThrows { try await store.save(self.pair(2), for: self.key(self.walletA, .testnet)) }
        let loaded = try await store.load(key(walletA, .testnet))
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(1), renewalStarted: true))
    }

    func testFailingMarkRenewalStartedThrowsAndSetsNoMark() async throws {
        let store = FailingCardsRelaySessionStore()
        try await store.save(pair(1), for: key(walletA, .testnet))
        await store.setFailing(.markRenewalStarted, true)

        await assertThrows { try await store.markRenewalStarted(for: self.key(self.walletA, .testnet)) }
        let loaded = try await store.load(key(walletA, .testnet))
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))
    }

    func testFailingClearRenewalMarkThrowsAndKeepsMark() async throws {
        let store = FailingCardsRelaySessionStore()
        try await store.save(pair(1), for: key(walletA, .testnet))
        try await store.markRenewalStarted(for: key(walletA, .testnet))
        await store.setFailing(.clearRenewalMark, true)

        await assertThrows { try await store.clearRenewalMark(for: self.key(self.walletA, .testnet)) }
        let loaded = try await store.load(key(walletA, .testnet))
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(1), renewalStarted: true))
    }

    func testFailingEndThrowsAndKeepsRecord() async throws {
        let store = FailingCardsRelaySessionStore()
        try await store.save(pair(1), for: key(walletA, .testnet))
        await store.setFailing(.end, true)

        await assertThrows { try await store.end(self.key(self.walletA, .testnet)) }
        let loaded = try await store.load(key(walletA, .testnet))
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))
    }

    func testOneFailureSwitchLeavesOtherOperationsWorking() async throws {
        let store = FailingCardsRelaySessionStore()
        await store.setFailing(.end, true)
        try await store.save(pair(1), for: key(walletA, .testnet))
        try await store.markRenewalStarted(for: key(walletA, .testnet))
        try await store.clearRenewalMark(for: key(walletA, .testnet))
        let loaded = try await store.load(key(walletA, .testnet))
        XCTAssertEqual(loaded, CardsRelayStoredSession(pair: pair(1), renewalStarted: false))
    }

    func testFailureSwitchCanBeTurnedOff() async throws {
        let store = FailingCardsRelaySessionStore()
        await store.setFailing(.save, true)
        await store.setFailing(.save, false)
        try await store.save(pair(1), for: key(walletA, .testnet))
        let loaded = try await store.load(key(walletA, .testnet))
        XCTAssertEqual(loaded?.pair, pair(1))
    }

    // MARK: - Secrets

    func testPairDescriptionNamesNoToken() {
        let text = String(describing: pair(7))
        XCTAssertFalse(text.contains("test-access-7"))
        XCTAssertFalse(text.contains("test-refresh-7"))
    }

    func testStoredSessionDescriptionNamesNoToken() {
        let text = String(describing: CardsRelayStoredSession(pair: pair(8), renewalStarted: true))
        XCTAssertFalse(text.contains("test-access-8"))
        XCTAssertFalse(text.contains("test-refresh-8"))
    }

    // MARK: - Call context

    func testCallContextWithoutWalletHasNilWalletId() {
        let context = CardsRelayCallContext(walletId: nil, network: .testnet)
        XCTAssertNil(context.walletId)
        XCTAssertNotEqual(context, CardsRelayCallContext(walletId: walletA, network: .testnet))
    }

    func testCallContextEqualityNeedsWalletAndNetwork() {
        let base = CardsRelayCallContext(walletId: walletA, network: .testnet)
        XCTAssertEqual(base, CardsRelayCallContext(walletId: walletA, network: .testnet))
        XCTAssertNotEqual(base, CardsRelayCallContext(walletId: walletA, network: .mainnet))
        XCTAssertNotEqual(base, CardsRelayCallContext(walletId: walletB, network: .testnet))
    }

    func testLiveContextSourceReadsWalletEnvironment() {
        let network = WalletEnvironment.networkKind
        let previous = WalletEnvironment.activeWalletId(for: network)
        defer { WalletEnvironment.setActiveWalletId(previous, for: network) }
        let source: CardsRelayCallContextSource = LiveCardsRelayCallContextSource()

        WalletEnvironment.setActiveWalletId(walletB, for: network)
        XCTAssertEqual(source.current(), CardsRelayCallContext(walletId: walletB, network: network))

        WalletEnvironment.setActiveWalletId(nil, for: network)
        XCTAssertEqual(source.current(), CardsRelayCallContext(walletId: nil, network: network))
    }

    /// Every write that changes a network's active-wallet registry moves that network's revision; a write of the same
    /// wallet does not, nor a write on another network (review C9, C10).
    func testActiveWalletRevisionMovesOnlyWhenTheRegistryOfItsNetworkChanges() {
        let network = WalletEnvironment.networkKind
        let other: WalletEnvironment.NetworkKind = network == .mainnet ? .testnet : .mainnet
        let previous = WalletEnvironment.activeWalletId(for: network)
        let previousOther = WalletEnvironment.activeWalletId(for: other)
        defer {
            WalletEnvironment.setActiveWalletId(previous, for: network)
            WalletEnvironment.setActiveWalletId(previousOther, for: other)
        }
        WalletEnvironment.setActiveWalletId(walletB, for: network)
        let start = WalletEnvironment.activeWalletRevision(for: network)

        WalletEnvironment.setActiveWalletId(walletB, for: network)
        XCTAssertEqual(WalletEnvironment.activeWalletRevision(for: network), start,
                       "a write of the same wallet moved the revision")

        WalletEnvironment.setActiveWalletId(previousOther == nil ? walletB : nil, for: other)
        XCTAssertEqual(WalletEnvironment.activeWalletRevision(for: network), start,
                       "a write on another network moved this network's revision")

        WalletEnvironment.setActiveWalletId(nil, for: network)
        XCTAssertEqual(WalletEnvironment.activeWalletRevision(for: network), start + 1)
        WalletEnvironment.setActiveWalletId(walletB, for: network)
        XCTAssertEqual(WalletEnvironment.activeWalletRevision(for: network), start + 2,
                       "a switch back did not move the revision")
    }

    // MARK: - Helpers

    private func assertThrows(
        _ body: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await body()
            XCTFail("expected the operation to throw", file: file, line: line)
        } catch {
        }
    }
}
