import Combine
import Foundation
import SwiftDashSDK

/// App-side mirror of the SDK's `ShieldedSpendAmount`, so the planner and its tests
/// do not depend on the SDK type.
enum IdentityShieldedSpendAmount: Equatable, Sendable {
    case exact(UInt64)
    case sweepAll
}

/// App-side mirror of the SDK's `ShieldedSpendPlan`: what the SDK would select and charge,
/// read as is. The app does no fee arithmetic on it.
struct IdentityShieldedSpendPlan: Equatable, Sendable {
    let amount: UInt64
    let fee: UInt64
    let totalInput: UInt64
    let totalDebited: UInt64
    let noteCount: UInt32
    let digest: Data
    /// The SDK's own plan, kept so the coordinator can send exactly it; the SDK type has no public
    /// initializer. `nil` for a plan not read from the SDK.
    let sdkPlan: ShieldedSpendPlan?

    init(amount: UInt64, fee: UInt64, totalInput: UInt64, totalDebited: UInt64, noteCount: UInt32, digest: Data) {
        self.amount = amount
        self.fee = fee
        self.totalInput = totalInput
        self.totalDebited = totalDebited
        self.noteCount = noteCount
        self.digest = digest
        sdkPlan = nil
    }

    init(_ sdk: ShieldedSpendPlan) {
        amount = sdk.amount
        fee = sdk.fee
        totalInput = sdk.totalInput
        totalDebited = sdk.totalDebited
        noteCount = sdk.noteCount
        digest = sdk.digest
        sdkPlan = sdk
    }
}

extension IdentityShieldedSpendPlan {
    /// The plan of a contact payment's tip: the SDK's own plan when it has one, so the tip sends exactly it.
    init(plannedContactSpend plan: PlannedShieldedSpend) {
        if let sdkPlan = plan.sdkPlan {
            self.init(sdkPlan)
        } else {
            self.init(
                amount: plan.recipientCredits, fee: plan.feeCredits, totalInput: plan.totalDebitedCredits,
                totalDebited: plan.totalDebitedCredits, noteCount: 0, digest: plan.digest)
        }
    }
}

/// Credits shown as duffs (1 duff is 1000 credits). What a transfer debits or still needs is never shown as less
/// than it is, so it rounds up; what it can carry or leaves behind is never shown as more, so it rounds down.
enum IdentityShieldedCreditsDisplay {
    static let creditsPerDuff: UInt64 = 1000

    static func duffsRoundedUp(_ credits: UInt64) -> UInt64 {
        credits / creditsPerDuff + (credits.isMultiple(of: creditsPerDuff) ? 0 : 1)
    }

    static func duffsRoundedDown(_ credits: UInt64) -> UInt64 {
        credits / creditsPerDuff
    }
}

/// A plan's figures as shown, in duffs: the total rounds up (never less than is debited), the amount rounds down
/// (never more than arrives), and the fee is their difference, so the three always add up.
struct IdentityShieldedPlanDuffs: Equatable {
    let amount: UInt64
    let fee: UInt64
    let total: UInt64

    init(_ plan: IdentityShieldedSpendPlan) {
        self.init(amountCredits: plan.amount, totalDebitedCredits: plan.totalDebited)
    }

    /// The same figures from credits alone: what arrives and what the spend debits. Confirm of a Shielded or contact
    /// send and a Sent row or own transfer in History use it, so History shows the fee Confirm showed.
    init(amountCredits: UInt64, totalDebitedCredits: UInt64) {
        total = IdentityShieldedCreditsDisplay.duffsRoundedUp(totalDebitedCredits)
        amount = min(IdentityShieldedCreditsDisplay.duffsRoundedDown(amountCredits), total)
        fee = total - amount
    }
}

/// What remains on the source account after one transfer.
enum IdentityShieldedStays: Equatable {
    case none
    /// Can be moved by further transfers.
    case movable(UInt64)
    /// Not larger than the smallest transfer fee: cannot leave the account.
    case unmovableRemainder(UInt64)
    /// What stays, when whether it can move could not be judged (notes not read, a pending spend holds some, no fee
    /// estimate; for a contact payment also when feature 1 gave no judgement of a sweep, judged one that spent
    /// another input than the payment's plan, or said nothing stays, while the credits read are above the plan's
    /// input): named as an amount, with no claim either way (pay-contact-shielded AC-06).
    case notJudged(UInt64)
}

extension IdentityShieldedStays {
    /// The review's «Stays on <source>» row; nil when nothing stays. Shared by the Identity Shielded review and a
    /// contact payment's Confirm (pay-contact-shielded AC-06).
    func row(sourceName: String) -> IdentityShieldedReviewViewModel.StaysRow? {
        let title = String.localizedStringWithFormat(
            String(
                localized: "Stays on %@",
                comment: "Shielded transfer or contact payment review: the amount left on the source; %@ is the source balance name, Shielded or Identity Shielded"),
            sourceName)
        switch self {
        case .none:
            return nil
        case .movable(let credits), .notJudged(let credits):
            return .init(
                title: title, amountText: IdentityShieldedCreditsDisplay.duffsRoundedDown(credits).formattedDashAmount,
                note: nil)
        case .unmovableRemainder(let credits):
            return .init(
                title: title, amountText: IdentityShieldedCreditsDisplay.duffsRoundedDown(credits).formattedDashAmount,
                note: String(localized: "cannot be moved", comment: "Identity Shielded review: an unmovable remainder"))
        }
    }
}

/// Why a balance cannot leave its account.
enum IdentityShieldedUnmovable: Equatable {
    /// It is not larger than the smallest transfer fee.
    case notLargerThanFee
    /// It is larger, but split into notes that are each worth less than the fee it costs to carry them.
    case splitBelowFee
}

/// Whether a balance can leave its account, judged on the notes it consists of.
private enum IdentityShieldedMovability {
    case moves
    case unmovable(IdentityShieldedUnmovable)
}

/// The closed set of outcomes of planning a transfer. No payload carries Platform's text.
enum IdentityShieldedPlanOutcome: Equatable {
    case fits(plan: IdentityShieldedSpendPlan, amount: UInt64, fee: UInt64, total: UInt64, stays: IdentityShieldedStays)
    /// The balance cannot carry the amount and its fee; the figure covers both.
    case refusedMissing(UInt64)
    /// The source is empty: no plan, so no fee to name; the figure is the amount alone.
    case refusedEmptySource(missing: UInt64)
    case refusedAboveOneTransfer(max: UInt64)
    case refusedUnmovableRemainder(IdentityShieldedUnmovable)
    case failed
}

extension IdentityShieldedPlanOutcome {
    /// The refusal a transfer from this plan shows on the amount screen (feature 1 SCR-04); nil when it fits or the
    /// plan failed. Internal Transfer and a contact payment from Identity Shielded show the same texts.
    var refusalMessage: String? {
        switch self {
        case .refusedMissing(let credits):
            return String.localizedStringWithFormat(
                String(
                    localized: "You need %@ DASH more to cover this amount and the transfer fee",
                    comment: "Shielded transfer or contact payment: amount plus fee exceeds the balance"),
                IdentityShieldedCreditsDisplay.duffsRoundedUp(credits).formattedDashAmountWithoutCurrencySymbol)
        case .refusedEmptySource(let credits):
            return String.localizedStringWithFormat(
                String(
                    localized: "You need %@ DASH more to cover this amount",
                    comment: "Shielded transfer or contact payment: the source is empty, so no fee is known yet"),
                IdentityShieldedCreditsDisplay.duffsRoundedUp(credits).formattedDashAmountWithoutCurrencySymbol)
        case .refusedAboveOneTransfer(let max):
            return String.localizedStringWithFormat(
                String(
                    localized: """
                    Your balance is split across notes, and at most %@ DASH of it can be sent in one transfer
                    """,
                    comment: "Shielded transfer or contact payment: one transfer cannot carry the amount"),
                IdentityShieldedCreditsDisplay.duffsRoundedDown(max).formattedDashAmountWithoutCurrencySymbol)
        case .refusedUnmovableRemainder(.notLargerThanFee):
            return String(
                localized: "This balance is not larger than the transfer fee and cannot be moved",
                comment: "Shielded transfer or contact payment: the balance cannot leave the account")
        case .refusedUnmovableRemainder(.splitBelowFee):
            return String(
                localized: """
                This balance is split into amounts smaller than their transfer fee, so it cannot be moved.
                """,
                comment: "Shielded transfer or contact payment: each note of the balance costs more than it holds")
        case .fits, .failed:
            return nil
        }
    }
}

/// Turns the SDK's spend plan into the refusal, the Max amount and what stays. The SDK call is
/// injected; every figure is read off a plan.
@MainActor
final class IdentityShieldedTransferPlanner: ObservableObject {
    typealias PlanCall = @MainActor (_ account: UInt32, _ amount: IdentityShieldedSpendAmount) async throws
        -> IdentityShieldedSpendPlan

    enum State: Equatable {
        case idle
        case planning
        case result(IdentityShieldedPlanOutcome)
    }

    @Published private(set) var state: State = .idle

    private let plan: PlanCall
    /// The SDK's estimate of the smallest transfer fee; `nil` when it cannot be read. A balance is called
    /// unmovable only when it is known to be no larger than this fee.
    private let smallestFee: @MainActor () -> UInt64?
    /// The SDK's spendable credits of an account (notes a pending spend holds excluded); `nil` when they cannot be
    /// read. What stays, an unmovable balance and an empty source are named from it, never from a shown balance.
    private let spendable: @MainActor (UInt32) async -> UInt64?
    /// The values of an account's unspent notes; `nil` when they cannot be read. Whether a remainder can move is
    /// judged on the notes it consists of.
    private let noteValues: @MainActor (UInt32) -> [UInt64]?
    /// The SDK's transfer fee for a number of actions; `nil` when it cannot be estimated.
    private let feeForActions: @MainActor (Int) -> UInt64?
    private var requestId = 0
    private var task: Task<Void, Never>?

    init(
        plan: @escaping PlanCall,
        smallestFee: @escaping @MainActor () -> UInt64? = { nil },
        spendable: @escaping @MainActor (UInt32) async -> UInt64? = { _ in nil },
        noteValues: @escaping @MainActor (UInt32) -> [UInt64]? = { _ in nil },
        feeForActions: @escaping @MainActor (Int) -> UInt64? = { _ in nil }
    ) {
        self.plan = plan
        self.smallestFee = smallestFee
        self.spendable = spendable
        self.noteValues = noteValues
        self.feeForActions = feeForActions
    }

    /// The planner over the running wallet's SDK.
    static func live() -> IdentityShieldedTransferPlanner {
        IdentityShieldedTransferPlanner(
            plan: livePlanCall(),
            smallestFee: liveSmallestFee,
            spendable: { await liveSpendable($0) },
            noteValues: liveNoteValues,
            feeForActions: liveFee(actions:))
    }

    /// Plans `amount` for `account`. An answer of an older request never replaces a newer one's state.
    @discardableResult
    func request(account: UInt32, amount: IdentityShieldedSpendAmount) -> Task<Void, Never> {
        task?.cancel()
        requestId += 1
        let id = requestId
        state = .planning
        let task = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.outcome(account: account, amount: amount)
            // A request its caller cancelled (a newer amount overtook it) reports nothing.
            guard !Task.isCancelled, id == self.requestId else { return }
            let source = IdentityShieldedLog.source(account)
            DWLogger.log("Identity shielded transfer plan \(source): \(Self.kind(of: outcome))")
            self.state = .result(outcome)
        }
        self.task = task
        return task
    }

    /// Before any amount: names an unmovable remainder (`.refusedUnmovableRemainder`) when the account's spendable
    /// credits are above zero and no larger than the smallest transfer fee; otherwise the state stays idle. Asks the
    /// SDK for no plan. An older request's answer never replaces it.
    @discardableResult
    func probeRemainder(account: UInt32) -> Task<Void, Never> {
        task?.cancel()
        requestId += 1
        let id = requestId
        state = .idle
        let task = Task { [weak self] in
            guard let self, let credits = await self.spendableUnlessCancelled(account), !Task.isCancelled,
                  id == self.requestId, credits > 0 else {
                return
            }
            let why: IdentityShieldedUnmovable
            switch self.canMove(credits, notes: self.noteValues(account), account: account, named: "credits") {
            case .some(.moves):
                return
            case .some(.unmovable(let reason)):
                why = reason
            case .none:
                guard self.notKnownUnmovable(credits, named: "credits") == nil else { return }
                why = .notLargerThanFee
            }
            self.state = .result(.refusedUnmovableRemainder(why))
        }
        self.task = task
        return task
    }

    func clear() {
        task?.cancel()
        task = nil
        requestId += 1
        state = .idle
    }

    // MARK: - Planning

    /// The SDK's plan, unless the request was cancelled: a cancelled request asks the SDK nothing more.
    private func planUnlessCancelled(
        _ account: UInt32, _ amount: IdentityShieldedSpendAmount
    ) async throws -> IdentityShieldedSpendPlan {
        try Task.checkCancellation()
        return try await plan(account, amount)
    }

    /// The account's spendable credits, unless the request was cancelled (then `nil`: nothing is read).
    private func spendableUnlessCancelled(_ account: UInt32) async -> UInt64? {
        guard !Task.isCancelled else { return nil }
        return await spendable(account)
    }

    private func outcome(account: UInt32, amount: IdentityShieldedSpendAmount) async -> IdentityShieldedPlanOutcome {
        switch amount {
        case .exact(let requested):
            return await exactOutcome(account: account, requested: requested)
        case .sweepAll:
            return await sweepOutcome(account: account)
        }
    }

    private func exactOutcome(account: UInt32, requested: UInt64) async -> IdentityShieldedPlanOutcome {
        do {
            let plan = try await planUnlessCancelled(account, .exact(requested))
            return .fits(plan: plan, amount: plan.amount, fee: plan.fee, total: plan.totalDebited, stays: .none)
        } catch PlatformWalletError.walletOperation {
            return await walletOperationOutcome(account: account, requested: requested)
        } catch PlatformWalletError.shieldedSpendTooManyNotes {
            // The balance covers the amount; one transfer cannot carry it.
            switch await sweep(account: account) {
            case .success(let sweep):
                return .refusedAboveOneTransfer(max: sweep.amount)
            case .refused:
                return await refusedSweepOutcome(account: account)
            case .failed:
                return .failed
            }
        } catch {
            Self.logPlanError(error, account: account)
            return .failed
        }
    }

    /// The SDK refused the exact plan with `walletOperation`, which it also raises for a store, binding or planning
    /// failure: the error proves no shortage. A shortage is taken only from the app's own read: no free credits
    /// (`.refusedEmptySource`), free credits short of the amount and the smallest transfer fee, or free notes whose
    /// best one-transfer payout (each note paying the fee it adds) is short of the amount; the last two go on to
    /// `shortfallOutcome`. Credits or fee not read, or a read that covers the amount, are a failure. Each case is
    /// logged.
    private func walletOperationOutcome(account: UInt32, requested: UInt64) async -> IdentityShieldedPlanOutcome {
        guard let credits = await spendableUnlessCancelled(account) else {
            return Self.failed(account, "plan refused, credits not read")
        }
        guard credits > 0 else {
            Self.logRefusal(account, "plan refused, no free credits")
            return .refusedEmptySource(missing: requested)
        }
        guard let fee = smallestFee() else { return Self.failed(account, "plan refused, fee estimate unavailable") }
        let (needed, overflow) = requested.addingReportingOverflow(fee)
        if overflow || needed > credits {
            Self.logRefusal(account, "plan refused, free credits short of the amount and its fee")
        } else if notesFallShort(of: requested, account: account) == true {
            Self.logRefusal(account, "plan refused, the free notes' best one-transfer payout short of the amount")
        } else {
            return Self.failed(account, "plan refused, free credits cover the amount and its fee")
        }
        return await shortfallOutcome(account: account, requested: requested)
    }

    /// Whether the free notes cannot pay `requested` whatever the transfer limit: the best payout over all of them,
    /// with the fee of each action count read, is below it. A payout the one-transfer limit alone keeps below the
    /// amount is not a shortage (the SDK refuses that as too many notes). `nil` when the notes or a fee the planner
    /// asked for are not read.
    private func notesFallShort(of requested: UInt64, account: UInt32) -> Bool? {
        guard let notes = noteValues(account), !notes.isEmpty else { return nil }
        var unreadFee = false
        let best = ShieldedSweepPlanner.bestCandidate(noteValues: notes, maxActions: max(notes.count, 2)) { actions in
            let fee = feeForActions(actions)
            if fee == nil { unreadFee = true }
            return fee
        }
        guard !unreadFee else { return nil }
        return (best?.amountCredits ?? 0) < requested
    }

    private static func logRefusal(_ account: UInt32, _ reason: String) {
        DWLogger.log("Identity shielded transfer plan \(IdentityShieldedLog.source(account)): \(reason)")
    }

    /// The free notes fall short (`walletOperationOutcome`): the sweep plan says by how much, when it spends every
    /// free note. Whether it did is the SDK's answer for one credit more than it carries, never a comparison with
    /// the shown balance, which may still count notes a pending spend holds. A sweep that carries less than the
    /// request answers `.refusedAboveOneTransfer` (free notes stay behind the one-transfer limit), `.refusedMissing`
    /// (what the request exceeds the sweep by) or `.failed`. A refused sweep answers `.refusedEmptySource` with no
    /// free credits, `.refusedUnmovableRemainder` when they are known to be unmovable, otherwise `.failed`. A
    /// failed sweep, a sweep that carries the request, or unread credits answer `.failed`.
    private func shortfallOutcome(account: UInt32, requested: UInt64) async -> IdentityShieldedPlanOutcome {
        switch await sweep(account: account) {
        case .success(let sweep):
            guard requested > sweep.amount else { return Self.failed(account, "sweep carries the amount") }
            return await notesLeftBehindOutcome(account: account, sweep: sweep, requested: requested)
        case .refused:
            // An empty account has no plan and so no fee: the whole amount is what is missing.
            guard let credits = await spendableUnlessCancelled(account) else { return .failed }
            guard credits > 0 else { return .refusedEmptySource(missing: requested) }
            return refusedSweepOutcome(account: account, credits: credits)
        case .failed:
            return .failed
        }
    }

    /// One credit more than the sweep: too many notes means free notes stay behind the one-transfer limit; a
    /// refused plan means the sweep spent every free note, so the shortfall is against it.
    private func notesLeftBehindOutcome(
        account: UInt32, sweep: IdentityShieldedSpendPlan, requested: UInt64
    ) async -> IdentityShieldedPlanOutcome {
        do {
            _ = try await planUnlessCancelled(account, .exact(sweep.amount + 1))
            return Self.failed(account, "one credit more fits")
        } catch PlatformWalletError.shieldedSpendTooManyNotes {
            return .refusedAboveOneTransfer(max: sweep.amount)
        } catch PlatformWalletError.walletOperation {
            return .refusedMissing(requested - sweep.amount)
        } catch {
            Self.logPlanError(error, account: account)
            return .failed
        }
    }

    /// `planAgain`: the sweep plan and the credits and notes read after it are three reads; a note that arrives
    /// between them leaves notes that do not add up to the rest. That is read once more from a new plan.
    private func sweepOutcome(account: UInt32, planAgain: Bool = true) async -> IdentityShieldedPlanOutcome {
        switch await sweep(account: account) {
        case .refused:
            return await refusedSweepOutcome(account: account)
        case .failed:
            return .failed
        case .success(let sweep):
            // What stays is the spendable credits the sweep leaves, never a shown balance with held notes in it.
            guard let credits = await spendableUnlessCancelled(account) else { return .failed }
            let rest = credits > sweep.totalInput ? credits - sweep.totalInput : 0
            guard rest > 0 else {
                return .fits(plan: sweep, amount: sweep.amount, fee: sweep.fee, total: sweep.totalDebited, stays: .none)
            }
            // The rest is the notes the sweep leaves: the SDK sweeps the largest first.
            let leftover = noteValues(account).map { Array($0.sorted(by: >).dropFirst(Int(sweep.noteCount))) }
            if planAgain, let leftover, leftover.reduce(UInt64(0), { $0 &+ $1 }) != rest {
                Self.logRefusal(account, "notes changed during the Max plan, planning again")
                return await sweepOutcome(account: account, planAgain: false)
            }
            let stays: IdentityShieldedStays
            switch canMove(rest, notes: leftover, account: account, named: "rest") {
            case .some(.moves):
                stays = .movable(rest)
            case .some(.unmovable):
                stays = .unmovableRemainder(rest)
            case .none:
                // Not told by the notes: only the estimate can show the rest cannot move.
                if let reason = notKnownUnmovable(rest, named: "rest") {
                    return Self.failed(account, "rest not judged: \(reason)")
                }
                stays = .unmovableRemainder(rest)
            }
            return .fits(plan: sweep, amount: sweep.amount, fee: sweep.fee, total: sweep.totalDebited, stays: stays)
        }
    }

    /// The SDK refused a sweep: unmovable only when the spendable credits are read, above zero, and no larger than
    /// a known smallest transfer fee. Otherwise (credits unread or zero, no fee estimate, or credits above the fee)
    /// its notes are not spendable now or the SDK failed: a failure.
    private func refusedSweepOutcome(account: UInt32) async -> IdentityShieldedPlanOutcome {
        guard let credits = await spendableUnlessCancelled(account) else { return .failed }
        return refusedSweepOutcome(account: account, credits: credits)
    }

    private func refusedSweepOutcome(account: UInt32, credits: UInt64) -> IdentityShieldedPlanOutcome {
        switch canMove(credits, notes: noteValues(account), account: account, named: "credits") {
        case .some(.unmovable(let why)):
            return .refusedUnmovableRemainder(why)
        case .some(.moves):
            return Self.failed(account, "refused sweep of notes that can move")
        case .none:
            break
        }
        if let reason = notKnownUnmovable(credits, named: "credits") {
            return Self.failed(account, "sweep refused: \(reason)")
        }
        return .refusedUnmovableRemainder(.notLargerThanFee)
    }

    /// A failure with no SDK error behind it: the reason is logged, the outcome is a plain failure.
    private static func failed(_ account: UInt32, _ reason: String) -> IdentityShieldedPlanOutcome {
        let source = IdentityShieldedLog.source(account)
        DWLogger.log("Identity shielded transfer plan \(source): failed reason=\(reason)")
        return .failed
    }

    /// Whether `credits`, held in the notes `notes`, can leave in one transfer: `.moves` when some set of them pays
    /// more than its own fee (the SDK's sweep rule: the largest notes first, a note joins only when it adds more
    /// than the fee it costs); otherwise unmovable, as not larger than the smallest fee or as split into notes worth
    /// less than their fee. `nil` when this cannot be told: the notes are not read, they do not add up to `credits`,
    /// or a fee estimate is missing. The one rule for every remainder label.
    private func canMove(
        _ credits: UInt64, notes: [UInt64]?, account: UInt32, named name: String
    ) -> IdentityShieldedMovability? {
        guard let notes else { return Self.notJudged(account, "\(name) notes not read") }
        let (sum, overflow) = notes.reduce((UInt64(0), false)) { partial, value in
            let next = partial.0.addingReportingOverflow(value)
            return (next.partialValue, partial.1 || next.overflow)
        }
        guard !overflow, sum == credits, !notes.isEmpty else {
            return Self.notJudged(account, "\(name) notes do not add up")
        }
        // The SDK's fee for every action count one transfer of these notes can have (at least two actions).
        let largest = max(min(notes.count, ShieldedActionBudget.maxActionsPerTransition), 2)
        var fees: [Int: UInt64] = [:]
        for actions in 2...largest {
            guard let fee = feeForActions(actions) else { return Self.notJudged(account, "fee estimate missing") }
            fees[actions] = fee
        }
        let payout = ShieldedSweepPlanner.bestCandidate(noteValues: notes, feeForActions: { fees[$0] })?
            .amountCredits ?? 0
        guard payout == 0 else { return .moves }
        // `fees[2]` is the smallest transfer fee: one note spent, two actions.
        return .unmovable(credits <= (fees[2] ?? 0) ? .notLargerThanFee : .splitBelowFee)
    }

    private static func notJudged(_ account: UInt32, _ reason: String) -> IdentityShieldedMovability? {
        DWLogger.log("Identity shielded transfer plan \(IdentityShieldedLog.source(account)): remainder not judged "
            + "reason=\(reason)")
        return nil
    }

    /// Why `credits` are not known to be unmovable, or `nil` when they are: above zero and no larger than the
    /// smallest transfer fee. Zero free credits mean a pending transfer holds every note, not a remainder.
    private func notKnownUnmovable(_ credits: UInt64, named name: String) -> String? {
        guard credits > 0 else { return "no free credits" }
        guard let fee = smallestFee() else { return "fee estimate unavailable" }
        return credits <= fee ? nil : "\(name) above the smallest fee"
    }

    private enum SweepResult {
        case success(IdentityShieldedSpendPlan)
        case refused
        case failed
    }

    private func sweep(account: UInt32) async -> SweepResult {
        do {
            return .success(try await planUnlessCancelled(account, .sweepAll))
        } catch PlatformWalletError.walletOperation {
            return .refused
        } catch {
            Self.logPlanError(error, account: account)
            return .failed
        }
    }

    /// The error behind a failed plan: its type, case and code, never Platform's text. No running wallet is no
    /// SDK error: the plan was never asked for.
    private static func logPlanError(_ error: Error, account: UInt32) {
        // A cancelled request asked the SDK nothing: there is no error to log.
        if error is CancellationError { return }
        if case LiveError.noRunningWallet = error {
            _ = failed(account, "no running wallet")
            return
        }
        DWLogger.log("Identity shielded transfer plan \(IdentityShieldedLog.source(account)): SDK error "
            + AppLogMessage.errorSummary(error))
    }

    private static func kind(of outcome: IdentityShieldedPlanOutcome) -> String {
        switch outcome {
        case .fits: return "fits"
        case .refusedMissing: return "refused, missing amount"
        case .refusedEmptySource: return "refused, empty source"
        case .refusedAboveOneTransfer: return "refused, above one transfer"
        case .refusedUnmovableRemainder: return "refused, unmovable remainder"
        case .failed: return "failed"
        }
    }
}

// MARK: - Live SDK call

extension IdentityShieldedTransferPlanner {
    /// No manager or no wallet runs: the SDK cannot be asked.
    enum LiveError: Error {
        case noRunningWallet
    }

    /// The account's spendable credits in the running SDK's local snapshot, notes a pending spend holds excluded.
    static func liveSpendable(_ account: UInt32) async -> UInt64? {
        await spendable(account: account, read: {
            // A cancelled request reads nothing more, a retry after the pause included.
            try Task.checkCancellation()
            guard let manager = SwiftDashSDKHost.shared.manager,
                  let wallet = SwiftDashSDKHost.shared.wallet else { return nil }
            return try await manager.localShieldedBalanceSnapshot(walletId: wallet.walletId)
        }, pause: { try? await Task.sleep(nanoseconds: 50_000_000) })
    }

    /// Reads `account`'s spendable credits through `read` (`nil`: no manager or no wallet runs). The SDK answers a
    /// busy store (`walletOperation`) or a binding that changed during the read with an error a fresh read may not
    /// repeat, so the shared snapshot retry reads those again up to twice after `pause`. Every case without credits
    /// is logged by name and gives `nil`.
    static func spendable(
        account: UInt32,
        read: @MainActor () async throws -> ShieldedLocalBalanceState?,
        pause: () async -> Void
    ) async -> UInt64? {
        let state: ShieldedLocalBalanceState?
        do {
            state = try await ShieldedBalanceController.readLocalSnapshot(
                load: read, isBindingChange: isReadAgain, pause: pause)
        } catch is CancellationError {
            return nil
        } catch {
            return notRead(account, AppLogMessage.errorSummary(error))
        }
        guard let state else { return notRead(account, "no running wallet") }
        switch state {
        case .unbound:
            return notRead(account, "unbound")
        case .restoreIncomplete:
            return notRead(account, "restore incomplete")
        case .ready(let snapshot):
            guard let balance = snapshot.accounts[account] else { return notRead(account, "account missing") }
            // A balance as the account's own reader takes it: Shielded's restored figure is its balance (the sync
            // owner shows it), an identity account's counts only once scanned this session (its store says
            // Syncing before); no history is never a balance (the SDK: zero proves nothing).
            switch balance.source {
            case .scannedThisSession:
                return balance.spendableCredits
            case .restored:
                return account == 0 ? balance.spendableCredits : notRead(account, "restored, not scanned this session")
            case .noHistory:
                return notRead(account, "no history")
            }
        }
    }

    private static func isReadAgain(_ error: Error) -> Bool {
        if case PlatformWalletError.walletOperation = error { return true }
        if case ShieldedLocalBalanceReadError.bindingChanged = error { return true }
        return false
    }

    private static func notRead(_ account: UInt32, _ reason: String) -> UInt64? {
        let source = IdentityShieldedLog.source(account)
        DWLogger.log("Identity shielded transfer plan \(source): spendable not read \(reason)")
        return nil
    }

    /// The smallest transfer fee the running SDK estimates: a transfer of one note has two actions. `nil` when no
    /// manager runs or the estimate fails.
    static func liveSmallestFee() -> UInt64? {
        liveSmallestFee { try SwiftDashSDKHost.shared.manager?.estimateShieldedFee(kind: .transfer, numActions: 2) }
    }

    /// `estimate`'s fee; a failed estimate is logged by its type and case and gives `nil`.
    static func liveSmallestFee(estimate: () throws -> UInt64?) -> UInt64? {
        do {
            return try estimate()
        } catch {
            let summary = AppLogMessage.errorSummary(error)
            DWLogger.log("Identity shielded transfer plan: fee estimate failed reason=\(summary)")
            return nil
        }
    }

    /// The values of `account`'s unspent notes in the running wallet's store; `nil` without one or when the fetch
    /// fails.
    static func liveNoteValues(_ account: UInt32) -> [UInt64]? {
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let container = SwiftDashSDKHost.shared.modelContainer else { return nil }
        return ShieldedTransferCoordinator.unspentNoteValuesIfRead(
            in: container.mainContext, walletId: wallet.walletId, account: account)
    }

    /// The running SDK's transfer fee for `actions` actions; `nil` when no manager runs or the estimate fails.
    static func liveFee(actions: Int) -> UInt64? {
        liveSmallestFee {
            try SwiftDashSDKHost.shared.manager?.estimateShieldedFee(kind: .transfer, numActions: actions)
        }
    }

    /// The plan call over the running SDK for the active wallet; throws when no wallet is running,
    /// which the planner reports as `.failed`.
    static func livePlanCall() -> PlanCall {
        { account, amount in
            guard let manager = SwiftDashSDKHost.shared.manager,
                  let wallet = SwiftDashSDKHost.shared.wallet else { throw LiveError.noRunningWallet }
            let sdkAmount: ShieldedSpendAmount
            switch amount {
            case .exact(let value): sdkAmount = .exact(value)
            case .sweepAll: sdkAmount = .sweepAll
            }
            let plan = try await manager.shieldedPlanSpend(
                walletId: wallet.walletId, account: account, kind: .transfer, amount: sdkAmount)
            return IdentityShieldedSpendPlan(plan)
        }
    }
}
