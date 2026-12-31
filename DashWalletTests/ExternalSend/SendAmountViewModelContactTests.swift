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
import DashUIKit
import XCTest

#if DASHPAY
/// Send for a contact before Continue (AC-05, AC-07, AC-08): the starting source decided once, the minimum
/// against the smallest transfer fee before any PIN, Identity Shielded's balance refusals in feature 1's texts.
@MainActor
final class SendAmountViewModelContactTests: XCTestCase {
    /// Shielded and Identity Shielded read from `states`, as the live reader reads them (a hold included), with the
    /// test's hooks around a read; the other sources hold nothing.
    @MainActor
    private final class Balances: ExternalSendBalanceReading {
        let states: ShieldedSourceStates
        /// Shielded's balance in duffs; nil is not read.
        var shielded: UInt64? = 50_000_000 {
            didSet { states.setShielded(duffs: shielded) }
        }

        /// Identity Shielded's balance in duffs; nil is not read.
        var identityShielded: UInt64? = 50_000_000 {
            didSet { states.setIdentityShielded(duffs: identityShielded) }
        }

        /// Shielded's reads so far; a read whose number is in `heldShieldedReads` keeps the answer it had when it
        /// began until released.
        private(set) var shieldedReads = 0
        /// Identity Shielded's reads so far.
        private(set) var identityShieldedReads = 0
        var heldShieldedReads: Set<Int> = []
        private var held: [Int: CheckedContinuation<Void, Never>] = [:]

        /// While set, the next read that finds its source held waits before it answers, until `releaseHeldRead()`:
        /// the time a read takes, during which events land.
        var pauseHeldRead = false
        private var pausedHeldRead: CheckedContinuation<Void, Never>?
        var isHeldReadPaused: Bool { pausedHeldRead != nil }

        init(states: ShieldedSourceStates) {
            self.states = states
        }

        /// While set, the next Identity Shielded read keeps the answer it had when it began until
        /// `releaseIdentityShieldedRead()`.
        var holdNextIdentityShieldedRead = false
        private var heldIdentityShieldedRead: CheckedContinuation<Void, Never>?
        var isIdentityShieldedReadHeld: Bool { heldIdentityShieldedRead != nil }

        func releaseIdentityShieldedRead() {
            heldIdentityShieldedRead?.resume()
            heldIdentityShieldedRead = nil
        }

        func releaseHeldRead() {
            pausedHeldRead?.resume()
            pausedHeldRead = nil
        }

        func sourceBalance(of source: SendSource) async -> SourceBalanceRead {
            guard let answer = states.read(source) else { return .known(0) }
            switch source {
            case .shielded:
                shieldedReads += 1
                let number = shieldedReads
                if heldShieldedReads.contains(number) { await withCheckedContinuation { held[number] = $0 } }
            case .identityShielded:
                identityShieldedReads += 1
                if holdNextIdentityShieldedRead {
                    holdNextIdentityShieldedRead = false
                    await withCheckedContinuation { heldIdentityShieldedRead = $0 }
                }
            case .core, .platform, .identity:
                break
            }
            if answer == .held, pauseHeldRead {
                pauseHeldRead = false
                await withCheckedContinuation { pausedHeldRead = $0 }
            }
            return answer
        }

        /// Holds the read numbered `number` (one read held at a time through `isHeld` / `release()`).
        var holdShieldedRead: Int? {
            get { heldShieldedReads.first }
            set { heldShieldedReads = newValue.map { [$0] } ?? [] }
        }

        var isHeld: Bool { !held.isEmpty }

        func isHeld(_ number: Int) -> Bool { held[number] != nil }

        func release() {
            held.values.forEach { $0.resume() }
            held = [:]
        }

        func release(_ number: Int) {
            held.removeValue(forKey: number)?.resume()
        }

        /// As the live reader: a held source has no spendable balance (one read, through `sourceBalance`).
        func spendableBalance(of source: SendSource) async -> UInt64? {
            await sourceBalance(of: source).known
        }
    }

    private final class Fees: SendFeeEstimating {
        /// Every estimate fails: the fee-failure dialog opens.
        var fails = false
        func estimate(route: SendRoute, amount: UInt64) async -> SendFeeEstimate { fails ? .unavailable : .fee(114_141) }
    }

    @MainActor
    private final class MaxPlanner: SendMaxPlanning {
        var plan: SendMaxPlan?
        /// The reason a Max with no plan gives (`maxNotice`).
        var unavailableReason: String?
        private(set) var routes: [SendRoute] = []
        /// Runs while the Max is planned, as anything that happens meanwhile.
        var whilePlanning: (@MainActor () -> Void)?

        func maxPlan(route: SendRoute, destination: Destination, limit: SendFundingLimit) async -> SendMaxPlanResult {
            routes.append(route)
            await whilePlanning?()
            return plan.map { .planned($0) } ?? .unavailable(reason: unavailableReason)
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

    /// The Current identity Send reads, at each read; nil is none.
    private final class Identity: CurrentIdentityReading {
        var id: String? = "own"
        var walletId: Data? = Data(repeating: 0x0A, count: 32)
        /// False: the read does not know the Current identity yet (`CurrentIdentityRead.unknown`).
        var isKnown = true
        func currentIdentity() async -> SelectSourceIdentity? {
            id.map { SelectSourceIdentity(id: $0, username: "me", walletId: walletId) }
        }
        func currentIdentityRead() async -> CurrentIdentityRead { isKnown ? .known(await currentIdentity()) : .unknown }
    }

    @MainActor
    private final class PlanChecks: ContactSourcePlanChecking {
        var outcome: IdentityShieldedPlanOutcome?
        /// Holds the next answers until `release()`.
        var hold = false
        private(set) var calls: [SendRoute] = []
        private(set) var amounts: [IdentityShieldedSpendAmount] = []
        private var held: [CheckedContinuation<Void, Never>] = []

        var isHeld: Bool { !held.isEmpty }

        func spendableCredits(route: SendRoute) async -> UInt64? { nil }

        var maxRefusal: ContactPrepareRefusal?
        private(set) var maxRefusalCalls = 0

        func maxRefusal(route: SendRoute) async -> ContactPrepareRefusal? {
            maxRefusalCalls += 1
            return maxRefusal
        }

        func release() {
            let waiting = held
            held = []
            waiting.forEach { $0.resume() }
        }

        func outcome(route: SendRoute, amount: IdentityShieldedSpendAmount) async -> IdentityShieldedPlanOutcome? {
            calls.append(route)
            amounts.append(amount)
            let answer = outcome
            if hold { await withCheckedContinuation { held.append($0) } }
            return answer
        }
    }

    /// Shielded's and Identity Shielded's state: what Send reads and the readable events it is told.
    private let states = ShieldedSourceStates(shieldedDuffs: 50_000_000, identityShieldedDuffs: 50_000_000)
    private lazy var balances = Balances(states: states)
    private let maxPlanner = MaxPlanner()
    private let planChecks = PlanChecks()
    private var smallestFee: UInt64? = 114_140_001
    private let identity = Identity()
    private let fees = Fees()
    /// Reads of the smallest transfer fee so far.
    private var feeReads = 0
    private var logged: [String] = []
    private var announced: [String] = []
    /// The Current identity Send reads; nil when it is not read.
    private var ownIdentityID: String? = "own"
    /// The Current identity read a pick from Select source carries.
    private var pickFacts: SendPairFacts {
        SendPairFacts(identity: ownIdentityID.map { SelectSourceIdentity(id: $0, username: "me") })
    }

    /// Waits until `condition` holds, for up to 5 s of wall time: a busy test host cannot outrun it, as it can a
    /// fixed number of yields.
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 1_000_000) }
    }

    /// `linkedDuffs`: the amount a link filled in, as a `dash:` link's to a contact.
    private func makeVM(linkedDuffs: UInt64? = nil) throws -> SendAmountViewModel {
        let contact = ContactItem.fixture(idByte: 0xC1, relationship: .established, username: "alice",
                                          alias: "Alice Smith", createdAt: Date(timeIntervalSince1970: 1))
        let target = try XCTUnwrap(ContactTarget(contact: contact))
        identity.id = ownIdentityID
        let vm = SendAmountViewModel(
            destination: Destination(type: .dashPayContact(target), text: target.username, amountDuffs: linkedDuffs),
            pinnedSource: nil, balances: balances, feeEstimator: fees, maxPlanner: maxPlanner,
            converter: Converter(), currentIdentity: identity,
            initialRestoreSync: Just(false).eraseToAnyPublisher(), initialRestoreSyncNow: { false },
            decimalSeparator: ".", contactSmallestFee: { [unowned self] in
                feeReads += 1
                return smallestFee
            }, contactPlanChecks: planChecks,
            sourceReadability: states.readability, log: { [unowned self] in logged.append($0) },
            announce: { [unowned self] in announced.append($0) })
        return vm
    }

    // MARK: - The starting source (AC-05, OD-04, OD-29)

    func testTheStartingSourceIsIdentityShieldedOnlyWhenItsBalanceIsReadAndAboveTheSmallestFee() async throws {
        let rows: [(UInt64?, SendSource)] = [
            (200_000, .identityShielded),
            (114_140, .shielded),
            (nil, .shielded)
        ]
        for (balance, expected) in rows {
            balances.identityShielded = balance
            let vm = try makeVM()
            await vm.load()
            XCTAssertEqual(vm.source, expected, "\(String(describing: balance))")
        }
        balances.identityShielded = nil
        balances.shielded = nil
        let neither = try makeVM()
        await neither.load()
        XCTAssertEqual(neither.source, .shielded)
    }

    /// Identity Shielded pays only from the Current identity: without one read, Send starts on Shielded with its route,
    /// whatever Identity Shielded's balance shows.
    func testWithoutACurrentIdentityTheStartingSourceIsShieldedWithARoute() async throws {
        ownIdentityID = nil
        balances.identityShielded = 200_000
        let vm = try makeVM()
        await vm.load()
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertEqual(vm.route, .shieldedToContact)
    }

    func testTheStartingSourceIsNotChangedByALaterRead() async throws {
        balances.identityShielded = nil
        let vm = try makeVM()
        await vm.load()
        balances.identityShielded = 200_000
        await vm.setAmountText("0.001")
        XCTAssertEqual(vm.source, .shielded)
    }

    // MARK: - The first real read of Identity Shielded (MO-1239 AC-1)

    private static let switchAnnouncement = "Paying from Identity Shielded"

    /// Lets a Task the event started run to its end, for a check that nothing changed.
    private func settle() async {
        try? await Task.sleep(nanoseconds: 50_000_000)
    }

    /// Opens Send on Shielded because Identity Shielded is not read yet, untouched.
    private func shieldedForAnUnreadBalance(linkedDuffs: UInt64? = nil) async throws -> SendAmountViewModel {
        balances.identityShielded = nil
        let vm = try makeVM(linkedDuffs: linkedDuffs)
        await vm.load()
        XCTAssertEqual(vm.source, .shielded)
        return vm
    }

    /// Identity Shielded's first real read, above the fee, moves an untouched Send there once: the estimate runs on
    /// it, VoiceOver hears it once, and a later hold or lower balance never moves it back.
    func testAnUntouchedSendMovesToIdentityShieldedOnItsFirstReadAboveTheFeeAndNeverBack() async throws {
        let vm = try await shieldedForAnUnreadBalance()
        balances.identityShielded = 200_000
        states.deliverEvents()
        await waitUntil { vm.source == .identityShielded && vm.sourceBalanceText != nil }
        XCTAssertEqual(vm.source, .identityShielded)
        XCTAssertEqual(vm.route, .identityShieldedToContact)
        XCTAssertEqual(vm.sourceBalanceText, UInt64(200_000).formattedDashAmount)
        XCTAssertEqual(announced, [Self.switchAnnouncement])
        XCTAssertTrue(logged.contains { $0.contains("switched to identityShielded") }, "\(logged)")

        states.startHold(.identityShielded)
        states.deliverEvents()
        balances.identityShielded = 1_000
        states.endHold(.identityShielded)
        states.deliverEvents()
        await settle()
        XCTAssertEqual(vm.source, .identityShielded, "never back to Shielded")
        XCTAssertEqual(announced.count, 1)
    }

    /// A read that is not real (unknown, or held) decides nothing; one at or below the fee decides Shielded for good.
    func testOnlyARealReadDecidesAndOneAtOrBelowTheFeeKeepsShieldedForGood() async throws {
        // Held at load: not read. The hold's end reads it.
        balances.identityShielded = 200_000
        states.startHold(.identityShielded)
        let held = try makeVM()
        await held.load()
        XCTAssertEqual(held.source, .shielded)
        states.endHold(.identityShielded)
        states.deliverEvents()
        await waitUntil { held.source == .identityShielded }
        XCTAssertEqual(held.source, .identityShielded, "a held read decided nothing")

        // Unknown, then 114_140 duffs: 114_140_000 credits, not above the 114_140_001 fee. A later rise changes nothing.
        let low = try await shieldedForAnUnreadBalance()
        announced = []
        balances.identityShielded = 114_140
        states.deliverEvents()
        await waitUntil { logged.contains { $0.contains("stays on shielded, identityShielded not above") } }
        balances.identityShielded = 200_000
        states.deliverEvents()
        await settle()
        XCTAssertEqual(low.source, .shielded)
        XCTAssertTrue(announced.isEmpty)
    }

    /// A key typed while the read runs locks the source: the read lands on a touched screen and moves nothing.
    func testAKeyTypedDuringTheSwitchKeepsShielded() async throws {
        let vm = try await shieldedForAnUnreadBalance()
        balances.holdNextIdentityShieldedRead = true
        balances.identityShielded = 200_000
        states.deliverEvents()
        await waitUntil { balances.isIdentityShieldedReadHeld }
        XCTAssertTrue(balances.isIdentityShieldedReadHeld)
        await vm.keypadInput("0.001")
        balances.releaseIdentityShieldedRead()
        await settle()
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertEqual(vm.amountDuffs, 100_000)
        XCTAssertTrue(announced.isEmpty)
        XCTAssertTrue(logged.contains { $0.contains("stays on shielded, keypad input") }, "\(logged)")
    }

    /// Max is a touch: the read that lands after it moves nothing.
    func testMaxThenTheReadKeepsShielded() async throws {
        maxPlanner.plan = SendMaxPlan(duffs: 40_000_000, sweepCredits: 40_000_000_500)
        let vm = try await shieldedForAnUnreadBalance()
        await vm.tapMax()
        balances.identityShielded = 200_000
        states.deliverEvents()
        await settle()
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertTrue(announced.isEmpty)
        XCTAssertTrue(logged.contains { $0.contains("stays on shielded, Max") }, "\(logged)")
    }

    /// The source picker open when the read lands (the flow locks Send as the sheet opens): nothing moves. Every sheet
    /// over Send locks it; Send and Address do not.
    func testThePickerOpenWhenTheReadLandsKeepsShielded() async throws {
        let vm = try await shieldedForAnUnreadBalance()
        let opened = try XCTUnwrap(ExternalSendFlow.Step.selectSource.sendTouch)
        vm.lockSource(opened)
        balances.identityShielded = 200_000
        states.deliverEvents()
        await settle()
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertTrue(announced.isEmpty)

        XCTAssertNil(ExternalSendFlow.Step.send.sendTouch)
        XCTAssertNil(ExternalSendFlow.Step.address.sendTouch)
        XCTAssertEqual(ExternalSendFlow.Step.confirm.sendTouch, .sheetOnTop)
        XCTAssertEqual(ExternalSendFlow.Step.lockHeld.sendTouch, .sheetOnTop)
    }

    /// Continue in flight (Confirm opening) is a touch: the read that lands meanwhile moves nothing.
    func testContinueInFlightKeepsShielded() async throws {
        let vm = try await shieldedForAnUnreadBalance(linkedDuffs: 1_000_000)
        await waitUntil { vm.isContinueEnabled }
        XCTAssertTrue(vm.isContinueEnabled)
        var confirmOpen: CheckedContinuation<Void, Never>?
        vm.onContinue = { _ in await withCheckedContinuation { confirmOpen = $0 } }
        let continuing = Task { await vm.proceed() }
        await waitUntil { confirmOpen != nil }
        balances.identityShielded = 200_000
        states.deliverEvents()
        await settle()
        XCTAssertEqual(vm.source, .shielded)
        confirmOpen?.resume()
        await continuing.value
        await settle()
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertTrue(announced.isEmpty)
    }

    /// The fee is read after the balance: Shielded waits for it, and the read that has both decides.
    func testTheFeeArrivingAfterTheBalanceDecides() async throws {
        smallestFee = nil
        balances.identityShielded = 200_000
        balances.shielded = nil
        let vm = try makeVM()
        await vm.load()
        XCTAssertEqual(vm.source, .shielded, "no fee to compare with")
        XCTAssertTrue(logged.contains { $0.contains("transfer fee not read") }, "\(logged)")

        smallestFee = 114_140_001
        // Shielded turning readable reads it again, and the fee with it.
        balances.shielded = 30_000_000
        states.deliverEvents()
        await waitUntil { vm.source == .identityShielded }
        XCTAssertEqual(vm.source, .identityShielded)
        XCTAssertEqual(announced, [Self.switchAnnouncement])
    }

    /// Roman, 2026-12-29 (option b): a Send opened while the Current identity is not read (the runtime stopped or
    /// switching) stays on Shielded; the identity turning known later, of any wallet, moves nothing.
    func testASendOpenedWithAnUnknownIdentityNeverMoves() async throws {
        for walletByte: UInt8 in [0x0A, 0x0B] {
            balances.identityShielded = 200_000
            logged = []
            let vm = try makeVM()
            identity.isKnown = false
            await vm.load()
            XCTAssertEqual(vm.source, .shielded)
            XCTAssertTrue(logged.contains { $0.contains("the Current identity was not read when Send opened") },
                          "\(logged)")
            identity.isKnown = true
            identity.walletId = Data(repeating: walletByte, count: 32)
            balances.identityShielded = nil
            states.deliverEvents()
            balances.identityShielded = 300_000
            states.deliverEvents()
            await settle()
            XCTAssertEqual(vm.source, .shielded, "wallet \(walletByte)")
            vm.close()
        }
        XCTAssertTrue(announced.isEmpty)
    }

    /// Known at open, but not read when Identity Shielded's read lands (the runtime restarting): the wait ends, and the
    /// identity turning known again moves nothing.
    func testAnIdentityNotReadWhenTheBalanceLandsEndsTheWait() async throws {
        let vm = try await shieldedForAnUnreadBalance()
        identity.isKnown = false
        balances.identityShielded = 200_000
        states.deliverEvents()
        await waitUntil { logged.contains { $0.contains("the Current identity was not read when Identity Shielded was") } }
        identity.isKnown = true
        balances.identityShielded = nil
        states.deliverEvents()
        balances.identityShielded = 300_000
        states.deliverEvents()
        await settle()
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertTrue(announced.isEmpty)
    }

    /// Identity Shielded turns readable while the load still reads Shielded: the event finds no settled source, and the
    /// load's end decides on it.
    func testAReadThatLandsDuringTheLoadIsDecidedAtItsEnd() async throws {
        balances.identityShielded = nil
        // Load reads Shielded for the pair facts, then as the starting source: the second read is held.
        balances.holdShieldedRead = 2
        let vm = try makeVM()
        let loading = Task { await vm.load() }
        await waitUntil { balances.isHeld }
        XCTAssertTrue(balances.isHeld)
        balances.identityShielded = 200_000
        states.deliverEvents()
        await settle()
        XCTAssertEqual(vm.source, .shielded, "not settled yet")
        balances.release()
        await loading.value
        await waitUntil { vm.source == .identityShielded }
        XCTAssertEqual(vm.source, .identityShielded)
        XCTAssertEqual(announced, [Self.switchAnnouncement])
    }

    /// Nothing is asked on a timer: a waiting Send reads the fee and Identity Shielded again only on an event. Waits
    /// past the two-second recheck this replaced.
    func testAWaitingSendDoesNotPoll() async throws {
        smallestFee = nil
        let vm = try makeVM()
        await vm.load()
        let fees = feeReads
        let reads = balances.identityShieldedReads
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertEqual(feeReads, fees, "no fee read without an event")
        XCTAssertEqual(balances.identityShieldedReads, reads, "no balance read without an event")
        XCTAssertEqual(vm.source, .shielded)
    }

    /// A Shielded estimate still running when Send moves never lands: its refusal is not shown on Identity Shielded.
    func testAShieldedEstimateInFlightAcrossTheMoveIsDropped() async throws {
        let vm = try await shieldedForAnUnreadBalance(linkedDuffs: 1_000_000)
        await waitUntil { planChecks.calls.last == .shieldedToContact && vm.isContinueEnabled }
        // A reread of Shielded whose feature 1 check is held, with a refusal.
        planChecks.outcome = .refusedMissing(5_000_000_000)
        planChecks.hold = true
        states.startHold(.shielded)
        states.deliverEvents()
        await waitUntil { vm.state == .sourceNotRead }
        states.endHold(.shielded)
        states.deliverEvents()
        await waitUntil { planChecks.isHeld }
        XCTAssertTrue(planChecks.isHeld)
        planChecks.hold = false
        planChecks.outcome = nil
        balances.identityShielded = 2_000_000
        states.deliverEvents()
        await waitUntil { vm.source == .identityShielded && planChecks.calls.last == .identityShieldedToContact }
        planChecks.release()
        await settle()
        XCTAssertEqual(vm.source, .identityShielded)
        XCTAssertNil(vm.amountErrorMessage, "Shielded's held refusal did not land")
        await waitUntil { vm.isContinueEnabled }
        XCTAssertTrue(vm.isContinueEnabled)
    }

    /// Close ends the wait: a read already running when Send closes adopts and logs nothing.
    func testCloseEndsTheWaitWithNothingAfterIt() async throws {
        let vm = try await shieldedForAnUnreadBalance()
        balances.holdNextIdentityShieldedRead = true
        balances.identityShielded = 200_000
        states.deliverEvents()
        await waitUntil { balances.isIdentityShieldedReadHeld }
        vm.close()
        logged = []
        identity.id = "other"
        vm.lockSource(.sheetOnTop)
        balances.releaseIdentityShieldedRead()
        await settle()
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertTrue(logged.isEmpty, "\(logged)")
        XCTAssertTrue(announced.isEmpty)
    }

    /// Every action through `perform` locks at once, before its own Task runs.
    func testPerformLocksBeforeItsTaskRuns() throws {
        let actions: [SendUserAction] = [
            .keypad("0"), .max, .continuing, .unit(.fiat), .tryAgain, .closeFeeDialog, .payViaCore,
        ]
        for action in actions {
            let vm = try makeVM()
            vm.perform(action)
            XCTAssertEqual(vm.sourceLock, action.touch, "\(action)")
            vm.close()
        }
    }

    /// Known at load: a read of another wallet's identity, even with the same id, moves nothing.
    func testAnIdentityOfAnotherWalletMovesNothing() async throws {
        let vm = try await shieldedForAnUnreadBalance()
        identity.walletId = Data(repeating: 0x0B, count: 32)
        balances.identityShielded = 200_000
        states.deliverEvents()
        await waitUntil { logged.contains { $0.contains("Current identity changed") } }
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertTrue(announced.isEmpty)
    }

    /// The fee-failure dialog over Send holds the move; its Close is a touch.
    func testTheFeeDialogHoldsTheMoveAndItsCloseLocks() async throws {
        fees.fails = true
        let vm = try await shieldedForAnUnreadBalance(linkedDuffs: 1_000_000)
        await waitUntil { vm.isFeeFailureDialogPresented }
        XCTAssertTrue(vm.isFeeFailureDialogPresented)
        balances.identityShielded = 2_000_000
        states.deliverEvents()
        await settle()
        XCTAssertEqual(vm.source, .shielded, "no move under the dialog")
        vm.perform(.closeFeeDialog)
        XCTAssertTrue(logged.contains { $0.contains("closing the fee dialog") }, "\(logged)")
        await settle()
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertTrue(announced.isEmpty)
    }

    /// The Current identity changes while Identity Shielded's balance is read: that balance is not the one Send waits
    /// for, nothing moves.
    func testAnIdentityChangeDuringTheBalanceReadMovesNothing() async throws {
        let vm = try await shieldedForAnUnreadBalance()
        balances.holdNextIdentityShieldedRead = true
        balances.identityShielded = 200_000
        states.deliverEvents()
        await waitUntil { balances.isIdentityShieldedReadHeld }
        identity.id = "other"
        balances.releaseIdentityShieldedRead()
        await waitUntil { logged.contains { $0.contains("Current identity changed") } }
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertTrue(announced.isEmpty)
    }

    /// The fee-failure dialog closing on its own (an estimate answered) is no touch: the read it held is asked again.
    func testADialogThatClosesOnItsOwnLetsTheHeldReadMove() async throws {
        fees.fails = true
        let vm = try await shieldedForAnUnreadBalance(linkedDuffs: 1_000_000)
        await waitUntil { vm.isFeeFailureDialogPresented }
        balances.identityShielded = 2_000_000
        states.deliverEvents()
        await settle()
        XCTAssertEqual(vm.source, .shielded, "held by the dialog")
        fees.fails = false
        states.startHold(.shielded)
        states.deliverEvents()
        await waitUntil { vm.state == .sourceNotRead }
        states.endHold(.shielded)
        states.deliverEvents()
        await waitUntil { vm.source == .identityShielded }
        XCTAssertEqual(vm.source, .identityShielded)
        XCTAssertEqual(announced, [Self.switchAnnouncement])
    }

    /// Every touch locks: each action on the screen (through `perform`) and each sheet or picker the flow opens. The
    /// table covers every `SourceTouch`.
    func testEveryTouchKeepsShielded() async throws {
        let actions: [SendUserAction] = [
            .keypad("0"), .max, .continuing, .unit(.fiat), .tryAgain, .closeFeeDialog, .payViaCore,
        ]
        let flowTouches: [SourceTouch] = [ExternalSendFlow.Step.selectSource, .confirm, .lockHeld]
            .compactMap(\.sendTouch)
        XCTAssertEqual(Set(actions.map(\.touch)).union(flowTouches), Set(SourceTouch.allCases),
                       "every touch is reached by an action or a flow step")
        let touches: [(SourceTouch, (SendAmountViewModel) -> Void)] =
            actions.map { action in (action.touch, { $0.perform(action) }) }
            + flowTouches.map { touch in (touch, { $0.lockSource(touch) }) }
        for (touch, act) in touches {
            logged = []
            let vm = try await shieldedForAnUnreadBalance()
            act(vm)
            XCTAssertTrue(logged.contains { $0.contains("stays on shielded, \(touch.logName)") }, "\(touch): \(logged)")
            balances.identityShielded = 200_000
            states.deliverEvents()
            await settle()
            XCTAssertEqual(vm.source, .shielded, "\(touch)")
            vm.close()
        }
        XCTAssertTrue(announced.isEmpty)
    }

    /// A linked amount is no touch: Send moves, and the amount's checks (feature 1's plan, the minimum) run on
    /// Identity Shielded with the amount kept.
    func testALinkedAmountMovesAndIsCheckedOnIdentityShielded() async throws {
        let vm = try await shieldedForAnUnreadBalance(linkedDuffs: 1_000_000)
        await waitUntil { planChecks.calls.last == .shieldedToContact }
        balances.identityShielded = 2_000_000
        states.deliverEvents()
        await waitUntil { vm.source == .identityShielded && planChecks.calls.last == .identityShieldedToContact }
        XCTAssertEqual(vm.source, .identityShielded)
        XCTAssertEqual(vm.amountDuffs, 1_000_000, "the linked amount is kept")
        XCTAssertEqual(planChecks.calls.last, .identityShieldedToContact, "feature 1 checks the new source")
        await waitUntil { vm.isContinueEnabled }
        XCTAssertTrue(vm.isContinueEnabled)

        // Below the minimum: the same refusal on the new source.
        let below = try await shieldedForAnUnreadBalance(linkedDuffs: 100_000)
        balances.identityShielded = 300_000
        states.deliverEvents()
        await waitUntil { below.source == .identityShielded }
        XCTAssertEqual(
            below.amountErrorMessage,
            ContactPaymentMinimum.refusalOnSend(smallestFeeCredits: 114_140_001, to: "Alice Smith"))
        XCTAssertFalse(below.isContinueEnabled)
    }

    /// A Current identity other than the one Send read: its Identity Shielded is not this Send's, nothing moves.
    func testAnotherCurrentIdentityMeanwhileKeepsShielded() async throws {
        let vm = try await shieldedForAnUnreadBalance()
        identity.id = "other"
        balances.identityShielded = 200_000
        states.deliverEvents()
        await waitUntil { logged.contains { $0.contains("Current identity changed") } }
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertTrue(announced.isEmpty)
    }

    /// Send closed while the read runs: nothing moves and nothing more is read.
    func testASendClosedBeforeTheReadLandsMovesNothing() async throws {
        let vm = try await shieldedForAnUnreadBalance()
        balances.holdNextIdentityShieldedRead = true
        balances.identityShielded = 200_000
        states.deliverEvents()
        await waitUntil { balances.isIdentityShieldedReadHeld }
        vm.close()
        let checks = planChecks.calls.count
        balances.releaseIdentityShieldedRead()
        await settle()
        XCTAssertEqual(vm.source, .shielded)
        XCTAssertTrue(announced.isEmpty)
        XCTAssertEqual(planChecks.calls.count, checks, "no estimate after close")
    }

    // MARK: - The minimum on Send (AC-07)

    func testAnAmountNotAboveTheSmallestFeeIsRefusedWithoutAnyPIN() async throws {
        let vm = try makeVM()
        await vm.load()
        await vm.setAmountText("0.0011414")
        XCTAssertEqual(
            vm.amountErrorMessage,
            ContactPaymentMinimum.refusalOnSend(smallestFeeCredits: 114_140_001, to: "Alice Smith"))
        XCTAssertFalse(vm.isContinueEnabled)
        await vm.setAmountText("0.00114142")
        XCTAssertNotEqual(
            vm.amountErrorMessage,
            ContactPaymentMinimum.refusalOnSend(smallestFeeCredits: 114_140_001, to: "Alice Smith"))
    }

    func testAnUnreadableSmallestFeeRefusesNothing() async throws {
        smallestFee = nil
        let vm = try makeVM()
        await vm.load()
        await vm.setAmountText("0.0011414")
        XCTAssertNil(vm.amountErrorMessage)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    // MARK: - Identity Shielded's balance refusals (AC-08)

    func testIdentityShieldedShowsFeatureOnesRefusal() async throws {
        balances.identityShielded = 200_000
        planChecks.outcome = .refusedUnmovableRemainder(.notLargerThanFee)
        let vm = try makeVM()
        await vm.load()
        await vm.setAmountText("0.01")
        XCTAssertEqual(vm.amountErrorMessage, "This balance is not larger than the transfer fee and cannot be moved")
        XCTAssertFalse(vm.isContinueEnabled)
    }

    /// Shielded gives feature 1's explanation too (AC-08).
    func testShieldedShowsFeatureOnesRefusal() async throws {
        balances.identityShielded = nil
        planChecks.outcome = .refusedMissing(5_000_000_000)
        let vm = try makeVM()
        await vm.load()
        XCTAssertEqual(vm.source, .shielded)
        await vm.setAmountText("0.01")
        XCTAssertEqual(vm.amountErrorMessage, IdentityShieldedPlanOutcome.refusedMissing(5_000_000_000).refusalMessage)
        XCTAssertFalse(vm.isContinueEnabled)
    }

    /// Continue waits for feature 1's answer for the amount on screen; an earlier amount's refusal is not shown
    /// meanwhile.
    func testContinueWaitsForTheCheckOfTheAmountOnScreen() async throws {
        planChecks.outcome = .refusedMissing(5_000_000_000)
        let vm = try makeVM()
        await vm.load()
        await vm.setAmountText("0.01")
        XCTAssertNotNil(vm.amountErrorMessage)

        planChecks.outcome = nil
        planChecks.hold = true
        let typing = Task { await vm.setAmountText("0.02") }
        await waitUntil { planChecks.isHeld }
        XCTAssertTrue(planChecks.isHeld)
        XCTAssertNil(vm.amountErrorMessage, "the earlier amount's refusal is gone")
        XCTAssertFalse(vm.isContinueEnabled, "the check of 0.02 has not answered")

        planChecks.release()
        await typing.value
        XCTAssertTrue(vm.isContinueEnabled)
    }

    /// A Max whose plan finds nothing while a hold starts stays a Max: Send says the source is not read, with no
    /// refusal and no amount cleared, and plans the Max when the hold ends.
    func testAMaxNotPlannedWhileAHoldStartsIsPlannedWhenTheHoldEnds() async throws {
        let vm = try makeVM()
        await vm.load()
        let source = vm.source
        await vm.setAmountText("0.01")
        maxPlanner.plan = nil
        maxPlanner.whilePlanning = { [states] in states.startHold(source) }
        await vm.tapMax()
        XCTAssertEqual(vm.state, .sourceNotRead)
        XCTAssertNil(vm.amountErrorMessage)
        states.deliverEvents()
        XCTAssertEqual(vm.state, .sourceNotRead)

        maxPlanner.whilePlanning = nil
        maxPlanner.plan = SendMaxPlan(duffs: 40_000_000, sweepCredits: 40_000_000_500)
        states.endHold(source)
        states.deliverEvents()
        await waitUntil { vm.amountDuffs == 40_000_000 && vm.state == .ready }
        XCTAssertEqual(vm.amountDuffs, 40_000_000, "the Max is planned when the hold ends")
        XCTAssertEqual(vm.state, .ready)
    }

    /// A hold that starts while feature 1 checks the amount: its refusal is not from the source now, so Send says
    /// the source is not read, and checks again when the hold ends.
    func testFeatureOnesRefusalWhileAHoldStartsSaysTheSourceIsNotRead() async throws {
        let vm = try makeVM()
        await vm.load()
        let source = vm.source
        XCTAssertTrue(source == .shielded || source == .identityShielded)
        planChecks.outcome = .refusedMissing(5_000_000_000)
        planChecks.hold = true
        let typing = Task { await vm.setAmountText("0.01") }
        await waitUntil { planChecks.isHeld }
        XCTAssertTrue(planChecks.isHeld)
        states.startHold(source)
        planChecks.hold = false
        planChecks.release()
        await typing.value
        XCTAssertEqual(vm.state, .sourceNotRead)
        XCTAssertNil(vm.amountErrorMessage, "no refusal from a held source")
        XCTAssertFalse(vm.isContinueEnabled)
        states.deliverEvents()

        planChecks.outcome = nil
        states.endHold(source)
        states.deliverEvents()
        await waitUntil { vm.state == .ready }
        XCTAssertEqual(vm.state, .ready, "checked again when the hold ends")
    }

    /// A hold found after a typed amount's check, which ends while Send reads it: the unreadable event, then the
    /// readable one, land during that read, and Send does not stay on «source not read».
    func testAHoldThatEndsAsItIsFoundAfterATypedAmountIsReadAgain() async throws {
        let vm = try makeVM()
        await vm.load()
        let source = vm.source
        planChecks.outcome = .refusedMissing(5_000_000_000)
        planChecks.hold = true
        let typing = Task { await vm.setAmountText("0.01") }
        await waitUntil { planChecks.isHeld }
        XCTAssertTrue(planChecks.isHeld)
        states.startHold(source)
        balances.pauseHeldRead = true
        planChecks.hold = false
        planChecks.release()
        await waitUntil { balances.isHeldReadPaused }
        XCTAssertTrue(balances.isHeldReadPaused)

        // While that read runs: the hold's unreadable event lands, then the hold ends and its readable one lands.
        states.deliverEvents()
        planChecks.outcome = nil
        states.endHold(source)
        states.deliverEvents()
        balances.releaseHeldRead()
        await typing.value
        await waitUntil { vm.state == .ready }
        XCTAssertEqual(vm.state, .ready, "the event that came meanwhile is answered")
        XCTAssertEqual(vm.amountText, "0.01", "the amount is kept")
    }

    /// An amount typed while a pick's read runs finds the source held, and the hold ends while that is read: the
    /// readable event comes then, and the pick's read ends before Send marks the source held. The event is kept for
    /// Send to answer, not used up by that read's end, so Send reads the source again.
    func testAReadableEventThatComesWhileATypedAmountsHoldIsReadIsAnsweredAfterAPicksReadEnds() async throws {
        let vm = try makeVM()
        await vm.load()
        let source = vm.source
        planChecks.outcome = nil
        await vm.setAmountText("0.01")
        planChecks.hold = true
        let picking = Task { await vm.pickSource(source, facts: pickFacts) }
        await waitUntil { planChecks.isHeld }
        XCTAssertTrue(planChecks.isHeld, "the pick's read is in its feature 1 check")

        // A newer amount overtakes the pick's estimate; its check is refused, and the hold read finds it held.
        planChecks.hold = false
        planChecks.outcome = .refusedMissing(5_000_000_000)
        states.startHold(source)
        balances.pauseHeldRead = true
        let typing = Task { await vm.setAmountText("0.02") }
        await waitUntil { balances.isHeldReadPaused }
        XCTAssertTrue(balances.isHeldReadPaused)

        // The hold's unreadable event lands, then the hold ends while it is read: its readable event comes, and the
        // pick's read ends and drains.
        states.deliverEvents()
        planChecks.outcome = nil
        states.endHold(source)
        states.deliverEvents()
        planChecks.release()
        await picking.value

        balances.releaseHeldRead()
        await typing.value
        await waitUntil { vm.state == .ready }
        XCTAssertEqual(vm.state, .ready, "the event is answered once Send marks the source held")
        XCTAssertEqual(vm.amountText, "0.02")
    }

    /// A contact Max with no plan whose feature 1 check fails while a hold starts: no fee failure from the held source;
    /// Send says it is not read.
    func testAnUnplannedMaxWhoseCheckFailsWhileAHoldStartsSaysTheSourceIsNotRead() async throws {
        let vm = try makeVM()
        await vm.load()
        let source = vm.source
        maxPlanner.plan = nil
        planChecks.outcome = nil
        planChecks.hold = true
        let tapping = Task { await vm.tapMax() }
        await waitUntil { planChecks.isHeld }
        XCTAssertTrue(planChecks.isHeld)
        states.startHold(source)
        planChecks.hold = false
        planChecks.release()
        await tapping.value
        XCTAssertEqual(vm.state, .sourceNotRead)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
        states.deliverEvents()
        XCTAssertEqual(vm.state, .sourceNotRead)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
    }

    /// A check a newer amount overtook is dropped: its refusal never shows.
    func testAnOvertakenCheckIsDropped() async throws {
        let vm = try makeVM()
        await vm.load()
        planChecks.outcome = .refusedMissing(5_000_000_000)
        planChecks.hold = true
        let first = Task { await vm.setAmountText("0.01") }
        await waitUntil { planChecks.isHeld }
        planChecks.outcome = nil
        planChecks.hold = false
        await vm.setAmountText("0.02")
        planChecks.release()
        await first.value
        XCTAssertNil(vm.amountErrorMessage)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    func testIdentityShieldedNotReadShowsNoBalanceAndCannotContinue() async throws {
        balances.identityShielded = nil
        let vm = try makeVM()
        await vm.load()
        await vm.pickSource(.identityShielded, facts: pickFacts)
        XCTAssertEqual(vm.source, .identityShielded)
        XCTAssertNil(vm.sourceBalanceText)
        await vm.setAmountText("0.001")
        XCTAssertFalse(vm.isContinueEnabled)
        XCTAssertFalse(vm.isMaxEnabled)
        XCTAssertFalse(vm.isFeeFailureDialogPresented, "not read is not a failure to show")
    }

    // MARK: - Max (AC-06, AC-07)

    /// Max fills the paying account's sweep plan, from either source.
    func testMaxFromEitherSourceFillsTheSweepPlan() async throws {
        maxPlanner.plan = SendMaxPlan(duffs: 40_000_000, sweepCredits: 40_000_000_500)
        for source in [SendSource.shielded, .identityShielded] {
            let vm = try makeVM()
            await vm.load()
            await vm.pickSource(source, facts: pickFacts)
            await vm.tapMax()
            XCTAssertEqual(vm.amountDuffs, 40_000_000, "\(source)")
            XCTAssertTrue(vm.isContinueEnabled, "\(source)")
        }
        XCTAssertEqual(Set(maxPlanner.routes), [.shieldedToContact, .identityShieldedToContact])
    }

    /// A Max not more than the smallest transfer fee is refused before any PIN (AC-07).
    func testAMaxNotAboveTheSmallestFeeIsRefusedOnSend() async throws {
        maxPlanner.plan = SendMaxPlan(duffs: 114_140, sweepCredits: 114_140_001)
        let vm = try makeVM()
        await vm.load()
        await vm.tapMax()
        XCTAssertEqual(
            vm.amountErrorMessage,
            ContactPaymentMinimum.refusalOnSend(smallestFeeCredits: 114_140_001, to: "Alice Smith"))
        XCTAssertFalse(vm.isContinueEnabled)
    }

    /// Back on Send after Confirm found the plan changed, a Max is planned again as Max, never kept as a number
    /// (AC-06, AC-14, OD-20): the contact's return (`.planChanged`), not #1358's not-enough one.
    func testAMaxReturnedToSendIsPlannedAgain() async throws {
        maxPlanner.plan = SendMaxPlan(duffs: 40_000_000, sweepCredits: 40_000_000_500)
        let vm = try makeVM()
        var requests: [SendAmountRequest] = []
        vm.onContinue = { requests.append($0) }
        await vm.load()
        await vm.tapMax()
        maxPlanner.plan = SendMaxPlan(duffs: 30_000_000, sweepCredits: 30_000_000_500)
        await vm.confirmReportedPlanChanged()
        XCTAssertEqual(vm.amountDuffs, 30_000_000)
        XCTAssertNil(vm.amountErrorMessage)
        XCTAssertTrue(vm.isContinueEnabled)
        await vm.proceed()
        XCTAssertEqual(requests.last?.isMax, true)
        XCTAssertEqual(requests.last?.sweepCredits, 30_000_000_500)
    }

    /// A Max the sweep refuses (the notes cannot pay a fee) gives feature 1's reason for the paying account, from
    /// either source, with the typed amount gone: never an empty field with no text (AC-06, AC-07, AC-08).
    func testAMaxTheSweepRefusesShowsFeatureOnesReason() async throws {
        maxPlanner.plan = nil
        let refused = IdentityShieldedPlanOutcome.refusedUnmovableRemainder(.notLargerThanFee)
        let reason = try XCTUnwrap(refused.refusalMessage)
        for source in [SendSource.shielded, .identityShielded] {
            planChecks.outcome = nil
            let vm = try makeVM()
            await vm.load()
            await vm.pickSource(source, facts: pickFacts)
            await vm.setAmountText("0.001")
            planChecks.outcome = refused
            await vm.tapMax()
            XCTAssertEqual(vm.amountErrorMessage, reason, "\(source)")
            XCTAssertEqual(vm.amountText, "", "\(source)")
            XCTAssertFalse(vm.isContinueEnabled, "\(source)")
            XCTAssertFalse(vm.isFeeFailureDialogPresented, "feature 1's reason is not a fee failure, \(source)")
            XCTAssertEqual(planChecks.amounts.last, .sweepAll, "\(source)")
        }
    }

    /// A fee or balance read that fails under any of Send's own refusals (the contact minimum, feature 1's plan
    /// refusal, a Max that cannot be planned) keeps the refusal's message, with no fee Try again under it (SCR-04,
    /// re-review P5). The state is the fee's failure, so only the refusal keeps Try again away.
    func testNoFeeRetryUnderSendsOwnRefusals() async throws {
        let minimum = ContactPaymentMinimum.refusalOnSend(smallestFeeCredits: 114_140_001, to: "Alice Smith")
        let belowMinimum = try makeVM()
        await belowMinimum.load()
        await belowMinimum.setAmountText("0.0011414")
        planChecks.outcome = .refusedMissing(5_000_000_000)
        let planRefused = try makeVM()
        await planRefused.load()
        await planRefused.setAmountText("0.5")
        maxPlanner.plan = nil
        planChecks.outcome = .failed
        planChecks.maxRefusal = .notActiveOnNetwork
        let maxRefused = try makeVM()
        await maxRefused.load()
        await maxRefused.pickSource(.shielded, facts: pickFacts)
        await maxRefused.tapMax()
        let texts: [String: String?] = [
            "minimum": minimum,
            "plan": IdentityShieldedPlanOutcome.refusedMissing(5_000_000_000).refusalMessage,
            "max": ContactPrepareRefusal.notActiveOnNetwork.message(to: "alice"),
        ]
        let screens: [String: SendAmountViewModel] = ["minimum": belowMinimum, "plan": planRefused, "max": maxRefused]
        for (name, vm) in screens {
            let text: String? = texts[name].flatMap { $0 }
            XCTAssertEqual(vm.amountErrorMessage, text, name)
            vm.confirmReportedFeeFailure()
            vm.dismissFeeFailureDialog()
            XCTAssertEqual(vm.state, .feeFailed, name)
            XCTAssertEqual(vm.amountErrorMessage, text, name)
            XCTAssertFalse(vm.isFeeRetryOffered, name)
        }
    }

    /// A Max the SDK cannot plan because private payments to contacts are not active on this network gives that
    /// reason, with no retry, from either source: never the fee failure's Try again loop (AC-17, OD-18).
    func testAMaxOnANetworkWherePaymentsAreNotActiveSaysSo() async throws {
        maxPlanner.plan = nil
        planChecks.outcome = .failed
        planChecks.maxRefusal = .notActiveOnNetwork
        for source in [SendSource.shielded, .identityShielded] {
            let vm = try makeVM()
            await vm.load()
            await vm.pickSource(source, facts: pickFacts)
            await vm.tapMax()
            XCTAssertEqual(
                vm.amountErrorMessage, ContactPrepareRefusal.notActiveOnNetwork.message(to: "alice"), "\(source)")
            XCTAssertNotEqual(vm.state, .feeFailed, "\(source)")
            XCTAssertFalse(vm.isFeeFailureDialogPresented, "\(source)")
            XCTAssertFalse(vm.isFeeRetryOffered, "\(source)")
            XCTAssertFalse(vm.isContinueEnabled, "\(source)")
            XCTAssertEqual(vm.amountText, "", "\(source)")
        }
    }

    /// A contact refusal on the line decides Try again first, whatever the state: with Shielded at 0 and a Max that
    /// found nothing with a reason (`.maxUnavailable`), Try again shows only under a Continue refusal the next Continue
    /// can clear.
    func testAContactRefusalDecidesTryAgainAlsoWhenTheLineReadsMaxUnavailable() async throws {
        balances.shielded = 0
        maxPlanner.plan = nil
        maxPlanner.unavailableReason = "Nothing to send."
        let vm = try makeVM()
        await vm.load()
        await vm.pickSource(.shielded, facts: pickFacts)
        await vm.tapMax()
        XCTAssertEqual(vm.state, .maxUnavailable)
        XCTAssertTrue(vm.isFeeRetryOffered, "no contact refusal: the Max lookup's own Try again")

        for refusal in [ContactPrepareRefusal.earlierPaymentMayArrive, .usernameMoved, .nameGone,
                        .notActiveOnNetwork] {
            XCTAssertFalse(refusal.canContinue, "\(refusal)")
            vm.confirmReportedContactRefusal(refusal)
            XCTAssertEqual(vm.state, .maxUnavailable, "\(refusal)")
            XCTAssertEqual(vm.amountErrorMessage, refusal.message(to: "alice"), "\(refusal)")
            XCTAssertFalse(vm.isFeeRetryOffered, "\(refusal)")
        }

        for refusal in [ContactPrepareRefusal.couldNotBeChecked, .notPublished] {
            XCTAssertTrue(refusal.canContinue, "\(refusal)")
            vm.confirmReportedContactRefusal(refusal)
            XCTAssertEqual(vm.state, .maxUnavailable, "\(refusal)")
            XCTAssertTrue(vm.isFeeRetryOffered, "\(refusal)")
        }
    }

    /// A Max neither planned nor explained is the fee failure, with Try again, which plans it again.
    func testAMaxNeitherPlannedNorExplainedIsAFeeFailureWithTryAgain() async throws {
        maxPlanner.plan = nil
        planChecks.outcome = .failed
        let vm = try makeVM()
        await vm.load()
        await vm.tapMax()
        XCTAssertEqual(vm.state, .feeFailed)
        XCTAssertTrue(vm.isFeeFailureDialogPresented)
        XCTAssertFalse(vm.isContinueEnabled)

        // A refusal Continue could help is no reason why the Max has no plan: still the fee failure.
        vm.confirmReportedContactRefusal(.couldNotBeChecked)
        await vm.retryFee()
        XCTAssertEqual(vm.state, .feeFailed)

        maxPlanner.plan = SendMaxPlan(duffs: 40_000_000, sweepCredits: 40_000_000_500)
        await vm.retryFee()
        XCTAssertEqual(vm.amountDuffs, 40_000_000)
        // The planned Max can go on: the earlier refusal was about the Max's old number.
        XCTAssertEqual(vm.state, .ready)
        XCTAssertTrue(vm.isContinueEnabled)
        XCTAssertNil(vm.amountErrorMessage)
    }

    /// Send's own reason why a Max has no plan holds only while it has none: once the Max is planned, the payment can
    /// go on, from either source (AC-06, AC-17).
    func testAMaxPlannedAfterSendsNotActiveReasonCanContinue() async throws {
        for source in [SendSource.shielded, .identityShielded] {
            maxPlanner.plan = nil
            planChecks.outcome = .failed
            planChecks.maxRefusal = .notActiveOnNetwork
            let vm = try makeVM()
            await vm.load()
            await vm.pickSource(source, facts: pickFacts)
            await vm.tapMax()
            XCTAssertEqual(
                vm.amountErrorMessage, ContactPrepareRefusal.notActiveOnNetwork.message(to: "alice"), "\(source)")

            // The network is still not active for the SDK's own check: a planned Max is not asked it.
            maxPlanner.plan = SendMaxPlan(duffs: 40_000_000, sweepCredits: 40_000_000_500)
            let asked = planChecks.maxRefusalCalls
            await vm.tapMax()
            XCTAssertEqual(planChecks.maxRefusalCalls, asked, "\(source)")
            XCTAssertEqual(vm.amountDuffs, 40_000_000, "\(source)")
            XCTAssertEqual(vm.state, .ready, "\(source)")
            XCTAssertTrue(vm.isContinueEnabled, "\(source)")
            XCTAssertNil(vm.amountErrorMessage, "\(source)")
        }
    }

    /// An empty field whose Max found no plan is not a Max another source plans, as on every route: picking the other
    /// source leaves the field empty with no reason carried over; a Max tapped there asks again and gives the same
    /// reason, Continue off (AC-17).
    func testPickingAnotherSourceAfterANotActiveMaxAsksAgainOnlyOnItsOwnMax() async throws {
        for (first, other) in [(SendSource.shielded, SendSource.identityShielded), (.identityShielded, .shielded)] {
            maxPlanner.plan = nil
            planChecks.outcome = .failed
            planChecks.maxRefusal = .notActiveOnNetwork
            let vm = try makeVM()
            await vm.load()
            await vm.pickSource(first, facts: pickFacts)
            await vm.tapMax()
            XCTAssertEqual(
                vm.amountErrorMessage, ContactPrepareRefusal.notActiveOnNetwork.message(to: "alice"), "\(first)")

            let planned = maxPlanner.routes.count
            await vm.pickSource(other, facts: pickFacts)
            XCTAssertEqual(vm.source, other)
            XCTAssertEqual(maxPlanner.routes.count, planned, "no Max planned on \(other)")
            XCTAssertNil(vm.amountErrorMessage, "\(other)")
            XCTAssertEqual(vm.amountText, "", "\(other)")
            XCTAssertFalse(vm.isContinueEnabled, "\(other)")

            let asked = planChecks.maxRefusalCalls
            await vm.tapMax()
            XCTAssertEqual(maxPlanner.routes.last, other == .shielded ? .shieldedToContact : .identityShieldedToContact,
                           "\(other)")
            XCTAssertGreaterThan(planChecks.maxRefusalCalls, asked, "\(other)")
            XCTAssertEqual(
                vm.amountErrorMessage, ContactPrepareRefusal.notActiveOnNetwork.message(to: "alice"), "\(other)")
            XCTAssertNotEqual(vm.state, .feeFailed, "\(other)")
            XCTAssertFalse(vm.isContinueEnabled, "\(other)")
            XCTAssertFalse(vm.isFeeFailureDialogPresented, "\(other)")
        }
    }

    /// Send's own reason why a Max has no plan is gone as soon as an amount is typed, before that amount's checks
    /// answer; the typed amount can then go on, from either source (AC-17).
    func testATypedAmountDropsSendsNotActiveReasonAtOnce() async throws {
        for source in [SendSource.shielded, .identityShielded] {
            maxPlanner.plan = nil
            planChecks.outcome = .failed
            planChecks.maxRefusal = .notActiveOnNetwork
            let vm = try makeVM()
            await vm.load()
            await vm.pickSource(source, facts: pickFacts)
            await vm.tapMax()
            XCTAssertEqual(
                vm.amountErrorMessage, ContactPrepareRefusal.notActiveOnNetwork.message(to: "alice"), "\(source)")

            planChecks.hold = true
            let typing = Task { await vm.setAmountText("0.01") }
            await waitUntil { planChecks.isHeld }
            XCTAssertTrue(planChecks.isHeld, "\(source)")
            XCTAssertNil(vm.amountErrorMessage, "the typed amount is no Max: \(source)")
            planChecks.hold = false
            planChecks.release()
            await typing.value
            XCTAssertEqual(vm.state, .ready, "\(source)")
            XCTAssertTrue(vm.isContinueEnabled, "\(source)")
            XCTAssertNil(vm.amountErrorMessage, "\(source)")
        }
    }

    /// A Max that cannot be planned again after a return to Send gives feature 1's reason, not #1358's fee dialog.
    func testAMaxThatCannotBePlannedAgainOnReturnShowsFeatureOnesReason() async throws {
        maxPlanner.plan = SendMaxPlan(duffs: 40_000_000, sweepCredits: 40_000_000_500)
        let vm = try makeVM()
        await vm.load()
        await vm.tapMax()
        maxPlanner.plan = nil
        let refused = IdentityShieldedPlanOutcome.refusedUnmovableRemainder(.splitBelowFee)
        planChecks.outcome = refused
        await vm.confirmReportedPlanChanged()
        XCTAssertEqual(vm.amountErrorMessage, refused.refusalMessage)
        XCTAssertEqual(vm.amountText, "", "no earlier Max number is left that no plan backs")
        XCTAssertEqual(vm.amountDuffs, 0)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
        XCTAssertFalse(vm.isContinueEnabled)
        XCTAssertEqual(planChecks.amounts.last, .sweepAll)
    }

    // MARK: - Source not read (SCR-04)

    /// An unread Shielded balance is «—», not a fee that failed: no dialog, no Try again.
    func testShieldedNotReadShowsNoBalanceNotAFeeFailure() async throws {
        balances.identityShielded = nil
        balances.shielded = nil
        let vm = try makeVM()
        await vm.load()
        await vm.setAmountText("0.01")
        XCTAssertEqual(vm.state, .sourceNotRead)
        XCTAssertNil(vm.sourceBalanceText)
        XCTAssertFalse(vm.isContinueEnabled)
        XCTAssertFalse(vm.isFeeFailureDialogPresented)
        XCTAssertNil(vm.amountErrorMessage)
    }

    /// Once the source's balance can be read, Send reads it again without a new pick.
    func testASourceNotReadIsReadAgainOnceItCanBe() async throws {
        balances.identityShielded = nil
        balances.shielded = nil
        let vm = try makeVM()
        await vm.load()
        await vm.pickSource(.identityShielded, facts: pickFacts)
        await vm.setAmountText("0.001")
        XCTAssertEqual(vm.state, .sourceNotRead)

        let reads = balances.identityShieldedReads
        balances.shielded = 30_000_000
        balances.identityShielded = 200_000
        states.deliverEvents()
        await waitUntil { vm.sourceBalanceText != nil }
        // A re-read runs in a Task of its own: counted once the source's own read showed, not right after the event.
        XCTAssertEqual(balances.identityShieldedReads, reads + 1, "another source's balance reads nothing")
        XCTAssertEqual(vm.sourceBalanceText, UInt64(200_000).formattedDashAmount)
        XCTAssertEqual(vm.amountDuffs, 100_000, "the amount is kept")
    }

    /// The readable event: a held Shielded is not readable, as a held Identity Shielded is not; the hold's end makes
    /// it readable. Send reading it again on the event: `SendAmountViewModelTests`.
    func testAHeldShieldedTurnsReadableOnlyWhenTheHoldEnds() {
        let balance = CurrentValueSubject<ShieldedBalanceState, Never>(.refreshed(700))
        let holds = CurrentValueSubject<ShieldedHoldState, Never>(ShieldedHoldState(
            held: [0: ShieldedBalanceHold(reason: .awaitingScan, since: Date(timeIntervalSince1970: 1))],
            shieldedReconciling: false))
        let identity = CurrentValueSubject<IdentityShieldedState, Never>(.held(expected: 5))
        var events: [SourceReadability] = []
        let cancellable = SendAmountViewModel.sourceReadability(
            shielded: balance.eraseToAnyPublisher(), holds: holds.eraseToAnyPublisher(),
            identityShielded: identity.eraseToAnyPublisher()
        ).sink { events.append($0) }

        let shieldedHeld = SourceReadability(source: .shielded, isReadable: false)
        let identityHeld = SourceReadability(source: .identityShielded, isReadable: false)
        XCTAssertEqual(events, [shieldedHeld, identityHeld], "both held: neither is readable")
        holds.send(.none)
        XCTAssertEqual(events.last, SourceReadability(source: .shielded, isReadable: true))
        identity.send(.available(5))
        XCTAssertEqual(events.last, SourceReadability(source: .identityShielded, isReadable: true))
        XCTAssertEqual(events.count, 4)
        cancellable.cancel()
    }

    /// The balance turns readable while Send is still reading it (a cold start): Send reads it again once that read
    /// ends, instead of staying on «source not read» (SCR-04).
    func testABalanceThatTurnsReadableDuringItsReadIsReadAgain() async throws {
        balances.identityShielded = nil
        balances.shielded = nil
        // Load reads Shielded for the pair facts, then as the starting source: the second read is held.
        balances.holdShieldedRead = 2
        let vm = try makeVM()
        let loading = Task { await vm.load() }
        await waitUntil { balances.isHeld }
        XCTAssertTrue(balances.isHeld)
        balances.shielded = 30_000_000
        states.deliverEvents()
        balances.release()
        await loading.value
        await waitUntil { vm.sourceBalanceText != nil }
        XCTAssertEqual(vm.sourceBalanceText, UInt64(30_000_000).formattedDashAmount)
    }

    /// A read a newer one overtook does not take the readable event the newer read needs: the event arrives during
    /// the newer read, the overtaken read ends first, and the newer one still reads again (SCR-04).
    func testAnOvertakenReadLeavesTheReadableEventToTheCurrentRead() async throws {
        balances.identityShielded = nil
        balances.shielded = nil
        let vm = try makeVM()
        await vm.load()
        XCTAssertEqual(vm.state, .sourceNotRead)
        let first = balances.shieldedReads + 1
        balances.heldShieldedReads = [first, first + 1]
        let overtaken = Task { await vm.pickSource(.shielded, facts: pickFacts) }
        await waitUntil { balances.isHeld(first) }
        let current = Task { await vm.pickSource(.shielded, facts: pickFacts) }
        await waitUntil { balances.isHeld(first + 1) }
        XCTAssertTrue(balances.isHeld(first + 1))

        balances.shielded = 30_000_000
        states.deliverEvents()
        balances.release(first)
        await overtaken.value
        balances.release(first + 1)
        await current.value
        await waitUntil { vm.sourceBalanceText != nil }
        XCTAssertEqual(vm.sourceBalanceText, UInt64(30_000_000).formattedDashAmount)
    }

    /// A load a pick overtook does not take the readable event the pick's read needs: the event arrives while both
    /// reads run, the load ends first, and the picked source is still read again (SCR-04).
    func testALoadAPickOvertookLeavesTheReadableEventToThePick() async throws {
        balances.identityShielded = nil
        balances.shielded = nil
        // Load reads Shielded for the pair facts, then as the starting source (read 2); the pick reads it as read 3.
        balances.heldShieldedReads = [2, 3]
        let vm = try makeVM()
        let loading = Task { await vm.load() }
        await waitUntil { balances.isHeld(2) }
        XCTAssertTrue(balances.isHeld(2))
        let picking = Task { await vm.pickSource(.shielded, facts: pickFacts) }
        await waitUntil { balances.isHeld(3) }
        XCTAssertTrue(balances.isHeld(3))

        balances.shielded = 30_000_000
        states.deliverEvents()
        balances.release(2)
        await loading.value
        balances.release(3)
        await picking.value
        await waitUntil { vm.sourceBalanceText != nil }
        XCTAssertEqual(vm.sourceBalanceText, UInt64(30_000_000).formattedDashAmount)
    }

    /// Another source's readable event during the same read does not displace the event of the source on screen.
    func testAnotherSourcesReadableEventDoesNotDisplaceTheCurrentOne() async throws {
        balances.identityShielded = nil
        balances.shielded = nil
        let vm = try makeVM()
        await vm.load()
        XCTAssertEqual(vm.state, .sourceNotRead)
        let next = balances.shieldedReads + 1
        balances.holdShieldedRead = next
        let retrying = Task { await vm.pickSource(.shielded, facts: pickFacts) }
        await waitUntil { balances.isHeld(next) }
        XCTAssertTrue(balances.isHeld(next))

        balances.shielded = 30_000_000
        balances.identityShielded = 10_000
        states.deliverEvents()
        balances.release(next)
        await retrying.value
        await waitUntil { vm.sourceBalanceText != nil }
        XCTAssertEqual(vm.sourceBalanceText, UInt64(30_000_000).formattedDashAmount)
    }

    /// Another source's refusal is gone as soon as the source changes, not when the new source's read ends.
    func testAnotherSourcesRefusalIsGoneOnceTheSourceChanges() async throws {
        planChecks.outcome = .refusedMissing(5_000_000)
        let vm = try makeVM()
        await vm.load()
        XCTAssertEqual(vm.source, .identityShielded)
        await vm.setAmountText("0.01")
        XCTAssertNotNil(vm.amountErrorMessage)
        balances.holdShieldedRead = balances.shieldedReads + 1
        let picking = Task { await vm.pickSource(.shielded, facts: pickFacts) }
        await waitUntil { balances.isHeld }
        XCTAssertTrue(balances.isHeld)
        XCTAssertNil(vm.amountErrorMessage, "Identity Shielded's refusal is not Shielded's")
        balances.release()
        await picking.value
    }

    /// A Max is a new amount: a Continue refusal that Continue could help does not stay over it.
    func testAMaxClearsAContinuableRefusal() async throws {
        maxPlanner.plan = SendMaxPlan(duffs: 40_000_000, sweepCredits: 40_000_000_500)
        let vm = try makeVM()
        await vm.load()
        await vm.setAmountText("0.01")
        vm.confirmReportedContactRefusal(.couldNotBeChecked)
        XCTAssertEqual(vm.amountErrorMessage, ContactPrepareRefusal.couldNotBeChecked.message(to: "alice"))
        await vm.tapMax()
        XCTAssertNil(vm.amountErrorMessage)
        XCTAssertTrue(vm.isContinueEnabled)
    }

    // MARK: - The To card (SCR-04)

    /// The privacy line is Confirm's alone: Send shows no note for a contact.
    func testTheToCardNamesTheContactAndItsUsernameWithoutAPrivacyLine() throws {
        let vm = try makeVM()
        guard case .custom(let shown, _) = vm.destinationIcon,
              case .custom(let shield, _) = DashIcon.Features.shield.source else { return XCTFail("not a named icon") }
        XCTAssertEqual(shown, shield, "the To item has the shield icon")
        XCTAssertEqual(vm.destinationLabel, "Alice Smith")
        XCTAssertEqual(vm.shortAddress, "alice")
        XCTAssertNil(vm.destinationNote)
    }

    /// The name and the username each get the card's full width, so neither breaks mid-word: the
    /// username is the To item's subtitle, and the item has no trailing text.
    func testTheToCardShowsTheUsernameUnderTheNameWithNoTrailingText() throws {
        let vm = try makeVM()
        XCTAssertEqual(vm.toCardSubtitle, "alice")
        XCTAssertNil(vm.toCardTrailingText)
    }

    /// A contact with no name of its own: the To card's title is «Identity Shielded» and its subtitle the username
    /// (SCR-04, QA Q1); a contact with a name keeps its name, and the username under it is shown without «@» too
    /// (MO-1239 AC-3).
    func testTheToCardNamesAContactWithNoNameOfItsOwnIdentityShielded() throws {
        let unnamed = try XCTUnwrap(ContactTarget(contact: ContactItem.fixture(
            idByte: 0xC1, relationship: .established, username: "ross11123.dash",
            createdAt: Date(timeIntervalSince1970: 1))))
        XCTAssertEqual(SendAmountViewModel.label(of: Destination(contact: unnamed)), "Identity Shielded")
        XCTAssertEqual(SendAmountViewModel.shortAddress(of: Destination(contact: unnamed)), "ross11123")

        let named = try XCTUnwrap(ContactTarget(contact: ContactItem.fixture(
            idByte: 0xC1, relationship: .established, username: "ross11123", alias: "Ross",
            createdAt: Date(timeIntervalSince1970: 1))))
        XCTAssertEqual(SendAmountViewModel.label(of: Destination(contact: named)), "Ross")
        XCTAssertEqual(SendAmountViewModel.shortAddress(of: Destination(contact: named)), "ross11123")
    }

    /// An alias or a profile display name that only repeats the username (case, surrounding spaces, a leading «@»
    /// and «.dash» aside) is not a name of the contact's own: the To card reads the other name when there is one,
    /// else «Identity Shielded» over the username, never the username twice (QA Q1, owner 2026-12-12).
    func testAContactWhoseNameRepeatsItsUsernameIsNamedIdentityShielded() throws {
        let repeats: [(alias: String?, profileName: String?)] = [
            (nil, "ross11123"), (nil, "Ross11123"), (nil, " ross11123 "), (nil, "ross11123.dash"), ("ROSS11123", nil),
            (nil, "@ross11123"), (nil, "Ross11123.DASH"), ("@Ross11123.Dash", nil), ("ross11123", "ross11123"),
        ]
        for (alias, profileName) in repeats {
            let target = try XCTUnwrap(ContactTarget(contact: ContactItem.fixture(
                idByte: 0xC1, relationship: .established, username: "ross11123.dash", profileDisplayName: profileName,
                alias: alias, createdAt: Date(timeIntervalSince1970: 1))))
            XCTAssertNil(target.ownName, "\(String(describing: alias)) \(String(describing: profileName))")
            XCTAssertEqual(SendAmountViewModel.label(of: Destination(contact: target)), "Identity Shielded")
            XCTAssertEqual(SendAmountViewModel.shortAddress(of: Destination(contact: target)), "ross11123")
        }

        let other = try XCTUnwrap(ContactTarget(contact: ContactItem.fixture(
            idByte: 0xC1, relationship: .established, username: "ross11123.dash", profileDisplayName: "ross1112",
            createdAt: Date(timeIntervalSince1970: 1))))
        XCTAssertNotNil(other.ownName)
        XCTAssertEqual(SendAmountViewModel.label(of: Destination(contact: other)), "ross1112")
        XCTAssertEqual(SendAmountViewModel.shortAddress(of: Destination(contact: other)), "ross11123")

        // An alias that only repeats the username gives way to a profile display name of the contact's own.
        let profileNamed = try XCTUnwrap(ContactTarget(contact: ContactItem.fixture(
            idByte: 0xC1, relationship: .established, username: "ross11123.dash", profileDisplayName: "Ross Smith",
            alias: "ross11123", createdAt: Date(timeIntervalSince1970: 1))))
        XCTAssertEqual(SendAmountViewModel.label(of: Destination(contact: profileNamed)), "Ross Smith")
        XCTAssertEqual(SendAmountViewModel.shortAddress(of: Destination(contact: profileNamed)), "ross11123")
    }

    /// A username held with its «.dash» is shown without it on the To card (SCR-04).
    func testTheToCardShowsTheUsernameWithoutItsDashSuffix() throws {
        let contact = ContactItem.fixture(idByte: 0xC1, relationship: .established, username: "alice.dash",
                                          alias: "Alice Smith", createdAt: Date(timeIntervalSince1970: 1))
        let target = try XCTUnwrap(ContactTarget(contact: contact))
        XCTAssertEqual(SendAmountViewModel.shortAddress(of: Destination(contact: target)), "alice")
    }
}
#endif
