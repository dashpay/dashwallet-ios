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
import SwiftDashSDK
import XCTest

#if DASHPAY
/// The whole username payment (pay-any-username AC-05, AC-14, spec §6): search, pick, pay choice, Send, Confirm and
/// the send, through the real view models, recipient reader, `ExternalSendExecutor` and record store, with fakes at the
/// SDK's edges. Every line the run writes is checked for the typed text, names, identities, addresses, nullifiers,
/// amounts and Platform's raw error text.
@MainActor
final class UsernamePaymentFlowTests: XCTestCase {
    // MARK: - What must never reach the log

    private nonisolated static func bytes(_ count: Int, from start: UInt8, step: UInt8) -> Data {
        Data((0 ..< count).map { start &+ UInt8($0) &* step })
    }

    private let typed = "zanzib"
    private let username = "zanzibarquill.dash"
    private let shownName = "Quillon Marrowby"
    private let strangerId = UsernamePaymentFlowTests.bytes(32, from: 0x5A, step: 7)
    private let formerContactId = Data(repeating: 0xB7, count: 32)
    private let ownIdentityId = UsernamePaymentFlowTests.bytes(32, from: 0x13, step: 5)
    private let address = UsernamePaymentFlowTests.bytes(43, from: 0x9C, step: 3)
    private static let nullifiers = [
        UsernamePaymentFlowTests.bytes(32, from: 0x61, step: 11),
        UsernamePaymentFlowTests.bytes(32, from: 0xE7, step: 13)
    ]
    /// Platform's raw text, carried by every error the fakes throw.
    private static let rawError = "raw-platform-text-zanzibarquill"

    private let amountText = "0.01234567"
    private let amount: UInt64 = 1_234_567
    private static let feeCredits: UInt64 = 114_140_001
    private static let sourceDuffs: UInt64 = 987_654_321

    // MARK: - Fakes at the SDK's edges

    /// The SDK's tip review behind the real recipient reader: one call is one recipient read.
    private final class Reviews: ContactTipReviewing {
        var address = Data()
        var error: Error?
        private(set) var usernames: [String] = []
        var count: Int { usernames.count }

        func reviewShieldedTip(
            source: ShieldedTipSource, username: String, contactIdentityId: Data
        ) async throws -> ShieldedTipReview {
            usernames.append(username)
            if let error { throw error }
            return ShieldedTipReview(
                recipient: ShieldedTipRecipient(identityId: contactIdentityId, address: address),
                change: .new, unresolved: false)
        }
    }

    private final class Ready: ShieldedAccountsReadiness {
        var isReady: Bool { true }

        func waitUntilReady() async {}
    }

    private struct Names: RecipientNameReading {
        let name: String

        func displayName(identityId: Data) async throws -> String? { name }
    }

    private final class Lookup: UsernameLookup {
        var found: [UsernameSearch.Found] = []

        func findUsernames(prefix: String, limit: UInt32) async throws -> [UsernameSearch.Found] { found }
        func resolveUsername(_ username: String) async throws -> Data? { nil }
    }

    private final class Profiles: ContactProfileRefreshing {
        func refresh(contactIdentityId: Data) async {}
    }

    private final class Listed: EstablishedContactChecking {
        var held: [ContactItem] = []

        func contact(contactIdentityId: Data) -> ContactItem? {
            held.first { $0.contactIdentityId == contactIdentityId }
        }
    }

    private final class Balances: ExternalSendBalanceReading {
        var identityShielded: UInt64?

        func spendableBalance(of source: SendSource) async -> UInt64? {
            source == .identityShielded ? identityShielded : UsernamePaymentFlowTests.sourceDuffs
        }
    }

    private struct Fees: SendFeeEstimating {
        func estimate(route: SendRoute, amount: UInt64) async -> SendFeeEstimate { .fee(114_141) }
    }

    private final class NoMax: SendMaxPlanning {
        func maxPlan(route: SendRoute, destination: Destination, limit: SendFundingLimit) async -> SendMaxPlanResult {
            .unavailable(reason: nil)
        }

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
        let id: String?

        func currentIdentity() async -> SelectSourceIdentity? {
            id.map { SelectSourceIdentity(id: $0, username: "me") }
        }
    }

    private final class SourcePlans: ContactSourcePlanChecking {
        func outcome(route: SendRoute, amount: IdentityShieldedSpendAmount) async -> IdentityShieldedPlanOutcome? {
            nil
        }
        func spendableCredits(route: SendRoute) async -> UInt64? { nil }
        func maxRefusal(route: SendRoute) async -> ContactPrepareRefusal? { nil }
    }

    private final class Planner: ShieldedSpendPlanning {
        private(set) var routes: [SendRoute] = []

        func plan(
            route: SendRoute, amount: ShieldedSpendAmount, toCoreAddress: String?
        ) async throws -> PlannedShieldedSpend {
            routes.append(route)
            let credits: UInt64
            switch amount {
            case .exact(let exact): credits = exact
            case .sweepAll: credits = UsernamePaymentFlowTests.sourceDuffs * 1000
            }
            return PlannedShieldedSpend(
                amountCredits: credits, recipientCredits: credits, feeCredits: UsernamePaymentFlowTests.feeCredits,
                totalDebitedCredits: credits + UsernamePaymentFlowTests.feeCredits,
                digest: Data(repeating: 9, count: 32), nullifiers: UsernamePaymentFlowTests.nullifiers)
        }
    }

    private final class Prompt: SendAuthenticationPrompting {
        var didAuthenticate = false

        func authenticate(usingBiometrics: Bool, spendAmount: UInt64?) async -> AuthenticationService.AuthOutcome {
            .authenticated(usedBiometrics: false)
        }
    }

    private final class Payments: ContactPaymentSending {
        var outcome: ContactPaymentSendOutcome = .sent
        private(set) var reviews: [ContactPaymentReview] = []

        func sendContactPayment(_ review: ContactPaymentReview) async -> ContactPaymentSendOutcome {
            reviews.append(review)
            return outcome
        }

        func contactPaymentRefusal(_ review: ContactPaymentReview) -> ContactPaymentSendOutcome? { nil }
    }

    /// The lines handed to the `log:` and `logOutcome:` parameters.
    private final class Injected {
        var lines: [String] = []
    }

    // MARK: - The world

    private let reviews = Reviews()
    private let lookup = Lookup()
    private let listed = Listed()
    private let balances = Balances()
    private let planner = Planner()
    private let payments = Payments()
    private let injected = Injected()
    private let capture = CapturingLogger()
    private let notifications = NotificationCenter()
    private let manager = NSObject()
    private let suiteName = "UsernamePaymentFlowTests"
    private lazy var defaults = UserDefaults(suiteName: suiteName) ?? .standard
    private lazy var records = UsernamePaymentRecordStore(defaults: defaults)
    private lazy var reader = ContactRecipientReader(
        reviewing: reviews, readiness: Ready(), names: Names(name: shownName),
        sleep: { _ in try? await Task.sleep(for: .seconds(3600)) })
    private lazy var presenter = UsernamePayPresenter(
        logName: "Send to username", log: { [injected] in injected.lines.append($0) })

    /// The payer's state as the executor reads it now.
    private var liveScope: PayerScope?
    /// Whether the payer has an identity (and so a username).
    private var hasIdentity = true

    override func setUp() {
        super.setUp()
        defaults.removePersistentDomain(forName: suiteName)
        reviews.address = address
        liveScope = payerScope(identity: true)
        DDLog.add(capture, with: .all)
    }

    override func tearDown() {
        DDLog.remove(capture)
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func payerScope(identity: Bool) -> PayerScope {
        PayerScope(walletId: Data([1]), network: "testnet", managerInstance: ObjectIdentifier(manager),
                   identityId: identity ? ownIdentityId : nil, hasUsername: identity)
    }

    private func becomePayerWithoutIdentity() {
        hasIdentity = false
        liveScope = payerScope(identity: false)
    }

    private lazy var executor = ExternalSendExecutor(
        balances: balances, shieldedPlans: planner, prompt: Prompt(),
        currentContext: { ExternalSendContext(walletId: Data([1]), network: .testnet) },
        currentIdentityId: { [unowned self] in liveScope?.identityId },
        logOutcome: { [injected] _, line in injected.lines.append(line) },
        recipients: reader,
        contactScope: { [unowned self] in liveScope },
        identityShieldedScope: { [unowned self] in
            liveScope?.identityId == nil ? nil : IdentityShieldedScope(
                walletId: Data([1]), network: "testnet", identityId: ownIdentityId, identityIndex: 1,
                managerInstance: ObjectIdentifier(manager))
        },
        contactPayments: { [payments] in payments },
        contactSourcePlans: SourcePlans(),
        paymentRecords: records,
        ensureOnline: {})

    // MARK: - The steps

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
    }

    /// Send to username with `typed` searched; the search finds the one person `identityId`.
    private func searched(finding identityId: Data) async -> SendToContactPickerViewModel {
        lookup.found = [UsernameSearch.Found(identityId: identityId, username: username)]
        let search = UsernameSearch(lookup: lookup, ownIdentityId: { nil }, normalize: { $0 }, sleep: { seconds in
            if seconds == 30 { try? await Task.sleep(for: .seconds(3600)) }
        })
        let payer: PayerUsername = hasIdentity ? .registered : PayerUsername.none
        let picker = SendToContactPickerViewModel(
            contacts: Just(listed.held).eraseToAnyPublisher(), search: search, normalize: { $0 },
            payer: { payer }, identityChanges: Empty().eraseToAnyPublisher())
        picker.searchText = typed
        await waitUntil { picker.others != .searching }
        return picker
    }

    /// The pay choice of someone who is not a contact, picked from the search's «Other users».
    private func strangerChoice() async throws -> ContactPayChoiceViewModel {
        let picker = await searched(finding: strangerId)
        guard case .users(let users, _) = picker.others else {
            XCTFail("the search did not list the person: \(picker.others)")
            throw CancellationError()
        }
        let user = try XCTUnwrap(users.first)
        XCTAssertTrue(presenter.tapPay())
        return ContactPayChoiceViewModel(
            identityId: user.identityId, username: user.username, reader: reader, profiles: Profiles())
    }

    /// The pay choice of a listed contact, whose relationship ends once it is open.
    private func formerContactChoice() async throws -> ContactPayChoiceViewModel {
        listed.held = [ContactItem.fixture(
            idByte: 0xB7, relationship: .established, username: username, profileDisplayName: shownName,
            createdAt: Date(timeIntervalSince1970: 1))]
        let picker = await searched(finding: formerContactId)
        let row = try XCTUnwrap(picker.visibleContacts.first)
        XCTAssertTrue(presenter.tapPay())
        return ContactPayChoiceViewModel(
            picked: row, reader: reader, profiles: Profiles(), contacts: listed, payer: .registered,
            notificationCenter: notifications)
    }

    /// Takes Shielded on the open pay choice.
    private func chooseShielded(
        _ choice: ContactPayChoiceViewModel
    ) throws -> (destination: Destination, host: UsernamePayPresenter.SendHost) {
        var chosen: (Destination, UsernamePayPresenter.SendHost)?
        choice.onShielded = { [presenter] destination, _ in
            guard let host = presenter.chooseShielded() else { return }
            chosen = (destination, host)
        }
        choice.chooseShielded()
        let result = try XCTUnwrap(chosen, "Shielded was not offered: \(choice.shielded)")
        return (result.0, result.1)
    }

    /// Send, loaded, with the amount typed.
    private func amountStep(for destination: Destination) async -> SendAmountViewModel {
        let identity = hasIdentity ? ownIdentityId.toBase58String() : nil
        let send = SendAmountViewModel(
            destination: destination, pinnedSource: nil, balances: balances, feeEstimator: Fees(), maxPlanner: NoMax(),
            converter: Converter(), currentIdentity: Identity(id: identity),
            initialRestoreSync: Just(false).eraseToAnyPublisher(), initialRestoreSyncNow: { false },
            chainSynced: Just(true).eraseToAnyPublisher(), decimalSeparator: ".",
            contactSmallestFee: { UsernamePaymentFlowTests.feeCredits }, contactPlanChecks: SourcePlans(),
            sourceReadability: Empty().eraseToAnyPublisher(), contacts: listed,
            contactsChanged: Empty().eraseToAnyPublisher(), log: { [injected] in injected.lines.append($0) })
        await send.load()
        await send.setAmountText(amountText)
        return send
    }

    /// Continue: the request Send hands on, opened on Confirm and prepared by the executor.
    private func continued(from send: SendAmountViewModel) async throws -> ConfirmViewModel {
        var requests: [SendAmountRequest] = []
        send.onContinue = { requests.append($0) }
        XCTAssertTrue(send.isContinueEnabled, "\(send.state) \(send.amountErrorMessage ?? "")")
        await send.proceed()
        let request = try XCTUnwrap(requests.first)
        let confirm = ConfirmViewModel(
            request: request, recipient: nil, executor: executor, balances: balances, converter: Converter())
        confirm.onBackToSend = { reason in
            if case .contactRefused(let refusal) = reason { send.confirmReportedContactRefusal(refusal) }
        }
        await confirm.start()
        return confirm
    }

    private func confirmed(_ confirm: ConfirmViewModel) async -> [SendOutcome] {
        var outcomes: [SendOutcome] = []
        confirm.onOutcome = { outcomes.append($0) }
        XCTAssertTrue(confirm.isConfirmEnabled)
        await confirm.confirm()
        return outcomes
    }

    private func assertSent(_ outcomes: [SendOutcome], file: StaticString = #filePath, line: UInt = #line) {
        guard outcomes.count == 1, case .sent = outcomes[0] else {
            return XCTFail("\(outcomes)", file: file, line: line)
        }
    }

    private func assertNotCalledAContact(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(text.lowercased().contains("contact"), text, file: file, line: line)
    }

    // MARK: - The log

    /// Every spelling of the run's private values.
    private func forbidden() -> [String] {
        var values = [typed, username, shownName, "Marrowby", Self.rawError]
        var binaries = [strangerId, formerContactId, ownIdentityId, address]
        binaries += Self.nullifiers
        for data in binaries {
            let hex = data.map { String(format: "%02x", $0) }.joined()
            let base58 = data.toBase58String()
            // The first 8 characters too: a shortened value is still the value.
            values += [String(hex.prefix(8)), String(base58.prefix(8)), String(data.base64EncodedString().prefix(8))]
        }
        for mainnet in [true, false] {
            if let shown = Bech32m.shieldedDisplayAddress(raw43: address, mainnet: mainnet) {
                values.append(String(shown.suffix(12)))
            }
        }
        // The amount (duffs, DASH and credits), the fee, the total and the source's balance.
        values += ["1234567", "114140001", "0.0011414", "114141", "1348707", "87654321"]
        return values
    }

    /// No line of the run holds a private value, and each step of the run left a line.
    private func assertCleanLog(expecting kinds: [String], file: StaticString = #filePath, line: UInt = #line) {
        DDLog.flushLog()
        let lines = capture.texts + injected.lines
        XCTAssertFalse(lines.isEmpty, "nothing captured", file: file, line: line)
        for kind in kinds {
            XCTAssertTrue(lines.contains { $0.contains(kind) }, "no «\(kind)» line in \(lines)", file: file, line: line)
        }
        let values = forbidden()
        for text in lines {
            let lowered = text.lowercased()
            for value in values where lowered.contains(value.lowercased()) {
                XCTFail("«\(value)» in the log line: \(text)", file: file, line: line)
            }
        }
    }

    private static let sentKinds = [
        "Username search: sent", "Username search: results", "Send to username: Pay tapped",
        "Send to username: pay choice Shielded", "Contact recipient read: started", "Contact recipient read: payable",
        "Contact payment prepare", "read, payable", "prepared", "USERNAME-PAYMENT record written",
        "External send outcome:", "Send to username: Send ended"
    ]

    // MARK: - The whole flow

    /// AC-05: a person who is not a contact is read once on opening, once per Check again and once on Continue, and is
    /// paid from Identity Shielded with no text calling them a contact.
    func testAPersonWhoIsNotAContactIsPaidFromTheSearchToTheSend() async throws {
        balances.identityShielded = Self.sourceDuffs
        reviews.error = PlatformWalletError.walletOperation(Self.rawError)
        let choice = try await strangerChoice()
        XCTAssertEqual(reviews.count, 0, "the search and the pick read no recipient")
        await choice.open()
        XCTAssertEqual(reviews.count, 1, "one read per opening")
        XCTAssertEqual(choice.shielded, .couldNotBeChecked)
        XCTAssertFalse(choice.offersCore)

        reviews.error = nil
        await choice.checkAgain()
        XCTAssertEqual(reviews.count, 2, "one read per Check again")
        assertNotCalledAContact(choice.shielded.reason(to: choice.name))
        let chosen = try chooseShielded(choice)

        let send = await amountStep(for: chosen.destination)
        XCTAssertEqual(reviews.count, 2, "Send reads no recipient before Continue")
        XCTAssertEqual(send.source, .identityShielded)
        XCTAssertFalse(send.isPayViaCoreVisible)
        XCTAssertNil(send.amountErrorMessage)
        let confirm = try await continued(from: send)
        XCTAssertEqual(reviews.count, 3, "one read per Continue")
        XCTAssertNil(confirm.recipientCaution)
        XCTAssertEqual(confirm.warnings, ["\(shownName) won't see who sent the payment"])

        assertSent(await confirmed(confirm))
        presenter.sendEnded(.closed, contact: nil, host: chosen.host)
        XCTAssertEqual(reviews.count, 3, "Confirm and the send read no recipient")
        XCTAssertEqual(reviews.usernames, Array(repeating: username, count: 3))
        XCTAssertEqual(planner.routes, [.identityShieldedToContact])
        XCTAssertEqual(payments.reviews.map(\.contactIdentityId), [strangerId])
        XCTAssertEqual(
            (records.records(walletId: Data([1]), network: "testnet") ?? [])
                .map(\.recipientIdentityId), [strangerId])
        assertCleanLog(expecting: Self.sentKinds + ["Contact recipient read: not answered", "source=identityShielded"])
    }

    /// AC-05: a contact whose relationship ends after the pick is paid all the same, with no «contact» wording and no
    /// Core way offered.
    func testAFormerContactIsPaidNotRefused() async throws {
        let choice = try await formerContactChoice()
        await choice.open()
        XCTAssertEqual(reviews.count, 1)

        listed.held = []
        notifications.post(name: SwiftDashSDKContactsService.contactsDidChangeNotification, object: nil)
        let delivered = expectation(description: "the list's change reached the sheet")
        DispatchQueue.main.async { delivered.fulfill() }
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(reviews.count, 1, "leaving the list reads nothing")
        let chosen = try chooseShielded(choice)

        let send = await amountStep(for: chosen.destination)
        XCTAssertEqual(send.source, .shielded)
        XCTAssertNil(send.amountErrorMessage)
        XCTAssertFalse(send.isPayViaCoreVisible, "no Core way to someone no longer listed")
        let confirm = try await continued(from: send)
        XCTAssertEqual(reviews.count, 2)
        XCTAssertNil(send.amountErrorMessage)
        XCTAssertEqual(confirm.warnings, ["\(shownName) won't see who sent the payment"])

        assertSent(await confirmed(confirm))
        presenter.sendEnded(.closed, contact: listed.held.first, host: chosen.host)
        XCTAssertEqual(reviews.count, 2)
        XCTAssertEqual(payments.reviews.map(\.contactIdentityId), [formerContactId])
        assertCleanLog(expecting: Self.sentKinds + ["source=shielded"])
    }

    /// A payer without an identity searches, picks and pays from Shielded; the payment is recorded.
    func testAPayerWithoutAnIdentityPaysFromShielded() async throws {
        becomePayerWithoutIdentity()
        let choice = try await strangerChoice()
        await choice.open()
        let chosen = try chooseShielded(choice)
        let send = await amountStep(for: chosen.destination)
        XCTAssertEqual(send.source, .shielded)
        let confirm = try await continued(from: send)
        assertSent(await confirmed(confirm))
        presenter.sendEnded(.closed, contact: nil, host: chosen.host)

        XCTAssertEqual(reviews.count, 2, "one for the opening, one for Continue")
        XCTAssertEqual(planner.routes, [.shieldedToContact])
        XCTAssertEqual(payments.reviews.map(\.source), [.account(0)])
        XCTAssertEqual(
            (records.records(walletId: Data([1]), network: "testnet") ?? []).map(\.recipientIdentityId),
            [strangerId])
        assertCleanLog(expecting: Self.sentKinds)
    }

    // MARK: - A change of the payer's state (AC-14)

    /// A registration that finishes before the review restarts nothing: the open pay choice and Send go on, and
    /// Continue plans with the payer's state at that moment.
    func testAChangeBeforeTheReviewRestartsNothing() async throws {
        becomePayerWithoutIdentity()
        let choice = try await strangerChoice()
        await choice.open()
        let chosen = try chooseShielded(choice)
        let send = await amountStep(for: chosen.destination)

        liveScope = payerScope(identity: true)
        let confirm = try await continued(from: send)
        assertSent(await confirmed(confirm))
        XCTAssertEqual(reviews.count, 2)
        XCTAssertEqual(payments.reviews.map(\.scope), [payerScope(identity: true)])
        assertCleanLog(expecting: ["External send outcome:"])
    }

    /// A registration that finishes after the review sends nothing and records nothing.
    func testAChangeAfterTheReviewSendsNothing() async throws {
        becomePayerWithoutIdentity()
        let choice = try await strangerChoice()
        await choice.open()
        let chosen = try chooseShielded(choice)
        let confirm = try await continued(from: await amountStep(for: chosen.destination))

        liveScope = payerScope(identity: true)
        let outcomes = await confirmed(confirm)

        guard outcomes.count == 1, case .notSent(.contactScopeChanged) = outcomes[0] else {
            return XCTFail("\(outcomes)")
        }
        assertNotCalledAContact(NotSentReason.contactScopeChanged.localizedMessage(to: shownName))
        XCTAssertTrue(payments.reviews.isEmpty)
        XCTAssertEqual(records.records(walletId: Data([1]), network: "testnet"), [])
        assertCleanLog(expecting: ["External send outcome:"])
    }

    // MARK: - Refusals and an unconfirmed send

    /// The name moved between the pay choice and Continue: the reason is on Send and nothing is planned or sent.
    func testANameThatMovedIsRefusedAtContinueWithoutContactWording() async throws {
        let choice = try await strangerChoice()
        await choice.open()
        let chosen = try chooseShielded(choice)
        let send = await amountStep(for: chosen.destination)

        reviews.error = PlatformWalletError.shieldedTipRecipientMismatch(Self.rawError)
        let confirm = try await continued(from: send)

        XCTAssertNotEqual(confirm.state, .ready)
        let reason = try XCTUnwrap(send.amountErrorMessage)
        XCTAssertEqual(reason, ContactPrepareRefusal.usernameMoved.message(to: shownName))
        assertNotCalledAContact(reason)
        XCTAssertFalse(send.isPayViaCoreVisible)
        XCTAssertEqual(reviews.count, 2)
        XCTAssertTrue(planner.routes.isEmpty)
        XCTAssertTrue(payments.reviews.isEmpty)
        assertCleanLog(expecting: ["read, refused usernameMoved", "Contact recipient read: usernameMoved"])
    }

    /// The name moved between Confirm and the send: nothing is sent, the reason has no «contact» wording and no Retry.
    func testANameThatMovedIsRefusedAtTheSendWithoutContactWording() async throws {
        let choice = try await strangerChoice()
        await choice.open()
        let confirm = try await continued(from: await amountStep(for: try chooseShielded(choice).destination))
        payments.outcome = .failed(.shieldedTipRecipientMismatch(
            Self.rawError, payment: PlatformPaymentClass(delivery: .notSent, isRetryable: true)))

        let outcomes = await confirmed(confirm)

        guard outcomes.count == 1, case .notSent(let reason) = outcomes[0] else { return XCTFail("\(outcomes)") }
        XCTAssertEqual(reason, .contactUsernameMoved)
        XCTAssertFalse(reason.offersRetry)
        assertNotCalledAContact(reason.localizedMessage(to: shownName))
        assertCleanLog(expecting: ["External send outcome:"])
    }

    /// An unconfirmed send is in progress: a second tap sends nothing and no Retry is offered.
    func testAnUnconfirmedSendIsInProgressAndNeverOfferedAgain() async throws {
        let choice = try await strangerChoice()
        await choice.open()
        let confirm = try await continued(from: await amountStep(for: try chooseShielded(choice).destination))
        payments.outcome = .failed(.shieldedSpendUnconfirmed(Self.rawError))

        let outcomes = await confirmed(confirm)
        await confirm.confirm()

        guard outcomes.count == 1, case .inFlight = outcomes[0] else { return XCTFail("\(outcomes)") }
        XCTAssertEqual(payments.reviews.count, 1)
        XCTAssertFalse(confirm.isConfirmEnabled)
        assertCleanLog(expecting: ["External send outcome:", "USERNAME-PAYMENT record written"])
    }
}
#endif
