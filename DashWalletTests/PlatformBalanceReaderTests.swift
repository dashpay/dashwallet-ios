import Foundation
import SwiftData
import SwiftDashSDK
import XCTest
@testable import dashpay

@MainActor
final class PlatformBalanceReaderTests: XCTestCase {
    private let walletId = Data(repeating: 1, count: 32)

    private func addWallet(to container: ModelContainer, id: Data, network: Network = .testnet, hasAccount: Bool = true) -> PersistentWallet {
        let wallet = PersistentWallet(walletId: id, network: network)
        container.mainContext.insert(wallet)
        if hasAccount {
            let account = PersistentAccount(wallet: wallet, accountType: 14, accountIndex: 0, accountTypeName: "PlatformPayment")
            container.mainContext.insert(account)
            wallet.accounts = [account]
        }
        return wallet
    }

    private func addAddress(to container: ModelContainer, wallet: PersistentWallet, index: UInt32, credits: UInt64) {
        let address = PersistentPlatformAddress(
            address: "test-\(wallet.walletId.first!)-\(index)", addressType: 0,
            addressHash: Data([wallet.walletId.first!, UInt8(index)]),
            accountIndex: 0, addressIndex: index, derivationPath: "test",
            balance: credits, walletId: wallet.walletId)
        address.account = wallet.accounts.first
        container.mainContext.insert(address)
    }

    func testReadsOnlySelectedWalletAndIncludesZeroRows() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        let selected = addWallet(to: container, id: walletId)
        let other = addWallet(to: container, id: Data(repeating: 2, count: 32))
        addAddress(to: container, wallet: selected, index: 2, credits: 70)
        addAddress(to: container, wallet: selected, index: 0, credits: 0)
        addAddress(to: container, wallet: selected, index: 1, credits: 30)
        addAddress(to: container, wallet: other, index: 0, credits: 999)
        try container.mainContext.save()
        let snapshot = try XCTUnwrap(PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet))
        XCTAssertEqual(snapshot.credits, 100)
        XCTAssertEqual(snapshot.activeAddressCount, 2)
        XCTAssertEqual(snapshot.addresses.map(\.addressIndex), [0, 1, 2])
    }

    func testMissingNetworkMetadataDoesNotHidePersistedBalanceOrKnownZero() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        let wallet = addWallet(to: container, id: walletId)
        wallet.networkRaw = nil
        addAddress(to: container, wallet: wallet, index: 0, credits: 42)
        try container.mainContext.save()
        let snapshot = try XCTUnwrap(PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet))
        XCTAssertEqual(snapshot.credits, 42)
        snapshot.addresses[0].balance = 0
        try container.mainContext.save()
        XCTAssertEqual(try PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet)?.credits, 0)
    }

    private func addPostQuantumAddress(
        to container: ModelContainer, walletId: Data, network: Network = .testnet,
        account: UInt32 = 0, index: UInt32, credits: UInt64?
    ) {
        container.mainContext.insert(PersistentPlatformP2pqkhAddress(
            networkRaw: network.rawValue, walletId: walletId, accountIndex: account,
            keyClass: 0, keyType: 0, addressIndex: index,
            addressHash: Data([walletId.first!, UInt8(account), UInt8(index)] + [UInt8](repeating: 9, count: 29)),
            balance: credits))
    }

    func testCountsClassicalAndPostQuantumAddressesTogether() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        let selected = addWallet(to: container, id: walletId)
        addAddress(to: container, wallet: selected, index: 0, credits: 30)
        addAddress(to: container, wallet: selected, index: 1, credits: 0)
        addPostQuantumAddress(to: container, walletId: walletId, index: 0, credits: 500)
        addPostQuantumAddress(to: container, walletId: walletId, account: 1, index: 0, credits: 20)
        // No proof has spoken for this one yet: it adds nothing.
        addPostQuantumAddress(to: container, walletId: walletId, index: 1, credits: nil)
        // Another wallet's, and this wallet's on another network.
        addPostQuantumAddress(to: container, walletId: Data(repeating: 2, count: 32), index: 0, credits: 7_000)
        addPostQuantumAddress(to: container, walletId: walletId, network: .mainnet, index: 5, credits: 9_000)
        try container.mainContext.save()

        let snapshot = try XCTUnwrap(PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet))
        XCTAssertEqual(snapshot.credits, 550)
        XCTAssertEqual(snapshot.postQuantumCredits, 520)
        XCTAssertEqual(snapshot.activeAddressCount, 3)
        XCTAssertEqual(snapshot.classical, [.init(accountIndex: 0, balance: 30), .init(accountIndex: 0, balance: 0)])
        XCTAssertEqual(
            Set(snapshot.postQuantum.map { [UInt64($0.accountIndex), $0.balance] }),
            [[0, 500], [1, 20], [0, 0]])
    }

    func testPostQuantumCreditsOfOneAccountLeaveOutOtherAccountsWalletsAndNetworks() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        _ = addWallet(to: container, id: walletId)
        addPostQuantumAddress(to: container, walletId: walletId, index: 0, credits: 500)
        addPostQuantumAddress(to: container, walletId: walletId, index: 1, credits: 40)
        addPostQuantumAddress(to: container, walletId: walletId, index: 2, credits: nil)
        addPostQuantumAddress(to: container, walletId: walletId, account: 1, index: 0, credits: 20)
        addPostQuantumAddress(to: container, walletId: Data(repeating: 2, count: 32), index: 0, credits: 7_000)
        addPostQuantumAddress(to: container, walletId: walletId, network: .mainnet, index: 5, credits: 9_000)
        try container.mainContext.save()

        func credits(account: UInt32, networkRaw: UInt32?, keyClass: UInt32 = 0) throws -> UInt64 {
            try PlatformBalanceReader.postQuantumCredits(
                context: container.mainContext, walletId: walletId,
                networkRaw: networkRaw, accountIndex: account, keyClass: keyClass)
        }
        XCTAssertEqual(try credits(account: 0, networkRaw: Network.testnet.rawValue), 540)
        XCTAssertEqual(try credits(account: 1, networkRaw: Network.testnet.rawValue), 20)
        XCTAssertEqual(try credits(account: 2, networkRaw: Network.testnet.rawValue), 0)
        XCTAssertEqual(try credits(account: 0, networkRaw: Network.testnet.rawValue, keyClass: 1), 0)
        // A wallet row without network metadata counts what the container holds.
        XCTAssertEqual(try credits(account: 0, networkRaw: nil), 9_540)
    }

    func testAWalletFundedOnlyOnPostQuantumAddressesHasThatBalance() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        _ = addWallet(to: container, id: walletId)
        addPostQuantumAddress(to: container, walletId: walletId, index: 0, credits: 1_234)
        try container.mainContext.save()

        let snapshot = try XCTUnwrap(PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet))
        XCTAssertEqual(snapshot.credits, 1_234)
        XCTAssertEqual(snapshot.postQuantumCredits, 1_234)
        XCTAssertEqual(snapshot.activeAddressCount, 1)
        XCTAssertTrue(snapshot.addresses.isEmpty)
    }

    func testEmptyAccountIsKnownZero() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        _ = addWallet(to: container, id: walletId)
        let snapshot = try XCTUnwrap(PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet))
        XCTAssertEqual(snapshot.credits, 0)
        XCTAssertEqual(snapshot.activeAddressCount, 0)
    }

    func testMissingWalletOrAccountIsUnavailable() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        XCTAssertNil(try PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet))
        _ = addWallet(to: container, id: walletId, hasAccount: false)
        XCTAssertNil(try PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet))
    }

    func testSameWalletIdWithWrongNetworkIsUnavailable() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        let wallet = addWallet(to: container, id: walletId)
        addAddress(to: container, wallet: wallet, index: 0, credits: 99)
        XCTAssertNil(try PlatformBalanceReader.read(container: container, walletId: walletId, network: .mainnet))
    }

    func testSameWalletIdAcrossNetworkContainersKeepsAmountsAndAddressesSeparate() throws {
        // SwiftDashSDKHost uses a separate DashModel.sqlite per network.
        let mainnet = try DashModelContainer.inMemoryWithoutCloudKit()
        let testnet = try DashModelContainer.inMemoryWithoutCloudKit()
        let mainWallet = addWallet(to: mainnet, id: walletId, network: .mainnet)
        let testWallet = addWallet(to: testnet, id: walletId, network: .testnet)
        addAddress(to: mainnet, wallet: mainWallet, index: 1, credits: 100)
        addAddress(to: testnet, wallet: testWallet, index: 2, credits: 900)
        try mainnet.mainContext.save()
        try testnet.mainContext.save()
        let main = try XCTUnwrap(PlatformBalanceReader.read(container: mainnet, walletId: walletId, network: .mainnet))
        let test = try XCTUnwrap(PlatformBalanceReader.read(container: testnet, walletId: walletId, network: .testnet))
        XCTAssertEqual(main.credits, 100)
        XCTAssertEqual(main.addresses.map(\.addressIndex), [1])
        XCTAssertEqual(test.credits, 900)
        XCTAssertEqual(test.addresses.map(\.addressIndex), [2])
        XCTAssertNil(try PlatformBalanceReader.read(container: mainnet, walletId: walletId, network: .testnet))
        XCTAssertNil(try PlatformBalanceReader.read(container: testnet, walletId: walletId, network: .mainnet))
    }

    func testUpdatedPersistedZeroReplacesPreviousAmount() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        let wallet = addWallet(to: container, id: walletId)
        addAddress(to: container, wallet: wallet, index: 0, credits: 99)
        let first = try XCTUnwrap(PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet))
        XCTAssertEqual(first.credits, 99)
        first.addresses[0].balance = 0
        try container.mainContext.save()
        XCTAssertEqual(try PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet)?.credits, 0)
    }

    func testOverflowFailsInsteadOfPublishingWrappedAmount() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        let wallet = addWallet(to: container, id: walletId)
        addAddress(to: container, wallet: wallet, index: 0, credits: UInt64.max)
        addAddress(to: container, wallet: wallet, index: 1, credits: 1)
        XCTAssertThrowsError(try PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet))
    }
    func testIncompleteLocalAccountDoesNotClaimZeroBeforeDiscovery() throws {
        let container = try DashModelContainer.inMemoryWithoutCloudKit()
        let wallet = addWallet(to: container, id: walletId, hasAccount: false)
        // A wallet row can precede account discovery/persistence. Its absence
        // is not evidence that the imported seed has no Platform funds.
        XCTAssertNil(try PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet))
        let account = PersistentAccount(wallet: wallet, accountType: 14, accountIndex: 0, accountTypeName: "PlatformPayment")
        container.mainContext.insert(account)
        wallet.accounts = [account]
        addAddress(to: container, wallet: wallet, index: 0, credits: 42)
        try container.mainContext.save()
        XCTAssertEqual(try PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet)?.credits, 42)
    }

}
