@testable import dashpay
import XCTest

/// The sync coordinator owns the profile shielded-address store and sets its scope on the line that sets
/// Identity Shielded's (AC-12, AC-13, AC-14).
@MainActor
final class ProfileShieldedAddressStoreWiringTests: XCTestCase {
    typealias FakeReader = ProfileShieldedAddressStoreTests.FakeReader
    typealias RecordingWriter = ProfileShieldedAddressStoreTests.RecordingWriter

    @MainActor
    private final class NoSDK: IdentityShieldedSDKCalling {
        func prepare(scope: IdentityShieldedScope) async throws {}
        func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading { .noHistory }
        func isTransientReadError(_ error: Error) -> Bool { false }
        func mayBeLastingFailure(_ error: Error) -> Bool { false }
    }

    private final class Manager {}

    private let managerA = Manager()
    private let managerB = Manager()
    private let walletId = Data(repeating: 7, count: 32)
    private let writer = RecordingWriter()
    private lazy var store = ProfileShieldedAddressStore(reader: FakeReader(), writer: writer)
    private lazy var coordinator = PlatformAddressSyncCoordinator(
        identityShieldedStore: IdentityShieldedAccountStore(sdk: NoSDK()), identityShieldedScopeInputs: { _ in nil },
        localIdentityCandidates: { _ in nil }, profileShieldedAddressStore: store)

    private func candidate(_ identity: UInt8, index: UInt32, main: Bool) -> IdentityShieldedIdentityCandidate {
        IdentityShieldedIdentityCandidate(identityId: Data(repeating: identity, count: 32), identityIndex: index,
                                          isRegistered: true, isMain: main)
    }

    private func setScope(identity: UInt8 = 1, network: String = "1", manager: Manager? = nil) {
        coordinator.updateIdentityShieldedScope(
            walletId: walletId, network: network,
            candidates: [candidate(1, index: 0, main: identity == 1), candidate(2, index: 1, main: identity == 2)],
            managerInstance: ObjectIdentifier(manager ?? managerA))
    }

    func testTheCoordinatorOwnsTheStoreItWasGiven() {
        XCTAssertIdentical(coordinator.profileShieldedAddress, store)
    }

    func testTheScopeReachesTheStore() throws {
        setScope()
        let scope = try XCTUnwrap(coordinator.identityShielded.scope)
        XCTAssertEqual(store.scope, scope)
    }

    func testSetAsMainIdentityDropsTheOldIdentitysWriteInFlight() throws {
        setScope(identity: 1)
        let first = try XCTUnwrap(store.scope)
        XCTAssertTrue(store.beginWriting(scope: first))
        setScope(identity: 2)
        XCTAssertEqual(store.scope?.identityId, Data(repeating: 2, count: 32))
        XCTAssertEqual(store.state, .idle)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testANetworkSwitchDropsTheWrite() throws {
        setScope(network: "1")
        XCTAssertTrue(store.beginWriting(scope: try XCTUnwrap(store.scope)))
        setScope(network: "0")
        XCTAssertEqual(store.state, .idle)
    }

    func testARuntimeResetOffersNoScopeAndKeepsTheWrite() throws {
        setScope()
        let a = try XCTUnwrap(store.scope)
        XCTAssertTrue(store.beginWriting(scope: a))
        coordinator.resetIdentityShieldedScopeForWipe()
        XCTAssertNil(store.scope)
        XCTAssertEqual(store.state(for: a), .writing)
        // The same wallet, network and identity coming back shows the write in flight again.
        setScope()
        XCTAssertEqual(store.state(for: try XCTUnwrap(store.scope)), .writing)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testLosingTheScopeInputsOffersNoScopeAndKeepsTheWrite() throws {
        setScope()
        let a = try XCTUnwrap(store.scope)
        XCTAssertTrue(store.beginWriting(scope: a))
        coordinator.refreshIdentityShieldedScope(trigger: "test")
        XCTAssertNil(coordinator.identityShielded.scope)
        XCTAssertNil(store.scope)
        XCTAssertEqual(store.state(for: a), .writing)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testANetworkSwitchEndsTheSessionEvenIfTheSameScopeComesBack() throws {
        setScope()
        XCTAssertTrue(store.beginWriting(scope: try XCTUnwrap(store.scope)))
        coordinator.prepareForNetworkSwitch()
        setScope()
        XCTAssertEqual(store.state, .idle)
        XCTAssertTrue(writer.writes.isEmpty)
    }

    func testAReplacedManagerKeepsTheWrite() throws {
        setScope(manager: managerA)
        let first = try XCTUnwrap(store.scope)
        XCTAssertTrue(store.beginWriting(scope: first))
        setScope(manager: managerB)
        XCTAssertEqual(store.scope?.managerInstance, ObjectIdentifier(managerB))
        XCTAssertEqual(store.state(for: try XCTUnwrap(store.scope)), .writing)
    }
}
