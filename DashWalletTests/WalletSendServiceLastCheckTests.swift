//
//  WalletSendServiceLastCheckTests.swift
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

@testable import dashpay
import SwiftDashSDK
import XCTest

/// The caller's last check between the PIN and the broadcast, and what a send that has one reports when the
/// broadcast throws: only what is known not to have been sent is a failure, everything else is unknown.
final class WalletSendServiceLastCheckTests: XCTestCase {
    private struct Refused: Error, Equatable {}

    /// What happened, in order.
    private final class Steps {
        var names: [String] = []
        var broadcasts: Int { names.filter { $0 == "broadcast" }.count }
    }

    private let txid = String(repeating: "c1", count: 32)
    private var steps = Steps()

    override func setUp() {
        super.setUp()
        steps = Steps()
    }

    private func prepared(ensureOnline: @escaping () throws -> Void = {},
                          _ outcome: @escaping () throws -> CoreTransactionBroadcastOutcome) -> PreparedStandardSend {
        let steps = steps
        return PreparedStandardSend(
            txData: Data([0x01]), txHash: Data([UInt8](0 ..< 32)), fee: 226,
            address: "ybt3gVM6cM9WprG7bRTMst1YR2GnAbWGLr", amount: 100_000,
            ensureOnlineAction: ensureOnline,
            broadcastAction: {
                steps.names.append("broadcast")
                return try outcome()
            })
    }

    private func finish(_ send: PreparedStandardSend, authorizing: Error? = nil,
                        lastCheck: WalletSendService.LastSendCheck?) async throws -> Data {
        let steps = steps
        return try await WalletSendService.finish(send, lastCheck: lastCheck, authorize: {
            steps.names.append("pin")
            if let authorizing { throw authorizing }
        })
    }

    /// An error of `WalletSendService` by its stable code: 1 the PIN was cancelled, 8 offline.
    private func sendError(_ code: Int) -> NSError {
        NSError(domain: "org.dashfoundation.dash.wallet-send-service", code: code)
    }

    private var passingCheck: WalletSendService.LastSendCheck {
        let steps = steps
        return .init(beforeBroadcast: { _ in steps.names.append("check") })
    }

    private func failure(_ block: () async throws -> Data) async -> Error? {
        do {
            _ = try await block()
            XCTFail("the send reported an accepted broadcast")
            return nil
        } catch {
            return error
        }
    }

    // MARK: - The order of the steps

    func testTheCheckRunsAfterThePINWithTheTxidThatIsThenBroadcast() async throws {
        let send = prepared { [txid] in .accepted(txid: txid) }
        var checked: [Data] = []
        let steps = steps
        let returned = try await finish(send, lastCheck: .init(beforePrompt: {
            steps.names.append("beforePrompt")
        }, beforeBroadcast: { txidWire in
            steps.names.append("check")
            checked.append(txidWire)
        }))
        XCTAssertEqual(steps.names, ["beforePrompt", "pin", "check", "broadcast"])
        XCTAssertEqual(checked, [send.txidWire])
        XCTAssertEqual(returned, send.txidWire)
    }

    func testACancelledPINRunsNoCheckAndNoBroadcast() async {
        let cancelled = sendError(1)
        let send = prepared { [txid] in .accepted(txid: txid) }
        let error = await failure { try await finish(send, authorizing: cancelled, lastCheck: passingCheck) }
        XCTAssertEqual(steps.names, ["pin"])
        XCTAssertTrue(WalletSendService.isAuthenticationCancelledError((error ?? Refused()) as NSError))
    }

    func testARefusalBeforeThePromptAsksNoPINAndBroadcastsNothing() async {
        let send = prepared { [txid] in .accepted(txid: txid) }
        let check = WalletSendService.LastSendCheck(beforePrompt: { throw Refused() }, beforeBroadcast: { _ in })
        let error = await failure { try await finish(send, lastCheck: check) }
        XCTAssertTrue(error is Refused)
        XCTAssertEqual(steps.names, [])
    }

    func testARefusingCheckIsThrownAsItIsAndNothingIsBroadcast() async {
        let send = prepared { [txid] in .accepted(txid: txid) }
        let refusing = WalletSendService.LastSendCheck(beforeBroadcast: { _ in throw Refused() })
        let error = await failure { try await finish(send, lastCheck: refusing) }
        XCTAssertTrue(error is Refused)
        XCTAssertEqual(steps.broadcasts, 0)
    }

    // MARK: - Known not sent

    private func assertNotSent(_ send: PreparedStandardSend, broadcasts: Int = 1,
                               file: StaticString = #filePath, line: UInt = #line) async {
        let error = await failure { try await finish(send, lastCheck: passingCheck) }
        XCTAssertNotNil(error, file: file, line: line)
        XCTAssertFalse(error is WalletSendService.BroadcastOutcomeUnknown, "\(String(describing: error))",
                       file: file, line: line)
        XCTAssertEqual(steps.broadcasts, broadcasts, file: file, line: line)
    }

    func testGoingOfflineAfterTheCheckIsNotSent() async {
        let offline = sendError(8)
        let send = prepared(ensureOnline: { throw offline }, { [txid] in .accepted(txid: txid) })
        await assertNotSent(send, broadcasts: 0)
    }

    func testAnotherWalletOrNoWalletAfterTheCheckIsNotSent() async {
        await assertNotSent(prepared { throw SwiftDashSDKTransactionSender.SendError.signerChanged })
        steps.names = []
        await assertNotSent(prepared { throw SwiftDashSDKTransactionSender.SendError.walletNotReady("") })
    }

    /// The SDK gives such an error no class; what it says in words stays as it was.
    func testAnSDKErrorBeforeTheSubmitIsNotSent() async {
        let sdk = PlatformWalletError.walletOperation("no handle", payment: nil)
        await assertNotSent(prepared { try SwiftDashSDKTransactionSender.beforeSubmit { throw sdk } })
        XCTAssertEqual(SwiftDashSDKTransactionSender.SendError.failedBeforeSubmit(sdk).localizedDescription,
                       sdk.localizedDescription)
    }

    /// Each of these comes before the SDK takes the transaction (the send slot, a stopping wallet, a dust output): a
    /// payment whose txid is written already must be taken back, not kept as an unknown outcome (AC-12).
    func testASlotRefusalAStoppingWalletAndADustOutputAreNotSent() async {
        for code in [WalletSendService.ErrorCode.sendInFlight, .walletStopping] {
            let refusal = sendError(code.rawValue)
            await assertNotSent(prepared { throw refusal })
            steps.names = []
        }
        await assertNotSent(prepared { throw SwiftDashSDKTransactionSender.SendError.outputBelowMinimum })
    }

    func testARejectionIsNotSent() async {
        await assertNotSent(prepared { [txid] in .rejected(txid: txid, reason: "not started") })
    }

    func testAnSDKErrorOfTheClassNotSentIsNotSent() async {
        await assertNotSent(prepared {
            throw PlatformWalletError.walletOperation(
                "", payment: PlatformPaymentClass(delivery: .notSent, isRetryable: true))
        })
    }

    // MARK: - Unknown

    private func assertUnknown(_ send: PreparedStandardSend, file: StaticString = #filePath, line: UInt = #line) async {
        let error = await failure { try await finish(send, lastCheck: passingCheck) }
        guard let unknown = error as? WalletSendService.BroadcastOutcomeUnknown else {
            return XCTFail("\(String(describing: error))", file: file, line: line)
        }
        XCTAssertEqual(unknown.txidWire, send.txidWire, file: file, line: line)
        XCTAssertEqual(steps.broadcasts, 1, file: file, line: line)
    }

    func testNoAcceptanceInTimeIsUnknown() async {
        await assertUnknown(prepared { [txid] in .unknown(txid: txid, reason: "timeout") })
    }

    func testAnSDKErrorThatMayHaveBeenSentIsUnknown() async {
        await assertUnknown(prepared { throw PlatformWalletError.deserialization("", payment: .maybeSent) })
    }

    func testAnErrorOfNoClassIsUnknown() async {
        await assertUnknown(prepared { throw PlatformWalletError.walletOperation("", payment: nil) })
        steps.names = []
        await assertUnknown(prepared { throw Refused() })
    }

    // MARK: - Every other send

    func testASendWithNoCheckThrowsTheSameErrorsAsBefore() async {
        let error = await failure { try await finish(prepared { throw Refused() }, lastCheck: nil) }
        XCTAssertTrue(error is Refused)
        XCTAssertEqual(steps.names, ["pin", "broadcast"])
        let send = prepared { throw PlatformWalletError.deserialization("", payment: .maybeSent) }
        let sdk = await failure { try await finish(send, lastCheck: nil) }
        XCTAssertTrue(sdk is PlatformWalletError)
    }
}
