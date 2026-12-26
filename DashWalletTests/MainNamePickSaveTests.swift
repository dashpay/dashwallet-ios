import Foundation
import SwiftData
import SwiftDashSDK
import XCTest
@testable import dashpay

/// Picking a main username on the Identities screen: the pick is written
/// to `PersistentIdentity.mainDpnsName`, and a failed save must leave the
/// identity and a waiting create-username promotion as they were.
@MainActor
final class MainNamePickSaveTests: XCTestCase {
    private struct SaveFailed: Error {}

    private let identityId = Data(repeating: 0x5A, count: 32)
    private let otherIdentityId = Data(repeating: 0x5B, count: 32)
    private let stamp = Date(timeIntervalSince1970: 1_700_000_000)

    /// In-memory store without CloudKit: the test host carries iCloud
    /// entitlements, and the default configuration then rejects the SDK
    /// models (`loadIssueModelContainer`).
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: Schema(DashModelContainer.modelTypes),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
    }

    /// The slot `DWCurrentUserIdentityInfo.promoteToMainName` leaves behind.
    private func pendingKey(_ id: Data) -> String {
        "DWPendingMainDpnsName." + id.map { String(format: "%02x", $0) }.joined()
    }

    override func setUp() {
        super.setUp()
        clearDefaults()
    }

    override func tearDown() {
        clearDefaults()
        super.tearDown()
    }

    private func clearDefaults() {
        for id in [identityId, otherIdentityId] {
            UserDefaults.standard.removeObject(forKey: pendingKey(id))
        }
    }

    private func addIdentity(to container: ModelContainer, id: Data, mainDpnsName: String?) throws -> PersistentIdentity {
        let identity = PersistentIdentity(identityId: id, mainDpnsName: mainDpnsName, network: .testnet)
        identity.lastUpdated = stamp
        container.mainContext.insert(identity)
        try container.mainContext.save()
        return identity
    }

    func testFailedSaveRestoresThePickAndKeepsThePendingPromotion() throws {
        let container = try makeContainer()
        let identity = try addIdentity(to: container, id: identityId, mainDpnsName: "Alice")
        UserDefaults.standard.set("Carol", forKey: pendingKey(identityId))

        XCTAssertThrowsError(
            try IdentitiesViewModel.persistMainName("Bob", on: identity, save: { throw SaveFailed() })
        ) { XCTAssertTrue($0 is SaveFailed) }

        XCTAssertEqual(identity.mainDpnsName, "Alice")
        XCTAssertEqual(identity.lastUpdated, stamp)
        XCTAssertEqual(UserDefaults.standard.string(forKey: pendingKey(identityId)), "Carol")
    }

    func testRetryAfterAFailedSaveStoresThePickAndDropsThePendingPromotion() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let identity = try addIdentity(to: container, id: identityId, mainDpnsName: "Alice")
        let other = try addIdentity(to: container, id: otherIdentityId, mainDpnsName: "Dave")
        UserDefaults.standard.set("Carol", forKey: pendingKey(identityId))
        UserDefaults.standard.set("Erin", forKey: pendingKey(otherIdentityId))

        XCTAssertThrowsError(
            try IdentitiesViewModel.persistMainName("Bob", on: identity, save: { throw SaveFailed() }))
        try IdentitiesViewModel.persistMainName("Bob", on: identity, save: context.save)

        // A second context sees only what was saved.
        let stored = PersistentIdentity.fetch(in: ModelContext(container), identityId: identityId)
        XCTAssertEqual(stored?.mainDpnsName, "Bob")
        XCTAssertGreaterThan(identity.lastUpdated, stamp)
        XCTAssertNil(UserDefaults.standard.string(forKey: pendingKey(identityId)))

        XCTAssertEqual(other.mainDpnsName, "Dave")
        XCTAssertEqual(other.lastUpdated, stamp)
        XCTAssertEqual(UserDefaults.standard.string(forKey: pendingKey(otherIdentityId)), "Erin")
    }

    // MARK: - A recovered identity

    private let walletId = Data(repeating: 0xA1, count: 32)

    private func addRecovered(
        to container: ModelContainer, mainDpnsName: String? = nil, ownedLabels: [String]
    ) throws -> PersistentIdentity {
        let wallet = PersistentWallet(walletId: walletId, network: .testnet)
        container.mainContext.insert(wallet)
        let identity = try addIdentity(to: container, id: identityId, mainDpnsName: mainDpnsName)
        identity.wallet = wallet
        for label in ownedLabels {
            container.mainContext.insert(PersistentDPNSName(identity: identity, label: label))
        }
        try container.mainContext.save()
        return identity
    }

    private func pick(_ label: String, in container: ModelContainer) {
        DWCurrentUserIdentityInfo.pickMainNameIfUnset(
            label, identityId: identityId, walletId: walletId, container: container)
    }

    func testTheNameOfARecoveredIdentityBecomesItsMainName() throws {
        let container = try makeContainer()
        let identity = try addRecovered(to: container, ownedLabels: ["Alice"])
        pick("Alice", in: container)
        XCTAssertEqual(identity.mainDpnsName, "Alice")
        XCTAssertNil(UserDefaults.standard.string(forKey: pendingKey(identityId)))
    }

    func testAPickAlreadyMadeStays() throws {
        let container = try makeContainer()
        let identity = try addRecovered(to: container, mainDpnsName: "Bob", ownedLabels: ["Alice", "Bob"])
        pick("Alice", in: container)
        XCTAssertEqual(identity.mainDpnsName, "Bob")
        XCTAssertNil(UserDefaults.standard.string(forKey: pendingKey(identityId)))
    }

    func testAPickWaitingForThePersisterStays() throws {
        let container = try makeContainer()
        let identity = try addRecovered(to: container, ownedLabels: ["Alice"])
        UserDefaults.standard.set("Carol", forKey: pendingKey(identityId))
        pick("Alice", in: container)
        XCTAssertNil(identity.mainDpnsName)
        XCTAssertEqual(UserDefaults.standard.string(forKey: pendingKey(identityId)), "Carol")
    }

    /// A reset of the local data deletes the pick; the name the app showed
    /// last is kept in its settings.
    func testAfterAResetTheNameShownLastIsPickedAgain() throws {
        let container = try makeContainer()
        let owned = ["Alice", "Bob", "Carol"]
        let identity = try addRecovered(to: container, ownedLabels: owned)
        XCTAssertFalse(DWCurrentUserIdentityInfo.hasMainName(identityId: identityId, container: container))

        let name = try XCTUnwrap(
            DWCurrentUserIdentityInfo.nameToAdopt(owned: owned, hasMainName: false, lastShown: "bob"))
        XCTAssertEqual(name, "Bob", "as the identity spells it")
        pick(name, in: container)

        XCTAssertEqual(identity.mainDpnsName, "Bob")
        XCTAssertTrue(DWCurrentUserIdentityInfo.hasMainName(identityId: identityId, container: container))
    }

    func testTheNameShownLastIsUsedOnlyWhenItCanBe() {
        func adopt(_ owned: [String], hasMainName: Bool = false, lastShown: String?) -> String? {
            DWCurrentUserIdentityInfo.nameToAdopt(owned: owned, hasMainName: hasMainName, lastShown: lastShown)
        }
        XCTAssertEqual(adopt(["Alice", "Bob"], hasMainName: true, lastShown: "Bob"), "Alice", "a new pick wins")
        XCTAssertEqual(adopt(["Alice", "Bob"], lastShown: "Dave"), "Alice", "sold, or another identity's")
        XCTAssertEqual(adopt(["Alice", "Bob"], lastShown: nil), "Alice")
        XCTAssertNil(adopt([], lastShown: "Bob"), "no longer owned")
    }

    /// More → Wallets names a wallet by the picked name, not by the one the
    /// SDK keeps for display.
    func testTheWalletsScreenShowsThePickedName() throws {
        let container = try makeContainer()
        let identity = try addRecovered(to: container, ownedLabels: ["Alice", "Bob"])
        let wallet = try XCTUnwrap(identity.wallet)
        XCTAssertNil(WalletsViewModel.username(for: wallet))
        identity.dpnsName = "Alice"
        XCTAssertEqual(WalletsViewModel.username(for: wallet), "Alice", "nothing picked")

        identity.mainDpnsName = "Bob"
        XCTAssertEqual(WalletsViewModel.username(for: wallet), "Bob")

        try XCTUnwrap(identity.dpnsNames.first { $0.label == "Bob" }).isOwned = false
        XCTAssertEqual(WalletsViewModel.username(for: wallet), "Alice", "the picked name was sold")
    }

    func testAPendingPickCountsAsAMainName() throws {
        let container = try makeContainer()
        _ = try addRecovered(to: container, ownedLabels: ["Alice"])
        UserDefaults.standard.set("Carol", forKey: pendingKey(identityId))
        XCTAssertTrue(DWCurrentUserIdentityInfo.hasMainName(identityId: identityId, container: container))
    }

    /// The name can be known before the store holds a row that proves the
    /// identity owns it; the pick then waits for that row.
    func testARecoveredNameWithoutAStoredRowWaits() throws {
        let container = try makeContainer()
        let identity = try addRecovered(to: container, ownedLabels: [])
        pick("Alice", in: container)
        XCTAssertNil(identity.mainDpnsName)
        XCTAssertEqual(UserDefaults.standard.string(forKey: pendingKey(identityId)), "Alice")
    }
}
