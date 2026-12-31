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

@testable import dashpay
import SwiftDashSDK
import XCTest

#if DASHPAY
/// Continue for a contact payment, with no PIN: a fresh read of the recipient, then the plan, then
/// the minimum against the plan's fee. Nothing is held or recorded by any step. Confirm's Send asks for the PIN, for
/// the plan's whole debit (ADR-0093).
@MainActor
final class ExecutorContactPrepareTests: XCTestCase {
    private final class Prompt: SendAuthenticationPrompting {
        var didAuthenticate = false
        var result: AuthenticationService.AuthOutcome = .authenticated(usedBiometrics: false)
        private(set) var calls = 0
        /// The amount each check was asked for.
        private(set) var spendAmounts: [UInt64?] = []
        /// Runs while the PIN is asked, as anything that happens while the payer types it.
        var whileAsked: (() -> Void)?

        func authenticate(usingBiometrics: Bool, spendAmount: UInt64?) async -> AuthenticationService.AuthOutcome {
            calls += 1
            spendAmounts.append(spendAmount)
            whileAsked?()
            return result
        }
    }

    @MainActor
    private final class Reader: ContactRecipientReading {
        var answer: ContactRecipientAnswer = .couldNotBeChecked
        private(set) var calls: [String] = []
        private(set) var sources: [ShieldedTipSource] = []
        /// Runs while the recipient is read, as anything that happens meanwhile.
        var whileReading: (() -> Void)?

        func read(
            username: String, contactIdentityId: Data, source: ShieldedTipSource, withName: Bool
        ) async -> ContactRecipientAnswer {
            calls.append(username)
            sources.append(source)
            whileReading?()
            return answer
        }
    }

    /// The SDK's tip review behind the real reader: it throws `error`.
    @MainActor
    private final class ThrowingReview: ContactTipReviewing {
        var error: Error = PlatformWalletError.unknown("not set")

        func reviewShieldedTip(
            source: ShieldedTipSource, username: String, contactIdentityId: Data
        ) async throws -> ShieldedTipReview {
            throw error
        }
    }

    @MainActor
    private final class Ready: ShieldedAccountsReadiness {
        var isReady: Bool { true }
        func waitUntilReady() async {}
    }

    @MainActor
    private final class Planner: ShieldedSpendPlanning {
        var error: Error?
        var feeCredits: UInt64 = 114_140_000
        var sweepCredits: UInt64 = 900_000_000
        private(set) var calls: [(route: SendRoute, amount: ShieldedSpendAmount)] = []
        static let nullifiers = [Data(repeating: 0x21, count: 32), Data(repeating: 0x22, count: 32)]
        /// The notes the plan says it spends.
        var notes = Planner.nullifiers
        /// Runs while the plan is made, as anything that happens meanwhile.
        var whilePlanning: (() -> Void)?

        func plan(
            route: SendRoute, amount: ShieldedSpendAmount, toCoreAddress: String?
        ) async throws -> PlannedShieldedSpend {
            calls.append((route, amount))
            whilePlanning?()
            if let error { throw error }
            let credits: UInt64
            switch amount {
            case .exact(let exact): credits = exact
            case .sweepAll: credits = sweepCredits
            }
            return PlannedShieldedSpend(
                amountCredits: credits, recipientCredits: credits, feeCredits: feeCredits,
                totalDebitedCredits: credits + feeCredits, digest: Data(repeating: 9, count: 32),
                nullifiers: notes)
        }
    }

    private final class Recipients: UsernamePaymentRecording {
        private(set) var records: [(record: UsernamePaymentRecord, scope: PayerScope)] = []

        func append(_ record: UsernamePaymentRecord, scope: PayerScope) {
            records.append((record, scope))
        }
    }

    @MainActor
    private final class Payments: ContactPaymentSending {
        var outcome: ContactPaymentSendOutcome = .sent
        private(set) var reviews: [ContactPaymentReview] = []
        /// Called as the payment is handed to the SDK, before it returns.
        var onSend: (() -> Void)?

        /// What the sender would refuse before sending (`contactPaymentRefusal`); nil admits.
        var refusal: ContactPaymentSendOutcome?
        private(set) var refusalChecks = 0

        func sendContactPayment(_ review: ContactPaymentReview) async -> ContactPaymentSendOutcome {
            reviews.append(review)
            onSend?()
            return outcome
        }

        func contactPaymentRefusal(_ review: ContactPaymentReview) -> ContactPaymentSendOutcome? {
            refusalChecks += 1
            return refusal
        }
    }

    @MainActor
    private final class SourcePlans: ContactSourcePlanChecking {
        var outcome: IdentityShieldedPlanOutcome?
        var spendable: UInt64?
        private(set) var calls: [(route: SendRoute, amount: IdentityShieldedSpendAmount)] = []
        /// Runs while feature 1 plans, as anything that happens meanwhile.
        var whilePlanning: (() -> Void)?

        func spendableCredits(route: SendRoute) async -> UInt64? {
            whilePlanning?()
            return spendable
        }
        func maxRefusal(route: SendRoute) async -> ContactPrepareRefusal? { nil }

        func outcome(route: SendRoute, amount: IdentityShieldedSpendAmount) async -> IdentityShieldedPlanOutcome? {
            calls.append((route, amount))
            whilePlanning?()
            return outcome
        }
    }

    private let prompt = Prompt()
    /// The source's read: known unless the test holds it.
    private final class Balances: ExternalSendBalanceReading {
        var heldSources: Set<SendSource> = []
        var unreadSources: Set<SendSource> = []
        /// Runs while the source is read, as anything that happens meanwhile.
        var whileReading: (() -> Void)?

        func spendableBalance(of source: SendSource) async -> UInt64? { 10_000_000 }

        func sourceBalance(of source: SendSource) async -> SourceBalanceRead {
            whileReading?()
            if heldSources.contains(source) { return .held }
            return unreadSources.contains(source) ? .unknown : .known(10_000_000)
        }
    }

    private let balances = Balances()
    private let sourcePlans = SourcePlans()
    private let payments = Payments()
    private let paidRecipients = Recipients()
    private let reader = Reader()
    private let planner = Planner()
    private let scope = IdentityShieldedScope(
        walletId: Data([1]), network: "testnet", identityId: Data(repeating: 0xA1, count: 32), identityIndex: 1,
        managerInstance: ObjectIdentifier(NSObject()))
    private lazy var contact = ContactItem.fixture(
        idByte: 0xC1, relationship: .established, username: "alice", createdAt: Date(timeIntervalSince1970: 1))
    private let review = ShieldedTipReview(
        recipient: ShieldedTipRecipient(identityId: Data(repeating: 0xC1, count: 32),
                                        address: Data(repeating: 0xD4, count: 43)),
        change: .unchanged, unresolved: false)
    /// 0.01 DASH: well above the fee.
    private let amount: UInt64 = 1_000_000
    /// What the executor reads as active now; a test changes them between prepare and send.
    private var context = ExternalSendContext(walletId: Data([1]), network: .testnet)
    private var liveScope: PayerScope?
    /// An Identity Shielded scope that is not the payer's.
    private var otherScope: IdentityShieldedScope?
    private lazy var payer = payerScope()
    /// The app's offline check (`WalletSendService.ensureOnline`) answers offline.
    private var isOffline = false

    override func setUp() {
        super.setUp()
        reader.answer = .payable(review)
        liveScope = payer
    }

    private func payerScope(identity: Data? = Data(repeating: 0xA1, count: 32), hasUsername: Bool? = true,
                            wallet: Data? = nil, network: String? = nil,
                            manager: ObjectIdentifier? = nil) -> PayerScope {
        PayerScope(walletId: wallet ?? scope.walletId, network: network ?? scope.network,
                   managerInstance: manager ?? scope.managerInstance, identityId: identity, hasUsername: hasUsername)
    }

    private func makeExecutor(
        recipients: Recipients? = nil, reading: ContactRecipientReading? = nil
    ) -> ExternalSendExecutor {
        ExternalSendExecutor(
            balances: balances, shieldedPlans: planner, prompt: prompt,
            currentContext: { [unowned self] in context },
            currentIdentityId: { [scope] in scope.identityId },
            logOutcome: { _, _ in },
            recipients: reading ?? reader, contactScope: { [unowned self] in liveScope },
            identityShieldedScope: { [unowned self] in liveScope?.identityId == nil ? nil : otherScope ?? scope },
            contactPayments: { [payments] in payments }, contactSourcePlans: sourcePlans,
            paymentRecords: recipients ?? paidRecipients,
            ensureOnline: { [unowned self] in
                if isOffline { throw NSError(domain: "org.dashfoundation.dash.wallet-send-service", code: 8) }
            })
    }

    private func destination() throws -> Destination {
        Destination(contact: try XCTUnwrap(ContactTarget(contact: contact)))
    }

    private func prepare(
        route: SendRoute = .shieldedToContact, amount: UInt64? = nil, isMax: Bool = false
    ) async throws -> PreparedExternalSend {
        try await makeExecutor().prepare(
            route: route, destination: try destination(), amount: amount ?? self.amount, isMax: isMax,
            sweepCredits: nil, destinationOwner: .unknownToSite)
    }

    private func refusal(
        route: SendRoute = .shieldedToContact, amount: UInt64? = nil, isMax: Bool = false
    ) async throws -> ContactPrepareRefusal? {
        do {
            _ = try await prepare(route: route, amount: amount, isMax: isMax)
            return nil
        } catch let refusal as ContactPrepareRefusal {
            return refusal
        }
    }

    // MARK: - The order

    /// AC-04, ADR-0093: Continue reads the recipient and makes the plan with no PIN, typed or Max, on both routes.
    func testContinueAsksForNoPIN() async throws {
        prompt.result = .cancelled
        sourcePlans.outcome = .failed
        sourcePlans.spendable = 1_014_140_000
        for route in [SendRoute.shieldedToContact, .identityShieldedToContact] {
            _ = try await prepare(route: route)
            _ = try await prepare(route: route, isMax: true)
        }
        XCTAssertEqual(prompt.calls, 0)
        XCTAssertEqual(reader.calls.count, 4)
        XCTAssertEqual(planner.calls.count, 4)
    }

    /// Identity Shielded of another identity or another wallet pays nothing for this payer: refused before the
    /// recipient is read.
    func testAnotherPayersIdentityShieldedAccountIsNotSpent() async throws {
        let others = [
            (Data([1]), Data(repeating: 0xA2, count: 32)),
            (Data([2]), Data(repeating: 0xA1, count: 32))
        ]
        for (walletId, identityId) in others {
            otherScope = IdentityShieldedScope(
                walletId: walletId, network: "testnet", identityId: identityId, identityIndex: 1,
                managerInstance: scope.managerInstance)
            do {
                _ = try await prepare(route: .identityShieldedToContact)
                XCTFail("prepared from another payer's account")
            } catch {
                XCTAssertEqual(error as? ContactPrepareRefusal, .couldNotBeChecked)
            }
        }
        XCTAssertTrue(reader.calls.isEmpty)
    }

    /// Offline at Confirm's Send is refused before its PIN on both contact routes, as on every routed send: nothing
    /// is handed to the SDK.
    func testOfflineAtConfirmsSendIsRefusedBeforeThePIN() async throws {
        for route in [SendRoute.shieldedToContact, .identityShieldedToContact] {
            let executor = makeExecutor()
            let prepared = try await executor.prepare(
                route: route, destination: try destination(), amount: amount, isMax: false,
                sweepCredits: nil, destinationOwner: .unknownToSite)
            isOffline = true
            defer { isOffline = false }
            guard case .refused(let outcome) = await executor.authorize(prepared) else { return XCTFail("\(route)") }
            XCTAssertEqual(reason(outcome), .offline, "\(route)")
        }
        XCTAssertEqual(prompt.calls, 0)
        XCTAssertTrue(payments.reviews.isEmpty)
    }

    /// What the sender would refuse before sending is refused before Confirm's prompt on both contact routes, read as
    /// that send's answer: another transfer at the runner's door (busy), a source the sync owner's gate holds or cannot
    /// read, a scope the coordinator rules out. No prompt opens and nothing is handed over.
    func testWhatTheSenderWouldRefuseIsRefusedBeforeThePIN() async throws {
        let cases: [(ContactPaymentSendOutcome, NotSentReason)] = [
            (.busy, .anotherPaymentSending), (.refused(.held(.pending)), .balanceChanged),
            (.refused(.balanceNotRead), .balanceChanged), (.staleScope, .contactScopeChanged)
        ]
        for route in [SendRoute.shieldedToContact, .identityShieldedToContact] {
            for (answer, expected) in cases {
                let executor = makeExecutor()
                let prepared = try await executor.prepare(
                    route: route, destination: try destination(), amount: amount, isMax: false,
                    sweepCredits: nil, destinationOwner: .unknownToSite)
                payments.refusal = answer
                defer { payments.refusal = nil }
                guard case .refused(let outcome) = await executor.authorize(prepared) else {
                    return XCTFail("\(route) \(answer)")
                }
                XCTAssertEqual(reason(outcome), expected, "\(route) \(answer)")
            }
        }
        XCTAssertEqual(prompt.calls, 0)
        XCTAssertTrue(payments.reviews.isEmpty)
    }

    /// The sender's refusal is asked again at the send: a door that closed while the prompt was up refuses with
    /// nothing handed over.
    func testWhatTheSenderWouldRefuseIsAskedAgainAtTheSend() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare()
        guard case .authorized = await executor.authorize(prepared) else { return XCTFail("not authorized") }
        let checksBeforeSend = payments.refusalChecks
        payments.refusal = .busy
        let outcome = await executor.send(prepared)
        XCTAssertEqual(reason(outcome), .anotherPaymentSending)
        XCTAssertGreaterThan(payments.refusalChecks, checksBeforeSend)
        XCTAssertTrue(payments.reviews.isEmpty)
    }

    /// A source held after a transfer is refused first, before the read and the plan, on both contact routes.
    func testAHeldSourceIsRefusedBeforeTheReadAndThePlan() async throws {
        for (route, source) in [(SendRoute.shieldedToContact, SendSource.shielded),
                                (.identityShieldedToContact, .identityShielded)] {
            balances.heldSources = [source]
            do {
                _ = try await prepare(route: route)
                XCTFail("prepared \(route)")
            } catch let error as ExternalSendError {
                XCTAssertEqual(error, .sourceHeld, "\(route)")
            }
        }
        XCTAssertEqual(prompt.calls, 0)
        XCTAssertTrue(reader.calls.isEmpty)
        XCTAssertTrue(planner.calls.isEmpty)

        balances.heldSources = [.identityShielded]
        _ = try await prepare(route: .shieldedToContact)
        XCTAssertEqual(planner.calls.count, 1, "another source's hold refuses nothing")
    }

    /// A hold that starts after the first check, while the recipient is read, still refuses the plan, on both contact
    /// routes.
    func testAHoldThatStartsDuringTheReadRefusesThePlan() async throws {
        for (route, source) in [(SendRoute.shieldedToContact, SendSource.shielded),
                                (.identityShieldedToContact, .identityShielded)] {
            balances.heldSources = []
            reader.whileReading = { [balances] in balances.heldSources = [source] }
            do {
                _ = try await prepare(route: route)
                XCTFail("prepared \(route)")
            } catch let error as ExternalSendError {
                XCTAssertEqual(error, .sourceHeld, "\(route)")
            }
        }
        XCTAssertEqual(reader.calls.count, 2, "the check before the read passed both times")
        XCTAssertTrue(planner.calls.isEmpty, "nothing planned from a source held during the read")
    }

    /// A change of scope while Confirm's Send reads the source is that change (the scope first), not the source the
    /// new scope cannot read yet.
    func testAScopeChangeWhileConfirmReadsTheSourceIsTheScopeChange() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare()
        balances.whileReading = { [weak self, balances] in
            balances.unreadSources = [.shielded]
            self?.context = ExternalSendContext(walletId: Data([2]), network: .testnet)
        }
        guard case .refused(let outcome) = await executor.authorize(prepared) else { return XCTFail("refused") }
        XCTAssertEqual(reason(outcome), .contactScopeChanged)
        XCTAssertTrue(payments.reviews.isEmpty)
    }

    /// A hold that starts while Confirm is open, or a source that cannot be read then, is refused by Confirm's Send
    /// before its PIN; a hold that starts while the PIN is asked is refused by the send after it. On both contact
    /// routes nothing is handed to the SDK, and Send reads the source again (`balanceChanged`).
    func testAHoldOrUnreadSourceOnConfirmsSendIsRefusedBeforeTheSend() async throws {
        for (route, source) in [(SendRoute.shieldedToContact, SendSource.shielded),
                                (.identityShieldedToContact, .identityShielded)] {
            for unread in [false, true] {
                balances.heldSources = []
                balances.unreadSources = []
                let executor = makeExecutor()
                let prepared = try await executor.prepare(
                    route: route, destination: try destination(), amount: amount, isMax: false,
                    sweepCredits: nil, destinationOwner: .unknownToSite)
                if unread { balances.unreadSources = [source] } else { balances.heldSources = [source] }
                let calls = prompt.calls
                guard case .refused(.notSent(.balanceChanged)) = await executor.authorize(prepared) else {
                    return XCTFail("\(route) unread=\(unread): refused before the PIN")
                }
                XCTAssertEqual(prompt.calls, calls, "\(route) unread=\(unread): no PIN asked")
            }

            balances.heldSources = []
            balances.unreadSources = []
            let executor = makeExecutor()
            let during = try await executor.prepare(
                route: route, destination: try destination(), amount: amount, isMax: false,
                sweepCredits: nil, destinationOwner: .unknownToSite)
            prompt.whileAsked = { [balances] in balances.heldSources = [source] }
            guard case .authorized = await executor.authorize(during) else { return XCTFail("\(route)") }
            let outcome = await executor.send(during)
            XCTAssertEqual(reason(outcome), .balanceChanged, "\(route)")
            prompt.whileAsked = nil
        }
        XCTAssertTrue(payments.reviews.isEmpty)
    }

    /// A hold that starts while the plan is made: neither a Max's «what stays» nor feature 1's explanation of a
    /// refused plan is planned from the held source, on both contact routes.
    func testAHoldThatStartsDuringThePlanRefusesWhatStaysAndFeatureOnesExplanation() async throws {
        for (route, source) in [(SendRoute.shieldedToContact, SendSource.shielded),
                                (.identityShieldedToContact, .identityShielded)] {
            for refused in [false, true] {
                balances.heldSources = []
                planner.error = refused ? PlatformWalletError.shieldedInsufficientBalance("x") : nil
                planner.whilePlanning = { [balances] in balances.heldSources = [source] }
                do {
                    _ = try await prepare(route: route, isMax: !refused)
                    XCTFail("prepared \(route) refused=\(refused)")
                } catch let error as ExternalSendError {
                    XCTAssertEqual(error, .sourceHeld, "\(route) refused=\(refused)")
                }
            }
        }
        XCTAssertEqual(planner.calls.count, 4, "each prepare made its plan before the hold started")
        XCTAssertTrue(sourcePlans.calls.isEmpty, "nothing of feature 1 planned from the held source")
    }

    /// A plan that fails while a hold starts answers held, whatever it failed with apart from the network's not-active
    /// answer, which is answered first: not a refusal Continue reads as the contact's, on both contact routes.
    func testAPlanThatFailsWhileAHoldStartsAnswersHeldUnlessNotActive() async throws {
        for (route, source) in [(SendRoute.shieldedToContact, SendSource.shielded),
                                (.identityShieldedToContact, .identityShielded)] {
            for error in [PlatformWalletError.walletOperation("x"), .invalidParameter("x")] {
                balances.heldSources = []
                planner.error = error
                sourcePlans.outcome = nil
                planner.whilePlanning = { [balances] in balances.heldSources = [source] }
                do {
                    _ = try await prepare(route: route)
                    XCTFail("prepared \(route) \(error)")
                } catch let thrown as ExternalSendError {
                    XCTAssertEqual(thrown, .sourceHeld, "\(route) \(error)")
                }
            }
        }
    }

    /// A hold that starts while feature 1 explains a refused plan, or while a Max's «what stays» is read: neither
    /// answer is from the source now, so Continue answers held, on both contact routes.
    func testAHoldThatStartsDuringFeatureOnesAnswerAnswersHeld() async throws {
        for (route, source) in [(SendRoute.shieldedToContact, SendSource.shielded),
                                (.identityShieldedToContact, .identityShielded)] {
            for isMax in [false, true] {
                balances.heldSources = []
                planner.error = isMax ? nil : PlatformWalletError.walletOperation("x")
                sourcePlans.outcome = isMax ? .failed : .refusedAboveOneTransfer(max: 700_000_000)
                sourcePlans.spendable = nil
                sourcePlans.whilePlanning = { [balances] in balances.heldSources = [source] }
                do {
                    _ = try await prepare(route: route, isMax: isMax)
                    XCTFail("prepared \(route) max=\(isMax)")
                } catch let thrown as ExternalSendError {
                    XCTAssertEqual(thrown, .sourceHeld, "\(route) max=\(isMax)")
                }
            }
        }
    }

    /// Feature 1 has no explanation for a refused plan because a hold started while it planned: Continue answers
    /// held, not «Could not be checked», on both contact routes.
    func testAnExplanationThatFindsNothingWhileAHoldStartsAnswersHeld() async throws {
        for (route, source) in [(SendRoute.shieldedToContact, SendSource.shielded),
                                (.identityShieldedToContact, .identityShielded)] {
            balances.heldSources = []
            planner.error = PlatformWalletError.walletOperation("x")
            sourcePlans.outcome = nil
            sourcePlans.whilePlanning = { [balances] in balances.heldSources = [source] }
            do {
                _ = try await prepare(route: route)
                XCTFail("prepared \(route)")
            } catch let thrown as ExternalSendError {
                XCTAssertEqual(thrown, .sourceHeld, "\(route)")
            }
        }
    }

    /// pay-any-username AC-05: a person who is not a contact is paid like one, read, planned and sent.
    func testAPersonWhoIsNotAContactIsReadPlannedAndSent() async throws {
        let stranger = Destination(contact: ContactTarget(
            identityId: review.recipient.identityId, username: "bob", displayName: nil))
        let executor = makeExecutor()
        let prepared = try await executor.prepare(
            route: .shieldedToContact, destination: stranger, amount: amount, isMax: false,
            sweepCredits: nil, destinationOwner: .unknownToSite)
        _ = await confirmed(prepared, on: executor)
        XCTAssertEqual(reader.calls.count, 1)
        XCTAssertEqual(planner.calls.count, 1)
        XCTAssertEqual(payments.reviews.count, 1)
    }

    // MARK: - The read

    func testEachReadAnswerRefusesBeforeThePlan() async throws {
        let rows: [(ContactRecipientAnswer, ContactPrepareRefusal)] = [
            (.notPublished, .notPublished),
            (.couldNotBeChecked, .couldNotBeChecked),
            (.usernameMoved, .usernameMoved),
            (.nameGone, .nameGone),
            (.payable(ShieldedTipReview(recipient: review.recipient, change: .new, unresolved: true)),
             .earlierPaymentMayArrive)
        ]
        let continuable: Set<String> = ["notPublished", "couldNotBeChecked"]
        for (answer, expected) in rows {
            reader.answer = answer
            let result = try await refusal()
            XCTAssertEqual(result, expected, "\(answer)")
            XCTAssertEqual(result?.canContinue, continuable.contains(expected.logName), "\(answer)")
        }
        XCTAssertTrue(planner.calls.isEmpty, "no plan after a refused read")
        XCTAssertEqual(reader.calls, Array(repeating: "alice", count: rows.count))
    }

    /// pay-any-username AC-13: the wording follows what differs from the recipient on file, and Confirm waits.
    private func assertCaution(
        _ change: ShieldedTipRecipientChange, is caution: ConfirmWarning, text: String, button: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        reader.answer = .payable(ShieldedTipReview(recipient: review.recipient, change: change, unresolved: false))
        let request = SendAmountRequest(route: .shieldedToContact, destination: try destination(), amount: amount,
                                        isMax: false, isOwnIdentityDestination: false)
        let confirm = ConfirmViewModel(request: request, recipient: nil, executor: makeExecutor(), balances: balances)
        await confirm.start()
        XCTAssertEqual(confirm.recipientCaution, caution, file: file, line: line)
        XCTAssertEqual(confirm.warnings.last, text, file: file, line: line)
        XCTAssertEqual(confirm.cautionButtonTitle, button, file: file, line: line)
        XCTAssertEqual(confirm.cautionAddress != nil, caution == .contactAddressChanged, file: file, line: line)
        XCTAssertFalse(confirm.isConfirmEnabled, file: file, line: line)
        confirm.acknowledgeCaution()
        XCTAssertTrue(confirm.isConfirmEnabled, file: file, line: line)
    }

    func testEachRecipientCautionHasItsWordingAndHoldsConfirm() async throws {
        let samePerson = ShieldedTipRecipient(identityId: review.recipient.identityId,
                                              address: Data(repeating: 0xD5, count: 43))
        let otherPerson = ShieldedTipRecipient(identityId: Data(repeating: 0xB2, count: 32),
                                               address: review.recipient.address)
        try await assertCaution(
            .changed(previous: samePerson), is: .contactAddressChanged,
            text: "alice's address changed since you last tried to pay them. "
                + "Check with them and check History before you send.",
            button: "I checked the new address")
        try await assertCaution(
            .changed(previous: otherPerson), is: .contactNewOwner,
            text: "This username now belongs to a different person than the one you tried to pay before. "
                + "Check History before you send.",
            button: "I checked the new owner")
        try await assertCaution(
            .maybePaid(recipient: review.recipient), is: .contactMayHaveBeenPaid,
            text: "An earlier payment to this person may have gone through. Check History before you send.",
            button: "I checked History")
    }

    /// pay-any-username AC-13: an earlier tip that may have been paid is planned, and Confirm asks the payer to check
    /// History; also for a payer without a username.
    func testAMaybePaidReviewIsPreparedWithItsChange() async throws {
        let change = ShieldedTipRecipientChange.maybePaid(recipient: review.recipient)
        for hasUsername in [true, false] {
            liveScope = payerScope(hasUsername: hasUsername)
            reader.answer = .payable(ShieldedTipReview(recipient: review.recipient, change: change, unresolved: false))
            let prepared = try await prepare(route: .shieldedToContact)
            XCTAssertEqual(prepared.contactRecipientChange, change, "\(hasUsername)")
        }
    }

    /// The review's typed refusals reach Continue through the reader as the spec names them: a name that no longer
    /// exists has no way on (AC-17), a profile with no shielded address can be checked again (AC-20), and a changed
    /// recipient, which the review does not answer, is a read that could not be checked.
    func testTheReviewsTypedRefusalsReachContinueAsTheSpecNamesThem() async throws {
        let sdk = ThrowingReview()
        let reading = ContactRecipientReader(reviewing: sdk, readiness: Ready(), sleep: { _ in
            try? await Task.sleep(for: .seconds(3600))
        })
        let rows: [(PlatformWalletError, ContactPrepareRefusal, Bool)] = [
            (.shieldedTipNameNotFound("x"), .nameGone, false),
            (.shieldedTipNoShieldedAddress("x"), .notPublished, true),
            (.shieldedTipRecipientChanged("x"), .couldNotBeChecked, true),
            (.shieldedTipRecipientMismatch("x"), .usernameMoved, false)
        ]
        for (error, expected, continuable) in rows {
            sdk.error = error
            do {
                _ = try await makeExecutor(reading: reading).prepare(
                    route: .shieldedToContact, destination: try destination(), amount: amount, isMax: false,
                    sweepCredits: nil, destinationOwner: .unknownToSite)
                XCTFail("\(error) prepared")
            } catch let refusal as ContactPrepareRefusal {
                XCTAssertEqual(refusal, expected, "\(error)")
                XCTAssertEqual(refusal.canContinue, continuable, "\(error)")
            }
        }
        XCTAssertTrue(planner.calls.isEmpty, "no plan after a refused review")
    }

    // MARK: - The plan

    func testAPlanNotActiveOnTheNetworkHasNoWayToContinue() async throws {
        planner.error = PlatformWalletError.networkProtocolVersionUnsupported("x")
        let result = try await refusal()
        XCTAssertEqual(result, .notActiveOnNetwork)
        XCTAssertFalse(result?.canContinue ?? true)
    }

    /// A plan refused with no answer from feature 1, or failed for another reason, is said in the contact's terms:
    /// «Could not be checked», and Continue can be tapped again. #1358's «Balance not enough», which locks the amount,
    /// is never the answer for a contact (ADR-0007).
    func testAPlanRefusalWithoutFeatureOnesAnswerCouldNotBeChecked() async throws {
        sourcePlans.outcome = nil
        for error in [PlatformWalletError.walletOperation("x"), .shieldedSpendTooManyNotes("x"),
                      .shieldedInsufficientBalance("x"), .invalidHandle("x"),
                      .shieldedWithdrawalAmountOutOfRange("x")] {
            planner.error = error
            for route in [SendRoute.shieldedToContact, .identityShieldedToContact] {
                for isMax in [false, true] {
                    let result = try await refusal(route: route, isMax: isMax)
                    XCTAssertEqual(result, .couldNotBeChecked, "\(error) \(route) max=\(isMax)")
                }
            }
        }
        planner.error = ShieldedTransferCoordinator.CoordinatorError.noManager
        let result = try await refusal()
        XCTAssertEqual(result, .couldNotBeChecked, "no manager")
    }

    /// A plan the notes refuse at Continue gives feature 1's explanation for the same amount, and Continue can be
    /// tapped again (AC-08).
    func testARefusedPlanGivesFeatureOnesExplanationForEitherSource() async throws {
        for error in [PlatformWalletError.walletOperation("x"), .shieldedSpendTooManyNotes("x"),
                      .shieldedInsufficientBalance("x")] {
            planner.error = error
            sourcePlans.outcome = .refusedAboveOneTransfer(max: 700_000_000)
            for route in [SendRoute.shieldedToContact, .identityShieldedToContact] {
                let result = try await refusal(route: route)
                let message = try XCTUnwrap(IdentityShieldedPlanOutcome.refusedAboveOneTransfer(max: 700_000_000)
                    .refusalMessage)
                XCTAssertEqual(result, .balance(message), "\(error) \(route)")
                XCTAssertTrue(result?.canContinue ?? false)
                XCTAssertEqual(result?.message(to: "alice"), message)
            }
        }
        XCTAssertEqual(sourcePlans.calls.last?.amount, .exact(amount * 1000))
    }

    func testAMaxIsPlannedAsASweepAndAnAmountExactlyForBothSources() async throws {
        // What the Max leaves can be read (nothing stays), so Confirm can name it.
        sourcePlans.spendable = 1_014_140_000
        _ = try await prepare(route: .shieldedToContact, isMax: true)
        _ = try await prepare(route: .identityShieldedToContact)
        XCTAssertEqual(planner.calls.map(\.route), [.shieldedToContact, .identityShieldedToContact])
        XCTAssertEqual(planner.calls.map(\.amount), [.sweepAll, .exact(amount * 1000)])
    }

    /// Confirm's figures are the plan's own credits (MO-1240 AC-1): the prepared send carries the plan as planned, a
    /// Max sweep that is not whole duffs too, and nothing is marked an estimate (no "~" on Confirm).
    /// 2_000_000_600 + 114_140_700 credits debit 2_114_141_300.
    func testAContactPaymentCarriesThePlansExactCreditsAndNoEstimate() async throws {
        planner.sweepCredits = 2_000_000_600
        planner.feeCredits = 114_140_700
        sourcePlans.outcome = .failed
        sourcePlans.spendable = 2_114_141_300
        for route in [SendRoute.shieldedToContact, .identityShieldedToContact] {
            let max = try await prepare(route: route, isMax: true)
            let plan = try XCTUnwrap(max.shieldedPlan, "\(route)")
            XCTAssertEqual(plan.recipientCredits, 2_000_000_600, "\(route)")
            XCTAssertEqual(plan.feeCredits, 114_140_700, "\(route)")
            XCTAssertEqual(plan.totalDebitedCredits, 2_114_141_300, "\(route)")
            XCTAssertFalse(max.isRounded, "\(route)")
            XCTAssertFalse(max.isAmountRounded, "\(route)")
        }
        // A typed amount: its own credits, and the fee with its remainder, still no estimate.
        let typed = try await prepare()
        let plan = try XCTUnwrap(typed.shieldedPlan)
        XCTAssertEqual(plan.recipientCredits, amount * 1000)
        XCTAssertEqual(plan.feeCredits, 114_140_700)
        XCTAssertEqual(typed.amount, amount)
        XCTAssertFalse(typed.isRounded)
        XCTAssertFalse(typed.isAmountRounded)
    }

    /// A Max carries what feature 1 says stays on the paying account when its sweep spent the payment plan's input
    /// and found something staying, otherwise the rest read against that plan; an amount asks nothing (AC-06, SCR-07).
    func testAMaxCarriesWhatStaysOnThePayingAccount() async throws {
        let sweep = IdentityShieldedSpendPlan(
            amount: 900_000_000, fee: 114_140_000, totalInput: 1_014_140_000, totalDebited: 1_014_140_000,
            noteCount: 2, digest: Data(repeating: 9, count: 32))
        sourcePlans.outcome = .fits(plan: sweep, amount: sweep.amount, fee: sweep.fee, total: sweep.totalDebited,
                                    stays: .movable(5_000_000_000))
        for route in [SendRoute.shieldedToContact, .identityShieldedToContact] {
            let max = try await prepare(route: route, isMax: true)
            XCTAssertEqual(max.contactStays, .movable(5_000_000_000), "\(route)")
        }
        XCTAssertEqual(sourcePlans.calls.map(\.route), [.shieldedToContact, .identityShieldedToContact])
        XCTAssertTrue(sourcePlans.calls.allSatisfy { $0.amount == .sweepAll })

        let exact = try await prepare()
        XCTAssertNil(exact.contactStays)
        XCTAssertEqual(sourcePlans.calls.count, 2, "an amount asks nothing")

        // Feature 1 cannot judge the rest: Confirm still names it, as the plain spendable credits the sent plan
        // leaves (the plan's total input is 1_014_140_000).
        sourcePlans.outcome = .failed
        sourcePlans.spendable = 1_100_000_000
        let unjudged = try await prepare(isMax: true)
        XCTAssertEqual(unjudged.contactStays, .notJudged(85_860_000))
        sourcePlans.spendable = 1_014_140_000
        let everything = try await prepare(isMax: true)
        XCTAssertEqual(everything.contactStays, IdentityShieldedStays.none)
        // Fewer credits than the plan spent: the snapshot moved between the plan and the read, so what stays is
        // not known, not nothing.
        sourcePlans.spendable = 1_000_000_000
        let moved = try await refusal(isMax: true)
        XCTAssertEqual(moved, .couldNotBeChecked)
        // Feature 1 says nothing stays on a sweep of its own: said only when the payment's plan spent the credits.
        let fitsAll = IdentityShieldedSpendPlan(
            amount: 900_000_000, fee: 114_140_000, totalInput: 1_014_140_000, totalDebited: 1_014_140_000,
            noteCount: 2, digest: Data(repeating: 9, count: 32))
        sourcePlans.outcome = .fits(plan: fitsAll, amount: fitsAll.amount, fee: fitsAll.fee,
                                    total: fitsAll.totalDebited, stays: .none)
        sourcePlans.spendable = 1_000_000_000
        let movedSinceFeatureOne = try await refusal(isMax: true)
        XCTAssertEqual(movedSinceFeatureOne, .couldNotBeChecked)
        // More credits than the plan spends: something stays after all, named as a rest not judged.
        sourcePlans.spendable = 1_100_000_000
        let moreThanFeatureOneSaw = try await prepare(isMax: true)
        XCTAssertEqual(moreThanFeatureOneSaw.contactStays, .notJudged(85_860_000))
        sourcePlans.spendable = 1_014_140_000
        let nothing = try await prepare(isMax: true)
        XCTAssertEqual(nothing.contactStays, IdentityShieldedStays.none)
        // Feature 1 judges an unmovable remainder on the plan's input: Confirm takes its answer.
        sourcePlans.outcome = .fits(plan: fitsAll, amount: fitsAll.amount, fee: fitsAll.fee,
                                    total: fitsAll.totalDebited, stays: .unmovableRemainder(1_000))
        let remainder = try await prepare(isMax: true)
        XCTAssertEqual(remainder.contactStays, .unmovableRemainder(1_000))
        // Feature 1 judges a sweep of its own that spent another input than the payment's plan: its answer is not
        // about this payment, so the rest is read against the payment's plan.
        let otherSweep = IdentityShieldedSpendPlan(
            amount: 800_000_000, fee: 114_140_000, totalInput: 914_140_000, totalDebited: 914_140_000,
            noteCount: 1, digest: Data(repeating: 8, count: 32))
        sourcePlans.spendable = 1_100_000_000
        for stays in [IdentityShieldedStays.movable(5_000_000_000), .unmovableRemainder(1_000)] {
            sourcePlans.outcome = .fits(plan: otherSweep, amount: otherSweep.amount, fee: otherSweep.fee,
                                        total: otherSweep.totalDebited, stays: stays)
            let other = try await prepare(isMax: true)
            XCTAssertEqual(other.contactStays, .notJudged(85_860_000), "\(stays)")
        }
        sourcePlans.outcome = .failed
        // The rest cannot be read at all: no Max is offered without naming what stays.
        sourcePlans.spendable = nil
        let unread = try await refusal(isMax: true)
        XCTAssertEqual(unread, .couldNotBeChecked)
        XCTAssertTrue(unread?.canContinue ?? false)
    }

    // MARK: - The minimum against the plan's fee (AC-07)

    func testTheMinimumIsCheckedAgainstThePlansFeeInCredits() async throws {
        planner.feeCredits = 114_140_001
        for route in [SendRoute.shieldedToContact, .identityShieldedToContact] {
            // 114_140 duffs = 114_140_000 credits: not more than the fee.
            let atFee = try await refusal(route: route, amount: 114_140)
            XCTAssertEqual(atFee, .belowPlanFee(feeCredits: 114_140_001), "\(route)")
            XCTAssertTrue(atFee?.canContinue ?? false)
            let above = try await refusal(route: route, amount: 114_141)
            XCTAssertNil(above, "\(route)")
        }
        planner.sweepCredits = 114_140_001
        let maxAtFee = try await refusal(isMax: true)
        XCTAssertEqual(maxAtFee, .belowPlanFee(feeCredits: 114_140_001))
    }

    // MARK: - The prepared payment

    /// A username held with its «.dash» is read, and the payment prepared, under the full name; only Send and
    /// Confirm show it without the suffix.
    func testTheRecipientIsReadAndPaidUnderTheFullUsername() async throws {
        contact = ContactItem.fixture(
            idByte: 0xC1, relationship: .established, username: "alice.dash", createdAt: Date(timeIntervalSince1970: 1))
        let prepared = try await prepare(route: .identityShieldedToContact)
        XCTAssertEqual(reader.calls, ["alice.dash"])
        XCTAssertEqual(prepared.contactPayment?.username, "alice.dash")
    }

    func testThePreparedPaymentCarriesTheReviewForTheSend() async throws {
        let prepared = try await prepare(route: .identityShieldedToContact)
        let payment = try XCTUnwrap(prepared.contactPayment)
        XCTAssertEqual(payment.source, .identity(scope.identityId))
        XCTAssertEqual(payment.scope, payer)
        XCTAssertEqual(payment.sourceAccount, IdentityShieldedAccountStore.accountBase + scope.identityIndex)
        XCTAssertEqual(payment.username, "alice")
        XCTAssertEqual(payment.contactIdentityId, contact.contactIdentityId)
        XCTAssertEqual(payment.expectedRecipient, review.recipient)
        XCTAssertEqual(payment.amount, amount * 1000)
        XCTAssertEqual(prepared.contactRecipientChange, .unchanged)
        XCTAssertEqual(prepared.shieldedPlan?.feeCredits, planner.feeCredits)
        XCTAssertEqual(prepared.route, .identityShieldedToContact)
    }

    /// The review reads what is on file for the account the send pays from: Continue's read is given the very source
    /// the prepared payment sends from, for both sources.
    func testTheReviewIsGivenTheSendsSource() async throws {
        for route in [SendRoute.shieldedToContact, .identityShieldedToContact] {
            let prepared = try await prepare(route: route)
            let payment = try XCTUnwrap(prepared.contactPayment)
            XCTAssertEqual(reader.sources.last, payment.source, "\(route)")
        }
        XCTAssertEqual(reader.sources, [.account(0), .identity(scope.identityId)])
    }
    // MARK: - The send

    /// Confirm's Send: its checks and its PIN (`authorize`), given unless the test says otherwise, then the send. A
    /// refusal before the PIN is the send's outcome.
    private func confirmed(_ prepared: PreparedExternalSend, on executor: ExternalSendExecutor) async -> SendOutcome {
        switch await executor.authorize(prepared) {
        case .authorized: return await executor.send(prepared)
        case .refused(let outcome): return outcome
        case .promptRefused, .abandoned: return await executor.send(prepared)
        }
    }

    private func sendPrepared(_ outcome: ContactPaymentSendOutcome) async throws -> SendOutcome {
        payments.outcome = outcome
        let executor = makeExecutor()
        let prepared = try await executor.prepare(
            route: .shieldedToContact, destination: try destination(), amount: amount, isMax: false,
            sweepCredits: nil, destinationOwner: .unknownToSite)
        return await confirmed(prepared, on: executor)
    }

    private func reason(_ outcome: SendOutcome) -> NotSentReason? {
        if case .notSent(let reason) = outcome { return reason }
        return nil
    }

    func testAPreparedPaymentIsSentOnceThroughTheCoordinator() async throws {
        let executor = makeExecutor()
        let prepared = try await executor.prepare(
            route: .shieldedToContact, destination: try destination(), amount: amount, isMax: false,
            sweepCredits: nil, destinationOwner: .unknownToSite)
        let first = await confirmed(prepared, on: executor)
        let second = await confirmed(prepared, on: executor)
        guard case .sent = first else { return XCTFail("\(first)") }
        guard case .inFlight = second else { return XCTFail("\(second)") }
        XCTAssertEqual(payments.reviews.count, 1)
        XCTAssertEqual(payments.reviews.first?.expectedRecipient, review.recipient)
    }

    // MARK: - The PIN on Confirm's Send (ADR-0093, AC-11)

    /// Confirm's Send asks once, for the plan's whole debit (what arrives and its fee, rounded up to duffs as Confirm's
    /// total), typed and Max, on both routes; then the payment is handed over.
    func testConfirmsSendAsksForThePlansWholeDebit() async throws {
        sourcePlans.outcome = .failed
        sourcePlans.spendable = 2_114_141_300
        planner.sweepCredits = 2_000_000_600
        planner.feeCredits = 114_140_700
        for route in [SendRoute.shieldedToContact, .identityShieldedToContact] {
            for isMax in [false, true] {
                let executor = makeExecutor()
                let prepared = try await prepare(route: route, isMax: isMax)
                let calls = prompt.calls
                let reviews = payments.reviews.count
                guard case .authorized = await executor.authorize(prepared) else {
                    return XCTFail("\(route) max=\(isMax)")
                }
                XCTAssertEqual(prompt.calls, calls + 1, "\(route) max=\(isMax)")
                let debit = try XCTUnwrap(prepared.contactPayment?.plan.totalDebited)
                XCTAssertEqual(prompt.spendAmounts.last, (debit + 999) / 1000, "\(route) max=\(isMax)")
                let outcome = await executor.send(prepared)
                guard case .sent = outcome else { return XCTFail("\(route) max=\(isMax): \(outcome)") }
                XCTAssertEqual(payments.reviews.count, reviews + 1)
            }
        }
        XCTAssertEqual(prompt.spendAmounts.first, amount + 114_141, "a typed amount and its fee")
        XCTAssertEqual(prompt.spendAmounts[1], 2_114_142, "a Max's sweep and its fee")
    }

    /// A check cancelled or failed on Confirm's Send sends nothing and records nothing; a send never asked hands
    /// nothing over either.
    func testANotGivenCheckOnConfirmsSendSendsNothing() async throws {
        for result in [AuthenticationService.AuthOutcome.cancelled, .failed] {
            prompt.result = result
            let executor = makeExecutor()
            let prepared = try await prepare()
            guard case .promptRefused = await executor.authorize(prepared) else { return XCTFail("\(result)") }
        }
        prompt.result = .authenticated(usedBiometrics: false)
        let executor = makeExecutor()
        let unasked = try await prepare()
        let outcome = await executor.send(unasked)
        XCTAssertEqual(reason(outcome), .failed)
        XCTAssertTrue(payments.reviews.isEmpty)
        XCTAssertTrue(paidRecipients.records.isEmpty)
    }

    /// Through Confirm: a check not given goes back to Send, where Continue reads and plans again, with nothing sent
    /// and the plan dropped (AC-11); a given one sends the reviewed plan.
    func testConfirmsTapAsksThenSendsAndANotGivenCheckGoesBackToSend() async throws {
        let request = SendAmountRequest(route: .shieldedToContact, destination: try destination(), amount: amount,
                                        isMax: false, isOwnIdentityDestination: false)
        for (result, sends) in [(AuthenticationService.AuthOutcome.cancelled, false),
                                (.authenticated(usedBiometrics: false), true)] {
            prompt.result = result
            let confirm = ConfirmViewModel(
                request: request, recipient: nil, executor: makeExecutor(), balances: balances)
            var back: [ConfirmViewModel.BackToSend] = []
            var outcomes: [SendOutcome] = []
            confirm.onBackToSend = { back.append($0) }
            confirm.onOutcome = { outcomes.append($0) }
            await confirm.start()
            XCTAssertEqual(confirm.state, .ready)
            let calls = prompt.calls
            await confirm.confirm()
            XCTAssertEqual(prompt.calls, calls + 1)
            XCTAssertEqual(payments.reviews.count, sends ? 1 : 0, "\(result)")
            XCTAssertEqual(back, sends ? [] : [.cancelled], "\(result)")
            XCTAssertEqual(outcomes.count, sends ? 1 : 0, "\(result)")
        }
    }

    /// AC-14: a plan that no longer held at the send goes back to Send from Confirm, with no result screen; a flow
    /// whose host left ends instead (`ExternalSendFlowTests`).
    func testAPlanThatNoLongerHeldAtTheSendGoesBackToSend() async throws {
        let request = SendAmountRequest(route: .shieldedToContact, destination: try destination(), amount: amount,
                                        isMax: false, isOwnIdentityDestination: false)
        payments.outcome = .failed(.shieldedPlanChanged("x", payment: Self.notSent))
        let confirm = ConfirmViewModel(request: request, recipient: nil, executor: makeExecutor(), balances: balances)
        var back: [ConfirmViewModel.BackToSend] = []
        var outcomes: [SendOutcome] = []
        confirm.onBackToSend = { back.append($0) }
        confirm.onOutcome = { outcomes.append($0) }
        await confirm.start()
        await confirm.confirm()
        XCTAssertEqual(back, [.planChanged])
        XCTAssertTrue(outcomes.isEmpty)
    }

    /// AC-14 before the PIN: a source held or not readable when Confirm's Send is tapped refuses the plan with nothing
    /// sent; Confirm goes back to Send for a new plan, with no result screen and no PIN, on both contact routes.
    func testAPlanRefusedBeforeThePinGoesBackToSend() async throws {
        for (route, source) in [(SendRoute.shieldedToContact, SendSource.shielded),
                                (.identityShieldedToContact, .identityShielded)] {
            for unread in [false, true] {
                balances.heldSources = []
                balances.unreadSources = []
                let request = SendAmountRequest(route: route, destination: try destination(), amount: amount,
                                                isMax: false, isOwnIdentityDestination: false)
                let confirm = ConfirmViewModel(
                    request: request, recipient: nil, executor: makeExecutor(), balances: balances)
                var back: [ConfirmViewModel.BackToSend] = []
                var outcomes: [SendOutcome] = []
                confirm.onBackToSend = { back.append($0) }
                confirm.onOutcome = { outcomes.append($0) }
                await confirm.start()
                if unread { balances.unreadSources = [source] } else { balances.heldSources = [source] }
                let calls = prompt.calls

                await confirm.confirm()

                let name = "\(route) unread=\(unread)"
                XCTAssertEqual(back, [.planChanged], name)
                XCTAssertTrue(outcomes.isEmpty, "no result screen: \(name)")
                XCTAssertEqual(prompt.calls, calls, "no PIN asked: \(name)")
            }
        }
        balances.heldSources = []
        balances.unreadSources = []
        XCTAssertTrue(payments.reviews.isEmpty)
    }

    /// A contact payment starts only while its Confirm is on screen: Confirm closed while its check is asked (the
    /// host dismissed, Cancel) sends nothing, even when the check is then given.
    func testConfirmClosedWhileItsCheckIsAskedSendsNothing() async throws {
        let request = SendAmountRequest(route: .shieldedToContact, destination: try destination(), amount: amount,
                                        isMax: false, isOwnIdentityDestination: false)
        let confirm = ConfirmViewModel(request: request, recipient: nil, executor: makeExecutor(), balances: balances)
        var back: [ConfirmViewModel.BackToSend] = []
        var outcomes: [SendOutcome] = []
        confirm.onBackToSend = { back.append($0) }
        confirm.onOutcome = { outcomes.append($0) }
        await confirm.start()
        prompt.whileAsked = { MainActor.assumeIsolated { confirm.cancel() } }
        await confirm.confirm()
        XCTAssertEqual(prompt.calls, 1)
        XCTAssertEqual(back, [.cancelled])
        XCTAssertTrue(outcomes.isEmpty)
        XCTAssertTrue(payments.reviews.isEmpty)
        XCTAssertTrue(paidRecipients.records.isEmpty)
    }

    /// A payment its own checks already refuse asks nothing on Confirm's Send: the send reports the refusal.
    func testARefusedPaymentAsksNoCheckOnConfirmsSend() async throws {
        struct Refusal {
            let name: String
            let refuse: () -> Void
            let expected: NotSentReason
        }
        let refusals = [
            Refusal(name: "scope", refuse: { [unowned self] in liveScope = nil }, expected: .contactScopeChanged),
            Refusal(name: "held", refuse: { [balances] in balances.heldSources = [.shielded] },
                    expected: .balanceChanged),
        ]
        for refusal in refusals {
            let (name, refuse, expected) = (refusal.name, refusal.refuse, refusal.expected)
            liveScope = payer
            balances.heldSources = []
            let executor = makeExecutor()
            let prepared = try await prepare()
            refuse()
            let calls = prompt.calls
            guard case .refused(let outcome) = await executor.authorize(prepared) else { return XCTFail(name) }
            XCTAssertEqual(prompt.calls, calls, name)
            XCTAssertEqual(reason(outcome), expected, name)
        }
        XCTAssertTrue(payments.reviews.isEmpty)
    }

    /// A payment refused when Confirm's Send would have asked is that refusal, with no PIN, and its send is discarded:
    /// it never goes out afterwards, also when the refusal cleared meanwhile.
    func testARefusalAtConfirmEndsThePaymentEvenWhenItClears() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare()
        liveScope = nil
        guard case .refused(let outcome) = await executor.authorize(prepared) else { return XCTFail("refused") }
        XCTAssertEqual(reason(outcome), .contactScopeChanged)
        liveScope = payer
        let discarded = await executor.send(prepared)
        XCTAssertEqual(reason(discarded), .failed, "a discarded send never goes out")
        XCTAssertEqual(prompt.calls, 0)
        XCTAssertTrue(payments.reviews.isEmpty)

        // The wallet or network changed and changed back.
        let again = try await prepare()
        context = ExternalSendContext(walletId: Data([2]), network: .testnet)
        guard case .refused(let back) = await executor.authorize(again) else { return XCTFail("refused") }
        XCTAssertEqual(reason(back), .contactScopeChanged)
        context = ExternalSendContext(walletId: Data([1]), network: .testnet)
        let discardedAgain = await executor.send(again)
        XCTAssertEqual(reason(discardedAgain), .failed)
        XCTAssertEqual(prompt.calls, 0)
        XCTAssertTrue(payments.reviews.isEmpty)
    }

    /// The scope can change while the check is asked: the send checks again after it.
    func testWhatChangesWhileTheCheckIsAskedRefusesTheSend() async throws {
        let executor = makeExecutor()
        let prepared = try await prepare()
        prompt.whileAsked = { [unowned self] in liveScope = nil }
        guard case .authorized = await executor.authorize(prepared) else { return XCTFail("authorized") }
        let outcome = await executor.send(prepared)
        XCTAssertEqual(reason(outcome), .contactScopeChanged)
        XCTAssertTrue(payments.reviews.isEmpty)
    }

    // MARK: - Confirm's To row with the changed-address caution (AC-12)

    /// The caution asks the payer to check the new address: the To row shows the whole address the payment pays,
    /// encoded for the active network, on a line of its own, collapsed or expanded, and VoiceOver reads what the row
    /// shows. Without the caution the row stays the contact's name and username.
    func testTheChangedAddressCautionShowsTheAddressThePaymentPays() async throws {
        let request = SendAmountRequest(route: .shieldedToContact, destination: try destination(), amount: amount,
                                        isMax: false, isOwnIdentityDestination: false)
        let address = try XCTUnwrap(Bech32m.shieldedDisplayAddress(
            raw43: review.recipient.address, mainnet: WalletEnvironment.isMainnet))
        let previous = ShieldedTipRecipient(identityId: review.recipient.identityId,
                                            address: Data(repeating: 0xD5, count: 43))
        reader.answer = .payable(ShieldedTipReview(
            recipient: review.recipient, change: .changed(previous: previous), unresolved: false))
        let changed = ConfirmViewModel(request: request, recipient: nil, executor: makeExecutor(), balances: balances)
        await changed.start()
        XCTAssertEqual(changed.recipientCaution, .contactAddressChanged)
        XCTAssertEqual(changed.cautionAddress, address)
        let target = try XCTUnwrap(ContactTarget(contact: contact))
        let title = SendAmountViewModel.contactTitle(of: target)
        let shown = title + "\n" + target.shownUsername + "\n" + address
        XCTAssertEqual(changed.toText, shown, "collapsed: the address shows before the caution can be acknowledged")
        XCTAssertEqual(changed.toAccessibilityValue, title + ", " + target.shownUsername + ", " + address)
        XCTAssertFalse(changed.isRecipientExpandable, "a contact's row shows all it has")
        changed.toggleRecipient()
        XCTAssertEqual(changed.toText, shown)
        XCTAssertFalse(changed.isConfirmEnabled)
        changed.acknowledgeCaution()
        XCTAssertTrue(changed.isConfirmEnabled)
        XCTAssertEqual(changed.sentDetails(at: Date(timeIntervalSince1970: 1_796_000_000)).toText, shown,
                       "Sent names the contact as Confirm did, with the address the caution asked to check")

        reader.answer = .payable(review)
        let unchanged = ConfirmViewModel(request: request, recipient: nil, executor: makeExecutor(), balances: balances)
        await unchanged.start()
        unchanged.toggleRecipient()
        XCTAssertNil(unchanged.recipientCaution)
        XCTAssertNil(unchanged.cautionAddress)
        XCTAssertFalse(unchanged.toText.contains(address))
        XCTAssertFalse(unchanged.toAccessibilityValue.contains(address))
        XCTAssertFalse(unchanged.sentDetails(at: Date(timeIntervalSince1970: 1_796_000_000)).toText.contains(address))
    }

    /// The caution's warning asks to check with the contact, locks Confirm until acknowledged on this Confirm only: a
    /// new Confirm of the same changed recipient asks again.
    func testAChangedAddressLocksEachConfirmUntilAcknowledged() async throws {
        let request = SendAmountRequest(route: .shieldedToContact, destination: try destination(), amount: amount,
                                        isMax: false, isOwnIdentityDestination: false)
        let previous = ShieldedTipRecipient(identityId: review.recipient.identityId,
                                            address: Data(repeating: 0xD5, count: 43))
        reader.answer = .payable(ShieldedTipReview(
            recipient: review.recipient, change: .changed(previous: previous), unresolved: false))
        let first = ConfirmViewModel(request: request, recipient: nil, executor: makeExecutor(), balances: balances)
        await first.start()
        XCTAssertTrue(first.warnings.contains(
            "alice's address changed since you last tried to pay them. "
                + "Check with them and check History before you send."))
        XCTAssertFalse(first.isConfirmEnabled)
        first.acknowledgeCaution()
        XCTAssertTrue(first.isCautionAcknowledged)
        XCTAssertTrue(first.isConfirmEnabled)

        let second = ConfirmViewModel(request: request, recipient: nil, executor: makeExecutor(), balances: balances)
        await second.start()
        XCTAssertEqual(second.recipientCaution, .contactAddressChanged)
        XCTAssertFalse(second.isCautionAcknowledged)
        XCTAssertFalse(second.isConfirmEnabled)
    }

    /// A caution is never shown without the address it asks to check: a changed recipient whose address cannot be
    /// shown is not offered on Confirm. Nothing is sent; Send's next Continue reads and plans again.
    func testAChangedAddressThatCannotBeShownIsNotOffered() async throws {
        let request = SendAmountRequest(route: .shieldedToContact, destination: try destination(), amount: amount,
                                        isMax: false, isOwnIdentityDestination: false)
        let unshowable = ShieldedTipRecipient(identityId: review.recipient.identityId,
                                              address: Data(repeating: 0xD4, count: 42))
        reader.answer = .payable(ShieldedTipReview(
            recipient: unshowable, change: .changed(previous: review.recipient), unresolved: false))
        let confirm = ConfirmViewModel(request: request, recipient: nil, executor: makeExecutor(), balances: balances)
        var back: [ConfirmViewModel.BackToSend] = []
        confirm.onBackToSend = { back.append($0) }
        await confirm.start()
        XCTAssertEqual(back, [.contactRefused(.couldNotBeChecked)])
        XCTAssertEqual(confirm.state, .preparing)
        XCTAssertNil(confirm.recipientCaution)
        XCTAssertFalse(confirm.isConfirmEnabled)
        await confirm.confirm()
        XCTAssertEqual(prompt.calls, 0)
        XCTAssertTrue(payments.reviews.isEmpty)
    }

    // MARK: - The record History names the payment by

    func testASentPaymentRecordsWhomItPaidUnderThePlansNullifiers() async throws {
        let before = UInt64(Date().timeIntervalSince1970 * 1000)
        let outcome = try await sendPrepared(.sent)
        guard case .sent = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(paidRecipients.records.count, 1)
        let written = try XCTUnwrap(paidRecipients.records.first)
        XCTAssertEqual(written.record.recipientAddress, review.recipient.address)
        XCTAssertEqual(written.record.nullifiers, Planner.nullifiers)
        XCTAssertEqual(written.record.recipientIdentityId, contact.contactIdentityId)
        XCTAssertEqual(written.record.name, "alice")
        XCTAssertGreaterThanOrEqual(written.record.handedOverAtMs, before)
        XCTAssertEqual(written.scope, payer)
    }

    /// Someone who is not a contact chose their display name themselves, so History gets their username.
    func testAPersonWhoIsNotAContactIsRecordedUnderTheirUsername() async throws {
        let stranger = Destination(contact: ContactTarget(
            identityId: review.recipient.identityId, username: "mallory123", displayName: "Alice"))
        let executor = makeExecutor()
        let prepared = try await executor.prepare(
            route: .shieldedToContact, destination: stranger, amount: amount, isMax: false,
            sweepCredits: nil, destinationOwner: .unknownToSite)
        _ = await confirmed(prepared, on: executor)
        XCTAssertEqual(paidRecipients.records.map(\.record.name), ["mallory123"])
    }

    /// A record with no notes could never name a row, so none is written; the payment goes on.
    func testAPlanWithNoNotesPaysWithoutARecord() async throws {
        planner.notes = []
        let outcome = try await sendPrepared(.sent)
        guard case .sent = outcome else { return XCTFail("\(outcome)") }
        XCTAssertTrue(paidRecipients.records.isEmpty)
    }

    /// A payer without an identity records under its own scope, which has none.
    func testAPayerWithoutAnIdentityRecordsUnderNoIdentity() async throws {
        liveScope = payerScope(identity: nil, hasUsername: false)
        let outcome = try await sendPrepared(.sent)
        guard case .sent = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(paidRecipients.records.map(\.scope.identityId), [nil])
    }

    /// An outcome not proved yet may still arrive: History names it as well.
    func testAPaymentInProgressIsRecorded() async throws {
        let executor = makeExecutor()
        let prepared = try await executor.prepare(
            route: .shieldedToContact, destination: try destination(), amount: amount, isMax: false,
            sweepCredits: nil, destinationOwner: .unknownToSite)
        payments.outcome = .alreadySubmitted
        let outcome = await confirmed(prepared, on: executor)
        guard case .inFlight = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(paidRecipients.records.map(\.record.recipientAddress), [review.recipient.address])
    }

    /// The SDK saves the payment's History row while it sends: the record is there first, so every state of the row
    /// is named.
    func testTheRecordIsWrittenBeforeThePaymentIsHandedToTheSDK() async throws {
        let executor = makeExecutor()
        let prepared = try await executor.prepare(
            route: .shieldedToContact, destination: try destination(), amount: amount, isMax: false,
            sweepCredits: nil, destinationOwner: .unknownToSite)
        var recordsAtSend: [Data] = []
        payments.onSend = { recordsAtSend = self.paidRecipients.records.map(\.record.recipientAddress) }
        _ = await confirmed(prepared, on: executor)
        XCTAssertEqual(recordsAtSend, [review.recipient.address])
    }

    /// A payment handed over keeps its record whatever its outcome: a Failed row the SDK keeps is named too, and a
    /// refusal by the runner leaves the record as well (AC-18 as amended).
    func testAPaymentHandedOverKeepsItsRecordOnEveryOutcome() async throws {
        let outcomes: [ContactPaymentSendOutcome] = [
            .sent, .busy, .alreadySubmitted, .authCancelled, .staleScope,
            .failed(PlatformWalletError.walletOperation("x")),
        ]
        for outcome in outcomes {
            let recipients = Recipients()
            let executor = makeExecutor(recipients: recipients)
            let prepared = try await executor.prepare(
                route: .shieldedToContact, destination: try destination(), amount: amount, isMax: false,
                sweepCredits: nil, destinationOwner: .unknownToSite)
            payments.outcome = outcome
            _ = await confirmed(prepared, on: executor)
            XCTAssertEqual(recipients.records.map(\.record.recipientAddress), [review.recipient.address], "\(outcome)")
        }
    }

    /// Refused before it is handed over, whatever refused it and whether before the PIN or after it: no record.
    func testAPaymentRefusedBeforeItIsHandedOverRecordsNothing() async throws {
        let refusals: [(String, () -> Void)] = [
            ("another scope", { self.liveScope = nil }),
            ("the sender", { self.payments.refusal = .busy }),
            ("the PIN", { self.prompt.result = .cancelled }),
        ]
        for (name, refuse) in refusals {
            for afterAuthorization in [false, true] {
                // A PIN cancelled after it was given is no case.
                if afterAuthorization, name == "the PIN" { continue }
                liveScope = payer
                payments.refusal = nil
                prompt.result = .authenticated(usedBiometrics: false)
                let executor = makeExecutor()
                let prepared = try await executor.prepare(
                    route: .shieldedToContact, destination: try destination(), amount: amount, isMax: false,
                    sweepCredits: nil, destinationOwner: .unknownToSite)
                if afterAuthorization {
                    guard case .authorized = await executor.authorize(prepared) else { return XCTFail(name) }
                    refuse()
                    _ = await executor.send(prepared)
                } else {
                    refuse()
                    _ = await confirmed(prepared, on: executor)
                }
                XCTAssertTrue(payments.reviews.isEmpty, name)
                XCTAssertTrue(paidRecipients.records.isEmpty, "\(name), after authorization: \(afterAuthorization)")
            }
        }
    }

    // MARK: - A payer without a username (pay-any-username AC-06, AC-07, AC-14)

    /// With no identity, and with a username still in a vote, the payment goes out from Shielded.
    func testAPayerWithoutAUsernamePaysFromShielded() async throws {
        for (name, identity) in [("no identity", nil), ("name in a vote", Optional(payer.identityId))] {
            liveScope = payerScope(identity: identity.flatMap { $0 }, hasUsername: false)
            let executor = makeExecutor()
            let prepared = try await executor.prepare(
                route: .shieldedToContact, destination: try destination(), amount: amount, isMax: false,
                sweepCredits: nil, destinationOwner: .unknownToSite)
            let sent = payments.reviews.count
            _ = await confirmed(prepared, on: executor)
            XCTAssertEqual(payments.reviews.count, sent + 1, name)
            XCTAssertEqual(payments.reviews.last?.source, .account(0), name)
            XCTAssertEqual(payments.reviews.last?.sourceAccount, 0, name)
        }
    }

    func testAPayerWithoutAUsernameCannotPayFromIdentityShielded() async throws {
        liveScope = payerScope(hasUsername: false)
        let result = try await refusal(route: .identityShieldedToContact)
        XCTAssertEqual(result, .couldNotBeChecked)
        XCTAssertTrue(reader.calls.isEmpty)
    }

    /// AC-14: every field of the reviewed scope, a registration or a won vote included.
    func testAChangeOfAnyFieldOfTheReviewedScopeSendsNothing() async throws {
        let changed = [
            ("wallet", payerScope(hasUsername: false, wallet: Data([9]))),
            ("network", payerScope(hasUsername: false, network: "other")),
            ("manager", payerScope(hasUsername: false, manager: ObjectIdentifier(self))),
            ("identity", payerScope(identity: nil, hasUsername: false)),
            ("username", payerScope(hasUsername: true)),
        ]
        for (name, now) in changed {
            liveScope = payerScope(hasUsername: false)
            let executor = makeExecutor()
            let prepared = try await executor.prepare(
                route: .shieldedToContact, destination: try destination(), amount: amount, isMax: false,
                sweepCredits: nil, destinationOwner: .unknownToSite)
            liveScope = now
            let outcome = await confirmed(prepared, on: executor)
            XCTAssertEqual(reason(outcome), .contactScopeChanged, name)
        }
        XCTAssertTrue(payments.reviews.isEmpty)
    }

    /// AC-14: a username that was not read at one end is no change of the payer's state.
    func testAUsernameNotReadAtOneEndIsNoChange() async throws {
        // What the payer's username read as at the review, and at the confirmation.
        let ends: [String: [Bool?]] = [
            "read after the review": [nil, true], "read as none after the review": [nil, false],
            "unread after the review": [true, nil]
        ]
        for (name, read) in ends {
            let (reviewed, live) = (read[0], read[1])
            liveScope = payerScope(hasUsername: reviewed)
            let executor = makeExecutor()
            let prepared = try await executor.prepare(
                route: .shieldedToContact, destination: try destination(), amount: amount, isMax: false,
                sweepCredits: nil, destinationOwner: .unknownToSite)
            liveScope = payerScope(hasUsername: live)
            let sent = payments.reviews.count
            _ = await confirmed(prepared, on: executor)
            XCTAssertEqual(payments.reviews.count, sent + 1, name)
        }
    }

    // MARK: - AC-19, AC-10, AC-20: the scope in the contact's terms

    /// A wallet or network changed between Continue and Confirm: start again from the contact, no Retry.
    func testAnotherWalletOrNetworkAtTheSendStartsAgainFromTheContact() async throws {
        let others = [ExternalSendContext(walletId: Data([2]), network: .testnet),
                      ExternalSendContext(walletId: Data([1]), network: .mainnet)]
        for route in [SendRoute.shieldedToContact, .identityShieldedToContact] {
            for other in others {
                context = ExternalSendContext(walletId: Data([1]), network: .testnet)
                let executor = makeExecutor()
                let prepared = try await executor.prepare(
                    route: route, destination: try destination(), amount: amount, isMax: false, sweepCredits: nil, destinationOwner: .unknownToSite)
                context = other
                let outcome = await confirmed(prepared, on: executor)
                XCTAssertEqual(reason(outcome), .contactScopeChanged, "\(route) \(other)")
                XCTAssertFalse(NotSentReason.contactScopeChanged.offersRetry)
            }
        }
        XCTAssertTrue(payments.reviews.isEmpty)
    }

    /// Another identity at the send is a changed scope, not a contact that stopped being established.
    func testAnotherIdentityAtTheSendStartsAgainFromTheContact() async throws {
        let executor = makeExecutor()
        let prepared = try await executor.prepare(
            route: .shieldedToContact, destination: try destination(), amount: amount, isMax: false,
            sweepCredits: nil, destinationOwner: .unknownToSite)
        liveScope = payerScope(identity: Data(repeating: 0xB2, count: 32))
        let outcome = await confirmed(prepared, on: executor)
        XCTAssertEqual(reason(outcome), .contactScopeChanged)
        XCTAssertTrue(payments.reviews.isEmpty)
    }

    /// The identity's accounts not bound yet (a cold start, a wallet switch): Continue can be tapped again.
    func testAScopeNotBoundYetCouldNotBeChecked() async throws {
        liveScope = nil
        let result = try await refusal()
        XCTAssertEqual(result, .couldNotBeChecked)
        XCTAssertTrue(result?.canContinue ?? false)
        XCTAssertTrue(reader.calls.isEmpty)
        XCTAssertTrue(planner.calls.isEmpty)
    }

    /// The wallet's class of a tip refusal: nothing sent, Retry allowed.
    private static let notSent = PlatformPaymentClass(delivery: .notSent, isRetryable: true)

    func testEachCoordinatorResultHasItsOutcome() async throws {
        let busy = try await sendPrepared(.busy)
        XCTAssertEqual(reason(busy), .anotherPaymentSending)
        let stale = try await sendPrepared(.staleScope)
        XCTAssertEqual(reason(stale), .contactScopeChanged)
        let changed = try await sendPrepared(.failed(.shieldedTipRecipientChanged("x", payment: Self.notSent)))
        XCTAssertEqual(reason(changed), .contactAddressChanged)
        let moved = try await sendPrepared(.failed(.shieldedTipRecipientMismatch("x", payment: Self.notSent)))
        XCTAssertEqual(reason(moved), .contactUsernameMoved)
        let refused = try await sendPrepared(.failed(.shieldedBroadcastFailed("x", payment: Self.notSent)))
        XCTAssertEqual(reason(refused), .rejected)
        // The sync owner's gate refused a held or unread source before the SDK call: nothing sent, the planned notes
        // are not there to spend: back to Send, as Continue's held source (AC-14, AC-15).
        for refusal in [ShieldedSpendRefusal.held(.pending), .held(.awaitingScan), .balanceNotRead] {
            let held = try await sendPrepared(.refused(refusal))
            XCTAssertEqual(reason(held), .balanceChanged, "\(refusal)")
        }
        for outcome in [ContactPaymentSendOutcome.alreadySubmitted, .failed(.unknown("x")),
                        .failed(.shieldedSpendUnconfirmed("x"))] {
            let sent = try await sendPrepared(outcome)
            guard case .inFlight = sent else { return XCTFail("\(outcome): \(sent)") }
        }
    }

    /// One sent-nothing proof (`SpendFailureProof`): a tip refusal the wallet does not class as not sent is in
    /// progress whatever its case, and one it classes not sent is never in progress (AC-16, AC-17).
    func testATipFailureIsReadByTheWalletsClassNotItsCase() async throws {
        for error in [PlatformWalletError.shieldedTipRecipientChanged("x"), .shieldedBroadcastFailed("x"),
                      .walletOperation("x"), .shieldedTipRecipientChanged("x", payment: PlatformPaymentClass(
                          delivery: .maybeSent, isRetryable: false))] {
            let outcome = try await sendPrepared(.failed(error))
            guard case .inFlight = outcome else { return XCTFail("\(error): \(outcome)") }
        }
        let classedNotSent = try await sendPrepared(.failed(.unknown("x", payment: Self.notSent)))
        XCTAssertEqual(reason(classedNotSent), .failed)
    }

    /// AC-14: a plan that no longer holds sends the payer back to Send with no result screen.
    func testAChangedPlanGoesBackToSend() async throws {
        let outcome = try await sendPrepared(.failed(.shieldedPlanChanged("x", payment: Self.notSent)))
        XCTAssertEqual(reason(outcome), .balanceChanged)
    }

    /// AC-15: a pending tip is never offered Retry, and no second read of the recipient decides it: the earlier
    /// payment may be this same one. Only the app's own busy door is another payment being sent, with Retry.
    func testAPendingTipMayStillArriveWithNoSecondRead() async throws {
        for answer in [ContactRecipientAnswer.payable(review), .couldNotBeChecked] {
            reader.answer = .payable(review)
            let prepared = try await prepare()
            let readsAtContinue = reader.calls.count
            reader.answer = answer
            payments.outcome = .failed(.shieldedTipPending("x", payment: Self.notSent))
            let outcome = await confirmed(prepared, on: makeExecutor())
            XCTAssertEqual(reason(outcome), .earlierPaymentMayArrive, "\(answer)")
            XCTAssertEqual(reader.calls.count, readsAtContinue, "no read after the refusal")
        }
        reader.answer = .payable(review)
        let busy = try await sendPrepared(.busy)
        XCTAssertEqual(reason(busy), .anotherPaymentSending)
    }
    /// AC-07: an Identity Shielded scope of another identity or wallet than the payer's is no source.
    func testAnIdentitySourceOfAnotherIdentityOrWalletIsRefused() async throws {
        for other in [payerScope(identity: Data(repeating: 0xB2, count: 32)), payerScope(wallet: Data([9]))] {
            liveScope = other
            do {
                _ = try await prepare(route: .identityShieldedToContact)
                XCTFail("prepared from another payer's source")
            } catch {
                XCTAssertTrue(planner.calls.isEmpty, "\(error)")
            }
        }
    }
}
#endif
