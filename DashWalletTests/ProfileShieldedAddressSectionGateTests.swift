@testable import dashpay
import XCTest

/// Without an active identity no shielded-address section is shown (AC-10).
@MainActor
final class ProfileShieldedAddressSectionGateTests: XCTestCase {
    private func candidate(registered: Bool = true, main: Bool) -> IdentityShieldedIdentityCandidate {
        IdentityShieldedIdentityCandidate(identityId: Data(repeating: 1, count: 32), identityIndex: 0,
                                          isRegistered: registered, isMain: main)
    }

    func testNoWalletOrNoIdentityShowsNoSection() {
        XCTAssertFalse(SDKIdentityProfileSheet.showsShieldedAddressSection(candidates: nil))
        XCTAssertFalse(SDKIdentityProfileSheet.showsShieldedAddressSection(candidates: []))
    }

    func testAMainIdentityARegistrationIsStillCreatingShowsNoSection() {
        XCTAssertFalse(SDKIdentityProfileSheet.showsShieldedAddressSection(
            candidates: [candidate(registered: false, main: true)]))
    }

    func testIdentitiesNoneOfWhichIsMainShowNoSection() {
        XCTAssertFalse(SDKIdentityProfileSheet.showsShieldedAddressSection(
            candidates: [candidate(main: false), candidate(main: false)]))
    }

    func testARegisteredMainIdentityShowsTheSection() {
        XCTAssertTrue(SDKIdentityProfileSheet.showsShieldedAddressSection(
            candidates: [candidate(main: false), candidate(main: true)]))
    }
}
