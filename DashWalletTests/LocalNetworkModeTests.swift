//
//  LocalNetworkModeTests.swift
//  DashWalletTests
//
//  The local network (regtest) mode: who can select it, what it is mapped to,
//  and that its settings and stores stay apart from devnet's.
//

import SwiftDashSDK
import XCTest
@testable import dashpay

final class LocalNetworkModeTests: XCTestCase {
    private let phrase =
        "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"

    private var savedDefaults: [String: Any?] = [:]

    override func tearDown() {
        for (key, value) in savedDefaults {
            if let value {
                UserDefaults.standard.set(value, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        savedDefaults = [:]
        super.tearDown()
    }

    /// Sets a key of the test host and puts the old value back afterwards.
    private func setDefault(_ value: Any?, forKey key: String) {
        if savedDefaults[key] == nil {
            savedDefaults[key] = .some(UserDefaults.standard.object(forKey: key))
        }
        if let value {
            UserDefaults.standard.set(value, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: - Mapping

    func testLocalIsRegtestInBothDirections() {
        XCTAssertEqual(WalletEnvironment.NetworkKind.local.rawValue, 3)
        XCTAssertEqual(WalletEnvironment.NetworkKind.local.sdkNetwork, .regtest)
        // Reading regtest as testnet would open testnet's wallet registry.
        XCTAssertEqual(WalletEnvironment.networkKind(for: Network.regtest), .local)
        for kind in WalletEnvironment.NetworkKind.allCases {
            XCTAssertEqual(WalletEnvironment.networkKind(for: kind.sdkNetwork), kind)
        }
    }

    func testEveryNetworkHasItsOwnWalletIdForOnePhrase() throws {
        let ids = try SwiftDashSDKStoredWalletNetworkResolver.walletIds(for: phrase)

        XCTAssertEqual(Set(ids.keys), Set(Network.allCases))
        XCTAssertEqual(Set(ids.values).count, Network.allCases.count)
        let localId = try XCTUnwrap(ids[.regtest])
        XCTAssertEqual(
            try SwiftDashSDKStoredWalletNetworkResolver.resolve(walletId: localId, mnemonic: phrase).network,
            .regtest)
    }

    func testTheActiveWalletIsKeptUnderItsOwnKey() {
        let key = "DW_ACTIVE_WALLET_ID_3"
        setDefault(Data([0x0a]), forKey: key)

        XCTAssertEqual(WalletEnvironment.activeWalletId(for: .local), Data([0x0a]))
    }

    func testAProvisioningSourceDoesNotReplaceTheOtherNetworks() {
        setDefault(nil, forKey: "DW_DEVNET_PROVISIONING_SOURCE_WALLET_ID")
        setDefault(nil, forKey: "DW_LOCAL_PROVISIONING_SOURCE_WALLET_ID")

        WalletEnvironment.setProvisioningSourceWalletId(Data([0x01]), for: .devnet)
        WalletEnvironment.setProvisioningSourceWalletId(Data([0x02]), for: .local)
        WalletEnvironment.setProvisioningSourceWalletId(Data([0x03]), for: .mainnet)

        XCTAssertEqual(WalletEnvironment.provisioningSourceWalletId(for: .devnet), Data([0x01]))
        XCTAssertEqual(WalletEnvironment.provisioningSourceWalletId(for: .local), Data([0x02]))
        XCTAssertNil(WalletEnvironment.provisioningSourceWalletId(for: .mainnet))
    }

    func testALocalWalletProvisionsOnlyItself() throws {
        XCTAssertEqual(
            try SwiftDashSDKHost.missingWalletNetworks(
                mnemonic: phrase, persistedWalletIds: [], currentNetwork: .regtest),
            [.regtest])
        for network in [Network.mainnet, .testnet, .devnet] {
            XCTAssertFalse(
                try SwiftDashSDKHost.missingWalletNetworks(
                    mnemonic: phrase, persistedWalletIds: [], currentNetwork: network).contains(.regtest),
                "\(network)")
        }
    }

    /// Core addresses on regtest have testnet's version bytes, in the SDK too.
    func testTheSDKTakesTestnetStyleAddressesOnRegtest() throws {
        let script = Data([0x76, 0xa9, 0x14]) + Data((1...20).map { UInt8($0) }) + Data([0x88, 0xac])
        let address = try XCTUnwrap(ScriptAddressCodec.address(forScript: script, network: .regtest))
        let mainnetAddress = try XCTUnwrap(ScriptAddressCodec.address(forScript: script, network: .mainnet))

        XCTAssertTrue(Address.validate(address, network: .regtest))
        XCTAssertFalse(Address.validate(mainnetAddress, network: .regtest))
    }

    // MARK: - Availability

    /// The tests run in the Debug configuration, the only one that defines
    /// `DASH_LOCALNET`.
    func testTheDebugBuildOffersTheLocalNetwork() {
        XCTAssertTrue(WalletEnvironment.isLocalAvailable)
        XCTAssertTrue(WalletEnvironment.isSelectable(.local))
    }

    /// A shipping build can replace a Debug one in place, over its selection.
    func testAStoredLocalSelectionReadsAsMainnetWhereItIsNotOffered() {
        XCTAssertEqual(WalletEnvironment.networkKind(persisted: 3, localAvailable: false), .mainnet)
        XCTAssertEqual(
            WalletEnvironment.networkKind(persisted: 3, devnetAvailable: true, localAvailable: false), .mainnet)
        XCTAssertEqual(WalletEnvironment.networkKind(persisted: 3, localAvailable: true), .local)
        // The other networks do not depend on it.
        XCTAssertEqual(WalletEnvironment.networkKind(persisted: 1, localAvailable: false), .testnet)
        XCTAssertEqual(
            WalletEnvironment.networkKind(persisted: 2, devnetAvailable: true, localAvailable: false), .devnet)
        XCTAssertEqual(
            WalletEnvironment.networkKind(persisted: 2, devnetAvailable: false, localAvailable: true), .mainnet)
        XCTAssertEqual(WalletEnvironment.networkKind(persisted: 7), .mainnet)
    }

    /// What `switchToNetwork(_:)` refuses.
    func testLocalCannotBeSelectedWhereItIsNotOffered() {
        XCTAssertFalse(WalletEnvironment.isSelectable(.local, devnetAvailable: true, localAvailable: false))
        XCTAssertTrue(WalletEnvironment.isSelectable(.mainnet, devnetAvailable: false, localAvailable: false))
        XCTAssertTrue(WalletEnvironment.isSelectable(.testnet, devnetAvailable: false, localAvailable: false))
    }

    // MARK: - Settings

    func testLocalFundsAreTestFunds() {
        setDefault(WalletEnvironment.NetworkKind.local.rawValue, forKey: "CURRENT_CHAIN_TYPE_KEY")

        XCTAssertTrue(WalletEnvironment.isLocal)
        XCTAssertTrue(WalletEnvironment.isTestNetwork)
        XCTAssertFalse(WalletEnvironment.isTestnet)
        XCTAssertFalse(WalletEnvironment.isMainnet)
        XCTAssertEqual(WalletEnvironment.network, .regtest)
        XCTAssertEqual(try PaymentNetworkResolver.current(), .regtest)
    }

    /// The SDK reads `platformQuorumURL` when it is given no URL, and the app
    /// registers a devnet's address there.
    func testTheDevnetQuorumURLIsNotTheLocalOne() {
        setDefault("https://quorums.example", forKey: DevnetConfiguration.quorumURLKey)
        setDefault(nil, forKey: LocalNetworkConfiguration.quorumURLKey)

        XCTAssertEqual(Network.regtest.configuredQuorumURL, LocalNetworkConfiguration.defaultQuorumURL)
        XCTAssertEqual(Network.devnet.configuredQuorumURL, "https://quorums.example")
        XCTAssertNil(Network.testnet.configuredQuorumURL)

        setDefault(" http://127.0.0.1:9999 ", forKey: LocalNetworkConfiguration.quorumURLKey)
        XCTAssertEqual(Network.regtest.configuredQuorumURL, "http://127.0.0.1:9999")
        XCTAssertEqual(Network.devnet.configuredQuorumURL, "https://quorums.example")
    }

    func testBlankOrUnusableSettingsReadAsTheDefaults() {
        for stored in [nil, "", "  "] as [String?] {
            XCTAssertEqual(LocalNetworkConfiguration.quorumURL(stored: stored), LocalNetworkConfiguration.defaultQuorumURL)
        }
        for stored in [nil, "", "  ", "two words", "a/b", "../x"] as [String?] {
            XCTAssertEqual(LocalNetworkConfiguration.chainLabel(stored: stored), LocalNetworkConfiguration.defaultChainLabel)
        }
        XCTAssertEqual(LocalNetworkConfiguration.chainLabel(stored: " after-reset "), "after-reset")
    }

    // MARK: - Stores per chain

    func testEachChainLabelHasItsOwnStores() {
        setDefault("moutai", forKey: DevnetConfiguration.devnetNameKey)
        setDefault(nil, forKey: LocalNetworkConfiguration.chainLabelKey)
        XCTAssertEqual(Network.regtest.persistenceScope, "regtest-local")

        setDefault("second", forKey: LocalNetworkConfiguration.chainLabelKey)
        XCTAssertEqual(Network.regtest.persistenceScope, "regtest-second")

        // The other networks keep the paths they had.
        XCTAssertEqual(Network.mainnet.persistenceScope, "mainnet")
        XCTAssertEqual(Network.testnet.persistenceScope, "testnet")
        XCTAssertEqual(Network.devnet.persistenceScope, "devnet-moutai")
    }

    /// The ledger tells its rows apart by wallet id and this number, and all
    /// local chains have one wallet id.
    func testEachChainLabelHasItsOwnReceivedPayments() {
        setDefault(nil, forKey: LocalNetworkConfiguration.chainLabelKey)
        XCTAssertEqual(Network.regtest.platformLedgerKey, 3)

        setDefault("second", forKey: LocalNetworkConfiguration.chainLabelKey)
        let second = Network.regtest.platformLedgerKey
        setDefault("third", forKey: LocalNetworkConfiguration.chainLabelKey)
        let third = Network.regtest.platformLedgerKey

        XCTAssertEqual(Set([0, 1, 2, 3, second, third]).count, 6)
        // Stored rows are found by it, so it must not change between builds.
        XCTAssertEqual(second, 738_614_107_651)
        // The other networks keep the number their rows are stored under.
        XCTAssertEqual(Network.mainnet.platformLedgerKey, 0)
        XCTAssertEqual(Network.testnet.platformLedgerKey, 1)
        XCTAssertEqual(Network.devnet.platformLedgerKey, 2)
    }

    /// A wipe asks for these to decide what to open.
    func testAChainLabelWithoutAStoreIsNotAScopeToWipe() {
        setDefault("never-used-\(UUID().uuidString)", forKey: LocalNetworkConfiguration.chainLabelKey)

        XCTAssertFalse(Network.regtest.persistedScopes().contains(Network.regtest.persistenceScope))
    }

    /// One wallet id covers devnet and the local network's App Connect rows, so
    /// the key has to name the chain.
    func testAppConnectRowsOfTheLocalNetworkHaveTheirOwnKey() {
        setDefault("moutai", forKey: DevnetConfiguration.devnetNameKey)
        setDefault(nil, forKey: LocalNetworkConfiguration.chainLabelKey)
        let store = UserDefaultsDashConnectStore(network: .devnet, walletIdHexProvider: { "aa" })

        setDefault(WalletEnvironment.NetworkKind.devnet.rawValue, forKey: "CURRENT_CHAIN_TYPE_KEY")
        XCTAssertEqual(store.storageKey, "dashconnect.connections.v1.d-moutai.aa")
        XCTAssertEqual(PlatformDashConnectDataSource.runtimeNetwork(for: .devnet), .devnet)

        setDefault(WalletEnvironment.NetworkKind.local.rawValue, forKey: "CURRENT_CHAIN_TYPE_KEY")
        XCTAssertEqual(PlatformDashConnectDataSource.currentEnvironmentNetwork(), .devnet)
        XCTAssertEqual(store.storageKey, "dashconnect.connections.v1.d-regtest-local.aa")
        XCTAssertEqual(PlatformDashConnectDataSource.runtimeNetwork(for: .devnet), .regtest)
        XCTAssertEqual(PlatformDashConnectDataSource.runtimeNetwork(for: .testnet), .testnet)
    }

    // MARK: - DAPI addresses

    func testDAPIAddressesOfTheLocalNodesArePlainHTTP() {
        let masternodes = [
            (spvPeer: "127.0.0.1:20001", dapiUrl: "https://127.0.0.1:2443"),
            (spvPeer: "127.0.0.1:20101", dapiUrl: "https://127.0.0.1:2543"),
            (spvPeer: "127.0.0.1:20201", dapiUrl: "https://127.0.0.1:2643"),
            (spvPeer: "127.0.0.1:20301", dapiUrl: "https://127.0.0.1:2743"),
        ]

        XCTAssertEqual(
            LocalNetworkConfiguration.dapiAddressList(of: masternodes),
            "http://127.0.0.1:2443,http://127.0.0.1:2543,http://127.0.0.1:2643,http://127.0.0.1:2743")
        XCTAssertNil(LocalNetworkConfiguration.dapiAddressList(of: []))
    }

    /// Port 9 has no service: the connection is refused at once.
    func testAStoppedNetworkKeepsTheKnownAddressesAndStillBuildsAnSDK() async throws {
        setDefault("http://127.0.0.1:9", forKey: LocalNetworkConfiguration.dapiAddressesKey)

        try await Task.detached {
            LocalNetworkConfiguration.refreshDAPIAddresses(quorumURL: "http://127.0.0.1:9")
            XCTAssertEqual(
                UserDefaults.standard.string(forKey: LocalNetworkConfiguration.dapiAddressesKey), "http://127.0.0.1:9")
            // Deleting a local wallet opens its store through an SDK.
            _ = try SDK(network: .regtest, quorumURL: "http://127.0.0.1:9")
        }.value
    }
}
