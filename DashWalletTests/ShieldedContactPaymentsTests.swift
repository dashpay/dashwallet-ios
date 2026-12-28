//
//  Created by Roman Chornyi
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

@testable import dashpay
import SwiftDashSDK
import XCTest

#if DASHPAY
/// The session store of History's attributed shielded Sent rows (pay-contact-from-profile ADR-0001, AC-09, AC-11):
/// each History pass replaces it, a scope change empties it, and a profile reads one contact's rows from it.
@MainActor
final class ShieldedContactPaymentsTests: XCTestCase {
    private let alice = Data(repeating: 0xA1, count: 32)
    private let alex = Data(repeating: 0xA2, count: 32)
    private let base = IdentityShieldedAccountStore.accountBase
    private lazy var identityA = ShieldedContactPayments.testScope(identityByte: 0xD1, index: 1)

    private func makeStore() -> ShieldedContactPayments { ShieldedContactPayments() }

    private func row(_ id: UInt8, status: ShieldedActivityItem.Status = .pending, contact: Data?,
                     kind: ShieldedActivityItem.Kind = .sent, account: UInt32 = 0,
                     wallet: Data = ShieldedContactPayments.testWalletId) -> ShieldedActivityItem {
        ShieldedActivityItem(row: PersistentShieldedActivity(
            walletId: wallet, accountIndex: account, entryId: Data(repeating: id, count: 32),
            kindTag: kind.rawValue, direction: kind == .received ? 0 : 1, status: status.rawValue,
            amount: 1_000_000_000, fee: 114_140_000, hasFee: true, blockHeight: 0, hasBlockHeight: false,
            createdAtMs: 1_800_000_000_000, identityId: Data(), counterparty: Data(repeating: 0x17, count: 43),
            memo: Data(), noteCmxs: Data(repeating: id, count: 32), spentNullifiers: Data()),
            contact: contact.map { ShieldedContactAttribution(contactIdentityId: $0, name: "Alex") })
    }

    func testAPassKeepsOnlyAttributedSentRows() {
        let store = makeStore()
        store.replace(with: [
            row(1, contact: alice), row(2, contact: nil), row(3, contact: alice, kind: .received),
        ], identity: .noIdentity, generation: store.generation)
        XCTAssertEqual(store.rows.map(\.item.id), [row(1, contact: alice).id])
        XCTAssertEqual(store.rows.map(\.contactIdentityId), [alice])
    }

    func testEachPassReplacesTheRowsWholeSoAStateChangeShows() {
        let store = makeStore()
        store.replace(with: [row(1, status: .pending, contact: alice)],
                      identity: .noIdentity, generation: store.generation)

        store.replace(with: [row(1, status: .confirmed, contact: alice), row(2, status: .failed, contact: alice)],
                      identity: .noIdentity, generation: store.generation)
        XCTAssertEqual(store.rows(for: alice).map(\.status), [.confirmed, .failed])
    }

    func testRowsForAnIdentityAreOnlyThatIdentitysEvenUnderTheSameName() {
        let store = makeStore()
        store.replace(with: [row(1, contact: alice), row(2, contact: alex), row(3, contact: alice)],
                      identity: .noIdentity, generation: store.generation)
        XCTAssertEqual(store.rows(for: alice).map(\.id), [row(1, contact: alice).id, row(3, contact: alice).id])
        XCTAssertEqual(store.rows(for: alex).map(\.id), [row(2, contact: alex).id])
    }

    func testAScopeChangeEmptiesTheStoreUntilTheNextPass() {
        let store = makeStore()
        store.replace(with: [row(1, contact: alice)], identity: .noIdentity, generation: store.generation)

        store.clear()
        XCTAssertTrue(store.rows(for: alice).isEmpty)
        store.replace(with: [row(2, contact: alice)], identity: .noIdentity, generation: store.generation)

        XCTAssertEqual(store.rows(for: alice).count, 1)
    }

    func testAnUnchangedPassDoesNotRepublish() {
        let store = makeStore()
        var published = 0
        let watch = store.$rows.dropFirst().sink { _ in published += 1 }
        store.replace(with: [row(1, contact: alice)], identity: .noIdentity, generation: store.generation)

        store.replace(with: [row(1, contact: alice)], identity: .noIdentity, generation: store.generation)

        watch.cancel()
        XCTAssertEqual(published, 1)
    }

    /// History's pass enumerates its rows in no fixed order: the same rows in another order are an unchanged pass
    /// (#1666 review).
    func testTheSameRowsInAnotherOrderDoNotRepublish() {
        let store = makeStore()
        var published = 0
        let watch = store.$rows.dropFirst().sink { _ in published += 1 }
        store.replace(with: [row(1, contact: alice), row(2, contact: alex), row(3, contact: alice)],
                      identity: .noIdentity, generation: store.generation)

        store.replace(with: [row(3, contact: alice), row(1, contact: alice), row(2, contact: alex)],
                      identity: .noIdentity, generation: store.generation)

        watch.cancel()
        XCTAssertEqual(published, 1)
    }
    // MARK: - A pass from an older scope (review-2026-12-11 R2)

    /// A pass that started before a wallet, network or runtime change lands after `clear()`: its rows were the old
    /// scope's, so the store stays as the new scope left it.
    func testAPassThatStartedBeforeAScopeChangeIsDropped() {
        let store = makeStore()
        let oldScope = store.generation
        store.replace(with: [row(1, contact: alice)], identity: .noIdentity, generation: oldScope)
        store.clear()
        store.replace(with: [row(2, contact: alice)], identity: .noIdentity, generation: oldScope)
        XCTAssertTrue(store.rows.isEmpty)
        store.replace(with: [row(3, contact: alice)], identity: .noIdentity, generation: store.generation)

        XCTAssertEqual(store.rows(for: alice).map(\.id), [row(3, contact: alice).id])
    }

    /// Even when the old scope left no rows, a change makes every pass started before it stale.
    func testEveryClearStartsANewGeneration() {
        let store = makeStore()
        let before = store.generation
        store.clear()
        store.clear()
        XCTAssertEqual(store.generation, before + 2)
    }

    // MARK: - Only the active identity's rows, as History's pass read it (AC-09)

    /// A pass that read no active identity (none decided, none in the wallet, another wallet's) lists only the rows
    /// paid from the wallet's Shielded account.
    func testAPassWithoutAnActiveAccountListsOnlyTheShieldedAccount() {
        let store = makeStore()
        store.replace(with: [row(1, contact: alice, account: 0), row(2, contact: alice, account: base + 1)],
                      identity: .noIdentity, generation: store.generation)
        XCTAssertEqual(store.rows(for: alice).map(\.id), [row(1, contact: alice, account: 0).id])
    }

    /// A pass that read an active identity lists the Shielded account's rows and that identity's account's; another
    /// identity's account of the same wallet never.
    func testAPassWithAnActiveAccountListsTheShieldedAccountAndThatAccountOnly() {
        let store = makeStore()
        store.replace(with: [
            row(1, contact: alice, account: 0),
            row(2, contact: alice, account: base + 1),
            row(3, contact: alice, account: base + 2),
        ], identity: .decided(account: base + 1), generation: store.generation)
        XCTAssertEqual(store.rows(for: alice).map(\.id),
                       [row(1, contact: alice, account: 0).id, row(2, contact: alice, account: base + 1).id])
    }

    /// Each pass carries the active account it read: consecutive passes under different identities swap the
    /// identity rows, with no clear and no new generation in between.
    func testConsecutivePassesWithAnotherActiveAccountSwapTheRows() {
        let store = makeStore()
        let items = [row(1, contact: alice, account: 0), row(2, contact: alice, account: base + 1),
                     row(3, contact: alice, account: base + 2)]
        let generation = store.generation
        store.replace(with: items, identity: .decided(account: base + 1), generation: generation)
        XCTAssertEqual(store.rows(for: alice).map(\.id), [items[0].id, items[1].id])

        store.replace(with: items, identity: .decided(account: base + 2), generation: generation)
        XCTAssertEqual(store.rows(for: alice).map(\.id), [items[0].id, items[2].id])
        store.replace(with: items, identity: .noIdentity, generation: generation)
        XCTAssertEqual(store.rows(for: alice).map(\.id), [items[0].id])
        XCTAssertEqual(store.generation, generation)
        XCTAssertEqual(store.droppedPasses, 0)
    }

    /// A wallet change clears the rows; the new wallet's first pass, which reads no identity yet, refills the
    /// Shielded account's rows.
    func testAClearThenAPassWithoutAnActiveAccountRefillsTheShieldedAccount() {
        let store = makeStore()
        store.replace(with: [row(1, contact: alice, account: base + 1)], identity: .decided(account: base + 1),
                      generation: store.generation)
        store.clear()
        XCTAssertTrue(store.rows.isEmpty)
        store.replace(with: [row(2, contact: alice, account: 0), row(3, contact: alice, account: base + 1)],
                      identity: .noIdentity, generation: store.generation)
        XCTAssertEqual(store.rows(for: alice).map(\.id), [row(2, contact: alice, account: 0).id])
    }

    /// A pass from before a clear is dropped whatever active account it read.
    func testAStalePassIsDroppedWithItsActiveAccount() {
        let store = makeStore()
        let stale = store.generation
        store.clear()
        store.replace(with: [row(1, contact: alice, account: base + 1)], identity: .decided(account: base + 1),
                      generation: stale)
        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertEqual(store.droppedPasses, 1)
    }

    /// Every change of the identity verdict the profiles read starts exactly one History pass: not decided to no
    /// identity and back included, though the scope is `nil` both times, so the syncing row follows it. A pass leaves
    /// the rows as they were (no clear); the identity then decided adds its account's rows (owner, 2026-12-22).
    func testEveryIdentityVerdictChangeStartsOneHistoryPass() {
        final class NoSDK: IdentityShieldedSDKCalling {
            func prepare(scope: IdentityShieldedScope) async throws {}
            func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading { .unbound }
            func isTransientReadError(_ error: Error) -> Bool { false }
            func mayBeLastingFailure(_ error: Error) -> Bool { false }
        }
        let identityStore = IdentityShieldedAccountStore(sdk: NoSDK())
        let store = makeStore()
        let wallet = identityA.walletId
        let otherWallet = Data(repeating: 0xEE, count: 32)
        let items = [row(1, contact: alice, account: 0), row(2, contact: alice, account: base + 1)]
        var reloads = 0
        // The pass reads the identity as `historyIdentityAccounts` does for `wallet`.
        let pass = HomeViewModel.historyReloads(for: identityStore).sink {
            reloads += 1
            let identity: ShieldedContactPayments.PassIdentity
            if let account = identityStore.accountIndex, identityStore.scope?.walletId == wallet {
                identity = .decided(account: account)
            } else if identityStore.isResolved, identityStore.scope == nil, identityStore.noIdentityWalletId == wallet {
                identity = .noIdentity
            } else {
                identity = .syncing
            }
            store.replace(with: items, identity: identity, generation: store.generation)
        }
        store.replace(with: items, identity: .syncing, generation: store.generation)
        XCTAssertTrue(store.showsIdentitySyncing)
        let generation = store.generation

        identityStore.setScope(nil, noIdentityWallet: wallet)
        XCTAssertEqual(reloads, 1, "not decided to no identity starts one pass")
        XCTAssertFalse(store.showsIdentitySyncing)
        identityStore.setScope(nil, noIdentityWallet: wallet)
        XCTAssertEqual(reloads, 1, "the same verdict again starts none")

        identityStore.markUnresolved()
        XCTAssertEqual(reloads, 2, "no identity to not decided starts one pass")
        XCTAssertTrue(store.showsIdentitySyncing)

        identityStore.setScope(nil, noIdentityWallet: wallet)
        XCTAssertEqual(reloads, 3)
        identityStore.setScope(nil, noIdentityWallet: otherWallet)
        XCTAssertEqual(reloads, 4, "no identity decided for another wallet starts one pass")
        XCTAssertTrue(store.showsIdentitySyncing, "another wallet's verdict is syncing for this one")

        identityStore.markUnresolved()
        XCTAssertEqual(reloads, 5)
        identityStore.setScope(identityA)
        XCTAssertEqual(reloads, 6, "the decided identity starts one pass")
        XCTAssertFalse(store.showsIdentitySyncing)
        XCTAssertEqual(store.rows(for: alice).map(\.id), [items[0].id, items[1].id], "the pass added A's rows")
        XCTAssertEqual(store.generation, generation, "no pass cleared the rows")
        pass.cancel()
    }

    // MARK: - Identity Shielded syncing while the identity is not decided (owner, 2026-12-22)

    /// Only a pass that read the identity as not decided shows the syncing row; a decided identity and no identity
    /// never do.
    func testOnlyASyncingPassShowsTheIdentitySyncing() {
        let store = makeStore()
        XCTAssertFalse(store.showsIdentitySyncing, "no pass yet")
        store.replace(with: [], identity: .syncing, generation: store.generation)
        XCTAssertTrue(store.showsIdentitySyncing)
        store.replace(with: [], identity: .decided(account: base + 1), generation: store.generation)
        XCTAssertFalse(store.showsIdentitySyncing)
        store.replace(with: [], identity: .syncing, generation: store.generation)
        store.replace(with: [], identity: .noIdentity, generation: store.generation)
        XCTAssertFalse(store.showsIdentitySyncing)
    }

    /// A syncing pass lists the Shielded account's rows only: no identity account's row, the last decided one's
    /// included.
    func testASyncingPassListsTheShieldedAccountOnly() {
        let store = makeStore()
        store.replace(with: [row(1, contact: alice, account: 0), row(2, contact: alice, account: base + 1),
                             row(3, contact: alice, account: base + 2)],
                      identity: .syncing, generation: store.generation)
        XCTAssertEqual(store.rows(for: alice).map(\.id), [row(1, contact: alice, account: 0).id])
    }

    /// Decided, then not decided, then the same identity decided again: the rows and the syncing row follow each pass.
    func testDecidedThenSyncingThenDecidedFollowsEachPass() {
        let store = makeStore()
        let items = [row(1, contact: alice, account: 0), row(2, contact: alice, account: base + 1)]
        let generation = store.generation
        store.replace(with: items, identity: .decided(account: base + 1), generation: generation)
        XCTAssertEqual(store.rows(for: alice).map(\.id), [items[0].id, items[1].id])
        XCTAssertFalse(store.showsIdentitySyncing)

        store.replace(with: items, identity: .syncing, generation: generation)
        XCTAssertEqual(store.rows(for: alice).map(\.id), [items[0].id])
        XCTAssertTrue(store.showsIdentitySyncing)

        store.replace(with: items, identity: .decided(account: base + 1), generation: generation)
        XCTAssertEqual(store.rows(for: alice).map(\.id), [items[0].id, items[1].id])
        XCTAssertFalse(store.showsIdentitySyncing)
        XCTAssertEqual(store.droppedPasses, 0)
    }

    /// A clear takes the syncing row away with the rows; a stale syncing pass does not bring it back.
    func testAClearResetsTheIdentitySyncing() {
        let store = makeStore()
        let stale = store.generation
        store.replace(with: [row(1, contact: alice)], identity: .syncing, generation: stale)
        XCTAssertTrue(store.showsIdentitySyncing)
        store.clear()
        XCTAssertFalse(store.showsIdentitySyncing)
        store.replace(with: [row(2, contact: alice)], identity: .syncing, generation: stale)
        XCTAssertFalse(store.showsIdentitySyncing, "a pass from before the clear is dropped")
        XCTAssertTrue(store.rows.isEmpty)
    }

    // MARK: - History's wiring to the store (review-2026-12-11 R8)

    /// A live wallet's History pass publishes its rows (here none: the test host has no wallet bound).
    func testALiveHistoryPassPublishesToTheStore() async {
        let store = makeStore()
        store.replace(with: [row(1, contact: alice)], identity: .noIdentity, generation: store.generation)

        let source = PassSource(isLive: true)
        let home = HomeViewModel(transactionSource: source, recordCenter: NotificationCenter(),
                                 walletCenter: NotificationCenter(), contactPayments: store)
        await waitUntil { store.rows.isEmpty }
        XCTAssertTrue(store.rows.isEmpty, "the pass replaced the rows")
        withExtendedLifetime(home) {}
    }

    /// A fixture source (onboarding, previews) never writes the profiles' rows.
    func testAFixtureHistoryPassPublishesNothing() async {
        let store = makeStore()
        store.replace(with: [row(1, contact: alice)], identity: .noIdentity, generation: store.generation)

        let source = PassSource(isLive: false)
        let home = HomeViewModel(transactionSource: source, recordCenter: NotificationCenter(),
                                 walletCenter: NotificationCenter(), contactPayments: store)
        // A pass publishes before it is released (`finishReloadPass` runs after its hop to main): once History is
        // idle, a write the guard let through would have landed.
        await waitUntil { source.passes > 0 && home.isReloadPassIdle }
        XCTAssertGreaterThan(source.passes, 0)
        XCTAssertTrue(home.isReloadPassIdle)
        XCTAssertEqual(store.rows.count, 1)
        withExtendedLifetime(home) {}
    }

    /// A wallet change empties the store and makes every pass started before it stale (the network change shares
    /// the same `clearCachedData`).
    func testAWalletChangeStartsANewGeneration() async {
        let store = makeStore()
        let source = PassSource(isLive: true)
        let walletCenter = NotificationCenter()
        let home = HomeViewModel(transactionSource: source, recordCenter: NotificationCenter(),
                                 walletCenter: walletCenter, contactPayments: store)
        await waitUntil { source.passes > 0 }
        let before = store.generation
        walletCenter.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
        await waitUntil { store.generation > before }
        XCTAssertGreaterThan(store.generation, before)
        withExtendedLifetime(home) {}
    }

    /// A pass History started before the scope changed lands after the change and writes nothing: History reads
    /// the generation when it starts the pass, not when it publishes.
    func testHistoryDropsAPassThatStartedBeforeAScopeChange() async {
        let store = makeStore()
        let source = PassSource(isLive: true)
        let home = HomeViewModel(transactionSource: source, recordCenter: NotificationCenter(),
                                 walletCenter: NotificationCenter(), contactPayments: store)
        await waitUntil { source.passes > 0 && home.isReloadPassIdle }
        source.holdNextPass()
        home.reloadTxsAndShortcuts()
        await waitUntil { source.isHolding }
        XCTAssertTrue(source.isHolding, "a pass is running")
        store.clear()
        let dropped = store.droppedPasses

        source.release()
        // A later pass, requested after the change, may run too and write the new scope's rows: the dropped count,
        // not the rows, says what became of the held one.
        await waitUntil { store.droppedPasses > dropped }
        XCTAssertEqual(store.droppedPasses, dropped + 1, "the old scope's pass was dropped")
        withExtendedLifetime(home) {}
    }

    // MARK: - The host torn down (re-review P3)

    /// The SDK host torn down (a network switch that failed, a Core start that failed, a stop) unbinds the scope the
    /// rows were read in: the store empties, and a pass that read the old host before the teardown is dropped.
    func testAHostTeardownEmptiesTheStoreAndDropsAnOlderPass() async {
        let store = makeStore()
        let source = PassSource(isLive: true)
        let walletCenter = NotificationCenter()
        let home = HomeViewModel(transactionSource: source, recordCenter: NotificationCenter(),
                                 walletCenter: walletCenter, contactPayments: store)
        await waitUntil { source.passes > 0 && home.isReloadPassIdle }
        let before = store.generation
        store.replace(with: [row(1, contact: alice)], identity: .noIdentity, generation: before)
        XCTAssertEqual(store.rows.count, 1)
        let dropped = store.droppedPasses

        walletCenter.post(name: SwiftDashSDKHost.runtimeDidStopNotification, object: nil)
        await waitUntil { store.generation > before }

        XCTAssertGreaterThan(store.generation, before, "the teardown started a new generation")
        XCTAssertTrue(store.rows.isEmpty, "the old host's rows are gone")
        store.replace(with: [row(2, contact: alice)], identity: .noIdentity, generation: before)
        XCTAssertTrue(store.rows.isEmpty)
        XCTAssertEqual(store.droppedPasses, dropped + 1, "a pass that read the old host is dropped")
        withExtendedLifetime(home) {}
    }

    /// A runtime start (the same wallet again after a stop posts no wallet change) runs a History pass, which
    /// refills the rows the stop cleared.
    func testARuntimeStartRunsAHistoryPass() async {
        let store = ShieldedContactPayments()
        let source = PassSource(isLive: true)
        let walletCenter = NotificationCenter()
        let home = HomeViewModel(transactionSource: source, recordCenter: NotificationCenter(),
                                 walletCenter: walletCenter, contactPayments: store)
        // Past the launch passes (the first load and the sync state's debounced one).
        await waitUntil { source.passes > 0 && home.isReloadPassIdle }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        await waitUntil { home.isReloadPassIdle }
        walletCenter.post(name: SwiftDashSDKHost.runtimeDidStopNotification, object: nil)
        try? await Task.sleep(nanoseconds: 700_000_000)
        let passes = source.passes

        walletCenter.post(name: SwiftDashSDKHost.runtimeDidStartNotification, object: nil)
        await waitUntil { source.passes > passes }

        XCTAssertGreaterThan(source.passes, passes, "the start ran a History pass")
        withExtendedLifetime(home) {}
    }

    /// A host says once, on its own center, that it stopped: a host the test owns, with its own fee, never the
    /// app's shared host or fee (stopping those would tear down the test host's live runtime out of order).
    func testAHostPostsWhenItStopped() async throws {
        let center = NotificationCenter()
        let fee = ContestedUsernameFee(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
                                       source: { nil })
        var collaborators = SwiftDashSDKHost.Collaborators.production
        collaborators.notificationCenter = center
        collaborators.contestedUsernameFee = { fee }
        let host = SwiftDashSDKHost(collaborators: collaborators)
        var posts = 0
        let observer = center.addObserver(forName: SwiftDashSDKHost.runtimeDidStopNotification, object: nil,
                                          queue: nil) { _ in posts += 1 }
        await host.stopAsync()
        center.removeObserver(observer)
        XCTAssertEqual(posts, 1)
    }

    /// A stop of a host that never held a runtime writes no stop line to the app's log, by any path: the test reads
    /// what reaches the app's log, not one collaborator (re-review T4, U1).
    func testAStopOfAHostThatHeldNoRuntimeLogsNoStop() async throws {
        let fee = ContestedUsernameFee(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)),
                                       source: { nil })
        var collaborators = SwiftDashSDKHost.Collaborators.production
        collaborators.notificationCenter = NotificationCenter()
        collaborators.contestedUsernameFee = { fee }
        let host = SwiftDashSDKHost(collaborators: collaborators)
        let capture = CapturingLogger(marker: "HOST stopped")
        DDLog.add(capture, with: .all)
        await host.stopAsync()
        DDLog.flushLog()
        DDLog.remove(capture)
        XCTAssertEqual(capture.texts, [], "a host that held no runtime logged a stop")
    }

    /// The stop line is written only for a stop that dropped a runtime the host held (re-review T4).
    func testTheStopLineIsWrittenOnlyWhenARuntimeWasHeld() {
        XCTAssertEqual(SwiftDashSDKHost.stopLogLine(heldRuntime: true), "HOST stopped")
        XCTAssertNil(SwiftDashSDKHost.stopLogLine(heldRuntime: false))
    }

    /// A stop drops the host's references before it announces the stop, so whoever hears it never reads the old
    /// wallet (re-review S3).
    func testAStopDropsTheReferencesBeforeItAnnounces() {
        var steps: [String] = []
        SwiftDashSDKHost.stopInOrder(dropReferences: { steps.append("drop") }, announce: { steps.append("announce") })
        XCTAssertEqual(steps, ["drop", "announce"])
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
    }
}

extension ShieldedContactPayments {
    static let testWalletId = Data(repeating: 0x71, count: 32)

    /// An identity scope of wallet `testWalletId` on testnet.
    static func testScope(identityByte: UInt8, index: UInt32) -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: testWalletId, network: "testnet",
                              identityId: Data(repeating: identityByte, count: 32), identityIndex: index,
                              managerInstance: ObjectIdentifier(ShieldedContactPayments.self))
    }
}

/// Counts History's passes (stage 2 of each asks it for the filter gates) and can hold one pass mid-run.
private final class PassSource: TransactionSource {
    private let lock = NSLock()
    private var count = 0
    private var hold = false
    private var holding = false
    private let gate = DispatchSemaphore(value: 0)
    let isLive: Bool

    init(isLive: Bool) { self.isLive = isLive }

    var passes: Int { lock.withLock { count } }
    var isHolding: Bool { lock.withLock { holding } }
    var allTransactions: [Transaction] { [] }
    var isLiveWalletSource: Bool { isLive }

    func holdNextPass() { lock.withLock { hold = true } }
    func release() { gate.signal() }

    func filterCategoryGates() -> (hasRewards: Bool, hasMasternodes: Bool)? {
        let shouldHold: Bool = lock.withLock {
            count += 1
            defer { hold = false }
            holding = hold
            return hold
        }
        if shouldHold {
            gate.wait()
            lock.withLock { holding = false }
        }
        return nil
    }
}
#endif
