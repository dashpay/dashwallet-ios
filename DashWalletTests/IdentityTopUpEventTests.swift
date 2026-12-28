//
//  IdentityTopUpEventTests.swift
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

import SwiftDashSDK
import XCTest
@testable import dashpay

/// A top-up from this wallet announces the credits it added, so the Identity
/// option on Receive raises no Receipt for it (AC-06, ADR-0034).
@MainActor
final class IdentityTopUpEventTests: XCTestCase {
    private let walletId = Data(repeating: 1, count: 32)
    private let identityId = Data(repeating: 2, count: 32)

    private enum Refused: Error { case byPlatform }

    private let center = NotificationCenter()
    private let inFlight = IdentityTopUpsInFlight()
    private var events: [IdentityTopUpDidComplete] = []
    private var token: NSObjectProtocol?

    override func setUp() {
        token = center.addObserver(forName: IdentityTopUpDidComplete.name, object: nil, queue: nil) { [weak self] in
            if let event = IdentityTopUpDidComplete(notification: $0) { self?.events.append(event) }
        }
    }

    override func tearDown() {
        if let token { center.removeObserver(token) }
    }

    private func announced(balanceAfter: UInt64?, suppliedCredits: UInt64) -> [IdentityTopUpDidComplete] {
        IdentityTopUpDidComplete.announce(
            balanceAfter: balanceAfter,
            suppliedCredits: suppliedCredits,
            walletId: walletId,
            network: .testnet,
            identityId: identityId,
            origin: .registration,
            center: center)
        return events
    }

    private func announcing(_ topUp: () async throws -> UInt64) async rethrows -> UInt64 {
        try await IdentityTopUpDidComplete.announcing(
            walletId: walletId, network: .testnet, identityId: identityId,
            suppliedCredits: 1_000_000_000, origin: .registration, center: center, inFlight: inFlight, topUp)
    }

    private var key: IdentityTopUpsInFlight.Key {
        .init(walletId: walletId, network: .testnet, identityId: identityId)
    }

    /// The event carries the transition's own balance and what it was handed,
    /// not a delta over the whole top-up: a spend from elsewhere during it
    /// would cut that delta (review-2026-11-11-r1 S1).
    func testSuccessfulTopUpPostsOneEventWithItsBalanceAndSuppliedCredits() {
        let events = announced(balanceAfter: 2_958_500_000, suppliedCredits: 1_000_000_000)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.balanceAfter, 2_958_500_000)
        XCTAssertEqual(events.first?.suppliedCredits, 1_000_000_000)
        XCTAssertEqual(events.first?.identityId, identityId)
        XCTAssertEqual(events.first?.walletId, walletId)
        XCTAssertEqual(events.first?.network, .testnet)
    }

    func testCancelledOrFailedTopUpPostsNothing() {
        XCTAssertTrue(announced(balanceAfter: nil, suppliedCredits: 1_000_000_000).isEmpty)
    }

    // MARK: The credits each funding source hands to the identity

    /// The Shielded route unshields the whole amount but claims it into the
    /// identity less the fee headroom, which stays at the wallet's Platform
    /// address. Announcing the whole amount would let the watcher absorb up to
    /// the headroom of a Payer's credits with no Receipt.
    func testShieldedTopUpSuppliesTheAmountLessTheFeeHeadroom() {
        let amountDuffs: UInt64 = 5_000_000
        let credits = amountDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff
        XCTAssertEqual(
            IdentityTopUpViewModel.suppliedCredits(amountDuffs: amountDuffs, source: .shielded),
            credits - PlatformPaymentIdentityFundingPolicy.feeHeadroomCredits)
    }

    func testPlatformAndTransparentTopUpsSupplyTheWholeAmount() {
        let amountDuffs: UInt64 = 5_000_000
        let credits = amountDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff
        XCTAssertEqual(IdentityTopUpViewModel.suppliedCredits(amountDuffs: amountDuffs, source: .platform), credits)
        XCTAssertEqual(IdentityTopUpViewModel.suppliedCredits(amountDuffs: amountDuffs, source: .transparent), credits)
    }

    // MARK: The coordinator's top-ups (registration shortfall, name purchase)

    func testATopUpThatReturnsAnnouncesItsBalanceAndPassesItOn() async throws {
        let after = try await announcing { 2_958_500_000 }
        XCTAssertEqual(after, 2_958_500_000)
        XCTAssertEqual(events.map(\.balanceAfter), [2_958_500_000])
        XCTAssertEqual(events.first?.identityId, identityId)
    }

    func testATopUpThatThrowsAnnouncesNothing() async {
        do {
            _ = try await announcing { throw Refused.byPlatform }
            XCTFail("The refusal must reach the caller")
        } catch {
            XCTAssertEqual(error as? Refused, .byPlatform)
        }
        XCTAssertTrue(events.isEmpty)
    }

    /// The watch holds its Receipt while the top-up runs (review-2026-11-10-r3 Q1).
    func testATopUpIsInFlightOnlyWhileItRuns() async throws {
        var runningDuringTopUp = false
        _ = try await announcing {
            runningDuringTopUp = inFlight.contains(key)
            return 2_958_500_000
        }
        XCTAssertTrue(runningDuringTopUp)
        XCTAssertFalse(inFlight.contains(key))
    }

    func testATopUpThatThrowsIsNoLongerInFlight() async {
        _ = try? await announcing { throw Refused.byPlatform }
        XCTAssertFalse(inFlight.contains(key))
    }

    func testTwoTopUpsOfOneIdentityStayInFlightUntilBothEnd() {
        inFlight.begin(key)
        inFlight.begin(key)
        inFlight.end(key)
        XCTAssertTrue(inFlight.contains(key))
        inFlight.end(key)
        XCTAssertFalse(inFlight.contains(key))
    }

    func testANotificationOfAnotherNameIsNotAnEvent() {
        XCTAssertNil(IdentityTopUpDidComplete(notification: Notification(name: .init("Other"))))
    }

    // MARK: - A top-up the holder made

    func testOnlyACompletedTopUpTheHolderMadeAlsoPostsTheHolderEvent() async throws {
        // Each holder event as its wallet, network and identity.
        var holder: [String] = []
        let observer = center.addObserver(forName: HolderIdentityTopUpDidComplete.name, object: nil, queue: nil) {
            if let event = HolderIdentityTopUpDidComplete(notification: $0) {
                holder.append("\(event.walletId.hexEncodedString())/\(event.network)/\(event.identityId.hexEncodedString())")
            }
        }
        defer { center.removeObserver(observer) }
        let network = IdentityShieldedScope.networkKey(.testnet)
        let expected = "\(walletId.hexEncodedString())/\(network)/\(identityId.hexEncodedString())"
        let origins: [IdentityTopUpDidComplete.Origin] = [.holderTopUp, .holderSend, .holderResume, .registration,
                                                          .namePurchase]
        for origin in origins {
            holder.removeAll()
            IdentityTopUpDidComplete.announce(balanceAfter: 5, suppliedCredits: 5, walletId: walletId,
                                              network: .testnet, identityId: identityId, origin: origin, center: center)
            XCTAssertEqual(holder, origin.isHolders ? [expected] : [], "\(origin)")
            holder.removeAll()
            IdentityTopUpDidComplete.announceWithoutBalance(walletId: walletId, network: network,
                                                            identityId: identityId, origin: origin, center: center)
            XCTAssertEqual(holder, origin.isHolders ? [expected] : [], "\(origin), no balance")
        }
        XCTAssertEqual(origins.filter(\.isHolders), [.holderTopUp, .holderSend, .holderResume])
        // A failed or cancelled top-up posts nothing.
        holder.removeAll()
        IdentityTopUpDidComplete.announce(balanceAfter: nil, suppliedCredits: 5, walletId: walletId, network: .testnet,
                                          identityId: identityId, origin: .holderTopUp, center: center)
        _ = try? await IdentityTopUpDidComplete.announcing(
            walletId: walletId, network: .testnet, identityId: identityId, suppliedCredits: 5, origin: .holderSend,
            center: center, inFlight: inFlight) { throw Refused.byPlatform }
        XCTAssertEqual(holder, [], "a failed top-up posted a holder event")
        _ = try await IdentityTopUpDidComplete.announcing(
            walletId: walletId, network: .testnet, identityId: identityId, suppliedCredits: 5, origin: .holderSend,
            center: center, inFlight: inFlight) { 7 }
        XCTAssertEqual(holder, [expected])
    }

    /// Every SDK call that raises an identity's credits runs inside `IdentityTopUpDidComplete.announcing` (which names
    /// its origin), or is listed here, by file and call, with the reason it does not announce there.
    func testEveryTopUpCallOfTheAppAnnouncesItsOriginOrIsListed() throws {
        let calls = ["topUpIdentityWithFunding(", "topUpIdentityFromAddresses(", "shieldedIdentityTopUpFromPool(",
                     "resumeTopUpWithAssetLock(", "topUpExternalIdentityWithFunding(", "resumeTopUpToRecordedRecipient("]
        let unannounced: [String: [String: Int]] = [
            // `IdentityTopUpViewModel.executeTopUp`'s Core route, inside `topUp` (`.holderTopUp`); and
            // `IdentityTopUpFromAddresses.recordedTopUp`, reached from that `topUp` and from `IdentityCreditsTopUp`, whose
            // callers announce (the view model with `.holderTopUp`, the Platform Send with `.holderSend`).
            "SDKIdentityProfileSheet.swift": ["topUpIdentityWithFunding(": 1, "topUpIdentityFromAddresses(": 1],
            // The pool Send announces with `announceWithoutBalance(.holderSend)` after the call; the SDK protocol
            // forwarder only passes the call on.
            "ShieldedTransferCoordinator.swift": ["shieldedIdentityTopUpFromPool(": 3],
            // Someone else's identity: nothing of this wallet reads it.
            "ExternalSendExecutor.swift": ["topUpExternalIdentityWithFunding(": 1],
            // The holder's resumes without a balance to announce (no lock row; a lock that records its identity)
            // announce with `announceWithoutBalance(.holderResume)` after the call.
            "AssetLockRecoveryService.swift": ["resumeTopUpWithAssetLock(": 1, "resumeTopUpToRecordedRecipient(": 1],
        ]
        var found: [String: [String: Int]] = [:]
        for (name, lines) in try sourceFiles() {
            for (index, line) in lines.enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                guard !code.hasPrefix("//"), !code.hasPrefix("func "),
                      let call = calls.first(where: { code.contains("." + $0) }) else { continue }
                // Inside an `announcing` closure: the closure opens on one of the few lines before the call.
                let opened = lines[max(0, index - 8)..<index].contains { $0.contains("IdentityTopUpDidComplete.announcing(") }
                if !opened { found[name, default: [:]][call, default: 0] += 1 }
            }
        }
        XCTAssertEqual(found, unannounced, "a top-up call that neither announces its origin nor is listed")
    }

    /// Each announcing site names the origin it is: only the holder's Top Up and Sends bring the publish's retry.
    func testEachAnnouncingSiteNamesItsOrigin() throws {
        let files = try sourceFiles()
        func origins(_ name: String) -> [String] {
            (files[name] ?? []).compactMap { line in
                line.range(of: #"origin: \.[a-zA-Z]+"#, options: .regularExpression).map { String(line[$0]) }
            }
        }
        XCTAssertEqual(origins("SDKIdentityProfileSheet.swift"), ["origin: .holderTopUp"])
        XCTAssertEqual(origins("ExternalSendExecutor.swift"), ["origin: .holderSend", "origin: .holderSend"])
        XCTAssertEqual(origins("ShieldedTransferCoordinator.swift"), ["origin: .holderSend"])
        XCTAssertEqual(origins("DWIdentityRegistrationCoordinator.swift"),
                       ["origin: .registration", "origin: .registration", "origin: .namePurchase"])
        XCTAssertEqual(origins("AssetLockRecoveryService.swift"),
                       ["origin: .holderResume", "origin: .holderResume", "origin: .holderResume"])
    }

    /// The app's Swift sources by file name, as lines.
    private func sourceFiles() throws -> [String: [String]] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("DashWallet/Sources")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var files: [String: [String]] = [:]
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            files[url.lastPathComponent] = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
        }
        return files
    }
}
