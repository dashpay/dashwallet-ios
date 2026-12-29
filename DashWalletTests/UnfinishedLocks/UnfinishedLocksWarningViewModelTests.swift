//
//  UnfinishedLocksWarningViewModelTests.swift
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

/// The warning in place of a payment refused beside unfinished asset locks: what each lock can do, Finish and Pay anyway.
@MainActor
final class UnfinishedLocksWarningViewModelTests: XCTestCase {
    private final class FakeResumer: HeldAssetLockResuming {
        var result: Result<AssetLockRecoveryService.Outcome, Error> = .success(.completed)
        private(set) var resumed: [HeldAssetLock] = []
        /// Runs inside `resume`, before it answers.
        var onResume: (() -> Void)?

        func resume(_ lock: HeldAssetLock) async throws -> AssetLockRecoveryService.Outcome {
            resumed.append(lock)
            onResume?()
            return try result.get()
        }
    }

    private let identityId = Data(repeating: 9, count: 32)
    private let source = FakeUnfinishedLocks()
    private let resumer = FakeResumer()
    private var running: Set<AssetLockBuiltOutPoint> = []
    private var walletIsRunning = true
    private var payments = 0
    private var registrationsFinished: [AssetLockBuiltOutPoint] = []

    private var topUp: UnfinishedAssetLock.Action { .topUpIdentity(identityId: identityId) }

    private func outPoints(_ bytes: UInt8...) -> [AssetLockBuiltOutPoint] { bytes.map(FakeUnfinishedLocks.outPoint) }

    private func makeViewModel(
        _ payment: UnfinishedLocksRefusal.Payment? = nil, naming named: [AssetLockBuiltOutPoint]? = nil,
        finishesRegistrations: Bool = true
    ) -> UnfinishedLocksWarningViewModel {
        UnfinishedLocksWarningViewModel(
            refusal: .init(
                payment: payment ?? .topUp(identityId: identityId), walletId: Data(repeating: 7, count: 32),
                outPoints: named ?? outPoints(1)),
            actions: .init(
                finishRegistration: finishesRegistrations ? { [unowned self] in registrationsFinished.append($0) } : nil,
                payAgain: { [unowned self] in payments += 1 }),
            resumer: resumer,
            source: { [unowned self] in walletIsRunning ? source : nil },
            isRunning: { [unowned self] in running.contains($0.outPoint) })
    }

    // MARK: - Rows

    func testOnlyTheLocksTheRefusalNamesAreShownInItsOrder() async {
        source.listed = [1, 2, 3].map { FakeUnfinishedLocks.lock($0, topUp) }
        let viewModel = makeViewModel(naming: outPoints(3, 1))
        XCTAssertFalse(viewModel.hasRead)
        await viewModel.read()
        XCTAssertTrue(viewModel.hasRead)
        XCTAssertEqual(viewModel.rows.map(\.outPoint), outPoints(3, 1))
    }

    func testWhatEachLockCanDo() async {
        let pinned = DWIdentityRegistrationCoordinator.pinnedIdentityIndex
        let cases: [(UnfinishedAssetLock.Action, UnfinishedLocksWarningViewModel.Step)] = [
            (topUp, .finish),
            (.registerIdentity(identityIndex: pinned), .finish),
            (.registerIdentity(identityIndex: pinned + 1), .none),
            (.registrationSlotTaken(identityIndex: pinned), .none),
            (.loadIdentity(identityIndex: pinned), .none),
            (.assignRecipient, .none),
        ]
        for (action, step) in cases {
            source.listed = [FakeUnfinishedLocks.lock(1, action)]
            let viewModel = makeViewModel()
            await viewModel.read()
            XCTAssertEqual(viewModel.rows.map(\.step), [step], "\(action)")
            XCTAssertFalse(viewModel.allFinished, "\(action)")

            running = Set(outPoints(1))
            await viewModel.read()
            XCTAssertEqual(viewModel.rows.map(\.step), [.wait], "\(action), the app is paying with it")
            running = []
        }
    }

    /// Where no registration waits for the lock (My Profile, Send, Transfer), none is offered.
    func testARegistrationIsFinishedOnlyWhereOneCanStart() async {
        source.listed = [FakeUnfinishedLocks.lock(
            1, .registerIdentity(identityIndex: DWIdentityRegistrationCoordinator.pinnedIdentityIndex))]
        let viewModel = makeViewModel(.registration, finishesRegistrations: false)
        await viewModel.read()
        XCTAssertEqual(viewModel.rows.map(\.step), [.none])
    }

    func testAListThatCannotBeReadSaysNothingAboutTheLocks() async {
        source.listFailure = PlatformWalletError.walletOperation("x", payment: nil)
        let viewModel = makeViewModel()
        await viewModel.read()
        XCTAssertEqual(viewModel.rows.map(\.step), [.unknown])
        XCTAssertFalse(viewModel.allFinished)

        walletIsRunning = false
        await viewModel.read()
        XCTAssertEqual(viewModel.rows.map(\.step), [.unknown], "another wallet runs now")
    }

    /// Once every named lock left the list, the words change; one that is still there keeps them.
    func testAllFinishedOnceEveryNamedLockLeftTheList() async {
        source.listed = [FakeUnfinishedLocks.lock(2, topUp)]
        let viewModel = makeViewModel(naming: outPoints(1, 2))
        let title = viewModel.title
        await viewModel.read()
        XCTAssertFalse(viewModel.allFinished)
        XCTAssertEqual(viewModel.title, title)

        source.listed = []
        await viewModel.read()
        XCTAssertTrue(viewModel.allFinished)
        XCTAssertNotEqual(viewModel.title, title)
    }

    // MARK: - Finish

    func testFinishResumesTheLockByItsFundingType() async throws {
        source.listed = [FakeUnfinishedLocks.lock(1, topUp, fundingType: .identityTopUpNotBound)]
        let viewModel = makeViewModel()
        await viewModel.read()
        resumer.onResume = { [source] in source.listed = [] }
        await viewModel.finish(try XCTUnwrap(viewModel.rows.first))

        let outPoint = FakeUnfinishedLocks.outPoint(1)
        XCTAssertEqual(
            resumer.resumed, [HeldAssetLock(fundingTypeRaw: 2, txidWire: outPoint.txid, vout: outPoint.vout)])
        XCTAssertTrue(viewModel.allFinished)
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertNil(viewModel.activity)
        XCTAssertEqual(payments, 0, "a Finish pays nothing new")
    }

    func testFinishHandsARegistrationItsLock() async throws {
        source.listed = [FakeUnfinishedLocks.lock(
            1, .registerIdentity(identityIndex: DWIdentityRegistrationCoordinator.pinnedIdentityIndex),
            fundingType: .identityRegistration)]
        let viewModel = makeViewModel(.registration)
        await viewModel.read()
        await viewModel.finish(try XCTUnwrap(viewModel.rows.first))
        XCTAssertEqual(registrationsFinished, outPoints(1))
        XCTAssertTrue(resumer.resumed.isEmpty)
        XCTAssertEqual(payments, 0)
    }

    func testAFinishThatFailedKeepsPayAnyway() async throws {
        let failures: [Error] = [
            AssetLockRecoveryService.RecoveryError.inProgress("Busy"),
            PlatformWalletError.walletOperation("x", payment: nil),
            PlatformWalletError.assetLockNotTracked("x"),
        ]
        for failure in failures {
            source.listed = [FakeUnfinishedLocks.lock(1, topUp)]
            resumer.result = .failure(failure)
            let viewModel = makeViewModel()
            await viewModel.read()
            await viewModel.finish(try XCTUnwrap(viewModel.rows.first))
            XCTAssertNotNil(viewModel.errorMessage, "\(failure)")
            XCTAssertNil(viewModel.activity)
            XCTAssertEqual(viewModel.rows.map(\.step), [.finish])

            payments = 0
            await viewModel.payAnyway()
            XCTAssertEqual(payments, 1, "\(failure)")
            XCTAssertNil(viewModel.errorMessage)
        }
    }

    func testACancelledPromptSaysNothing() async throws {
        source.listed = [FakeUnfinishedLocks.lock(1, topUp)]
        resumer.result = .failure(DWIdentityAuthorizer.AuthError.cancelled)
        let viewModel = makeViewModel()
        await viewModel.read()
        await viewModel.finish(try XCTUnwrap(viewModel.rows.first))
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertNil(viewModel.infoMessage)
        XCTAssertNil(viewModel.activity)
    }

    // MARK: - Pay anyway

    func testOneTapAgreesToEveryLockAndPaysOnce() async {
        source.listed = [1, 2].map { FakeUnfinishedLocks.lock($0, topUp) }
        let viewModel = makeViewModel(naming: outPoints(1, 2))
        await viewModel.payAnyway()
        XCTAssertEqual(payments, 0, "nothing is offered before the locks were read")

        await viewModel.read()
        await viewModel.payAnyway()
        XCTAssertEqual(source.acknowledged, outPoints(1, 2))
        XCTAssertEqual(payments, 1)
        XCTAssertNil(viewModel.activity)
    }

    /// A lock used since the sheet read it stops the payment. The rows are read again, so the next tap is about what
    /// the sheet shows then.
    func testAStoppedPaymentReadsTheLocksAgain() async {
        source.listed = [FakeUnfinishedLocks.lock(1, topUp)]
        let viewModel = makeViewModel()
        await viewModel.read()
        source.listed = []
        source.acknowledgeFailures = [FakeUnfinishedLocks.outPoint(1): PlatformWalletError.assetLockAlreadyConsumed("x")]
        await viewModel.payAnyway()
        XCTAssertEqual(payments, 0)
        XCTAssertEqual(
            viewModel.errorMessage, UnfinishedLocksAcknowledgement.EarlierPaymentUsed().localizedDescription)
        XCTAssertEqual(source.reads, 2)
        XCTAssertTrue(viewModel.allFinished)

        await viewModel.payAnyway()
        XCTAssertEqual(payments, 1, "the sheet has shown it as finished")
    }

    func testAWalletThatIsGonePaysNothing() async {
        source.listed = [FakeUnfinishedLocks.lock(1, topUp)]
        let viewModel = makeViewModel()
        await viewModel.read()
        walletIsRunning = false
        await viewModel.payAnyway()
        XCTAssertEqual(payments, 0)
        XCTAssertNotNil(viewModel.errorMessage)
        XCTAssertTrue(source.acknowledged.isEmpty)
    }
}
