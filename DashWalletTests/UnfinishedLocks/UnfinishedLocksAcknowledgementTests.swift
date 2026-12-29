//
//  UnfinishedLocksAcknowledgementTests.swift
//  DashWalletTests
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

@testable import dashpay
import SwiftDashSDK
import XCTest

/// "Pay anyway" agrees to every lock the refusal named, or pays nothing.
final class UnfinishedLocksAcknowledgementTests: XCTestCase {
    private typealias Used = UnfinishedLocksAcknowledgement.EarlierPaymentUsed

    private let locks = (1...3).map { FakeUnfinishedLocks.outPoint(UInt8($0)) }

    private func acknowledge(
        _ failures: [AssetLockBuiltOutPoint: Error], shownAsFinished: Set<AssetLockBuiltOutPoint> = []
    ) async -> (asked: [AssetLockBuiltOutPoint], error: Error?) {
        let source = FakeUnfinishedLocks()
        source.acknowledgeFailures = failures
        do {
            try await UnfinishedLocksAcknowledgement.acknowledge(locks, shownAsFinished: shownAsFinished, on: source)
            return (source.acknowledged, nil)
        } catch {
            return (source.acknowledged, error)
        }
    }

    func testEveryNamedLockIsAcknowledgedInOrder() async {
        let (asked, error) = await acknowledge([:])
        XCTAssertNil(error)
        XCTAssertEqual(asked, locks)
    }

    /// Nothing is left to agree to for a lock the wallet no longer tracks, so the others follow.
    func testAnUntrackedLockIsPassedOver() async {
        let (asked, error) = await acknowledge([locks[0]: PlatformWalletError.assetLockNotTracked("x")])
        XCTAssertNil(error)
        XCTAssertEqual(asked, locks)
    }

    func testALockUsedSinceItWasShownStopsThePayment() async {
        let (asked, error) = await acknowledge([locks[1]: PlatformWalletError.assetLockAlreadyConsumed("x")])
        XCTAssertEqual(error as? Used, Used())
        XCTAssertEqual(asked, Array(locks.prefix(2)), "the rest is left alone")
    }

    func testALockShownAsFinishedDoesNotStopThePayment() async {
        let (asked, error) = await acknowledge(
            [locks[1]: PlatformWalletError.assetLockAlreadyConsumed("x")], shownAsFinished: [locks[1]])
        XCTAssertNil(error)
        XCTAssertEqual(asked, locks)
    }

    func testAnyOtherErrorStopsThePayment() async {
        let (asked, error) = await acknowledge(
            [locks[0]: PlatformWalletError.walletOperation("x", payment: nil)], shownAsFinished: Set(locks))
        XCTAssertNotNil(error)
        XCTAssertNil(error as? Used)
        XCTAssertEqual(asked, [locks[0]])
    }
}

/// The wallet behind the warning: what it lists, and what each acknowledgement answers.
final class FakeUnfinishedLocks: UnfinishedLocksSource {
    var listed: [UnfinishedAssetLock] = []
    var listFailure: Error?
    var acknowledgeFailures: [AssetLockBuiltOutPoint: Error] = [:]
    private(set) var reads = 0
    private(set) var acknowledged: [AssetLockBuiltOutPoint] = []

    func unfinishedAssetLocks() async throws -> [UnfinishedAssetLock] {
        reads += 1
        if let listFailure { throw listFailure }
        return listed
    }

    func acknowledgeUnfinishedAssetLock(outPoint: AssetLockBuiltOutPoint) async throws {
        acknowledged.append(outPoint)
        if let failure = acknowledgeFailures[outPoint] { throw failure }
    }

    static func outPoint(_ byte: UInt8) -> AssetLockBuiltOutPoint {
        AssetLockBuiltOutPoint(rawBytes: Data(repeating: byte, count: 32) + Data(count: 4))!
    }

    static func lock(
        _ byte: UInt8, _ action: UnfinishedAssetLock.Action,
        fundingType: ManagedAssetLockManager.FundingType = .identityTopUp,
        status: ManagedAssetLockManager.AssetLockStatus = .instantSendLocked, amountDuffs: UInt64 = 1_000_000
    ) -> UnfinishedAssetLock {
        UnfinishedAssetLock(
            outPoint: outPoint(byte), fundingType: fundingType, status: status, amountDuffs: amountDuffs,
            action: action, acknowledged: false)
    }
}
