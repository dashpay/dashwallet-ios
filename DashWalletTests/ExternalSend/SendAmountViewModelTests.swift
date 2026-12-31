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

/// The Send screen's ViewModel (SCR-04; AC-01, AC-01b, AC-04, AC-08, AC-09, AC-10, AC-11, AC-12, AC-12b, AC-14,
/// AC-15): only the edges are
/// faked (the balances, the fee estimate, the per-route Max planners, the Current identity, the DASH/fiat
/// conversion); the pair policy, the amount rules and the ViewModel are the real ones.
@MainActor
final class SendAmountViewModelTests: XCTestCase {
    private typealias State = SendAmountViewModel.State

    // MARK: - Fixtures

    private let coreBalance: UInt64 = 500_000_000
    private let shieldedBalance: UInt64 = 300_000_000
    private let platformBalance: UInt64 = 200_000_000
    private let identityCredits: UInt64 = 5_000_000_000
    private let oneDash: UInt64 = 100_000_000
    private let fee: UInt64 = 1_000
    /// An identity's fee, in credits.
    private let identityFeeCredits: UInt64 = 1_000_000
    private let reserveCredits = IdentityCreditBalance.lowBalance
    private let ownID = "OwnIdentityIDxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
    private let otherID = "OtherIdentityIDxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
    private let coreText = "yXeJ5kYtEbCUBY4XzGmcoMvMQUXmM6e8sA"

    private func destination(_ type: Destination.Kind = .coreAddress, text: String? = nil,
                             amountDuffs: UInt64? = nil, requestURL: URL? = nil) -> Destination {
        Destination(type: type, text: text ?? (type == .paymentRequest ? "" : coreText),
                    amountDuffs: amountDuffs, paymentRequestURL: requestURL)
    }

    /// A script-form Platform address: the one destination Core still cannot pay (the SDK's external Platform-address
    /// funding takes P2PKH recipients only), so it exercises a pinned or picked Core being replaced.
    private var scriptPlatformAddress: Destination {
        Destination(type: .platformAddress, text: "tdash1script", isScriptForm: true)
    }

    // MARK: - Fakes

    /// Main-actor isolated, like the test: a call checks its gate and registers its continuation in one step, so the
    /// test never sees a gap between the two.
    @MainActor
    private final class FakeBalances: ExternalSendBalanceReading {
        var table: [SendSource: UInt64] = [:]
        /// When set, a read of this source suspends until `release`.
        var holdSource: SendSource?
        private var held: [CheckedContinuation<Void, Never>] = []
        private(set) var reads = 0

        var isHolding: Bool { !held.isEmpty }

        /// Sources held after a transfer: no balance to spend, and not a failure.
        var heldSources: Set<SendSource> = []
        /// When set, Shielded and Identity Shielded are read from these states as the live reader reads them, and
        /// `table` and `heldSources` answer only the other sources.
        var states: ShieldedSourceStates?

        func spendableBalance(of source: SendSource) async -> UInt64? {
            await sourceBalance(of: source).known
        }

        func sourceBalance(of source: SendSource) async -> SourceBalanceRead {
            reads += 1
            if source == holdSource { await withCheckedContinuation { held.append($0) } }
            if let read = states?.read(source) { return read }
            if heldSources.contains(source) { return .held }
            return table[source].map { .known($0) } ?? .unknown
        }

        func release() {
            holdSource = nil
            held.forEach { $0.resume() }
            held = []
        }
    }

    @MainActor
    private final class FakeIdentity: CurrentIdentityReading {
        var current: SelectSourceIdentity?
        /// The read does not know the Current identity yet (its context or snapshot is loading).
        var isUnknown = false

        func currentIdentityRead() async -> CurrentIdentityRead {
            let unknown = isUnknown
            let identity = await currentIdentity()
            return unknown ? .unknown : .known(identity)
        }
        /// When set, a read suspends until `release` and answers what `current` was when it began.
        var hold = false
        private var held: CheckedContinuation<Void, Never>?
        var isHolding: Bool { held != nil }

        func currentIdentity() async -> SelectSourceIdentity? {
            let answer = current
            if hold { await withCheckedContinuation { held = $0 } }
            return answer
        }

        func release() {
            hold = false
            held?.resume()
            held = nil
        }
    }

    /// Main-actor isolated, like the test: a call checks its gate and registers its continuation in one step, so the
    /// test never sees a gap between the two.
    @MainActor
    private final class FakeEstimator: SendFeeEstimating {
        var defaultResult: SendFeeEstimate = .fee(1_000)
        var results: [SendRoute: SendFeeEstimate] = [:]
        /// When set, the answer depends on the amount (to tell a stale answer from the latest one).
        var byAmount: ((UInt64) -> SendFeeEstimate)?
        /// The estimate for these amounts suspends until `release`, so the `estimating` state can be observed.
        var gatedAmounts: Set<UInt64> = []
        private(set) var calls: [(route: SendRoute, amount: UInt64)] = []
        private var gates: [UInt64: CheckedContinuation<Void, Never>] = [:]
        /// Released before the estimate reached its gate, so it passes straight through instead of waiting forever.
        private var releasedEarly: Set<UInt64> = []

        /// When set, an estimate for this route suspends until `releaseRoute`.
        var holdRoute: SendRoute?
        private var heldRoute: CheckedContinuation<Void, Never>?

        var isHoldingRoute: Bool { heldRoute != nil }

        func estimate(route: SendRoute, amount: UInt64) async -> SendFeeEstimate {
            calls.append((route, amount))
            if route == holdRoute { await withCheckedContinuation { heldRoute = $0 } }
            if gatedAmounts.contains(amount), releasedEarly.remove(amount) == nil {
                await withCheckedContinuation { gates[amount] = $0 }
            }
            return byAmount?(amount) ?? results[route] ?? defaultResult
        }

        func isWaiting(_ amount: UInt64) -> Bool {
            gates[amount] != nil
        }

        func release(_ amount: UInt64) {
            guard let gate = gates.removeValue(forKey: amount) else {
                releasedEarly.insert(amount)
                return
            }
            gate.resume()
        }

        func releaseRoute() {
            holdRoute = nil
            heldRoute?.resume()
            heldRoute = nil
        }
    }

    /// Main-actor isolated, like the test: a call checks its gate and registers its continuation in one step, so the
    /// test never sees a gap between the two.
    @MainActor
    private final class FakeMaxPlanner: SendMaxPlanning {
        /// A route missing from the table has no Max: with its `reasons` entry, or unread (no reason). Duffs, whatever
        /// the source's own unit.
        var table: [SendRoute: UInt64] = [:]
        /// Why a route missing from the table has no Max.
        var reasons: [SendRoute: String] = [:]
        /// The notice a planned Max carries.
        var notices: [SendRoute: String] = [:]
        /// A Shielded sweep plan's exact credits, by route.
        var sweepCredits: [SendRoute: UInt64] = [:]
        /// A Shielded sweep plan's fee for the notes it spends, by route.
        var sweepFees: [SendRoute: UInt64] = [:]
        /// What the funding step answers for any amount.
        var fundingCheck: SendFundingCheck = .notChecked
        private(set) var requested: [SendRoute] = []
        /// When set, a plan for this route suspends until `release`.
        var holdRoute: SendRoute?
        private var held: CheckedContinuation<Void, Never>?

        var isHolding: Bool { held != nil }

        /// The funding limit of each route; none by default.
        var limits: [SendRoute: SendFundingLimit] = [:]
        private(set) var limitReads: [SendRoute] = []
        /// When set, the next limit read suspends until `releaseLimit`; whether it was cancelled is recorded.
        var holdLimit = false
        private var heldLimit: CheckedContinuation<Void, Never>?
        private(set) var cancelledLimitReads = 0
        var isHoldingLimit: Bool { heldLimit != nil }
        func fundingLimit(route: SendRoute) async -> SendFundingLimit {
            limitReads.append(route)
            if holdLimit {
                holdLimit = false
                await withCheckedContinuation { heldLimit = $0 }
                if Task.isCancelled { cancelledLimitReads += 1 }
            }
            return limits[route] ?? .none
        }
        func releaseLimit() {
            holdLimit = false
            heldLimit?.resume()
            heldLimit = nil
        }

        /// Platform to Core answers as the live planner does, from the SDK's Max lookup (`withdrawalProbe`).
        func maxPlan(route: SendRoute, destination: Destination, limit: SendFundingLimit) async -> SendMaxPlanResult {
            requested.append(route)
            let result: SendMaxPlanResult
            if route == .platformToCore {
                result = LiveSendMaxPlanner.withdrawalPlan(withdrawalProbe ?? table[.platformToCore].map {
                    .answered(.answer($0 * 1000, canWithdraw: true, maxCredits: $0 * 1000))
                } ?? .failed)
            } else {
                result = table[route].map {
                    .planned(SendMaxPlan(duffs: $0, sweepCredits: sweepCredits[route], sweepFeeCredits: sweepFees[route],
                                         notice: notices[route]))
                }
                    ?? .unavailable(reason: reasons[route])
            }
            if route == holdRoute { await withCheckedContinuation { held = $0 } }
            return result
        }

        func release() {
            holdRoute = nil
            held?.resume()
            held = nil
        }

        /// When set, a funding check suspends until `releaseFunding`.
        var holdFunding = false
        private var heldFunding: CheckedContinuation<Void, Never>?

        var isHoldingFunding: Bool { heldFunding != nil }

        private(set) var fundingIsMax: [Bool] = []
        /// The amounts the funding step was asked about, in duffs.
        private(set) var fundingAmounts: [UInt64] = []

        /// Platform to Core answers as the live planner does, with the SDK's whole answer (`.withdrawal`): fundable
        /// is accepted with a 3 000 duff fee, not fundable is refused with no reason or range.
        func canFund(route: SendRoute, amount: UInt64, fee: UInt64?, isMax: Bool, limit: SendFundingLimit) async
            -> SendFundingCheck {
            fundingIsMax.append(isMax)
            fundingAmounts.append(amount)
            if holdFunding { await withCheckedContinuation { heldFunding = $0 } }
            // A limit that waits for an earlier Shielded spend, or a ceiling, is read as the live funding step reads it.
            switch limit {
            case .earlierSpendWaiting, .shieldedCeiling:
                return LivePlatformSendFunding.check(amountDuffs: amount, against: limit)
            case .none, .unread, .shieldCapacity:
                break
            }
            guard route.isDecidedBySDKPreflight else { return fundingCheck }
            switch fundingCheck {
            case .notChecked, .fundable: return .withdrawal(.answer(amount * 1000, canWithdraw: true))
            case .notFundable, .aboveShieldedCeiling: return .withdrawal(.answer(amount * 1000, canWithdraw: false))
            case .withdrawal, .unknown, .earlierPaymentPending: return fundingCheck
            }
        }

        /// When set, the Platform to Core Max answer; otherwise the route's `table` entry is the SDK's maximum and a
        /// missing entry is a probe that threw.
        var withdrawalProbe: PlatformWithdrawalMaxProbe?

        func releaseFunding() {
            holdFunding = false
            heldFunding?.resume()
            heldFunding = nil
        }
    }

    private final class FakeFundingCandidates: PlatformFundingCandidatesReading {
        /// nil: the addresses cannot be read.
        var candidates: [PlatformPaymentIdentityFundingPolicy.Candidate]? = []

        func fundingCandidates() async -> [PlatformPaymentIdentityFundingPolicy.Candidate]? {
            candidates
        }
    }

    /// 1 DASH = 50 units of the local currency.
    private final class FakeConverter: SendAmountConverting {
        var rate: Decimal? = 50

        func fiat(forDuffs duffs: UInt64) -> Decimal? {
            rate.map { Decimal(duffs) / 100_000_000 * $0 }
        }

        func duffs(forFiat fiat: Decimal) -> UInt64? {
            guard let rate else { return nil }
            var value = fiat / rate * 100_000_000
            var rounded = Decimal()
            NSDecimalRound(&rounded, &value, 0, .down)
            return NSDecimalNumber(decimal: rounded).uint64Value
        }

        func fiatText(forDuffs duffs: UInt64) -> String? {
            fiat(forDuffs: duffs).map { "$\($0)" }
        }

        func fiatText(forCredits credits: UInt64) -> String? {
            rate.map { "$\(Decimal(credits) / 100_000_000_000 * $0)" }
        }
    }

    private let balances = FakeBalances()
    private let identity = FakeIdentity()
    private let estimator = FakeEstimator()
    private let planner = FakeMaxPlanner()
    private let converter = FakeConverter()
    private let fundingCandidates = FakeFundingCandidates()
    private lazy var platformFunding = FakePlatformSendFunding(candidates: fundingCandidates)

    /// The Platform funding checks the executor makes; the live planner must ask the same ones.
    private final class FakePlatformSendFunding: PlatformSendFundingChecking {
        var withdrawal: SendFundingCheck = .fundable
        var transfer: SendFundingCheck = .fundable
        /// nil: answered from the addresses, as `LivePlatformSendFunding` does.
        var identity: SendFundingCheck?
        private let candidates: FakeFundingCandidates
        /// The credits of the account a Platform transfer pays from; nil reads as unreadable.
        var transferCredits: UInt64?
        private(set) var transferRequests: [[UInt64]] = []
        private(set) var withdrawalAmounts: [UInt64] = []

        init(candidates: FakeFundingCandidates) {
            self.candidates = candidates
        }

        func withdrawalCheck(amountCredits: UInt64) async -> PlatformWithdrawalAmountCheck? {
            withdrawalAmounts.append(amountCredits / 1000)
            switch withdrawal {
            case .withdrawal(let check): return check
            case .notChecked, .fundable: return .answer(amountCredits, canWithdraw: true)
            case .notFundable, .aboveShieldedCeiling: return .answer(amountCredits, canWithdraw: false)
            case .unknown, .earlierPaymentPending: return nil
            }
        }
        /// The SDK's Platform to Core maximum; nil reads as unreadable.
        var withdrawableMax: UInt64?
        func withdrawalMaxProbe() async -> PlatformWithdrawalMaxProbe {
            withdrawableMax.map { .answered(.answer($0 * 1000, canWithdraw: true, maxCredits: $0 * 1000)) } ?? .failed
        }
        func canTransferOnPlatform(amountDuffs: UInt64, feeDuffs: UInt64) async -> SendFundingCheck {
            transferRequests.append([amountDuffs, feeDuffs])
            return transfer
        }
        func canFundIdentity(amountDuffs: UInt64) async -> SendFundingCheck {
            if let identity { return identity }
            guard let list = candidates.candidates else { return .unknown }
            return PlatformPaymentIdentityFundingPolicy.canFund(candidates: list, fundingDuffs: amountDuffs)
                ? .fundable : .notFundable
        }
        func transferAccountCredits() async -> UInt64? { transferCredits }

        /// The SDK's shield preflight; nil reads as a preflight that threw. By default it can shield 10 DASH.
        var capacity: PlatformShieldCapacity? = .init(
            canShield: true, accountBalanceCredits: 1_000_000_000_000, usableBalanceCredits: 1_000_000_000_000,
            feeReserveCredits: 0, maxShieldableCredits: 1_000_000_000_000)
        private(set) var limitReads = 0
        func shieldCapacity() async -> PlatformShieldCapacity? {
            limitReads += 1
            return capacity
        }
        /// The most one Shielded transition can carry, in credits; nil while the notes cannot price one.
        var shieldedCeiling: UInt64? = .max
        func shieldedSpendCeiling(feeKind: PlatformWalletManager.ShieldedFeeKind) async -> UInt64? {
            limitReads += 1
            return shieldedCeiling
        }
        /// What the app's records say of earlier Shielded spends.
        var spendWaiting = ShieldedSpendWaiting.clear
        func shieldedSpendWaiting() async -> ShieldedSpendWaiting { spendWaiting }
    }

    private func livePlanner() -> LiveSendMaxPlanner {
        LiveSendMaxPlanner(fees: estimator, coreRead: coreRead, fundingCandidates: fundingCandidates,
                           platformFunding: platformFunding)
    }

    /// The Core read the live planner gets: the fake balances' Core figure, and a fixed zero reason.
    private var coreRead: @MainActor () -> CoreMaxRead {
        { [balances] in CoreMaxRead(feeAwareMax: 0, spendable: balances.table[.core], zeroReason: "core zero") }
    }

    /// The Current identity as Select source reads it now, handed on with a pick.
    private var currentFacts: SendPairFacts { SendPairFacts(identity: identity.current) }

    private var continued: [SendAmountRequest] = []
    private var restoreSyncBlocks = false

    private var savedMinOutput: (() -> UInt64?)?

    override func tearDown() {
        if let savedMinOutput { ExternalSendFeeEstimator.minOutputCredits = savedMinOutput }
        super.tearDown()
    }

    override func setUp() {
        super.setUp()
        // Platform's minimum address-funds output as the SDK reads it (500,000 credits).
        savedMinOutput = ExternalSendFeeEstimator.minOutputCredits
        ExternalSendFeeEstimator.minOutputCredits = { 500_000 }
        balances.table = [.core: coreBalance, .shielded: shieldedBalance, .platform: platformBalance,
                          .identity: identityCredits]
        identity.current = SelectSourceIdentity(id: ownID, username: "alice")
        planner.table = [.coreToCore: 499_990_000, .shieldedToCore: 299_000_000, .platformToCore: 199_000_000,
                         .coreToShielded: 499_996_000]
        estimator.results = [.shieldedToCore: .fee(2_000), .platformToCore: .fee(3_000),
                             .coreToShielded: .fee(4_000), .identityToCore: .fee(identityFeeCredits)]
    }

    private func makeVM(_ destination: Destination? = nil, pinned: SendSource? = nil,
                        recipient: IdentityRecipient? = nil, load: Bool = true,
                        decimalSeparator: String = ".") async -> SendAmountViewModel {
        let vm = SendAmountViewModel(destination: destination ?? self.destination(), pinnedSource: pinned,
                                     recipient: recipient,
                                     balances: balances, feeEstimator: estimator, maxPlanner: planner,
                                     converter: converter, currentIdentity: identity,
                                     initialRestoreSync: restoreSync(startingAt: restoreSyncBlocks),
                                     chainSynced: chainSyncGate.eraseToAnyPublisher(),
                                     decimalSeparator: decimalSeparator,
                                     contactSmallestFee: { [unowned self] in contactSmallestFee },
                                     contactPlanChecks: contactPlans,
                                     sourceReadability: readability.eraseToAnyPublisher())
        vm.typingDebounce = .zero
        vm.onContinue = { [unowned self] request in continued.append(request) }
        if load { await vm.load() }
        return vm
    }

    /// The smallest transfer fee a contact's Send reads, in credits; nil when it cannot be read.
    private var contactSmallestFee: UInt64?

    /// Feature 1's planner for a contact's paying account, for every view model `makeVM` makes.
    private let contactPlans = NoContactPlanRefusals()

    /// Feature 1's planner for a contact's paying account that refuses nothing and reads nothing; `onCheck` runs while
    /// it is asked about an amount.
    @MainActor
    private final class NoContactPlanRefusals: ContactSourcePlanChecking {
        var onCheck: (() -> Void)?
        func outcome(route: SendRoute, amount: IdentityShieldedSpendAmount) async -> IdentityShieldedPlanOutcome? {
            onCheck?()
            return nil
        }
        func spendableCredits(route: SendRoute) async -> UInt64? { nil }
        func maxRefusal(route: SendRoute) async -> ContactPrepareRefusal? { nil }
    }

    /// A shielded source turning readable or not, for every view model `makeVM` makes; `send` moves it.
    private let readability = PassthroughSubject<SourceReadability, Never>()

    /// Whether the chain is synced, for every view model `makeVM` makes; `send` moves it.
    private let chainSyncGate = CurrentValueSubject<Bool, Never>(true)

    /// The restore-sync gate of the last view model made; `send` moves it.
    private var restoreSyncGate = CurrentValueSubject<Bool, Never>(false)

    private func restoreSync(startingAt running: Bool) -> AnyPublisher<Bool, Never> {
        restoreSyncGate = CurrentValueSubject(running)
        return restoreSyncGate.eraseToAnyPublisher()
    }

    private func waitUntilBalanceHeld() async {
        for _ in 0 ..< 200 where !balances.isHolding {
            await Task.yield()
        }
        XCTAssertTrue(balances.isHolding, "the balance read never started")
    }

    private func waitUntilGated(_ amount: UInt64) async {
        for _ in 0 ..< 200 where !estimator.isWaiting(amount) {
            await Task.yield()
        }
        XCTAssertTrue(estimator.isWaiting(amount), "the estimate never started for \(amount)")
    }

    #if DASHPAY
    /// AC-07: Send refuses a contact payment that is not more than its transfer fee, also when a pick overtook the load
    /// that chose the starting source: the fee is read with the source.
    func testAContactPaymentBelowItsFeeIsRefusedAfterAPickOvertookTheLoad() async throws {
        let fee: UInt64 = 1_000_000_000
        contactSmallestFee = fee
        balances.table = [.core: oneDash, .shielded: oneDash, .platform: oneDash, .identityShielded: oneDash]
        let contact = ContactItem.fixture(
            idByte: 0xC1, relationship: .established, username: "alice", createdAt: Date(timeIntervalSince1970: 1))
        let vm = await makeVM(Destination(contact: try XCTUnwrap(ContactTarget(contact: contact))), load: false)
        identity.hold = true
        let loading = Task { await vm.load() }
        for _ in 0 ..< 200 where !identity.isHolding { await Task.yield() }
        XCTAssertTrue(identity.isHolding)
        await vm.pickSource(.shielded, facts: currentFacts)
        identity.release()
        await loading.value
        XCTAssertEqual(vm.source, .shielded)

        await vm.setAmountText("0.001")

        XCTAssertEqual(vm.amountErrorMessage, ContactPaymentMinimum.refusalOnSend(smallestFeeCredits: fee, to: "alice"))
        XCTAssertFalse(vm.isContinueEnabled)
    }

    /// A contact's fee that could not be read is the operation's last word: a hold that begins while feature 1 is asked
    /// shows the source not read, with no fee failure from the estimate before it.
    func testAContactsUnreadFeeIsNotAFailureWhenAHoldBeginsDuringItsCheck() async throws {
        contactSmallestFee = 1_000
        balances.table = [.core: oneDash, .shielded: oneDash, .platform: oneDash]
        let contact = ContactItem.fixture(
            idByte: 0xC1, relationship: .established, username: "alice", createdAt: Date(timeIntervalSince1970: 1))
        let vm = await makeVM(Destination(contact: try XCTUnwrap(ContactTarget(contact: contact))))
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertFalse(vm.isFeeFailureDialogPresented, "the load's own estimate is read")
        // Only the typed amount's estimate fails: a load that failed would end in a fee failure of its own.
        estimator.results[.shieldedToContact] = .unavailable
        contactPlans.onCheck = { [unowned self] in
            balances.heldSources = [.shielded]
            XCTAssertFalse(vm.isFeeFailureDialogPresented, "no fee failure while feature 1 is asked")
        }

        await vm.setAmountText("0.01")

        XCTAssertEqual(vm.state, .sourceNotRead)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
    }
    #endif

    // MARK: - AC-04 / AC-01: what the screen names

    func testNamesTheDestinationTypeFromTheWholeDestination() async {
        let core = await makeVM(destination(.coreAddress))
        XCTAssertEqual(core.destinationTypeText, "Core address")
        let shielded = await makeVM(destination(.shieldedAddress, text: "shielded-" + coreText))
        XCTAssertEqual(shielded.destinationTypeText, "Shielded address")
        let platform = await makeVM(destination(.platformAddress, text: "platform-" + coreText))
        XCTAssertEqual(platform.destinationTypeText, "Platform address")
    }

    /// A link's `label=` and `message=` are the sender's text: both are labelled unverified unless they are a verified
    /// merchant's, the label is cut to the To title's length without splitting a spelled-out character, and the note
    /// is put on one line and capped, as a payment request's note is.
    func testALinksLabelAndMessageAreLabelledUnverifiedAndCapped() {
        func link(label: String? = nil, message: String? = nil, verified: Bool = false) -> Destination {
            Destination(type: .coreAddress, text: coreText, label: label, message: message, isVerifiedMerchant: verified)
        }
        XCTAssertEqual(SendAmountViewModel.label(of: link(label: " Shop ")), "Unverified recipient: Shop")
        XCTAssertEqual(SendAmountViewModel.label(of: link(label: "Shop", verified: true)), "🔒 Shop")
        XCTAssertNil(SendAmountViewModel.label(of: link(label: "  ")))
        let long = String(repeating: "a", count: 60)
        XCTAssertEqual(SendAmountViewModel.label(of: link(label: long)),
                       "Unverified recipient: " + String(repeating: "a", count: 40) + "...")
        XCTAssertEqual(SendAmountViewModel.label(of: link(label: "🔒")), "Unverified recipient: \\N{LOCK}",
                       "no label can pass for the verified lock")

        XCTAssertEqual(SendAmountViewModel.note(of: link(message: " Order\n42 ")), "Unverified note: Order 42")
        XCTAssertEqual(SendAmountViewModel.note(of: link(message: "Order 42", verified: true)),
                       "Unverified note: Order 42", "a link's message is never signed")
        XCTAssertNil(SendAmountViewModel.note(of: link(message: " \n ")))
        let capped = SendAmountViewModel.note(of: link(message: String(repeating: "b", count: 300)))
        XCTAssertEqual(capped, "Unverified note: " + String(repeating: "b", count: 139) + "…")
    }

    /// The names and notes every confirm screen of a fetched request shows (`BIP70InteractivePolicy`).
    func testThePaymentRequestNameAndNoteRules() {
        XCTAssertEqual(BIP70InteractivePolicy.recipientName(merchantName: nil, isSecure: false), "Unverified recipient")
        XCTAssertEqual(BIP70InteractivePolicy.recipientName(merchantName: " Shop ", isSecure: false),
                       "Unverified recipient: Shop")
        XCTAssertEqual(BIP70InteractivePolicy.recipientName(merchantName: "Shop", isSecure: true), "🔒 Shop")
        XCTAssertNil(BIP70InteractivePolicy.recipientName(merchantName: nil, isSecure: true))
        XCTAssertNil(BIP70InteractivePolicy.note(memo: "", isSecure: false))
        XCTAssertEqual(BIP70InteractivePolicy.note(memo: "Thanks 🙂", isSecure: true), "Thanks 🙂".spellingOutUnicodeNames)
        XCTAssertEqual(BIP70InteractivePolicy.note(memo: "a\nb", isSecure: false), "Unverified note: a b")
    }

    func testShowsAShortenedAddressThatKeepsBothEnds() async {
        let vm = await makeVM()
        XCTAssertLessThan(vm.shortAddress.count, coreText.count)
        XCTAssertTrue(vm.shortAddress.contains("…"))
        XCTAssertTrue(vm.shortAddress.hasPrefix(String(coreText.prefix(6))))
        XCTAssertTrue(vm.shortAddress.hasSuffix(String(coreText.suffix(5))))
    }

    func testShowsTheSourceBalanceWithItsFiatValue() async {
        let vm = await makeVM()
        XCTAssertEqual(vm.source, .core)
        XCTAssertEqual(vm.sourceBalanceText, coreBalance.formattedDashAmount)
        XCTAssertEqual(vm.sourceBalanceFiatText, converter.fiatText(forDuffs: coreBalance))
        XCTAssertNotNil(vm.sourceBalanceFiatText)
    }

    // MARK: - AC-10: the starting source

    func testStartsFromCoreWhenItHoldsABalance() async {
        let vm = await makeVM()
        XCTAssertEqual(vm.source, .core)
        XCTAssertEqual(vm.route, .coreToCore)
    }

    func testASecondLoadKeepsThePickedSourceAndTheTypedAmount() async {
        let vm = await makeVM()
        await vm.pickSource(.platform, facts: currentFacts)
        await vm.setAmountText("0.5")

        await vm.load()

        XCTAssertEqual(vm.source, .platform)
        XCTAssertEqual(vm.amountText, "0.5")
    }

    func testStartsFromTheFirstFundedSourceThatCanPay() async {
        balances.table[.core] = 0
        let vm = await makeVM()
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertEqual(vm.route, .shieldedToCore)
        balances.table[.shielded] = 0
        let platform = await makeVM()
        XCTAssertEqual(platform.source, .platform)
    }

    func testNeverStartsFromIdentityEvenWhenOnlyItIsFunded() async {
        balances.table = [.core: 0, .shielded: 0, .platform: 0, .identity: identityCredits]
        let vm = await makeVM()
        XCTAssertNotEqual(vm.source, .identity)
    }

    func testNoFundedSourceStartsAtTheFirstPayableSourceAtZeroAndBlocksContinue() async {
        balances.table = [.core: 0, .shielded: 0, .platform: 0, .identity: identityCredits]
        let vm = await makeVM(scriptPlatformAddress)
        XCTAssertEqual(vm.source, .shielded, "Core cannot pay a script-form Platform address")
        XCTAssertEqual(vm.sourceBalanceDuffs, 0)
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertFalse(vm.isContinueEnabled)
    }

    func testSkipsASourceThatCannotPayTheDestination() async {
        let vm = await makeVM(scriptPlatformAddress)
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertEqual(vm.route, .shieldedToPlatform)
    }

    /// Core pays someone else's identity (dashpay/platform#5931) and Platform address (#5930).
    func testCorePaysSomeoneElsesIdentityAndPlatformAddress() async {
        let identity = await makeVM(destination(.identityID, text: otherID), recipient: recipient())
        XCTAssertEqual(identity.source, .core)
        XCTAssertEqual(identity.route, .coreToIdentity)
        let platform = await makeVM(Destination(type: .platformAddress, text: "tdash1key", isScriptForm: false))
        XCTAssertEqual(platform.source, .core)
        XCTAssertEqual(platform.route, .coreToPlatform)
    }

    // MARK: - AC-11: DASH and local currency

    func testTypingDashSetsTheDashAmountAndShowsItsFiatValue() async {
        let vm = await makeVM()
        await vm.setAmountText("1")
        XCTAssertEqual(vm.unit, .dash)
        XCTAssertEqual(vm.amountDuffs, oneDash)
        XCTAssertEqual(vm.secondaryAmountText, converter.fiatText(forDuffs: oneDash))
    }

    func testTypingFiatSendsTheConvertedDashAmount() async {
        let vm = await makeVM()
        vm.setUnit(.fiat)
        await vm.setAmountText("25")
        XCTAssertEqual(vm.amountDuffs, oneDash / 2)
        XCTAssertEqual(vm.secondaryAmountText, (oneDash / 2).formattedDashAmount)
        XCTAssertEqual(estimator.calls.last?.amount, oneDash / 2, "the estimate runs on the DASH amount")
        await vm.proceed()
        XCTAssertEqual(continued.last?.amount, oneDash / 2)
    }

    func testSwitchingUnitConvertsTheTextAndRoundTripsToTheSameDashAmount() async {
        let vm = await makeVM()
        await vm.setAmountText("1")
        vm.setUnit(.fiat)
        XCTAssertEqual(vm.amountText, "50")
        XCTAssertEqual(vm.amountDuffs, oneDash)
        vm.setUnit(.dash)
        XCTAssertEqual(vm.amountText, "1")
        XCTAssertEqual(vm.amountDuffs, oneDash)
    }

    // MARK: - O34: one decimal separator, the keypad's

    func testTheLocaleSeparatorTypesParsesAndFillsTheAmount() async {
        let vm = await makeVM(decimalSeparator: "\u{66B}")
        await vm.keypadInput("1\u{66B}5")
        XCTAssertEqual(vm.amountDuffs, oneDash + oneDash / 2)

        await vm.tapMax()
        XCTAssertEqual(vm.amountText, "4\u{66B}9999")
        vm.setUnit(.fiat)
        XCTAssertFalse(vm.amountText.contains("."), vm.amountText)
        XCTAssertFalse(vm.dashAmountDisplay.contains("."), vm.dashAmountDisplay)
    }

    func testAnAmountTextThatDoesNotParseWholeIsNoAmount() async {
        let vm = await makeVM(decimalSeparator: ",")
        for text in ["1.5", "1,5,3", "1,5.3", "1x"] {
            await vm.setAmountText(text)
            XCTAssertEqual(vm.amountDuffs, 0, text)
            XCTAssertFalse(vm.isContinueEnabled, text)
        }
        await vm.setAmountText("1,5")
        XCTAssertEqual(vm.amountDuffs, oneDash + oneDash / 2)
    }

    func testTheKeypadRefusesMoreDecimalsThanTheUnitHasWithTheLocaleSeparator() async {
        let vm = await makeVM(decimalSeparator: "\u{66B}")
        await vm.keypadInput("0\u{66B}12345678")
        await vm.keypadInput("0\u{66B}123456789")
        XCTAssertEqual(vm.amountText, "0\u{66B}12345678")
    }

    func testWithoutARateFiatIsUnavailableAndDashEntryStillWorks() async {
        converter.rate = nil
        let vm = await makeVM()
        XCTAssertFalse(vm.isFiatAvailable)
        XCTAssertNil(vm.sourceBalanceFiatText)
        vm.setUnit(.fiat)
        XCTAssertEqual(vm.unit, .dash)
        await vm.setAmountText("1")
        XCTAssertEqual(vm.amountDuffs, oneDash)
        XCTAssertEqual(vm.state, .ready)
    }

    func testWithARateFiatIsAvailable() async {
        let vm = await makeVM()
        XCTAssertTrue(vm.isFiatAvailable)
    }

    // MARK: - Continue

    func testAnEmptyAmountBlocksContinue() async {
        let vm = await makeVM()
        XCTAssertEqual(vm.state, .amountEmpty)
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.proceed()
        XCTAssertTrue(continued.isEmpty)
    }

    func testAValidAmountEnablesContinueAndHandsOnRouteDestinationAmountAndIsMax() async {
        let dest = destination()
        let vm = await makeVM(dest)
        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .ready)
        XCTAssertTrue(vm.isContinueEnabled)
        await vm.proceed()
        XCTAssertEqual(continued, [SendAmountRequest(route: .coreToCore, destination: dest, amount: oneDash,
                                                     isMax: false, isOwnIdentityDestination: false)])
    }

    // MARK: - AC-19: a restored wallet's initial sync

    func testDuringTheInitialRestoreSyncACoreSourceCannotContinue() async {
        restoreSyncBlocks = true
        for dest in [destination(), destination(.shieldedAddress, text: "dash1-shielded")] {
            let vm = await makeVM(dest, pinned: .core)
            await vm.setAmountText("1")
            XCTAssertEqual(vm.source, .core)
            XCTAssertTrue(vm.isBlockedBySync, "\(dest.type)")
            XCTAssertFalse(vm.isContinueEnabled, "\(dest.type)")
            await vm.proceed()
        }
        XCTAssertTrue(continued.isEmpty)
    }

    func testDuringTheInitialRestoreSyncAnotherSourceStillContinues() async {
        restoreSyncBlocks = true
        let vm = await makeVM(pinned: .platform)
        await vm.setAmountText("1")
        XCTAssertEqual(vm.source, .platform)
        XCTAssertFalse(vm.isBlockedBySync)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    func testOnceTheRestoreSyncIsDoneACoreSourceContinues() async {
        let vm = await makeVM(pinned: .core)
        await vm.setAmountText("1")
        XCTAssertFalse(vm.isBlockedBySync)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    func testTheEstimateRunsForTheRouteAndAmount() async {
        let vm = await makeVM()
        await vm.setAmountText("1")
        XCTAssertEqual(estimator.calls.last?.route, .coreToCore)
        XCTAssertEqual(estimator.calls.last?.amount, oneDash)
        XCTAssertEqual(vm.fee, fee)
    }

    // MARK: - AC-08, AC-12b: the Core to Identity top-up minimum

    private let topUpMinimum = DWIdentityRegistrationCoordinator.minimumCoreTopUpDuffs

    /// The DASH text the keypad would type for `duffs`.
    private func typed(_ duffs: UInt64) -> String {
        "\(Decimal(duffs) / Decimal(oneDash))"
    }

    /// The SDK applies its minimum to the lock, which carries the top-up's Platform fee on top of the amount: a funded
    /// 50,000-duff top-up continues, with the amount the holder typed.
    func testASmallCoreToIdentityAmountWhoseLockMeetsTheMinimumContinues() async {
        let vm = await makeVM(destination(.identityID, text: ownID), recipient: recipient(own: true))
        XCTAssertEqual(vm.route, .coreToIdentity)

        await vm.setAmountText(typed(50_000))

        XCTAssertEqual(vm.state, .ready)
        XCTAssertNil(vm.amountErrorMessage)
        await vm.proceed()
        XCTAssertEqual(continued.map(\.amount), [50_000])
        XCTAssertGreaterThanOrEqual(
            50_000 + ExternalSendFeeEstimator.coreTopUpPlatformFeeDuffs, topUpMinimum, "the lock meets the SDK minimum")
    }

    /// A Core to Identity Max can never build a lock below the SDK's top-up minimum: the lock carries the top-up's
    /// Platform fee, which is that minimum, so any Max of at least one duff meets it; a Max of nothing is not offered,
    /// to the holder's own identity or someone else's.
    func testACoreToIdentityMaxNeverBuildsALockBelowTheTopUpMinimum() async {
        XCTAssertEqual(ExternalSendFeeEstimator.coreTopUpPlatformFeeDuffs, topUpMinimum)
        XCTAssertEqual(ExternalSendFeeEstimator.minimumCoreTopUpAmountDuffs(), 1)
        XCTAssertEqual(LiveCoreTwoStepSend.identityTopUpLockDuffs(
            amountDuffs: 1, platformFeeDuffs: ExternalSendFeeEstimator.coreTopUpPlatformFeeDuffs), topUpMinimum + 1)
        planner.table[.coreToIdentity] = 0
        for (text, own) in [(ownID, true), (otherID, false)] {
            let vm = await makeVM(destination(.identityID, text: text), recipient: recipient(text, own: own))
            await vm.tapMax()
            XCTAssertNotEqual(vm.state, .ready, "own: \(own)")
            XCTAssertFalse(vm.isContinueEnabled)
        }
    }

    func testACoreToIdentityMaxBelowTheOldAmountFloorContinues() async {
        planner.table[.coreToIdentity] = topUpMinimum - 100
        let vm = await makeVM(destination(.identityID, text: ownID), recipient: recipient(own: true))

        await vm.tapMax()

        XCTAssertEqual(vm.amountDuffs, topUpMinimum - 100, "Max fills the value")
        XCTAssertEqual(vm.state, .ready)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    /// A typed Shielded to Core or Identity to Core amount below Platform's minimum withdrawal is refused on Send with
    /// the minimum, the one the send path refuses it by, instead of only at send. The typed amount is what the Core
    /// recipient receives (#1606, `WithdrawalCoreFee`): the Core fee is added on top at the SDK call, so the minimum
    /// is Platform's `min_withdrawal_amount` alone, in recipient terms.
    func testAWithdrawalToCoreBelowPlatformsMinimumIsBelowMinimumOnSend() async {
        let minimumDuffs: UInt64 = 1_000
        XCTAssertEqual(IdentityWithdrawViewModel.minimumWithdrawalCredits, minimumDuffs * 1000)
        for route in [SendRoute.shieldedToCore, .identityToCore] {
            XCTAssertEqual(ExternalSendExecutor.minimumWithdrawalCredits(route), minimumDuffs * 1000, "\(route)")
        }
        for (source, route) in [(SendSource.shielded, SendRoute.shieldedToCore), (.identity, .identityToCore)] {
            let vm = await makeVM(pinned: source)
            XCTAssertEqual(vm.route, route)
            await vm.setAmountText((Decimal(minimumDuffs - 1) / 100_000_000).description)
            XCTAssertEqual(vm.state, .belowMinimum, "\(route)")
            XCTAssertEqual(vm.amountErrorMessage,
                           "The minimum amount you can send is \(minimumDuffs.formattedDashAmount)", "\(route)")
            XCTAssertFalse(vm.isContinueEnabled)
            await vm.setAmountText((Decimal(minimumDuffs) / 100_000_000).description)
            XCTAssertEqual(vm.state, .ready, "\(route): the minimum itself")
        }
    }

    /// A Core to Core amount below the Core output minimum is refused on Send with that minimum, typed or Max, instead
    /// of reaching the build, which refuses it (`refuseOutputsBelowMinimum`) and Confirm would read as a fee failure.
    func testACoreToCoreAmountBelowTheOutputMinimumIsBelowMinimumOnSend() async {
        let minimum = CoreTxConstants.minOutputAmount
        let vm = await makeVM()
        XCTAssertEqual(vm.route, .coreToCore)
        await vm.setAmountText(typed(minimum - 1))
        XCTAssertEqual(vm.state, .belowMinimum)
        XCTAssertEqual(vm.amountErrorMessage, "The minimum amount you can send is \(minimum.formattedDashAmount)")
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.setAmountText(typed(minimum))
        XCTAssertEqual(vm.state, .ready, "the minimum itself")

        // A Max below the minimum is no Max: unavailable, with the same minimum reason.
        planner.table[.coreToCore] = minimum - 1
        let max = await makeVM()
        await max.tapMax()
        XCTAssertEqual(max.state, .maxUnavailable, "Max")
        XCTAssertEqual(max.amountErrorMessage, "The minimum amount you can send is \(minimum.formattedDashAmount)")
        XCTAssertFalse(max.isContinueEnabled)
    }

    /// The Identity Max goes through the same minimum check as every other source's: an Identity to Core Max below
    /// Platform's minimum withdrawal is unavailable with Send's minimum reason, never filled in.
    func testAnIdentityToCoreMaxBelowTheMinimumWithdrawalIsUnavailable() async {
        // Platform's `min_withdrawal_amount` for the recipient; the Core fee is carried on top (`WithdrawalCoreFee`).
        let minimumDuffs: UInt64 = 1_000
        balances.table[.identity] = identityFeeCredits + reserveCredits + (minimumDuffs - 1) * 1_000
        let vm = await makeVM(pinned: .identity)
        XCTAssertEqual(vm.route, .identityToCore)
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 0, "not filled in")
        XCTAssertEqual(vm.state, .maxUnavailable)
        XCTAssertEqual(vm.amountErrorMessage, "The minimum amount you can send is \(minimumDuffs.formattedDashAmount)")
        XCTAssertFalse(vm.isContinueEnabled)
    }

    func testTheTopUpMinimumAppliesOnlyToCoreToIdentity() async {
        let core = await makeVM()
        await core.setAmountText(typed(topUpMinimum - 1))
        XCTAssertEqual(core.state, .ready, "Core to Core")
        let platform = await makeVM(destination(.identityID, text: ownID), pinned: .platform,
                                    recipient: recipient(own: true))
        XCTAssertEqual(platform.route, .platformToIdentity)
        await platform.setAmountText(typed(topUpMinimum - 1))
        XCTAssertEqual(platform.state, .ready, "Platform to Identity")
    }

    /// Send reads every route's minimum from the executor's one table (`ExternalSendExecutor.routeMinimum`), in duffs
    /// rounded up: Platform's minimum output on every payment to a Platform address, an identity top-up's and credit
    /// transfer's minimum, the withdrawal minimum; a minimum that cannot be read is none to check against, and the
    /// amount is the fee failure (Try again), typed or Max. Platform to Platform below the minimum output is refused.
    func testSendAndItsMaxReadEveryRouteMinimumFromTheOneTable() async {
        let expected: [SendRoute: UInt64] = [
            .coreToPlatform: 500, .platformToPlatform: 500, .identityToPlatform: 500, .platformToIdentity: 200,
            .identityToIdentity: 100, .shieldedToCore: 1_000, .identityToCore: 1_000
        ]
        for (route, minimum) in expected {
            XCTAssertEqual(SendAmountViewModel.minimumDuffs(route), minimum, "\(route)")
            let below = SendMaxPlanResult.planned(SendMaxPlan(duffs: minimum - 1, sweepCredits: nil))
            XCTAssertEqual(LiveSendMaxPlanner.checkingMinimum(below, route: route),
                           .unavailable(reason: SendAmountViewModel.minimumAmountText(minimum)), "\(route)")
        }
        for route in [SendRoute.platformToCore, .coreToShielded, .shieldedToShielded, .shieldedToPlatform,
                      .shieldedToIdentity, .platformToShielded] {
            XCTAssertNil(SendAmountViewModel.minimumDuffs(route), "\(route)")
        }

        let key = Destination(type: .platformAddress, text: "tdash1key", isScriptForm: false)
        let vm = await makeVM(key, pinned: .platform)
        XCTAssertEqual(vm.route, .platformToPlatform)
        await vm.setAmountText(typed(499))
        XCTAssertEqual(vm.state, .belowMinimum)
        XCTAssertEqual(vm.amountErrorMessage, "The minimum amount you can send is \(UInt64(500).formattedDashAmount)")
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.setAmountText(typed(500))
        XCTAssertNotEqual(vm.state, .belowMinimum, "the minimum itself")

        ExternalSendFeeEstimator.minOutputCredits = { nil }
        // Identity to Platform keeps the protocol's minimum without the address wallet.
        XCTAssertEqual(SendAmountViewModel.minimumDuffs(.identityToPlatform), 500)
        for route in [SendRoute.coreToPlatform, .platformToPlatform] {
            XCTAssertNil(SendAmountViewModel.minimumDuffs(route), "\(route)")
            let max = SendMaxPlanResult.planned(SendMaxPlan(duffs: 1_000_000, sweepCredits: nil))
            XCTAssertEqual(LiveSendMaxPlanner.checkingMinimum(max, route: route), .unavailable(reason: nil), "\(route)")
        }
        await vm.setAmountText(typed(600))
        XCTAssertEqual(vm.state, .feeFailed, "an unreadable minimum: Try again")
    }

    /// A Core payment to a Platform address below Platform's minimum address-funds output (`min_output_amount`, as the
    /// SDK reads it: 500,000 credits) is refused on Send, typed or Max, before any lock is built.
    func testACoreToPlatformAmountBelowPlatformsMinimumOutputIsBelowMinimumOnSend() async {
        let saved = ExternalSendFeeEstimator.minOutputCredits
        ExternalSendFeeEstimator.minOutputCredits = { 500_000 }
        defer { ExternalSendFeeEstimator.minOutputCredits = saved }
        let key = Destination(type: .platformAddress, text: "tdash1key", isScriptForm: false)
        let vm = await makeVM(key)
        XCTAssertEqual(vm.route, .coreToPlatform)
        await vm.setAmountText(typed(499))
        XCTAssertEqual(vm.state, .belowMinimum)
        XCTAssertEqual(vm.amountErrorMessage, "The minimum amount you can send is \(UInt64(500).formattedDashAmount)")
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.setAmountText(typed(500))
        XCTAssertEqual(vm.state, .ready, "the minimum itself")
        // A Max below the minimum is no Max: unavailable, with the same minimum reason.
        planner.table[.coreToPlatform] = 499
        let max = await makeVM(key)
        await max.tapMax()
        XCTAssertEqual(max.state, .maxUnavailable, "Max")
        XCTAssertEqual(max.amountErrorMessage, "The minimum amount you can send is \(UInt64(500).formattedDashAmount)")
        // A Max whose minimum cannot be read is no Max either: the fee failure, with Try again.
        ExternalSendFeeEstimator.minOutputCredits = { nil }
        planner.table[.coreToPlatform] = 600
        let unread = await makeVM(key)
        await unread.tapMax()
        XCTAssertEqual(unread.state, .feeFailed, "Max, minimum unreadable")
        XCTAssertFalse(unread.isContinueEnabled)
        ExternalSendFeeEstimator.minOutputCredits = { 500_000 }

        // A minimum that cannot be read lets nothing through: the fee failure, with Try again.
        ExternalSendFeeEstimator.minOutputCredits = { nil }
        await vm.setAmountText(typed(600))
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertFalse(vm.isContinueEnabled)
    }

    func testAnAmountAboveTheBalanceSaysTheBalanceIsNotEnough() async {
        let vm = await makeVM()
        await vm.setAmountText("6")
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertEqual(vm.amountErrorMessage, "Balance not enough")
    }

    // MARK: - AC-08: Max and the balance check

    func testMaxFillsTheAmountTheRoutePlannerReturnsAndCarriesIsMax() async {
        let vm = await makeVM()
        await vm.tapMax()
        XCTAssertEqual(planner.requested.last, .coreToCore)
        XCTAssertEqual(vm.amountDuffs, 499_990_000)
        XCTAssertEqual(vm.amountText, UInt64(499_990_000).formattedDashAmountWithoutCurrencySymbol)
        XCTAssertEqual(vm.state, .ready)
        await vm.proceed()
        XCTAssertEqual(continued.last?.amount, 499_990_000)
        XCTAssertEqual(continued.last?.isMax, true)
    }

    func testAMaxTheFundingStepCannotPayIsNotEnoughAndContinueIsDisabled() async {
        let vm = await makeVM()
        await vm.tapMax()
        XCTAssertEqual(vm.state, .ready)

        planner.fundingCheck = .notFundable
        await vm.tapMax()

        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertFalse(vm.isContinueEnabled)
    }

    /// A sweep plan of 123_456_789 credits shows as 123_456 duffs; Continue hands on the plan's exact credits, which
    /// the coordinator checks the sweep against. A typed amount after it hands on none.
    func testShieldedMaxHandsOnThePlansExactCreditsAndATypedAmountDropsThem() async {
        balances.table[.core] = 0
        planner.table[.shieldedToCore] = 123_456
        planner.sweepCredits[.shieldedToCore] = 123_456_789
        let vm = await makeVM()
        await vm.tapMax()
        await vm.proceed()
        XCTAssertEqual(continued.last?.amount, 123_456)
        XCTAssertEqual(continued.last?.sweepCredits, 123_456_789)

        await vm.setAmountText("1")
        await vm.proceed()
        XCTAssertEqual(continued.last?.isMax, false)
        XCTAssertNil(continued.last?.sweepCredits)
    }

    /// A Shielded Max shows its sweep plan's fee for the notes it spends (credits rounded up to duffs), not the
    /// two-action estimate; a typed amount after it is estimated again.
    func testShieldedMaxShowsTheSweepPlansFee() async {
        balances.table[.core] = 0
        planner.sweepFees[.shieldedToCore] = 7_000_001
        let vm = await makeVM()
        await vm.tapMax()
        XCTAssertEqual(vm.fee, 7_001)
        XCTAssertTrue(vm.isContinueEnabled)
        await vm.setAmountText("1")
        XCTAssertEqual(vm.fee, 2_000)
    }

    func testMaxUsesTheRoutePlannerOfEachSource() async {
        balances.table[.core] = 0
        let shielded = await makeVM()
        await shielded.tapMax()
        XCTAssertEqual(planner.requested.last, .shieldedToCore)
        XCTAssertEqual(shielded.amountDuffs, 299_000_000)

        balances.table[.shielded] = 0
        let platform = await makeVM()
        await platform.tapMax()
        XCTAssertEqual(planner.requested.last, .platformToCore)
        XCTAssertEqual(platform.amountDuffs, 199_000_000)

        balances.table = [.core: coreBalance, .shielded: 0, .platform: 0]
        let drain = await makeVM(destination(.shieldedAddress, text: "shielded-" + coreText))
        await drain.tapMax()
        XCTAssertEqual(planner.requested.last, .coreToShielded)
        XCTAssertEqual(drain.amountDuffs, 499_996_000)
    }

    func testMaxKeepsTheExactDuffsWhileShownInFiat() async {
        planner.table[.coreToCore] = 123_456_789
        let vm = await makeVM()
        vm.setUnit(.fiat)
        await vm.tapMax()
        XCTAssertEqual(vm.amountText, "61.73")
        XCTAssertEqual(vm.amountDuffs, 123_456_789, "not re-derived from the rounded fiat text")
        await vm.proceed()
        XCTAssertEqual(continued.last?.amount, 123_456_789)
        XCTAssertEqual(continued.last?.isMax, true)
    }

    private func waitUntilPlanHeld() async {
        for _ in 0 ..< 200 where !planner.isHolding {
            await Task.yield()
        }
        XCTAssertTrue(planner.isHolding, "the Max plan never started")
    }

    /// The Core Max plan lands after the holder moved to Shielded: it is dropped, so the Shielded send is not a
    /// sweep of the Core amount.
    func testAMaxPlanOvertakenByASourceChangeIsDropped() async {
        let vm = await makeVM()
        planner.holdRoute = .coreToCore
        let max = Task { await vm.tapMax() }
        await waitUntilPlanHeld()
        XCTAssertTrue(vm.isPlanningMax)
        XCTAssertFalse(vm.isContinueEnabled, "Continue waits for the plan")

        await vm.pickSource(.shielded, facts: currentFacts)
        planner.release()
        await max.value

        XCTAssertFalse(vm.isPlanningMax)
        XCTAssertEqual(vm.route, .shieldedToCore)
        XCTAssertEqual(vm.amountDuffs, 0, "the Core plan's amount does not land on the Shielded route")
        XCTAssertEqual(vm.state, .amountEmpty)
        await vm.proceed()
        XCTAssertTrue(continued.isEmpty)
    }

    /// A second Max tap while the first plan runs starts no second plan, so the two cannot overwrite each other.
    func testMaxIsOffWhileAMaxPlanRuns() async {
        let vm = await makeVM()
        planner.holdRoute = .coreToCore
        let max = Task { await vm.tapMax() }
        await waitUntilPlanHeld()

        XCTAssertFalse(vm.isMaxEnabled)
        await vm.tapMax()
        XCTAssertEqual(planner.requested, [.coreToCore], "the second tap started no plan")

        planner.release()
        await max.value
        XCTAssertTrue(vm.isMaxEnabled)
    }

    func testAMaxPlanOvertakenByAnAmountEditIsDropped() async {
        let vm = await makeVM()
        planner.holdRoute = .coreToCore
        let max = Task { await vm.tapMax() }
        await waitUntilPlanHeld()

        await vm.setAmountText("1")
        planner.release()
        await max.value

        XCTAssertEqual(vm.amountDuffs, oneDash)
        XCTAssertEqual(vm.amountText, "1")
        await vm.proceed()
        XCTAssertEqual(continued.last?.amount, oneDash)
        XCTAssertEqual(continued.last?.isMax, false)
    }

    /// An edit that lands after a Max tap but before its plan started (the tap's balance read is held) overtakes it
    /// whole: the plan never starts, it leaves no Max planning behind, and the typed amount stands.
    func testAnEditBeforeTheMaxPlanStartsLeavesNoPlanning() async {
        let vm = await makeVM()
        balances.holdSource = .core
        let max = Task { await vm.tapMax() }
        await waitUntilBalanceHeld()
        await vm.setAmountText("1")
        balances.release()
        await max.value
        XCTAssertTrue(planner.requested.isEmpty, "the plan never started")
        XCTAssertFalse(vm.isPlanningMax)
        XCTAssertEqual(vm.amountDuffs, oneDash)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    func testAMaxPlanNobodyOvertookFillsTheMax() async {
        let vm = await makeVM()
        planner.holdRoute = .coreToCore
        let max = Task { await vm.tapMax() }
        await waitUntilPlanHeld()
        planner.release()
        await max.value

        XCTAssertFalse(vm.isPlanningMax)
        XCTAssertEqual(vm.amountDuffs, 499_990_000)
        await vm.proceed()
        XCTAssertEqual(continued.last?.isMax, true)
    }

    func testEditingTheAmountAfterMaxClearsIsMax() async {
        let vm = await makeVM()
        await vm.tapMax()
        await vm.setAmountText("1")
        await vm.proceed()
        XCTAssertEqual(continued.last?.isMax, false)
        XCTAssertEqual(continued.last?.amount, oneDash)
    }

    /// A Max of 0 duffs leaves nothing to send: it says why, never clears the field silently.
    func testAMaxPlannedAsZeroSaysWhy() async {
        planner.table[.coreToCore] = 0
        let vm = await makeVM()
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 0)
        XCTAssertEqual(vm.state, .maxUnavailable)
        XCTAssertEqual(vm.amountErrorMessage, SendAmountViewModel.balanceNotEnoughText)
        planner.notices[.coreToCore] = "why"
        await vm.retryFee()
        XCTAssertEqual(vm.amountErrorMessage, "why", "the plan's own words when it has them")
        balances.table[.core] = 0
        await vm.retryFee()
        XCTAssertEqual(vm.state, .maxUnavailable, "with its reason and Try again, also on an empty source")
        balances.table[.core] = coreBalance
        planner.table[.coreToCore] = 2 * coreBalance
        planner.fundingCheck = .unknown
        await vm.tapMax()
        XCTAssertEqual(vm.state, .feeFailed, "a Max with an unknown verdict, even above the balance less the fee")
        (planner.table[.shieldedToCore], planner.reasons[.shieldedToCore]) = (nil, "still confirming")
        await vm.pickSource(.shielded, facts: currentFacts)
        XCTAssertEqual(vm.state, .maxUnavailable, "a Max moved to a Shielded sweep still confirming says why, verdict unknown")
    }

    /// An Identity Max below one duff leaves nothing to send, and says so.
    func testAnIdentityMaxBelowOneDuffSaysWhy() async {
        balances.table[.identity] = identityFeeCredits + reserveCredits + 500
        let vm = await makeVM(pinned: .identity)
        XCTAssertEqual(vm.route, .identityToCore)
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 0)
        XCTAssertEqual(vm.state, .maxUnavailable)
        XCTAssertEqual(vm.amountErrorMessage, SendAmountViewModel.balanceNotEnoughText)
    }

    /// A Max reason over a typed amount shows whatever the typed amount's own state (not enough here), and goes with
    /// the next answer after a source read, on every route.
    func testAMaxReasonOverATypedAmountShowsAndGoesWithTheNextAnswerOnEveryRoute() async {
        for (source, route) in [(SendSource.core, SendRoute.coreToCore), (.shielded, .shieldedToCore)] {
            planner.table[route] = nil
            planner.reasons[route] = "pending"
            let vm = await makeVM(pinned: source)
            await vm.setAmountText("9")
            XCTAssertEqual(vm.state, .notEnough)
            await vm.tapMax()
            XCTAssertEqual(vm.state, .notEnough)
            XCTAssertEqual(vm.amountErrorMessage, "pending", "\(route): the tap never looks ignored")

            await vm.retryFee()
            XCTAssertEqual(vm.amountErrorMessage, SendAmountViewModel.balanceNotEnoughText,
                           "\(route): the reread's answer replaces the Max line")
        }
    }

    /// A first Max tap over a typed amount whose route has no Max now (an earlier payment pending) says why and leaves
    /// the typed amount as it is, checked against the balance, until the amount changes.
    func testAFirstMaxWithAReasonOverATypedAmountSaysWhyAndLeavesTheTypedAmount() async {
        planner.table[.coreToCore] = nil
        planner.reasons[.coreToCore] = "pending"
        let vm = await makeVM()
        await vm.setAmountText("1")
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, oneDash)
        XCTAssertEqual(vm.state, .ready)
        XCTAssertEqual(vm.amountErrorMessage, "pending")
        await vm.proceed()
        XCTAssertEqual(continued.last?.isMax, false)
        await vm.setAmountText("2")
        XCTAssertNil(vm.amountErrorMessage)
    }

    /// AC-01b, AC-08: a first Max that finds nothing never ends silently, on any route and source. With a reason
    /// (an earlier payment still pending, a balance too low for the fee) it says why with Try again; when nothing
    /// could be read it is the fee failure with Try again; either way the field is not sent until a plan lands.
    func testAFirstMaxOnAnEmptyFieldThatFindsNothingSaysWhyOrIsTheFeeFailure() async {
        let shieldedDestination = destination(.shieldedAddress, text: "shielded-" + coreText)
        let cases: [(SendSource, Destination, SendRoute)] = [
            (.core, destination(), .coreToCore), (.core, shieldedDestination, .coreToShielded),
            (.shielded, destination(), .shieldedToCore), (.shielded, shieldedDestination, .shieldedToShielded),
            (.platform, shieldedDestination, .platformToShielded),
            (.platform, destination(.platformAddress), .platformToPlatform),
            (.platform, destination(.identityID, text: ownID), .platformToIdentity),
            (.core, destination(.identityID, text: ownID), .coreToIdentity),
            (.shielded, destination(.identityID, text: ownID), .shieldedToIdentity)]
        for (source, destination, route) in cases {
            planner.table[route] = nil
            planner.reasons[route] = "why \(route)"
            let vm = await makeVM(destination, pinned: source)
            XCTAssertEqual(vm.route, route)
            await vm.tapMax()
            XCTAssertEqual(vm.state, .maxUnavailable, "\(route)")
            XCTAssertEqual(vm.amountErrorMessage, "why \(route)")
            XCTAssertTrue(vm.isFeeRetryOffered, "\(route)")
            XCTAssertFalse(vm.isContinueEnabled)
            XCTAssertFalse(vm.isFeeFailureDialogPresented)

            planner.reasons[route] = nil
            await vm.retryFee()
            XCTAssertEqual(vm.state, .feeFailed, "\(route): nothing could be read")
            XCTAssertNil(vm.amountErrorMessage, "the dialog says it")
            XCTAssertTrue(vm.isFeeFailureDialogPresented, "\(route)")
            vm.dismissFeeFailureDialog()
            XCTAssertTrue(vm.isFeeRetryOffered, "\(route)")

            planner.table[route] = 10_000_000
            await vm.retryFee()
            XCTAssertEqual(vm.amountDuffs, 10_000_000, "\(route): Try again plans the Max")
            XCTAssertEqual(vm.state, .ready, "\(route)")
            XCTAssertNil(vm.amountErrorMessage)
        }
    }

    /// A first Max over a typed amount that could not read anything is the fee failure with Try again, and the typed
    /// amount is not sent as typed: Try again plans the Max it asked for.
    func testAFirstMaxThatCouldNotReadAnythingOverATypedAmountIsTheFeeFailure() async {
        planner.table[.coreToCore] = nil
        let vm = await makeVM()
        await vm.setAmountText("1")
        await vm.tapMax()
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertFalse(vm.isContinueEnabled)
        planner.table[.coreToCore] = 2 * oneDash
        await vm.retryFee()
        XCTAssertEqual(vm.amountDuffs, 2 * oneDash)
        await vm.proceed()
        XCTAssertEqual(continued.last?.isMax, true)
    }

    /// A Max Confirm refused whose re-plan finds nothing says why (here an earlier payment still pending), with Try
    /// again, instead of repeating "Couldn't calculate the network fee".
    func testAConfirmRefusedMaxWhoseReplanFindsNothingSaysWhy() async {
        let vm = await makeVM()
        await vm.tapMax()
        planner.table[.coreToCore] = nil
        planner.reasons[.coreToCore] = "pending"
        await vm.confirmReportedNotEnough()
        XCTAssertEqual(vm.state, .maxUnavailable)
        XCTAssertEqual(vm.amountErrorMessage, "pending")
        XCTAssertTrue(vm.isFeeRetryOffered)
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.proceed()
        XCTAssertTrue(continued.isEmpty)
    }

    /// One rule for the line under the amount: a Max tap that found nothing is shown in every state but the fee
    /// failure, a typed Platform to Core amount the SDK refuses included; a planned Max's own notice never hides a fee
    /// failure or a refusal.
    func testAMaxThatFoundNothingIsShownInEveryStateButTheFeeFailureAndAPlannedMaxsNoticeHidesNoFailure() async {
        let toCore = await makeVM(pinned: .platform)
        planner.fundingCheck = .notFundable
        await toCore.setAmountText("1")
        XCTAssertEqual(toCore.state, .withdrawalRefused)
        planner.withdrawalProbe = .answered(.answer(1, canWithdraw: false, reason: "Only dust"))
        await toCore.tapMax()
        XCTAssertEqual(toCore.state, .withdrawalRefused)
        XCTAssertEqual(toCore.amountErrorMessage, "Only dust", "the Max tap over a refused amount says why")

        planner.fundingCheck = .notChecked
        planner.notices[.coreToShielded] = "too many"
        let drain = await makeVM(destination(.shieldedAddress, text: "shielded-" + coreText), pinned: .core)
        await drain.tapMax()
        XCTAssertEqual(drain.amountErrorMessage, "too many")
        drain.confirmReportedFeeFailure()
        XCTAssertEqual(drain.state, .feeFailed)
        drain.dismissFeeFailureDialog()
        XCTAssertEqual(drain.amountErrorMessage, SendAmountViewModel.feeFailureHeading, "the notice hides no failure")
        planner.fundingCheck = .notFundable
        await drain.retryFee()
        XCTAssertEqual(drain.state, .notEnough)
        XCTAssertEqual(drain.amountErrorMessage, SendAmountViewModel.balanceNotEnoughText, "nor a refusal")
    }

    /// AC-01b: the fee failure wins over a Max reason kept over a typed amount: under the open dialog there is no line,
    /// after Close the fee-failure heading. A tap-time failure and a preparation failure alike; the next answer after
    /// preparation's ends the Max line.
    func testTheFeeFailureWinsOverAKeptMaxReason() async {
        planner.table[.coreToCore] = nil
        planner.reasons[.coreToCore] = "pending"
        let tap = await makeVM()
        await tap.setAmountText("1")
        estimator.results[.coreToCore] = .unavailable
        await tap.tapMax()
        XCTAssertEqual(tap.state, .feeFailed)
        XCTAssertTrue(tap.isFeeFailureDialogPresented)
        XCTAssertNil(tap.amountErrorMessage)
        tap.dismissFeeFailureDialog()
        XCTAssertEqual(tap.amountErrorMessage, SendAmountViewModel.feeFailureHeading)

        estimator.results[.coreToCore] = nil
        let prep = await makeVM()
        await prep.setAmountText("1")
        await prep.tapMax()
        XCTAssertEqual(prep.amountErrorMessage, "pending")
        prep.confirmReportedFeeFailure()
        XCTAssertNil(prep.amountErrorMessage, "the dialog says it")
        prep.dismissFeeFailureDialog()
        XCTAssertEqual(prep.amountErrorMessage, SendAmountViewModel.feeFailureHeading)
        await prep.retryFee()
        XCTAssertEqual(prep.state, .ready)
        XCTAssertNil(prep.amountErrorMessage, "preparation's answer ended the Max line")
    }

    /// Platform to Core: a Max reason kept over a typed amount stays while preparation's re-ask of the SDK runs, and
    /// the SDK's answer replaces it: its refusal shows, not the stale reason.
    func testAPreparationFailureEndsAPlatformToCoreMaxLineWithTheSDKsNextAnswer() async {
        let vm = await makeVM(pinned: .platform)
        await vm.setAmountText("1")
        planner.withdrawalProbe = .answered(.answer(1, canWithdraw: false, reason: "Only dust"))
        await vm.tapMax()
        XCTAssertEqual(vm.amountErrorMessage, "Only dust")

        planner.holdFunding = true
        vm.confirmReportedFeeFailure()
        for _ in 0 ..< 200 where !planner.isHoldingFunding { await Task.yield() }
        XCTAssertTrue(planner.isHoldingFunding)
        XCTAssertEqual(vm.amountErrorMessage, "Only dust", "a running check replaces nothing")
        planner.fundingCheck = .withdrawal(.answer(oneDash * 1000, canWithdraw: false, reason: "Below the minimum"))
        planner.releaseFunding()
        await vm.preparationRecheck?.value
        XCTAssertEqual(vm.state, .withdrawalRefused)
        XCTAssertEqual(vm.amountErrorMessage, "Below the minimum")
    }

    /// A Max that carries the old Send's notice (a drain of too many separate payments) shows it next to the amount.
    func testAMaxWithANoticeShowsIt() async {
        let vm = await makeVM(destination(.shieldedAddress, text: "shielded-" + coreText), pinned: .core)
        planner.notices[.coreToShielded] = "too many"
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 499_996_000)
        XCTAssertEqual(vm.state, .ready)
        XCTAssertEqual(vm.amountErrorMessage, "too many")
    }

    /// A Max tap on an amount that already is a Max and cannot be planned again keeps it a Max that is not sent: it is
    /// never guessed from balance minus fee nor sent as a typed amount.
    func testATapOnAMaxThatCannotBePlannedAgainKeepsItUnsent() async {
        planner.table[.coreToCore] = coreBalance
        let vm = await makeVM()
        await vm.tapMax()
        XCTAssertEqual(vm.state, .ready)
        planner.table[.coreToCore] = nil
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, coreBalance, "an unplannable Max is not guessed from balance minus fee")
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.proceed()
        XCTAssertTrue(continued.isEmpty)
    }

    func testPickingASourceWhoseMaxCannotBePlannedDropsMax() async {
        planner.table[.coreToCore] = coreBalance
        planner.table[.platformToCore] = nil
        let vm = await makeVM()
        await vm.tapMax()
        await vm.pickSource(.platform, facts: currentFacts)
        XCTAssertEqual(planner.requested.last, .platformToCore)
        // Platform to Core says why its Max lookup found nothing (here: it could not be asked), with Try again.
        XCTAssertEqual(vm.state, .withdrawalRefused, "the Core Max is not sent from Platform as a typed amount")
        XCTAssertEqual(vm.amountErrorMessage, InternalTransferViewModel.platformWithdrawalPreflightUnavailableMessage)
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.setAmountText("0.5")
        await vm.proceed()
        XCTAssertEqual(continued.last?.isMax, false)
    }

    func testReturnFromConfirmWhenMaxCannotBePlannedAnyMoreDropsMax() async {
        planner.table[.coreToCore] = coreBalance - 1_000
        let vm = await makeVM()
        await vm.tapMax()
        balances.table[.core] = 100_000_000
        planner.table[.coreToCore] = nil
        await vm.confirmReportedNotEnough()
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertFalse(vm.isContinueEnabled)
    }

    /// O62: a Max that cannot be planned again stays a Max: Try again with the plan still unavailable keeps Continue
    /// off, and once a plan lands the new Max is sent as a Max; the old amount is never sent as a typed one.
    func testAMaxThatCannotBePlannedAgainIsNeverSentAsATypedAmount() async {
        let vm = await makeVM()
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 499_990_000)
        vm.confirmReportedFeeFailure()
        planner.table[.coreToCore] = nil

        await vm.retryFee()
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.retryFee()
        XCTAssertEqual(vm.state, .feeFailed, "a second unavailable plan keeps the Max intent")

        planner.table[.coreToCore] = 299_990_000
        await vm.retryFee()
        XCTAssertEqual(vm.amountDuffs, 299_990_000)
        XCTAssertEqual(vm.state, .ready)
        await vm.proceed()
        XCTAssertEqual(continued.last?.isMax, true)
        XCTAssertEqual(continued.last?.amount, 299_990_000)
    }

    /// O62: editing the amount ends a Max that could not be planned again; the edit is a typed amount.
    func testEditingAnUnplannedMaxMakesItATypedAmount() async {
        let vm = await makeVM()
        await vm.tapMax()
        planner.table[.coreToCore] = nil
        await vm.confirmReportedNotEnough()
        XCTAssertEqual(vm.state, .feeFailed)

        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .ready)
        await vm.proceed()
        XCTAssertEqual(continued.last?.isMax, false)
    }

    func testAMaxAmountIsTrustedEvenWhenItPlusTheFeeExceedsTheBalance() async {
        planner.table[.coreToCore] = coreBalance
        let vm = await makeVM()
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, coreBalance)
        XCTAssertEqual(vm.state, .ready, "a planner amount is not re-checked on Send")
        XCTAssertTrue(vm.isContinueEnabled)
        await vm.setAmountText("5")
        XCTAssertEqual(vm.state, .notEnough, "an edit clears isMax and the check applies again")
    }

    private func address(_ firstByte: UInt8, credits: UInt64) -> PlatformPaymentIdentityFundingPolicy.Candidate {
        PlatformPaymentIdentityFundingPolicy.Candidate(
            addressType: 0, hash: Data([firstByte] + Array(repeating: 0, count: 19)), balance: credits)
    }

    /// Send tells the funding check whether the amount is a Max, as preparation does.
    func testSendAsksTheFundingCheckWithTheMaxIntent() async {
        let vm = await makeVM()
        await vm.setAmountText("1")
        XCTAssertEqual(planner.fundingIsMax.last, false)
        await vm.tapMax()
        XCTAssertEqual(planner.fundingIsMax.last, true)
    }

    /// A Platform to Core withdrawal is quoted by the SDK for an exact amount, which refuses zero: with no amount
    /// entered Send asks nothing, says nothing failed, and Max works as the first amount.
    func testPlatformToCoreWithNoAmountAsksNothingAndMaxIsTheFirstAmount() async {
        estimator.results[.platformToCore] = .unavailable
        planner.fundingCheck = .unknown
        let vm = await makeVM(pinned: .platform)

        XCTAssertEqual(vm.route, .platformToCore)
        XCTAssertEqual(vm.state, .amountEmpty)
        XCTAssertFalse(estimator.calls.contains { $0.route == .platformToCore && $0.amount == 0 })
        XCTAssertTrue(vm.isMaxEnabled)

        estimator.results[.platformToCore] = .fee(3_000)
        planner.fundingCheck = .fundable
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 199_000_000)
        XCTAssertEqual(vm.state, .ready)
    }

    /// The SDK's refusal of a Platform to Core amount says why in its own words, and Try again asks it again: the
    /// SDK reports a balance read that timed out as a refusal too, so it can pass once the network is back (AC-01b).
    /// It is never "Balance not enough" and never the fee-failure dialog.
    func testAPlatformToCoreRefusalShowsTheSDKsReasonAndOffersTryAgain() async {
        let vm = await makeVM(pinned: .platform)
        planner.fundingCheck = .withdrawal(.answer(oneDash * 1000, canWithdraw: false, reason: "Could not reach a node"))
        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .withdrawalRefused)
        XCTAssertEqual(vm.amountErrorMessage, "Could not reach a node")
        XCTAssertTrue(vm.isFeeRetryOffered)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
        XCTAssertFalse(vm.isContinueEnabled)

        planner.fundingCheck = .fundable
        await vm.retryFee()
        XCTAssertEqual(planner.fundingAmounts.last, oneDash, "the same amount is asked again")
        XCTAssertEqual(vm.state, .ready)
        XCTAssertNil(vm.amountErrorMessage)
    }

    /// An amount outside the range the SDK reported is told by that range, as on the old Send.
    func testAPlatformToCoreAmountBelowTheSDKsMinimumNamesTheMinimum() async {
        let vm = await makeVM(pinned: .platform)
        let refusal = PlatformWithdrawalAmountCheck.answer(
            1_000 * 1000, canWithdraw: false, reason: "below minimum", minCredits: 50_000 * 1000)
        planner.fundingCheck = .withdrawal(refusal)
        await vm.setAmountText("0.00001")
        XCTAssertEqual(vm.state, .withdrawalRefused)
        XCTAssertEqual(vm.amountErrorMessage, "The smallest amount you can withdraw is 0.0005 DASH.")
        XCTAssertNotEqual(vm.amountErrorMessage, "below minimum", "the range, not the raw reason")
    }

    /// After a refusal, typing or deleting asks again without a fee-failure dialog: the refusal went with the
    /// refused amount.
    func testEditingAfterAPlatformToCoreRefusalShowsNoFeeFailure() async {
        let vm = await makeVM(pinned: .platform)
        planner.fundingCheck = .notFundable
        await vm.setAmountText("3")
        XCTAssertEqual(vm.state, .withdrawalRefused)

        await vm.setAmountText("30")
        XCTAssertEqual(vm.state, .withdrawalRefused)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)

        await vm.setAmountText("")
        XCTAssertEqual(vm.state, .amountEmpty)
        XCTAssertNil(vm.amountErrorMessage)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
    }

    /// One SDK answer per amount gives both the fee and the verdict: the fee estimator is not asked for Platform to
    /// Core.
    func testPlatformToCoreAsksTheSDKOncePerAmountForFeeAndVerdict() async {
        let vm = await makeVM(pinned: .platform)
        let before = planner.fundingAmounts.count
        await vm.setAmountText("1")
        XCTAssertEqual(Array(planner.fundingAmounts.dropFirst(before)), [oneDash])
        XCTAssertFalse(estimator.calls.contains { $0.route == .platformToCore })
        XCTAssertEqual(vm.fee, 3_000)
        XCTAssertEqual(vm.state, .ready)
    }

    /// While the SDK is asked about a new amount the last fee stays shown: Continue is off, not progress.
    func testTypingOnPlatformToCoreKeepsTheLastFeeAndNeverLoads() async {
        let vm = await makeVM(pinned: .platform)
        await vm.setAmountText("1")
        XCTAssertEqual(vm.fee, 3_000)
        planner.holdFunding = true
        let typing = Task { await vm.setAmountText("1.5") }
        for _ in 0 ..< 200 where !planner.isHoldingFunding { await Task.yield() }
        XCTAssertTrue(planner.isHoldingFunding)
        XCTAssertFalse(vm.isContinueLoading, "no progress per keystroke")
        XCTAssertFalse(vm.isContinueEnabled, "the new amount's verdict is pending")
        XCTAssertEqual(vm.fee, 3_000)
        planner.holdFunding = false
        planner.releaseFunding()
        await typing.value
        XCTAssertEqual(vm.state, .ready)
    }

    /// The SDK's preflight of the exact amount decides a Platform to Core withdrawal: an amount it accepts is ready
    /// even when the balance read at opening, in duffs, says it does not fit (funds arrived since, or rounding).
    func testPlatformToCoreTakesTheSDKVerdictOverTheBalanceSnapshot() async {
        let vm = await makeVM(pinned: .platform)
        planner.fundingCheck = .fundable
        await vm.setAmountText("2.00000001") // one duff above platformBalance
        XCTAssertEqual(vm.state, .ready, "the SDK accepts it")

        planner.fundingCheck = .notFundable
        await vm.setAmountText("0.1")
        XCTAssertEqual(vm.state, .withdrawalRefused, "the SDK refuses it")
    }

    /// Send opened while the Platform balance read zero, and a deposit arrived while it stayed open: the zero read
    /// decides nothing, the SDK's answer for the amount does. Max asks the SDK too.
    func testPlatformToCoreOpenedAtZeroIsDecidedByTheSDK() async {
        balances.table[.platform] = 0
        let vm = await makeVM(pinned: .platform)
        XCTAssertEqual(vm.route, .platformToCore)
        XCTAssertEqual(vm.state, .amountEmpty, "a zero read is not \"not enough\" before the SDK is asked")
        XCTAssertTrue(vm.isMaxEnabled)

        planner.fundingCheck = .fundable
        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .ready, "the SDK reads the deposit on chain")
        XCTAssertTrue(vm.isContinueEnabled)

        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 199_000_000)
        XCTAssertEqual(vm.state, .ready)
    }

    /// The SDK's plan refused a typed Shielded amount at Continue: Send shows why under the amount and keeps Continue
    /// on, so the next tap plans again; an edit, a source change or the next Continue clears the reason. Only a
    /// refusal an app update alone lifts keeps Continue off. Core to Core keeps its mark (Continue off).
    func testATypedShieldedRefusalAtContinueShowsItsReasonWithoutBlocking() async {
        let vm = await makeVM(pinned: .shielded)
        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .ready)

        await vm.confirmReportedNotEnough()
        XCTAssertEqual(vm.state, .ready)
        XCTAssertEqual(vm.amountErrorMessage, SendAmountViewModel.balanceNotEnoughText)
        XCTAssertTrue(vm.isContinueEnabled)

        // (An earlier payment pending clears once a read no longer waits: `testAnEarlierPaymentPendingKeepsItsReason…`.)
        for refusal in [ShieldedRefusal.outsideWithdrawalRange, .tooManyNotes, .needsRecovery] {
            await vm.confirmReportedAmountRefused(refusal)
            XCTAssertEqual(vm.state, .ready, "\(refusal)")
            XCTAssertEqual(vm.amountErrorMessage, refusal.typedReason)
            XCTAssertTrue(vm.isContinueEnabled, "\(refusal)")
        }

        // The next Continue replaces the reason with its own result.
        await vm.proceed()
        XCTAssertNil(vm.amountErrorMessage)
        XCTAssertEqual(continued.count, 1)

        await vm.confirmReportedAmountRefused(.tooManyNotes)
        await vm.setAmountText("0.5")
        XCTAssertNil(vm.amountErrorMessage, "an edit clears it")

        await vm.confirmReportedAmountRefused(.permanent)
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertEqual(vm.amountErrorMessage, ShieldedRefusal.permanentText)
        XCTAssertFalse(vm.isContinueEnabled, "only an update lifts it")
        await vm.retryFee()
        XCTAssertFalse(vm.isContinueEnabled, "a new read keeps it")
        await vm.setAmountText("0.4")
        XCTAssertTrue(vm.isContinueEnabled)
        XCTAssertNil(vm.amountErrorMessage)

        // Core to Core keeps its mark until the amount changes.
        let core = await makeVM()
        await core.setAmountText("1")
        await core.confirmReportedNotEnough()
        XCTAssertEqual(core.state, .notEnough)
        XCTAssertFalse(core.isContinueEnabled)
    }

    /// SCR-04 «source not read»: Send follows its source's readability both ways while it is open. A hold that begins
    /// drops the amount's running work and shows the source not read, with Continue off and the amount kept; its end
    /// reads the source again and estimates the amount again. Another source's event changes nothing on screen.
    func testAHoldThatBeginsWhileSendIsOpenShowsTheSourceNotReadAndItsEndReadsItAgain() async {
        let vm = await makeVM(pinned: .shielded)
        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .ready)
        XCTAssertTrue(vm.isContinueEnabled)

        readability.send(SourceReadability(source: .identityShielded, isReadable: false))
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertEqual(vm.state, .ready, "another source's hold")

        // The hold begins while the next amount is being estimated: that estimate's answer lands on no screen.
        estimator.gatedAmounts = [oneDash / 2]
        let estimating = Task { await vm.setAmountText("0.5") }
        await waitUntilGated(oneDash / 2)
        balances.heldSources = [.shielded]
        readability.send(SourceReadability(source: .shielded, isReadable: false))
        for _ in 0 ..< 200 where vm.state != .sourceNotRead { await Task.yield() }
        XCTAssertEqual(vm.state, .sourceNotRead)
        XCTAssertFalse(vm.isContinueEnabled)
        estimator.gatedAmounts = []
        estimator.release(oneDash / 2)
        await estimating.value
        XCTAssertEqual(vm.state, .sourceNotRead, "the estimate the hold overtook changes nothing")
        XCTAssertEqual(vm.amountText, "0.5")

        balances.heldSources = []
        let estimates = estimator.calls.count
        readability.send(SourceReadability(source: .shielded, isReadable: true))
        for _ in 0 ..< 200 where vm.state != .ready { await Task.yield() }
        XCTAssertEqual(vm.state, .ready)
        XCTAssertTrue(vm.isContinueEnabled)
        XCTAssertEqual(vm.amountText, "0.5")
        XCTAssertGreaterThan(estimator.calls.count, estimates, "the amount is estimated again")
    }

    /// A Core lock only coins still confirming would fund, at Continue: Send says they are still confirming, in the
    /// old Send's words, never the fee failure or not enough. A typed amount keeps Continue on (it prepares again)
    /// until an edit clears the reason (as "not enough": the next Continue asks again); a Max is planned again, and
    /// the planner's confirming reason shows.
    func testACoreLockFundedOnlyOnceFinalSaysTheFundsAreStillConfirming() async {
        let confirming = SendAmountError.fundsStillConfirming(70_000_000, nothingUsableYet: false).errorDescription
        let cases: [(Destination, SendRoute, Destination.Kind)] = [
            (destination(.shieldedAddress, text: "shielded-" + coreText), .coreToShielded, .shieldedAddress),
            (destination(.identityID, text: otherID), .coreToIdentity, .identityID),
            (Destination(type: .platformAddress, text: "tdash1key", isScriptForm: false), .coreToPlatform,
             .platformAddress)]
        for (destination, route, kind) in cases {
            let recipient = kind == .identityID ? recipient(otherID) : nil
            let vm = await makeVM(destination, recipient: recipient)
            XCTAssertEqual(vm.route, route)
            await vm.setAmountText("1")
            await vm.confirmReportedStillConfirming(70_000_000, nothingUsableYet: false)
            XCTAssertEqual(vm.state, .ready, "\(route)")
            XCTAssertEqual(vm.amountErrorMessage, confirming, "\(route)")
            XCTAssertTrue(vm.isContinueEnabled, "\(route): Continue prepares again")
            await vm.setAmountText("0.5")
            XCTAssertNil(vm.amountErrorMessage, "\(route): an edit clears it")
        }

        // A Max: planned again, and the coins still confirming are why there is none.
        for (destination, route) in [(destination(.identityID, text: otherID), SendRoute.coreToIdentity),
                                     (Destination(type: .platformAddress, text: "tdash1key", isScriptForm: false),
                                      .coreToPlatform)] {
            planner.table[route] = 100_000_000
            let vm = await makeVM(destination, recipient: route == .coreToIdentity ? recipient(otherID) : nil)
            await vm.tapMax()
            XCTAssertEqual(vm.state, .ready, "\(route)")
            planner.table[route] = nil
            planner.reasons[route] = SendAmountError.fundsStillConfirming(
                70_000_000, nothingUsableYet: true).errorDescription
            await vm.confirmReportedStillConfirming(70_000_000, nothingUsableYet: true)
            XCTAssertEqual(vm.state, .maxUnavailable, "\(route)")
            XCTAssertEqual(vm.amountErrorMessage, planner.reasons[route], "\(route)")
            XCTAssertFalse(vm.isContinueEnabled, "\(route)")
            planner.reasons[route] = nil
        }
    }

    /// Send's funding check finds an earlier Shielded spend still confirming before any Continue: the earlier-payment
    /// reason under the amount, not the fee failure, and Continue plans again.
    func testAnEarlierSpendConfirmingIsItsReasonOnSendBeforeAnyContinue() async {
        let vm = await makeVM(pinned: .shielded)
        planner.fundingCheck = .earlierPaymentPending
        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .ready)
        XCTAssertEqual(vm.amountErrorMessage, NotSentReason.earlierPaymentPending.localizedMessage)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
        XCTAssertTrue(vm.isContinueEnabled)
        planner.fundingCheck = .notChecked
    }

    /// An earlier Shielded spend confirming is read again at every evaluation: once it settles the reason goes and the
    /// ceiling applies (here a new read of the same source, as a sync brings).
    func testAnEarlierSpendReasonGoesOnceItSettlesAndTheCeilingApplies() async {
        planner.limits[.shieldedToCore] = .earlierSpendWaiting
        let vm = await makeVM(pinned: .shielded)
        await vm.setAmountText("1")
        XCTAssertEqual(vm.amountErrorMessage, NotSentReason.earlierPaymentPending.localizedMessage)
        planner.limits[.shieldedToCore] = .shieldedCeiling(1_000)
        await vm.pickSource(.shielded, facts: currentFacts)
        XCTAssertEqual(vm.state, .notEnough, "the ceiling applies once the spend settled")
        XCTAssertNotEqual(vm.amountErrorMessage, NotSentReason.earlierPaymentPending.localizedMessage)
    }

    /// A live verdict Send can show wins over the last Continue's reason: an earlier spend still confirming over a
    /// refusal for too many notes.
    func testALiveWaitingVerdictWinsOverTheLastContinuesReason() async {
        let vm = await makeVM(pinned: .shielded)
        await vm.setAmountText("1")
        await vm.confirmReportedAmountRefused(.tooManyNotes)
        XCTAssertEqual(vm.amountErrorMessage, ShieldedRefusal.tooManyNotesText)
        planner.fundingCheck = .earlierPaymentPending
        await vm.pickSource(.shielded, facts: currentFacts)
        XCTAssertEqual(vm.amountErrorMessage, NotSentReason.earlierPaymentPending.localizedMessage)
        planner.fundingCheck = .notChecked
    }

    /// An earlier payment still pending keeps its reason through a read it makes unreadable: no fee failure, Continue
    /// plans again; a completed read that no longer waits clears it. Another reason over an unreadable ceiling is the
    /// fee failure as before. A Core link amount Shielded cannot deliver keeps Continue off until it is edited.
    func testAnEarlierPaymentPendingKeepsItsReasonThroughTheRefresh() async {
        let vm = await makeVM(pinned: .shielded)
        await vm.setAmountText("1")
        planner.fundingCheck = .unknown
        await vm.confirmReportedAmountRefused(.earlierPaymentPending)
        XCTAssertEqual(vm.state, .ready)
        XCTAssertEqual(vm.amountErrorMessage, NotSentReason.earlierPaymentPending.localizedMessage)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
        XCTAssertTrue(vm.isContinueEnabled)
        await vm.pickSource(.shielded, facts: currentFacts)
        XCTAssertEqual(vm.state, .ready, "kept through an unreadable read")
        planner.fundingCheck = .notChecked
        await vm.pickSource(.shielded, facts: currentFacts)
        XCTAssertNil(vm.amountErrorMessage, "a read that no longer waits clears it")

        planner.fundingCheck = .unknown
        await vm.confirmReportedAmountRefused(.tooManyNotes)
        XCTAssertEqual(vm.state, .feeFailed)
        planner.fundingCheck = .notChecked

        await vm.setAmountText("2")
        await vm.confirmReportedAmountRefused(.recipientShortOfLink)
        XCTAssertEqual(vm.amountErrorMessage, ShieldedRefusal.recipientShortOfLinkText)
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.setAmountText("1")
        XCTAssertTrue(vm.isContinueEnabled)
    }

    /// An earlier payment a code of the SDK's own reported is not cleared by the app's records saying no spend waits:
    /// only an edit, another source or the next Continue clears it.
    func testAnSDKsOwnBlockingCodeIsNotClearedByTheAppsRecords() async {
        let vm = await makeVM(pinned: .shielded)
        await vm.setAmountText("1")
        await vm.confirmReportedAmountRefused(.blockedByAnotherPayment)
        XCTAssertEqual(vm.amountErrorMessage, NotSentReason.earlierPaymentPending.localizedMessage)
        planner.fundingCheck = .notChecked
        await vm.pickSource(.shielded, facts: currentFacts)
        XCTAssertEqual(vm.amountErrorMessage, NotSentReason.earlierPaymentPending.localizedMessage, "kept")
        XCTAssertTrue(vm.isContinueEnabled)
    }

    /// The next Continue clears the last Continue's reason (one that keeps Continue off cannot be continued).
    func testTheNextContinueClearsTheLastContinuesReason() async {
        let vm = await makeVM(pinned: .shielded)
        await vm.setAmountText("1")
        await vm.confirmReportedAmountRefused(.tooManyNotes)
        XCTAssertEqual(vm.amountErrorMessage, ShieldedRefusal.tooManyNotesText)
        await vm.proceed()
        XCTAssertNil(vm.amountErrorMessage)
    }

    /// Over an amount kept not enough (Continue off), the reason stays the refusal's own: a live earlier spend still
    /// confirming does not replace it.
    func testANotEnoughAmountKeepsItsOwnReasonOverALiveWaitingVerdict() async {
        let vm = await makeVM(pinned: .shielded)
        await vm.setAmountText("2")
        await vm.confirmReportedAmountRefused(.recipientShortOfLink)
        XCTAssertEqual(vm.state, .notEnough)
        planner.fundingCheck = .earlierPaymentPending
        await vm.pickSource(.shielded, facts: currentFacts)
        XCTAssertEqual(vm.amountErrorMessage, ShieldedRefusal.recipientShortOfLinkText)
        planner.fundingCheck = .notChecked
    }

    /// An earlier payment a code of the SDK's own reported goes with an edit, another source, or the next Continue.
    func testAnSDKsOwnBlockingCodeGoesWithAnEditASourceChangeOrTheNextContinue() async {
        let vm = await makeVM(pinned: .shielded)
        await vm.setAmountText("1")
        await vm.confirmReportedAmountRefused(.blockedByAnotherPayment)
        await vm.setAmountText("0.5")
        XCTAssertNil(vm.amountErrorMessage, "an edit")

        await vm.confirmReportedAmountRefused(.blockedByAnotherPayment)
        await vm.pickSource(.core, facts: currentFacts)
        await vm.pickSource(.shielded, facts: currentFacts)
        XCTAssertNil(vm.amountErrorMessage, "another source")

        await vm.setAmountText("0.5")
        await vm.confirmReportedAmountRefused(.blockedByAnotherPayment)
        XCTAssertEqual(vm.amountErrorMessage, NotSentReason.earlierPaymentPending.localizedMessage)
        await vm.proceed()
        XCTAssertNil(vm.amountErrorMessage, "the next Continue")
    }

    /// Another source clears the last Continue's reason.
    func testASourceChangeClearsTheLastContinuesReason() async {
        let vm = await makeVM(pinned: .shielded)
        await vm.setAmountText("1")
        await vm.confirmReportedAmountRefused(.tooManyNotes)
        XCTAssertEqual(vm.amountErrorMessage, ShieldedRefusal.tooManyNotesText)
        await vm.pickSource(.core, facts: currentFacts)
        await vm.pickSource(.shielded, facts: currentFacts)
        XCTAssertNil(vm.amountErrorMessage)
    }

    /// A Continue while one is preparing starts nothing.
    func testAContinueWhilePreparingStartsNothing() async {
        let vm = await makeVM(pinned: .shielded)
        await vm.setAmountText("1")
        var release: CheckedContinuation<Void, Never>?
        var started = 0
        vm.onContinue = { _ in
            started += 1
            await withCheckedContinuation { release = $0 }
        }
        let first = Task { await vm.proceed() }
        while release == nil { await Task.yield() }
        await vm.proceed()
        XCTAssertEqual(started, 1)
        release?.resume()
        await first.value
    }

    /// Preparation's preflight refused a typed Platform to Core amount: Send shows the fee failure at once and asks the
    /// SDK again, so its reason shows; nothing is marked "not enough".
    func testAPlatformToCoreRefusalAtPreparationShowsTheSDKsReason() async {
        let vm = await makeVM(pinned: .platform)
        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .ready)

        planner.fundingCheck = .withdrawal(.answer(oneDash * 1000, canWithdraw: false, reason: "Could not reach a node"))
        await vm.confirmReportedNotEnough()
        XCTAssertEqual(vm.state, .withdrawalRefused)
        XCTAssertEqual(vm.amountErrorMessage, "Could not reach a node")
        XCTAssertTrue(vm.isFeeRetryOffered)

        planner.fundingCheck = .fundable
        await vm.retryFee()
        XCTAssertEqual(vm.state, .ready, "nothing was marked refused")

        // Refused at preparation, accepted on the re-ask: ready, with no error; the next Continue checks it again.
        await vm.confirmReportedNotEnough()
        XCTAssertEqual(vm.state, .ready)
        XCTAssertNil(vm.amountErrorMessage)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    /// Preparation failed on a typed Platform to Core amount the SDK then accepts on Send's re-ask: Send keeps the
    /// fee failure with Try again (AC-01b) instead of returning silently to a ready screen, until the holder retries.
    func testAPlatformToCoreFailureAtPreparationKeepsTryAgainWhenTheSDKAccepts() async {
        let vm = await makeVM(pinned: .platform)
        await vm.setAmountText("1")
        vm.confirmReportedFeeFailure()
        XCTAssertEqual(vm.state, .estimating, "asked again at once, no fee-failure dialog before the answer")
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.preparationRecheck?.value
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertTrue(vm.isFeeFailureDialogPresented)

        await vm.retryFee()
        XCTAssertEqual(vm.state, .ready)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    /// A Platform to Core Max planned again (Confirm found the maximum moved, a second Max tap, Try again) whose
    /// lookup finds no maximum says the SDK's reason with Try again, not a fee failure; Max stays available.
    func testAPlatformToCoreMaxPlannedAgainWithNoMaximumSaysTheSDKsReason() async {
        let vm = await makeVM(pinned: .platform)
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 199_000_000)
        XCTAssertEqual(vm.state, .ready)

        planner.withdrawalProbe = .answered(.answer(platformBalance * 1000, canWithdraw: false, reason: "Only dust"))
        await vm.confirmReportedNotEnough()
        XCTAssertEqual(vm.state, .withdrawalRefused)
        XCTAssertEqual(vm.amountErrorMessage, "Only dust")
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
        XCTAssertTrue(vm.isFeeRetryOffered)
        XCTAssertTrue(vm.isMaxEnabled)
        XCTAssertFalse(vm.isContinueEnabled, "an earlier Max is not sent")

        planner.withdrawalProbe = nil
        await vm.retryFee()
        XCTAssertEqual(vm.amountDuffs, 199_000_000)
        XCTAssertEqual(vm.state, .ready)
        XCTAssertNil(vm.amountErrorMessage)
    }

    /// A first Max tap on an empty Platform to Core field whose lookup finds no maximum, or fails, says why with Try
    /// again (AC-08), and Try again plans it again.
    func testAFirstMaxOnAnEmptyPlatformToCoreFieldThatFindsNothingOffersTryAgain() async {
        for probe in [PlatformWithdrawalMaxProbe.failed,
                      .answered(.answer(1, canWithdraw: false, reason: "Only dust"))] {
            let vm = await makeVM(pinned: .platform)
            planner.withdrawalProbe = probe
            await vm.tapMax()
            XCTAssertEqual(vm.amountDuffs, 0)
            XCTAssertEqual(vm.state, .withdrawalRefused, "\(probe)")
            XCTAssertNotNil(vm.amountErrorMessage)
            XCTAssertTrue(vm.isFeeRetryOffered, "\(probe)")
            XCTAssertFalse(vm.isContinueEnabled)

            planner.withdrawalProbe = nil
            await vm.retryFee()
            XCTAssertEqual(vm.amountDuffs, 199_000_000, "\(probe)")
            XCTAssertEqual(vm.state, .ready)
        }
    }

    /// A closed Send starts nothing: Try again, a Max and a source pick read no balance and plan nothing, and a read
    /// that was running ends without landing.
    func testAClosedSendStartsNothing() async {
        let vm = await makeVM(pinned: .core)
        balances.holdSource = .core
        let running = Task { await vm.retryFee() }
        for _ in 0 ..< 200 where !balances.isHolding { await Task.yield() }
        XCTAssertTrue(balances.isHolding)

        vm.close()
        balances.release()
        await running.value

        balances.holdSource = .core
        await vm.retryFee()
        await vm.tapMax()
        await vm.pickSource(.core, facts: currentFacts)
        XCTAssertFalse(balances.isHolding, "nothing reads a balance after close")
        XCTAssertFalse(vm.isPlanningMax)
        let state = vm.state
        vm.confirmReportedFeeFailure()
        await vm.confirmReportedNotEnough()
        XCTAssertEqual(vm.state, state, "Confirm's late reports change nothing on a closed Send")
        XCTAssertNil(vm.preparationRecheck)
        XCTAssertFalse(balances.isHolding)
        balances.release()
    }

    /// A Send closed while an estimate, an SDK call or a Max plan runs changes nothing when it answers, and a closed Send
    /// neither loads nor continues.
    func testAnAnswerAfterCloseChangesNothing() async {
        let vm = await makeVM()
        estimator.gatedAmounts = [oneDash]
        let estimating = Task { await vm.setAmountText("1") }
        await waitUntilGated(oneDash)
        let state = vm.state
        vm.close()
        estimator.release(oneDash)
        await estimating.value
        XCTAssertEqual(vm.state, state, "the estimate's answer lands on no screen")

        let sdk = await makeVM(pinned: .platform)
        planner.holdFunding = true
        let asking = Task { await sdk.setAmountText("1") }
        for _ in 0 ..< 200 where !planner.isHoldingFunding { await Task.yield() }
        XCTAssertTrue(planner.isHoldingFunding)
        sdk.close()
        planner.releaseFunding()
        await asking.value
        XCTAssertNil(sdk.fee, "the SDK's answer lands on no screen")

        let planning = await makeVM()
        planner.holdRoute = .coreToCore
        let max = Task { await planning.tapMax() }
        for _ in 0 ..< 200 where !planner.isHolding { await Task.yield() }
        XCTAssertTrue(planner.isHolding)
        planning.close()
        planner.release()
        await max.value
        XCTAssertEqual(planning.amountDuffs, 0, "the Max plan lands on no screen")

        let closed = await makeVM(load: false)
        closed.close()
        await closed.load()
        XCTAssertEqual(closed.state, .estimating, "a closed Send reads nothing")
        estimator.gatedAmounts = []
        let ready = await makeVM()
        await ready.setAmountText("1")
        XCTAssertTrue(ready.isContinueEnabled)
        ready.close()
        await ready.proceed()
        XCTAssertTrue(continued.isEmpty, "a closed Send does not continue")
    }

    /// Platform to Core opened with a Platform balance the cache cannot read is still the SDK's to decide.
    func testPlatformToCoreWithAnUnreadCachedBalanceIsDecidedByTheSDK() async {
        balances.table[.platform] = nil
        let vm = await makeVM(pinned: .platform)
        XCTAssertEqual(vm.route, .platformToCore)
        XCTAssertNotEqual(vm.state, .feeFailed)
        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .ready)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    /// An empty field whose Max found nothing is not a Max another source plans: picking one leaves it empty.
    func testAnEmptyFieldWhoseMaxFoundNothingIsNoMaxOnAnotherSource() async {
        let vm = await makeVM(pinned: .platform)
        planner.withdrawalProbe = .failed
        await vm.tapMax()
        XCTAssertTrue(vm.isFeeRetryOffered)

        await vm.pickSource(.core, facts: currentFacts)
        XCTAssertEqual(vm.source, .core)
        XCTAssertEqual(vm.amountDuffs, 0, "no Max is planned on Core")
        XCTAssertEqual(vm.state, .amountEmpty)
    }

    /// A Max tap over a typed amount that finds no maximum keeps the amount and says why, as on the old Send: the
    /// line stays through the tap's own check of the amount, and goes with an edit or with the SDK's answer after a
    /// later reread.
    func testAMaxThatFindsNothingOverATypedAmountSaysWhyUntilTheAmountChangesOrIsAnsweredAgain() async {
        let vm = await makeVM(pinned: .platform)
        await vm.setAmountText("1")
        planner.withdrawalProbe = .failed
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, oneDash, "the typed amount stays")
        XCTAssertEqual(vm.state, .ready)
        XCTAssertEqual(vm.amountErrorMessage, InternalTransferViewModel.platformWithdrawalPreflightUnavailableMessage)

        await vm.setAmountText("1.5")
        XCTAssertNil(vm.amountErrorMessage)

        await vm.tapMax()
        XCTAssertNotNil(vm.maxNotice)
        // Preparation refuses the amount; the SDK's answer on the re-ask replaces the Max line.
        planner.fundingCheck = .withdrawal(.answer(oneDash * 3 / 2 * 1000, canWithdraw: false, reason: "Only dust"))
        await vm.confirmReportedNotEnough()
        XCTAssertNil(vm.maxNotice)
        XCTAssertEqual(vm.amountErrorMessage, "Only dust")
    }

    /// Try again over a typed amount: the SDK's answer about the amount replaces the Max line.
    func testTryAgainOverATypedAmountReplacesTheMaxLineWithTheAnswer() async {
        let vm = await makeVM(pinned: .platform)
        await vm.setAmountText("1")
        planner.withdrawalProbe = .failed
        await vm.tapMax()
        XCTAssertNotNil(vm.maxNotice)
        await vm.retryFee()
        XCTAssertNil(vm.maxNotice)
        XCTAssertEqual(vm.state, .ready)
    }

    /// A reread that got no answer does not leave a later Max line to be cleared by that line's own check.
    func testAMaxLineAfterAnUnansweredRereadStaysThroughItsOwnCheck() async {
        let vm = await makeVM(pinned: .platform)
        planner.withdrawalProbe = .failed
        await vm.tapMax()
        await vm.retryFee() // no amount: nothing is asked, so nothing answers
        await vm.setAmountText("1")
        await vm.tapMax()
        XCTAssertEqual(vm.amountErrorMessage, InternalTransferViewModel.platformWithdrawalPreflightUnavailableMessage)
    }

    /// A reread with no amount to ask about leaves the Max line: no answer replaced it.
    func testAMaxLineOnAnEmptyFieldStaysWhenNothingIsAskedAfterIt() async {
        let vm = await makeVM(pinned: .platform)
        planner.withdrawalProbe = .failed
        await vm.tapMax()
        XCTAssertNotNil(vm.maxNotice)
        await vm.retryFee()
        XCTAssertEqual(vm.amountErrorMessage, InternalTransferViewModel.platformWithdrawalPreflightUnavailableMessage)
    }

    /// A fee-failure streak ends when a Max planned again answers with no maximum: the dialog closes for its reason.
    func testAMaxPlannedAgainWithNoMaximumEndsTheFeeFailureStreak() async {
        let vm = await makeVM(pinned: .platform)
        await vm.tapMax()
        planner.fundingCheck = .unknown
        await vm.retryFee()
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertTrue(vm.isFeeFailureDialogPresented)
        planner.withdrawalProbe = .answered(.answer(platformBalance * 1000, canWithdraw: false, reason: "Only dust"))
        await vm.retryFee()
        XCTAssertEqual(vm.state, .withdrawalRefused)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
        planner.withdrawalProbe = .failed
        await vm.retryFee()
        XCTAssertEqual(vm.state, .withdrawalRefused, "a failed lookup says so too, without the dialog")
    }

    /// The fee failure kept after a failed preparation ends with an edit, a source pick and a Max tap, not only Try
    /// again.
    func testAFailedPreparationEndsWithAnEditASourcePickOrMax() async {
        for end in ["edit", "pick", "max"] {
            planner.fundingCheck = .fundable
            let vm = await makeVM(pinned: .platform)
            await vm.setAmountText("1")
            if end == "max" {
                // Max is on while the SDK refuses the amount: preparation failed, then the re-ask was refused.
                planner.fundingCheck = .notFundable
            }
            vm.confirmReportedFeeFailure()
            await vm.preparationRecheck?.value
            XCTAssertEqual(vm.state, end == "max" ? .withdrawalRefused : .feeFailed, end)
            planner.fundingCheck = .fundable
            switch end {
            case "edit": await vm.setAmountText("1.5")
            case "pick":
                await vm.pickSource(.core, facts: currentFacts)
                await vm.pickSource(.platform, facts: currentFacts)
            default: await vm.tapMax()
            }
            XCTAssertEqual(vm.state, .ready, end)
        }
    }

    /// The Max lookup waits for an amount's SDK call still on the network, as amount calls do.
    func testThePlatformToCoreMaxLookupWaitsForTheCallBeforeIt() async {
        let vm = await makeVM(pinned: .platform)
        await vm.setAmountText("1") // a known fee keeps Max on while the next amount is asked
        planner.holdFunding = true
        let typing = Task { await vm.setAmountText("1.5") }
        for _ in 0 ..< 200 where !planner.isHoldingFunding { await Task.yield() }
        XCTAssertTrue(planner.isHoldingFunding)
        XCTAssertTrue(vm.isMaxEnabled)
        let probes = planner.requested.filter { $0 == .platformToCore }.count
        planner.holdFunding = false
        let max = Task { await vm.tapMax() }
        for _ in 0 ..< 200 where vm.queuedSDKCalls == 0 { await Task.yield() }
        XCTAssertEqual(vm.queuedSDKCalls, 1, "the lookup reached the wait")
        XCTAssertEqual(planner.requested.filter { $0 == .platformToCore }.count, probes, "the lookup waits")
        planner.releaseFunding()
        await typing.value
        await max.value
        XCTAssertEqual(vm.amountDuffs, 199_000_000)
    }

    /// An accepted answer that reserves no fee is no answer: preparation would refuse it, so Send does not offer it.
    func testAnAcceptedPlatformToCoreAnswerWithoutAFeeIsAFeeFailure() async {
        let vm = await makeVM(pinned: .platform)
        planner.fundingCheck = .withdrawal(.answer(oneDash * 1000, canWithdraw: true, feeCredits: 0))
        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertFalse(vm.isContinueEnabled)
    }

    /// The SDK's fee in credits shows as whole duffs, rounded up, as preparation charges it.
    func testThePlatformToCoreFeeIsRoundedUpToWholeDuffs() async {
        let vm = await makeVM(pinned: .platform)
        planner.fundingCheck = .withdrawal(.answer(oneDash * 1000, canWithdraw: true, feeCredits: 3_000_500))
        await vm.setAmountText("1")
        XCTAssertEqual(vm.fee, 3_001)
    }

    /// Typing asks the SDK once it settles, one call at a time: the preflight cannot be cancelled once started, so a
    /// newer amount waits for it to end, and only the newest amount's answer lands.
    func testPlatformToCoreAsksTheSDKOneCallAtATime() async {
        let vm = await makeVM(pinned: .platform)
        planner.holdFunding = true
        let first = Task { await vm.setAmountText("1") }
        for _ in 0 ..< 200 where !planner.isHoldingFunding { await Task.yield() }
        XCTAssertTrue(planner.isHoldingFunding)
        let asked = planner.fundingAmounts.count
        planner.holdFunding = false
        let second = Task { await vm.setAmountText("2") }
        for _ in 0 ..< 200 where vm.queuedSDKCalls == 0 { await Task.yield() }
        XCTAssertEqual(vm.queuedSDKCalls, 1, "the second amount reached the wait")
        XCTAssertEqual(planner.fundingAmounts.count, asked, "the second amount waits for the first call to end")
        planner.releaseFunding()
        await first.value
        await second.value
        XCTAssertEqual(planner.fundingAmounts.last, 2 * oneDash)
        XCTAssertEqual(vm.amountDuffs, 2 * oneDash)
        XCTAssertEqual(vm.state, .ready)
    }

    /// Typing asks the SDK once typing settles: amounts typed within the pause are never asked.
    func testPlatformToCoreAsksOnlyOnceTypingSettles() async {
        let vm = await makeVM(pinned: .platform)
        vm.typingDebounce = .milliseconds(300)
        let before = planner.fundingAmounts.count
        let first = Task { await vm.setAmountText("1") }
        for _ in 0 ..< 200 where vm.amountText != "1" { await Task.yield() }
        XCTAssertEqual(vm.amountText, "1", "the first amount is typed and waits for typing to settle")
        XCTAssertFalse(vm.isContinueEnabled)
        XCTAssertFalse(vm.isKeypadLocked, "the next key is taken during the pause")
        await vm.keypadInput("12")
        XCTAssertEqual(vm.amountText, "12")
        await first.value
        XCTAssertEqual(Array(planner.fundingAmounts.dropFirst(before)), [12 * oneDash], "only the settled amount")
    }

    /// A Max planned again that found nothing is never sent, so nothing is asked about its earlier amount: the next
    /// typed amount does not wait behind that call.
    func testAMaxThatCouldNotBePlannedAgainAsksNothingAboutItsOldAmount() async {
        let vm = await makeVM(pinned: .platform)
        await vm.tapMax()
        let asked = planner.fundingAmounts.count
        planner.withdrawalProbe = .failed
        await vm.tapMax()
        XCTAssertEqual(vm.state, .withdrawalRefused)
        XCTAssertEqual(planner.fundingAmounts.count, asked)
    }

    /// A fee-failure streak ends on an amount that cannot count in credits: it is an answer ("not enough").
    func testTheFeeFailureDialogClosesOnAnAmountTooLargeForCredits() async {
        let vm = SendAmountViewModel(destination: destination(), pinnedSource: .platform, balances: balances,
                                     feeEstimator: estimator, maxPlanner: livePlanner(), converter: converter,
                                     currentIdentity: identity)
        vm.typingDebounce = .zero
        await vm.load()
        platformFunding.withdrawal = .unknown
        await vm.setAmountText("1")
        XCTAssertTrue(vm.isFeeFailureDialogPresented)
        await vm.setAmountText("200000000")
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
    }

    /// An amount too large to count in credits reaches no SDK call and is not enough, through the live funding.
    func testAPlatformToCoreAmountTooLargeForCreditsIsNotEnough() async {
        let vm = SendAmountViewModel(destination: destination(), pinnedSource: .platform, balances: balances,
                                     feeEstimator: estimator, maxPlanner: livePlanner(), converter: converter,
                                     currentIdentity: identity)
        vm.typingDebounce = .zero
        await vm.load()
        XCTAssertEqual(vm.route, .platformToCore)
        await vm.setAmountText("200000000") // 2·10^16 duffs, over UInt64 in credits
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertTrue(platformFunding.withdrawalAmounts.isEmpty, "no SDK call")
    }

    /// An accepted Max lookup without a maximum fills nothing and says the balance cannot cover the fee.
    func testAPlatformToCoreMaxLookupAcceptedWithoutAMaximumSaysSo() async {
        let vm = await makeVM(pinned: .platform)
        planner.withdrawalProbe = .answered(.answer(platformBalance * 1000, canWithdraw: true))
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 0)
        XCTAssertEqual(vm.amountErrorMessage, InternalTransferViewModel.feeReserveExceedsBalanceMessage(.platform))
    }

    /// A Max tap whose SDK lookup gives no maximum says why instead of leaving the field silently empty; an
    /// untouched field stays quiet, and typing clears the line.
    func testAPlatformToCoreMaxWithNoMaximumSaysWhy() async {
        let vm = await makeVM(pinned: .platform)
        XCTAssertNil(vm.amountErrorMessage)

        planner.withdrawalProbe = .answered(.answer(platformBalance * 1000, canWithdraw: false, reason: "Only dust"))
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 0)
        XCTAssertEqual(vm.state, .withdrawalRefused)
        XCTAssertEqual(vm.amountErrorMessage, "Only dust")
        XCTAssertTrue(vm.isFeeRetryOffered, "the reason comes with Try again")
        XCTAssertTrue(vm.isMaxEnabled, "Max stays available to ask again")

        planner.withdrawalProbe = .failed
        await vm.tapMax()
        XCTAssertEqual(vm.amountErrorMessage, InternalTransferViewModel.platformWithdrawalPreflightUnavailableMessage)

        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .ready)
        XCTAssertNil(vm.amountErrorMessage)
    }

    /// O10: in a wallet whose Platform credits sit in two accounts, Send sizes Max and checks a typed amount against
    /// the account the transfer pays from, as preparation does, so Confirm does not refuse it after the PIN.
    func testAPlatformTransferIsSizedAndCheckedAgainstThePayingAccountNotTheTotal() async {
        let accountCredits: UInt64 = 100_000_000_000
        balances.table[.platform] = 3 * oneDash
        estimator.results[.platformToPlatform] = .fee(10_000)
        let funding = LivePlatformSendFunding(
            fundingCandidates: fundingCandidates, withdrawalPreflight: { _ in nil },
            transferAccountCredits: { accountCredits })
        let live = LiveSendMaxPlanner(fees: estimator, coreRead: coreRead, fundingCandidates: fundingCandidates,
                                      platformFunding: funding)
        let vm = SendAmountViewModel(destination: destination(.platformAddress), pinnedSource: .platform,
                                     balances: balances, feeEstimator: estimator, maxPlanner: live,
                                     converter: converter, currentIdentity: identity)
        await vm.load()
        XCTAssertEqual(vm.route, .platformToPlatform)

        await vm.setAmountText("2")
        XCTAssertEqual(vm.state, .notEnough, "within the total, above the paying account")

        await vm.tapMax()
        let expected = TransferSpendAmountPolicy.spendableCredits(
            balanceCredits: accountCredits, feeReserveCredits: SendViewModel.platformTransferFeeReserveCredits) / 1000
        XCTAssertEqual(vm.amountDuffs, expected)
        XCTAssertEqual(vm.state, .ready)
    }

    /// A typed Platform to Shielded amount is checked against the SDK's shield capacity, the check `performShield`
    /// repeats at send, not against the aggregate balance: one above the capacity but within the balance is not enough
    /// on Send (so Confirm and Retry never repeat it), and a preflight that threw offers Try again (AC-01b).
    func testATypedPlatformToShieldedAmountIsCheckedAgainstTheSDKsShieldCapacity() async {
        balances.table[.platform] = 3 * oneDash
        let live = livePlanner()
        platformFunding.capacity = PlatformShieldCapacity(
            canShield: true, accountBalanceCredits: 3 * oneDash * 1000, usableBalanceCredits: 3 * oneDash * 1000,
            feeReserveCredits: oneDash * 1000, maxShieldableCredits: 2 * oneDash * 1000)
        let vm = SendAmountViewModel(destination: destination(.shieldedAddress, text: "shielded-" + coreText),
                                     pinnedSource: .platform, balances: balances, feeEstimator: estimator,
                                     maxPlanner: live, converter: converter, currentIdentity: identity)
        await vm.load()
        XCTAssertEqual(vm.route, .platformToShielded)

        await vm.setAmountText("2")
        XCTAssertEqual(vm.state, .ready, "the capacity itself is allowed")
        await vm.setAmountText("2.5")
        XCTAssertEqual(vm.state, .notEnough, "within the balance, above what the SDK can shield")
        XCTAssertFalse(vm.isContinueEnabled)

        platformFunding.capacity = nil
        await vm.setAmountText("1")
        await vm.retryFee()
        XCTAssertEqual(vm.state, .feeFailed, "a preflight that threw is no answer")
        XCTAssertTrue(vm.isFeeFailureDialogPresented)
    }

    /// A typed Shielded amount above one transition's ceiling is refused with the old Send's words on every Shielded
    /// route, as at send; with no ceiling now (notes pending or unread) it is unknown, with Try again.
    func testATypedShieldedAmountAboveTheOneTransitionCeilingSaysSoOnEveryShieldedRoute() async {
        let live = livePlanner()
        let destinations: [(Destination, SendRoute)] = [
            (destination(), .shieldedToCore), (destination(.shieldedAddress, text: "shielded-" + coreText), .shieldedToShielded),
            (destination(.platformAddress), .shieldedToPlatform), (destination(.identityID, text: ownID), .shieldedToIdentity),
        ]
        for (destination, route) in destinations {
            platformFunding.shieldedCeiling = oneDash * 1000
            let vm = SendAmountViewModel(destination: destination, pinnedSource: .shielded, balances: balances,
                                         feeEstimator: estimator, maxPlanner: live, converter: converter,
                                         currentIdentity: identity)
            await vm.load()
            XCTAssertEqual(vm.route, route)
            await vm.setAmountText("1")
            XCTAssertEqual(vm.state, .ready, "\(route): the ceiling itself")
            await vm.setAmountText("1.5")
            XCTAssertEqual(vm.state, .notEnough, "\(route)")
            XCTAssertEqual(vm.amountErrorMessage, SendViewModel.shieldedCeilingMessage(oneDash * 1000), "\(route)")
            platformFunding.shieldedCeiling = nil
            await vm.retryFee()
            XCTAssertEqual(vm.state, .feeFailed, "\(route): no ceiling now is unknown, not fundable")
            await vm.setAmountText("100000")
            XCTAssertEqual(vm.state, .notEnough, "\(route): above the balance it is not enough, not unknown")
        }
    }

    /// A typed Shielded to Core amount within the balance but above Platform's maximum withdrawal names that limit.
    func testATypedShieldedToCoreAmountAboveTheMaximumWithdrawalSaysSo() async {
        let maximum = IdentityWithdrawViewModel.maximumWithdrawalCredits
        balances.table[.core] = 0
        balances.table[.shielded] = 2 * maximum / 1000
        planner.fundingCheck = .aboveShieldedCeiling(maximum)
        let vm = await makeVM()
        XCTAssertEqual(vm.route, .shieldedToCore)
        await vm.setAmountText("501")
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertEqual(vm.amountErrorMessage, IdentityWithdrawViewModel.maximumWithdrawalMessage)
    }

    /// A source read's funding-limit read ends with the source read: a newer source read and `close()` cancel it.
    func testTheFundingLimitReadIsCancelledByANewerSourceReadAndByClose() async {
        let vm = await makeVM()
        planner.holdLimit = true
        let first = Task { await vm.retryFee() }
        for _ in 0 ..< 200 where !planner.isHoldingLimit { await Task.yield() }
        XCTAssertTrue(planner.isHoldingLimit)
        let second = Task { await vm.pickSource(.shielded, facts: currentFacts) }
        for _ in 0 ..< 200 where planner.limitReads.count < 3 { await Task.yield() }
        planner.releaseLimit()
        await first.value
        await second.value
        XCTAssertEqual(planner.cancelledLimitReads, 1, "the newer source read cancelled the older limit read")

        planner.holdLimit = true
        let third = Task { await vm.retryFee() }
        for _ in 0 ..< 200 where !planner.isHoldingLimit { await Task.yield() }
        vm.close()
        planner.releaseLimit()
        await third.value
        XCTAssertEqual(planner.cancelledLimitReads, 2, "close() cancelled the running limit read")
    }

    /// The shield capacity and the Shielded ceiling are facts of the source, read with it: typing reads neither again,
    /// Try again (a new source read) reads them once more, and the Max is planned from the same read.
    func testTheFundingLimitIsReadOncePerSourceReadNotPerKeystroke() async {
        balances.table[.platform] = 3 * oneDash
        let live = livePlanner()
        let vm = SendAmountViewModel(destination: destination(.shieldedAddress, text: "shielded-" + coreText),
                                     pinnedSource: .platform, balances: balances, feeEstimator: estimator,
                                     maxPlanner: live, converter: converter, currentIdentity: identity)
        await vm.load()
        XCTAssertEqual(platformFunding.limitReads, 1)
        for text in ["1", "1.", "1.5", "2"] { await vm.keypadInput(text) }
        XCTAssertEqual(platformFunding.limitReads, 1, "typing reads no limit")
        await vm.retryFee()
        XCTAssertEqual(platformFunding.limitReads, 2, "a source read reads it again")
        platformFunding.capacity = nil
        await vm.setAmountText("")
        await vm.tapMax()
        XCTAssertEqual(platformFunding.limitReads, 3, "the Max tap's source read, and no second read for the plan")
        XCTAssertEqual(vm.state, .feeFailed, "the Max is planned from that read")

        balances.table[.shielded] = 3 * oneDash
        platformFunding.shieldedCeiling = oneDash * 1000
        await vm.pickSource(.shielded, facts: currentFacts)
        let reads = platformFunding.limitReads
        for text in ["1", "1.5"] { await vm.keypadInput(text) }
        XCTAssertEqual(platformFunding.limitReads, reads)
        XCTAssertEqual(vm.amountErrorMessage, SendViewModel.shieldedCeilingMessage(oneDash * 1000))
        await vm.keypadInput("1")
        XCTAssertEqual(vm.state, .ready, "an edit drops the ceiling refusal of the earlier amount")
    }

    /// The Send screen checks a typed Platform to Identity amount against what the top-up can fund, so an amount
    /// within the balance less the fee but above that ceiling is not enough here instead of failing at Confirm.
    func testATypedPlatformToIdentityAmountAboveWhatTheTopUpCanFundIsNotEnough() async {
        let candidates = [address(1, credits: oneDash * PlatformPaymentIdentityFundingPolicy.creditsPerDuff)]
        fundingCandidates.candidates = candidates
        balances.table[.platform] = oneDash
        let live = livePlanner()
        let vm = SendAmountViewModel(destination: destination(.identityID, text: ownID), pinnedSource: .platform,
                                     recipient: recipient(own: true), balances: balances, feeEstimator: estimator,
                                     maxPlanner: live, converter: converter, currentIdentity: identity)
        await vm.load()
        XCTAssertEqual(vm.route, .platformToIdentity)
        let fundable = PlatformPaymentIdentityFundingPolicy.maxFundableDuffs(candidates: candidates)

        await vm.setAmountText(InternalTransferViewModel.formatTyped((fundable + 1).dashAmount, fractionDigits: 8))
        XCTAssertEqual(vm.amountDuffs, fundable + 1)
        XCTAssertEqual(vm.state, .notEnough, "within the balance less the fee, above what the top-up can fund")
        XCTAssertFalse(vm.isContinueEnabled)

        await vm.setAmountText(InternalTransferViewModel.formatTyped(fundable.dashAmount, fractionDigits: 8))
        XCTAssertEqual(vm.state, .ready)

        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, fundable)
        XCTAssertEqual(vm.state, .ready)
    }

    func testATypedPlatformToIdentityAmountIsNotEnoughWhenNoAddressCanPay() async {
        fundingCandidates.candidates = [address(1, credits: PlatformPaymentIdentityFundingPolicy.feeHeadroomCredits)]
        balances.table[.platform] = oneDash
        let live = livePlanner()
        let vm = SendAmountViewModel(destination: destination(.identityID, text: ownID), pinnedSource: .platform,
                                     recipient: recipient(own: true), balances: balances, feeEstimator: estimator,
                                     maxPlanner: live, converter: converter, currentIdentity: identity)
        await vm.load()
        await vm.setAmountText("0.001")
        XCTAssertEqual(vm.state, .notEnough)
    }

    /// Addresses that cannot be read say nothing about the amount: the screen offers Try again, not "not enough".
    func testAPlatformToIdentityAmountIsUnknownNotNotEnoughWhenTheAddressesCannotBeRead() async {
        balances.table[.platform] = oneDash
        let live = livePlanner()
        let vm = SendAmountViewModel(destination: destination(.identityID, text: ownID), pinnedSource: .platform,
                                     recipient: recipient(own: true), balances: balances, feeEstimator: estimator,
                                     maxPlanner: live, converter: converter, currentIdentity: identity)
        await vm.load()
        fundingCandidates.candidates = nil

        await vm.setAmountText("0.001")
        XCTAssertEqual(vm.state, .feeFailed, "a typed amount")
        XCTAssertTrue(vm.isFeeFailureDialogPresented)
        XCTAssertFalse(vm.isContinueEnabled)

        let credits = oneDash * PlatformPaymentIdentityFundingPolicy.creditsPerDuff
        fundingCandidates.candidates = [address(1, credits: credits)]
        await vm.retryFee()
        XCTAssertEqual(vm.state, .ready, "Try again reads the addresses again")

        fundingCandidates.candidates = nil
        await vm.tapMax()
        XCTAssertEqual(vm.state, .feeFailed, "Max")
        XCTAssertFalse(vm.isContinueEnabled)
    }

    // MARK: - A held source on every route

    /// A Send on Shielded whose balance and readable events come from `states`, as the live coordinator gives them.
    private func makeHeldSourceVM(_ states: ShieldedSourceStates) -> SendAmountViewModel {
        balances.states = states
        let vm = SendAmountViewModel(destination: destination(), pinnedSource: .shielded,
                                     balances: balances, feeEstimator: estimator, maxPlanner: planner,
                                     converter: converter, currentIdentity: identity,
                                     initialRestoreSync: restoreSync(startingAt: false),
                                     chainSynced: chainSyncGate.eraseToAnyPublisher(),
                                     sourceReadability: states.readability)
        return vm
    }

    /// Shielded held after a transfer, paid to a Core address: not read yet, no fee failure, and read again once the
    /// hold ends.
    func testAHeldShieldedOnAnOwnRouteIsNotReadAndIsReadAgainWhenTheHoldEnds() async {
        let states = ShieldedSourceStates(shieldedDuffs: 50_000_000)
        states.startHold(.shielded)
        let vm = makeHeldSourceVM(states)
        await vm.load()
        await vm.pickSource(.shielded, facts: currentFacts)
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertEqual(vm.state, .sourceNotRead)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
        XCTAssertNil(vm.amountErrorMessage)
        XCTAssertFalse(vm.isMaxEnabled)
        await vm.setAmountText("0.1")
        XCTAssertEqual(vm.state, .sourceNotRead)
        XCTAssertFalse(vm.isContinueEnabled)

        states.endHold(.shielded)
        states.deliverEvents()
        let deadline = Date().addingTimeInterval(5)
        while vm.state != .ready, Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(vm.state, .ready, "read again when the hold ends")
    }

    /// A hold that starts while Send is open: Continue's prepare refuses the held source before the unreadable event
    /// lands, Send reads it again and says it is not read, and reads it once more when the hold ends.
    func testAHoldReportedByPrepareReadsTheSourceAgainAsNotRead() async {
        let states = ShieldedSourceStates(shieldedDuffs: 50_000_000)
        let vm = makeHeldSourceVM(states)
        await vm.load()
        await vm.pickSource(.shielded, facts: currentFacts)
        await vm.setAmountText("0.1")
        XCTAssertEqual(vm.state, .ready)

        states.startHold(.shielded)
        let estimates = estimator.calls.count
        await vm.confirmReportedSourceHeld()
        XCTAssertEqual(vm.state, .sourceNotRead)
        XCTAssertFalse(vm.isContinueEnabled)
        XCTAssertEqual(vm.amountText, "0.1", "the amount is kept")
        XCTAssertEqual(estimator.calls.count, estimates, "nothing is estimated from a held source")
        states.deliverEvents()
        await vm.setAmountText("0.2")
        XCTAssertEqual(estimator.calls.count, estimates, "nor for a new amount while it is held")
        XCTAssertEqual(vm.state, .sourceNotRead)

        states.endHold(.shielded)
        states.deliverEvents()
        let deadline = Date().addingTimeInterval(5)
        while vm.state != .ready, Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(vm.state, .ready, "read again when the hold ends")
    }

    /// A hold that starts while Send estimates: the failed estimate is not shown as a fee failure; Send says the source
    /// is not read, and estimates again when the hold ends.
    func testAnEstimateThatFailsWhileAHoldStartsSaysTheSourceIsNotRead() async {
        let states = ShieldedSourceStates(shieldedDuffs: 50_000_000)
        let vm = makeHeldSourceVM(states)
        await vm.load()
        await vm.pickSource(.shielded, facts: currentFacts)
        guard let route = vm.route else { return XCTFail("no route") }
        estimator.holdRoute = route
        let typing = Task { await vm.setAmountText("0.1") }
        let started = Date().addingTimeInterval(5)
        while !estimator.isHoldingRoute, Date() < started { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(estimator.isHoldingRoute)
        states.startHold(.shielded)
        estimator.results[route] = .unavailable
        estimator.releaseRoute()
        await typing.value
        XCTAssertEqual(vm.state, .sourceNotRead)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
        XCTAssertNil(vm.amountErrorMessage)
        XCTAssertFalse(vm.isContinueEnabled)
        states.deliverEvents()
        XCTAssertEqual(vm.state, .sourceNotRead)

        estimator.results = [:]
        states.endHold(.shielded)
        states.deliverEvents()
        let deadline = Date().addingTimeInterval(5)
        while vm.state != .ready, Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(vm.state, .ready, "estimated again when the hold ends")
        XCTAssertEqual(vm.amountText, "0.1", "the amount is kept")
    }

    /// A Max on a source found held is not planned until the hold ends.
    func testAMaxOnASourceFoundHeldIsPlannedOnlyWhenTheHoldEnds() async {
        let states = ShieldedSourceStates(shieldedDuffs: 50_000_000)
        let vm = makeHeldSourceVM(states)
        await vm.load()
        await vm.pickSource(.shielded, facts: currentFacts)
        await vm.tapMax()
        let plans = planner.requested.count
        XCTAssertGreaterThan(plans, 0)

        states.startHold(.shielded)
        await vm.confirmReportedSourceHeld()
        XCTAssertEqual(planner.requested.count, plans, "no Max planned from a held source")
        XCTAssertEqual(vm.state, .sourceNotRead)
        states.deliverEvents()

        states.endHold(.shielded)
        states.deliverEvents()
        let deadline = Date().addingTimeInterval(5)
        while planner.requested.count == plans, Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertGreaterThan(planner.requested.count, plans, "planned again when the hold ends")
    }

    /// A first Max tapped on a source that turned held after Send read it, before the unreadable event lands:
    /// nothing is planned while held, and the Max, not the amount typed before it, is planned when the hold ends.
    func testAFirstMaxTappedOnASourceFoundHeldIsPlannedWhenTheHoldEnds() async {
        let states = ShieldedSourceStates(shieldedDuffs: 50_000_000)
        let vm = makeHeldSourceVM(states)
        await vm.load()
        await vm.pickSource(.shielded, facts: currentFacts)
        await vm.setAmountText("0.1")
        XCTAssertEqual(vm.state, .ready)
        XCTAssertTrue(vm.isMaxEnabled)

        states.startHold(.shielded)
        let plans = planner.requested.count
        await vm.tapMax()
        XCTAssertEqual(planner.requested.count, plans, "no Max planned from a held source")
        XCTAssertEqual(vm.state, .sourceNotRead)
        states.deliverEvents()

        states.endHold(.shielded)
        states.deliverEvents()
        let deadline = Date().addingTimeInterval(5)
        while vm.state != .ready, Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(planner.requested.count, plans + 1, "the Max is planned when the hold ends")
        XCTAssertEqual(vm.amountDuffs, 299_000_000, "the Max's amount, not the one typed before it")
        XCTAssertEqual(vm.state, .ready)
    }

    /// A Shielded balance that could not be read for another reason keeps its fee failure on an own route.
    func testAnUnreadShieldedOnAnOwnRouteKeepsItsFeeFailure() async {
        balances.table[.shielded] = nil
        let vm = await makeVM(pinned: .shielded)
        await vm.pickSource(.shielded, facts: currentFacts)
        XCTAssertEqual(vm.state, .feeFailed)
    }

    // MARK: - O16: nothing changes the amount while Continue prepares

    func testMaxAndTypingChangeNothingWhileContinuePrepares() async {
        let vm = await makeVM()
        await vm.setAmountText("1")
        var release: CheckedContinuation<Void, Never>?
        vm.onContinue = { _ in await withCheckedContinuation { release = $0 } }
        let continuing = Task { await vm.proceed() }
        for _ in 0 ..< 200 where release == nil { await Task.yield() }
        XCTAssertTrue(vm.isContinueLoading)
        XCTAssertTrue(vm.isKeypadLocked, "the keypad stops while Continue prepares")

        XCTAssertFalse(vm.isMaxEnabled)
        await vm.tapMax()
        await vm.setAmountText("2")
        await vm.keypadInput("3")

        XCTAssertEqual(vm.amountDuffs, oneDash, "the amount Confirm is prepared for")
        release?.resume()
        await continuing.value
        XCTAssertTrue(vm.isMaxEnabled, "Max is back once Continue is over")
    }

    // MARK: - Return from Confirm with .balanceNotEnough

    func testReturnFromConfirmReReadsTheBalanceAndFlagsATypedAmountNowTooHigh() async {
        let vm = await makeVM()
        await vm.setAmountText("4.99999")
        XCTAssertEqual(vm.state, .ready)
        balances.table[.core] = 100_000_000
        let before = estimator.calls.count
        await vm.confirmReportedNotEnough()
        XCTAssertGreaterThan(estimator.calls.count, before, "the fee is estimated again")
        XCTAssertEqual(vm.sourceBalanceDuffs, 100_000_000)
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertFalse(vm.isContinueEnabled)
    }

    /// Confirm refused the amount on a binding fee above Send's estimate; the balance did not move. Send shows
    /// not enough until the holder changes the amount or the source (SCR-04 `not-enough`).
    func testReturnFromConfirmWithAnUnchangedBalanceShowsNotEnoughUntilTheAmountOrSourceChanges() async {
        let vm = await makeVM()
        await vm.setAmountText("4.99999")
        XCTAssertEqual(vm.state, .ready)
        await vm.confirmReportedNotEnough()
        XCTAssertEqual(vm.sourceBalanceDuffs, coreBalance, "the balance is unchanged")
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.proceed()
        XCTAssertTrue(continued.isEmpty)

        await vm.setAmountText("4.9")
        XCTAssertEqual(vm.state, .ready, "a new amount is checked afresh")

        await vm.confirmReportedNotEnough()
        XCTAssertEqual(vm.state, .notEnough)
        await vm.pickSource(.shielded, facts: currentFacts)
        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .ready, "a new source is checked afresh")
    }

    func testReturnFromConfirmReplansAMaxAmount() async {
        let vm = await makeVM()
        await vm.tapMax()
        balances.table[.core] = 100_000_000
        planner.table[.coreToCore] = 99_990_000
        await vm.confirmReportedNotEnough()
        XCTAssertEqual(vm.amountDuffs, 99_990_000)
        XCTAssertEqual(vm.state, .ready)
        await vm.proceed()
        XCTAssertEqual(continued.last?.isMax, true)
        XCTAssertEqual(continued.last?.amount, 99_990_000)
    }

    /// Confirm refused a Max and its re-plan still runs when the holder picks Platform: what the old operation does
    /// once the plan answers lands nowhere, so Platform is not flagged not enough and its estimate is not redone.
    func testAConfirmReplanOvertakenByASourcePickChangesNothingOnTheNewSource() async {
        planner.table[.coreToCore] = oneDash
        let vm = await makeVM()
        await vm.tapMax()
        planner.holdRoute = .coreToCore
        let confirm = Task { await vm.confirmReportedNotEnough() }
        await waitUntilPlanHeld()

        await vm.pickSource(.platform, facts: currentFacts)
        await vm.setAmountText("0.5")
        let amount = vm.amountDuffs
        let state = vm.state
        let estimates = estimator.calls.count
        XCTAssertNotEqual(state, .notEnough)

        planner.release()
        await confirm.value

        XCTAssertEqual(vm.source, .platform)
        XCTAssertNotEqual(vm.state, .notEnough, "the refusal of the Core Max does not land on the typed Platform amount")
        XCTAssertEqual(vm.amountDuffs, amount, "the old operation sets no amount on Platform")
        XCTAssertEqual(vm.state, state, "the refusal of the Core amount does not land on Platform")
        XCTAssertEqual(estimator.calls.count, estimates, "the old operation starts no estimate on Platform")
    }

    /// A second pick while the first pick re-plans its Max keeps the amount a Max for the source picked last.
    func testASecondPickWhileTheFirstPickReplansMaxKeepsMax() async {
        let vm = await makeVM()
        await vm.tapMax()
        planner.holdRoute = .platformToCore
        let first = Task { await vm.pickSource(.platform, facts: currentFacts) }
        await waitUntilPlanHeld()

        await vm.pickSource(.shielded, facts: currentFacts)
        planner.release()
        await first.value

        XCTAssertEqual(vm.route, .shieldedToCore)
        XCTAssertEqual(vm.amountDuffs, 299_000_000, "the Shielded Max")
        XCTAssertEqual(vm.state, .ready)
        await vm.proceed()
        XCTAssertEqual(continued.last?.isMax, true)
    }

    /// A pick to Identity estimates its fee before it plans the Max. A pick overtaking it while the estimate runs ends
    /// it there: the Max it would plan next does not overwrite the amount typed on the source picked after it.
    func testAPickOvertakenWhileItEstimatesPlansNoMaxOnTheNextSource() async {
        let vm = await makeVM()
        await vm.tapMax()
        estimator.holdRoute = .identityToCore
        let identityPick = Task { await vm.pickSource(.identity, facts: currentFacts) }
        for _ in 0 ..< 200 where !estimator.isHoldingRoute {
            await Task.yield()
        }
        XCTAssertTrue(estimator.isHoldingRoute, "the Identity estimate never started")

        await vm.pickSource(.platform, facts: currentFacts)
        await vm.setAmountText("1")
        estimator.releaseRoute()
        await identityPick.value

        XCTAssertEqual(vm.route, .platformToCore)
        XCTAssertEqual(vm.amountDuffs, oneDash, "the typed amount stays")
        XCTAssertEqual(vm.amountText, "1")
        XCTAssertEqual(vm.state, .ready)
        await vm.proceed()
        XCTAssertEqual(continued.last?.isMax, false)
        XCTAssertEqual(continued.last?.amount, oneDash)
    }

    /// Preparation refused a typed amount on a route it checks as Send does (the Platform to Shielded capacity, the
    /// balance less the estimate): Send's re-check decides, so an amount it now accepts is ready. (A Shielded source is
    /// refused by the SDK's plan, whose reason shows without blocking: `testATypedShieldedRefusalAtContinueShowsItsReasonWithoutBlocking`.)
    func testARefusalAtPreparationThatSendsReCheckAcceptsIsReady() async {
        let cases: [(SendSource, Destination, SendRoute)] = [
            (.platform, destination(.shieldedAddress, text: "shielded-" + coreText), .platformToShielded),
        ]
        for (source, destination, route) in cases {
            let vm = await makeVM(destination, pinned: source)
            XCTAssertEqual(vm.route, route)
            await vm.setAmountText("1")
            planner.fundingCheck = .notFundable
            await vm.confirmReportedNotEnough()
            XCTAssertEqual(vm.state, .notEnough, "\(route): still refused")
            planner.fundingCheck = .notChecked
            await vm.confirmReportedNotEnough()
            XCTAssertEqual(vm.state, .ready, "\(route): accepted on the re-check")
            XCTAssertTrue(vm.isContinueEnabled)
        }
        // A typed Core to Shielded lock is refused by its own miner fee quote, which Send's estimate does not use: the
        // refusal stays marked, Continue off, though Send's re-check would accept it.
        let lock = await makeVM(destination(.shieldedAddress, text: "shielded-" + coreText), pinned: .core)
        XCTAssertEqual(lock.route, .coreToShielded)
        await lock.setAmountText("1")
        planner.fundingCheck = .notChecked
        await lock.confirmReportedNotEnough()
        XCTAssertEqual(lock.state, .notEnough, "the lock's quote refused it")
        XCTAssertFalse(lock.isContinueEnabled)
    }

    /// Picking the source already on screen is no change: the amount Confirm refused stays refused.
    func testRepickingTheCurrentSourceKeepsConfirmsRefusal() async {
        let vm = await makeVM()
        await vm.setAmountText("4.99999")
        await vm.confirmReportedNotEnough()
        XCTAssertEqual(vm.state, .notEnough)
        await vm.pickSource(.core, facts: currentFacts)
        XCTAssertEqual(vm.state, .notEnough, "Continue stays off for the amount Confirm refused")
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.pickSource(.shielded, facts: currentFacts)
        await vm.pickSource(.core, facts: currentFacts)
        XCTAssertEqual(vm.state, .ready, "a real source change ends it")
    }

    /// Confirm refused a typed amount and the balance could not be read again; Try again reads it, and the amount
    /// stays not enough until it or the source changes.
    func testTryAgainAfterConfirmRefusedATypedAmountKeepsItNotEnough() async {
        let vm = await makeVM()
        await vm.setAmountText("4.99999")
        XCTAssertEqual(vm.state, .ready)
        balances.table[.core] = nil
        await vm.confirmReportedNotEnough()
        XCTAssertEqual(vm.state, .feeFailed)

        balances.table[.core] = coreBalance
        await vm.retryFee()

        XCTAssertEqual(vm.sourceBalanceDuffs, coreBalance)
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertFalse(vm.isContinueEnabled)
    }

    func testAnAmountAboveTheBalanceMinusTheFeeIsNotEnoughAndCannotContinue() async {
        let vm = await makeVM()
        await vm.setAmountText("4.999991")
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.proceed()
        XCTAssertTrue(continued.isEmpty)
        await vm.setAmountText("5")
        XCTAssertEqual(vm.state, .notEnough)
    }

    func testTheBalanceMinusTheFeeItselfIsAllowed() async {
        let vm = await makeVM()
        await vm.setAmountText("4.99999")
        XCTAssertEqual(vm.amountDuffs, coreBalance - fee)
        XCTAssertEqual(vm.state, .ready)
    }

    func testTheCheckUsesTheFeeOfTheStartingRoute() async {
        balances.table[.core] = 0
        let vm = await makeVM()
        XCTAssertEqual(vm.route, .shieldedToCore)
        await vm.setAmountText("2.99998")
        XCTAssertEqual(vm.state, .ready, "300_000_000 - 2_000")
        await vm.setAmountText("2.999981")
        XCTAssertEqual(vm.state, .notEnough)
    }

    // MARK: - AC-01b: the fee estimate states

    /// A Platform to Core withdrawal is quoted by the SDK for each exact amount (its inputs, and so its fee, depend
    /// on the amount), and whether it fits is that verdict, not the balance read when Send opened. No answer fails
    /// like any fee, with Try again.
    func testTypingOnPlatformToCoreAsksTheSDKForEachAmount() async {
        let vm = await makeVM(pinned: .platform)
        XCTAssertEqual(vm.route, .platformToCore)
        XCTAssertEqual(vm.state, .amountEmpty)

        planner.fundingCheck = .fundable
        await vm.setAmountText("1")
        XCTAssertEqual(planner.fundingAmounts.last, oneDash)
        XCTAssertEqual(vm.fee, 3_000)
        XCTAssertEqual(vm.state, .ready)

        planner.fundingCheck = .notFundable
        await vm.setAmountText("1.5")
        XCTAssertEqual(planner.fundingAmounts.last, oneDash * 3 / 2, "asked again for the new amount")
        XCTAssertEqual(vm.state, .withdrawalRefused)

        planner.fundingCheck = .unknown
        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertTrue(vm.isFeeFailureDialogPresented)
    }

    func testWhileTheEstimateRunsContinueIsLoadingAndMaxIsDisabled() async {
        estimator.gatedAmounts = [oneDash]
        let vm = await makeVM()
        let typing = Task { await vm.setAmountText("1") }
        await waitUntilGated(oneDash)
        XCTAssertEqual(vm.state, .estimating)
        XCTAssertTrue(vm.isContinueLoading)
        XCTAssertFalse(vm.isContinueEnabled)
        XCTAssertFalse(vm.isMaxEnabled)
        estimator.release(oneDash)
        await typing.value
        XCTAssertEqual(vm.state, .ready)
        XCTAssertFalse(vm.isContinueLoading)
        XCTAssertTrue(vm.isMaxEnabled)
    }

    func testOnlyTheLatestEstimateCounts() async {
        estimator.gatedAmounts = [oneDash]
        estimator.byAmount = { $0 == 100_000_000 ? .fee(111) : .fee(222) }
        let vm = await makeVM()
        let first = Task { await vm.setAmountText("1") }
        await waitUntilGated(oneDash)
        await vm.setAmountText("2")
        estimator.release(oneDash)
        await first.value
        XCTAssertEqual(vm.amountDuffs, 2 * oneDash)
        XCTAssertEqual(vm.fee, 222, "the answer for the earlier amount is dropped")
        XCTAssertEqual(vm.state, .ready)
    }

    func testAFailedEstimateBlocksMaxAndContinueAndOffersTryAgainForEverySource() async {
        for (zeroed, expected) in [([SendSource](), SendSource.core), ([.core], .shielded),
                                   ([.core, .shielded], .platform)] {
            balances.table = [.core: coreBalance, .shielded: shieldedBalance, .platform: platformBalance]
            zeroed.forEach { balances.table[$0] = 0 }
            estimator.defaultResult = .unavailable
            estimator.results = [:]
            // Platform to Core's fee is the SDK's answer for the amount: it failed when the SDK gave none.
            planner.fundingCheck = expected == .platform ? .unknown : .notChecked
            let vm = await makeVM()
            await vm.setAmountText("1")
            XCTAssertEqual(vm.source, expected)
            XCTAssertEqual(vm.state, .feeFailed, "\(expected)")
            XCTAssertNil(vm.fee, "an unavailable estimate is never a zero fee")
            XCTAssertFalse(vm.isContinueEnabled, "\(expected)")
            XCTAssertFalse(vm.isMaxEnabled, "\(expected)")
            await vm.proceed()
            XCTAssertTrue(continued.isEmpty, "\(expected)")
        }
    }

    func testAFailedEstimateOpensTheCouldNotCalculateDialog() async {
        estimator.defaultResult = .unavailable
        let vm = await makeVM()
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertTrue(vm.isFeeFailureDialogPresented)
        XCTAssertEqual(SendAmountViewModel.feeFailureHeading, "Couldn't calculate the network fee")
        XCTAssertEqual(SendAmountViewModel.feeFailureText, "Check your connection and try again.")
    }

    func testAnEmptySourceNeverOpensTheFeeFailureDialog() async {
        balances.table[.core] = 0
        estimator.defaultResult = .unavailable
        let vm = await makeVM(pinned: .core)
        XCTAssertEqual(vm.state, .notEnough)
        await vm.setAmountText("1")
        await vm.retryFee()
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
        XCTAssertEqual(vm.amountErrorMessage, "Balance not enough")
    }

    /// Once per failure streak: after Close, a new amount or a source pick that fails again keeps it closed, and
    /// Continue stays off.
    func testTheFeeFailureDialogDoesNotReopenWithinAStreakAfterClose() async {
        estimator.defaultResult = .unavailable
        estimator.results = [:]
        let vm = await makeVM()
        await vm.setAmountText("1")
        XCTAssertTrue(vm.isFeeFailureDialogPresented)

        vm.dismissFeeFailureDialog()
        XCTAssertFalse(vm.isFeeFailureDialogPresented)

        await vm.setAmountText("2")
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertFalse(vm.isFeeFailureDialogPresented, "a new amount failing again")
        await vm.pickSource(.shielded, facts: currentFacts)
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertFalse(vm.isFeeFailureDialogPresented, "another source failing again")
        XCTAssertFalse(vm.isContinueEnabled)
    }

    func testTryAgainClosesTheDialogAndAFailedRetryStaysInTheStreak() async {
        estimator.defaultResult = .unavailable
        let vm = await makeVM()
        await vm.setAmountText("1")
        XCTAssertTrue(vm.isFeeFailureDialogPresented)
        let before = estimator.calls.count

        await vm.retryFee()

        XCTAssertGreaterThan(estimator.calls.count, before, "Try again estimates anew")
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertFalse(vm.isFeeFailureDialogPresented, "Try again failing again does not reopen it")
        XCTAssertFalse(vm.isContinueEnabled)
    }

    /// A verified invoice has no keypad or Max: while the fee cannot be read and the dialog is closed, Send keeps the
    /// error and offers Try again under the amount, a failed retry included, and the recovered read goes on.
    func testALockedInvoiceKeepsTheFeeErrorAndRetryUntilTheReadRecovers() async {
        estimator.defaultResult = .unavailable
        let url = URL(string: "https://merchant.example/pr")!
        let vm = await makeVM(destination(.paymentRequest, amountDuffs: oneDash, requestURL: url))
        XCTAssertTrue(vm.isAmountLocked)
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertTrue(vm.isFeeFailureDialogPresented)
        XCTAssertFalse(vm.isFeeRetryOffered, "the dialog says it first")
        XCTAssertNil(vm.amountErrorMessage)

        await vm.retryFee()
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
        XCTAssertTrue(vm.isFeeRetryOffered, "a failed retry leaves Try again on Send")
        XCTAssertEqual(vm.amountErrorMessage, SendAmountViewModel.feeFailureHeading)
        XCTAssertFalse(vm.isContinueEnabled)

        estimator.defaultResult = .fee(fee)
        await vm.retryFee()
        XCTAssertEqual(vm.state, .ready)
        XCTAssertFalse(vm.isFeeRetryOffered)
        XCTAssertNil(vm.amountErrorMessage)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    /// A balance that cannot be read is a failure before any amount is typed: its error and Try again show at once,
    /// not an empty amount with nothing to act on.
    func testAnUnreadableBalanceWithNoAmountIsAFeeFailureWithRetry() async {
        balances.table[.core] = nil
        let vm = await makeVM(pinned: .core)
        XCTAssertEqual(vm.amountDuffs, 0)
        XCTAssertEqual(vm.state, .feeFailed)
        vm.dismissFeeFailureDialog()
        XCTAssertTrue(vm.isFeeRetryOffered)
        XCTAssertEqual(vm.amountErrorMessage, SendAmountViewModel.feeFailureHeading)
    }

    func testAnAnsweredEstimateEndsTheStreakSoTheNextFailureOpensTheDialog() async {
        estimator.defaultResult = .unavailable
        let vm = await makeVM()
        await vm.setAmountText("1")
        vm.dismissFeeFailureDialog()

        estimator.defaultResult = .fee(fee)
        await vm.setAmountText("2")
        XCTAssertEqual(vm.state, .ready)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)

        estimator.defaultResult = .unavailable
        await vm.setAmountText("3")
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertTrue(vm.isFeeFailureDialogPresented, "a new streak")
    }

    /// Confirm's fee failure back on Send ends in the same dialog.
    func testAFeeFailureReportedByConfirmOpensTheDialog() async {
        let vm = await makeVM()
        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .ready)

        vm.confirmReportedFeeFailure()

        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertTrue(vm.isFeeFailureDialogPresented)
    }

    func testTryAgainReRunsTheEstimateAndRestoresTheScreen() async {
        estimator.defaultResult = .unavailable
        let vm = await makeVM()
        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .feeFailed)
        let before = estimator.calls.count
        estimator.defaultResult = .fee(fee)
        await vm.retryFee()
        XCTAssertGreaterThan(estimator.calls.count, before)
        XCTAssertEqual(vm.state, .ready)
        XCTAssertEqual(vm.fee, fee)
        XCTAssertTrue(vm.isContinueEnabled)
        XCTAssertTrue(vm.isMaxEnabled)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
    }

    func testMaxDoesNothingWhileTheEstimateIsFailed() async {
        estimator.defaultResult = .unavailable
        let vm = await makeVM()
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 0)
        XCTAssertTrue(planner.requested.isEmpty)
    }

    // MARK: - Changing the source reruns the estimate and Max

    func testPickingASourceReRunsTheEstimateForItsRouteAndKeepsTheAmount() async {
        let vm = await makeVM()
        await vm.setAmountText("1")
        await vm.pickSource(.shielded, facts: currentFacts)
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertEqual(vm.route, .shieldedToCore)
        XCTAssertEqual(estimator.calls.last?.route, .shieldedToCore)
        XCTAssertEqual(vm.fee, 2_000)
        XCTAssertEqual(vm.amountDuffs, oneDash)
        XCTAssertEqual(vm.sourceBalanceText, shieldedBalance.formattedDashAmount)
    }

    func testPickingASourceRecomputesAMaxAmount() async {
        let vm = await makeVM()
        await vm.tapMax()
        await vm.pickSource(.platform, facts: currentFacts)
        XCTAssertEqual(planner.requested.last, .platformToCore)
        XCTAssertEqual(vm.amountDuffs, 199_000_000)
        await vm.proceed()
        XCTAssertEqual(continued.last?.route, .platformToCore)
        XCTAssertEqual(continued.last?.isMax, true)
    }

    /// Between the pick and the new balance and fee, Continue is never enabled with the old ones.
    func testContinueIsDisabledFromThePickUntilTheNewSourceIsEstimated() async {
        let vm = await makeVM()
        await vm.setAmountText("1")
        XCTAssertTrue(vm.isContinueEnabled)
        balances.holdSource = .platform

        let pick = Task { await vm.pickSource(.platform, facts: currentFacts) }
        for _ in 0 ..< 200 where !balances.isHolding { await Task.yield() }
        XCTAssertTrue(balances.isHolding)
        XCTAssertEqual(vm.state, .estimating)
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.proceed()
        XCTAssertTrue(continued.isEmpty)

        balances.release()
        await pick.value
        XCTAssertEqual(vm.state, .ready)
    }

    /// An estimate typed for the old source that answers while the new source loads is dropped: it neither ends
    /// the estimating state nor leaves its fee behind.
    func testAnEstimateForTheOldSourceAnsweringDuringThePickIsDropped() async {
        estimator.gatedAmounts = [oneDash]
        let vm = await makeVM()
        let typing = Task { await vm.setAmountText("1") }
        await waitUntilGated(oneDash)
        balances.holdSource = .platform

        let pick = Task { await vm.pickSource(.platform, facts: currentFacts) }
        for _ in 0 ..< 200 where !balances.isHolding { await Task.yield() }
        XCTAssertTrue(balances.isHolding)
        estimator.gatedAmounts = []
        estimator.release(oneDash)
        await typing.value
        XCTAssertEqual(vm.state, .estimating, "the Core answer does not end the Platform estimate")
        XCTAssertFalse(vm.isContinueEnabled)

        balances.release()
        await pick.value
        XCTAssertEqual(vm.fee, 3_000, "the Platform fee, not the Core one")
        XCTAssertEqual(vm.state, .ready)
    }

    /// An amount typed while the new source's balance loads is never checked against the old source's balance.
    func testATypedAmountDuringThePickIsNotCheckedAgainstTheOldBalance() async {
        let vm = await makeVM()
        balances.holdSource = .platform

        let pick = Task { await vm.pickSource(.platform, facts: currentFacts) }
        for _ in 0 ..< 200 where !balances.isHolding { await Task.yield() }
        XCTAssertTrue(balances.isHolding)
        await vm.setAmountText("3")
        XCTAssertNotEqual(vm.state, .ready, "3 DASH fits Core's 5, not Platform's 2")
        XCTAssertFalse(vm.isContinueEnabled)

        // Platform to Core fits by the SDK's verdict for the amount: it refuses 3 DASH from Platform's 2.
        planner.fundingCheck = .notFundable
        balances.release()
        await pick.value
        XCTAssertEqual(vm.state, .withdrawalRefused)
    }

    /// A Max re-plan waits for the new source's balance; an amount typed meanwhile is newer and stays.
    func testAnAmountTypedWhileAPickReadsTheBalanceIsNotReplacedByMax() async {
        let vm = await makeVM()
        await vm.tapMax()
        balances.holdSource = .platform

        let pick = Task { await vm.pickSource(.platform, facts: currentFacts) }
        for _ in 0 ..< 200 where !balances.isHolding { await Task.yield() }
        XCTAssertTrue(balances.isHolding)
        await vm.setAmountText("1")

        balances.release()
        await pick.value
        XCTAssertEqual(vm.amountText, "1")
        XCTAssertEqual(vm.amountDuffs, oneDash)
        await vm.proceed()
        XCTAssertEqual(continued.last?.isMax, false)
    }

    /// O64: an amount typed while a Max tap reads the balance is newer than the tap: it stays, and no Max is planned.
    func testAnAmountTypedWhileMaxReadsTheBalanceIsNotReplacedByMax() async {
        let vm = await makeVM()
        balances.holdSource = .core
        let plansBefore = planner.requested.count

        let tap = Task { await vm.tapMax() }
        await waitUntilBalanceHeld()
        await vm.setAmountText("1")

        balances.release()
        await tap.value
        XCTAssertEqual(vm.amountText, "1")
        XCTAssertEqual(vm.amountDuffs, oneDash)
        XCTAssertEqual(planner.requested.count, plansBefore, "no Max plan ran for the overtaken tap")
        await vm.proceed()
        XCTAssertEqual(continued.last?.isMax, false)
    }

    /// The same after Confirm reported not enough for a Max: the typed amount stays.
    func testAnAmountTypedWhileConfirmsRefusalReadsTheBalanceIsNotReplacedByMax() async {
        let vm = await makeVM()
        await vm.tapMax()
        balances.holdSource = .core

        let reread = Task { await vm.confirmReportedNotEnough() }
        for _ in 0 ..< 200 where !balances.isHolding { await Task.yield() }
        XCTAssertTrue(balances.isHolding)
        await vm.setAmountText("1")

        balances.release()
        await reread.value
        XCTAssertEqual(vm.amountText, "1")
        XCTAssertEqual(vm.amountDuffs, oneDash)
        XCTAssertEqual(vm.state, .ready, "the new amount is not the one Confirm refused")
    }

    /// An empty source is not enough, though its fee cannot be sized without coins: Try again would never help.
    func testAKnownEmptySourceIsNotEnoughEvenWhenItsFeeCannotBeEstimated() async {
        balances.table[.core] = 0
        estimator.defaultResult = .unavailable
        let vm = await makeVM()
        await vm.pickSource(.core, facts: currentFacts)
        XCTAssertEqual(vm.source, .core)
        XCTAssertEqual(vm.state, .notEnough)
        await vm.setAmountText("1")
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertFalse(vm.isFeeFailureDialogPresented, "an empty source is not a fee failure")
    }

    /// A drain Max on the Core source while the chain is not synced, with `setUp`'s Max.
    private func unsyncedDrainVM() async -> SendAmountViewModel {
        chainSyncGate.send(false)
        balances.table = [.core: coreBalance, .shielded: 0, .platform: 0]
        return await makeVM(destination(.shieldedAddress, text: "shielded-" + coreText))
    }

    /// While the chain is not synced no way to ask for a drain Max asks anything: it waits with the sync text, and the
    /// sync reads and plans it once. A typed amount while waiting is estimated as typed and is not held.
    func testADrainMaxIsPlannedOnlyOnceTheChainIsSynced() async {
        let plannedThenBlock: (SendAmountViewModel) async -> Void = { [unowned self] vm in
            chainSyncGate.send(true)
            await vm.tapMax()
            chainSyncGate.send(false)
            XCTAssertEqual(vm.state, .ready, "a planned Max keeps its amount between blocks")
        }
        let cases: [(String, (SendAmountViewModel) async -> Void, (SendAmountViewModel) async -> Void)] = [
            ("an empty field", { _ in }, { await $0.tapMax() }),
            ("a typed amount", { await $0.setAmountText("1") }, { await $0.tapMax() }),
            ("an earlier Max", plannedThenBlock, { await $0.tapMax() }),
            ("a pick back to Core", { [unowned self] vm in
                balances.table[.shielded] = shieldedBalance
                planner.table[.shieldedToShielded] = 1_000
                await vm.pickSource(.shielded, facts: currentFacts)
                await vm.tapMax()
            }, { [unowned self] in await $0.pickSource(.core, facts: currentFacts) }),
            ("Confirm's refusal", plannedThenBlock, { await $0.confirmReportedNotEnough() }),
            ("Try again", plannedThenBlock, { await $0.retryFee() }),
            ("a restore sync end", plannedThenBlock, { [unowned self] _ in restoreSyncGate.send(false) })]
        for (label, prepare, ask) in cases {
            restoreSyncBlocks = label == "a restore sync end"
            let vm = await unsyncedDrainVM()
            await prepare(vm)
            let plans = planner.requested.count, estimates = estimator.calls.count
            await ask(vm)
            for _ in 0 ..< 50 { await Task.yield() }
            XCTAssertEqual(planner.requested.count, plans, label)
            XCTAssertEqual(estimator.calls.count, estimates, label)
            XCTAssertEqual(vm.amountErrorMessage, CoreShieldedDrainService.ServiceError.requiresSync.localizedDescription,
                           label)
            XCTAssertFalse(vm.isContinueEnabled || vm.isFeeRetryOffered || vm.isFeeFailureDialogPresented, label)
            XCTAssertFalse(vm.isBlockedBySync, "no restore note: \(label)")
            if label == "an empty field" { XCTAssertEqual(vm.dashAmountDisplay, "", "no drain figure before the sync") }
            let reads = balances.reads
            chainSyncGate.send(true)
            for _ in 0 ..< 200 where !vm.isContinueEnabled { await Task.yield() }
            XCTAssertEqual(planner.requested.count, plans + 1, label)
            XCTAssertEqual(balances.reads, reads + 1, label)
            XCTAssertEqual(vm.amountDuffs, 499_996_000, label)
        }
        restoreSyncBlocks = false
        // A waiting first tap stays one (a reason after the sync keeps a typed amount; it is no Max for a pick).
        let typedTap = await unsyncedDrainVM()
        await typedTap.setAmountText("1")
        await typedTap.tapMax()
        planner.table[.coreToShielded] = nil
        planner.reasons[.coreToShielded] = "short"
        chainSyncGate.send(true)
        for _ in 0 ..< 200 where !typedTap.isContinueEnabled { await Task.yield() }
        XCTAssertEqual(typedTap.amountDuffs, 100_000_000)
        XCTAssertEqual(typedTap.amountErrorMessage, "short")
        planner.table[.coreToShielded] = 499_996_000
        planner.reasons[.coreToShielded] = nil
        let earlier = await unsyncedDrainVM()
        await plannedThenBlock(earlier)
        await earlier.tapMax()
        let firstTap = await unsyncedDrainVM()
        await firstTap.tapMax()
        balances.table[.shielded] = shieldedBalance
        planner.table[.shieldedToShielded] = 1_000
        let beforePicks = planner.requested.count
        await firstTap.pickSource(.shielded, facts: currentFacts)
        XCTAssertEqual(planner.requested.count, beforePicks, "a waiting first tap is no Max for a pick")
        XCTAssertEqual(firstTap.amountDuffs, 0)
        await earlier.pickSource(.shielded, facts: currentFacts)
        XCTAssertEqual(planner.requested.count, beforePicks + 1, "a waiting re-plan is")
        // A reread of the same source (a pick, a restore-sync end or a block during the sync reread) keeps the tap.
        for overtake in ["a pick of Core", "the restore sync end", "a block"] {
            restoreSyncBlocks = overtake == "the restore sync end"
            let vm = await unsyncedDrainVM()
            await vm.tapMax()
            if overtake == "a pick of Core" { await vm.pickSource(.core, facts: currentFacts) }
            let plans = planner.requested.count
            balances.holdSource = .core
            chainSyncGate.send(true)
            await waitUntilBalanceHeld()
            if overtake == "the restore sync end" { restoreSyncGate.send(false) }
            if overtake == "a block" { chainSyncGate.send(false) }
            for _ in 0 ..< 50 { await Task.yield() }
            balances.release()
            for _ in 0 ..< 50 { await Task.yield() }
            if overtake == "a block" {
                XCTAssertEqual(planner.requested.count, plans, "it waits again")
                chainSyncGate.send(true)
            }
            for _ in 0 ..< 200 where !vm.isContinueEnabled { await Task.yield() }
            XCTAssertEqual(planner.requested.count, plans + 1, overtake)
            XCTAssertEqual(vm.amountDuffs, 499_996_000, overtake)
        }
        let typed = await unsyncedDrainVM()
        await typed.tapMax()
        estimator.gatedAmounts = [100_000_000]
        let edit = Task { await typed.setAmountText("1") }
        await waitUntilGated(100_000_000)
        XCTAssertEqual(typed.state, .estimating)
        estimator.release(100_000_000)
        await edit.value
        XCTAssertTrue(typed.isContinueEnabled, "a typed amount is not held")
    }

    /// A block flicker re-plans no synced Max and leaves its fee dialog alone; Close holds the streak; one read per sync.
    func testTheChainSyncFlickerLeavesAPlannedMaxAndItsFeeDialogAlone() async {
        balances.table = [.core: coreBalance, .shielded: 0, .platform: 0]
        let vm = await makeVM(destination(.shieldedAddress, text: "shielded-" + coreText))
        estimator.results[.coreToShielded] = .unavailable
        await vm.tapMax()
        let plans = planner.requested.count
        chainSyncGate.send(false)
        XCTAssertTrue(vm.isFeeFailureDialogPresented, "the flicker leaves it open")
        XCTAssertNil(vm.amountErrorMessage)
        chainSyncGate.send(true)
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertEqual(planner.requested.count, plans, "a flicker plans nothing again")
        XCTAssertTrue(vm.isFeeFailureDialogPresented)
        balances.holdSource = .core
        let inFlight = Task { await vm.retryFee() }
        await waitUntilBalanceHeld()
        let reads = balances.reads
        chainSyncGate.send(false)
        chainSyncGate.send(true)
        balances.release()
        await inFlight.value
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertEqual(balances.reads, reads, "a flicker leaves a re-plan running while synced alone")
        planner.holdRoute = .coreToShielded
        let planning = Task { await vm.retryFee() }
        for _ in 0 ..< 200 where !planner.isHolding { await Task.yield() }
        XCTAssertTrue(planner.isHolding, "the plan is in flight")
        chainSyncGate.send(false)
        chainSyncGate.send(true)
        planner.release()
        await planning.value
        XCTAssertEqual(planner.requested.count, plans + 2, "nor a plan in flight")
        let replanned = planner.requested.count
        vm.dismissFeeFailureDialog()
        chainSyncGate.send(false)
        await vm.retryFee()
        XCTAssertEqual(planner.requested.count, replanned, "Try again waits for the sync")
        chainSyncGate.send(true)
        for _ in 0 ..< 200 where planner.requested.count == replanned || vm.state != .feeFailed { await Task.yield() }
        XCTAssertFalse(vm.isFeeFailureDialogPresented, "Close holds for the streak")
        XCTAssertEqual(vm.amountErrorMessage, SendAmountViewModel.feeFailureHeading)
        XCTAssertTrue(vm.isFeeRetryOffered)
        estimator.results[.coreToShielded] = .fee(4_000)
        await vm.retryFee()
        estimator.results[.coreToShielded] = .unavailable
        await vm.retryFee()
        XCTAssertTrue(vm.isFeeFailureDialogPresented, "the success ended the streak")
        estimator.results[.coreToShielded] = .fee(4_000)
        let closed = await unsyncedDrainVM()
        await closed.tapMax()
        closed.close()
        let closedReads = balances.reads
        chainSyncGate.send(true)
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertEqual(balances.reads, closedReads, "a closed Send reads nothing")
        restoreSyncBlocks = true
        let both = await unsyncedDrainVM()
        await both.tapMax()
        let bothReads = balances.reads
        balances.holdSource = .core
        restoreSyncGate.send(false)
        chainSyncGate.send(true)
        await waitUntilBalanceHeld()
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertEqual(balances.reads, bothReads + 1, "both gates ending start one reread")
        balances.release()
        for _ in 0 ..< 200 where !both.isContinueEnabled { await Task.yield() }
        XCTAssertTrue(both.isContinueEnabled)
    }

    /// A first tap's mark lives until its plan lands, whatever reread of the same source overtakes it.
    func testARereadOfTheSameSourceKeepsAFirstMaxTap() async {
        let identity = await identityVM()
        estimator.holdRoute = .identityToCore
        let identityTap = Task { await identity.tapMax() }
        for _ in 0 ..< 200 where !estimator.isHoldingRoute { await Task.yield() }
        estimator.releaseRoute()
        await identity.pickSource(.identity, facts: currentFacts)
        await identityTap.value
        XCTAssertEqual(identity.amountDuffs, AmountRules.dashValue(of: identityCredits - identityFeeCredits - reserveCredits))
        restoreSyncBlocks = true
        for reason in [nil, "short"] as [String?] {
            planner.table[.coreToCore] = reason == nil ? 499_990_000 : nil
            planner.reasons[.coreToCore] = reason
            let vm = await makeVM()
            if reason != nil { await vm.setAmountText("1") }
            let plans = planner.requested.count
            planner.holdRoute = .coreToCore
            let tap = Task { await vm.tapMax() }
            for _ in 0 ..< 200 where !planner.isHolding { await Task.yield() }
            restoreSyncGate.send(false)
            planner.release()
            await tap.value
            for _ in 0 ..< 200 where vm.isPlanningMax { await Task.yield() }
            XCTAssertEqual(vm.amountDuffs, reason == nil ? 499_990_000 : 100_000_000, "\(String(describing: reason))")
            XCTAssertEqual(vm.amountErrorMessage, reason)
            XCTAssertEqual(planner.requested.count, plans + 2, "the restore restarted the plan, and that plan landed")
        }
        let empty = await makeVM()
        await empty.tapMax()
        planner.table[.coreToCore] = 499_990_000
        await empty.pickSource(.core, facts: currentFacts)
        XCTAssertEqual(empty.amountDuffs, 499_990_000, "a same-source pick plans it again")
    }

    /// Under Continue nothing is read for a sync (Confirm's refusal marks the Max waiting; a reread started just
    /// before Continue): each runs once after it.
    func testASyncEndingUnderContinueWaitsForIt() async {
        let vm = await makeVM(destination(.shieldedAddress, text: "shielded-" + coreText))
        await vm.tapMax()
        var release: CheckedContinuation<Void, Never>?
        vm.onContinue = { _ in await withCheckedContinuation { release = $0 } }
        var continuing = Task { await vm.proceed() }
        for _ in 0 ..< 200 where release == nil { await Task.yield() }
        chainSyncGate.send(false)
        let plans = planner.requested.count
        await vm.confirmReportedNotEnough()
        XCTAssertTrue(vm.isPlanningMax, "Confirm's refusal marks the Max waiting")
        let waitingReads = balances.reads
        chainSyncGate.send(true)
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertEqual(balances.reads, waitingReads, "nothing is read under Continue")
        XCTAssertEqual(planner.requested.count, plans)
        release?.resume()
        await continuing.value
        for _ in 0 ..< 200 where planner.requested.count == plans { await Task.yield() }
        XCTAssertEqual(planner.requested.count, plans + 1, "planned once Continue returned")
        restoreSyncBlocks = true
        let shielded = await makeVM(pinned: .shielded)
        await shielded.tapMax()
        release = nil
        shielded.onContinue = { _ in await withCheckedContinuation { release = $0 } }
        continuing = Task { await shielded.proceed() }
        restoreSyncGate.send(false)
        for _ in 0 ..< 200 where release == nil { await Task.yield() }
        let reads = balances.reads
        for _ in 0 ..< 50 { await Task.yield() }
        XCTAssertEqual(balances.reads, reads, "the reread started before Continue does not run under it")
        release?.resume()
        await continuing.value
        XCTAssertEqual(balances.reads, reads + 1)
    }

    /// Funds restored while Send is open count once the restore sync ends, without picking the source again.
    /// The restore sync ending while Continue prepares re-plans nothing under it: the Max on screen stays the one being
    /// prepared, and the balance is read again (the Max planned again) once Continue returns.
    func testTheRestoreSyncEndingWhileContinuePreparesWaitsForIt() async {
        restoreSyncBlocks = true
        let vm = await makeVM(pinned: .shielded)
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 299_000_000)
        var release: CheckedContinuation<Void, Never>?
        vm.onContinue = { _ in await withCheckedContinuation { release = $0 } }
        let continuing = Task { await vm.proceed() }
        for _ in 0 ..< 200 where release == nil { await Task.yield() }

        planner.table[.shieldedToCore] = 100_000_000
        balances.holdSource = .shielded
        restoreSyncGate.send(false)
        // The sync's reread, were it started, would reach this read at once: it does not start.
        for _ in 0 ..< 50 where !balances.isHolding { await Task.yield() }
        XCTAssertFalse(balances.isHolding, "nothing is read or planned while Continue prepares")
        XCTAssertEqual(vm.amountDuffs, 299_000_000)

        release?.resume()
        let finished = Task { await continuing.value }
        await waitUntilBalanceHeld()
        balances.release()
        await finished.value
        XCTAssertEqual(vm.amountDuffs, 100_000_000, "the Max is planned again once Continue returned")
    }

    func testTheSourceBalanceIsReadAgainWhenTheRestoreSyncEnds() async {
        restoreSyncBlocks = true
        balances.table[.core] = 0
        let vm = await makeVM()
        await vm.pickSource(.core, facts: currentFacts)
        await vm.setAmountText("1")
        XCTAssertEqual(vm.source, .core)
        XCTAssertEqual(vm.sourceBalanceDuffs, 0)

        balances.table[.core] = 5 * oneDash
        restoreSyncGate.send(false)
        for _ in 0 ..< 200 where vm.sourceBalanceDuffs != 5 * oneDash || vm.state != .ready { await Task.yield() }
        XCTAssertEqual(vm.sourceBalanceDuffs, 5 * oneDash)
        XCTAssertEqual(vm.state, .ready)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    /// O65: the restore sync ending while the starting balances are read does not replace the pinned source with the
    /// Core placeholder; the balance is read again once the pinned source is applied.
    func testTheRestoreSyncEndingDuringLoadKeepsThePinnedSource() async {
        restoreSyncBlocks = true
        balances.table[.shielded] = 5 * oneDash
        balances.holdSource = .platform
        let vm = await makeVM(pinned: .shielded, load: false)

        let loading = Task { await vm.load() }
        await waitUntilBalanceHeld()
        balances.table[.shielded] = 7 * oneDash
        restoreSyncGate.send(false)
        balances.release()
        await loading.value

        XCTAssertEqual(vm.source, .shielded)
        XCTAssertNil(vm.sourceChangedNotice)
        for _ in 0 ..< 200 where vm.sourceBalanceDuffs != 7 * oneDash { await Task.yield() }
        XCTAssertEqual(vm.sourceBalanceDuffs, 7 * oneDash)
    }

    /// Try again reads the balance again even when the last read succeeded.
    func testTryAgainReadsAKnownBalanceAgain() async {
        let vm = await makeVM()
        await vm.setAmountText("1")
        vm.confirmReportedFeeFailure()
        balances.table[.core] = 7 * oneDash

        await vm.retryFee()

        XCTAssertEqual(vm.sourceBalanceDuffs, 7 * oneDash)
        XCTAssertEqual(vm.state, .ready)
    }

    /// O35: every balance re-read re-plans an amount that is Max, so Try again never keeps the old Max.
    /// O47: Max reads the source balance again before it plans, so the plan and the balance come from one read.
    func testMaxReadsTheBalanceAgainBeforeItPlans() async {
        balances.table[.core] = 0
        let vm = await makeVM()
        await vm.pickSource(.core, facts: currentFacts)
        XCTAssertEqual(vm.sourceBalanceDuffs, 0)

        balances.table[.core] = 5 * oneDash
        await vm.tapMax()

        XCTAssertEqual(vm.sourceBalanceDuffs, 5 * oneDash)
        XCTAssertEqual(vm.amountDuffs, 499_990_000)
        XCTAssertEqual(vm.state, .ready)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    func testTryAgainReplansAMaxOnTheNewBalance() async {
        let vm = await makeVM()
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 499_990_000)
        vm.confirmReportedFeeFailure()
        planner.table[.coreToCore] = 299_990_000

        await vm.retryFee()

        XCTAssertEqual(vm.amountDuffs, 299_990_000)
        XCTAssertEqual(vm.state, .ready)
    }

    func testTheRestoreSyncEndReplansAMax() async {
        restoreSyncBlocks = true
        let vm = await makeVM()
        await vm.pickSource(.core, facts: currentFacts)
        await vm.tapMax()
        let before = vm.amountDuffs
        planner.table[.coreToCore] = 299_990_000

        restoreSyncGate.send(false)
        for _ in 0 ..< 200 where vm.amountDuffs == before { await Task.yield() }
        XCTAssertEqual(vm.amountDuffs, 299_990_000)
    }

    /// After Confirm refused a typed amount, Send never shows it ready while the balance is read again.
    func testReturnFromConfirmNeverShowsATypedAmountReadyWhileTheBalanceIsReadAgain() async {
        let vm = await makeVM()
        await vm.setAmountText("4.99999")
        XCTAssertEqual(vm.state, .ready)
        balances.holdSource = .core

        let back = Task { await vm.confirmReportedNotEnough() }
        for _ in 0 ..< 200 where !balances.isHolding { await Task.yield() }
        XCTAssertTrue(balances.isHolding)
        XCTAssertNotEqual(vm.state, .ready)
        XCTAssertFalse(vm.isContinueEnabled)

        balances.release()
        await back.value
        XCTAssertEqual(vm.state, .notEnough)
    }

    /// Max stays on screen in its disabled states; a tap there does nothing (SCR-04).
    func testMaxStaysVisibleButDisabledWhileEstimatingAfterAFeeFailureAndWithTheReserveSpent() async {
        let vm = await makeVM()
        estimator.gatedAmounts = [100_000_000]
        let typing = Task { await vm.setAmountText("1") }
        for _ in 0 ..< 200 where !estimator.isWaiting(100_000_000) { await Task.yield() }
        XCTAssertEqual(vm.state, .estimating)
        XCTAssertTrue(vm.isMaxVisible)
        XCTAssertFalse(vm.isMaxEnabled)
        estimator.release(100_000_000)
        await typing.value

        estimator.defaultResult = .unavailable
        await vm.setAmountText("2")
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertTrue(vm.isMaxVisible)
        XCTAssertFalse(vm.isMaxEnabled)
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 200_000_000, "a tap on a disabled Max changes nothing")

        let identity = await identityVM(credits: reserveCredits + identityFeeCredits / 2)
        XCTAssertTrue(identity.isMaxVisible)
        XCTAssertFalse(identity.isMaxEnabled)
    }

    /// AC-05, AC-12b: Send judges a Select source pick by the read Select source showed it from, not by its own read
    /// at load. Send loaded before the identity could be read (the network context not ready yet); Select source,
    /// opened later, lists Identity and Core to the holder's own identity as available, and the picks land with the
    /// route and the To row that read gives.
    func testAPickIsJudgedByTheIdentityReadSelectSourceShowedItFrom() async {
        identity.current = nil
        let vm = await makeVM(destination(.identityID, text: ownID), recipient: recipient(ownID, own: false))
        XCTAssertEqual(vm.route, .coreToIdentity, "Core pays it as someone else's identity on Send's own read")
        XCTAssertNotEqual(vm.recipientName, "Your identity")
        await vm.pickSource(.shielded, facts: SendPairFacts(ownIdentityID: nil, ownIdentityHasUsername: false))
        XCTAssertEqual(vm.source, .shielded)

        identity.current = SelectSourceIdentity(id: ownID, username: "alice")
        let select = SelectSourceViewModel(destination: destination(.identityID, text: ownID), selected: vm.source,
                                           currentIdentity: identity)
        var picks: [(SendSource, SendPairFacts)] = []
        select.onPick = { picks.append(($0, $1)) }
        await select.load()
        XCTAssertTrue(select.rows.first { $0.source == .core }?.isSelectable == true)
        select.tap(.core)
        guard let pick = picks.last else { return XCTFail("an available row reports its pick") }
        XCTAssertEqual(pick.1, SendPairFacts(ownIdentityID: ownID, ownIdentityHasUsername: true))

        await vm.pickSource(.core, facts: pick.1)
        XCTAssertEqual(vm.source, .core)
        XCTAssertEqual(vm.route, .coreToIdentity)
        XCTAssertEqual(vm.recipientName, "Your identity", "the To row reads the same fact as the route")
    }

    /// Continue could not confirm whose the identity is: Send shows its own line with Try again, Continue stays off.
    /// Try again reads the Current identity first, so the To row and the next Continue carry the fresh read.
    func testTryAgainAfterAnUnverifiedIdentityReadsTheCurrentIdentityAgain() async {
        identity.current = nil
        let vm = await makeVM(destination(.identityID, text: ownID), recipient: recipient(ownID, own: false))
        XCTAssertEqual(vm.route, .coreToIdentity)
        XCTAssertNotEqual(vm.recipientName, "Your identity")

        vm.confirmReportedIdentityUnverified()
        XCTAssertEqual(vm.state, .identityUnverified)
        XCTAssertEqual(vm.amountErrorMessage, "Can't check this identity right now. Try again.")
        XCTAssertTrue(vm.isFeeRetryOffered)
        XCTAssertFalse(vm.isContinueEnabled)

        identity.current = SelectSourceIdentity(id: ownID, username: "alice", walletId: Data([1]))
        await vm.retryFee()
        XCTAssertNotEqual(vm.state, .identityUnverified)
        XCTAssertEqual(vm.recipientName, "Your identity", "the To row carries Try again's read")
        await vm.setAmountText("0.1")
        await vm.proceed()
        XCTAssertEqual(continued.last?.destinationOwner, .spendingWallet(Data([1])), "the next Continue carries it")
    }

    /// Continue stays off until Try again's identity read lands: a tap meanwhile does nothing, and a read that still
    /// does not know the identity keeps the line.
    func testContinueStaysOffUntilTryAgainsIdentityReadLands() async {
        identity.current = nil
        let vm = await makeVM(destination(.identityID, text: ownID), recipient: recipient(ownID, own: false))
        await vm.setAmountText("0.1")
        vm.confirmReportedIdentityUnverified()
        identity.isUnknown = true
        identity.hold = true
        let retry = Task { await vm.retryFee() }
        for _ in 0 ..< 200 where !identity.isHolding { await Task.yield() }
        XCTAssertTrue(identity.isHolding)
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.proceed()
        XCTAssertTrue(continued.isEmpty, "Continue during the read does nothing")
        identity.release()
        await retry.value
        XCTAssertEqual(vm.state, .identityUnverified)
        XCTAssertEqual(vm.amountErrorMessage, "Can't check this identity right now. Try again.")
        XCTAssertFalse(vm.isContinueEnabled)
    }

    /// Try again on any other line (here the fee failure on Identity to Core) reads no identity: Send's read and the
    /// route stay, even while the identity is not known.
    func testAFeeFailureTryAgainLeavesTheIdentityReadAlone() async {
        let vm = await makeVM(pinned: .identity)
        XCTAssertEqual(vm.route, .identityToCore)
        vm.confirmReportedFeeFailure()
        identity.isUnknown = true
        identity.current = nil
        await vm.retryFee()
        XCTAssertEqual(vm.source, .identity)
        XCTAssertEqual(vm.route, .identityToCore)
    }

    /// A Current identity still loading is not known: Send names no owner for a Core top-up (Continue refuses it with
    /// the identity line), never someone else's.
    func testALoadingIdentityIsNotSomeoneElses() async {
        identity.current = nil
        identity.isUnknown = true
        let vm = await makeVM(destination(.identityID, text: ownID), recipient: recipient(ownID, own: false))
        XCTAssertEqual(vm.route, .coreToIdentity)
        await vm.setAmountText("0.1")
        await vm.proceed()
        XCTAssertEqual(continued.last?.destinationOwner, .unknownToSite)
    }

    /// A pick from Select source whose read did not know the Current identity keeps Send's known read: the To row
    /// and Continue's owner stay the holder's own identity.
    func testAPickWithAnUnknownReadKeepsSendsKnownIdentity() async {
        identity.current = SelectSourceIdentity(id: ownID, username: "alice", walletId: Data([1]))
        let vm = await makeVM(destination(.identityID, text: ownID), recipient: recipient(ownID, own: true))
        XCTAssertEqual(vm.recipientName, "Your identity")
        await vm.pickSource(.core, facts: SendPairFacts(read: .unknown))
        XCTAssertEqual(vm.route, .coreToIdentity)
        XCTAssertEqual(vm.recipientName, "Your identity", "the unknown read did not replace the known one")
        await vm.setAmountText("0.1")
        await vm.proceed()
        XCTAssertEqual(continued.last?.destinationOwner, .spendingWallet(Data([1])))
    }

    /// A pick whose own read did not know the Current identity leaves the identity line, even though Send keeps its
    /// older known read: that read is the one the line doubted.
    func testAPickWithAnUnknownReadKeepsTheIdentityLine() async {
        identity.current = SelectSourceIdentity(id: ownID, username: "alice", walletId: Data([1]))
        let vm = await makeVM(destination(.identityID, text: ownID), recipient: recipient(ownID, own: true))
        await vm.setAmountText("0.1")
        vm.confirmReportedIdentityUnverified()
        await vm.pickSource(.core, facts: SendPairFacts(read: .unknown))
        XCTAssertEqual(vm.state, .identityUnverified)
        XCTAssertEqual(vm.amountErrorMessage, "Can't check this identity right now. Try again.")
        XCTAssertFalse(vm.isContinueEnabled)
    }

    /// The identity line belongs to Core to Identity: a pick of another route drops it (Continue on, no owner check
    /// there), and a pick back of Core starts from the read Send has then, not the old line.
    func testTheIdentityLineBelongsToCoreToIdentityOnly() async {
        identity.current = nil
        let vm = await makeVM(destination(.identityID, text: ownID), recipient: recipient(ownID, own: false))
        await vm.setAmountText("0.1")
        vm.confirmReportedIdentityUnverified()
        XCTAssertEqual(vm.state, .identityUnverified)

        await vm.pickSource(.shielded, facts: SendPairFacts(read: .unknown))
        XCTAssertEqual(vm.route, .shieldedToIdentity)
        XCTAssertNotEqual(vm.state, .identityUnverified)
        XCTAssertNotEqual(vm.amountErrorMessage, SendAmountViewModel.identityUnverifiedText)
        XCTAssertTrue(vm.isContinueEnabled, "\(vm.state)")

        await vm.pickSource(.core, facts: SendPairFacts(read: .unknown))
        XCTAssertEqual(vm.route, .coreToIdentity)
        XCTAssertNotEqual(vm.state, .identityUnverified, "the old line did not come back")
    }

    /// A source picked while Try again reads the identity brings its own, newer read, which stays.
    func testAPickWinsOverTryAgainsIdentityRead() async {
        identity.current = nil
        let vm = await makeVM(destination(.identityID, text: ownID), recipient: recipient(ownID, own: false))
        vm.confirmReportedIdentityUnverified()
        identity.hold = true
        let retry = Task { await vm.retryFee() }
        for _ in 0 ..< 200 where !identity.isHolding { await Task.yield() }
        XCTAssertTrue(identity.isHolding)
        await vm.pickSource(.core, facts: SendPairFacts(identity: SelectSourceIdentity(id: ownID, username: "alice")))
        identity.release()
        await retry.value
        XCTAssertEqual(vm.recipientName, "Your identity", "Try again's older read (no identity) did not land")
    }

    /// A load whose identity read is still running when the holder picks a source changes nothing once it answers: the
    /// pick's read of the identity, which is newer, stays.
    func testAnOlderLoadReadNeverOverwritesThePicksIdentityRead() async {
        identity.current = nil
        identity.hold = true
        let vm = await makeVM(destination(.identityID, text: ownID), recipient: recipient(ownID, own: false),
                              load: false)
        let loading = Task { await vm.load() }
        for _ in 0 ..< 200 where !identity.isHolding { await Task.yield() }
        XCTAssertTrue(identity.isHolding)

        await vm.pickSource(.core, facts: SendPairFacts(identity: SelectSourceIdentity(id: ownID, username: "alice")))
        XCTAssertEqual(vm.route, .coreToIdentity)
        identity.release()
        await loading.value
        XCTAssertEqual(vm.source, .core)
        XCTAssertEqual(vm.route, .coreToIdentity)
        XCTAssertEqual(vm.recipientName, "Your identity", "the load's older read (no identity) did not land")
    }

    /// The Identity source picked in Select source, after Send loaded without a readable identity, becomes the source.
    func testAnIdentityPickAfterSendLoadedWithoutAnIdentityIsTaken() async {
        identity.current = nil
        let vm = await makeVM(pinned: .core)
        identity.current = SelectSourceIdentity(id: ownID, username: "alice")
        let select = SelectSourceViewModel(destination: destination(), selected: vm.source, currentIdentity: identity)
        var picked: SendPairFacts?
        select.onPick = { _, facts in picked = facts }
        await select.load()
        select.tap(.identity)
        guard let picked else { return XCTFail("Identity is offered and picked") }
        await vm.pickSource(.identity, facts: picked)
        XCTAssertEqual(vm.source, .identity)
        XCTAssertEqual(vm.route, .identityToCore)
    }

    /// AC-07, SCR-05: Select source never lists Identity without a Current identity that has a username, for every kind
    /// of destination, a payment request and a link that requires its callback included.
    func testSelectSourceListsNoIdentityWithoutAUsernameForEveryDestination() async throws {
        let request = try XCTUnwrap(URL(string: "https://merchant.example/pr"))
        let destinations = [
            destination(), destination(.shieldedAddress, text: "shielded-" + coreText), destination(.platformAddress),
            destination(.identityID, text: otherID), destination(.paymentRequest, requestURL: request),
            Destination(type: .coreAddress, text: coreText, isCallbackRequired: true)]
        for current in [nil, SelectSourceIdentity(id: ownID, username: nil)] {
            identity.current = current
            for destination in destinations {
                let select = SelectSourceViewModel(destination: destination, selected: .core, currentIdentity: identity)
                await select.load()
                XCTAssertFalse(select.rows.contains { $0.source == .identity }, "\(destination.type) \(String(describing: current))")
                XCTAssertEqual(select.rows.count, 3)
            }
        }
    }

    /// Send and Select source read one rule for an Identity source: without a username it is not listed in Select
    /// source, and Send replaces an Identity pin with the same reason and refuses an Identity pick.
    func testAnIdentityWithoutAUsernameIsNoSourceOnEitherScreen() async {
        identity.current = SelectSourceIdentity(id: ownID, username: nil)
        let select = SelectSourceViewModel(destination: destination(), selected: .core, currentIdentity: identity)
        await select.load()
        XCTAssertFalse(select.rows.contains { $0.source == .identity })

        let vm = await makeVM(pinned: .identity)
        XCTAssertEqual(vm.source, .core)
        XCTAssertEqual(vm.sourceChangedNotice,
                       "\(UnavailableReason.noCurrentIdentity.localizedMessage), so the source was changed to Core.")
        await vm.pickSource(.identity, facts: currentFacts)
        XCTAssertEqual(vm.source, .core)
    }

    /// The previews can show a Max that found nothing and the Shielded ceiling refusal.
    func testThePreviewShowsAMaxThatFoundNothingAndTheCeilingRefusal() async {
        let vm = await makeVM(load: false)
        vm.setPreview(source: .core, balanceDuffs: coreBalance, amountText: "", amountDuffs: 0, fee: fee,
                      maxNotice: "why", maxUnavailable: true)
        XCTAssertEqual(vm.state, .maxUnavailable)
        XCTAssertEqual(vm.amountErrorMessage, "why")
        vm.setPreview(source: .shielded, balanceDuffs: shieldedBalance, amountText: "2", amountDuffs: 2 * oneDash,
                      fee: fee, aboveShieldedCeiling: oneDash * 1000)
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertEqual(vm.amountErrorMessage, SendViewModel.shieldedCeilingMessage(oneDash * 1000))
        vm.setPreview(source: .core, balanceDuffs: coreBalance, amountText: "1", amountDuffs: oneDash, fee: fee,
                      isMax: true, maxPlanNotice: "too many")
        XCTAssertEqual(vm.amountErrorMessage, "too many", "a planned Max's notice")
    }

    /// Select source closes its Toast when an available row is tapped after an unavailable one.
    func testAnAvailableTapAfterAnUnavailableOneClearsTheToast() async {
        let select = SelectSourceViewModel(destination: scriptPlatformAddress, selected: .shielded,
                                           currentIdentity: identity)
        await select.load()
        select.tap(.core)
        XCTAssertNotNil(select.toastMessage)
        select.tap(.shielded)
        XCTAssertNil(select.toastMessage)
    }

    /// A refused pick changes nothing, the identity read it carried included.
    func testARefusedPickKeepsSendsIdentityRead() async {
        let vm = await makeVM(destination(.identityID, text: ownID), pinned: .core, recipient: recipient(ownID, own: false))
        XCTAssertEqual(vm.route, .coreToIdentity)
        await vm.pickSource(.identity, facts: SendPairFacts(identity: nil))
        XCTAssertEqual(vm.route, .coreToIdentity)
        XCTAssertEqual(vm.recipientName, "Your identity", "the refused pick's read did not land")
    }

    func testPickingAnUnavailableSourceChangesNothing() async {
        let vm = await makeVM(scriptPlatformAddress)
        XCTAssertEqual(vm.source, .shielded)
        await vm.pickSource(.core, facts: currentFacts)
        XCTAssertEqual(vm.source, .shielded)
    }

    // MARK: - AC-15: dash: links and payment requests

    func testADashLinkAmountIsPrefilledAndStaysEditable() async {
        let vm = await makeVM(destination(.coreAddress, amountDuffs: oneDash))
        XCTAssertEqual(vm.amountDuffs, oneDash)
        XCTAssertEqual(vm.amountText, "1")
        XCTAssertFalse(vm.isAmountLocked)
        XCTAssertTrue(vm.isMaxVisible)
        XCTAssertEqual(vm.state, .ready)
        await vm.setAmountText("2")
        XCTAssertEqual(vm.amountDuffs, 2 * oneDash)
    }

    /// Send's controls work while loading reads the balances: a source picked then is not replaced by the starting one.
    func testASourcePickedWhileLoadingIsKept() async {
        let vm = await makeVM(load: false)
        balances.holdSource = .shielded
        let loading = Task { await vm.load() }
        await waitUntilBalanceHeld()

        await vm.pickSource(.platform, facts: currentFacts)
        balances.release()
        await loading.value

        XCTAssertEqual(vm.source, .platform)
        XCTAssertEqual(vm.sourceBalanceDuffs, platformBalance)
        XCTAssertNotEqual(vm.state, .estimating)
    }

    /// The link's amount is filled at once, so an amount typed while loading is newer and stays.
    func testAnAmountTypedWhileLoadingIsNotReplacedByTheLinkAmount() async {
        let vm = await makeVM(destination(.coreAddress, amountDuffs: oneDash), load: false)
        balances.holdSource = .shielded
        let loading = Task { await vm.load() }
        await waitUntilBalanceHeld()
        XCTAssertEqual(vm.amountDuffs, oneDash)

        await vm.setAmountText("2")
        balances.release()
        await loading.value

        XCTAssertEqual(vm.amountDuffs, 2 * oneDash)
        XCTAssertEqual(vm.amountText, "2")
    }

    /// A slow balance read of an earlier pick does not land on the source picked after it.
    func testABalanceReadOvertakenByANewerPickIsDropped() async {
        let vm = await makeVM()
        balances.holdSource = .shielded
        let slowPick = Task { await vm.pickSource(.shielded, facts: currentFacts) }
        await waitUntilBalanceHeld()

        await vm.pickSource(.platform, facts: currentFacts)
        balances.table[.shielded] = 7
        balances.release()
        await slowPick.value

        XCTAssertEqual(vm.source, .platform)
        XCTAssertEqual(vm.sourceBalanceDuffs, platformBalance)
        XCTAssertNotEqual(vm.state, .estimating)
    }

    // MARK: - One source snapshot (ADR-0013)

    /// A balance that could not be read is unknown, never 0 and never too little: the amount offers Try again, which
    /// reads the balance again.
    func testAnUnreadableBalanceIsUnknownNotNotEnough() async {
        balances.table[.core] = nil
        let vm = await makeVM(pinned: .core)
        XCTAssertEqual(vm.source, .core)
        XCTAssertNil(vm.sourceBalanceDuffs)
        XCTAssertEqual(vm.state, .feeFailed, "an unknown balance is a failure to read, not an empty one")

        await vm.setAmountText("1")

        XCTAssertNotEqual(vm.state, .notEnough)
        XCTAssertNil(vm.amountErrorMessage)
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertTrue(vm.isFeeFailureDialogPresented)
        XCTAssertFalse(vm.isContinueEnabled)

        balances.table[.core] = coreBalance
        await vm.retryFee()
        XCTAssertEqual(vm.sourceBalanceDuffs, coreBalance, "Try again reads the balance again")
        XCTAssertEqual(vm.state, .ready)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    /// A known fee is reused while typing, but the funding check of the new amount still runs: Continue stays off
    /// until it answers, so an amount the funding step cannot pay never continues on the previous answer.
    func testContinueWaitsForAPendingFundingCheck() async {
        let vm = await makeVM(destination(.identityID, text: ownID), pinned: .platform,
                              recipient: recipient(ownID, own: true))
        XCTAssertEqual(vm.route, .platformToIdentity)
        await vm.setAmountText("0.5")
        XCTAssertTrue(vm.isContinueEnabled)

        planner.fundingCheck = .notFundable
        planner.holdFunding = true
        let typing = Task { await vm.setAmountText("1") }
        for _ in 0 ..< 200 where !planner.isHoldingFunding { await Task.yield() }
        XCTAssertTrue(planner.isHoldingFunding, "the funding check never started")

        XCTAssertFalse(vm.isContinueEnabled, "the funding check of the new amount is pending")
        await vm.proceed()
        XCTAssertTrue(continued.isEmpty)

        planner.releaseFunding()
        await typing.value
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertFalse(vm.isContinueEnabled)
    }

    /// While a picked source's balance is read, Send shows none rather than the previous source's, and the read a
    /// newer pick overtook never lands.
    func testAStaleReadAfterASourceSwitchIsDropped() async {
        let vm = await makeVM()
        await vm.setAmountText("1")
        balances.holdSource = .shielded
        let slowPick = Task { await vm.pickSource(.shielded, facts: currentFacts) }
        await waitUntilBalanceHeld()

        XCTAssertEqual(vm.source, .shielded)
        XCTAssertNil(vm.sourceBalanceDuffs, "not Core's balance under the Shielded title")
        XCTAssertEqual(vm.state, .estimating)
        XCTAssertFalse(vm.isContinueEnabled)

        await vm.pickSource(.platform, facts: currentFacts)
        balances.table[.shielded] = 7
        balances.release()
        await slowPick.value

        XCTAssertEqual(vm.source, .platform)
        XCTAssertEqual(vm.sourceBalanceDuffs, platformBalance)
        XCTAssertEqual(vm.state, .ready)
    }

    func testAPaymentRequestAmountIsLockedWithoutMaxOrKeypad() async throws {
        let url = try XCTUnwrap(URL(string: "https://merchant.example/pay/1"))
        let vm = await makeVM(destination(.paymentRequest, amountDuffs: oneDash, requestURL: url))
        XCTAssertTrue(vm.isAmountLocked)
        XCTAssertFalse(vm.isMaxVisible)
        XCTAssertFalse(vm.isKeypadVisible)
        XCTAssertEqual(vm.lockedCaption, "The amount is set by the payment request.")
        XCTAssertEqual(vm.amountDuffs, oneDash)
        await vm.setAmountText("3")
        XCTAssertEqual(vm.amountDuffs, oneDash, "the amount of a payment request cannot be changed")
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, oneDash)
        XCTAssertTrue(planner.requested.isEmpty)
    }

    func testAPaymentRequestPaysFromCoreAndContinueIsEnabled() async throws {
        let url = try XCTUnwrap(URL(string: "https://merchant.example/pay/1"))
        let dest = destination(.paymentRequest, amountDuffs: oneDash, requestURL: url)
        balances.table[.core] = 0
        let broke = await makeVM(dest)
        XCTAssertEqual(broke.source, .core, "only Core can pay a payment request")
        balances.table[.core] = coreBalance
        let vm = await makeVM(dest)
        XCTAssertEqual(vm.state, .ready)
        XCTAssertTrue(vm.isContinueEnabled)
        await vm.proceed()
        XCTAssertEqual(continued, [SendAmountRequest(route: .coreToCore, destination: dest, amount: oneDash,
                                                     isMax: false, isOwnIdentityDestination: false)])
    }

    func testAnOrdinaryAddressIsNeverLocked() async {
        let vm = await makeVM()
        XCTAssertFalse(vm.isAmountLocked)
        XCTAssertTrue(vm.isMaxVisible)
        XCTAssertTrue(vm.isKeypadVisible)
        XCTAssertNil(vm.lockedCaption)
    }

    // MARK: - AC-09: the Identity source and the DashPay reserve

    private func identityVM(credits: UInt64? = nil) async -> SendAmountViewModel {
        if let credits { balances.table[.identity] = credits }
        let vm = await makeVM()
        await vm.pickSource(.identity, facts: currentFacts)
        return vm
    }

    func testTheIdentityBalanceInCreditsShowsAtItsDashValue() async {
        let vm = await identityVM()
        XCTAssertEqual(vm.source, .identity)
        XCTAssertEqual(vm.route, .identityToCore)
        XCTAssertEqual(vm.sourceBalanceDuffs, AmountRules.dashValue(of: identityCredits))
        XCTAssertEqual(vm.sourceBalanceText, AmountRules.dashValue(of: identityCredits).formattedDashAmount)
        XCTAssertEqual(vm.fee, identityFeeCredits)
    }

    func testIdentityMaxIsTheCreditsLessTheFeeAndTheDashPayReserve() async {
        let vm = await identityVM()
        await vm.tapMax()
        let expected = AmountRules.dashValue(of: identityCredits - identityFeeCredits - reserveCredits)
        XCTAssertEqual(vm.amountDuffs, expected)
        XCTAssertTrue(planner.requested.isEmpty, "the Identity Max is AmountRules.identityMax, not a route planner")
        XCTAssertEqual(vm.state, .ready)
        await vm.proceed()
        XCTAssertEqual(continued.last?.amount, expected)
        XCTAssertEqual(continued.last?.isMax, true)
        XCTAssertEqual(continued.last?.route, .identityToCore)
    }

    /// A Max carried from Core to Identity is planned with the Identity fee in credits, not the Core fee in duffs,
    /// so it still leaves the DashPay reserve.
    func testAMaxCarriedToTheIdentitySourceIsPlannedWithTheIdentityFee() async {
        let vm = await makeVM()
        await vm.tapMax()
        XCTAssertEqual(vm.fee, fee, "the Core fee, in duffs")

        await vm.pickSource(.identity, facts: currentFacts)

        XCTAssertEqual(vm.amountDuffs, AmountRules.dashValue(of: identityCredits - identityFeeCredits - reserveCredits))
        XCTAssertEqual(vm.fee, identityFeeCredits)
        XCTAssertEqual(vm.state, .ready)
    }

    /// O12: Confirm refused an Identity Max because the credits fell; Send plans it again from the new balance, which
    /// needs the Identity fee first.
    func testAnIdentityMaxRefusedByConfirmIsPlannedAgainFromTheLowerBalance() async {
        let vm = await identityVM()
        await vm.tapMax()
        let lower = identityCredits - 2 * identityFeeCredits
        balances.table[.identity] = lower

        await vm.confirmReportedNotEnough()

        XCTAssertEqual(vm.amountDuffs, AmountRules.dashValue(of: lower - identityFeeCredits - reserveCredits))
        XCTAssertEqual(vm.state, .ready)
        await vm.proceed()
        XCTAssertEqual(continued.last?.isMax, true)
    }

    /// An Identity Max planned again once the reserve is spent is Max off with the reserve note, the field empty, and
    /// no Try again: never a Max that found nothing.
    func testAnIdentityMaxPlannedAgainWithTheReserveSpentIsMaxOff() async {
        let vm = await makeVM(pinned: .identity)
        await vm.tapMax()
        XCTAssertGreaterThan(vm.amountDuffs, 0)
        balances.table[.identity] = identityFeeCredits + reserveCredits
        await vm.confirmReportedNotEnough()
        XCTAssertEqual(vm.amountDuffs, 0)
        XCTAssertEqual(vm.state, .amountEmpty)
        XCTAssertEqual(vm.reserveNote, SendAmountViewModel.reserveSpentText)
        XCTAssertNil(vm.amountErrorMessage, "the note says it once")
        XCTAssertFalse(vm.isFeeRetryOffered)
        XCTAssertFalse(vm.isMaxEnabled)
    }

    /// A Max tap over a typed Identity amount whose fresh read finds the reserve spent is Max off: the reserve note
    /// says why, once, and the typed amount stays and follows its own state (here within the reserve: it can be sent,
    /// with the reserve warning), never wiped.
    func testAnIdentityMaxTapOverATypedAmountWithTheReserveSpentKeepsItAndSaysWhyOnce() async {
        let vm = await makeVM(pinned: .identity)
        await vm.setAmountText("0.001")
        XCTAssertTrue(vm.isMaxEnabled)
        balances.table[.identity] = identityFeeCredits + reserveCredits
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 100_000, "the typed amount stays")
        XCTAssertEqual(vm.reserveNote, SendAmountViewModel.reserveSpentText)
        XCTAssertEqual(vm.state, .ready)
        XCTAssertNil(vm.amountErrorMessage, "the note is not repeated as an error")
        XCTAssertEqual(vm.reserveWarning, SendAmountViewModel.reserveWarningText)
        XCTAssertFalse(vm.isMaxEnabled)
        XCTAssertFalse(vm.isFeeRetryOffered)
    }

    func testIdentityMaxKeepsTheReserveWithoutANoteOrWarning() async {
        let vm = await identityVM()
        XCTAssertTrue(vm.isMaxEnabled)
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, AmountRules.dashValue(of: identityCredits - identityFeeCredits - reserveCredits))
        XCTAssertNil(vm.reserveNote)
        XCTAssertNil(vm.reserveWarning, "Max leaves exactly the reserve")
        let capped = await identityVM(credits: 3 * IdentityWithdrawViewModel.maximumWithdrawalCredits)
        await capped.tapMax()
        XCTAssertEqual(capped.amountDuffs, IdentityWithdrawViewModel.maximumWithdrawalCredits / 1000, "a Max to Core fills the maximum")
        planner.fundingCheck = .aboveShieldedCeiling(IdentityWithdrawViewModel.maximumWithdrawalCredits)
        await capped.setAmountText("501")
        XCTAssertEqual(capped.amountErrorMessage, IdentityWithdrawViewModel.maximumWithdrawalMessage)
        await capped.setAmountText("2000")
        XCTAssertEqual(capped.amountErrorMessage, SendAmountViewModel.balanceNotEnoughText, "above the balance too")
        await capped.setAmountText("1500")
        XCTAssertEqual(capped.amountErrorMessage, SendAmountViewModel.balanceNotEnoughText, "within it, not with the fee")
    }

    func testOtherSourcesShowNoReserveNoteOrWarning() async {
        let vm = await makeVM()
        await vm.tapMax()
        XCTAssertNil(vm.reserveNote)
        XCTAssertNil(vm.reserveWarning)
    }

    func testWithNothingAboveTheReserveMaxIsDisabledWithTheSpentNote() async {
        let vm = await identityVM(credits: reserveCredits + identityFeeCredits / 2)
        XCTAssertFalse(vm.isMaxEnabled)
        XCTAssertEqual(vm.reserveNote, "Everything above the DashPay reserve is already spent, so Max is off. "
            + "You can still type an amount.")
        await vm.tapMax()
        XCTAssertEqual(vm.amountDuffs, 0)
        XCTAssertEqual(vm.state, .amountEmpty)
    }

    func testATypedAmountBelowTheReserveIsAllowedWithTheWarningWhenMaxIsDisabled() async {
        let vm = await identityVM(credits: reserveCredits + identityFeeCredits / 2)
        await vm.setAmountText("0.0001")
        XCTAssertEqual(vm.amountDuffs, 10_000)
        XCTAssertEqual(vm.state, .ready)
        XCTAssertTrue(vm.isContinueEnabled)
        XCTAssertEqual(vm.reserveWarning, "This leaves less than the DashPay reserve. DashPay actions, like "
            + "contact requests and profile updates, may stop working.")
        await vm.proceed()
        XCTAssertEqual(continued.last?.amount, 10_000)
        XCTAssertEqual(continued.last?.isMax, false)
    }

    func testATypedAmountThatLeavesLessThanTheReserveWarnsButCanBeSent() async {
        let vm = await identityVM()
        let aboveMax = AmountRules.dashValue(of: identityCredits - identityFeeCredits - reserveCredits) + 500
        await vm.setAmountText(InternalTransferViewModel.formatTyped(aboveMax.dashAmount, fractionDigits: 8))
        XCTAssertEqual(vm.amountDuffs, aboveMax)
        XCTAssertEqual(vm.state, .ready)
        XCTAssertNotNil(vm.reserveWarning)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    func testATypedAmountThatKeepsTheReserveShowsNoWarning() async {
        let vm = await identityVM()
        await vm.setAmountText("0.039")
        XCTAssertEqual(vm.state, .ready)
        XCTAssertNil(vm.reserveWarning)
    }

    func testAnIdentityAmountAboveTheCreditsLessTheFeeIsNotEnoughWithoutTheWarning() async {
        let vm = await identityVM()
        await vm.setAmountText("0.05")
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertFalse(vm.isContinueEnabled)
        XCTAssertNil(vm.reserveWarning)
    }

    /// 999,999,999 DASH is about 1e17 duffs; in credits it would be 1e20, past `UInt64.max`.
    func testANineDigitIdentityAmountIsNotEnoughInsteadOfOverflowing() async {
        let vm = await identityVM()
        await vm.setAmountText("999999999")
        XCTAssertEqual(vm.amountDuffs, 99_999_999_900_000_000)
        XCTAssertEqual(vm.state, .notEnough)
        XCTAssertFalse(vm.isContinueEnabled)
        XCTAssertNil(vm.reserveWarning)
    }

    func testLeavingIdentityRemovesTheReserveTexts() async {
        let vm = await identityVM()
        // 0.04 DASH leaves 0.999e9 credits after the 1e6 fee: below the 1e9 reserve, so the warning shows.
        await vm.setAmountText("0.04")
        XCTAssertNotNil(vm.reserveWarning)
        await vm.pickSource(.core, facts: currentFacts)
        XCTAssertNil(vm.reserveNote)
        XCTAssertNil(vm.reserveWarning)
    }

    // MARK: - AC-12 / AC-12b: the recipient identity

    private func recipient(_ id: String? = nil, username: String? = "bob", own: Bool = false) -> IdentityRecipient {
        IdentityRecipient(id: id ?? (own ? ownID : otherID), username: username, isOwnCurrentIdentity: own)
    }

    /// The To row and Confirm's top-up notice read the fact Send decided the route from, handed on with Continue, not
    /// the Address step's lookup.
    func testTheToRowAndConfirmsNoticeReadSendsOwnIdentityFact() async {
        let vm = await makeVM(destination(.identityID, text: ownID), pinned: .core, recipient: recipient(ownID, own: false))
        XCTAssertEqual(vm.route, .coreToIdentity)
        XCTAssertEqual(vm.recipientName, "Your identity")
        await vm.setAmountText("1")
        await vm.proceed()
        XCTAssertEqual(continued.last?.isOwnIdentityDestination, true)
        XCTAssertNotNil(SendAmountViewModel.recipientNotice(isOwnIdentity: true))
        XCTAssertNil(SendAmountViewModel.recipientNotice(isOwnIdentity: false))

        let other = await makeVM(destination(.identityID, text: otherID), pinned: .shielded, recipient: recipient())
        await other.setAmountText("1")
        await other.proceed()
        XCTAssertEqual(continued.last?.isOwnIdentityDestination, false)
    }

    func testAnotherIdentityShowsItsUsername() async {
        let vm = await makeVM(destination(.identityID, text: otherID), recipient: recipient())
        XCTAssertEqual(vm.recipientName, "bob")
        XCTAssertEqual(vm.shortAddress.count, 12)
        XCTAssertNil(vm.sourceChangedNotice)
    }

    func testAnIdentityWithoutAUsernameShowsTheShortIDAlone() async {
        let vm = await makeVM(destination(.identityID, text: otherID), recipient: recipient(username: nil))
        XCTAssertNil(vm.recipientName, "the To row falls back to the short ID")
    }

    func testTheCurrentIdentityFromCoreIsATopUpOfYourIdentity() async {
        let vm = await makeVM(destination(.identityID, text: ownID), recipient: recipient(own: true))
        XCTAssertEqual(vm.source, .core)
        XCTAssertEqual(vm.route, .coreToIdentity)
        XCTAssertEqual(vm.recipientName, "Your identity")
        XCTAssertNil(vm.sourceChangedNotice)
    }

    func testAnotherIdentityOfTheSameWalletIsTreatedAsSomeoneElses() async {
        let sibling = recipient("SiblingIdentityIDxxxxxxxxxxxxxxxxxxxxxxxxxxx", username: "alice2")
        let vm = await makeVM(destination(.identityID, text: sibling.id), recipient: sibling)
        XCTAssertEqual(vm.route, .coreToIdentity, "Core pays it as someone else's")
        XCTAssertEqual(vm.recipientName, "alice2")
    }

    func testOtherDestinationsHaveNoRecipientStates() async {
        let vm = await makeVM()
        XCTAssertNil(vm.recipientName)
    }

    func testAnIdentityIDIsNamedIdentity() async {
        let other = await makeVM(destination(.identityID, text: otherID), recipient: recipient())
        XCTAssertEqual(other.destinationTypeText, "Identity")
        let own = await makeVM(destination(.identityID, text: ownID), recipient: recipient(own: true))
        XCTAssertEqual(own.destinationTypeText, "Identity")
    }

    // MARK: - AC-14: the pinned source

    func testAPinnedSourceThatCanPayIsKeptWithoutANotice() async {
        let platform = await makeVM(destination(.identityID, text: ownID), pinned: .platform,
                                    recipient: recipient(own: true))
        XCTAssertEqual(platform.source, .platform)
        XCTAssertEqual(platform.route, .platformToIdentity)
        XCTAssertNil(platform.sourceChangedNotice)
        let shielded = await makeVM(pinned: .shielded)
        XCTAssertEqual(shielded.source, .shielded, "kept although Core holds more")
        XCTAssertEqual(shielded.sourceBalanceDuffs, shieldedBalance)
        XCTAssertNil(shielded.sourceChangedNotice)
    }

    func testAPinnedSourceWithoutBalanceIsKeptWhenItCanPay() async {
        balances.table[.core] = 0
        let vm = await makeVM(pinned: .core)
        XCTAssertEqual(vm.source, .core)
        XCTAssertNil(vm.sourceChangedNotice)
    }

    func testAPinnedCoreCannotPayAScriptFormPlatformAddressAndIsReplacedWithTheNotice() async {
        let vm = await makeVM(scriptPlatformAddress, pinned: .core)
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertEqual(vm.route, .shieldedToPlatform)
        XCTAssertEqual(vm.sourceChangedNotice,
                       "Core can't pay this kind of Platform address, so the source was changed to Shielded.")
    }

    func testTheSourceChangedNoticeShowsWithoutARecipientStatement() async {
        let vm = await makeVM(scriptPlatformAddress, pinned: .core)
        XCTAssertNotNil(vm.sourceChangedNotice)
    }

    func testAReplacedPinIsNeverIdentityEvenWhenOnlyItIsFunded() async {
        balances.table = [.core: 0, .shielded: 0, .platform: 0, .identity: identityCredits]
        let vm = await makeVM(scriptPlatformAddress, pinned: .core)
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertNotNil(vm.sourceChangedNotice)
    }

    func testAPinnedShieldedCannotPayAPaymentRequestAndIsReplacedByCore() async throws {
        let url = try XCTUnwrap(URL(string: "https://merchant.example/pay/1"))
        let vm = await makeVM(destination(.paymentRequest, amountDuffs: oneDash, requestURL: url), pinned: .shielded)
        XCTAssertEqual(vm.source, .core)
        XCTAssertEqual(vm.sourceChangedNotice,
                       "A payment request can only be paid from Core, so the source was changed to Core.")
    }

    func testChangingTheSourceAfterAReplacementClearsTheNotice() async {
        let vm = await makeVM(scriptPlatformAddress, pinned: .core)
        XCTAssertNotNil(vm.sourceChangedNotice)
        await vm.pickSource(.identity, facts: currentFacts)
        XCTAssertEqual(vm.source, .identity)
        XCTAssertNil(vm.sourceChangedNotice)
    }

    func testAPinnedPlatformPaysSomeoneElsesIdentityWithoutANotice() async {
        let vm = await makeVM(destination(.identityID, text: otherID), pinned: .platform, recipient: recipient())
        XCTAssertEqual(vm.source, .platform)
        XCTAssertEqual(vm.route, .platformToIdentity)
        XCTAssertNil(vm.sourceChangedNotice)
    }

    func testTheHolderCanStillPickAnotherSourceFromAPin() async {
        let vm = await makeVM(pinned: .shielded)
        await vm.pickSource(.platform, facts: currentFacts)
        XCTAssertEqual(vm.source, .platform)
    }
}

private extension SendMaxPlanResult {
    var plan: SendMaxPlan? {
        if case .planned(let plan) = self { return plan }
        return nil
    }
}

private extension LiveSendMaxPlanner {
    /// The plan on a fresh read of the route's funding limit, as a source read gives it.
    func maxPlan(route: SendRoute) async -> SendMaxPlanResult {
        await maxPlan(
            route: route, destination: Destination(type: .coreAddress, text: "yP8A3cbdxRtLRduy5mXDsBnJtMzHWs6ZXr"),
            limit: await fundingLimit(route: route))
    }

    func canFund(route: SendRoute, amount: UInt64, fee: UInt64?, isMax: Bool) async -> SendFundingCheck {
        await canFund(route: route, amount: amount, fee: fee, isMax: isMax, limit: await fundingLimit(route: route))
    }
}
