//
//  TransferPreviewExactAmountTests.swift
//  DashWalletTests
//
//  «~» marks an estimated amount only (identity-shielded T83, AC-06, finding E6): the Shielded ↔ Identity Shielded
//  pair moves exactly the planned amount, so its «You will transfer» line has no «~»; every other route keeps it.
//

@testable import dashpay
import XCTest

@MainActor
final class TransferPreviewExactAmountTests: XCTestCase {
    func testAnExactAmountHasNoTildeAndAnEstimateKeepsIt() {
        XCTAssertEqual(TransferPreview.amountText("0.0125", isExact: true), "0.0125")
        XCTAssertEqual(TransferPreview.amountText("0.0125", isExact: false), "~ 0.0125")
    }

    func testThePairIsExactAndAnotherRouteIsAnEstimate() {
        let store = IdentityShieldedAccountStore(sdk: ExactPreviewSDK())
        store.setScope(IdentityShieldedScope(
            walletId: Data(repeating: 7, count: 32), network: "testnet", identityId: Data(repeating: 1, count: 32),
            identityIndex: 0, managerInstance: ObjectIdentifier(store)))
        let pair = InternalTransferViewModel.makeForPreview(identityShieldedStore: store)
        pair.selectStandaloneDestination(.identityShielded)
        XCTAssertTrue(pair.isTransferPreviewExact)

        let route = InternalTransferViewModel.makeForPreview(source: .core, target: .platform)
        XCTAssertFalse(route.isTransferPreviewExact)
    }

    // Every balance-route preflight (withdrawal, shield) runs only while its route is shown: the pair replaces it.
    func testThePairStopsTheBalanceRoutesPreflights() {
        let store = IdentityShieldedAccountStore(sdk: ExactPreviewSDK())
        store.setScope(IdentityShieldedScope(
            walletId: Data(repeating: 7, count: 32), network: "testnet", identityId: Data(repeating: 1, count: 32),
            identityIndex: 0, managerInstance: ObjectIdentifier(store)))
        let model = InternalTransferViewModel.makeForPreview(identityShieldedStore: store)
        XCTAssertTrue(model.isBalanceRouteShown)
        model.selectStandaloneDestination(.identityShielded)
        XCTAssertFalse(model.isBalanceRouteShown, "route names the pair to return to, not the one on screen")
        XCTAssertEqual(model.withdrawalMaxProbe, .idle)
    }

    // The identity destination replaces the balance route as the pair does: leaving the pair for it leaves the route
    // off screen and no route preflight has run.
    func testLeavingThePairForTheIdentityLeavesTheBalanceRouteOffScreen() {
        let store = IdentityShieldedAccountStore(sdk: ExactPreviewSDK())
        store.setScope(IdentityShieldedScope(
            walletId: Data(repeating: 7, count: 32), network: "testnet", identityId: Data(repeating: 1, count: 32),
            identityIndex: 0, managerInstance: ObjectIdentifier(store)))
        let model = InternalTransferViewModel.makeForPreview(identityShieldedStore: store)
        model.selectStandaloneDestination(.identityShielded)
        model.selectStandaloneDestination(.identity)
        XCTAssertFalse(model.isBalanceRouteShown, "the identity destination replaces the route too")
        XCTAssertEqual(model.withdrawalMaxProbe, .idle)
    }

    // A fiat amount converts to a part of a duff: the exact preview shows the whole duffs sent, never rounded up.
    func testThePairsPreviewShowsTheWholeDuffsItSends() throws {
        let typed = try XCTUnwrap(Decimal(string: "0.000000019", locale: Locale(identifier: "en_US")))
        let expected = (Decimal(1) / Decimal(100_000_000)).formattedDashAmountWithoutCurrencySymbol
        XCTAssertEqual(InternalTransferViewModel.pairPreviewText(planCredits: nil, typed: typed), expected)
        XCTAssertNotEqual(typed.formattedDashAmountWithoutCurrencySymbol, expected, "the old preview rounded up")
    }

    func testThePairsPreviewShowsTheFittedPlansAmount() {
        XCTAssertEqual(
            InternalTransferViewModel.pairPreviewText(planCredits: 1_250_000_000, typed: Decimal(string: "0.0125")!),
            PlatformCreditsFormatter.numberString(1_250_000_000))
    }

    // thepastaclaw B1: a sweep's plan with a part of a duff is previewed as the credits it moves, not cut to duffs.
    func testThePairsPreviewShowsAPlanWithAPartOfADuffExactly() {
        let separator = Locale.current.decimalSeparator ?? "."
        XCTAssertEqual(
            InternalTransferViewModel.pairPreviewText(planCredits: 2_000_000_600, typed: Decimal(string: "0.02")!),
            "0\(separator)020000006")
    }
}

@MainActor
private final class ExactPreviewSDK: IdentityShieldedSDKCalling {
    func prepare(scope: IdentityShieldedScope) async throws {}
    func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading { .noHistory }
    func isTransientReadError(_ error: Error) -> Bool { false }
    func mayBeLastingFailure(_ error: Error) -> Bool { false }
}
