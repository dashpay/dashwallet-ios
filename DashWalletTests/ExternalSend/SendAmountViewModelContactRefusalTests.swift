//
//  Created by Roman Chornyi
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

import Combine
@testable import dashpay
import XCTest

#if DASHPAY
/// Continue's refusals for a contact (AC-06, AC-07, AC-20): Confirm closes back onto Send, which shows the
/// refusal on its error line; a refusal Continue cannot help keeps Continue off for the rest of the screen.
@MainActor
final class SendAmountViewModelContactRefusalTests: XCTestCase {
    private final class Executor: ExternalSendExecuting {
        var refusal: ContactPrepareRefusal = .couldNotBeChecked

        func prepare(
            route: SendRoute, destination: Destination, amount: UInt64, isMax: Bool, sweepCredits: UInt64?,
            destinationOwner: CreditSendDestinationOwner
        ) async throws -> PreparedExternalSend {
            throw refusal
        }

        func authorize(_ prepared: PreparedExternalSend, promptOpens: @escaping @MainActor () -> Void) async
            -> ConfirmAuthorization {
            .authorized
        }
        func send(_ prepared: PreparedExternalSend) async -> SendOutcome { .sent }
        func discard(_ prepared: PreparedExternalSend) {}
    }

    @MainActor
    private final class Balances: ExternalSendBalanceReading {
        var value: UInt64 = 50_000_000
        private(set) var reads = 0

        func spendableBalance(of source: SendSource) async -> UInt64? {
            reads += 1
            return value
        }
    }

    private let balances = Balances()

    private final class Fees: SendFeeEstimating {
        func estimate(route: SendRoute, amount: UInt64) async -> SendFeeEstimate { .fee(114_141) }
    }

    private final class MaxPlanner: SendMaxPlanning {
        func maxPlan(route: SendRoute, destination: Destination, limit: SendFundingLimit) async -> SendMaxPlanResult { .unavailable(reason: nil) }
        func canFund(route: SendRoute, amount: UInt64, fee: UInt64?, isMax: Bool, limit: SendFundingLimit) async
            -> SendFundingCheck {
            .notChecked
        }
        func fundingLimit(route: SendRoute) async -> SendFundingLimit { .none }
    }

    private struct Converter: SendAmountConverting {
        func fiat(forDuffs duffs: UInt64) -> Decimal? { nil }
        func duffs(forFiat fiat: Decimal) -> UInt64? { nil }
        func fiatText(forDuffs duffs: UInt64) -> String? { nil }
        func fiatText(forCredits credits: UInt64) -> String? { nil }
    }

    private struct Identity: CurrentIdentityReading {
        func currentIdentity() async -> SelectSourceIdentity? { SelectSourceIdentity(id: "own", username: "me") }
    }

    @MainActor
    private final class NoPlanChecks: ContactSourcePlanChecking {
        func spendableCredits(route: SendRoute) async -> UInt64? { nil }
        func maxRefusal(route: SendRoute) async -> ContactPrepareRefusal? { nil }

        func outcome(route: SendRoute, amount: IdentityShieldedSpendAmount) async -> IdentityShieldedPlanOutcome? {
            nil
        }
    }

    private func destination() throws -> Destination {
        let contact = ContactItem.fixture(idByte: 0xC1, relationship: .established, username: "alice",
                                          createdAt: Date(timeIntervalSince1970: 1))
        return Destination(contact: try XCTUnwrap(ContactTarget(contact: contact)))
    }

    private func makeSend() throws -> SendAmountViewModel {
        SendAmountViewModel(
            destination: try destination(), pinnedSource: nil, balances: balances, feeEstimator: Fees(),
            maxPlanner: MaxPlanner(), converter: Converter(), currentIdentity: Identity(),
            initialRestoreSync: Just(false).eraseToAnyPublisher(),
            initialRestoreSyncNow: { false }, decimalSeparator: ".", contactSmallestFee: { nil },
            contactPlanChecks: NoPlanChecks())
    }

    // MARK: - Confirm hands the refusal back

    func testConfirmClosesBackOntoSendWithTheRefusal() async throws {
        let executor = Executor()
        executor.refusal = .notPublished
        let request = SendAmountRequest(route: .shieldedToContact, destination: try destination(), amount: 1_000_000,
                                        isMax: false, sweepCredits: nil, isOwnIdentityDestination: false)
        let confirm = ConfirmViewModel(request: request, recipient: nil, executor: executor, balances: balances,
                                       converter: Converter())
        var reasons: [ConfirmViewModel.BackToSend] = []
        confirm.onBackToSend = { reasons.append($0) }
        await confirm.start()
        XCTAssertEqual(reasons, [.contactRefused(.notPublished)])
    }

    // MARK: - Send shows it

    private struct Row {
        let refusal: ContactPrepareRefusal
        let text: String
        let canContinue: Bool

        init(_ refusal: ContactPrepareRefusal, _ text: String, _ canContinue: Bool) {
            self.refusal = refusal
            self.text = text
            self.canContinue = canContinue
        }
    }

    func testEachRefusalHasItsTextAndContinueState() async throws {
        let rows: [Row] = [
            Row(.notPublished, "This contact has not published a shielded address", true),
            Row(.couldNotBeChecked, "Could not be checked", true),
            Row(.belowPlanFee(feeCredits: 114_140_001),
                ContactPaymentMinimum.refusalAfterPlan(feeCredits: 114_140_001), true),
            Row(.notEstablished, "This contact can't be paid now. Nothing was sent.", false),
            Row(.usernameMoved, "This contact's username now belongs to someone else", false),
            Row(.nameGone, "This contact's username no longer exists. Trying again won't help.", false),
            Row(.earlierPaymentMayArrive,
                "Nothing was sent now. An earlier payment to this contact may still arrive. "
                    + "Check History before paying again.", false),
            Row(.notActiveOnNetwork,
                "Private payments to contacts aren't available on this network. Trying again won't help.", false)
        ]
        for row in rows {
            let send = try makeSend()
            await send.load()
            await send.setAmountText("0.01")
            send.confirmReportedContactRefusal(row.refusal)
            XCTAssertEqual(send.amountErrorMessage, row.text, "\(row.refusal)")
            XCTAssertEqual(send.isContinueEnabled, row.canContinue, "\(row.refusal)")
        }
    }

    func testARefusalContinueCannotHelpKeepsContinueOffForTheRestOfTheScreen() async throws {
        let send = try makeSend()
        await send.load()
        await send.setAmountText("0.01")
        send.confirmReportedContactRefusal(.usernameMoved)
        await send.setAmountText("0.02")
        XCTAssertFalse(send.isContinueEnabled)
        XCTAssertEqual(send.amountErrorMessage, "This contact's username now belongs to someone else")
    }

    /// SCR-04 «returned»: the plan changed after Confirm; the same amount is reviewed again, with no text.
    func testAChangedPlanReturnsWithTheSameAmountReadyToContinue() async throws {
        let send = try makeSend()
        await send.load()
        await send.setAmountText("0.01")
        let reads = balances.reads
        balances.value = 40_000_000
        await send.confirmReportedPlanChanged()
        XCTAssertGreaterThan(balances.reads, reads, "the balance is read again")
        XCTAssertEqual(send.sourceBalanceText, UInt64(40_000_000).formattedDashAmount)
        XCTAssertEqual(send.amountDuffs, 1_000_000)
        XCTAssertNil(send.amountErrorMessage)
        XCTAssertTrue(send.isContinueEnabled)
    }

    /// A refusal Continue can help is gone once a later Continue starts: a cancelled Confirm or Retry shows no old
    /// text.
    func testARefusalIsGoneOnceALaterContinueStarts() async throws {
        let send = try makeSend()
        var continued = 0
        send.onContinue = { _ in continued += 1 }
        await send.load()
        await send.setAmountText("0.01")
        send.confirmReportedContactRefusal(.couldNotBeChecked)
        await send.proceed()
        XCTAssertEqual(continued, 1)
        XCTAssertNil(send.amountErrorMessage)
        XCTAssertTrue(send.isContinueEnabled)
    }

    func testARefusalContinueCanHelpClearsWithANewAmountAndKeepsTheValues() async throws {
        let send = try makeSend()
        await send.load()
        await send.setAmountText("0.01")
        send.confirmReportedContactRefusal(.couldNotBeChecked)
        XCTAssertEqual(send.amountDuffs, 1_000_000)
        XCTAssertEqual(send.source, .shielded)
        await send.setAmountText("0.02")
        XCTAssertNil(send.amountErrorMessage)
        XCTAssertTrue(send.isContinueEnabled)
    }
}
#endif
