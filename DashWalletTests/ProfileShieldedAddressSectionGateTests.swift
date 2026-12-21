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
        XCTAssertFalse(SDKIdentityProfileSheet.showsShieldedAddressSection(
            hasIdentity: false, candidates: nil, state: .unresolved))
        XCTAssertFalse(SDKIdentityProfileSheet.showsShieldedAddressSection(
            hasIdentity: false, candidates: [], state: .unresolved))
    }

    func testAMainIdentityARegistrationIsStillCreatingShowsNoSection() {
        XCTAssertFalse(SDKIdentityProfileSheet.showsShieldedAddressSection(
            hasIdentity: true, candidates: [candidate(registered: false, main: true)], state: .unresolved))
    }

    func testIdentitiesNoneOfWhichIsMainShowNoSection() {
        XCTAssertFalse(SDKIdentityProfileSheet.showsShieldedAddressSection(
            hasIdentity: true, candidates: [candidate(main: false), candidate(main: false)], state: .unresolved))
    }

    func testARegisteredMainIdentityShowsTheSection() {
        XCTAssertTrue(SDKIdentityProfileSheet.showsShieldedAddressSection(
            hasIdentity: true, candidates: [candidate(main: false), candidate(main: true)], state: .unresolved))
    }
}
