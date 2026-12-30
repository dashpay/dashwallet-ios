import Foundation
import SwiftDashSDK

/// Why a request needs more care than another, and the PIN whatever the
/// security settings say.
struct AppSignRisk: Equatable {
    enum Level: Int, Comparable {
        case normal, high, critical
        static func < (left: Level, right: Level) -> Bool { left.rawValue < right.rawValue }
    }

    enum Reason: Equatable {
        case addsMasterKey
        /// A transfer or CRITICAL key bound to no contract. A budget or an expiry
        /// does not change that: a budget counts credits only, not tokens, and it
        /// can be set to a number that limits nothing.
        case addsUnlimitedKey
        case turnsOffMasterKey
        /// The transition holds the recipient encrypted, so the wallet cannot
        /// tell its own shielded address from another.
        case shieldsToUnknownAddress
        case givesAwayDocument
        case sellsDocument
        case issuesTokens
        case changesContract
        /// An action this version has no words for.
        case unknownAction

        var level: Level {
            switch self {
            case .addsMasterKey, .addsUnlimitedKey: return .critical
            case .turnsOffMasterKey, .shieldsToUnknownAddress, .givesAwayDocument, .sellsDocument, .issuesTokens,
                 .changesContract, .unknownAction: return .high
            }
        }
    }

    let reasons: [Reason]

    var level: Level { reasons.map(\.level).max() ?? .normal }
}

/// What a request does, as far as approving it depends on it: what leaves the
/// identity, and how risky it is.
struct AppSignEffects: Equatable {
    /// Credits sent to someone, in the request's order.
    let moves: [AppSignMove]
    /// The limits it gives to a key of the identity.
    let keyLimits: AppSignKeyLimits?
    /// Everything the request spends besides fees; `nil` when the wallet
    /// cannot tell.
    let spentCredits: UInt64?
    /// What Platform is expected to charge on top.
    let estimatedFeeCredits: UInt64
    /// The app asks to pay more than the usual processing fee.
    let raisesFee: Bool
    let risk: AppSignRisk
    /// It adds a MASTER key, turns one off, or is signed with one.
    let involvesMasterKey: Bool
    /// It adds or turns off keys, or changes a key's limits.
    let changesKeys: Bool

    var neededCredits: UInt64? {
        spentCredits.map { $0.addingClamped(estimatedFeeCredits) }
    }

    /// How the user has to authenticate: as for a payment of what the request
    /// spends, its fee, and `topUpDuffs` for a top-up that comes with it. One
    /// that spends nothing at the usual fee counts as no payment.
    func authorization(topUpDuffs: UInt64) -> AppSignAuthorization {
        guard risk.level == .normal, let spentCredits, let neededCredits else { return .pin }
        let credits = spentCredits == 0 && !raisesFee ? 0 : neededCredits
        let creditsPerDuff = PlatformCreditsFormatter.creditsPerDuff
        let duffs = credits / creditsPerDuff + (credits % creditsPerDuff == 0 ? 0 : 1)
        return .payment(duffs: duffs.addingClamped(topUpDuffs))
    }

    init(
        _ review: AppTransitionReview, transition: Data, isMainnet: Bool, identityKeys: [UInt32: AppSignIdentityKey],
        shieldFee: (_ actions: Int) -> UInt64? = { _ in nil }
    ) {
        let summary = review.summary
        var reasons: [AppSignRisk.Reason] = []
        var masterKeyChanges = false
        var fee = AppSignFeeEstimate(transitionBytes: transition.count, feeIncrease: summary.userFeeIncrease)
        func add(_ reason: AppSignRisk.Reason) {
            if !reasons.contains(reason) { reasons.append(reason) }
        }

        switch summary.kind {
        case .creditTransfer(let transfer):
            moves = [AppSignMove(destination: .identity(transfer.recipientId), credits: transfer.amount)]
            spentCredits = transfer.amount
            changesKeys = false
        case .identityUpdate(let update):
            for key in update.addPublicKeys {
                if key.securityLevel == .master {
                    masterKeyChanges = true
                    add(.addsMasterKey)
                } else if key.purpose == .transfer || key.securityLevel == .critical,
                          key.contractBounds == nil {
                    add(.addsUnlimitedKey)
                }
            }
            if update.disablePublicKeyIds.contains(where: { identityKeys[$0]?.securityLevel == .master }) {
                masterKeyChanges = true
                add(.turnsOffMasterKey)
            }
            fee.addKeys(update.addPublicKeys.count)
            moves = []
            spentCredits = 0
            changesKeys = true
        case .batch(let batch):
            var spent: UInt64 = 0
            var isSpentKnown = true
            for row in batch.transitions {
                switch row {
                case .document(let document):
                    if let reason = Self.risk(ofDocumentAction: document.action) { add(reason) }
                    if document.action == "Purchase" { spent = spent.addingClamped(document.amount ?? 0) }
                    spent = spent.addingClamped(AppSignFeeEstimate.votingFund(in: row.details))
                    // The contract charges for it, in an amount that only the decoded fields tell.
                    if AppSignFeeEstimate.hasActionFees(in: row.details) { isSpentKnown = false }
                case .token(let token):
                    if let reason = Self.risk(ofTokenAction: token.action) { add(reason) }
                    if token.action == "DirectPurchase" { spent = spent.addingClamped(token.amount ?? 0) }
                }
            }
            fee.addBatchedTransitions(batch.transitions.count)
            moves = []
            spentCredits = isSpentKnown ? spent : nil
            changesKeys = false
        case .dataContractCreate(let contract):
            fee.addContract(documentTypes: contract.documentTypeNames.count)
            moves = []
            spentCredits = 0
            changesKeys = false
        case .dataContractUpdate(let contract):
            add(.changesContract)
            // Platform charges the whole registration again.
            fee.addContract(documentTypes: contract.documentTypeNames.count)
            moves = []
            spentCredits = 0
            changesKeys = false
        case .other:
            let variant = AppSignTransitionReader.variant(of: transition)
            let read = AppSignTransitionReader.moves(in: transition, isMainnet: isMainnet)
            moves = read ?? []
            changesKeys = variant == .keyLimitsUpdate
            switch variant {
            case .creditWithdrawal, .creditTransferToAddresses, .shieldFromIdentity:
                spentCredits = read.map { $0.reduce(0) { $0.addingClamped($1.credits) } }
            case .masternodeVote, .keyLimitsUpdate, .contractUserModeration, .contractFeeClaim:
                spentCredits = 0
            case .creditTransfer, nil:
                spentCredits = nil
            }
            if variant == .shieldFromIdentity {
                add(.shieldsToUnknownAddress)
                let actions = AppSignTransitionReader.shieldActions(in: transition) ?? 2
                fee.addShield(estimate: shieldFee(actions), actions: actions)
            }
            if variant == .creditWithdrawal { fee.addWithdrawal() }
            if variant == .creditTransferToAddresses { fee.addAddressOutputs(moves.count) }
        }
        estimatedFeeCredits = fee.credits
        raisesFee = summary.userFeeIncrease > 0
        keyLimits = AppSignTransitionReader.keyLimits(in: transition)
        risk = AppSignRisk(reasons: reasons)
        involvesMasterKey = masterKeyChanges || review.signingKey.securityLevel == .master
    }

    private static func risk(ofDocumentAction action: String) -> AppSignRisk.Reason? {
        switch action {
        case "Create", "Replace", "Delete", "IndexOnlyDelete", "Erase", "Purchase": return nil
        case "Transfer": return .givesAwayDocument
        case "UpdatePrice": return .sellsDocument
        default: return .unknownAction
        }
    }

    private static func risk(ofTokenAction action: String) -> AppSignRisk.Reason? {
        switch action {
        case "Transfer", "Claim", "DirectPurchase": return nil
        case "Mint", "Burn", "Freeze", "Unfreeze", "DestroyFrozenFunds", "EmergencyAction", "ConfigUpdate",
             "SetPriceForDirectPurchase": return .issuesTokens
        default: return .unknownAction
        }
    }
}

/// How approving a request asks for the user: like a payment of an amount, or
/// with the PIN alone.
enum AppSignAuthorization: Equatable {
    case payment(duffs: UInt64)
    case pin
}

/// What Platform is expected to charge for a request, to compare with the
/// identity's balance before it is approved. Platform meters the real fee when
/// it executes the transition; the SDK has an estimate for a shield only.
struct AppSignFeeEstimate: Equatable {
    /// Paid to process any transition; the app may have raised it.
    private var processing: UInt64 = 20_000_000
    /// Storage and registrations, which the raise does not apply to.
    private var fixed: UInt64
    private let feeIncrease: UInt16

    /// Credits for each byte that stays on Platform (Platform's storage fee).
    private static let creditsPerStoredByte: UInt64 = 27_000
    /// `credit_withdrawal` of Platform's minimum fees.
    private static let withdrawalMinimum: UInt64 = 400_000_000
    /// What adding a key costs. Two messaging keys cost 59,225,580 credits
    /// together on testnet, processing included (2026-12-24).
    static let creditsPerKey: UInt64 = 25_000_000

    init(transitionBytes: Int, feeIncrease: UInt16) {
        fixed = 0
        self.feeIncrease = feeIncrease
        self.transitionBytes = UInt64(transitionBytes)
    }

    private let transitionBytes: UInt64

    var credits: UInt64 {
        let raise = processing.multipliedReportingOverflow(by: UInt64(feeIncrease))
        return processing.addingClamped(raise.overflow ? .max : raise.partialValue / 100).addingClamped(fixed)
    }

    /// Platform's minimum for a withdrawal.
    mutating func addWithdrawal() {
        processing = max(processing, Self.withdrawalMinimum)
    }

    mutating func addAddressOutputs(_ count: Int) {
        processing += UInt64(count) * 6_000_000
    }

    /// The SDK estimates this one. Without its answer, what protocol 14 asks
    /// for at least: about 0.00075 DASH an action.
    mutating func addShield(estimate: UInt64?, actions: Int) {
        processing = max(processing, estimate ?? UInt64(max(actions, 2)) * 75_000_000)
    }

    mutating func addKeys(_ count: Int) {
        fixed += UInt64(count) * Self.creditsPerKey
    }

    mutating func addBatchedTransitions(_ count: Int) {
        processing += UInt64(max(0, count - 1)) * 10_000_000
        fixed += transitionBytes * Self.creditsPerStoredByte
    }

    /// 0.1 DASH to register a contract and 0.02 for each document type. Its
    /// indexes and tokens cost more, which the SDK's summary does not count.
    mutating func addContract(documentTypes: Int) {
        if documentTypes > 0 {
            fixed += 10_000_000_000 + UInt64(documentTypes) * 2_000_000_000
        }
        fixed += transitionBytes * Self.creditsPerStoredByte
    }

    /// The most credits a contested document sets aside for its vote.
    static func votingFund(in details: String?) -> UInt64 {
        fields("prefunded voting balance", in: details).reduce(0) { sum, value in
            sum.addingClamped(UInt64(value.prefix { ("0" ... "9").contains($0) }) ?? 0)
        }
    }

    static func hasActionFees(in details: String?) -> Bool {
        !fields("action fees", in: details).isEmpty
    }

    /// The values of the decoded field `name`. The SDK writes each field on a
    /// line of its own; text the app supplies is quoted and its line breaks
    /// are escaped, so it cannot pass for one.
    private static func fields(_ name: String, in details: String?) -> [Substring] {
        (details ?? "").split(separator: "\n").filter { $0.hasPrefix(name + ": ") }.map { $0.dropFirst(name.count + 2) }
    }
}

extension UInt64 {
    func addingClamped(_ other: UInt64) -> UInt64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? .max : sum
    }
}
