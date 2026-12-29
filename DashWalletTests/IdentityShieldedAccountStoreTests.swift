import SwiftDashSDK
import XCTest
@testable import dashpay

/// Answers for the SDK. `balances` and `lists` are used up one per read; the last one repeats.
@MainActor
final class FakeIdentityShieldedReader: IdentityShieldedReading {
    var preparations: [Result<Void, Error>] = [.success(())]
    var balances: [Result<ShieldedIdentityBalance, Error>] = [.success(.available(account: FakeIdentityShieldedReader.account, credits: 0))]
    var lists: [Result<ReceivedShieldedPayments, Error>] = [.success(.stub())]
    private(set) var prepared: [IdentityShieldedScope] = []
    private(set) var balanceReads = 0
    private(set) var listReads = 0
    /// Runs while a balance read is under way.
    var duringBalanceRead: (() async -> Void)?

    static let account: UInt32 = 0x4000_0000

    func prepare(_ scope: IdentityShieldedScope) async throws {
        prepared.append(scope)
        try Self.next(&preparations).get()
    }

    func balance(_ scope: IdentityShieldedScope) async throws -> ShieldedIdentityBalance {
        balanceReads += 1
        let answer = Self.next(&balances)
        await duringBalanceRead?()
        return try answer.get()
    }

    func received(_ scope: IdentityShieldedScope) async throws -> ReceivedShieldedPayments {
        listReads += 1
        return try Self.next(&lists).get()
    }

    private static func next<T>(_ answers: inout [T]) -> T {
        answers.count > 1 ? answers.removeFirst() : answers[0]
    }
}

extension ReceivedShieldedPayments {
    static func stub(
        isEstablished: Bool = true, isAccountProved: Bool = true, isEveryContactKnown: Bool = true,
        loneTransferFee: UInt64 = 0, movableCredits: UInt64 = 0, payments: [ReceivedShieldedPayment] = []
    ) -> Self {
        Self(isEstablished: isEstablished, isAccountProved: isAccountProved, isEveryContactKnown: isEveryContactKnown,
             loneTransferFee: loneTransferFee, movableCredits: movableCredits, unspentFromContacts: 0, payments: payments)
    }
}

extension IdentityShieldedScope {
    private static let manager = NSObject()

    static func stub(wallet: UInt8 = 1, identity: UInt8 = 2, network: String = "local", manager: AnyObject? = nil) -> Self {
        Self(walletId: Data(repeating: wallet, count: 32), identityId: Data(repeating: identity, count: 32),
             network: network, manager: ObjectIdentifier(manager ?? Self.manager))
    }
}

@MainActor
final class IdentityShieldedAccountStoreTests: XCTestCase {
    private let sdk = FakeIdentityShieldedReader()
    private lazy var store = IdentityShieldedAccountStore(sdk: sdk, busyRetryDelay: .milliseconds(1))
    private let account = FakeIdentityShieldedReader.account

    private struct Failure: Error {}

    func testAnIdentityIsPreparedOnceAndThenRead() async {
        sdk.balances = [.success(.available(account: account, credits: 70))]
        XCTAssertEqual(store.state, .unresolved)
        store.setOwner(.identity(.stub()))
        XCTAssertEqual(store.state, .unresolved, "not asked yet is not zero")
        await waitForState { self.store.state == .available(credits: 70) }
        store.setOwner(.identity(.stub()))
        store.refresh()
        await waitForState { self.sdk.balanceReads == 2 }
        XCTAssertEqual(sdk.prepared, [.stub()])
        XCTAssertTrue(store.isProved)
        XCTAssertEqual(store.account, account)
    }

    func testAWalletWithoutAnIdentityAsksNothing() async {
        store.setOwner(.noIdentity)
        store.refresh()
        await leaveTimeForWork()
        XCTAssertEqual(store.state, .noIdentity)
        XCTAssertNil(store.scope)
        XCTAssertTrue(sdk.prepared.isEmpty)
        XCTAssertEqual(sdk.balanceReads, 0)
    }

    func testABusyReadIsRepeatedAndKeepsTheLastBalance() async {
        sdk.balances = [.success(.available(account: account, credits: 5)), .failure(Self.busy), .success(.available(account: account, credits: 9))]
        store.setOwner(.identity(.stub()))
        await waitForState { self.store.state == .available(credits: 5) }
        store.refresh()
        await waitForState { self.store.state == .available(credits: 9) }
        XCTAssertEqual(sdk.balanceReads, 3)
    }

    func testAReadThatStaysBusyEndsAfterThreeRepeatsWithTheLastBalance() async {
        sdk.balances = [.success(.available(account: account, credits: 5)), .failure(Self.busy)]
        store.setOwner(.identity(.stub()))
        await waitForState { self.store.state == .available(credits: 5) }
        store.refresh()
        await waitForState { self.sdk.balanceReads == 5 }
        await leaveTimeForWork()
        XCTAssertEqual(sdk.balanceReads, 5)
        XCTAssertEqual(store.state, .available(credits: 5))
        store.refresh()
        await waitForState { self.sdk.balanceReads > 5 }
    }

    func testAFailedPreparationIsUnknownAndRetriedAtTheNextEvent() async {
        sdk.preparations = [.failure(Failure()), .success(())]
        sdk.balances = [.success(.available(account: account, credits: 3))]
        store.setOwner(.identity(.stub()))
        await waitForState { self.store.state == .unknown }
        XCTAssertFalse(store.isProved)
        XCTAssertEqual(sdk.balanceReads, 0)
        store.refresh()
        await waitForState { self.store.state == .available(credits: 3) }
        XCTAssertEqual(sdk.prepared.count, 2)
    }

    func testAFailedReadIsUnknownAndAnUnscannedAccountIsSyncing() async {
        sdk.balances = [.success(.unavailable(account: account)), .failure(Failure()), .success(.available(account: account, credits: 1))]
        store.setOwner(.identity(.stub()))
        await waitForState { self.store.state == .syncing }
        store.refresh()
        await waitForState { self.store.state == .unknown }
        store.refresh()
        await waitForState { self.store.state == .available(credits: 1) }
    }

    func testALostProofIsPreparedAgainAtTheNextEvent() async {
        sdk.balances = [.success(.unverified), .success(.available(account: account, credits: 4))]
        store.setOwner(.identity(.stub()))
        await waitForState { self.store.state == .unknown }
        XCTAssertFalse(store.isProved)
        store.refresh()
        await waitForState { self.store.state == .available(credits: 4) }
        XCTAssertEqual(sdk.prepared.count, 2)
    }

    func testAnotherWalletIdentityNetworkOrManagerStartsOver() async {
        let others: [IdentityShieldedScope] = [
            .stub(wallet: 9), .stub(identity: 9), .stub(network: "testnet"), .stub(manager: sdk),
        ]
        for other in others {
            sdk.balances = [.success(.available(account: account, credits: 6))]
            store.setOwner(.identity(.stub()))
            await waitForState { self.store.state == .available(credits: 6) }
            store.accept(update(spendable: 6, held: 2))
            XCTAssertEqual(store.heldCredits, 2)
            store.setOwner(.identity(other))
            XCTAssertEqual(store.state, .unresolved)
            XCTAssertEqual(store.heldCredits, 0)
            XCTAssertFalse(store.isProved)
            XCTAssertEqual(store.scope, other)
            await waitForState { self.store.isProved }
            XCTAssertEqual(sdk.prepared.last, other)
        }
    }

    func testAStopEmptiesTheStoreAndDropsTheAnswerOnItsWay() async {
        sdk.balances = [.success(.available(account: account, credits: 6))]
        sdk.duringBalanceRead = { [store] in await store.setOwner(.undecided) }
        store.setOwner(.identity(.stub()))
        await waitForState { self.sdk.balanceReads == 1 }
        await leaveTimeForWork()
        XCTAssertEqual(store.state, .unresolved)
        XCTAssertNil(store.scope)
        XCTAssertNil(store.account)
        XCTAssertFalse(store.isProved)
    }

    func testAPushedUpdateGivesTheBalanceAndTheHeldCreditsOfTheIdentitysAccountOnly() async {
        sdk.balances = [.success(.available(account: account, credits: 10))]
        store.setOwner(.identity(.stub()))
        store.accept(update(spendable: 1, held: 9))
        XCTAssertEqual(store.state, .unresolved, "an update says nothing before the account is proved")
        await waitForState { self.store.state == .available(credits: 10) }
        XCTAssertEqual(store.heldCredits, 9, "held before the account was known")
        store.accept(update(spendable: 2, held: 8))
        XCTAssertEqual(store.state, .available(credits: 2))
        XCTAssertEqual(store.heldCredits, 8)
        store.accept(update(wallet: 9, spendable: 50, held: 50))
        XCTAssertEqual(store.state, .available(credits: 2))
        XCTAssertEqual(store.heldCredits, 8)
    }

    func testARequestDuringAReadReadsAgainAndPublishesOnlyTheLaterAnswer() async {
        sdk.balances = [.success(.available(account: account, credits: 1)), .success(.available(account: account, credits: 2))]
        var states: [IdentityShieldedState] = []
        let observer = store.$state.sink { states.append($0) }
        sdk.duringBalanceRead = { [store, sdk] in
            if sdk.balanceReads == 1 { store.refresh() }
        }
        store.setOwner(.identity(.stub()))
        await waitForState { self.store.state == .available(credits: 2) }
        XCTAssertFalse(states.contains(.available(credits: 1)))
        observer.cancel()
    }

    // MARK: -

    private static let busy = PlatformWalletError.shieldedBalanceBusy("busy")

    private func update(wallet: UInt8 = 1, spendable: UInt64, held: UInt64) -> ShieldedBalanceUpdate {
        ShieldedBalanceUpdate(
            walletId: Data(repeating: wallet, count: 32), revision: 1,
            state: .ready(ShieldedReadyBalance(
                ordinarySpendableCredits: 1_000, ordinaryReservedCredits: 500, ordinaryBalanceEstablished: true,
                accounts: [account: ShieldedBalanceAccount(
                    spendableCredits: spendable, reservedCredits: held, established: true, lastScannedIndex: 1,
                    source: .scannedThisSession)])))
    }
}

extension XCTestCase {
    /// Lets the main actor run until `condition` holds; fails after five seconds.
    @MainActor
    func waitForState(file: StaticString = #filePath, line: UInt = #line, until condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("the condition did not hold in time", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }

    /// Time for work that must not happen to have happened.
    @MainActor
    func leaveTimeForWork() async {
        try? await Task.sleep(for: .milliseconds(30))
    }
}
