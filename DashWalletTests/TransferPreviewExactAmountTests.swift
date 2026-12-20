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
}

@MainActor
private final class ExactPreviewSDK: IdentityShieldedSDKCalling {
    func prepare(scope: IdentityShieldedScope) async throws {}
    func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading { .noHistory }
    func isTransientReadError(_ error: Error) -> Bool { false }
    func mayBeLastingFailure(_ error: Error) -> Bool { false }
}
