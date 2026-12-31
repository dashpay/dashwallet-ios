//
//  PostQuantumAddressListTests.swift
//  DashWalletTests
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//

import SwiftData
import SwiftDashSDK
import XCTest
@testable import dashpay

/// The account screens list a Platform account's post-quantum addresses next
/// to the classical ones, so the rows add up to the balance they show.
@MainActor
final class PostQuantumAddressListTests: XCTestCase {
    private let walletId = Data(repeating: 1, count: 32)
    private var container: ModelContainer!
    private var account: PersistentAccount!

    override func setUpWithError() throws {
        try super.setUpWithError()
        container = try DashModelContainer.inMemoryWithoutCloudKit()
        let wallet = PersistentWallet(walletId: walletId, network: .testnet)
        container.mainContext.insert(wallet)
        account = PersistentAccount(wallet: wallet, accountType: 14, accountIndex: 0, accountTypeName: "PlatformPayment")
        container.mainContext.insert(account)
        wallet.accounts = [account]
        addClassical(index: 0, credits: 30, isUsed: true)
        addClassical(index: 1, credits: 0, isUsed: false)
    }

    override func tearDown() {
        account = nil
        container = nil
        super.tearDown()
    }

    private func addClassical(index: UInt32, credits: UInt64, isUsed: Bool) {
        let address = PersistentPlatformAddress(
            address: "tdash1k-\(index)", addressType: 0, addressHash: Data([1, UInt8(index)]),
            accountIndex: 0, addressIndex: index, derivationPath: "test",
            isUsed: isUsed, balance: credits, walletId: walletId)
        address.account = account
        container.mainContext.insert(address)
    }

    private func hash(_ index: UInt32) -> Data { Data(repeating: UInt8(index) + 100, count: 32) }

    private func addPostQuantum(
        index: UInt32, credits: UInt64?, isUsed: Bool = false, network: Network = .testnet, keyClass: UInt32 = 0
    ) {
        container.mainContext.insert(PersistentPlatformP2pqkhAddress(
            networkRaw: network.rawValue, walletId: walletId, accountIndex: 0, keyClass: keyClass, keyType: 5,
            addressIndex: index, addressHash: hash(index), balance: credits, isUsed: isUsed))
    }

    private func detail(texts: [Data: String] = [:], verifiedVersion: UInt32? = 16) throws -> WalletAccountDetail {
        try container.mainContext.save()
        return try WalletAccountDetailViewModel.project(
            account, live: nil, postQuantumTexts: texts, verifiedVersion: verifiedVersion, context: container.mainContext)
    }

    private func row(verifiedVersion: UInt32? = 16) throws -> WalletAccountRow {
        try WalletAccountsViewModel.row(
            for: account, live: nil, verifiedVersion: verifiedVersion, context: container.mainContext)
    }

    func testTheRowsOfBothTypesAddUpToTheBalance() throws {
        addPostQuantum(index: 1, credits: 20)
        addPostQuantum(index: 0, credits: 500, isUsed: true)
        // Not this account's on this network.
        addPostQuantum(index: 7, credits: 9_000, network: .mainnet)
        addPostQuantum(index: 8, credits: 9_000, keyClass: 1)

        let detail = try detail(texts: [hash(0): "tdash1q-0", hash(1): "tdash1q-1"])
        XCTAssertEqual(detail.platformCredits, 550)
        XCTAssertEqual(detail.addressSections.flatMap(\.items).compactMap(\.balance).reduce(0, +), detail.platformCredits)
        XCTAssertEqual(detail.addressSections.map(\.name), ["Platform", "Post-Quantum"])
        XCTAssertEqual(detail.addressSections.last?.items.map(\.address), ["tdash1q-0", "tdash1q-1"])
        XCTAssertEqual(detail.platformAddressesTotal, 4)
        XCTAssertEqual(detail.platformAddressesUsed, 2)
        XCTAssertEqual(detail.platformHighestUsed, 0)
        XCTAssertEqual(detail.postQuantumHighestUsed, 0)

        let row = try row()
        XCTAssertEqual(row.platformCredits, 550)
        XCTAssertEqual(row.platformAddressesTotal, 4)
        XCTAssertEqual(row.platformAddressesUsed, 2)
    }

    /// The SDK derives the addresses on every network. Before protocol 16
    /// nothing can be paid to one, so none is shown, counted or copied.
    func testTheAddressesAreListedOnlyWhereTheNetworkCreditsThem() throws {
        addPostQuantum(index: 0, credits: nil)
        for version: UInt32? in [nil, 14, 15] {
            let detail = try detail(verifiedVersion: version)
            XCTAssertEqual(detail.addressSections.map(\.name), ["Platform"])
            XCTAssertEqual(detail.platformAddressesTotal, 2)
            XCTAssertFalse(detail.hasPostQuantumAddresses)
            XCTAssertEqual(try row(verifiedVersion: version).platformAddressesTotal, 2)
            // Sync Info lists through the same rule.
            XCTAssertEqual(PlatformRecipientPolicy.listedPostQuantumAddresses([1, 2], verifiedVersion: version), [])
        }
        for version: UInt32 in [16, 17] {
            XCTAssertEqual(try detail(verifiedVersion: version).platformAddressesTotal, 3)
            XCTAssertEqual(try row(verifiedVersion: version).platformAddressesTotal, 3)
            XCTAssertEqual(PlatformRecipientPolicy.listedPostQuantumAddresses([1, 2], verifiedVersion: version), [1, 2])
        }
    }

    /// Sync Info lists the rows as this read returns them.
    func testTheWalletReadReturnsTheAddressesInTheOrderTheyAreDerived() throws {
        let indexes: [UInt32] = [1, 21, 10, 5, 16, 0, 2]
        for index in indexes { addPostQuantum(index: index, credits: nil) }
        try container.mainContext.save()
        let snapshot = try XCTUnwrap(PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet))
        XCTAssertEqual(snapshot.postQuantumSlots.map(\.addressIndex), indexes.sorted())
    }

    /// Unknown is neither zero nor made up.
    func testAnAddressNoProofHasSpokenForHasNoAmount() throws {
        addPostQuantum(index: 0, credits: nil)
        addPostQuantum(index: 1, credits: 0)
        let items = try XCTUnwrap(detail().addressSections.last).items
        XCTAssertEqual(items.map(\.balance), [nil, 0])
        XCTAssertEqual(items.map(\.address), [nil, nil], "the wallet has not given their texts")
        XCTAssertEqual(Set(items.map(\.id)).count, 2)
    }

    func testAnAccountWithoutPostQuantumAddressesLooksAsBefore() throws {
        let detail = try detail()
        XCTAssertEqual(detail.addressSections.map(\.name), ["Platform"])
        XCTAssertEqual(detail.platformAddressesTotal, 2)
        XCTAssertFalse(detail.hasPostQuantumAddresses)
        XCTAssertNil(detail.postQuantumHighestUsed)
    }

    /// Sync Info draws "—" for such an address, from the same read.
    func testTheWalletReadSaysWhichBalancesAreProven() throws {
        addPostQuantum(index: 0, credits: nil)
        addPostQuantum(index: 1, credits: 0)
        try container.mainContext.save()
        let snapshot = try XCTUnwrap(PlatformBalanceReader.read(container: container, walletId: walletId, network: .testnet))
        XCTAssertEqual(
            Dictionary(uniqueKeysWithValues: snapshot.postQuantumSlots.map { ($0.addressIndex, $0.isBalanceProven) }),
            [0: false, 1: true])
    }
}
