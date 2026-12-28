//
//  OwnPlatformCreditTests.swift
//  DashWalletTests
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//

import SQLite
import SwiftDashSDK
import XCTest
@testable import dashpay

/// A Core → Platform top-up of the wallet's own addresses is no payment
/// received, and a payment from someone else to the same address still is one.
@MainActor
final class OwnPlatformCreditTests: XCTestCase {
    private let wallet = Data(repeating: 0xA1, count: 32)
    private let network = Int64(Network.testnet.rawValue)
    private let recipient = "tdash1-recipient"
    private let remainder = "tdash1-remainder"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private var connection: Connection!
    private var dao: PlatformAddressActivityDAO!

    override func setUpWithError() throws {
        try super.setUpWithError()
        connection = try Connection(.inMemory)
        try AddPlatformAddressActivityTables().migrateDatabase(connection)
        try AddOwnPlatformCreditTable().migrateDatabase(connection)
        dao = PlatformAddressActivityDAO(connection: connection)
        dao.markStartsEmpty(walletId: wallet, networkRaw: network)
    }

    override func tearDown() {
        dao = nil
        connection = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func observe(_ balancesDuffs: [String: Int64], at date: Date? = nil, wallet: Data? = nil, network: Int64? = nil) {
        PlatformAddressActivityRecorder.observe(
            addresses: balancesDuffs.map {
                DerivedPlatformAddress(
                    address: $0.key, accountIndex: 0, addressIndex: 0, isUsed: $0.value > 0,
                    balance: UInt64($0.value) * PlatformAddressActivityUnitPolicy.creditsPerDuff)
            },
            walletId: wallet ?? self.wallet, networkRaw: network ?? self.network,
            afterCompletedSyncPass: true, dao: dao, now: date ?? now,
            isOwnOperation: { _, _ in false })
    }

    private func received(wallet: Data? = nil, network: Int64? = nil) -> [Int64] {
        dao.activities(walletId: wallet ?? self.wallet, networkRaw: network ?? self.network).map(\.amountDuffs)
    }

    /// 0.1 DASH out of a lock that carries 0.0012 more for the fee.
    private func topUp(recipient: String, remainder: String) -> [OwnPlatformCredit] {
        OwnPlatformCredit.coreTopUp(
            recipient: recipient, remainder: remainder,
            recipientAmountDuffs: 10_000_000, lockValueDuffs: 10_120_000)
    }

    private func recordTopUp(at date: Date? = nil) {
        dao.recordOwnCredits(
            topUp(recipient: recipient, remainder: remainder), walletId: wallet, networkRaw: network, at: date ?? now)
    }

    // MARK: - What a top-up credits

    func testATopUpCreditsTheAmountAndTheRestOfTheLock() {
        XCTAssertEqual(topUp(recipient: recipient, remainder: remainder), [
            OwnPlatformCredit(address: recipient, maxDuffs: 10_000_000),
            OwnPlatformCredit(address: remainder, maxDuffs: 120_000),
        ])
        XCTAssertEqual(
            OwnPlatformCredit.coreTopUp(
                recipient: recipient, remainder: remainder, recipientAmountDuffs: 10_000_000, lockValueDuffs: nil),
            [OwnPlatformCredit(address: recipient, maxDuffs: 10_000_000)],
            "a lock of unknown value says nothing about the rest")
    }

    /// A payment to someone else brings back only what its lock carries above their amount.
    func testAPaymentToSomeoneElseBringsBackTheRestOfTheLock() {
        XCTAssertEqual(
            OwnPlatformCredit.externalFundingRemainder(
                remainder, recipientAmountDuffs: 10_000_000, lockValueDuffs: 10_120_000),
            [OwnPlatformCredit(address: remainder, maxDuffs: 120_000)])
        XCTAssertEqual(
            OwnPlatformCredit.externalFundingRemainder(
                remainder, recipientAmountDuffs: 10_000_000, lockValueDuffs: 10_000_000), [])
        dao.recordOwnCredits(
            OwnPlatformCredit.externalFundingRemainder(
                remainder, recipientAmountDuffs: 10_000_000, lockValueDuffs: 10_120_000),
            walletId: wallet, networkRaw: network, at: now)
        observe([remainder: 113_400])
        XCTAssertEqual(received(), [], "the rest of the lock is no payment received")
    }

    // MARK: - The history

    func testATopUpOfEitherAddressTypeIsNotReceived() {
        let pairs = [
            ("tdash1k-classical-1", "tdash1k-classical-2"),
            ("tdash1q-post-quantum-1", "tdash1q-post-quantum-2"),
        ]
        for (recipient, remainder) in pairs {
            dao.recordOwnCredits(
                topUp(recipient: recipient, remainder: remainder), walletId: wallet, networkRaw: network, at: now)
            // The fee is taken from the rest of the lock.
            observe([recipient: 10_000_000, remainder: 113_400])
            XCTAssertEqual(received(), [], recipient)
        }
        XCTAssertEqual(dao.baselineBalances(walletId: wallet, networkRaw: network)["tdash1q-post-quantum-1"], 10_000_000)
    }

    func testTheTwoCreditsMayArriveInSeparatePasses() {
        recordTopUp()
        observe([recipient: 10_000_000])
        observe([recipient: 10_000_000, remainder: 113_400], at: now.addingTimeInterval(3_600))
        XCTAssertEqual(received(), [])
    }

    func testTwoTopUpsSeenInOnePassAreBothOwn() {
        recordTopUp()
        recordTopUp(at: now.addingTimeInterval(60))
        observe([recipient: 20_000_000, remainder: 226_800], at: now.addingTimeInterval(120))
        XCTAssertEqual(received(), [])
    }

    func testAPaymentAboveTheTopUpIsReceived() {
        recordTopUp()
        observe([recipient: 10_000_001, remainder: 113_400])
        XCTAssertEqual(received(), [10_000_001])
    }

    func testAPaymentToAnotherAddressIsReceived() {
        recordTopUp()
        observe([recipient: 10_000_000, remainder: 113_400, "tdash1-third": 5_000])
        XCTAssertEqual(received(), [5_000])
    }

    func testAnOldTopUpExplainsNothing() {
        recordTopUp()
        observe([recipient: 10_000_000], at: now.addingTimeInterval(PlatformAddressActivityRecorder.ownOperationWindow + 1))
        XCTAssertEqual(received(), [10_000_000])
    }

    func testAnotherWalletOrNetworkExplainsNothing() {
        recordTopUp()
        let otherWallet = Data(repeating: 0xB2, count: 32)
        let otherNetwork = Int64(Network.devnet.rawValue)
        dao.markStartsEmpty(walletId: otherWallet, networkRaw: network)
        dao.markStartsEmpty(walletId: wallet, networkRaw: otherNetwork)
        observe([recipient: 10_000_000], wallet: otherWallet)
        observe([recipient: 10_000_000], network: otherNetwork)
        XCTAssertEqual(received(wallet: otherWallet), [10_000_000])
        XCTAssertEqual(received(network: otherNetwork), [10_000_000])
    }

    // MARK: - Around the payment

    private func expected(_ address: String) -> Int64 {
        dao.ownCreditDuffs(walletId: wallet, networkRaw: network, address: address, since: .distantPast)
    }

    /// A pass can find the credits before the SDK call returns.
    func testTheCreditsAreRecordedBeforeThePaymentStarts() async throws {
        let result = try await dao.expecting(
            topUp(recipient: recipient, remainder: remainder), walletId: wallet, networkRaw: network
        ) {
            XCTAssertEqual(expected(recipient), 10_000_000)
            observe([recipient: 10_000_000, remainder: 113_400], at: Date())
            return "landed"
        }
        XCTAssertEqual(result, "landed")
        XCTAssertEqual(received(), [])
        XCTAssertEqual(expected(remainder), 120_000, "kept after it landed: a later pass may be the first to see it")
    }

    func testOnlyAPaymentThatProvablySentNothingDropsItsCredits() async {
        let failures: [(Error, Int64)] = [
            (PlatformWalletError.unknown(
                "refused", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false)), 0),
            (PlatformWalletError.unknown(
                "lost", payment: PlatformPaymentClass(delivery: .maybeSent, isRetryable: false)), 10_000_000),
            (CocoaError(.userCancelled), 10_000_000),
        ]
        for (failure, kept) in failures {
            _ = dao.deleteAll(walletId: wallet)
            do {
                try await dao.expecting(
                    topUp(recipient: recipient, remainder: remainder), walletId: wallet, networkRaw: network
                ) { throw failure }
                XCTFail("the failure was swallowed")
            } catch {}
            XCTAssertEqual(expected(recipient), kept, "\(failure)")
        }
    }

    /// A refused second try leaves the first one's credits alone.
    func testARefusedTryDropsOnlyItsOwnCredits() async {
        dao.recordOwnCredits(topUp(recipient: recipient, remainder: remainder), walletId: wallet, networkRaw: network)
        try? await dao.expecting(
            topUp(recipient: recipient, remainder: remainder), walletId: wallet, networkRaw: network
        ) {
            throw PlatformWalletError.unknown(
                "refused", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
        }
        XCTAssertEqual(expected(recipient), 10_000_000)
    }

    // MARK: - The table

    func testRecordingDropsTheCreditsTooOldToMatch() {
        recordTopUp()
        let later = now.addingTimeInterval(PlatformAddressActivityRecorder.ownOperationWindow + 1)
        dao.recordOwnCredits([.init(address: "tdash1-new", maxDuffs: 1)], walletId: wallet, networkRaw: network, at: later)
        XCTAssertEqual(expected(recipient), 0)
        XCTAssertEqual(expected("tdash1-new"), 1)
    }

    func testRemovingAWalletRemovesItsCredits() {
        let otherWallet = Data(repeating: 0xB2, count: 32)
        recordTopUp()
        dao.recordOwnCredits([.init(address: recipient, maxDuffs: 7)], walletId: otherWallet, networkRaw: network, at: now)
        XCTAssertTrue(dao.deleteAll(walletId: wallet))
        XCTAssertEqual(expected(recipient), 0)
        XCTAssertEqual(
            dao.ownCreditDuffs(walletId: otherWallet, networkRaw: network, address: recipient, since: .distantPast), 7)
        XCTAssertTrue(dao.deleteAll())
        XCTAssertEqual(
            dao.ownCreditDuffs(walletId: otherWallet, networkRaw: network, address: recipient, since: .distantPast), 0)
    }

    /// The migration on a store that already holds a history.
    func testTheMigrationKeepsTheHistory() throws {
        let store = try Connection(.inMemory)
        try AddPlatformAddressActivityTables().migrateDatabase(store)
        let dao = PlatformAddressActivityDAO(connection: store)
        dao.upsertBaseline(walletId: wallet, networkRaw: network, address: recipient, balanceDuffs: 900)
        dao.insertActivity(
            walletId: wallet, networkRaw: network, address: recipient, amountDuffs: 900, balanceAfterDuffs: 900)

        try AddOwnPlatformCreditTable().migrateDatabase(store)

        XCTAssertEqual(dao.baselineBalances(walletId: wallet, networkRaw: network), [recipient: 900])
        XCTAssertEqual(dao.activities(walletId: wallet, networkRaw: network).map(\.amountDuffs), [900])
        XCTAssertEqual(dao.ownCreditDuffs(
            walletId: wallet, networkRaw: network, address: recipient, since: .distantPast), 0)
        XCTAssertTrue(DatabaseConnection.migrations().contains { $0 is AddOwnPlatformCreditTable })
    }
}
