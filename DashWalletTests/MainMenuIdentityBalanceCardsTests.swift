@testable import dashpay
import DashUIKit
import UIKit
import XCTest

@MainActor
final class MainMenuIdentityBalanceCardsTests: XCTestCase {
    private final class ManagerToken {}

    private struct FakeFailure: Error {}

    @MainActor
    private final class FakeSDK: IdentityShieldedSDKCalling {
        var readResults: [Result<IdentityShieldedBalanceReading, Error>] = []

        func prepare(scope: IdentityShieldedScope) async throws {}

        func isTransientReadError(_ error: Error) -> Bool { false }
        func mayBeLastingFailure(_ error: Error) -> Bool { false }

        func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading {
            let result = readResults.isEmpty ? .success(.noHistory) : readResults.removeFirst()
            return try result.get()
        }
    }

    private let manager = ManagerToken()
    private let sdk = FakeSDK()
    private lazy var store = IdentityShieldedAccountStore(sdk: sdk)
    private lazy var scopeA = makeScope(identity: 1, index: 0)
    private lazy var scopeB = makeScope(identity: 2, index: 1)
    /// What the identity credits read answers right now.
    private var creditsReading: IdentityCreditsReading?
    /// The Autohide Balance setting the view model reads.
    private var balanceHidden = false
    private lazy var viewModel = IdentityBalanceCardsViewModel(
        store: store, credits: { [unowned self] in creditsReading }, isBalanceHidden: { [unowned self] in balanceHidden })

    private func makeScope(identity: UInt8, index: UInt32) -> IdentityShieldedScope {
        IdentityShieldedScope(walletId: Data(repeating: 7, count: 32), network: "testnet",
                              identityId: Data(repeating: identity, count: 32), identityIndex: index,
                              managerInstance: ObjectIdentifier(manager))
    }

    private func reading(_ scope: IdentityShieldedScope, credits: UInt64) -> IdentityCreditsReading {
        IdentityCreditsReading(identityId: scope.identityId, credits: credits)
    }

    /// Scope set and one successful read: the store is `available(credits)`.
    private func makeAvailable(_ scope: IdentityShieldedScope, credits: UInt64) async {
        store.setScope(scope)
        sdk.readResults = [.success(.scannedThisSession(credits))]
        await store.syncPassFinished()
    }

    // MARK: AC-04

    func testNoActiveIdentityShowsNoCards() {
        XCTAssertEqual(store.state, .unresolved)
        creditsReading = reading(scopeA, credits: 5_000_000)
        XCTAssertNil(viewModel.cards, "not decided yet")
        store.setScope(nil)
        XCTAssertEqual(store.state, .noIdentity)
        XCTAssertNil(viewModel.cards)
    }

    func testAHoldWithNoFigureShowsSyncingWithNoAmount() async {
        await makeAvailable(scopeA, credits: 3_000_000)
        store.setHeld(true)
        XCTAssertEqual(viewModel.cards?.shielded, .syncing)
    }

    func testClearingTheScopeHidesTheCards() async {
        await makeAvailable(scopeA, credits: 3_000_000)
        creditsReading = reading(scopeA, credits: 5_000_000)
        XCTAssertNotNil(viewModel.cards)
        store.setScope(nil)
        XCTAssertNil(viewModel.cards)
    }

    // MARK: AC-01

    func testAvailableShowsBothAmountsInCredits() async {
        await makeAvailable(scopeA, credits: 635_860_000)
        creditsReading = reading(scopeA, credits: 2_934_567_000)
        XCTAssertEqual(viewModel.cards,
                       IdentityBalanceCardsState(credits: .amount(credits: 2_934_567_000),
                                                 shielded: .amount(credits: 635_860_000)))
    }

    func testKnownZeroShieldedIsShownAsZero() async {
        await makeAvailable(scopeA, credits: 0)
        creditsReading = reading(scopeA, credits: 2_000)
        XCTAssertEqual(viewModel.cards?.shielded, .amount(credits: 0))
    }

    /// Held after a transfer, with a read made while held: the expected amount, marked Syncing.
    func testAHeldBalanceShowsTheExpectedAmountWithSyncing() async {
        await makeAvailable(scopeA, credits: 635_860_000)
        sdk.readResults = [.success(.scannedThisSession(600_000_000))]
        store.setHeld(true, missingCredits: 30_000_000)
        await store.syncPassFinished()
        XCTAssertEqual(viewModel.cards?.shielded, .syncingAmount(credits: 630_000_000))
        XCTAssertEqual(IdentityBalanceCardValue.syncingAmount(credits: 630_000_000).statusText, "Syncing")
    }

    func testAutohideHidesAHeldBalancesExpectedAmountAndKeepsSyncing() async {
        await makeAvailable(scopeA, credits: 635_860_000)
        sdk.readResults = [.success(.scannedThisSession(600_000_000))]
        store.setHeld(true, missingCredits: 30_000_000)
        await store.syncPassFinished()
        balanceHidden = true
        XCTAssertEqual(viewModel.cards?.shielded, .syncing, "the held state stays, its amount is hidden")
    }

    // MARK: AC-02

    func testSyncingShowsSyncingAndNoAmount() {
        store.setScope(scopeA)
        creditsReading = reading(scopeA, credits: 2_000)
        XCTAssertEqual(store.state, .syncing)
        XCTAssertEqual(viewModel.cards?.shielded, .syncing)
        XCTAssertEqual(viewModel.cards?.credits, .amount(credits: 2_000))
    }

    func testUnknownShowsUnknownAndNoAmount() async {
        store.setScope(scopeA)
        sdk.readResults = [.failure(FakeFailure())]
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .unknown)
        XCTAssertEqual(viewModel.cards?.shielded, .unknown)
        XCTAssertNotEqual(viewModel.cards?.shielded, .amount(credits: 0))
    }

    func testUnknownAfterAnEarlierAvailableShowsNoOldAmount() async {
        await makeAvailable(scopeA, credits: 9_000_000)
        XCTAssertEqual(viewModel.cards?.shielded, .amount(credits: 9_000_000))
        sdk.readResults = [.failure(FakeFailure())]
        await store.syncPassFinished()
        XCTAssertEqual(store.state, .unknown)
        XCTAssertEqual(viewModel.cards?.shielded, .unknown)
    }

    // MARK: Status texts and titles

    func testStatusTextsAndTitles() {
        XCTAssertEqual(IdentityBalanceCardValue.syncing.statusText, "Syncing")
        XCTAssertEqual(IdentityBalanceCardValue.unknown.statusText, "Unknown")
        XCTAssertNil(IdentityBalanceCardValue.amount(credits: 0).statusText)
        XCTAssertEqual(IdentityBalanceCardsViewModel.creditsTitle, "Identity credits")
        XCTAssertEqual(IdentityBalanceCardsViewModel.shieldedTitle, "Identity Shielded")
    }

    // MARK: credits row (SCR-01: no new state; no value -> Unknown, never 0)

    func testCreditsWithoutAValueIsUnknownNotZero() async {
        await makeAvailable(scopeA, credits: 1_000)
        creditsReading = nil
        XCTAssertEqual(viewModel.cards?.credits, .unknown)
    }

    func testKnownZeroCreditsIsShownAsZero() async {
        await makeAvailable(scopeA, credits: 1_000)
        creditsReading = reading(scopeA, credits: 0)
        XCTAssertEqual(viewModel.cards?.credits, .amount(credits: 0))
    }

    private func snapshot(cached: UInt64?, network: UInt64?) -> DWCurrentUserIdentityInfo.Snapshot {
        DWCurrentUserIdentityInfo.Snapshot(
            balanceCredits: DWCurrentUserIdentityInfo.cachedBalanceCredits(cached), networkReadCredits: network,
            identityId: Data(repeating: 1, count: 32), identityIdHex: nil, username: nil, usernames: [],
            displayName: nil, avatarURL: nil, publicMessage: nil)
    }

    func testTheProductionReadShowsANetworkConfirmedZeroAsZero() {
        let read = IdentityBalanceCardsViewModel.credits(from: snapshot(cached: 0, network: 0))
        XCTAssertEqual(read?.credits, 0, "the network answered zero this session")
    }

    func testTheProductionReadIsUnknownForAnUnconfirmedZeroOrAnUncachedValueAndShowsACachedPositive() {
        XCTAssertNil(IdentityBalanceCardsViewModel.credits(from: snapshot(cached: 0, network: nil)))
        XCTAssertNil(IdentityBalanceCardsViewModel.credits(from: snapshot(cached: nil, network: 5)),
                     "a non-zero network answer the cache does not hold yet is not shown")
        XCTAssertEqual(IdentityBalanceCardsViewModel.credits(from: snapshot(cached: 9, network: 0))?.credits, 9,
                       "a cached positive balance wins")
    }

    // MARK: the session's network reads

    private func sessionRead(_ identityId: Data) -> UInt64? {
        DWCurrentUserIdentityInfo.shared.networkReadCredits(for: identityId)
    }

    func testANetworkZeroOverAStoredZeroIsRecordedForTheSession() {
        let info = DWCurrentUserIdentityInfo.shared
        let id = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        // IdentityBalanceRefresh.run does not publish an unchanged balance, so the record
        // must come from the read's answer itself.
        info.recordNetworkRead(.success(0), identityId: id)
        XCTAssertEqual(sessionRead(id), 0)
        info.recordNetworkRead(.failure(IdentityBalanceRefresh.Superseded()), identityId: id)
        XCTAssertEqual(sessionRead(id), 0, "a failed or dropped read keeps the last answer")
        info.recordNetworkRead(.success(5), identityId: id)
        XCTAssertEqual(sessionRead(id), 5)
    }

    func testAReadOfZeroOverAStoredZeroIsRecordedThroughTheReadPath() async {
        // The path `refreshBalanceFromNetwork` takes: `IdentityBalanceRefresh.run` publishes nothing for an
        // unchanged zero, so only the read's answer can mark it read.
        let info = DWCurrentUserIdentityInfo.shared
        let id = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let result = await info.readNetworkCredits(
            identityId: id, isCurrent: { true }, previousBalance: { 0 }, refresh: { 0 }, onFailure: { _ in })
        XCTAssertEqual(try? result.get(), 0)
        XCTAssertEqual(sessionRead(id), 0)
        XCTAssertEqual(snapshot(cached: 0, network: sessionRead(id)).shownCredits, 0, "More shows 0 DASH")
    }

    func testTheSnapshotsCreditsCarryThisSessionsNetworkRead() {
        // The credits the production snapshot is built with: a network-confirmed zero over a stored zero shows
        // 0 DASH, the same stored zero before any read shows Unknown.
        let info = DWCurrentUserIdentityInfo.shared
        let read = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        let unread = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        info.recordNetworkRead(.success(0), identityId: read)
        func shown(_ id: Data, stored: UInt64?, persisted: Int64) -> UInt64? {
            let credits = info.snapshotCredits(identityId: id, stored: stored, persisted: persisted)
            return DWCurrentUserIdentityInfo.Snapshot(
                balanceCredits: credits.balanceCredits, networkReadCredits: credits.networkReadCredits,
                identityId: id, identityIdHex: nil, username: nil, usernames: [],
                displayName: nil, avatarURL: nil, publicMessage: nil).shownCredits
        }
        XCTAssertEqual(shown(read, stored: 0, persisted: 0), 0, "More shows 0 DASH")
        XCTAssertNil(shown(unread, stored: 0, persisted: 0), "no read yet: Unknown")
        XCTAssertEqual(shown(unread, stored: nil, persisted: 7), 7, "the persisted balance when the SDK has none")
        XCTAssertEqual(shown(unread, stored: 5, persisted: 7), 5)
    }

    func testAChangedBalanceIsPublishedToTheApp() async {
        // `readNetworkCredits` publishes a changed balance: the registration-status notification the app's
        // identity readers listen to.
        let info = DWCurrentUserIdentityInfo.shared
        let id = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        // Only the posts made while this read runs count: other parts of the app post the same name.
        var posts = 0
        let observer = NotificationCenter.default.addObserver(
            forName: Notification.Name("DWDashPayRegistrationStatusUpdatedNotification"), object: nil, queue: nil
        ) { _ in posts += 1 }
        _ = await info.readNetworkCredits(
            identityId: id, isCurrent: { true }, previousBalance: { 5 }, refresh: { 0 }, onFailure: { _ in })
        NotificationCenter.default.removeObserver(observer)
        XCTAssertEqual(posts, 1)
    }

    func testABalanceRowShowsEveryDuff() {
        // 300 duffs is 0.000003 DASH: the design system's default of 5 decimals would show it as 0.
        guard case .balance(let dash, _, _, let digits) = IdentityBalanceCardsView.accessory(for: .amount(credits: 300_000))
        else { return XCTFail("an amount is a balance accessory") }
        XCTAssertEqual(dash, 300)
        XCTAssertEqual(digits, 8)
    }

    func testABalanceBelowOneDuffIsWrittenOutNotZero() {
        guard case .text(let text) = IdentityBalanceCardsView.accessory(for: .amount(credits: 999))
        else { return XCTFail("a part of a duff is written out at credit precision") }
        XCTAssertEqual(text, PlatformCreditsFormatter.dashString(999))
        XCTAssertNotEqual(text, PlatformCreditsFormatter.dashString(0))
    }

    func testABalanceWithAPartOfADuffKeepsIt() async {
        await makeAvailable(scopeA, credits: 1_234_567)
        creditsReading = reading(scopeA, credits: 999)
        XCTAssertEqual(viewModel.cards,
                       IdentityBalanceCardsState(credits: .amount(credits: 999), shielded: .amount(credits: 1_234_567)))
        guard case .text = IdentityBalanceCardsView.accessory(for: .amount(credits: 1_234_567))
        else { return XCTFail("1234.567 duffs is not drawn as 1234 duffs") }
    }

    // MARK: Autohide Balance

    func testAutohideHidesBothAmounts() async {
        await makeAvailable(scopeA, credits: 635_860_000)
        creditsReading = reading(scopeA, credits: 2_934_567_000)
        balanceHidden = true
        XCTAssertEqual(viewModel.cards, IdentityBalanceCardsState(credits: .hidden, shielded: .hidden))
        guard case .text(let text) = IdentityBalanceCardsView.accessory(for: .hidden)
        else { return XCTFail("a hidden amount is text") }
        XCTAssertFalse(text.contains(where: \.isNumber))
    }

    func testAutohideKeepsStatusesThatHoldNoAmount() {
        store.setScope(scopeA)
        creditsReading = nil
        balanceHidden = true
        XCTAssertEqual(viewModel.cards, IdentityBalanceCardsState(credits: .unknown, shielded: .syncing))
    }

    func testTurningAutohideOffShowsTheAmountsAgain() async {
        await makeAvailable(scopeA, credits: 7_000_000)
        creditsReading = reading(scopeA, credits: 8_000_000)
        balanceHidden = true
        XCTAssertEqual(viewModel.cards, IdentityBalanceCardsState(credits: .hidden, shielded: .hidden))
        balanceHidden = false
        XCTAssertEqual(viewModel.cards,
                       IdentityBalanceCardsState(credits: .amount(credits: 8_000_000), shielded: .amount(credits: 7_000_000)))
    }

    func testChangingTheSettingElsewhereRedrawsTheCardsOnce() async {
        var redraws = 0
        let cancellable = viewModel.objectWillChange.sink { _ in redraws += 1 }
        balanceHidden = true
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: nil)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: nil)
        for _ in 0 ..< 20 { await Task.yield() }
        try? await Task.sleep(nanoseconds: 50_000_000)
        cancellable.cancel()
        XCTAssertEqual(redraws, 1, "another default changing redraws nothing; the setting changing redraws once")
    }

    func testAConcealedRowHasItsOwnVoiceOverValue() {
        XCTAssertEqual(IdentityBalanceCardsView.hiddenAccessibilityValue, "Balance hidden")
        XCTAssertFalse(IdentityBalanceCardsView.hiddenAccessibilityValue.contains("*"))
    }

    func testReturningToTheForegroundRedrawsTheCards() {
        var redraws = 0
        let cancellable = viewModel.objectWillChange.sink { _ in redraws += 1 }
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        cancellable.cancel()
        XCTAssertEqual(redraws, 1)
    }

    func testTheFirstReadOfAnUnchangedBalanceIsPostedOnce() async {
        // An open More shows Unknown over a stored zero until a read: the first answer changes what it shows,
        // even when the balance itself did not change. A second identical answer changes nothing.
        let info = DWCurrentUserIdentityInfo.shared
        let id = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        var posts = 0
        let observer = NotificationCenter.default.addObserver(
            forName: Notification.Name("DWDashPayRegistrationStatusUpdatedNotification"), object: nil, queue: nil
        ) { _ in posts += 1 }
        _ = await info.readNetworkCredits(
            identityId: id, isCurrent: { true }, previousBalance: { 0 }, refresh: { 0 }, onFailure: { _ in })
        XCTAssertEqual(posts, 1, "the first answer is posted")
        _ = await info.readNetworkCredits(
            identityId: id, isCurrent: { true }, previousBalance: { 0 }, refresh: { 0 }, onFailure: { _ in })
        NotificationCenter.default.removeObserver(observer)
        XCTAssertEqual(posts, 1, "an identical answer is not posted again")
    }

    func testADroppedReadRecordsNothing() async {
        let info = DWCurrentUserIdentityInfo.shared
        let id = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        _ = await info.readNetworkCredits(
            identityId: id, isCurrent: { false }, previousBalance: { 0 }, refresh: { 0 }, onFailure: { _ in })
        XCTAssertNil(sessionRead(id))
    }

    func testAWipeDropsTheSessionsNetworkReads() {
        let info = DWCurrentUserIdentityInfo.shared
        let id = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        info.recordNetworkRead(.success(0), identityId: id)
        info.resetForWalletRemoval()
        XCTAssertNil(sessionRead(id))
    }

    func testAWalletSwitchDropsTheSessionsNetworkReads() {
        let info = DWCurrentUserIdentityInfo.shared
        let id = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
        info.recordNetworkRead(.success(0), identityId: id)
        NotificationCenter.default.post(name: SwiftDashSDKWalletState.activeWalletDidChangeNotification, object: nil)
        XCTAssertNil(sessionRead(id))
    }

    // MARK: AC-05

    func testSwitchingTheMainIdentityShowsOnlyTheNewIdentitysValues() async {
        await makeAvailable(scopeA, credits: 7_000_000)
        creditsReading = reading(scopeA, credits: 8_000_000)
        XCTAssertEqual(viewModel.cards,
                       IdentityBalanceCardsState(credits: .amount(credits: 8_000_000), shielded: .amount(credits: 7_000_000)))

        store.setScope(scopeB)
        // The credits read still answers for the previous identity: not shown for the new one.
        XCTAssertEqual(viewModel.cards, IdentityBalanceCardsState(credits: .unknown, shielded: .syncing))

        creditsReading = reading(scopeB, credits: 4_000_000)
        XCTAssertEqual(viewModel.cards, IdentityBalanceCardsState(credits: .amount(credits: 4_000_000), shielded: .syncing))

        sdk.readResults = [.success(.scannedThisSession(1_000_000))]
        await store.syncPassFinished()
        XCTAssertEqual(viewModel.cards,
                       IdentityBalanceCardsState(credits: .amount(credits: 4_000_000), shielded: .amount(credits: 1_000_000)))
    }
}
