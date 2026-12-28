//
//  MasternodeClaimableBalanceTests.swift
//  DashWalletTests
//

import SwiftDashSDK
import XCTest
@testable import dashpay

final class MasternodeClaimableBalanceTests: XCTestCase {
    private let identity = Data(repeating: 7, count: 32)
    private let other = Data(repeating: 9, count: 32)

    func testAnIdentityWithABalanceReportsItsCredits() {
        XCTAssertEqual(MasternodeClaimableBalance.resolve([identity: 1_500], identityId: identity), .credits(1_500))
        XCTAssertEqual(MasternodeClaimableBalance.resolve([identity: 0], identityId: identity), .credits(0))
    }

    func testAnIdentityTheReadDoesNotHoldHasNoPlatformIdentity() {
        XCTAssertEqual(MasternodeClaimableBalance.resolve([:], identityId: identity), .noIdentity)
        XCTAssertEqual(MasternodeClaimableBalance.resolve([other: 1_500], identityId: identity), .noIdentity)
        let withoutBalance: [Data: UInt64?] = [identity: nil]
        XCTAssertEqual(MasternodeClaimableBalance.resolve(withoutBalance, identityId: identity), .noIdentity)
    }

    // MARK: fetch

    private struct ReadFailure: Error {}

    func testFetchAsksForTheOneIdentityAndReportsTheCreditsItHolds() throws {
        var asked: [[Data]] = []
        let balance = try MasternodeClaimableBalance.fetch(identityId: identity) { ids in
            asked.append(ids)
            return [identity: 1_500]
        }
        XCTAssertEqual(balance, .credits(1_500))
        XCTAssertEqual(asked, [[identity]])
    }

    func testFetchReportsNoIdentityWhenTheReadAnswersWithoutABalance() throws {
        XCTAssertEqual(try MasternodeClaimableBalance.fetch(identityId: identity) { _ in [:] }, .noIdentity)
        XCTAssertEqual(try MasternodeClaimableBalance.fetch(identityId: identity) { _ in [identity: nil] }, .noIdentity)
        XCTAssertEqual(try MasternodeClaimableBalance.fetch(identityId: identity) { _ in [other: 1_500] }, .noIdentity)
    }

    func testFetchLetsAFailedReadThroughRatherThanReportingNoIdentity() {
        XCTAssertThrowsError(try MasternodeClaimableBalance.fetch(identityId: identity) { _ in throw ReadFailure() }) { error in
            XCTAssertTrue(error is ReadFailure, "\(error)")
        }
    }
}

final class OwnerWithdrawalRefusalTests: XCTestCase {
    private let differs = "Invalid identity data: Platform would pay a different script than the registered masternode payout"

    func testADifferentPayoutScriptSaysItDoesNotMatchTheRegistration() {
        let message = OwnerWithdrawalRefusal.message(for: PlatformWalletError.unknown(differs))
        XCTAssertEqual(message?.contains("doesn't match the node's registration"), true)
        XCTAssertEqual(message?.contains("Nothing was sent"), true)
    }

    func testAPayoutThatCannotBeVerifiedDoesNotClaimItChanged() {
        for error in [
            PlatformWalletError.invalidParameter(
                "Invalid parameter: cannot verify an owner withdrawal without a single registered payout script"),
            PlatformWalletError.unknown("Invalid identity data: Platform has no usable payout key for this masternode"),
        ] {
            let message = OwnerWithdrawalRefusal.message(for: error)
            XCTAssertEqual(message?.contains("couldn't be verified"), true, "\(error)")
            XCTAssertEqual(message?.contains("Nothing was sent"), true, "\(error)")
        }
    }

    func testAnUnconfirmedOutcomeNeverSaysNothingWasSent() {
        XCTAssertNil(OwnerWithdrawalRefusal.message(for: PlatformWalletError.masternodeWithdrawalUnconfirmed(differs)))
    }

    func testAnyOtherFailureKeepsItsOwnMessage() {
        XCTAssertNil(OwnerWithdrawalRefusal.message(for: PlatformWalletError.unknown("masternode withdrawal failed: timeout")))
    }
}
