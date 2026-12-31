import SwiftDashSDK
import SwiftData
import XCTest
@testable import dashpay

final class ShieldedOwnMovePairingTests: XCTestCase {
    private typealias Row = ShieldedOwnMovePairing.Row

    private let identityAccount: UInt32 = 0x4000_0000
    private let ownAddress = Data(repeating: 3, count: 43)

    func testAMoveAndWhatItBroughtArePaired() {
        let sent = row(.sent, account: identityAccount, entry: 1, notes: [1])
        let received = row(.received, account: 0, entry: 1, notes: [1])
        XCTAssertEqual(pair([received, sent]), .init(moves: [sent.key], arrivals: [received.key]))
        // With change the two rows have different entry ids.
        let withChange = row(.sent, account: identityAccount, entry: 2, notes: [1, 9])
        XCTAssertEqual(pair([withChange, received]), .init(moves: [withChange.key], arrivals: [received.key]))
    }

    func testLoneRowsAreLeftAlone() {
        XCTAssertEqual(pair([
            row(.sent, account: identityAccount, entry: 1, notes: [1]),
            row(.received, account: 0, entry: 2, notes: [2]),
            row(.received, account: 0, entry: 3, notes: []),
        ]), .init())
    }

    func testAMoveIsKnownByItsAddressBeforeItArrives() {
        let sent = row(.sent, account: identityAccount, entry: 1, notes: [1], to: ownAddress)
        XCTAssertEqual(pair([sent], ownAddress: ownAddress), .init(moves: [sent.key]))
        XCTAssertEqual(pair([sent]), .init(), "own address not known")
    }

    func testOnlyAnIdentitysAccountMovesToShielded() {
        // Sends within one account, and from Shielded to the identity, are not this move.
        XCTAssertEqual(pair([
            row(.sent, account: 0, entry: 1, notes: [1], to: ownAddress),
            row(.received, account: identityAccount, entry: 1, notes: [1]),
            row(.received, account: 0, entry: 2, notes: [1]),
        ], ownAddress: ownAddress), .init())
    }

    func testAFailedMoveBroughtNothing() {
        XCTAssertEqual(pair([
            row(.sent, account: identityAccount, entry: 1, notes: [1], to: ownAddress, isFailed: true),
            row(.received, account: 0, entry: 2, notes: [1]),
        ], ownAddress: ownAddress), .init())
    }

    func testARowThatAlsoPaidSomeoneElseStaysASend() {
        let sent = row(.sent, account: identityAccount, entry: 1, notes: [1, 2], amount: 300, to: ownAddress)
        let received = row(.received, account: 0, entry: 2, notes: [1], amount: 100)
        XCTAssertEqual(pair([sent, received], ownAddress: ownAddress), .init())
        let rest = row(.received, account: 0, entry: 3, notes: [2], amount: 200)
        XCTAssertEqual(
            pair([sent, received, rest]), .init(moves: [sent.key], arrivals: [received.key, rest.key]),
            "both parts came back")
    }

    // MARK: History

    @MainActor
    func testHistoryShowsAMoveOnceAndWithoutASign() throws {
        let wallet = Data(repeating: 1, count: 32), other = Data(repeating: 2, count: 32)
        let context = try container.mainContext
        context.insert(stored(.sent, .outgoing, wallet: wallet, account: identityAccount, entry: 1, note: 1))
        context.insert(stored(.received, .incoming, wallet: wallet, account: 0, entry: 2, note: 1))
        context.insert(stored(.received, .incoming, wallet: wallet, account: 0, entry: 3, note: 3))
        // The other half of a move that another wallet made.
        context.insert(stored(.sent, .outgoing, wallet: other, account: identityAccount, entry: 4, note: 3))
        try context.save()

        let items = SwiftDashSDKWalletSource.fetchShieldedActivity(container: container, walletId: wallet)
        XCTAssertEqual(Set(items.map(\.kind)), [.moveToShielded, .received])
        XCTAssertEqual(items.count, 2)
        let move = try XCTUnwrap(items.first { $0.kind == .moveToShielded })
        XCTAssertTrue(move.isInternalMove)
        XCTAssertFalse(move.showsDirectionSign)
        XCTAssertEqual(move.signedDashAmount, 1_000)
        XCTAssertEqual(move.internalMoveRoute?.source, IdentityShieldedBalance.name)
        XCTAssertFalse(move.isExternalDestination)
    }

    @MainActor private lazy var container = Self.makeContainer()

    @MainActor
    private static func makeContainer() -> ModelContainer {
        // A failure here is a broken SDK model, which every test of the store would show.
        // swiftlint:disable:next force_try
        try! DashModelContainer.inMemoryWithoutCloudKit()
    }

    private func pair(_ rows: [Row], ownAddress: Data? = nil) -> ShieldedOwnMovePairing.Result {
        ShieldedOwnMovePairing.pair(rows, ownAddress: ownAddress)
    }

    private func row(
        _ kind: ShieldedActivityItem.Kind, account: UInt32, entry: UInt8, notes: Set<UInt8>, amount: UInt64 = 100,
        to counterparty: Data = Data(), isFailed: Bool = false
    ) -> Row {
        Row(key: .init(entryId: Data([entry]), accountIndex: account), kind: kind, isFailed: isFailed,
            amountCredits: amount, noteCommitments: Set(notes.map { Data([$0]) }), counterparty: counterparty)
    }

    private func stored(
        _ kind: ShieldedActivityItem.Kind, _ direction: ShieldedActivityItem.Direction, wallet: Data, account: UInt32,
        entry: UInt8, note: UInt8
    ) -> PersistentShieldedActivity {
        PersistentShieldedActivity(
            walletId: wallet, accountIndex: account, entryId: Data(repeating: entry, count: 32), kindTag: kind.rawValue,
            direction: direction.rawValue, status: 1, amount: 1_000_000, fee: 0, hasFee: false, blockHeight: 0,
            hasBlockHeight: false, createdAtMs: 1_800_000_000_000, identityId: Data(), counterparty: Data(), memo: Data(),
            noteCmxs: Data(repeating: note, count: 32), spentNullifiers: Data())
    }
}
