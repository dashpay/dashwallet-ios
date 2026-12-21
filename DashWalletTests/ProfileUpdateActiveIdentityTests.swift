@testable import dashpay
import XCTest

/// One rule decides the active identity — registered and main — and the Identity Shielded scope, Edit Profile's
/// save and the section's gate all use it (AC-10, AC-11, OD-39).
@MainActor
final class ProfileUpdateActiveIdentityTests: XCTestCase {
    typealias FakeWriter = ProfileUpdateCoordinatorGateTests.FakeWriter
    typealias FakeAuthorizer = ProfileShieldedAddressStoreTests.FakeAuthorizer

    private let first = Data(repeating: 1, count: 32)
    private let second = Data(repeating: 2, count: 32)

    /// The candidates as `DWCurrentUserIdentityInfo` builds them for the wallet's identities.
    private func candidates(_ identities: [(id: Data, index: UInt32)], mainPick: Data?,
                            creatingIdentityIndex: UInt32? = nil) -> [IdentityShieldedIdentityCandidate] {
        let mainId = DWCurrentUserIdentityInfo.resolveMainIdentityId(
            identities: identities.map { ($0.id, $0.index) }, mainPick: mainPick, pinnedIndex: 0)
        return DWCurrentUserIdentityInfo.identityShieldedCandidates(
            identities: identities, mainId: mainId, creatingIdentityIndex: creatingIdentityIndex)
    }

    private func active(_ candidates: [IdentityShieldedIdentityCandidate]) -> Data? {
        IdentityShieldedIdentityCandidate.active(in: candidates)?.identityId
    }

    // MARK: - The rule

    func testAMainIdentityAboveIndexZeroIsTheActiveOne() {
        XCTAssertEqual(active(candidates([(first, 0), (second, 1)], mainPick: second)), second)
    }

    func testASingleIdentityAtIndexZeroIsTheActiveOne() {
        XCTAssertEqual(active(candidates([(first, 0)], mainPick: nil)), first)
    }

    func testWithoutAMainPickTheExistingFallbackToIndexZeroHolds() {
        XCTAssertEqual(active(candidates([(second, 1), (first, 0)], mainPick: nil)), first)
    }

    func testAnIdentityARegistrationIsStillCreatingIsNotActive() {
        XCTAssertNil(active(candidates([(first, 0)], mainPick: first, creatingIdentityIndex: 0)))
    }

    func testNoIdentityHasNoActiveOne() {
        XCTAssertNil(active([]))
    }

    // MARK: - Every consumer uses it

    func testTheScopeEditProfileAndTheSectionGateAgreeOnEveryWallet() {
        let walletId = Data(repeating: 7, count: 32)
        let manager = ObjectIdentifier(NSObject.self)
        let wallets: [[IdentityShieldedIdentityCandidate]] = [
            [],
            candidates([(first, 0)], mainPick: nil),
            candidates([(first, 0), (second, 1)], mainPick: second),
            candidates([(first, 0)], mainPick: first, creatingIdentityIndex: 0),
            [IdentityShieldedIdentityCandidate(identityId: first, identityIndex: 0, isRegistered: true, isMain: false)],
        ]
        for wallet in wallets {
            let scope = IdentityShieldedScopeResolver.scope(walletId: walletId, network: "1", candidates: wallet,
                                                            managerInstance: manager)
            XCTAssertEqual(scope?.identityId, active(wallet))
            XCTAssertEqual(SDKIdentityProfileSheet.showsShieldedAddressSection(candidates: wallet),
                           active(wallet) != nil)
        }
        XCTAssertFalse(SDKIdentityProfileSheet.showsShieldedAddressSection(candidates: nil))
    }

    func testEditProfileSavesTheActiveIdentityAboveIndexZero() async throws {
        let fake = FakeWriter()
        let wallet = candidates([(first, 0), (second, 1)], mainPick: second)
        let coordinator = DWProfileUpdateCoordinator(writer: fake, didWrite: {}, authorizer: FakeAuthorizer(),
                                                     host: { ProfileWriteHost(walletId: self.first, network: "1",
                                                                              candidates: wallet) })
        try await coordinator.updateProfile(displayName: "Alice", publicMessage: nil, avatarUrl: nil, avatarBytes: nil)
        XCTAssertEqual(fake.writes.map(\.identityId), [second])
        XCTAssertEqual(fake.writes.first?.update.shieldedAddress, .keep)
    }

    func testEditProfileWithoutAnActiveIdentitySavesNothing() async {
        let fake = FakeWriter()
        let wallet = candidates([(first, 0)], mainPick: first, creatingIdentityIndex: 0)
        let coordinator = DWProfileUpdateCoordinator(writer: fake, didWrite: {}, authorizer: FakeAuthorizer(),
                                                     host: { ProfileWriteHost(walletId: self.first, network: "1",
                                                                              candidates: wallet) })
        do {
            try await coordinator.updateProfile(displayName: "Alice", publicMessage: nil, avatarUrl: nil,
                                                avatarBytes: nil)
            XCTFail("a profile was saved without an active identity")
        } catch DWProfileUpdateCoordinator.CoordinatorError.noIdentity {}
        catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertTrue(fake.writes.isEmpty)
    }
}
