//
//  ProfileWrongVerbTests.swift
//  DashWalletTests
//

import SwiftDashSDK
import XCTest
@testable import dashpay

final class ProfileWrongVerbTests: XCTestCase {
    private func rejection(_ code: UInt32) -> PlatformWalletError {
        .consensusRejection(PlatformConsensusError(code: code, kind: .state), "reworded by Platform")
    }

    func testACreateRefusedForAnExistingProfileIsRetriedAsAnUpdate() {
        XCTAssertTrue(DWProfileUpdateCoordinator.isWrongVerb(rejection(40_105), preferCreate: true))
    }

    func testACreateRefusedWithoutACodeIsRetriedByItsText() {
        let undecoded = PlatformWalletError.unknown("Document abc has duplicate unique properties [\"$ownerId\"]")

        XCTAssertTrue(DWProfileUpdateCoordinator.isWrongVerb(undecoded, preferCreate: true))
        XCTAssertFalse(DWProfileUpdateCoordinator.isWrongVerb(undecoded, preferCreate: false))
        // A code that names another refusal wins over the text beside it.
        let other = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: 40_210, kind: .state), "duplicate unique")
        XCTAssertFalse(DWProfileUpdateCoordinator.isWrongVerb(other, preferCreate: true))
    }

    func testAnUpdateWithNoProfileIsRetriedAsACreate() {
        // The SDK's own refusal, raised before anything is broadcast.
        let local = PlatformWalletError.unknown("SDK error: SDK error: No existing profile document found to update")

        XCTAssertTrue(DWProfileUpdateCoordinator.isWrongVerb(local, preferCreate: false))
        XCTAssertTrue(DWProfileUpdateCoordinator.isWrongVerb(rejection(40_101), preferCreate: false))
        // A code that names another refusal wins over the text beside it.
        let other = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: 40_210, kind: .state), "No existing profile document found to update")
        XCTAssertFalse(DWProfileUpdateCoordinator.isWrongVerb(other, preferCreate: false))
    }

    func testARefusalThatMayHaveLandedNeverFlipsTheVerb() {
        // Rust's class wins over the code: a write that may have landed is never followed by a second signed one.
        let lock = AssetLockBuiltOutPoint(rawBytes: Data(repeating: 5, count: 36))
        let mayHaveLanded = [PlatformPaymentClass(delivery: .maybeSent, isRetryable: false)]
            + [lock.map { PlatformPaymentClass(delivery: .lockHeld($0), isRetryable: false) }].compactMap { $0 }
        XCTAssertEqual(mayHaveLanded.count, 2)
        for payment in mayHaveLanded {
            let create = PlatformWalletError.consensusRejection(
                PlatformConsensusError(code: 40_105, kind: .state), "reworded", payment: payment)
            let update = PlatformWalletError.consensusRejection(
                PlatformConsensusError(code: 40_101, kind: .state), "reworded", payment: payment)
            XCTAssertFalse(DWProfileUpdateCoordinator.isWrongVerb(create, preferCreate: true), "\(payment)")
            XCTAssertFalse(DWProfileUpdateCoordinator.isWrongVerb(update, preferCreate: false), "\(payment)")
        }
        let proved = PlatformWalletError.consensusRejection(
            PlatformConsensusError(code: 40_105, kind: .state), "reworded",
            payment: PlatformPaymentClass(delivery: .notSent, isRetryable: false))
        XCTAssertTrue(DWProfileUpdateCoordinator.isWrongVerb(proved, preferCreate: true))
    }

    func testTheRefusalOfOneVerbDoesNotFlipTheOther() {
        XCTAssertFalse(DWProfileUpdateCoordinator.isWrongVerb(rejection(40_105), preferCreate: false))
        XCTAssertFalse(DWProfileUpdateCoordinator.isWrongVerb(rejection(40_101), preferCreate: true))
        XCTAssertFalse(DWProfileUpdateCoordinator.isWrongVerb(
            PlatformWalletError.unknown("SDK error: SDK error: No existing profile document found to update"),
            preferCreate: true))
    }

    func testOtherFailuresAreNeverRetriedWithTheOppositeVerb() {
        let errors: [Error] = [
            PlatformWalletError.identityNotFound("Identity not found: abc"),
            PlatformWalletError.unknown("Wallet not found: abc"),
            rejection(40_210),
            SDKError.timeout("Timeout expired"),
            URLError(.notConnectedToInternet)
        ]
        for error in errors {
            XCTAssertFalse(DWProfileUpdateCoordinator.isWrongVerb(error, preferCreate: true), "\(error)")
            XCTAssertFalse(DWProfileUpdateCoordinator.isWrongVerb(error, preferCreate: false), "\(error)")
        }
    }

    func testAnUnconfirmedWriteIsNeverRetriedWithTheOppositeVerb() {
        // The first write may have landed; its diagnostic is not a verdict.
        let create = PlatformWalletError.transactionBroadcastUnconfirmed(
            "Document abc has duplicate unique properties [\"$ownerId\"]")
        let update = PlatformWalletError.transactionBroadcastUnconfirmed(
            "No existing profile document found to update")
        let sdk = SDKError.stateTransitionResultUnconfirmed("duplicate unique")

        XCTAssertFalse(DWProfileUpdateCoordinator.isWrongVerb(create, preferCreate: true))
        XCTAssertFalse(DWProfileUpdateCoordinator.isWrongVerb(update, preferCreate: false))
        XCTAssertFalse(DWProfileUpdateCoordinator.isWrongVerb(sdk, preferCreate: true))
    }
}
