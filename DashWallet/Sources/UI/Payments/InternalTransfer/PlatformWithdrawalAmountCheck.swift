//
//  PlatformWithdrawalAmountCheck.swift
//  DashWallet
//

import Foundation
import SwiftDashSDK

/// The SDK's answer about withdrawing one amount from the Platform balance to
/// a Core address: whether it can be done, the fee, and the range the SDK
/// computed. The wallet (Rust) chooses the paying addresses and reserves the
/// fee; nothing here is derived by the app.
struct PlatformWithdrawalAmountCheck: Equatable {
    /// The amount this answer is about, in credits.
    let amountCredits: UInt64
    let canWithdraw: Bool
    /// Transition fee paid on top of the amount. `0` when `canWithdraw` is false.
    let estimatedFeeCredits: UInt64
    /// The SDK's own explanation when `canWithdraw` is false.
    let reason: String?
    /// Smallest and largest amount the SDK would accept. `nil` when the SDK
    /// could not tell (the balances could not be read, or the account cannot
    /// fund any withdrawal).
    let minWithdrawableCredits: UInt64?
    let maxWithdrawableCredits: UInt64?

    init(
        amountCredits: UInt64,
        canWithdraw: Bool,
        estimatedFeeCredits: UInt64,
        reason: String?,
        minWithdrawableCredits: UInt64?,
        maxWithdrawableCredits: UInt64?
    ) {
        self.amountCredits = amountCredits
        self.canWithdraw = canWithdraw
        self.estimatedFeeCredits = estimatedFeeCredits
        self.reason = reason
        self.minWithdrawableCredits = minWithdrawableCredits
        self.maxWithdrawableCredits = maxWithdrawableCredits
    }

    init(amountCredits: UInt64, preflight: ManagedPlatformAddressWallet.WithdrawalPreflight) {
        self.init(
            amountCredits: amountCredits,
            canWithdraw: preflight.canWithdraw,
            estimatedFeeCredits: preflight.estimatedFee,
            reason: preflight.reason,
            minWithdrawableCredits: preflight.minWithdrawable,
            maxWithdrawableCredits: preflight.maxWithdrawable)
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

/// Reads the amount check for the Platform → Core amount screens (internal
/// transfer and external Send). Every answer is tied to the amount it was
/// asked about, so a check of an earlier amount never opens Continue.
enum PlatformWithdrawalAmountPolicy {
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

    /// The line under the amount. `nil` while the check is running and when
    /// the amount can be withdrawn.
    static func validationMessage(
        requestedCredits: UInt64,
        state: PlatformWithdrawalAmountCheckState,
        unavailableMessage: String
    ) -> String? {
        switch state {
        case .idle, .checking:
            return nil
        case .failed(let amountCredits):
            return amountCredits == requestedCredits ? unavailableMessage : nil
        case .resolved(let check):
            guard check.amountCredits == requestedCredits, !check.canWithdraw else { return nil }
            if let minimum = check.minWithdrawableCredits, requestedCredits < minimum {
                let formatted = "\(minimumDuffs(minimum).formattedDashAmountWithoutCurrencySymbol) DASH"
                return String(
                    localized: "The smallest amount you can withdraw is \(formatted).",
                    comment: "Platform to Core withdrawal: amount below the minimum the wallet reported")
            }
            if let maximum = check.maxWithdrawableCredits, requestedCredits > maximum {
                let formatted = "\(maximumDuffs(maximum).formattedDashAmountWithoutCurrencySymbol) DASH"
                return String(
                    localized: "The most you can withdraw is \(formatted).",
                    comment: "Platform to Core withdrawal: amount above the maximum the wallet reported")
            }
            return check.reason ?? String(
                localized: "This amount cannot be withdrawn right now.",
                comment: "Platform to Core withdrawal refused without a reason")
        }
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
/// preflight is a network round trip, so a new amount cancels the check of the
/// previous one.
@MainActor
final class PlatformWithdrawalAmountChecker {
    /// What an answer depends on. A changed balance makes an earlier answer
    /// stale, so it is part of the key.
    struct Request: Equatable {
        let amountCredits: UInt64
        let balanceCredits: UInt64
    }

    typealias Preflight = (_ amountCredits: UInt64) async throws -> PlatformWithdrawalAmountCheck

    private let debounce: Duration
    private let preflight: Preflight
    private let onChange: (PlatformWithdrawalAmountCheckState) -> Void
    private var request: Request?
    private var task: Task<Void, Never>?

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

    /// Asks again about the current request, for a retry after a failure.
    func retry() {
        start(request)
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
            let state: PlatformWithdrawalAmountCheckState
            do {
                state = .resolved(try await preflight(amountCredits))
            } catch {
                state = .failed(amountCredits: amountCredits)
            }
            guard let self, !Task.isCancelled, self.request == newRequest else { return }
            self.task = nil
            self.onChange(state)
        }
    }
}
