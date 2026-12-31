//
//  PlatformWithdrawalAmountCheck.swift
//  DashWallet
//

import Combine
import Foundation
import SwiftDashSDK

/// The SDK's answer about withdrawing one amount from the Platform balance to
/// a Core address: whether it can be done, the fee, and the range the SDK
/// computed. The wallet (Rust) chooses the paying addresses and reserves the
/// fee. Every amount here is what the Core recipient receives: the app
/// submits it plus the Core fee (`WithdrawalCoreFee`), and translates the
/// SDK's figures, which are about that gross amount, back.
///
/// The same answer serves a transfer to another Platform address
/// (`init(transferCredits:preflight:)`): the amount is then what the
/// destination is credited, and there is no Core fee and no minimum.
struct PlatformWithdrawalAmountCheck: Equatable {
    /// The amount this answer is about, in credits: what the recipient receives.
    let amountCredits: UInt64
    let canWithdraw: Bool
    /// The transition fee paid on top of the amount plus the Core fee taken
    /// out of what leaves Platform. `0` when `canWithdraw` is false.
    let estimatedFeeCredits: UInt64
    /// The Platform fee the SDK reported for this spend, which the spend is
    /// held to (`maxFeeCredits`): a withdrawal's transition fee, a
    /// transfer's fee reserve. `nil` when `canWithdraw` is false.
    let feeLimitCredits: UInt64?
    /// Why `canWithdraw` is false: the SDK's own explanation, or the app's
    /// sentence for a balance an earlier payment holds (`shownReason`).
    let reason: String?
    /// Smallest and largest amount the recipient can receive, from the SDK's
    /// range less the Core fee. `nil` when the SDK could not tell (the
    /// balances could not be read, or the account cannot fund any
    /// withdrawal).
    let minWithdrawableCredits: UInt64?
    let maxWithdrawableCredits: UInt64?

    init(
        amountCredits: UInt64,
        canWithdraw: Bool,
        estimatedFeeCredits: UInt64,
        feeLimitCredits: UInt64? = nil,
        reason: String?,
        minWithdrawableCredits: UInt64?,
        maxWithdrawableCredits: UInt64?
    ) {
        self.amountCredits = amountCredits
        self.canWithdraw = canWithdraw
        self.estimatedFeeCredits = estimatedFeeCredits
        self.feeLimitCredits = feeLimitCredits
        self.reason = reason
        self.minWithdrawableCredits = minWithdrawableCredits
        self.maxWithdrawableCredits = maxWithdrawableCredits
    }

    /// The answer for a withdrawal that delivers `recipientCredits`, from the
    /// SDK's answer about the gross amount (`recipientCredits` plus the Core
    /// fee): the fee gains the Core fee, the range loses it.
    init(
        recipientCredits: UInt64,
        canWithdraw: Bool,
        transitionFeeCredits: UInt64,
        reason: String?,
        grossMinWithdrawableCredits: UInt64?,
        grossMaxWithdrawableCredits: UInt64?
    ) {
        self.init(
            amountCredits: recipientCredits,
            canWithdraw: canWithdraw,
            estimatedFeeCredits: canWithdraw ? transitionFeeCredits + WithdrawalCoreFee.feeCredits : 0,
            feeLimitCredits: canWithdraw ? transitionFeeCredits : nil,
            reason: reason,
            minWithdrawableCredits: grossMinWithdrawableCredits.map(WithdrawalCoreFee.recipientCredits(fromGrossCredits:)),
            maxWithdrawableCredits: grossMaxWithdrawableCredits.map(WithdrawalCoreFee.recipientCredits(fromGrossCredits:)))
    }

    init(
        recipientCredits: UInt64,
        grossPreflight preflight: ManagedPlatformAddressWallet.WithdrawalPreflight,
        operationIds: @autoclosure () -> [String]
    ) {
        self.init(
            recipientCredits: recipientCredits,
            canWithdraw: preflight.canWithdraw,
            transitionFeeCredits: preflight.estimatedFee,
            reason: Self.shownReason(preflight.reason, operationIds: operationIds()),
            grossMinWithdrawableCredits: preflight.minWithdrawable,
            grossMaxWithdrawableCredits: preflight.maxWithdrawable)
    }

    /// The answer for a transfer that credits `amountCredits` to another
    /// Platform address. The fee is the SDK's reserve, the most the transfer
    /// can be charged, paid on top of the amount.
    init(
        transferCredits: UInt64,
        canTransfer: Bool,
        feeReserveCredits: UInt64,
        reason: String?,
        maxSendableCredits: UInt64?
    ) {
        self.init(
            amountCredits: transferCredits,
            canWithdraw: canTransfer,
            estimatedFeeCredits: canTransfer ? feeReserveCredits : 0,
            feeLimitCredits: canTransfer ? feeReserveCredits : nil,
            reason: reason,
            minWithdrawableCredits: nil,
            maxWithdrawableCredits: maxSendableCredits)
    }

    init(
        transferCredits: UInt64,
        preflight: ManagedPlatformAddressWallet.TransferPreflight,
        operationIds: @autoclosure () -> [String]
    ) {
        self.init(
            transferCredits: transferCredits,
            canTransfer: preflight.canTransfer,
            feeReserveCredits: preflight.feeReserve,
            reason: Self.shownReason(preflight.reason, operationIds: operationIds()),
            maxSendableCredits: preflight.maxSendable)
    }

    /// `reason` as the amount screens show it. A preflight answers beside an
    /// earlier payment that has not settled with the text of
    /// `PlatformWalletError.pendingOperationInProgress`, no error and no code.
    /// That text names the operation, so a reason that holds an id from
    /// `operationIds`, the wallet's operations as the SDK lists them, is that
    /// refusal. Every other reason is shown as the SDK worded it.
    static func shownReason(_ reason: String?, operationIds: @autoclosure () -> [String]) -> String? {
        guard let reason, operationIds().contains(where: { reason.contains($0) }) else { return reason }
        return NotSentReason.earlierPaymentPending.localizedMessage
    }

    /// Asks the SDK whether the wallet can transfer `amountCredits` to the
    /// Platform address `destination`.
    @MainActor
    static func transferPreflight(
        destination: String, amountCredits: UInt64
    ) async throws -> PlatformWithdrawalAmountCheck {
        let preflight = try await PlatformAddressSyncCoordinator.shared.preflightTransfer(
            destination: destination, amount: amountCredits)
        return PlatformWithdrawalAmountCheck(
            transferCredits: amountCredits, preflight: preflight,
            operationIds: PlatformAddressSyncCoordinator.shared.pendingOperationIds())
    }

    /// Asks the SDK whether the wallet can withdraw so that the Core
    /// recipient receives `recipientCredits`: it preflights the gross amount
    /// `ShieldedTransferCoordinator.performPlatformWithdraw` submits for it.
    @MainActor
    static func preflight(recipientCredits: UInt64) async throws -> PlatformWithdrawalAmountCheck {
        let preflight = try await PlatformAddressSyncCoordinator.shared.preflightWithdrawal(
            amountCredits: WithdrawalCoreFee.grossCredits(forRecipientCredits: recipientCredits))
        return PlatformWithdrawalAmountCheck(
            recipientCredits: recipientCredits, grossPreflight: preflight,
            operationIds: PlatformAddressSyncCoordinator.shared.pendingOperationIds())
    }
}

/// Where the check of the amount on screen stands.
enum PlatformWithdrawalAmountCheckState: Equatable {
    /// Nothing to check: another route, or no amount the balance covers.
    case idle
    /// The SDK has been asked (or is about to be) about this amount.
    case checking(amountCredits: UInt64)
    case resolved(PlatformWithdrawalAmountCheck)
    /// The preflight threw instead of answering.
    case failed(amountCredits: UInt64)
}

/// The question Max fills from: the most one withdrawal can carry. Asked by
/// naming one credit to the SDK's amount planner (`maxProbeCredits`), which
/// answers with its range.
enum PlatformWithdrawalMaxProbe: Equatable {
    case idle
    case asking
    /// The call threw instead of answering.
    case failed
    case answered(PlatformWithdrawalAmountCheck)
}

/// Reads the amount check for the Platform → Core amount screens (internal
/// transfer and external Send) and for Send's Platform → Platform one. Every
/// answer is tied to the amount it was asked about, so a check of an earlier
/// amount never opens Continue.
enum PlatformWithdrawalAmountPolicy {
    /// What the checked spend is, for the wording of its lines.
    enum Subject {
        case withdrawal
        case transfer
    }

    /// The line for a preflight that threw instead of answering.
    @MainActor
    static func unavailableMessage(subject: Subject) -> String {
        switch subject {
        case .withdrawal:
            return InternalTransferViewModel.platformWithdrawalPreflightUnavailableMessage
        case .transfer:
            return String(
                localized: "Could not check this amount against your Platform balance. Sync and try again.",
                comment: "Send from Platform: the transfer preflight failed")
        }
    }

    /// The fee limit to submit the amount on screen with, once the SDK
    /// confirmed it.
    static func feeLimitCredits(
        requestedCredits: UInt64,
        state: PlatformWithdrawalAmountCheckState
    ) -> UInt64? {
        guard case .resolved(let check) = state,
              check.amountCredits == requestedCredits,
              check.canWithdraw
        else { return nil }
        return check.feeLimitCredits
    }

    /// The fee a confirmation shows for a spend held to `feeLimitCredits`: a
    /// withdrawal pays the Core fee as well. `nil` on overflow.
    static func shownFeeCredits(feeLimitCredits: UInt64, subject: Subject) -> UInt64? {
        switch subject {
        case .transfer:
            return feeLimitCredits
        case .withdrawal:
            let sum = feeLimitCredits.addingReportingOverflow(WithdrawalCoreFee.feeCredits)
            return sum.overflow ? nil : sum.partialValue
        }
    }

    /// Unknown, in-flight and failed checks are unaffordable.
    static func canSubmit(
        requestedCredits: UInt64,
        state: PlatformWithdrawalAmountCheckState
    ) -> Bool {
        guard requestedCredits > 0,
              case .resolved(let check) = state,
              check.amountCredits == requestedCredits
        else { return false }
        return check.canWithdraw
    }

    /// The transition fee for the amount on screen, once the SDK confirmed it.
    static func feeCredits(
        requestedCredits: UInt64,
        state: PlatformWithdrawalAmountCheckState
    ) -> UInt64? {
        guard case .resolved(let check) = state,
              check.amountCredits == requestedCredits,
              check.canWithdraw
        else { return nil }
        return check.estimatedFeeCredits
    }

    /// Max asks again when the last answer was not a yes: the SDK reports a
    /// balance read that timed out as a refusal with a reason, not as a
    /// thrown error, so a refusal can be as temporary as a failure. The tap
    /// is the user's request to look again; nothing is retried on its own.
    static func shouldRecheckOnMax(state: PlatformWithdrawalAmountCheckState) -> Bool {
        switch state {
        case .failed: return true
        case .resolved(let check): return !check.canWithdraw
        case .idle, .checking: return false
        }
    }

    /// The line under the amount. `nil` while the check is running and when
    /// the amount can be withdrawn.
    ///
    /// `localShortfallMessage` is the app's own "more than your balance" line,
    /// from the balance it last read. It is shown only when the SDK gave no
    /// answer: the SDK reads the balances on chain, so its verdict wins over
    /// a local figure that may be behind.
    static func validationMessage(
        requestedCredits: UInt64,
        state: PlatformWithdrawalAmountCheckState,
        localShortfallMessage: String?,
        unavailableMessage: String,
        subject: Subject = .withdrawal
    ) -> String? {
        switch state {
        case .idle, .checking:
            return nil
        case .failed(let amountCredits):
            guard amountCredits == requestedCredits else { return nil }
            return localShortfallMessage ?? unavailableMessage
        case .resolved(let check):
            guard check.amountCredits == requestedCredits, !check.canWithdraw else { return nil }
            if let minimum = check.minWithdrawableCredits, requestedCredits < minimum {
                let formatted = "\(minimumDuffs(minimum).formattedDashAmountWithoutCurrencySymbol) DASH"
                return String(
                    localized: "The smallest amount you can withdraw is \(formatted).",
                    comment: "Internal transfer, Platform to Core: error, amount below the smallest allowed withdrawal. %@ = an amount with DASH (e.g. 0.01 DASH).")
            }
            if let maximum = check.maxWithdrawableCredits, requestedCredits > maximum {
                let formatted = "\(maximumDuffs(maximum).formattedDashAmountWithoutCurrencySymbol) DASH"
                switch subject {
                case .withdrawal:
                    return String(
                        localized: "The most you can withdraw is \(formatted).",
                        comment: "Internal transfer, Platform to Core: error, amount above the largest allowed withdrawal. %@ = an amount with DASH (e.g. 12.5 DASH).")
                case .transfer:
                    return String(
                        localized: "The most you can send is \(formatted).",
                        comment: "Send › Enter amount, from the Platform balance: error, the amount is above the largest one that can be sent. %@ = an amount with DASH (e.g. 12.5 DASH).")
                }
            }
            if let reason = check.reason { return reason }
            switch subject {
            case .withdrawal:
                return String(
                    localized: "This amount cannot be withdrawn right now.",
                    comment: "Platform to Core withdrawal refused without a reason")
            case .transfer:
                return String(
                    localized: "This amount cannot be sent right now.",
                    comment: "Send from Platform refused without a reason")
            }
        }
    }

    /// The amount to name when asking the SDK for the most one withdrawal can
    /// carry: one credit, below every minimum. The SDK reads the balances on
    /// chain and answers an amount below its range with the range, whose
    /// maximum does not depend on the amount named; it never plans that amount,
    /// so a cached balance (stale, zero or unread) cannot turn the answer into
    /// a refusal of an amount the holder never typed.
    static let maxProbeCredits: UInt64 = 1

    /// Max for the amount field: the latest maximum the SDK reported. The
    /// check of the amount on screen is asked after the probe wherever it has
    /// an answer, so its range comes first; the probe covers an empty field.
    /// `nil` when neither carries a maximum of at least one duff.
    static func latestMaximumDuffs(
        probe: PlatformWithdrawalMaxProbe,
        amountState: PlatformWithdrawalAmountCheckState
    ) -> UInt64? {
        var candidates: [UInt64?] = []
        if case .resolved(let check) = amountState { candidates.append(check.maxWithdrawableCredits) }
        if case .answered(let check) = probe { candidates.append(check.maxWithdrawableCredits) }
        return candidates.lazy.compactMap { $0 }.map(maximumDuffs).first { $0 > 0 }
    }

    /// The line Max shows when it has no amount to fill: the question is
    /// still out, the call failed, or the SDK answered without a maximum
    /// (nothing can be withdrawn, or it could not read the balances) and its
    /// reason says which.
    static func maxUnavailableNotice(
        probe: PlatformWithdrawalMaxProbe,
        noReasonMessage: String,
        unavailableMessage: String,
        subject: Subject = .withdrawal
    ) -> String {
        switch probe {
        case .idle, .asking:
            switch subject {
            case .withdrawal:
                return String(
                    localized: "Still calculating the withdrawable amount. Tap Max again in a moment.",
                    comment: "Platform withdrawal preflight not resolved")
            case .transfer:
                return String(
                    localized: "Still calculating the largest amount you can send. Tap Max again in a moment.",
                    comment: "Send from Platform: transfer preflight not resolved")
            }
        case .failed:
            return unavailableMessage
        case .answered(let check):
            return check.reason ?? noReasonMessage
        }
    }

    /// The line Max left under the amount, once its lookup has answered:
    /// gone when a maximum is now known (the next tap fills it), otherwise
    /// the line for the new answer.
    static func maxNoticeAfterProbe(
        probe: PlatformWithdrawalMaxProbe,
        amountState: PlatformWithdrawalAmountCheckState,
        noReasonMessage: String,
        unavailableMessage: String,
        subject: Subject = .withdrawal
    ) -> String? {
        guard latestMaximumDuffs(probe: probe, amountState: amountState) == nil else { return nil }
        return maxUnavailableNotice(
            probe: probe, noReasonMessage: noReasonMessage, unavailableMessage: unavailableMessage,
            subject: subject)
    }

    /// An answer about the amount on screen replaces the line Max left: that
    /// line described what was known at the tap, and the validation line for
    /// the answer says more. A check still running replaces nothing.
    static func amountAnswerClearsMaxNotice(state: PlatformWithdrawalAmountCheckState) -> Bool {
        switch state {
        case .resolved, .failed: return true
        case .idle, .checking: return false
        }
    }

    /// What leaves the Platform balance: the amount and, on top of it, the
    /// fee (the transition fee and the Core fee), rounded up to a whole duff.
    /// `nil` on overflow.
    static func totalDuffs(amountDuffs: UInt64, feeCredits: UInt64) -> UInt64? {
        let (total, overflow) = amountDuffs.addingReportingOverflow(minimumDuffs(feeCredits))
        return overflow ? nil : total
    }

    /// The amount field is duff-denominated (1 duff = 1000 credits). A maximum
    /// rounds down and a minimum rounds up, so the figure shown is one the SDK
    /// accepts.
    static func maximumDuffs(_ credits: UInt64) -> UInt64 {
        credits / 1000
    }

    static func minimumDuffs(_ credits: UInt64) -> UInt64 {
        credits / 1000 + (credits % 1000 == 0 ? 0 : 1)
    }
}

/// Asks the SDK about the amount on screen, once typing settles. The amount
/// preflight is a network round trip that cannot be cancelled once it has
/// started, so a new amount drops the answer for the previous one and waits
/// for that call to end before asking: at most one runs at a time.
@MainActor
final class PlatformWithdrawalAmountChecker {
    /// What an answer depends on. A changed balance makes an earlier answer
    /// stale, so it is part of the key.
    struct Request: Equatable {
        let amountCredits: UInt64
        let balanceCredits: UInt64
        /// A Platform address when the question is a transfer to it; `nil`
        /// for a withdrawal, whose answer does not depend on the Core address.
        var transferDestination: String? = nil
    }

    typealias Preflight = (_ request: Request) async throws -> PlatformWithdrawalAmountCheck

    private let debounce: Duration
    private let preflight: Preflight
    private let onChange: (PlatformWithdrawalAmountCheckState) -> Void
    private var request: Request?
    private var task: Task<Void, Never>?
    /// The SDK call itself. Outlives a cancelled `task`.
    private var call: Task<PlatformWithdrawalAmountCheckState, Never>?

    init(
        debounce: Duration = .milliseconds(400),
        preflight: @escaping Preflight,
        onChange: @escaping (PlatformWithdrawalAmountCheckState) -> Void
    ) {
        self.debounce = debounce
        self.preflight = preflight
        self.onChange = onChange
    }

    deinit {
        task?.cancel()
    }

    /// Call with what is on screen now; `nil` when there is nothing to check.
    /// An unchanged request is left alone, whatever its state.
    func update(_ newRequest: Request?) {
        guard newRequest != request else { return }
        start(newRequest)
    }

    /// Asks again about the current request, for a retry after a failure or
    /// a refusal.
    func retry() {
        start(request)
    }

    /// Forgets the request and its answer, so the next `update` asks even
    /// about the same amount and balance: after the active wallet changed.
    func reset() {
        start(nil)
    }

    private func start(_ newRequest: Request?) {
        task?.cancel()
        task = nil
        request = newRequest
        guard let newRequest else {
            onChange(.idle)
            return
        }
        let amountCredits = newRequest.amountCredits
        onChange(.checking(amountCredits: amountCredits))
        task = Task { [weak self, debounce, preflight] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            // An earlier call still on the network: let it end first.
            _ = await self?.call?.value
            guard let self, !Task.isCancelled, self.request == newRequest else { return }
            let call = Task { () -> PlatformWithdrawalAmountCheckState in
                do {
                    return .resolved(try await preflight(newRequest))
                } catch {
                    return .failed(amountCredits: amountCredits)
                }
            }
            self.call = call
            let state = await call.value
            guard !Task.isCancelled, self.request == newRequest else { return }
            self.task = nil
            self.onChange(state)
        }
    }
}

extension CurrencyExchanger {
    /// Calls `handler` on the main queue each time the rates change, until
    /// the returned token is cancelled.
    func observeRateChanges(_ handler: @escaping @MainActor () -> Void) -> AnyCancellable {
        let token = addObserver { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { handler() } }
        }
        return AnyCancellable { [weak self] in self?.removeObserver(token) }
    }
}
