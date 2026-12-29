//
//  UnfinishedLocksRefusalTests.swift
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

/// A Core payment refused beside an earlier unfinished asset lock (code 132) sent nothing, in both classes the SDK
/// gives it: a registration comes back not sent, a top-up names the earlier lock as held.
@MainActor
final class UnfinishedLocksRefusalTests: XCTestCase {
    private typealias Coordinator = DWIdentityRegistrationCoordinator

    private static let walletId = Data(repeating: 7, count: 32)
    private static let identityId = Data(repeating: 9, count: 32)
    private static let first = outPoint(0x11, vout: 0)
    private static let second = outPoint(0x22, vout: 3)

    private static func outPoint(_ byte: UInt8, vout: UInt32) -> AssetLockBuiltOutPoint {
        // Not a palindrome, so a txid read in the wrong byte order fails the comparison.
        let txid = Data([byte, 0xfe] + Array(repeating: byte, count: 30))
        return AssetLockBuiltOutPoint(rawBytes: txid + withUnsafeBytes(of: vout.littleEndian) { Data($0) })!
    }

    private static let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: false)
    private static let held = PlatformPaymentClass(delivery: .lockHeld(first), isRetryable: false)

    private func refusal(_ payment: PlatformPaymentClass?) -> PlatformWalletError {
        .unfinishedAssetLocks(outPoints: [Self.first.outPointHex, Self.second.outPointHex], payment: payment)
    }

    /// Every class, and every wrapper a coordinator puts around it.
    private var allForms: [Error] {
        [Self.notSent, Self.held, nil].flatMap { payment -> [Error] in
            let bare = refusal(payment)
            return [
                bare, Coordinator.CoordinatorError.identityRegistration(bare),
                Coordinator.CoordinatorError.identityTopUp(bare), Coordinator.CoordinatorError.purchase(bare),
                Coordinator.identityTopUpFailure(bare),
            ]
        }
    }

    // MARK: - Reading the refusal

    func testTheRefusalNamesEveryLockThroughTheCoordinatorsWrappers() {
        for error in allForms {
            XCTAssertTrue(UnfinishedLocksRefusal.isRefusal(error), "\(error)")
            for payment in [UnfinishedLocksRefusal.Payment.registration, .topUp(identityId: Self.identityId)] {
                XCTAssertEqual(
                    UnfinishedLocksRefusal.refusal(in: error, payment: payment, walletId: Self.walletId),
                    UnfinishedLocksRefusal(
                        payment: payment, walletId: Self.walletId, outPoints: [Self.first, Self.second]),
                    "\(error)")
            }
        }
    }

    func testAnyOtherFailureIsNotTheRefusal() {
        let others: [Error] = [
            PlatformWalletError.walletOperation("x", payment: Self.held),
            PlatformWalletError.assetLockNotTracked("x"),
            Coordinator.CoordinatorError.platformWriteUnconfirmed,
            NSError(domain: "test", code: 132),
        ]
        for error in others {
            XCTAssertFalse(UnfinishedLocksRefusal.isRefusal(error), "\(error)")
            XCTAssertNil(UnfinishedLocksRefusal.refusal(in: error, payment: .registration, walletId: Self.walletId))
        }
    }

    /// The locks are acknowledged all or none, so a list that cannot be read whole is no list. It stays a refusal
    /// that sent nothing.
    func testAListThatCannotBeReadWholeNamesNoLocks() {
        for named in [[], ["aa:0"], [Self.first.outPointHex, "aa:0"]] {
            let error = PlatformWalletError.unfinishedAssetLocks(outPoints: named, payment: Self.notSent)
            XCTAssertNil(UnfinishedLocksRefusal.refusal(in: error, payment: .registration, walletId: Self.walletId))
            XCTAssertTrue(UnfinishedLocksRefusal.isRefusal(error))
        }
    }

    /// The SDK's reading of `<txid>:<vout>` and the app's own give the same outpoint.
    func testTheSDKReadsAnOutPointAsTheAppDoes() throws {
        for outPoint in [Self.first, Self.second] {
            let sdk = try XCTUnwrap(AssetLockBuiltOutPoint(outPointHex: outPoint.outPointHex))
            let app = try XCTUnwrap(Coordinator.parseOutPointHex(outPoint.outPointHex))
            XCTAssertEqual(sdk, outPoint)
            XCTAssertEqual(sdk.txid, app.txidWire)
            XCTAssertEqual(sdk.vout, app.vout)
        }
    }

    // MARK: - Nothing was sent

    func testTheRefusalProvesNothingWasSentInEveryClass() {
        for error in allForms {
            XCTAssertTrue(SpendFailureProof.sentNothing(error, afterSpendCall: true), "\(error)")
            XCTAssertFalse(IdentityTopUpViewModel.isOutcomeUnknown(error), "\(error)")
        }
    }

    func testSendReportsItNotSentWithItsReason() {
        for payment in [Self.notSent, Self.held, nil] {
            guard case .notSent(let reason) = SendOutcome(error: refusal(payment)) else {
                XCTFail("\(String(describing: payment))")
                continue
            }
            XCTAssertEqual(reason, .earlierPaymentUnfinished(nil))
        }
    }

    /// The lock a refused top-up names is an earlier one, so the send built none and holds none.
    func testARefusedCoreSendToAnIdentityHoldsNoLock() {
        for payment in [Self.notSent, Self.held] {
            XCTAssertFalse(LiveCoreTwoStepSend.lockMayExist(after: refusal(payment)))
            XCTAssertNil(LiveCoreTwoStepSend.externalLockHeld(
                after: refusal(payment), built: nil,
                fundingTypeRaw: LiveCoreTwoStepSend.unboundIdentityTopUpFundingType))
            guard case .failed(let error, let recorded) = LiveCoreTwoStepSend.identityTopUpFailure(after: refusal(payment))
            else { return XCTFail() }
            XCTAssertTrue(UnfinishedLocksRefusal.isRefusal(error))
            XCTAssertFalse(recorded)
        }
    }

    /// Send keeps the identity the refusal alone does not name, so its warning can finish or pay beside the locks.
    func testARefusedCoreSendCarriesItsIdentityToTheOutcome() throws {
        let expected = UnfinishedLocksRefusal(
            payment: .topUp(identityId: Self.identityId), walletId: Self.walletId, outPoints: [Self.first, Self.second])
        let result = try XCTUnwrap(LiveCoreTwoStepSend.refusedBesideUnfinishedLocks(
            after: refusal(Self.held), identityId: Self.identityId, walletId: Self.walletId))
        guard case .failed(let error, let recorded) = result else { return XCTFail("\(result)") }
        XCTAssertFalse(recorded)
        guard case .notSent(.earlierPaymentUnfinished(let carried)) = SendOutcome(error: error) else {
            return XCTFail("\(SendOutcome(error: error))")
        }
        XCTAssertEqual(carried, expected)
        XCTAssertNil(LiveCoreTwoStepSend.refusedBesideUnfinishedLocks(
            after: PlatformWalletError.assetLockNotTracked("x"), identityId: Self.identityId, walletId: Self.walletId))
    }

    // MARK: - The lock a registration finishes

    /// The lock the user chose is finished, not the one the wallet's own lookup finds; without a choice the lookup decides.
    @MainActor
    func testARegistrationFinishesTheLockTheUserChose() {
        let found = Coordinator.RegistrationRecoveryLock(outPointHex: Self.second.outPointHex, statusRaw: 3)
        var lookups = 0
        let lookup = { () -> Coordinator.RegistrationRecoveryLock? in lookups += 1; return found }

        let chosen = Coordinator.registrationRecoveryLock(resuming: Self.first, lookup: lookup)
        XCTAssertEqual(chosen?.outPointHex, Self.first.outPointHex)
        XCTAssertNil(chosen?.statusRaw)
        XCTAssertEqual(lookups, 0)

        XCTAssertEqual(
            Coordinator.registrationRecoveryLock(resuming: nil, lookup: lookup)?.outPointHex, Self.second.outPointHex)
        XCTAssertEqual(lookups, 1)
    }

    // MARK: - Words

    func testEveryScreenSaysThatAnEarlierPaymentIsUnfinished() {
        let sentence = NotSentReason.earlierPaymentUnfinished(nil).localizedMessage
        XCTAssertTrue(sentence.contains("was not sent"), sentence)
        XCTAssertNotEqual(sentence, NotSentReason.earlierPaymentPending.localizedMessage)
        for error in allForms {
            XCTAssertEqual(PlatformRefusal.text(for: AssetLockInputLimit.innermost(error)), sentence)
        }
        for wrapped in [Coordinator.CoordinatorError.identityRegistration(refusal(Self.notSent)),
                        .identityTopUp(refusal(Self.held))] {
            XCTAssertEqual(wrapped.errorDescription, sentence)
            XCTAssertFalse(wrapped.isSubmissionUnconfirmed)
        }
    }
}
