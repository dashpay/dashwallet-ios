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
import Foundation
import SwiftDashSDK

/// One internal transfer, described completely enough to execute without the
/// screen that asked for it.
struct InternalTransferRequest: Equatable {
    enum Kind: Equatable {
        case route(InternalTransferRoute)
        case identityTopUp(IdentityTopUpTransfer)
        case identityWithdrawal(IdentityWithdrawalTransfer)
    }

    let kind: Kind
    let amountDuffsUnsigned: UInt64
    let creditsAmount: UInt64
    /// `.coreToPlatform` only: the L1 asset-lock value — the recipient amount
    /// plus the funding reserve that rides on top of it. Resolved by
    /// `InternalTransferViewModel.coreToPlatformLockValueDuffs` and FROZEN
    /// here at Continue: the coordinator executes this number verbatim and
    /// never recomputes the reserve, so the Total the user confirmed is
    /// exactly the lock that is broadcast. `nil` fails the transfer closed.
    let coreToPlatformLockDuffs: UInt64?
    /// Core-funded routes: the asset lock's miner fee the user confirmed,
    /// passed to the SDK as the lock's fee ceiling. `nil` fails the transfer
    /// closed.
    var coreAssetLockFeeDuffs: UInt64? = nil
    /// Shielded reverse routes only: execute the note-aware Max plan.
    let isFullShieldedSweep: Bool
    /// Frozen with the submitted amount, so a capacity refresh only rewrites
    /// a figure the user derived with Max.
    let platformShieldAmountWasMax: Bool
    var coreShieldedDrain: CoreShieldedDrainConfirmation? = nil
}

/// Runs an internal transfer and outlives whatever presented it.
///
/// The executors used to be `@StateObject`s on the confirm sheet, which tied a
/// live transfer to that sheet's lifetime: dismissing it deallocated the
/// coordinator and cancelled the task mid-flight. For a Core-funded route that
/// can strand an asset lock that was already committed on chain — the exact
/// case the retry path exists to recover from. Nothing about executing a
/// transfer belongs to a view, so none of it lives in one any more.
///
/// A shared instance rather than an injected one (against the usual
/// preference) because the point is precisely to be reachable after the view
/// that started the work is gone. One transfer at a time: the screen offers no
/// way to start a second while the first is in flight.
@MainActor
final class InternalTransferRunner: ObservableObject {

    static let shared = InternalTransferRunner()

    /// The one lifecycle callers render from, whichever executor is running.
    /// `submittedUnconfirmed` also covers an identity top-up with an unknown result.
    enum Phase: Equatable {
        case idle
        case inFlight
        case success
        case submittedUnconfirmed
        case failed(String)
    }

    /// A Platform shield whose capacity moved under the submitted amount. Not
    /// a failure to show but an amount to re-derive.
    struct PlatformShieldCapacityChange: Equatable {
        let maxShieldableCredits: UInt64?
        let submittedAmountWasMax: Bool
    }

    /// What `start` settled, for the surface that asked for the transfer.
    enum StartOutcome: Equatable {
        /// Authorized and handed off. The transfer is running.
        case started
        /// Another transfer is still in flight; nothing was started.
        case busy
        /// The user backed out of the PIN prompt, or it failed. Not an error
        /// state — the caller returns to what it was showing.
        case notAuthorized
        /// The transfer's asset lock would need more inputs than the network
        /// accepts. Refused before the PIN prompt; the caller offers
        /// `CoreCoinConsolidationSheet` for this lock.
        case needsCoinConsolidation(AssetLockInputLimit.Check)
        /// A removal is reloading the wallet, so a transfer from the Dash
        /// Wallet balance would only be refused. Refused before the PIN
        /// prompt; the notice says why.
        case walletReloading
    }

    @Published private(set) var phase: Phase = .idle

    /// What a started transfer came to, for a form that stays on screen after
    /// handing it off.
    enum Settlement: Equatable {
        /// Nothing was spent: the executor declined, or refused the amount
        /// before any spend call (the Platform shield capacity moved under
        /// it, the lock needs more inputs than the network accepts).
        case sentNothing
        /// Sent, or it may have been: funds may have moved.
        case mayHaveSent
    }

    /// The outcome of the transfer `start` last started; nil until it is
    /// known. Set once the phase, the notice and the capacity change of that
    /// outcome are all set, and kept until the next transfer starts, so a form
    /// that subscribes after `start` returned still reads it.
    @Published private(set) var lastSettlement: Settlement?
    /// Set while the transfer `start` started has no settlement yet.
    private var awaitsSettlement = false
    @Published private(set) var platformShieldCapacityChange: PlatformShieldCapacityChange?
    /// What to tell the user, for whoever is on screen when it happens.
    ///
    /// The confirm sheet closes as soon as the transfer starts, so the
    /// outcome arrives with nothing of the transfer's own left on screen —
    /// this is how it reaches the surface the user actually landed on.
    /// Cleared by that surface once shown — except a failure, which stays
    /// until the user closes it or the next transfer replaces it.
    @Published var notice: Notice? {
        didSet { noticeRaisedAt = notice == nil ? nil : Date() }
    }

    /// When the current notice was raised.
    ///
    /// The toast lives on `HomeView`, and a notice raised while the user is
    /// elsewhere stays set until something clears it. Without a timestamp the
    /// next appearance of that screen would announce a progress or success
    /// notice from an arbitrary time ago as if it had just happened. A failure
    /// is exempt: it is shown whenever the user next arrives, until closed.
    private(set) var noticeRaisedAt: Date?

    /// The things worth saying, in the order they can happen.
    enum Notice: Equatable {
        case started
        /// A second transfer asked to start while the first is still running.
        /// The runner takes one at a time, and refusing silently would look
        /// like Confirm did nothing.
        case busy
        case succeeded
        /// Accepted by the network but not yet confirmed — a shielded spend
        /// whose receipt has not landed.
        case submitted
        case drainPending
        case failed(String)
        /// The transfer's asset lock would need more inputs than the network
        /// accepts. Drawn as `CoreCoinConsolidationSheet`, not a toast.
        case needsCoinConsolidation(AssetLockInputLimit.Check)
        /// The outcome of a reviewed Shielded <-> Identity Shielded transfer.
        case identityShielded(IdentityShieldedReviewViewModel.Notice)

        /// A failure stays up until the user closes it: its reason is the one
        /// thing the history will not show.
        var isFailure: Bool {
            switch self {
            case .failed, .identityShielded(.failed):
                return true
            case .started, .busy, .succeeded, .submitted, .drainPending, .needsCoinConsolidation,
                 .identityShielded(.done), .identityShielded(.stillConfirming), .identityShielded(.busy):
                return false
            }
        }

        /// The lock to offer combining coins for, when this notice is that offer.
        var coinConsolidationCheck: AssetLockInputLimit.Check? {
            if case .needsCoinConsolidation(let check) = self { return check }
            return nil
        }

        /// How much longer this notice stays up, given when it was raised.
        ///
        /// `nil` means no timer at all — a failure waits for the user. Zero
        /// means its time is already spent: a notice raised while its screen
        /// was away has lived its life unseen, and announcing it now would
        /// date-stamp an old outcome as current. Anything still inside its
        /// window is shown for the rest of that window.
        func remainingDisplayTime(raisedAt: Date?, now: Date, duration: TimeInterval) -> TimeInterval? {
            // The coin-combining offer waits for the user like a failure.
            guard !isFailure, coinConsolidationCheck == nil else { return nil }
            let age = raisedAt.map { now.timeIntervalSince($0) } ?? 0
            return max(0, duration - age)
        }
    }

    /// Whether closing the toast drawn for `dismissed` clears `current`.
    /// Only the notice that toast was drawn for — a newer outcome must not be
    /// swept away by a stale tap.
    nonisolated static func dismissal(of dismissed: Notice, clears current: Notice?) -> Bool {
        current == dismissed
    }

    private let coordinator: ShieldedTransferCoordinator
    private let withdrawExecutor = IdentityWithdrawViewModel()
    private let authorizer = DWIdentityAuthorizer()
    private var cancellables = Set<AnyCancellable>()
    private var request: InternalTransferRequest?
    /// Held across the authorization gate, which is the window `phase` cannot
    /// cover: it is still `.idle` while the PIN prompt is up.
    private var isAwaitingAuthorization = false
    private var isCoreDrainRecovery = false

    /// Private: one transfer at a time holds only while every Internal Transfer route and the Identity Shielded
    /// review go through `shared` (ADR-0123), whose coordinator also sends the review (`sendReviewedPlan(_:)`).
    private convenience init() {
        self.init(coordinator: ShieldedTransferCoordinator())
    }

    #if DEBUG
    /// A runner over a test's coordinator. Not compiled into a release build.
    static func makeForTesting(coordinator: ShieldedTransferCoordinator) -> InternalTransferRunner {
        InternalTransferRunner(coordinator: coordinator)
    }
    #endif

    private init(coordinator: ShieldedTransferCoordinator) {
        self.coordinator = coordinator
        coordinator.$phase
            .sink { [weak self] routePhase in
                self?.apply(routePhase)
            }
            .store(in: &cancellables)
    }

    /// Takes the transfer at the moment the user confirms it, not when the
    /// sheet is built.
    ///
    /// Everything here publishes, and an earlier version armed the runner from
    /// the confirm view model's `init` — which SwiftUI runs inside
    /// `StateObject(wrappedValue:)`, i.e. during a view update. That is the
    /// "Publishing changes from within view updates" warning: three of them,
    /// since `coordinator.reset()` fed the phase sink as well. A tap is not a
    /// view update, so taking the request here removes the whole class of it.
    ///
    /// Authorization is awaited HERE, before anything is handed to an
    /// executor, and that is the whole reason this is `async`: the PIN prompt
    /// has to be answered while the confirm sheet is still up. The executors
    /// each raise the same gate from inside work that outlives that sheet, so
    /// leaving it to them meant the sheet closed first and the user met the
    /// prompt on whatever screen they landed on. `preauthorized` below is what
    /// keeps that inner gate from asking a second time.
    func start(_ request: InternalTransferRequest) async -> StartOutcome {
        guard phase != .inFlight, !isAwaitingAuthorization else {
            notice = .busy
            return .busy
        }

        // Counted before the gate, as the coordinator counts its own call: a
        // transfer from the Dash Wallet balance started during a removal's
        // reload is refused without a PIN prompt, and no removal is admitted
        // while the prompt is up. Held until the executor finishes (`run`).
        let holdsFundingCall = Self.countsAsFundingCall(request.kind)
        if holdsFundingCall {
            guard ShieldedAssetLocksInFlight.shared.beginFundingCall() else {
                notice = .failed(ShieldedAssetLocksInFlight.walletReloadingMessage)
                return .walletReloading
            }
        }

        // Before the gate: a lock over the input limit is never built, so it
        // asks for no PIN (`AssetLockInputPolicy`).
        if let check = Self.assetLockInputCheck(for: request),
           AssetLockInputLimit.verdict(for: check) == .needsConsolidation {
            if holdsFundingCall { ShieldedAssetLocksInFlight.shared.endFundingCall() }
            return .needsCoinConsolidation(check)
        }

        // Claimed BEFORE the gate, not after. `phase` only becomes `.inFlight`
        // once an executor is running, and the PIN prompt sits in between —
        // three entry points build a transfer screen against this one shared
        // runner, so a second Confirm during that window passed the phase guard
        // and would have started a second transfer behind the first prompt.
        isAwaitingAuthorization = true
        defer { isAwaitingAuthorization = false }

        do {
            try await authorizer.authorize()
        } catch {
            // Both backing out and a failed prompt leave the caller where it
            // was — the prompt itself has already said whatever there was to
            // say, and nothing has been started to report on.
            if holdsFundingCall { ShieldedAssetLocksInFlight.shared.endFundingCall() }
            return .notAuthorized
        }

        // Clear what the previous transfer left, so this one is not read
        // through its outcome.
        self.request = request
        phase = .idle
        platformShieldCapacityChange = nil
        coordinator.reset()

        // Claimed here, not inside the task `run` schedules: `defer` clears
        // `isAwaitingAuthorization` the moment this returns, and until the
        // executor publishes its first phase there would be nothing else
        // holding the door — a second Confirm in that window passed both
        // guards and started a second transfer behind the first.
        phase = .inFlight
        notice = .started
        lastSettlement = nil
        awaitsSettlement = true
        run(request, endingFundingCall: holdsFundingCall)
        return .started
    }

    /// Whether the request builds a funding lock from the Dash Wallet balance
    /// that `ShieldedAssetLocksInFlight` counts: Core → Shielded (Max
    /// included) and Core → Platform address. Identity top-ups do not use the
    /// registry yet (dashpay/dashwallet-ios#1231).
    nonisolated static func countsAsFundingCall(_ kind: InternalTransferRequest.Kind) -> Bool {
        switch kind {
        case .route(.coreToShielded), .route(.coreToPlatform):
            return true
        case .route, .identityTopUp, .identityWithdrawal:
            return false
        }
    }

    /// Recovery reuses the UUID's exact outpoint. A missing outpoint permits
    /// only status lookup; it must never fall back to building another lock.
    func resumeCoreDrain(context: CoreShieldedDrainContext, operation: CoreShieldedDrainOperation? = nil) async -> WalletDrainOutcome? {
        guard phase != .inFlight, !isAwaitingAuthorization else { notice = .busy; return nil }
        isAwaitingAuthorization = true
        defer { isAwaitingAuthorization = false }
        let service = CoreShieldedDrainService()
        var attemptedResume = false
        // A refused recipient keeps the failure `apply` showed, whatever the
        // status re-read says or throws: nothing was sent, and the next resume
        // is refused the same way.
        var refusedRecipient = false
        do {
            let lookup: (operation: CoreShieldedDrainOperation, outcome: WalletDrainOutcome)?
            if let operation {
                guard operation.context == context else { return nil }
                lookup = (operation, try await service.status(for: operation))
            } else {
                lookup = try await service.operationStatus(context)
            }
            guard let pending = lookup else { return nil }
            switch pending.outcome.drainVerdict {
            case .completed:
                phase = .success
                notice = .succeeded
                return pending.outcome
            case .notSent, .pending(hasOutpoint: false):
                return nil
            case .pending(hasOutpoint: true):
                break
            }
            guard let outpoint = pending.outcome.outpoint else { return nil }
            // Counted before the gate, as `start` does, and held until the
            // resume returns.
            guard ShieldedAssetLocksInFlight.shared.beginFundingCall() else {
                notice = .failed(ShieldedAssetLocksInFlight.walletReloadingMessage)
                return nil
            }
            defer { ShieldedAssetLocksInFlight.shared.endFundingCall() }
            do { try await authorizer.authorize() } catch { return nil }
            _ = try service.manager(for: context)
            isCoreDrainRecovery = true
            defer { isCoreDrainRecovery = false }
            coordinator.reset()
            phase = .inFlight
            attemptedResume = true
            // The recipient passed is the marker's, never re-derived: the
            // coordinator refuses it unless it matches the recipient the SDK
            // recorded on the lock, and pays the marker's for a drain started
            // before the SDK recorded one.
            await DWIdentityAuthorizer.preauthorized {
                await coordinator.resumeAssetLock(
                    outPointTxidWire: outpoint.txidWire, outPointVout: outpoint.vout,
                    recipientRaw43: pending.operation.recipient.externalRaw43,
                    expectedDrainContext: context, retryUnverifiedConsumption: true)
            }
            refusedRecipient = coordinator.lastFailure.map(ShieldedTransferCoordinator.isRecipientMismatch) ?? false
            let status = try await service.status(for: pending.operation)
            if status.drainVerdict == .completed {
                // A concurrent resume can consume the lock while authorization
                // is open. The generic resume reports AlreadyConsumed as
                // unconfirmed; the UUID lookup reads the SDK's drain receipt
                // instead. That receipt is not yet authenticated evidence: the
                // SDK also writes it on an unverified already-consumed report
                // (#1230).
                phase = .success
                notice = .succeeded
            } else if case .pending = status.drainVerdict, !refusedRecipient {
                phase = .submittedUnconfirmed
                notice = .drainPending
            }
            return status
        } catch {
            if attemptedResume {
                if !refusedRecipient {
                    phase = .submittedUnconfirmed
                    notice = .drainPending
                }
            } else {
                phase = .failed(error.localizedDescription)
                notice = .failed(error.localizedDescription)
            }
        }
        return nil
    }

    /// The asset lock `request` builds from Core coins, for the input
    /// pre-check; nil when it builds none. A Max drain is not pre-checked:
    /// its preview already warns, and the SDK refuses one over the cap.
    static func assetLockInputCheck(for request: InternalTransferRequest) -> AssetLockInputLimit.Check? {
        switch request.kind {
        case .route(.coreToShielded):
            guard request.coreShieldedDrain == nil,
                  let poolFeeCredits = CoreToShieldedAmountPolicy.poolFeeCredits,
                  let lockDuffs = CoreToShieldedAmountPolicy.lockValueDuffs(
                      forAmountDuffs: request.amountDuffsUnsigned, poolFeeCredits: poolFeeCredits)
            else { return nil }
            return ShieldedTransferCoordinator.shieldInputCheck(lockValueDuffs: lockDuffs)
        case .route(.coreToPlatform):
            guard let lockDuffs = request.coreToPlatformLockDuffs else { return nil }
            return AssetLockInputLimit.Check(
                amountDuffs: lockDuffs, inputBudget: AssetLockInputPolicy.platformInputBudget)
        case .identityTopUp(let topUp) where topUp.source == .core:
            return AssetLockInputLimit.Check(
                amountDuffs: request.amountDuffsUnsigned, inputBudget: AssetLockInputPolicy.platformInputBudget)
        case .route, .identityTopUp, .identityWithdrawal:
            return nil
        }
    }

    // Legacy Core-funded failures are recovered from history. A Core-funded route that fails after committing its asset
    // lock is recovered by the home screen: the pending transaction row is
    // tappable and opens `ShieldedRecoverySheet`, which resumes that exact
    // outpoint. A second entry point would risk building a second lock.

    // MARK: - Execution

    /// Every executor runs inside `preauthorized`, because `start` has already
    /// held the gate open for this exact transfer. Without it the user would
    /// be asked for the PIN twice: once on the sheet, once again from inside
    /// the coordinator.
    private func run(_ request: InternalTransferRequest, endingFundingCall: Bool) {
        Task {
            // Ends the funding call `start` counted before the PIN prompt.
            defer { if endingFundingCall { ShieldedAssetLocksInFlight.shared.endFundingCall() } }
            await DWIdentityAuthorizer.preauthorized {
                switch request.kind {
                case .route(let route):
                    await runRoute(route, request)
                case .identityTopUp(let topUp):
                    await runTopUp(topUp, request)
                case .identityWithdrawal(let withdrawal):
                    await runWithdrawal(withdrawal, request)
                }
            }
        }
    }

    private func runRoute(_ route: InternalTransferRoute, _ request: InternalTransferRequest) async {
        switch route {
        case .coreToShielded:
            if let drain = request.coreShieldedDrain {
                await coordinator.performWalletDrain(drain)
            } else {
                await coordinator.performAssetLock(
                    recipientAmountDuffs: request.amountDuffsUnsigned,
                    maxFeeDuffs: request.coreAssetLockFeeDuffs)
            }
        case .platformToShielded:
            await coordinator.performShield(amountCredits: request.creditsAmount)
        case .shieldedToCore:
            await coordinator.performWithdraw(
                amountCredits: request.creditsAmount,
                sourceAccount: 0,
                sweepAll: request.isFullShieldedSweep)
        case .shieldedToPlatform:
            await coordinator.performUnshield(
                amountCredits: request.creditsAmount,
                sourceAccount: 0,
                sweepAll: request.isFullShieldedSweep)
        case .coreToPlatform:
            // Fee-on-top: the recipient is credited the typed amount and the
            // funding reserve rides on top inside the lock. The frozen lock
            // value goes through as-is — the coordinator fails closed if it is
            // missing or does not exceed the amount.
            await coordinator.performFundPlatform(
                recipientAmountDuffs: request.amountDuffsUnsigned,
                lockValueDuffs: request.coreToPlatformLockDuffs,
                maxFeeDuffs: request.coreAssetLockFeeDuffs)
        case .platformToCore:
            await coordinator.performPlatformWithdraw(
                amountCredits: request.creditsAmount)
        }
    }

    /// Both identity executors report the same three outcomes, so they reduce
    /// the same way: a result is success, a message is failure, and a bare
    /// nil is neither — the executor declined without anything to say.
    private func runTopUp(_ topUp: IdentityTopUpTransfer, _ request: InternalTransferRequest) async {
        // This task outlives its sheet, but outcome guards belong to this
        // authorized request, not to every later request on the shared runner.
        let topUpExecutor = IdentityTopUpViewModel()
        phase = .inFlight
        let newBalance = await topUpExecutor.topUp(
            identityId: topUp.identityId,
            amountDuffs: request.amountDuffsUnsigned,
            source: .init(spending: topUp.source))
        if let check = consume(&topUpExecutor.inputLimitCheck) {
            phase = .failed(AssetLockInputLimit.message)
            notice = .needsCoinConsolidation(check)
            settle(sentNothing: topUpExecutor.failureSentNothing)
            return
        }
        let message = consume(&topUpExecutor.errorMessage)
        phase = topUpExecutor.submittedUnconfirmed ? .submittedUnconfirmed
            : outcome(succeeded: newBalance != nil, message: message)
        announce(phase)
        settle(sentNothing: topUpExecutor.failureSentNothing)
    }

    private func runWithdrawal(
        _ withdrawal: IdentityWithdrawalTransfer,
        _ request: InternalTransferRequest
    ) async {
        phase = .inFlight
        let succeeded = await withdrawExecutor.withdraw(
            identityId: withdrawal.identityId,
            amountCredits: request.creditsAmount,
            target: withdrawal.target)
        phase = outcome(succeeded: succeeded, message: consume(&withdrawExecutor.errorMessage))
        announce(phase)
        settle(sentNothing: withdrawExecutor.failureSentNothing)
    }

    /// Publishes the started transfer's settlement once its phase is terminal.
    /// Called after the phase, the notice and the capacity change are set.
    /// `sentNothing` is the executor's proof for its failure
    /// (`SpendFailureProof`); it is read only for a failure.
    private func settle(sentNothing: Bool) {
        guard awaitsSettlement else { return }
        guard let settlement = Self.settlement(of: phase, refusedBeforeSpending: sentNothing)
        else { return }
        awaitsSettlement = false
        lastSettlement = settlement
    }

    /// A failure is taken as a possible send unless its executor proved that
    /// nothing was sent: it came before the spend call, or Rust classed it
    /// `.notSent`. An unproven failure clears the kept form rather than
    /// offering the amount again.
    nonisolated static func settlement(of phase: Phase, refusedBeforeSpending: Bool) -> Settlement? {
        switch phase {
        case .inFlight:
            return nil
        case .idle:
            return .sentNothing
        case .success, .submittedUnconfirmed:
            return .mayHaveSent
        case .failed:
            return refusedBeforeSpending ? .sentNothing : .mayHaveSent
        }
    }

    /// Identity transfers reach their terminal phase by returning rather than
    /// through the coordinator's stream, so they say so here. A silent decline
    /// (`.idle`) is not worth a notice.
    private func announce(_ phase: Phase) {
        switch phase {
        case .success: notice = .succeeded
        case .failed(let message): notice = .failed(message)
        case .idle: notice = nil
        case .submittedUnconfirmed: notice = .submitted
        case .inFlight: break
        }
    }

    /// A failure with no message is the executor declining without a reason
    /// worth showing — nothing happened, so nothing is reported. The gate is
    /// no longer one of those cases: `start` settles authorization before an
    /// executor is ever reached.
    private func outcome(succeeded: Bool, message: String?) -> Phase {
        if succeeded { return .success }
        guard let message else { return .idle }
        return .failed(message)
    }

    /// Clears the executor's message as it reads it, so a later retry cannot
    /// inherit the previous failure.
    private func consume<Value>(_ message: inout Value?) -> Value? {
        defer { message = nil }
        return message
    }

    // MARK: - Route phase

    /// A reviewed send (an Identity Shielded plan or a contact payment) is going through the coordinator
    /// (`throughReviewDoor`).
    private var isSendingReview = false

    private func apply(_ routePhase: ShieldedTransferCoordinator.Phase) {
        // A review's send moves the coordinator's phase too: the outcome of the route before it stays on screen.
        guard !isSendingReview else { return }
        // Identity transfers drive `phase` directly; the coordinator is idle
        // then and must not overwrite them.
        if !isCoreDrainRecovery {
            guard case .route? = request?.kind else { return }
        }

        switch routePhase {
        case .signing, .locking, .proving, .broadcasting:
            phase = .inFlight
        case .success:
            phase = .success
            notice = .succeeded
        case .submittedUnconfirmed:
            phase = .submittedUnconfirmed
            notice = request?.coreShieldedDrain != nil || isCoreDrainRecovery ? .drainPending : .submitted
        case .failed(let failure):
            // A route that may have sent says so. A drain recovery resumes a
            // lock that already exists, and its own text says why it stopped.
            let message = isCoreDrainRecovery
                ? failure : PossibleSendText.failure(failure, sentNothing: coordinator.lastFailureSentNothing)
            phase = .failed(message)
            // Combining coins leads to another payment: only after a failure
            // that proved nothing was sent.
            if coordinator.lastFailureSentNothing, let check = coordinator.inputLimitCheck {
                notice = .needsCoinConsolidation(check)
            } else {
                notice = .failed(message)
            }
            notePlatformShieldCapacityChange()
        case .idle:
            phase = .idle
        }
        settle(sentNothing: coordinator.lastFailureSentNothing)
    }

    /// Reported once — a retry against a stale figure would only fail the same
    /// way. Only after a failure that proved nothing was sent: the new figure
    /// leads to another payment.
    private func notePlatformShieldCapacityChange() {
        guard platformShieldCapacityChange == nil, coordinator.lastFailureSentNothing,
              let request,
              let error = coordinator.lastFailure as? ShieldedTransferCoordinator.CoordinatorError,
              case .platformShieldCapacityChanged(let maxShieldableCredits) = error
        else { return }

        platformShieldCapacityChange = PlatformShieldCapacityChange(
            maxShieldableCredits: maxShieldableCredits,
            submittedAmountWasMax: request.platformShieldAmountWasMax)
    }
}

// MARK: - Identity Shielded review

/// Sends a reviewed contact payment.
@MainActor
protocol ContactPaymentSending: AnyObject {
    func sendContactPayment(_ review: ContactPaymentReview) async -> ContactPaymentSendOutcome
    /// What `sendContactPayment` would refuse before anything is sent, asked now without sending, taking the door or
    /// marking anything; nil when it would be admitted now. Confirm's Send asks it before its prompt.
    func contactPaymentRefusal(_ review: ContactPaymentReview) -> ContactPaymentSendOutcome?
}

extension InternalTransferRunner: ContactPaymentSending {}

extension InternalTransferRunner: IdentityShieldedPlanSending {
    /// Sends a reviewed Identity Shielded plan through the runner's coordinator, so one transfer at a time
    /// holds across every Internal Transfer route (ADR-0123). Refused while a route transfer runs or waits
    /// for its PIN; holds that same door while the review is checked and sent, so no route starts meanwhile.
    func sendReviewedPlan(_ review: IdentityShieldedReview) async -> IdentityShieldedSendOutcome {
        guard let outcome = await throughReviewDoor({ await self.coordinator.sendReviewedPlan(review) }) else {
            DWLogger.log("Identity shielded send \(IdentityShieldedLog.source(review.sourceAccount)): refused, busy")
            return .busy
        }
        return outcome
    }

    /// Sends a reviewed contact payment through the same coordinator and door as a reviewed plan, so a contact
    /// payment and an Internal Transfer spend never run at once (ADR-0006 of identity-shielded, amended by
    /// pay-contact-shielded).
    func sendContactPayment(_ review: ContactPaymentReview) async -> ContactPaymentSendOutcome {
        guard let outcome = await throughReviewDoor({ await self.coordinator.sendContactPayment(review) }) else {
            DWLogger.log("Contact payment \(ContactPaymentLog.source(review.source)): refused, busy")
            return .busy
        }
        return outcome
    }

    /// The door's refusal of a reviewed contact payment (`.busy`), then the coordinator's own refusals before its PIN
    /// (`ShieldedTransferCoordinator.contactPaymentRefusal`), asked without taking the door.
    func contactPaymentRefusal(_ review: ContactPaymentReview) -> ContactPaymentSendOutcome? {
        guard admitsReviewedSend else {
            DWLogger.log("Contact payment \(ContactPaymentLog.source(review.source)): before Confirm's prompt, refused, busy")
            return .busy
        }
        return coordinator.contactPaymentRefusal(review)
    }

    /// Whether the door admits a reviewed send now: no route transfer runs or waits for its PIN, and no other reviewed
    /// send holds it.
    private var admitsReviewedSend: Bool { phase != .inFlight && !isAwaitingAuthorization }

    /// The one door for a reviewed send: nil while a route transfer runs or waits for its PIN. While the send runs
    /// it holds the door, so no route starts, and the coordinator's phase does not reach the route's state: the
    /// outcome of the route before it stays on screen.
    private func throughReviewDoor<Outcome>(_ send: () async -> Outcome) async -> Outcome? {
        guard admitsReviewedSend else { return nil }
        isAwaitingAuthorization = true
        isSendingReview = true
        defer {
            isAwaitingAuthorization = false
            isSendingReview = false
        }
        return await send()
    }
}
