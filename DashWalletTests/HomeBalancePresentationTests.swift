import XCTest
@testable import dashpay

final class HomeBalancePresentationTests: XCTestCase {
    func testAllUnknownBalancesHaveNoTotal() {
        for showsPlatform in [false, true] {
            let balance = HomeBalancePresentation(transparentDuffs: nil, platformState: .unavailable, shieldedCredits: nil, showsPlatformBalance: showsPlatform)
            XCTAssertNil(balance.transparentDuffs)
            XCTAssertNil(balance.totalDuffs)
            XCTAssertTrue(balance.isPartial)
        }
    }

    func testUnknownTransparentKeepsKnownRowsButHasNoTotal() {
        let balance = HomeBalancePresentation(transparentDuffs: nil, platformState: .available(20_000), shieldedCredits: 30_000, showsPlatformBalance: true)
        XCTAssertNil(balance.transparentDuffs)
        XCTAssertEqual(balance.platformDuffs, 20)
        XCTAssertEqual(balance.shieldedDuffs, 30)
        XCTAssertNil(balance.totalDuffs)
        XCTAssertTrue(balance.isPartial)
    }

    func testKnownZeroComponentsCannotProvideTotalBeforeTransparentRead() {
        let restoredComponents: [(PlatformBalanceState, UInt64?)] = [
            (.available(0), nil),
            (.unavailable, 0),
            (.available(0), 0),
        ]
        for showsPlatform in [false, true] {
            for (platform, shielded) in restoredComponents {
                let balance = HomeBalancePresentation(transparentDuffs: nil, platformState: platform, shieldedCredits: shielded, showsPlatformBalance: showsPlatform)
                XCTAssertNil(balance.totalDuffs)
                XCTAssertTrue(balance.isPartial)
            }
        }
    }

    func testClearedTransparentHidesTotalUntilReseedWithRetainedComponents() {
        for showsPlatform in [false, true] {
            for credits: UInt64 in [0, 20_000] {
                func presentation(_ transparent: UInt64?) -> HomeBalancePresentation {
                    HomeBalancePresentation(transparentDuffs: transparent, platformState: .available(credits), shieldedCredits: credits, showsPlatformBalance: showsPlatform)
                }
                let retainedDuffs = (credits / 1_000) * (showsPlatform ? 2 : 1)
                // A cached Platform/shielded read can arrive before Core at launch.
                XCTAssertNil(presentation(nil).totalDuffs)
                XCTAssertEqual(presentation(9_000).totalDuffs, 9_000 + retainedDuffs)
                // A runtime restart clears Core while retaining other amounts.
                let cleared = presentation(nil)
                XCTAssertNil(cleared.totalDuffs)
                XCTAssertEqual(cleared.platformDuffs, credits / 1_000)
                XCTAssertEqual(cleared.shieldedDuffs, credits / 1_000)
                XCTAssertEqual(presentation(4_000).totalDuffs, 4_000 + retainedDuffs)
                XCTAssertEqual(presentation(0).totalDuffs, retainedDuffs)
            }
        }
    }

    func testRestoredTransparentZeroIsKnown() {
        let balance = HomeBalancePresentation(transparentDuffs: 0, platformState: .available(0), shieldedCredits: 0, showsPlatformBalance: true)
        XCTAssertEqual(balance.transparentDuffs, 0)
        XCTAssertEqual(balance.totalDuffs, 0)
        XCTAssertFalse(balance.isPartial)
    }

    func testTransparentAloneCanProvideAKnownZero() {
        let balance = HomeBalancePresentation(transparentDuffs: 0, platformState: .unavailable, shieldedCredits: nil, showsPlatformBalance: false)
        XCTAssertEqual(balance.totalDuffs, 0)
        XCTAssertTrue(balance.isPartial)
    }

    func testUnknownTransparentInSimpleModeKeepsShieldedRowButHasNoTotal() {
        let balance = HomeBalancePresentation(transparentDuffs: nil, platformState: .available(20_000), shieldedCredits: 30_000, showsPlatformBalance: false)
        XCTAssertEqual(balance.shieldedDuffs, 30)
        XCTAssertNil(balance.totalDuffs)
        XCTAssertTrue(balance.isPartial)
    }

    func testHiddenPlatformCannotSupplyAnOtherwiseUnknownTotal() {
        let balance = HomeBalancePresentation(transparentDuffs: nil, platformState: .available(20_000), shieldedCredits: nil, showsPlatformBalance: false)
        XCTAssertNil(balance.totalDuffs)
        XCTAssertTrue(balance.isPartial)
    }

    func testRestoredPlatformIsIncludedWithoutRuntimeReadiness() {
        let balance = HomeBalancePresentation(transparentDuffs: 10, platformState: .available(20_000), shieldedCredits: 30_000, showsPlatformBalance: true)
        XCTAssertEqual(balance.platformDuffs, 20)
        XCTAssertEqual(balance.totalDuffs, 60)
        XCTAssertFalse(balance.isPartial)
    }

    func testUnknownPlatformKeepsRowAndKnownComponents() {
        let balance = HomeBalancePresentation(transparentDuffs: 10, platformState: .unavailable, shieldedCredits: 30_000, showsPlatformBalance: true)
        XCTAssertNil(balance.platformDuffs)
        XCTAssertEqual(balance.totalDuffs, 40)
        XCTAssertTrue(balance.isPartial)
    }

    func testAdvancedTotalIsPartialBeforeBothLocalReads() {
        let balance = HomeBalancePresentation(transparentDuffs: 10, platformState: .unavailable, shieldedCredits: nil, showsPlatformBalance: true)
        XCTAssertEqual(balance.totalDuffs, 10)
        XCTAssertTrue(balance.isPartial)
    }

    func testSimpleModeKeepsKnownCoreWhileShieldedIsUnavailable() {
        let balance = HomeBalancePresentation(transparentDuffs: 10, platformState: .available(20_000), shieldedCredits: nil, showsPlatformBalance: false)
        XCTAssertEqual(balance.totalDuffs, 10)
        XCTAssertNil(balance.shieldedDuffs)
        XCTAssertTrue(balance.isPartial)
    }

    func testKnownZeroIsComplete() {
        let balance = HomeBalancePresentation(transparentDuffs: 10, platformState: .available(0), shieldedCredits: 0, showsPlatformBalance: true)
        XCTAssertEqual(balance.platformDuffs, 0)
        XCTAssertEqual(balance.totalDuffs, 10)
        XCTAssertFalse(balance.isPartial)
    }

    func testSimpleModeExcludesPlatformAndItsAvailability() {
        for state in [PlatformBalanceState.unavailable, .available(20_000)] {
            let balance = HomeBalancePresentation(transparentDuffs: 10, platformState: state, shieldedCredits: 30_000, showsPlatformBalance: false)
            XCTAssertEqual(balance.totalDuffs, 40)
            XCTAssertFalse(balance.isPartial)
        }
    }

    func testUnknownShieldedKeepsKnownPlatform() {
        let balance = HomeBalancePresentation(transparentDuffs: 10, platformState: .available(20_000), shieldedCredits: nil, showsPlatformBalance: true)
        XCTAssertEqual(balance.totalDuffs, 30)
        XCTAssertTrue(balance.isPartial)
    }

    // MARK: - Identity Shielded in the total

    private func withIdentityShielded(
        _ state: IdentityShieldedState, transparent: UInt64? = 10, showsPlatform: Bool = true
    ) -> HomeBalancePresentation {
        HomeBalancePresentation(
            transparentDuffs: transparent, platformState: .available(20_000), shieldedCredits: 30_000,
            showsPlatformBalance: showsPlatform, identityShielded: state)
    }

    func testIdentityShieldedBalanceCountsInTheTotalInBothModes() {
        XCTAssertEqual(withIdentityShielded(.available(5_000)).totalDuffs, 10 + 20 + 30 + 5)
        XCTAssertEqual(withIdentityShielded(.available(5_000), showsPlatform: false).totalDuffs, 10 + 30 + 5)
        XCTAssertFalse(withIdentityShielded(.available(5_000)).isPartial)
    }

    func testHeldIdentityShieldedCountsItsExpectedBalance() {
        XCTAssertEqual(withIdentityShielded(.held(expected: 7_000)).totalDuffs, 10 + 20 + 30 + 7)
        XCTAssertFalse(withIdentityShielded(.held(expected: 7_000)).isPartial)
    }

    func testWithoutAnIdentityTheTotalIsUnchanged() {
        XCTAssertEqual(withIdentityShielded(.noIdentity).totalDuffs, 10 + 20 + 30)
        XCTAssertFalse(withIdentityShielded(.noIdentity).isPartial)
    }

    func testUnreadIdentityShieldedMakesTheTotalPartial() {
        for state in [IdentityShieldedState.unresolved, .syncing, .unknown] {
            XCTAssertEqual(withIdentityShielded(state).totalDuffs, 10 + 20 + 30)
            XCTAssertTrue(withIdentityShielded(state).isPartial)
        }
    }

    func testIdentityShieldedCannotSupplyATotalBeforeTheTransparentRead() {
        XCTAssertNil(withIdentityShielded(.available(5_000), transparent: nil).totalDuffs)
    }

    // AC-17 over the total: a total that adds a held balance says Syncing, under its expected amount or with none.

    func testHeldIdentityShieldedMarksTheTotalSyncing() {
        let balance = withIdentityShielded(.held(expected: 7_000))
        XCTAssertEqual(balance.totalDuffs, 10 + 20 + 30 + 7)
        XCTAssertTrue(balance.isTotalSyncing)
    }

    func testIdentityShieldedHeldWithoutAnExpectedBalanceHasNoTotal() {
        let balance = withIdentityShielded(.held(expected: nil))
        XCTAssertNil(balance.totalDuffs)
        XCTAssertTrue(balance.isTotalSyncing)
    }

    func testUnheldIdentityShieldedLeavesTheTotalNotSyncing() {
        for state in [IdentityShieldedState.unresolved, .noIdentity, .syncing, .unknown, .available(5_000)] {
            XCTAssertFalse(withIdentityShielded(state).isTotalSyncing, "\(state)")
        }
    }

    func testUnresolvedIdentityMakesTheTotalPartial() {
        // The wallet may have an identity whose balance is not known: the total says Known balance.
        let balance = withIdentityShielded(.unresolved)
        XCTAssertEqual(balance.totalDuffs, 60)
        XCTAssertTrue(balance.isPartial)
        XCTAssertFalse(balance.isTotalSyncing)
    }

    func testHeldShieldedWithAnExpectedBalanceMarksTheTotalSyncing() {
        let balance = HomeBalancePresentation(
            transparentDuffs: 10, platformState: .available(20_000), shieldedCredits: 30_000,
            showsPlatformBalance: true, isShieldedHeld: true, shieldedExpectedCredits: 40_000)
        XCTAssertEqual(balance.totalDuffs, 10 + 20 + 40)
        XCTAssertTrue(balance.isTotalSyncing)
    }

    func testShieldedHoldReadLeavesIdentityShieldedToItsStore() {
        let identityAccount = IdentityShieldedAccountStore.accountBase + 2
        let since = Date(timeIntervalSince1970: 0)
        for holds in [
            ShieldedHoldState(held: [0: ShieldedBalanceHold(reason: .pending, since: since)], shieldedReconciling: false),
            ShieldedHoldState(held: [:], shieldedReconciling: true),
            ShieldedHoldState(
                held: [identityAccount: ShieldedBalanceHold(reason: .pending, since: since)], shieldedReconciling: false),
        ] {
            let balance = HomeBalancePresentation(
                transparentDuffs: 10, platformState: .available(20_000), shieldedCredits: 30_000,
                showsPlatformBalance: true, holds: holds, identityShielded: .available(5_000))
            XCTAssertEqual(balance.isShieldedHeld, holds.isHeld(0))
            if !holds.isHeld(0) { XCTAssertEqual(balance.totalDuffs, 65) }
            XCTAssertEqual(balance.isTotalSyncing, holds.isHeld(0))
        }
    }

    func testHeldTotalThatLeavesOutAnUnreadBalanceIsBothSyncingAndPartial() {
        let balance = HomeBalancePresentation(
            transparentDuffs: 10, platformState: .unavailable, shieldedCredits: 30_000,
            showsPlatformBalance: true, isShieldedHeld: true, shieldedExpectedCredits: 40_000,
            identityShielded: .syncing)
        XCTAssertEqual(balance.totalDuffs, 50)
        XCTAssertTrue(balance.isTotalSyncing)
        XCTAssertTrue(balance.isPartial)
    }

    func testDefaultIsNoIdentity() {
        let balance = HomeBalancePresentation(
            transparentDuffs: 10, platformState: .available(20_000), shieldedCredits: 30_000,
            showsPlatformBalance: true)
        XCTAssertEqual(balance.identityShielded, .noIdentity)
    }

    /// Home reads Shielded's held state and expected balance from the one hold read.
    func testHomeTakesShieldedsHeldStateAndFigureFromTheHoldRead() {
        let since = Date(timeIntervalSince1970: 1)
        let held = ShieldedHoldState(
            held: [0: ShieldedBalanceHold(reason: .awaitingScan, since: since, missingCredits: 300_000)],
            shieldedReconciling: false)
        let balance = HomeBalancePresentation(
            transparentDuffs: 10, platformState: .unavailable, shieldedCredits: 700_000, showsPlatformBalance: false,
            holds: held)
        XCTAssertTrue(balance.isShieldedHeld)
        XCTAssertEqual(balance.shieldedRowDuffs, 1_000)
        XCTAssertEqual(balance.totalDuffs, 1_010)
        let notHeld = HomeBalancePresentation(
            transparentDuffs: 10, platformState: .unavailable, shieldedCredits: 700_000, showsPlatformBalance: false,
            holds: .none)
        XCTAssertFalse(notHeld.isShieldedHeld)
        XCTAssertEqual(notHeld.shieldedRowDuffs, 700)
    }

    /// Home's row and total and Sync info show no amount for a held Shielded while develop's transient zero keeps
    /// the read from before the transfer.
    func testATransientZeroShowsAHeldShieldedWithNoAmount() {
        let held = ShieldedHoldState(
            held: [0: ShieldedBalanceHold(
                reason: .awaitingScan, since: Date(timeIntervalSince1970: 1), missingCredits: 300_000)],
            shieldedReconciling: true)
        let balance = HomeBalancePresentation(
            transparentDuffs: 10, platformState: .unavailable, shieldedCredits: 1_000_000, showsPlatformBalance: false,
            holds: held)
        XCTAssertTrue(balance.isShieldedHeld)
        XCTAssertNil(balance.shieldedRowDuffs)
        XCTAssertEqual(ShieldedSyncInfoScreen.balanceText(credits: 1_000_000, holds: held), "Syncing")
    }
}
