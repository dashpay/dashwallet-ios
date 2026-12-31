//
//  DWIdentityRegistrationCoordinator.swift
//  DashWallet
//
//  App-scoped singleton orchestrator for SwiftDashSDK-backed DashPay
//  identity + DPNS username registration.
//
//  Sequence:
//    1. PIN / biometric gate via DWIdentityAuthorizer.
//    2. Pre-derive identity public keys + persist privates to Keychain
//       (`ManagedPlatformWallet.prePersistIdentityKeysForRegistration`).
//    3. Build asset-lock tx + broadcast + wait for IS/CL + submit
//       IdentityCreate state transition
//       (`registerIdentityWithFunding`). Once sent, it is a pending
//       operation of the wallet until the SDK proves its outcome.
//    4. Submit DPNS preorder + register state transitions
//       (`registerDpnsName`).
//    5. Mirror success into DWGlobalOptions for the legacy Obj-C
//       identity-read sites.
//
//  Progress is exposed two ways:
//    - `@Published phase` mirrored from `DWIdentityRegistrationController`
//      (idle / preparingKeys / inFlight / completed / failed).
//    - `@Published assetLockStatus` polled from SwiftData every 0.5s
//      while `phase == .inFlight`, sourced from the matching
//      `PersistentAssetLock` row.
//  The `DWRegistrationPhaseAdapter` collapses both onto the existing
//  3-state `DWDPRegistrationState` for the `DWDPRegistrationStatusViewController`
//  UI.
//
//  v1 scope:
//    - Single identity per wallet (`identityIndex` pinned at 0).
//    - Four funding paths:
//      * Core-funded via `registerIdentityWithFunding` (legacy default).
//      * Platform Payment via `registerIdentityFromAccountAddresses` —
//        spends credits already on the wallet's own Platform addresses,
//        classical and post-quantum.
//        Skips the Core-chain asset-lock IS/CL wait.
//      * Shielded via `shieldedIdentityCreateFromPool` (Type 20) —
//        spends a fixed exit denomination from the wallet's Orchard
//        pool. Pre-flighted against `ShieldedIdentityFundingReadiness`
//        (funding / maturity / pool-size gates); no asset-lock.
//      * Invitation via `claimInvitation` (DIP-13) — consumes the
//        voucher asset-lock the INVITER built; entered through
//        `startClaimInvitation(username:invitationURI:)` only.
//    - Core-funded registrations survive process interruption:
//      a persisted identity is continued at DPNS, otherwise the
//      original tracked asset lock is resumed by outpoint. When the
//      earlier registration of that lock had executed, the resume
//      returns the identity it registered and signs nothing.
//

import Combine
import CryptoKit
import Foundation
import SwiftData
import SwiftDashSDK

/// Tells the screens whether the Platform balance can pay for a top-up or a
/// new identity, and by how much it falls short.
///
/// Counts the wallet's classical (P2PKH) and post-quantum (P2PQKH) addresses,
/// from which the SDK selects the inputs itself
/// (`topUpIdentityFromAccountAddresses`, `registerIdentityFromAccountAddresses`).
/// The figures here come from the balances last synced; the SDK's own check,
/// on the balances it reads from Platform, decides.
///
/// The first input in canonical address order pays the fee, so the reserve is
/// counted on that address. From protocol 16 the SDK keeps the archive fee of
/// the transition's bytes on top of it and states that figure nowhere before
/// the call: an amount within it of the balance is offered here and refused by
/// the SDK before anything is sent.
enum PlatformPaymentIdentityFundingPolicy {
    static let creditsPerDuff = PlatformCreditsFormatter.creditsPerDuff

    /// 0.002 DASH of headroom kept on the fee-source (BTreeMap input 0)
    /// address, and the reserve a top-up names to the SDK. The observed identity-from-addresses base fee is ~0.0004 DASH
    /// (`required 41500000` credits), so this keeps a ~5x margin that also
    /// absorbs metered execution cost and additional-input overhead.
    ///
    /// It is deliberately much smaller than a typical Platform-address payment
    /// (~0.01 DASH): the reserve doubles as the *minimum* balance an address
    /// must hold to qualify as the fee source, and any smaller-hash address
    /// below it is dropped from the plan (it cannot be a valid input 0). An
    /// oversized reserve therefore strands funds — e.g. a 0.05 DASH balance
    /// fragmented across 0.03 + 0.01 + 0.01 addresses would be rejected if the
    /// reserve exceeded 0.01. Keeping it at 0.002 lets realistic fragments
    /// remain usable fee sources while still covering the fee.
    ///
    /// It covers a top-up, and a new identity with classical keys. The fee of
    /// a new identity with post-quantum keys is higher: pass
    /// `NewIdentityFeeReserve`'s figure for one.
    ///
    /// TODO(SwiftDashSDK): replace this reserve with the SDK's authoritative
    /// address-funded fee estimate once one is exposed.
    static let feeHeadroomCredits: UInt64 = 200_000_000

    struct Candidate: Equatable {
        /// The type byte of the address's storage bytes.
        static let postQuantumAddressType: UInt8 = 2

        let addressType: UInt8
        let hash: Data
        let balance: UInt64
        /// The Platform payment account the address belongs to.
        var accountIndex: UInt32 = 0

        /// `PlatformAddress` storage bytes: the type byte and the hash.
        var storageBytes: Data { Data([addressType]) + hash }

        /// The own address with these storage bytes: its row among
        /// `candidates`, or with no credits when it has none there.
        static func of(storageBytes: Data, among candidates: [Candidate]) -> Candidate? {
            guard let type = storageBytes.first else { return nil }
            return candidates.first { $0.storageBytes == storageBytes }
                ?? Candidate(addressType: type, hash: Data(storageBytes.dropFirst()), balance: 0)
        }
    }

    enum PlanningError: Error, Equatable {
        case insufficient(required: UInt64, available: UInt64)
    }

    static func requiredAvailableCredits(
        fundingDuffs: UInt64,
        feeReserveCredits: UInt64 = feeHeadroomCredits
    ) -> UInt64 {
        let (fundingCredits, multiplicationOverflow) =
            fundingDuffs.multipliedReportingOverflow(by: creditsPerDuff)
        guard !multiplicationOverflow else { return .max }
        let (required, additionOverflow) =
            fundingCredits.addingReportingOverflow(feeReserveCredits)
        return additionOverflow ? .max : required
    }

    static func canFund(
        candidates: [Candidate],
        fundingDuffs: UInt64,
        feeReserveCredits: UInt64 = feeHeadroomCredits
    ) -> Bool {
        let (targetCredits, overflow) =
            fundingDuffs.multipliedReportingOverflow(by: creditsPerDuff)
        guard !overflow else { return false }
        return (try? requireFunding(
            candidates: candidates,
            targetCredits: targetCredits,
            feeReserveCredits: feeReserveCredits)) != nil
    }

    /// The active wallet's funded Platform addresses of both types, as last
    /// synced.
    @MainActor
    static func currentCandidates() throws -> [Candidate] {
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let modelContainer = SwiftDashSDKHost.shared.modelContainer else {
            return []
        }
        return try candidates(
            walletId: wallet.walletId,
            modelContainer: modelContainer)
    }

    @MainActor
    static func candidates(
        walletId: Data,
        modelContainer: ModelContainer
    ) throws -> [Candidate] {
        let descriptor = FetchDescriptor<PersistentAccount>(
            predicate: #Predicate { account in
                account.accountType == 14
                    && account.wallet.walletId == walletId
            }
        )
        let accounts = try modelContainer.mainContext.fetch(descriptor)
        let networkRaw = accounts.first?.wallet.networkRaw
        let classical = accounts
            .flatMap { $0.platformAddresses }
            .map {
                Candidate(
                    addressType: $0.addressType,
                    hash: $0.addressHash,
                    balance: $0.balance,
                    accountIndex: $0.accountIndex)
            }
        // A balance here is one Platform proved, and only a network that has
        // the address type can prove one: no version check is needed.
        let postQuantum = try modelContainer.mainContext.fetch(
            FetchDescriptor<PersistentPlatformP2pqkhAddress>(predicate: #Predicate { $0.walletId == walletId }))
            .filter { networkRaw == nil || $0.networkRaw == networkRaw }
            .map {
                Candidate(
                    addressType: Candidate.postQuantumAddressType,
                    hash: $0.addressHash,
                    balance: $0.balance ?? 0,
                    accountIndex: $0.accountIndex)
            }
        return (classical + postQuantum).filter { $0.balance > 0 }
    }

    @MainActor
    static func canFundCurrentWallet(fundingDuffs: UInt64) -> Bool {
        guard let candidates = try? currentCandidates() else { return false }
        return canFund(
            candidates: candidates,
            fundingDuffs: fundingDuffs)
    }

    /// The addresses one payment can spend: the SDK selects within a single
    /// account, the one `PlatformAddressSyncCoordinator.fundingAccountIndex`
    /// names by the same rule, so credits of other accounts do not count.
    private static func ofFundingAccount(_ candidates: [Candidate]) -> [Candidate] {
        let rows = candidates.map { OwnPlatformFunds.Row(accountIndex: $0.accountIndex, balance: $0.balance) }
        guard let account = OwnPlatformFunds.transferAccount(classical: rows, postQuantum: []) else { return [] }
        return candidates.filter { $0.accountIndex == account }
    }

    /// The credits on the account a payment would spend from.
    static func fundingAccountCredits(candidates: [Candidate]) -> UInt64 {
        totalCredits(of: ofFundingAccount(candidates))
    }

    /// Saturating credit total of `candidates`.
    private static func totalCredits(of candidates: [Candidate]) -> UInt64 {
        candidates.reduce(UInt64(0)) {
            let (sum, overflow) = $0.addingReportingOverflow($1.balance)
            return overflow ? .max : sum
        }
    }

    /// The candidates that can pay, in PlatformAddress/BTreeMap order (Rust's
    /// derived order compares the address variant first — P2PKH, P2SH, then
    /// P2PQKH — then the hash), plus their saturating credit total.
    ///
    /// Any selected address before the fee source would become BTreeMap
    /// input 0 itself, so leading addresses that cannot retain the reserve
    /// are skipped and the plan draws exclusively from the viable suffix.
    /// `nil` when no address can be the fee source.
    private static func usableSelection(
        candidates: [Candidate],
        feeReserveCredits: UInt64 = feeHeadroomCredits
    ) -> (usable: [Candidate], availableCredits: UInt64)? {
        let sorted = ofFundingAccount(candidates)
            .filter { $0.balance > 0 }
            .sorted { lhs, rhs in
                if lhs.addressType != rhs.addressType {
                    return lhs.addressType < rhs.addressType
                }
                return lhs.hash.lexicographicallyPrecedes(rhs.hash)
            }
        guard let feeSourceIndex = sorted.firstIndex(where: {
            $0.balance > feeReserveCredits
        }) else { return nil }
        let usable = Array(sorted[feeSourceIndex...])
        return (usable, totalCredits(of: usable))
    }

    /// Largest funding amount `requireFunding` accepts from `candidates`, in
    /// whole duffs (floored). Input 0 contributes
    /// `balance − reserve` and every later input its full balance, so the
    /// ceiling is the usable total minus the retained fee headroom. 0 when
    /// no address qualifies as the fee source.
    static func maxFundableDuffs(candidates: [Candidate]) -> UInt64 {
        guard let (_, availableCredits) = usableSelection(candidates: candidates),
              availableCredits > feeHeadroomCredits
        else { return 0 }
        return (availableCredits - feeHeadroomCredits) / creditsPerDuff
    }

    /// The smallest penalty Platform keeps from a Type-20 create that failed its key check: the
    /// flat key-collision penalty (10_000_000), the Shielded proof verification (100_000_000) and
    /// one action's processing (22_000_000). The return is at most the denomination minus this.
    static let minimumCreateFailurePenaltyCredits: UInt64 = 132_000_000

    /// A bound on the same penalty: six actions, the most a Type-20 create carries, add
    /// 132_000_000 to the fixed part, and the metered processing fee stays far below the rest.
    /// An increase further below the denomination is not taken as the return.
    static let maximumCreateFailurePenaltyCredits: UInt64 = 500_000_000

    /// The increase from `snapshotCredits` to `currentCredits` in whole duffs
    /// (rounded down) when it can be the return of a failed Type-20 create:
    /// the denomination minus a penalty between the minimum and the maximum
    /// above. `nil` for any other increase, which keeps the wallet checking.
    static func returnedDuffs(
        snapshotCredits: UInt64,
        currentCredits: UInt64,
        exitDenominationDuffs: UInt64
    ) -> UInt64? {
        guard currentCredits > snapshotCredits else { return nil }
        let increase = currentCredits - snapshotCredits
        let (denominationCredits, overflow) =
            exitDenominationDuffs.multipliedReportingOverflow(by: creditsPerDuff)
        guard !overflow,
              denominationCredits > minimumCreateFailurePenaltyCredits else { return nil }
        let highest = denominationCredits - minimumCreateFailurePenaltyCredits
        let lowest = denominationCredits > maximumCreateFailurePenaltyCredits
            ? denominationCredits - maximumCreateFailurePenaltyCredits : 0
        guard increase >= lowest, increase <= highest else { return nil }
        let duffs = increase / creditsPerDuff
        return duffs > 0 ? duffs : nil
    }

    /// The smallest whole-duff top-up to the `nextReceive` address after which
    /// `canFund` accepts `fundingDuffs`; 0 when it already accepts. Binary
    /// search over `canFund`, which is monotone in the top-up: more balance on
    /// one address never shrinks the usable suffix or its total. The upper
    /// bound puts more than the required credits on `nextReceive` alone, which
    /// is always inside the usable suffix. `UInt64.max` when `fundingDuffs`
    /// can never be accepted (credit overflow).
    static func amountToAddDuffs(
        candidates: [Candidate],
        nextReceive: Candidate,
        fundingDuffs: UInt64,
        feeReserveCredits: UInt64 = feeHeadroomCredits
    ) -> UInt64 {
        guard !canFund(
            candidates: candidates, fundingDuffs: fundingDuffs, feeReserveCredits: feeReserveCredits)
        else { return 0 }

        func accepts(_ addedDuffs: UInt64) -> Bool {
            let (addedCredits, overflow) = addedDuffs.multipliedReportingOverflow(by: creditsPerDuff)
            let added = overflow ? UInt64.max : addedCredits
            var plan = candidates
            let index = plan.firstIndex {
                $0.addressType == nextReceive.addressType && $0.hash == nextReceive.hash
            }
            let (sum, sumOverflow) = (index.map { plan[$0].balance } ?? nextReceive.balance)
                .addingReportingOverflow(added)
            let toppedUp = Candidate(
                addressType: nextReceive.addressType,
                hash: nextReceive.hash,
                balance: sumOverflow ? .max : sum,
                accountIndex: nextReceive.accountIndex)
            if let index { plan[index] = toppedUp } else { plan.append(toppedUp) }
            return canFund(candidates: plan, fundingDuffs: fundingDuffs, feeReserveCredits: feeReserveCredits)
        }

        var high = requiredAvailableCredits(
            fundingDuffs: fundingDuffs, feeReserveCredits: feeReserveCredits) / creditsPerDuff + 1
        guard accepts(high) else { return .max }
        var low: UInt64 = 0 // rejected
        while high - low > 1 {
            let middle = low + (high - low) / 2
            if accepts(middle) { high = middle } else { low = middle }
        }
        return high
    }

    /// Throws `PlanningError.insufficient` when `candidates` cannot supply
    /// `targetCredits` and leave the fee source its reserve.
    static func requireFunding(
        candidates: [Candidate],
        targetCredits: UInt64,
        feeReserveCredits: UInt64 = feeHeadroomCredits
    ) throws {
        let (sum, overflow) = targetCredits.addingReportingOverflow(feeReserveCredits)
        let required = overflow ? UInt64.max : sum
        guard let (_, available) = usableSelection(
            candidates: candidates, feeReserveCredits: feeReserveCredits) else {
            throw PlanningError.insufficient(
                required: required, available: fundingAccountCredits(candidates: candidates))
        }
        guard available >= required else {
            throw PlanningError.insufficient(required: required, available: available)
        }
    }

    /// The shortfall behind `error`, a refusal of an address-funded top-up or
    /// registration, or `error` itself. The SDK gives its own selection
    /// refusals no case that tells them from its other refusals, so one made
    /// before sending counts as a shortfall when `candidates`, the addresses
    /// as last synced, cannot pay either.
    static func shortfall(
        behind error: Error,
        candidates: [Candidate],
        targetCredits: UInt64,
        feeReserveCredits: UInt64 = feeHeadroomCredits
    ) -> Error {
        guard (error as? PlatformWalletError)?.payment?.delivery == .notSent else { return error }
        do {
            try requireFunding(
                candidates: candidates, targetCredits: targetCredits, feeReserveCredits: feeReserveCredits)
            return error
        } catch let shortfall {
            return shortfall
        }
    }
}

// MARK: - Completion collaborators

/// The in-flight contested-name bookkeeping a completed registration clears.
/// Production is `DWContestedNameStatusService.shared`.
@MainActor
protocol ContestedNamePendingClearing: AnyObject {
    func clearPending(label: String, for network: Network, walletId: Data?)
}

extension DWContestedNameStatusService: ContestedNamePendingClearing {}

/// The username form draft a completed registration clears. Production is
/// `UsernameRegistrationDraftStore`.
@MainActor
protocol UsernameRegistrationDraftClearing {
    func clear(for scope: UsernameRegistrationDraftStore.Scope)
}

extension UsernameRegistrationDraftStore: UsernameRegistrationDraftClearing {}

/// The wallet calls that finish a registration whose Core lock is already
/// paid. Production is `ManagedPlatformWallet`; the recovery test substitutes
/// a recorder, which is why the identity type is associated rather than the
/// SDK class (its initializer is internal to the SDK).
protocol IdentityLockResuming {
    associatedtype ResumedIdentity
    var walletId: Data { get }
    func loadIdentity(atIndex identityIndex: UInt32) async throws -> Identifier?
    func resumeIdentityWithAssetLock(
        outPointTxid: Data,
        outPointVout: UInt32,
        identityIndex: UInt32,
        identityPubkeys: [ManagedPlatformWallet.IdentityPubkey],
        signer: KeychainSigner
    ) async throws -> (Identifier, ResumedIdentity)
}

extension ManagedPlatformWallet: IdentityLockResuming {
    func loadIdentity(atIndex identityIndex: UInt32) async throws -> Identifier? {
        try await loadIdentity(atIndex: identityIndex, storage: WalletStorage())
    }

    func resumeIdentityWithAssetLock(
        outPointTxid: Data,
        outPointVout: UInt32,
        identityIndex: UInt32,
        identityPubkeys: [IdentityPubkey],
        signer: KeychainSigner
    ) async throws -> (Identifier, ManagedIdentity) {
        // `false`: an invitation's voucher is never spent by a recovery.
        try await resumeIdentityWithAssetLock(
            outPointTxid: outPointTxid,
            outPointVout: outPointVout,
            identityIndex: identityIndex,
            identityPubkeys: identityPubkeys,
            signer: signer,
            consumeInvitationVoucher: false)
    }
}

extension DWIdentityRegistrationCoordinator {
    /// What the registration completion step writes and checks beside the
    /// SDK. Production clears the contested-name bookmark and the form draft
    /// and checks the host's active context; the completion test substitutes
    /// recorders so the step runs without a wallet.
    struct Collaborators {
        var contestedNames: any ContestedNamePendingClearing
        var draftStore: any UsernameRegistrationDraftClearing
        /// `isActiveContext(walletId:network:)`: the host runs `walletId` on
        /// `network` and both are the selected ones.
        var isActiveContext: @MainActor (Data, Network) -> Bool
        /// Where a charged Shielded registration failure is recorded.
        var shieldedFailureStore = ShieldedChargedFailureStore()

        @MainActor
        static var production: Collaborators {
            Collaborators(
                contestedNames: DWContestedNameStatusService.shared,
                draftStore: UsernameRegistrationDraftStore(),
                isActiveContext: { DWIdentityRegistrationCoordinator.isActiveContext(walletId: $0, network: $1) })
        }
    }
}

@MainActor
final class DWIdentityRegistrationCoordinator: ObservableObject {

    static let shared = DWIdentityRegistrationCoordinator()

    private let collaborators: Collaborators

    private static let logger = AppLogger(category: "identity-registration")

    /// v1 pins identityIndex to 0; dashwallet only ever has one
    /// DashPay identity per wallet. The invitation check reads it too.
    static let pinnedIdentityIndex: UInt32 = 0

    /// BIP44 account index used for asset-lock funding. dashwallet
    /// uses the default account only.
    private static let defaultAccountIndex: UInt32 = 0

    /// Asset-lock polling interval while `phase == .inFlight`. The
    /// FFI emits at most a handful of status transitions per
    /// registration (Built → Broadcast → IS/CL → Consumed), so a
    /// 0.5s cadence is plenty without burning CPU.
    private static let assetLockPollInterval: TimeInterval = 0.5

    /// Rust rejects Core identity top-ups below this floor. Purchases use
    /// it when funding the explicitly accepted sale price; the external send
    /// refuses a Core → Identity amount below it.
    nonisolated static let minimumCoreTopUpDuffs: UInt64 = 50_500

    /// Fee headroom an existing identity must hold for each DPNS name
    /// registered in one run, on top of any contest fund: 0.01 DASH.
    ///
    /// One name is two document transitions (preorder + domain), and the
    /// contested flow also publishes the optional verification document from
    /// the same balance. The fees observed on those paths are orders of
    /// magnitude smaller — the consensus shortfall reported for a contested
    /// domain was 100_000 credits beyond the fund, and the costliest
    /// transition the app measures is ~41_500_000 credits
    /// (`PlatformPaymentIdentityFundingPolicy`) — so this leaves a >10x
    /// margin per name. It also absorbs the fee of the top-up transition
    /// itself, which Platform takes from the credits it delivers.
    ///
    /// Deliberately below what a new identity keeps after IdentityCreate
    /// (0.03 DASH, or `ContestedUsernameFee`'s funding figure, minus the
    /// create fee): an identity this flow has
    /// just funded must never read as short and trigger a second payment.
    static let registrationFeeHeadroomCreditsPerName: UInt64 = 1_000_000_000

    /// Credits an existing identity needs to register `username` — and the
    /// companion, when one is registered in the same run. The contest fund
    /// is locked by the contested domain document itself (the consensus
    /// check is balance ≥ fund + fee), so it is required up front.
    static func requiredRegistrationCredits(
        username: String,
        temporaryUsername: String?,
        contestFundCredits: UInt64
    ) -> UInt64 {
        requiredRegistrationCredits(
            isContested: DWContestedNameStatusService.isContestedLabel(username),
            nameCount: temporaryUsername == nil ? 1 : 2,
            contestFundCredits: contestFundCredits)
    }

    /// `contestFundCredits` is the fund on the running network
    /// (`ContestedUsernameFee`), stated by the caller so one judgement uses
    /// one figure throughout.
    static func requiredRegistrationCredits(
        isContested: Bool, nameCount: UInt64, contestFundCredits: UInt64
    ) -> UInt64 {
        let fund = isContested ? contestFundCredits : 0
        return fund + nameCount * registrationFeeHeadroomCreditsPerName
    }

    /// Duffs to move into an identity holding `heldCredits` so it reaches
    /// `requiredCredits`: the shortfall rounded up to whole duffs, floored at
    /// the Rust-side minimum top-up. 0 when nothing is missing.
    static func identityTopUpDuffs(
        requiredCredits: UInt64,
        heldCredits: UInt64
    ) -> UInt64 {
        guard heldCredits < requiredCredits else { return 0 }
        let perDuff = PlatformPaymentIdentityFundingPolicy.creditsPerDuff
        let shortfallDuffs = (requiredCredits - heldCredits + perDuff - 1) / perDuff
        return max(shortfallDuffs, minimumCoreTopUpDuffs)
    }

    /// The top-up a run is allowed after it obtained an identity it did not
    /// fund for this request: the amount the user confirmed — but none when
    /// the identity came from a recovered paid lock. That lock was paid for an
    /// earlier request and forces Core whatever the user picked; a top-up
    /// behind it would be new transparent money nobody was asked about.
    nonisolated static func topUpAuthorization(confirmedDuffs: UInt64?, recoveredPaidLock: Bool) -> UInt64? {
        recoveredPaidLock ? nil : confirmedDuffs
    }

    /// Whether an existing identity's top-up of `neededDuffs` may run.
    enum TopUpDecision: Equatable {
        /// The identity already holds enough.
        case notNeeded
        /// No amount was confirmed for it: nil authorizes no top-up, not an
        /// unlimited one, and 0 means nothing was shown because nothing
        /// looked needed.
        case notConfirmed
        /// It needs more than the confirmed amount (the confirmation showed
        /// the persisted balance; the live one can differ).
        case exceedsConfirmed(confirmedDuffs: UInt64)
        case proceed
    }

    /// Decided before any spend, so a refusal moves nothing.
    nonisolated static func topUpDecision(neededDuffs: UInt64, authorizedDuffs: UInt64?) -> TopUpDecision {
        guard neededDuffs > 0 else { return .notNeeded }
        guard let authorizedDuffs, authorizedDuffs > 0 else { return .notConfirmed }
        return neededDuffs > authorizedDuffs ? .exceedsConfirmed(confirmedDuffs: authorizedDuffs) : .proceed
    }

    // MARK: - Published surface

    /// Current phase, mirrored from the active controller.
    @Published private(set) var phase: DWIdentityRegistrationController.Phase = .idle

    /// Latest `PersistentAssetLock.statusRaw` for the active
    /// registration (0 = Built, 1 = Broadcast, 2 = InstantSendLocked,
    /// 3 = ChainLocked, 4 = Consumed). 0 outside of `.inFlight`.
    @Published private(set) var assetLockStatus: Int = 0

    /// When the most recent failure happened. Consulted by
    /// `DWRegistrationPhaseAdapter.map(...)` so the existing UI's
    /// 3-state error copies are accurate to where the chain broke.
    private(set) var failedAtPhase: DWDPRegistrationState?

    /// Last failure, for surfacing to the registration UI when phase is
    /// `.failed`: the error the attempt threw, so its wording can tell a
    /// coordinator text from raw platform text.
    private(set) var lastError: Error?

    /// `lastError`'s description.
    var lastErrorMessage: String? { lastError.map(PlatformRefusal.text(for:)) }

    /// Set when the SDK refused the attempt's Core payment beside earlier
    /// unfinished asset locks (`UnfinishedLocksRefusal`): nothing was sent. The
    /// create form shows `UnfinishedLocksWarningSheet` for it, also when it is
    /// opened again from the status row of an attempt it handed off.
    private(set) var unfinishedLocksRefusal: UnfinishedLocksRefusal?

    /// The user has seen the warning for the refusal and closed it.
    func forgetUnfinishedLocksRefusal() {
        unfinishedLocksRefusal = nil
    }

    /// Username being registered. Stashed at submit time so the
    /// `.completed` mirror can write DWGlobalOptions.dashpayUsername.
    private(set) var currentUsername: String?

    /// Wallet the in-flight attempt registers for. Stashed at submit time
    /// because `.completed` arrives after awaited Platform work, during
    /// which a wallet switch can rebind `SwiftDashSDKHost.shared.wallet`.
    private var registrationWalletId: Data?
    private var registrationNetwork: Network?
    private var resumedIdentityId: Data?
    private(set) var isRegisteringUsername = false
    /// An existing identity is being topped up before its name is
    /// registered. Reported as the payment step, ahead of
    /// `isRegisteringUsername`, by `DWRegistrationPhaseAdapter`.
    private(set) var isFundingExistingIdentity = false

    /// Funding source for the in-flight attempt (the value the
    /// coordinator's caller passed into `startCreateUsername(_:fundingSource:)`).
    /// Read by `DWIdentityRegistrationBridge.refreshFromCoordinator`
    /// when mapping phase → UI state so the Platform Payment path
    /// can skip the asset-lock progression rule in
    /// `DWRegistrationPhaseAdapter`. Defaults to `.core` outside of
    /// an active attempt.
    private(set) var currentFundingSource: DWIdentityFundingSource = .core

    /// Non-contested companion label registered alongside a contested
    /// submission in the same flow ("temporary username"), non-nil only
    /// after its `registerDpnsName` succeeded. Read by
    /// `CreateUsernameViewModel.registrationOutcome(for:)` to tell the
    /// form which of the two names actually landed.
    private(set) var registeredTemporaryUsername: String?

    /// Failure description when the companion registration was requested
    /// but failed. Deliberately non-fatal: the contested submission has
    /// already succeeded by the time the companion registers, so the flow
    /// completes and the form reports the partial outcome.
    private(set) var temporaryUsernameError: String?

    // MARK: - Internal state

    private var controller: DWIdentityRegistrationController?

    /// An attempt is running: either the published phase or the controller's
    /// own says so. The registration and purchase entry points, `cancel()`, the
    /// create form and Request details all ask this, so the two are never
    /// consulted apart.
    var isAttemptActive: Bool {
        phase.isActive || controller?.phase.isActive == true
    }
    private var phaseSubscription: AnyCancellable?
    private var assetLockPollingTask: Task<Void, Never>?
    /// Single-flight handle for `checkPendingContestResolution()`.
    private var contestResolutionTask: Task<Void, Never>?
    /// The next in-session check of a pending contest, timed to its deadline.
    private var contestTimerTask: Task<Void, Never>?
    /// Single-flight for the restore-time bookmark recovery.
    private var contestRecoveryTask: Task<Void, Never>?
    /// Network+identity scopes already asked about this launch, so a Home
    /// appear does not turn into a Platform query every time.
    private static var attemptedContestRecoveries: Set<String> = []

    private let authorizer = DWIdentityAuthorizer()

    private convenience init() {
        self.init(collaborators: .production)
    }

    /// A coordinator over substitute collaborators. The completion test uses
    /// it; `shared` is built over `Collaborators.production`.
    init(collaborators: Collaborators) {
        self.collaborators = collaborators
    }

    /// Value copy of the persisted Core asset lock used to recover a
    /// registration after process death. Keeping only the outpoint and
    /// status avoids carrying a SwiftData model object across SDK awaits.
    struct RegistrationRecoveryLock {
        let outPointHex: String
        /// nil when only the outpoint is known.
        let statusRaw: Int?

        init(outPointHex: String, statusRaw: Int?) {
            self.outPointHex = outPointHex
            self.statusRaw = statusRaw
        }

        /// The lock the user chose to finish in `UnfinishedLocksWarningSheet`.
        init(resuming outPoint: AssetLockBuiltOutPoint) {
            self.init(outPointHex: outPoint.outPointHex, statusRaw: nil)
        }
    }

    // MARK: - Errors

    enum CoordinatorError: LocalizedError {
        case noWallet
        case noNetwork
        case noModelContainer
        case noSDK
        case authCancelled
        case authFailed
        case keyDerivation(Error)
        case identityRegistration(Error)
        case dpnsRegistration(Error)
        case availabilityCheck(Error)
        case purchase(Error)
        case purchaseCompletedInOriginalContext(name: String, identityId: Data)
        /// `available` counts the wallet's own Platform addresses of both types.
        case insufficientPlatformCredits(required: UInt64, available: UInt64)
        case insufficientShieldedBalance(requiredCredits: UInt64, availableCredits: UInt64)
        case shieldedBalanceImmature(readyAt: Date)
        case shieldedPoolTooSmall(currentNotes: UInt64)
        case noShieldedFallbackAddress
        case shieldedCreateUnconfirmed
        /// A Shielded Type-20 create the network rejected after the exit left the pool.
        case shieldedRegistrationCharged
        /// A Shielded Type-20 create that failed without a decided charge verdict.
        case shieldedRegistrationNotClassified
        /// The name's availability could not be read; nothing was submitted for it.
        case usernameAvailabilityUnknown
        /// No contest fund can be stated for the network; nothing was asked for or spent.
        case contestFundUnavailable
        case platformWriteUnconfirmed
        /// A node refused a top-up from Platform addresses with this consensus
        /// code; the wallet keeps sending it, so it can still go through.
        case identityTopUpRefused(code: UInt32)
        case missingInvitation
        case alreadyInFlight
        case invalidTemporaryUsername
        case contextChanged
        case usernameUnavailable
        /// Topping up an existing identity before its name failed; wraps the
        /// cause. Kept apart from `.dpnsRegistration` so the failure is
        /// reported at the payment step, where it happened.
        case identityTopUp(Error)
        case identityBalanceUnavailable
        case insufficientCoreBalanceForTopUp(neededDuffs: UInt64, availableDuffs: UInt64)
        /// A top-up from Shielded could not be priced; nothing was sent. The
        /// text says why (`ShieldedSpendQuote.pricingFailureText`).
        case shieldedTopUpNotPriced(String)
        /// An earlier top-up of this identity from Shielded has no known
        /// result yet, so another one could pay twice. Nothing was sent.
        case shieldedTopUpPending
        case topUpExceedsConfirmed(neededDuffs: UInt64, confirmedDuffs: UInt64)
        /// The identity needs a top-up, but no amount was confirmed for it.
        case topUpNotConfirmed(neededDuffs: UInt64)
        /// The wallet has an identity this invitation did not create.
        case invitationOtherIdentity
        /// The invitation's keys belong to another identity of this wallet's
        /// seed (`PlatformWalletError.invitationKeysAlreadyRegistered`).
        case invitationKeysTaken
        /// A paid Core registration with no identity yet: it is finished
        /// first, never mixed with the invitation.
        case invitationRegistrationPending
        /// The local data could not tell whether the invitation may be
        /// claimed. Nothing was claimed or resumed.
        case invitationUndetermined
        /// Platform's answers could not be verified yet
        /// (`PlatformWalletError.invitationNotReady`). Nothing was sent.
        case invitationNotSynced
        /// The wallet already records the invitation's identity
        /// (`PlatformWalletError.invitationClaimedByThisWallet`): the card's
        /// next check finishes it as this wallet's own.
        case invitationOwnClaimRecorded

        var isCompletedPurchase: Bool {
            if case .purchaseCompletedInOriginalContext = self { return true }
            return false
        }

        var isSubmissionUnconfirmed: Bool {
            switch self {
            case .platformWriteUnconfirmed, .shieldedCreateUnconfirmed, .identityTopUpRefused:
                return true
            case .purchase(let error), .identityRegistration(let error),
                 .identityTopUp(let error), .dpnsRegistration(let error):
                return (error as? CoordinatorError)?.isSubmissionUnconfirmed == true
            default:
                return false
            }
        }

        var isIdentityTopUp: Bool {
            if case .identityTopUp = self { return true }
            return false
        }

        /// A refused top-up that can still go through. A second one could pay
        /// twice, so no screen offers it.
        var isRefusedTopUp: Bool {
            switch self {
            case .identityTopUpRefused: return true
            case .identityTopUp(let error): return (error as? CoordinatorError)?.isRefusedTopUp == true
            default: return false
            }
        }

        var errorDescription: String? {
            switch self {
            case .noWallet:
                return String(localized: "Wallet is not ready for identity registration",
                    comment: "DashPay › Username registration: error when the wallet is not loaded yet, so the identity cannot be registered.")
            case .noNetwork:
                return String(localized: "Network is not configured",
                    comment: "DashPay › Username registration: error when the app has no Dash network (mainnet or testnet) set up.")
            case .noModelContainer:
                return String(localized: "Storage is not configured", comment: "DashPay › Username registration: error when the app's local data storage is not set up.")
            case .noSDK:
                return String(localized: "SDK is not initialized",
                    comment: "DashPay › Username registration: error when the Dash Platform SDK (the app's connection library) has not started yet.")
            case .authCancelled:
                return String(localized: "Authentication cancelled",
                    comment: "Error message when the user cancelled the PIN or Face ID / Touch ID prompt, so the action did not run.")
            case .authFailed:
                return String(localized: "Authentication failed", comment: "Error message when the PIN or Face ID / Touch ID check failed, so the action did not run.")
            case .keyDerivation(let underlying):
                return PlatformRefusal.text(for: underlying)
            case .identityRegistration(let underlying):
                return PlatformRefusal.text(for: underlying)
            case .dpnsRegistration(let underlying):
                return PlatformRefusal.text(for: underlying)
            case .purchaseCompletedInOriginalContext(let name, _):
                return String(localized: "“\(name)” was purchased successfully. Switch back to the original wallet and network to see it. Do not purchase it again.",
                    comment: "DashPay › Username purchase: message after a username was bought while the user switched to another wallet or network. %@ = the purchased username.")
            case .purchase(let underlying):
                // Marketplace-typed failures (price changed, delisted,
                // insufficient credits) get their friendly wording.
                return UsernameMarketplaceService.userFacingMessage(for: underlying)
            case .availabilityCheck(let underlying):
                return PlatformRefusal.text(for: underlying)
            case .insufficientPlatformCredits(let required, let available):
                let requiredDuffs =
                    (required + PlatformPaymentIdentityFundingPolicy.creditsPerDuff - 1)
                    / PlatformPaymentIdentityFundingPolicy.creditsPerDuff
                let availableDuffs =
                    available / PlatformPaymentIdentityFundingPolicy.creditsPerDuff
                let requiredText = requiredDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol
                let availableText = availableDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol
                return String(localized: "Platform Payment needs at least \(requiredText) DASH available; you have \(availableText) DASH. Add funds to Platform and try again.", comment: "DashPay › Username registration: error, Platform balance too small. First %@ = the amount needed, second %@ = amount available (numbers).")
            case .insufficientShieldedBalance:
                return String(localized: "Not enough shielded balance to register an identity",
                    comment: "DashPay › Username registration: error when the private (shielded) balance is too small to pay for the identity.")
            case .shieldedBalanceImmature(let readyAt):
                let time = DateFormatter.localizedString(from: readyAt, dateStyle: .none, timeStyle: .short)
                return String(localized: "Your shielded balance is still maturing. It will be ready around \(time).",
                    comment: "DashPay › Username registration: error when the private (shielded) funds are too new to spend yet. %@ = a time of day (e.g. 14:30).")
            case .shieldedPoolTooSmall(let currentNotes):
                return ShieldedIdentityFundingReadiness.poolTooSmallMessage(current: currentNotes)
            case .noShieldedFallbackAddress:
                return String(localized: "No Platform address is available yet for the shielded registration fallback. Try again after the wallet finishes syncing.",
                    comment: "DashPay › Username registration: error when no Dash Platform address can be used for the fallback way of paying from the private (shielded) balance.")
            case .shieldedCreateUnconfirmed:
                return String(localized: "The wallet couldn't confirm whether the registration was sent. Wait a minute for the wallet to sync, then try again — don't resubmit immediately.",
                    comment: "DashPay › Username registration: error when it is unknown whether the registration was sent; the user must wait, not send it again.")
            case .shieldedRegistrationCharged, .shieldedRegistrationNotClassified:
                return ShieldedChargedFailureExplanation.plain
            case .usernameAvailabilityUnknown:
                return String(
                    localized: "Could not check username availability. Please try again.",
                    comment: "DashPay › Username registration: error when the check whether the username is still free did not work.")
            case .contestFundUnavailable:
                return String(
                    localized: "Network error. Please check your connection and try again.",
                    comment: "DashPay › Username registration: error when the Platform protocol version is unknown, so the contest fund cannot be stated; nothing was sent.")
            case .platformWriteUnconfirmed:
                return String(
                    localized: "The operation may have been submitted, but its result could not be confirmed. Wait for the wallet to sync and check your identity and balances before continuing. Do not fund another identity or repeat the payment.",
                    comment: "DashPay registration or purchase result unknown")
            case .identityTopUpRefused(let code):
                return PlatformRefusal.refusedTopUpMessage(code: code)
            case .missingInvitation:
                return String(localized: "This invitation link is not valid.", comment: "DashPay invitation: error message when the invitation link is damaged or missing.")
            case .alreadyInFlight:
                return String(localized: "Identity registration already in progress",
                    comment: "DashPay › Username registration: error when the user starts a registration while another one is still running.")
            case .contextChanged:
                return String(localized: "The active wallet or identity changed. Please try again.",
                    comment: "DashPay › Username registration: error when the user switched the wallet or identity while the registration was running.")
            case .usernameUnavailable:
                return String(localized: "This username is no longer available. Please choose another one.",
                    comment: "DashPay › Username registration: error when someone else took the chosen username in the meantime.")
            case .invalidTemporaryUsername:
                return String(localized: "The temporary username must not itself require voting.",
                    comment: "DashPay › Username registration: error when the temporary username chosen while a contested name is voted on would itself need a vote.")
            case .identityTopUp(let underlying):
                return PlatformRefusal.text(for: underlying)
            case .identityBalanceUnavailable:
                return String(localized: "Couldn’t check your identity balance. Check your connection and try again.",
                    comment: "DashPay › Username registration: error when the balance of the user's identity could not be read before topping it up for the username.")
            case .insufficientCoreBalanceForTopUp(let neededDuffs, let availableDuffs):
                return String(localized: "Your identity needs \(neededDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH more to register this name, but only \(availableDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH can be sent from your wallet. Add funds and try again.", comment: "DashPay › Username registration: error, the top-up cannot be paid. First %@ = amount needed, second %@ = amount the wallet can send.")
            case .shieldedTopUpNotPriced(let reason):
                return reason
            case .shieldedTopUpPending:
                return String(localized: "An earlier top-up of your identity from Shielded is still being confirmed. Nothing was sent now. Try again in a few minutes.", comment: "DashPay: existing identity top-up before a username")
            case .topUpNotConfirmed(let neededDuffs):
                return String(localized: "Registering this name needs \(neededDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH from your wallet to top up your identity, and that amount was not confirmed. Nothing was sent. Try again to confirm it.",
                    comment: "DashPay › Username registration: error, the identity top-up was not confirmed, so nothing was sent. %@ = the amount needed (Dash).")
            case .topUpExceedsConfirmed(let neededDuffs, let confirmedDuffs):
                return String(localized: "Registering this name now needs \(neededDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH from your wallet, more than the \(confirmedDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol) DASH you confirmed. Nothing was sent. Try again to confirm the new amount.",
                    comment: "DashPay › Username registration: error, the top-up costs more than confirmed. First %@ = the new amount, second %@ = amount confirmed.")
            case .invitationOtherIdentity, .invitationKeysTaken:
                return String(localized: "You cannot claim this invite since this wallet already has a Dash identity",
                    comment: "DashPay › Invitation: error when this wallet already has a DashPay identity (the user's account on the Dash network).")
            case .invitationRegistrationPending:
                return String(localized: "This wallet has a paid registration that hasn't finished yet. Finish it first; the invitation can't be used for it.",
                    comment: "DashPay › Invitation: error when the user opens an invitation link while an already paid username registration is unfinished.")
            case .invitationUndetermined:
                return String(localized: "Couldn't verify the invitation. Check your connection and try again.",
                    comment: "DashPay › Invitation: error when the app could not check the invitation with the Dash network.")
            case .invitationNotSynced:
                return String(localized: "The wallet is still syncing with the network. Try again in a few minutes.",
                    comment: "DashPay › Invitation: error when an invitation is opened while the wallet is still syncing with the network.")
            case .invitationOwnClaimRecorded:
                return String(localized: "This wallet already claimed this invitation. Check it on the Home screen to finish your username.",
                    comment: "DashPay › Invitation: error when this wallet already claimed the invitation; the user finishes the username from the Home screen.")
            }
        }
    }

    // MARK: - Public API

    /// Proof-of-identity link for the submission in flight, handed over by
    /// `startCreateUsername` and consumed once the identity exists. Held here
    /// rather than threaded through `finishUsernameRegistration` →
    /// `registerNames`, neither of which has a reason to know about it.
    private var pendingVerificationURL: URL?

    /// Run the full new-user create-username flow:
    /// PIN gate → pre-derive keys → IdentityCreate → DPNS register.
    /// On success, mirrors the username into `DWGlobalOptions` and
    /// returns the 32-byte identifier. On failure, sets
    /// `failedAtPhase` + `lastErrorMessage` and rethrows.
    ///
    /// `fundingSource` selects between Core BIP44 UTXOs
    /// (`registerIdentityWithFunding` → asset-lock + IS/CL + ST) and
    /// DIP-17 Platform Payment addresses
    /// (`registerIdentityFromAddresses` → direct address-funded ST).
    /// Defaults to `.core` for callers that don't care (legacy
    /// Obj-C entry points, retries after a terminal phase).
    ///
    /// `.invitation` is entered through
    /// `startClaimInvitation(username:invitationURI:)`, which supplies
    /// the voucher link; calling this method with `.invitation` and no
    /// `invitationURI` fails with `.missingInvitation`.
    ///
    /// `temporaryUsername` (contested submissions only) is a
    /// NON-contested companion label registered to the same identity
    /// right after the contested submission, inside the same authorized
    /// flow — the user is reachable at it while masternode voting runs,
    /// and keeps it permanently afterwards. Its registration failure is
    /// non-fatal (`temporaryUsernameError`); its success is recorded in
    /// `registeredTemporaryUsername` and it becomes the identity's main
    /// name while the vote runs. The contested label is bookmarked with
    /// `promoteOnWin`, so a win makes it the main name instead (a loss
    /// leaves the companion in place).
    @discardableResult
    func startCreateUsername(
        _ username: String,
        fundingSource: DWIdentityFundingSource = .core,
        invitationURI: String? = nil,
        temporaryUsername: String? = nil,
        /// Proof-of-identity link for a contested submission, published as an
        /// `identityVerify` document once the identity exists — inside this
        /// flow, with the signer it already holds, so it costs no second PIN.
        /// Android publishes the same document from `CreateIdentityService`.
        verificationURL: URL? = nil,
        /// The most an existing identity's top-up may move without a new
        /// confirmation: what the confirmation sheet showed. nil = none shown.
        authorizedTopUpDuffs: UInt64? = nil,
        /// The pool fee confirmed for a top-up from Shielded, on top of
        /// `authorizedTopUpDuffs`. nil = none shown, and none is spent.
        authorizedShieldedFeeCredits: UInt64? = nil,
        /// A paid registration lock to finish, chosen by the user, instead of
        /// the one this coordinator looks up. An existing identity needs none.
        resumingLock: AssetLockBuiltOutPoint? = nil
    ) async throws -> Identifier {
        Self.logger.info("🪪 IDENT-COORD :: startCreateUsername contested=\(DWContestedNameStatusService.isContestedLabel(username)) funding=\(fundingSource.logLabel, privacy: .public) temporary=\(temporaryUsername == nil ? "none" : "set", privacy: .public)")
        // An overlapping start is rejected before it touches the attempt's
        // state: the proof link belongs to the request already running, and
        // overwriting it would publish another URL under that request's
        // identity, or drop the one it accepted.
        guard !isAttemptActive else {
            throw CoordinatorError.alreadyInFlight
        }

        // A companion label only makes sense next to a contested main
        // label, and must itself be non-contested — registering a second
        // contested name here would silently open a second vote the UI
        // never explained. Reject before any money moves.
        if let temporaryUsername {
            guard DWContestedNameStatusService.isContestedLabel(username),
                  !DWContestedNameStatusService.isContestedLabel(temporaryUsername)
            else {
                Self.logger.error("🪪 IDENT-COORD :: invalid temporary username pairing mainContested=\(DWContestedNameStatusService.isContestedLabel(username)) temporaryContested=\(DWContestedNameStatusService.isContestedLabel(temporaryUsername))")
                throw CoordinatorError.invalidTemporaryUsername
            }
        }

        // Preconditions — resolved once up-front so failures are
        // surfaced before the PIN prompt.
        guard let wallet = SwiftDashSDKHost.shared.wallet else {
            Self.logger.error("🪪 IDENT-COORD :: no managed wallet")
            throw CoordinatorError.noWallet
        }
        guard let network = SwiftDashSDKHost.shared.runningNetwork else {
            Self.logger.error("🪪 IDENT-COORD :: no running network")
            throw CoordinatorError.noNetwork
        }
        guard let modelContainer = SwiftDashSDKHost.shared.modelContainer else {
            Self.logger.error("🪪 IDENT-COORD :: no model container")
            throw CoordinatorError.noModelContainer
        }
        guard DWCurrentUserIdentityInfo.shared.isCurrentNetworkContextReady else {
            throw CoordinatorError.noWallet
        }
        if fundingSource == .invitation {
            return try await startInvitationClaim(
                username, invitationURI: invitationURI, temporaryUsername: temporaryUsername,
                verificationURL: verificationURL, wallet: wallet, network: network,
                modelContainer: modelContainer)
        }
        let identitySnapshot = DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
        guard !identitySnapshot.isLoading else { throw CoordinatorError.noWallet }
        pendingVerificationURL = verificationURL
        return try await UsernameRegistrationRecoveryFlow.route(
            identityId: identitySnapshot.identityId,
            resume: { identityId in
                try await self.resumeUsernameRegistration(
                    identityId: identityId, username: username, temporaryUsername: temporaryUsername,
                    topUpSource: fundingSource, authorizedTopUpDuffs: authorizedTopUpDuffs,
                    authorizedShieldedFeeCredits: authorizedShieldedFeeCredits)
            },
            create: {
                try await self.createIdentityAndUsername(
                    username, fundingSource: fundingSource, invitationURI: invitationURI,
                    temporaryUsername: temporaryUsername, wallet: wallet,
                    network: network, modelContainer: modelContainer,
                    authorizedTopUpDuffs: authorizedTopUpDuffs, resumingLock: resumingLock)
            })
    }

    /// The invitation path. Only the invitation's own identity is ever
    /// finished here, and only a wallet with no identity and no paid
    /// registration claims: an identity or a Core lock this invitation did
    /// not create is never picked up, so the username cannot land on an
    /// identity the voucher did not fund.
    private func startInvitationClaim(
        _ username: String, invitationURI: String?, temporaryUsername: String?, verificationURL: URL?,
        wallet: ManagedPlatformWallet, network: Network, modelContainer: ModelContainer
    ) async throws -> Identifier {
        guard let invitationURI else { throw CoordinatorError.missingInvitation }
        let decision = try await invitationClaimDecision(
            invitationURI: invitationURI, wallet: wallet, network: network, modelContainer: modelContainer)
        Self.logger.info("🪪 IDENT-COORD :: invitation decision=\(decision.logLabel, privacy: .public)")
        switch decision {
        case .resumeOwnClaim(let identityId):
            pendingVerificationURL = verificationURL
            // The voucher funded this identity; it can never top it up, so
            // the name registers on the identity's own credits.
            let finished = try await resumeUsernameRegistration(
                identityId: identityId, username: username, temporaryUsername: temporaryUsername,
                topUpSource: nil, requiresUnnamed: true)
            // The voucher was spent by this wallet's own claim: every copy goes.
            PendingInvitationStore.shared.retireConsumed(normalizedURI: invitationURI)
            return finished
        case .claim:
            pendingVerificationURL = verificationURL
            return try await createIdentityAndUsername(
                username, fundingSource: .invitation, invitationURI: invitationURI,
                temporaryUsername: temporaryUsername, wallet: wallet,
                network: network, modelContainer: modelContainer)
        case .otherIdentity, .registrationPending, .undetermined:
            throw Self.invitationRefusal(decision) ?? CoordinatorError.invitationUndetermined
        }
    }

    /// After the PIN, before an invitation's username is written: the
    /// invitation's identity gets it only when its names and name requests,
    /// read from Platform now, show none, and the wallet would resume it.
    /// An earlier local read is not enough: another device may have named
    /// the identity since. A failed read stops the claim.
    static func invitationIdentityStillUnnamed(
        _ identityId: Identifier,
        readNamesFromPlatform: () async throws -> Void,
        hasNameRequestOnPlatform: () async throws -> Bool,
        localFacts: () -> InvitationClaimFacts?
    ) async -> Bool {
        do {
            // Requests before names: a contest won between the two reads is
            // then found as a name. The other way round neither read has it.
            if try await hasNameRequestOnPlatform() { return false }
            try await readNamesFromPlatform()
        } catch {
            Self.logger.warning("🪪 IDENT-COORD :: invitation name check — Platform read failed (\(String(describing: type(of: error)), privacy: .public))")
            return false
        }
        guard let facts = localFacts() else { return false }
        return InvitationClaimEligibility.decide(
            facts, prospectiveIdentityId: identityId, pinnedIndex: pinnedIdentityIndex)
            == .resumeOwnClaim(identityId)
    }

    /// Whether `identityId` is a contender in any DPNS contest being voted
    /// on now. Every contest's vote state must be read: one that cannot be
    /// read throws instead of counting as no request. The SDK's contested
    /// sync leaves such a contest out and still succeeds, so it cannot
    /// answer this on its own.
    nonisolated static func contendsInACurrentContest(
        _ identityId: Identifier,
        currentContests: () async throws -> [String],
        contenderIds: @escaping @Sendable (String) async throws -> [String]
    ) async throws -> Bool {
        let wanted = identityId.toBase58String()
        let names = try await currentContests()
        return try await withThrowingTaskGroup(of: Bool.self) { group in
            var next = names.makeIterator()
            func addNext() -> Bool {
                guard let name = next.next() else { return false }
                group.addTask { try await contenderIds(name).contains(wanted) }
                return true
            }
            for _ in 0..<contestReadConcurrency {
                guard addNext() else { break }
            }
            while let contends = try await group.next() {
                if contends {
                    group.cancelAll()
                    return true
                }
                _ = addNext()
            }
            return false
        }
    }

    /// How many contest vote states the invitation check reads at once.
    private static let contestReadConcurrency = 8

    private func invitationIdentityStillUnnamed(
        _ identityId: Identifier, wallet: ManagedPlatformWallet, network: Network, modelContainer: ModelContainer
    ) async -> Bool {
        await Self.invitationIdentityStillUnnamed(
            identityId,
            readNamesFromPlatform: {
                try await DWCurrentUserIdentityInfo.shared.refreshNamesMarkingLoaded(
                    wallet: wallet, network: network, container: modelContainer, identityId: identityId)
            },
            hasNameRequestOnPlatform: {
                guard let sdk = SwiftDashSDKHost.shared.sdk else { throw CoordinatorError.noSDK }
                return try await Self.contendsInACurrentContest(
                    identityId,
                    currentContests: { try await Self.currentContestNames(sdk: sdk) },
                    contenderIds: { name in
                        // 0: every contender. The default stops at 100.
                        let state = try await sdk.dpnsGetContestedVoteState(name: name, limit: 0)
                        guard let contenders = state["contenders"] as? [[String: Any]] else {
                            throw InvitationNameCheckError.unreadableContest
                        }
                        return contenders.compactMap { $0["identifier"] as? String }
                    })
            },
            localFacts: { invitationLocalFacts(wallet: wallet, modelContainer: modelContainer) })
    }

    /// A contest's vote state came back without its contender list, or the
    /// list of current contests could not be read.
    private enum InvitationNameCheckError: Error {
        case unreadableContest
        case unreadableContestList
    }

    /// Off the main actor: the Platform reads block until DAPI answers.
    private static let contestListQueue = DispatchQueue(
        label: "org.dashfoundation.dash.invitation.contest-list-query", attributes: .concurrent)

    /// Run `body` on ``contestListQueue`` and resume the caller with its
    /// result, so a blocking read never runs on the caller's actor.
    nonisolated static func offMainActor<T>(_ body: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            contestListQueue.async { continuation.resume(with: Result { try body() }) }
        }
    }

    /// The names of every DPNS contest being voted on now, read in pages
    /// until none are left. `SDK.dpnsGetCurrentContests()` makes the same
    /// read on the main actor, which blocks the wallet UI until DAPI answers.
    /// TODO(invitation-off-main-contests): use the SDK's own off-main read
    /// once it has one.
    private nonisolated static func currentContestNames(sdk: SDK) async throws -> [String] {
        try await offMainActor {
            // The SDK owns the handle and releases it when it goes.
            try withExtendedLifetime(sdk) {
                guard let handle = sdk.handle else { throw CoordinatorError.noSDK }
                guard let list = dash_sdk_dpns_get_current_contests(handle, 0, 0, 0) else {
                    throw InvitationNameCheckError.unreadableContestList
                }
                defer { dash_sdk_name_timestamp_list_free(list) }
                guard list.pointee.count > 0, let entries = list.pointee.entries else { return [] }
                return (0..<Int(list.pointee.count)).compactMap { index in
                    entries[index].name.map { String(cString: $0) }
                }
            }
        }
    }

    /// The wallet's invitation facts as they are now; nil while the current
    /// identity's names are still loading or the store cannot answer.
    private func invitationLocalFacts(
        wallet: ManagedPlatformWallet, modelContainer: ModelContainer
    ) -> InvitationClaimFacts? {
        let snapshot = DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
        guard !snapshot.isLoading else { return nil }
        return try? InvitationClaimEligibility.localFacts(
            walletId: wallet.walletId, pinnedIndex: Self.pinnedIdentityIndex,
            modelContainer: modelContainer, snapshot: snapshot)
    }

    /// The error for a decision that stops an invitation claim; nil for the
    /// two that go ahead. The same before and after the PIN.
    nonisolated static func invitationRefusal(_ decision: InvitationClaimDecision) -> CoordinatorError? {
        switch decision {
        case .resumeOwnClaim, .claim:
            return nil
        case .otherIdentity:
            return .invitationOtherIdentity
        case .registrationPending:
            return .invitationRegistrationPending
        case .undetermined:
            return .invitationUndetermined
        }
    }

    /// `InvitationClaimEligibility.decide` over the wallet as it is after
    /// every await. The invitation's identity is fetched only when the
    /// wallet has one to compare it with.
    private func invitationClaimDecision(
        invitationURI: String, wallet: ManagedPlatformWallet, network: Network, modelContainer: ModelContainer
    ) async throws -> InvitationClaimDecision {
        func readFacts() -> InvitationClaimFacts? {
            invitationLocalFacts(wallet: wallet, modelContainer: modelContainer)
        }
        guard let before = readFacts() else { return .undetermined }
        var prospectiveIdentityId: Data?
        if !before.identities.isEmpty {
            prospectiveIdentityId = try? await wallet.invitationProspectiveIdentityId(uri: invitationURI)
            // Another start may have begun while the fetch ran: it owns the
            // attempt's state, so this one leaves it alone.
            guard !isAttemptActive else { throw CoordinatorError.alreadyInFlight }
            guard collaborators.isActiveContext(wallet.walletId, network) else {
                throw CoordinatorError.contextChanged
            }
        }
        guard let facts = readFacts() else { return .undetermined }
        return InvitationClaimEligibility.decide(
            facts, prospectiveIdentityId: prospectiveIdentityId, pinnedIndex: Self.pinnedIdentityIndex)
    }

    private func createIdentityAndUsername(
        _ username: String, fundingSource: DWIdentityFundingSource,
        invitationURI: String?, temporaryUsername: String?, wallet: ManagedPlatformWallet,
        network: Network, modelContainer: ModelContainer, authorizedTopUpDuffs: UInt64? = nil,
        resumingLock: AssetLockBuiltOutPoint? = nil
    ) async throws -> Identifier {
        // An invitation funds a new identity only: a paid Core lock is never
        // resumed under it (the eligibility check stops before this).
        let recoveryLock = fundingSource == .invitation ? nil : Self.registrationRecoveryLock(
            resuming: resumingLock,
            lookup: { lookupRegistrationRecoveryLock(walletId: wallet.walletId, modelContainer: modelContainer) })
        if let recoveryLock {
            Self.logger.info("🪪 IDENT-COORD :: recoverable Core registration found status=\(recoveryLock.statusRaw.map(String.init) ?? "chosen", privacy: .public)")
        }

        // Single-flight guard. The FFI calls we're about to make
        // (`registerIdentityWithFunding` / `registerIdentityFromAddresses`
        // / `registerDpnsName`) can't be cancelled — `resetState()`
        // would drop our observers but the underlying network work
        // keeps racing to its terminal. Letting a second submit in
        // would race two asset-lock broadcasts against the same
        // identity index and tear up the DWGlobalOptions mirror on
        // whichever completion fires last. Reject overlapping starts
        // and let the existing attempt finish or fail terminally.
        guard !isAttemptActive else { throw CoordinatorError.alreadyInFlight }

        // Tear down any prior terminal controller / subscription
        // before creating a fresh attempt. Safe even if no prior
        // attempt ran — `resetState()` is idempotent.
        resetState()

        currentUsername = username
        registrationWalletId = wallet.walletId
        registrationNetwork = network
        // A persisted identity-registration lock always wins over the
        // newly-selected funding source. The original Core payment has
        // already happened; presenting PP / shielded progress here would
        // be misleading and, more importantly, must never trigger a
        // second funding operation.
        currentFundingSource = recoveryLock == nil ? fundingSource : .core
        failedAtPhase = nil
        lastError = nil
        let isContestedSubmission = DWContestedNameStatusService.isContestedLabel(username)

        let newController = DWIdentityRegistrationController()
        controller = newController
        wireController(newController)
        newController.enterPreparingKeys() // reserves the slot across the awaits below
        // The fund a contested name's write states as its most, resolved
        // before the PIN prompt and the payment: a fund that cannot be stated
        // ends the attempt before anything is asked for or spent. A persisted
        // lock is already paid, so its identity is recovered first and the
        // fund is resolved at the name step.
        let contestFundCredits = recoveryLock == nil
            ? try await resolveContestFund(isContested: isContestedSubmission, network: network, controller: newController)
            : nil
        // What Core or Platform fund a contested name's new identity with:
        // the pair of that fund, or `ContestedUsernameFee` as known right now.
        // Within one network that figure only falls, so it is at or below
        // what the form showed. Shielded does not use it — it spends its own
        // exit denomination.
        let requiredIdentityFundingDuffs = (contestFundCredits.map(ContestedUsernameFee.Amounts.init(fundCredits:))
            ?? ContestedUsernameFee.shared.amounts)
            .newIdentityFundingDuffs(isContested: isContestedSubmission, fromShielded: false)
        Self.logger.info(
            "🪪 IDENT-COORD :: contested=\(isContestedSubmission, privacy: .public) identityFundingDuffs=\(requiredIdentityFundingDuffs, privacy: .private)")
        // Asset-lock polling only applies to the Core-funded path —
        // the Platform Payment path never writes a `PersistentAssetLock`
        // row, and polling would just keep `assetLockStatus` pegged at
        // 0 throughout the FFI call (which would force the adapter
        // backwards to `.processingPayment` on every emit if the
        // funding-source branch in the adapter wasn't honored).
        if currentFundingSource == .core {
            startAssetLockPolling(walletId: wallet.walletId, modelContainer: modelContainer)
        }

        // Before the PIN prompt: a Core lock over the input limit is never
        // built (`AssetLockInputPolicy`), and nothing is left behind — the
        // attempt resets as for a cancellation. Only a fresh Core funding
        // builds a lock here; a paid lock or a local identity is recovered.
        let inputCheck = Self.coreInputCheck(amountDuffs: requiredIdentityFundingDuffs)
        if currentFundingSource == .core, recoveryLock == nil,
           lookupExistingIdentityId(walletId: wallet.walletId, modelContainer: modelContainer) == nil,
           AssetLockInputLimit.verdict(for: inputCheck) == .needsConsolidation {
            resetState()
            throw CoordinatorError.identityRegistration(AssetLockInputLimit.TooManyInputsError(check: inputCheck))
        }

        // The shielded route proves at the end of this flow. Confirming it
        // before the PIN prompt lets any proving-key build start while the
        // prompt is up: the warm-up runs on the main actor, so it could not
        // start during the synchronous key derivation below.
        let shieldedProofTiming = currentFundingSource == .shielded
            ? ShieldedProverWarmup.shared.beginProofOperation(.identityFromShieldedPool)
            : nil

        // PIN / biometric gate. Throws on cancel / failure; the
        // controller stays at `.idle` so the UI doesn't show
        // "Processing payment" for a cancellation.
        do {
            try await authorizer.authorize()
        } catch DWIdentityAuthorizer.AuthError.cancelled {
            resetState()
            throw CoordinatorError.authCancelled
        } catch {
            lastError = CoordinatorError.authFailed
            newController.enterFailed(lastErrorMessage ?? "")
            throw CoordinatorError.authFailed
        }

        do {
            try validateRegistrationContext(walletId: wallet.walletId, network: network)
        } catch {
            newController.enterFailed(PlatformRefusal.text(for: error))
            throw error
        }

        // Step 1: pre-derive identity public keys + persist privates
        // to Keychain. The SDK decides the keys from the protocol version
        // the network proves now, so this asks the network; the resolver
        // callback reads the mnemonic via WalletStorage.
        newController.enterPreparingKeys()
        let pubkeys: [ManagedPlatformWallet.IdentityPubkey]
        do {
            pubkeys = try await DWDashPayIdentityKeys.prepareRegistrationKeys(
                wallet: wallet, identityIndex: Self.pinnedIdentityIndex, network: network)
            Self.logger.info("🪪 IDENT-COORD :: pre-derived \(pubkeys.count, privacy: .public) keys")
        } catch {
            Self.logger.error("🪪 IDENT-COORD :: key derivation failed: \(error)")
            failedAtPhase = .processingPayment
            lastError = CoordinatorError.keyDerivation(error)
            newController.enterFailed(PlatformRefusal.text(for: error))
            throw CoordinatorError.keyDerivation(error)
        }
        // The wallet or the network can be switched while the network answers.
        do {
            try validateRegistrationContext(walletId: wallet.walletId, network: network)
        } catch {
            newController.enterFailed(PlatformRefusal.text(for: error))
            throw error
        }

        // Build the signer used by both IdentityCreate and DPNS
        // register. The signer's lifetime is the whole chain — the
        // FFI captures an unretained pointer to it, so we hold the
        // strong reference here for the duration of the awaits.
        let signer = KeychainSigner(modelContainer: modelContainer, network: network)

        // The PIN prompt and the key derivation leave a window in which an
        // identity or a paid lock can appear (a discovery, a recovery): the
        // claim goes ahead only on the wallet still as empty as it was.
        if fundingSource == .invitation {
            let snapshot = DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
            let facts = snapshot.isLoading ? nil : try? InvitationClaimEligibility.localFacts(
                walletId: wallet.walletId, pinnedIndex: Self.pinnedIdentityIndex,
                modelContainer: modelContainer, snapshot: snapshot)
            // Without P an existing identity decides `.undetermined`, never
            // a resume: only an empty wallet claims here.
            let decision = facts.map {
                InvitationClaimEligibility.decide($0, prospectiveIdentityId: nil, pinnedIndex: Self.pinnedIdentityIndex)
            } ?? .undetermined
            if decision != .claim {
                Self.logger.info("🪪 IDENT-COORD :: invitation — wallet changed before the claim (\(decision.logLabel, privacy: .public)); not claiming")
                let refusal = Self.invitationRefusal(decision) ?? .invitationUndetermined
                failedAtPhase = .creatingID
                lastError = refusal
                newController.enterFailed(refusal.localizedDescription)
                throw refusal
            }
        }

        // Step 2: IdentityCreate. Funding-source path, crash-resume
        // against the original Core asset lock, OR skipped entirely
        // if a prior attempt at this identity index already landed an
        // identity on Platform —
        // re-running IdentityCreate would fail with a unique-key
        // collision because the DIP-9 derived authentication keys
        // at `pinnedIdentityIndex` are deterministic per wallet and
        // already bound to the prior identity in Platform's unique-
        // key index. The resume path picks up the persisted
        // identityId from SwiftData and falls through to DPNS
        // register so a transient failure between IdentityCreate
        // success and DPNS register can be retried without leaving
        // the user stuck.
        newController.enterInFlight()
        let identityId: Identifier
        let fundedNow: Bool
        do {
            let creation = IdentityCreationContext(
                wallet: wallet, network: network, modelContainer: modelContainer,
                signer: signer, pubkeys: pubkeys, fundingSource: fundingSource,
                username: username, invitationURI: invitationURI,
                requiredIdentityFundingDuffs: requiredIdentityFundingDuffs,
                shieldedProofTiming: shieldedProofTiming)
            // An invitation never reuses a local identity or resumes a lock:
            // it claims. Only a repeated claim probes the pinned slot (see
            // `createFundedIdentity`).
            (identityId, fundedNow) = fundingSource == .invitation
                ? try await createFundedIdentity(creation)
                : try await createOrRecoverIdentity(creation, recoveryLock: recoveryLock)
            Self.logger.info("🪪 IDENT-COORD :: identity created, id=\(identityId.map { String(format: "%02x", $0) }.joined().prefix(8), privacy: .public)…")
        } catch {
            Self.logger.error("🪪 IDENT-COORD :: identity creation failed: \(error)")
            unfinishedLocksRefusal = .refusal(in: error, payment: .registration, walletId: wallet.walletId)
            throw reportIdentityCreationFailure(error, controller: newController)
        }

        // An identity this run did not fund — reused from an earlier attempt,
        // or recovered from a lock paid for some other request — may hold less
        // than this name needs. A fresh one was funded for exactly this request.
        // An invitation voucher cannot top up, so that path never tries.
        let topUp: IdentityTopUpPlan? = fundedNow || currentFundingSource == .invitation
            ? nil
            // Capped at what the user confirmed, as on the resume path — but
            // nothing at all when this run recovered a paid lock. That lock
            // was paid for some earlier request and forces Core here whatever
            // the user picked; if this name costs more than it left (a
            // contested name after a plain one), a top-up would be new
            // transparent money nobody was asked about. The attempt stops with
            // `topUpNotConfirmed` instead: the identity now exists, and the
            // retry confirms the shortfall and its balance like any other
            // top-up of an existing identity.
            : IdentityTopUpPlan(
                source: currentFundingSource, modelContainer: modelContainer,
                authorizedDuffs: Self.topUpAuthorization(
                    confirmedDuffs: authorizedTopUpDuffs, recoveredPaidLock: recoveryLock != nil))
        return try await finishUsernameRegistration(
            identityId: identityId, username: username, temporaryUsername: temporaryUsername,
            wallet: wallet, network: network, signer: signer, newController: newController,
            contestFundCredits: contestFundCredits, topUp: topUp)
    }

    /// Inputs captured before authorization; helpers never resolve a new wallet.
    private struct IdentityCreationContext {
        let wallet: ManagedPlatformWallet
        let network: Network
        let modelContainer: ModelContainer
        let signer: KeychainSigner
        let pubkeys: [ManagedPlatformWallet.IdentityPubkey]
        let fundingSource: DWIdentityFundingSource
        let username: String
        let invitationURI: String?
        let requiredIdentityFundingDuffs: UInt64
        /// Started when the user authorized a shielded-funded create.
        let shieldedProofTiming: ShieldedProofTiming?
    }

    /// Submit only the selected funding route when no paid lock or identity exists.
    /// `fundedNow` is false when an earlier registration turned out to have
    /// created the identity, so this call paid nothing.
    private func createFundedIdentity(
        _ context: IdentityCreationContext
    ) async throws -> (identityId: Identifier, fundedNow: Bool) {
        let wallet = context.wallet
        let modelContainer = context.modelContainer
        let signer = context.signer
        let pubkeys = context.pubkeys
        let invitationURI = context.invitationURI
        let requiredIdentityFundingDuffs = context.requiredIdentityFundingDuffs
        let identityId: Identifier
        switch context.fundingSource {
        case .core:
            return try await Self.registeringBesideEarlier(on: wallet) {
                try await AssetLockInputLimit.mappingRefusal(
                    Self.coreInputCheck(amountDuffs: requiredIdentityFundingDuffs)
                ) {
                    self.clearShieldedChargedFailureRecord(walletId: wallet.walletId, network: context.network)
                    return try await wallet.registerIdentityWithFunding(
                        amountDuffs: requiredIdentityFundingDuffs,
                        accountIndex: Self.defaultAccountIndex,
                        identityIndex: Self.pinnedIdentityIndex,
                        identityPubkeys: pubkeys,
                        signer: signer)
                }.0
            }

        case .platformPayment:
            let targetCredits =
                UInt64(requiredIdentityFundingDuffs)
                * PlatformPaymentIdentityFundingPolicy.creditsPerDuff
            Self.logger.info("🪪 IDENT-COORD :: PP targetCredits=\(targetCredits, privacy: .private)")
            let clearedRecord = shieldedChargedFailureRecord(walletId: wallet.walletId, network: context.network)
            do {
                self.clearShieldedChargedFailureRecord(walletId: wallet.walletId, network: context.network)
                // The SDK reads the addresses' balances from Platform and
                // selects inputs that give the identity `targetCredits` and
                // leave the first one the fee of exactly these keys.
                let created = try await wallet.registerIdentityFromAccountAddresses(
                    accountIndex: Self.platformFundingAccountIndex,
                    amountCredits: targetCredits,
                    identityIndex: Self.pinnedIdentityIndex,
                    identityPubkeys: pubkeys,
                    signer: signer)
                identityId = created.identityId
                PlatformAddressSyncCoordinator.shared.syncAfterIdentityFunding()
            } catch {
                restoreShieldedChargedFailureRecord(clearedRecord, after: error)
                let candidates = try? PlatformPaymentIdentityFundingPolicy.candidates(
                    walletId: wallet.walletId, modelContainer: modelContainer)
                throw Self.addressFundedCreateFailure(
                    error,
                    candidates: candidates ?? [],
                    totalCredits: candidates.map(PlatformPaymentIdentityFundingPolicy.fundingAccountCredits)
                        ?? SwiftDashSDKWalletState.shared.platformPaymentCredits,
                    fundingDuffs: requiredIdentityFundingDuffs,
                    feeReserveCredits: NewIdentityFeeReserve.shared.credits)
            }

        case .shielded:
            identityId = try await createIdentityFromShieldedPool(
                context,
                proofTiming: context.shieldedProofTiming
                    ?? ShieldedProverWarmup.shared.beginProofOperation(.identityFromShieldedPool))

        case .invitation:
            // DIP-13 claim: register the invitee's identity funded
            // by the voucher embedded in the link. The SDK refetches
            // the funding tx and rebuilds the IS/CL proof itself;
            // key prep above is identical to every other source.
            guard let invitationURI else {
                throw CoordinatorError.missingInvitation
            }
            do {
                self.clearShieldedChargedFailureRecord(walletId: wallet.walletId, network: context.network)
                let managed = try await wallet.claimInvitation(
                    uri: invitationURI,
                    identityIndex: Self.pinnedIdentityIndex,
                    identityPubkeys: pubkeys,
                    signer: signer,
                    nowUnix: UInt32(Date().timeIntervalSince1970))
                identityId = try managed.getId()
            } catch let claimError {
                // The SDK refuses a repeated claim instead of returning the
                // identity an earlier claim created. When this wallet's own
                // earlier claim lost its result before the identity was
                // stored, that identity sits at the pinned slot. It is taken
                // only when it is the invitation's own identity: any other
                // identity at the slot must not get the invitation's username.
                // The probe stores whatever identity it finds (one of this
                // seed's own); only the comparison decides what continues.
                guard InvitationClaimFailure.isRepeatedClaim(claimError),
                      let prospectiveId = try? await wallet.invitationProspectiveIdentityId(uri: invitationURI),
                      let existingId = try? await wallet.loadIdentity(atIndex: Self.pinnedIdentityIndex),
                      existingId == prospectiveId
                else {
                    throw Self.invitationClaimFailure(claimError)
                }
                // The same rule as a resume after the PIN: the name goes on
                // only while Platform, read now, shows the identity has none
                // and no request. Another device may have named it already;
                // when that cannot be read, the card's next check decides.
                guard await invitationIdentityStillUnnamed(
                    existingId, wallet: wallet, network: context.network, modelContainer: modelContainer)
                else {
                    Self.logger.info("🪪 IDENT-COORD :: invitation claim refused; the invitation's identity is not known to need a name — not registering")
                    throw CoordinatorError.invitationOwnClaimRecorded
                }
                Self.logger.info("🪪 IDENT-COORD :: invitation claim refused, the invitation's identity found at index \(Self.pinnedIdentityIndex) — recovering it")
                identityId = existingId
            }
            // The voucher is spent now, whatever happens to the username
            // next: from here on this is an ordinary "identity exists,
            // username required" recovery, not an invitation. Cleared by the
            // link itself, not "the current wallet": the user may have
            // switched wallet while the claim ran.
            // A failed removal is retried on every reload until it succeeds.
            PendingInvitationStore.shared.retireConsumed(normalizedURI: invitationURI)
        }
        return (identityId, true)
    }

    /// Runs `register`, a registration paid from Core, and reads the SDK's two
    /// refusals beside an earlier registration of the wallet. In both nothing
    /// was signed or paid for this call:
    ///
    /// - the earlier one was sent and is not settled: reported as an
    ///   unconfirmed write, so no screen offers a new payment. The wallet keeps
    ///   sending the earlier one by itself, so this is not tried again here;
    /// - the earlier one had executed: its identity is read back from the
    ///   pinned slot. When it cannot be read, that is an unconfirmed write too.
    static func registeringBesideEarlier<Wallet: IdentityLockResuming>(
        on wallet: Wallet, register: () async throws -> Identifier
    ) async throws -> (identityId: Identifier, fundedNow: Bool) {
        do {
            return (try await register(), true)
        } catch PlatformWalletError.pendingOperationInProgress {
            logger.info("🪪 IDENT-COORD :: an earlier registration is still being confirmed — nothing paid now")
            throw CoordinatorError.platformWriteUnconfirmed
        } catch PlatformWalletError.earlierOperationExecuted {
            guard let identityId = try? await wallet.loadIdentity(atIndex: pinnedIdentityIndex) else {
                logger.warning("🪪 IDENT-COORD :: an earlier registration went through, its identity could not be read")
                throw CoordinatorError.platformWriteUnconfirmed
            }
            logger.info("🪪 IDENT-COORD :: an earlier registration went through — taking its identity")
            return (identityId, false)
        }
    }

    /// Reuse a persisted identity or paid Core lock before considering new funding.
    /// `fundedNow` is true only when this call created and funded the identity
    /// for the current request.
    private func createOrRecoverIdentity(
        _ context: IdentityCreationContext, recoveryLock: RegistrationRecoveryLock?
    ) async throws -> (identityId: Identifier, fundedNow: Bool) {
        let wallet = context.wallet
        let modelContainer = context.modelContainer
        let signer = context.signer
        let pubkeys = context.pubkeys
        let identityId: Identifier
        if let existingId = lookupExistingIdentityId(
            walletId: wallet.walletId,
            modelContainer: modelContainer)
        {
            Self.logger.info("🪪 IDENT-COORD :: recovery — local identity exists at index \(Self.pinnedIdentityIndex, privacy: .public), skipping IdentityCreate")
            identityId = existingId
            reconcileConsumedRecoveryLock(
                recoveryLock,
                identityId: existingId,
                walletId: wallet.walletId,
                modelContainer: modelContainer)
        } else if let recoveryLock {
            identityId = try await recoverIdentity(
                from: recoveryLock, wallet: wallet, network: context.network, pubkeys: pubkeys,
                signer: signer, modelContainer: modelContainer)
        } else {
            return try await createFundedIdentity(context)
        }
        return (identityId, false)
    }

    /// The identity a paid Core lock was meant for: the one Platform already
    /// has at the pinned index, or a new one created from the same lock with
    /// `pubkeys`, the keys prepared for this attempt. The network can have
    /// moved to another key set since the lock was paid, so the keys of the
    /// interrupted attempt are not reused.
    func recoverIdentity<Wallet: IdentityLockResuming>(
        from recoveryLock: RegistrationRecoveryLock,
        wallet: Wallet,
        network: Network,
        pubkeys: [ManagedPlatformWallet.IdentityPubkey],
        signer: KeychainSigner,
        modelContainer: ModelContainer
    ) async throws -> Identifier {
        // The app may have died after Platform accepted
        // IdentityCreate but before the identity persister callback
        // reached SwiftData. Probe the deterministic DIP-9 slot
        // first; blindly resubmitting in that state produces the
        // unique-key collision from BUG-2.
        if let platformIdentityId = try await wallet.loadIdentity(atIndex: Self.pinnedIdentityIndex) {
            Self.logger.info("🪪 IDENT-COORD :: recovery — Platform identity found at index \(Self.pinnedIdentityIndex, privacy: .public), skipping IdentityCreate")
            reconcileConsumedRecoveryLock(
                recoveryLock,
                identityId: platformIdentityId,
                walletId: wallet.walletId,
                modelContainer: modelContainer)
            return platformIdentityId
        }
        guard let outPoint = Self.parseOutPointHex(recoveryLock.outPointHex) else {
            throw NSError(
                domain: "DWIdentityRegistrationCoordinator",
                code: -2,
                userInfo: [
                    NSLocalizedDescriptionKey: String(
                        localized: "The pending registration payment could not be restored.",
                        comment: "DashPay › Username registration: error when an interrupted registration's payment cannot be resumed.")
                ])
        }
        Self.logger.info("🪪 IDENT-COORD :: recovery — resuming original asset lock vout=\(outPoint.vout, privacy: .public)")
        return try await Self.registeringBesideEarlier(on: wallet) {
            self.clearShieldedChargedFailureRecord(walletId: wallet.walletId, network: network)
            return try await wallet.resumeIdentityWithAssetLock(
                outPointTxid: outPoint.txidWire,
                outPointVout: outPoint.vout,
                identityIndex: Self.pinnedIdentityIndex,
                identityPubkeys: pubkeys,
                signer: signer).0
        }.identityId
    }

    /// The claim's refusals that decide what happens to the invitation, as
    /// the coordinator's own cases. Nothing else is renamed: a spent voucher
    /// (`assetLockAlreadyConsumed`) and one not chain-locked yet keep their
    /// typed SDK errors for `InvitationClaimFailure.classify`.
    nonisolated static func invitationClaimFailure(_ error: Error) -> Error {
        switch error {
        case PlatformWalletError.invitationKeysAlreadyRegistered(identityId: _, consensus: nil, payment: _):
            // The claim's proved lookup found the keys' owner and sent
            // nothing. With a consensus error Platform refused the broadcast
            // instead: not proof-verified, so the error stays as it is and
            // the card's status query decides.
            return CoordinatorError.invitationKeysTaken
        case PlatformWalletError.invitationClaimedByThisWallet:
            return CoordinatorError.invitationOwnClaimRecorded
        case PlatformWalletError.invitationNotReady:
            return CoordinatorError.invitationNotSynced
        default:
            return error
        }
    }

    /// Preserve payment/creation failure phases independently of funding dispatch.
    private static func preservingUnconfirmedOutcome(_ error: Error) -> Error {
        switch error {
        case SDKError.stateTransitionResultUnconfirmed, PlatformWalletError.transactionBroadcastUnconfirmed,
             PlatformWalletError.shieldedSpendUnconfirmed:
            return CoordinatorError.platformWriteUnconfirmed
        default:
            return error
        }
    }

    /// Preserve funding-stage routing even when its submission result is unknown.
    /// A refusal the wallet may still overturn keeps its reason here and not in
    /// `preservingUnconfirmedOutcome`, which also words writes that are no top-up.
    static func identityTopUpFailure(_ error: Error) -> CoordinatorError {
        if let code = PlatformRefusal.codeBehindRefusedTopUp(error) {
            return .identityTopUp(CoordinatorError.identityTopUpRefused(code: code))
        }
        return .identityTopUp(preservingUnconfirmedOutcome(error))
    }

    private func reportIdentityCreationFailure(
        _ error: Error, controller: DWIdentityRegistrationController
    ) -> Error {
        let error = Self.preservingUnconfirmedOutcome(error)
        if let coordError = error as? CoordinatorError {
            switch coordError {
            case .shieldedCreateUnconfirmed, .platformWriteUnconfirmed, .identityTopUpRefused,
                 .invitationKeysTaken, .invitationOwnClaimRecorded, .invitationNotSynced,
                 .invitationOtherIdentity, .invitationRegistrationPending, .invitationUndetermined:
                // An invitation pays nothing: its refusals fail the creation.
                failedAtPhase = .creatingID
            case .noWallet, .noNetwork, .noModelContainer, .noSDK, .authCancelled, .authFailed, .keyDerivation,
                 .identityRegistration, .dpnsRegistration, .availabilityCheck, .purchase,
                 .purchaseCompletedInOriginalContext, .insufficientPlatformCredits, .insufficientShieldedBalance,
                 .shieldedBalanceImmature, .shieldedPoolTooSmall, .noShieldedFallbackAddress,
                 .missingInvitation, .alreadyInFlight, .invalidTemporaryUsername,
                 .contextChanged, .usernameUnavailable, .identityTopUp, .identityBalanceUnavailable,
                 .insufficientCoreBalanceForTopUp, .shieldedTopUpNotPriced, .shieldedTopUpPending,
                 .topUpExceedsConfirmed, .topUpNotConfirmed,
                 .shieldedRegistrationCharged, .shieldedRegistrationNotClassified, .usernameAvailabilityUnknown,
                 .contestFundUnavailable:
                failedAtPhase = .processingPayment
            }
            lastError = coordError
            controller.enterFailed(coordError.localizedDescription)
            return coordError
        }
        switch currentFundingSource {
        case .core:
            failedAtPhase = assetLockStatus < 2 ? .processingPayment : .creatingID
        case .platformPayment, .shielded, .invitation:
            failedAtPhase = .creatingID
        }
        lastError = error
        controller.enterFailed(PlatformRefusal.text(for: error))
        return CoordinatorError.identityRegistration(error)
    }

    /// Registration for an identity that already exists. No IdentityCreate;
    /// when `topUpSource` is set and the identity holds less than the name
    /// needs, the shortfall is topped up from that source first (see
    /// `fundExistingIdentityIfNeeded`). nil registers on the existing credits.
    @discardableResult
    func resumeUsernameRegistration(
        identityId: Identifier,
        username: String,
        temporaryUsername: String? = nil,
        topUpSource: DWIdentityFundingSource? = nil,
        authorizedTopUpDuffs: UInt64? = nil,
        authorizedShieldedFeeCredits: UInt64? = nil,
        /// An invitation's identity: after the PIN it must still have no
        /// name and no request (names loaded), or nothing is registered.
        requiresUnnamed: Bool = false
    ) async throws -> Identifier {
        guard !isAttemptActive else {
            throw CoordinatorError.alreadyInFlight
        }
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let network = SwiftDashSDKHost.shared.runningNetwork,
              let container = SwiftDashSDKHost.shared.modelContainer,
              DWCurrentUserIdentityInfo.shared.isCurrentNetworkContextReady else {
            throw CoordinatorError.noWallet
        }
        DWCurrentUserIdentityInfo.shared.refreshFromSDK()
        guard DWCurrentUserIdentityInfo.shared.identityId == identityId else {
            throw CoordinatorError.contextChanged
        }
        if let temporaryUsername {
            guard DWContestedNameStatusService.isContestedLabel(username),
                  !DWContestedNameStatusService.isContestedLabel(temporaryUsername) else {
                throw CoordinatorError.invalidTemporaryUsername
            }
        }
        resetState()
        currentUsername = username
        registrationWalletId = wallet.walletId
        registrationNetwork = network
        resumedIdentityId = identityId
        isRegisteringUsername = true
        // What the row reports if the top-up runs: the payment step is judged
        // by the source, as for a new identity.
        currentFundingSource = topUpSource ?? .core
        let newController = DWIdentityRegistrationController()
        controller = newController
        wireController(newController)
        newController.enterPreparingKeys() // reserves the slot while authentication is open
        defer { DWCurrentUserIdentityInfo.shared.refreshFromSDK() }
        // Before the PIN prompt and any top-up, as on the create path.
        let contestFundCredits = try await resolveContestFund(
            isContested: DWContestedNameStatusService.isContestedLabel(username),
            network: network, controller: newController)
        do {
            try await authorizer.authorize()
        } catch DWIdentityAuthorizer.AuthError.cancelled {
            resetState()
            throw CoordinatorError.authCancelled
        } catch {
            lastError = CoordinatorError.authFailed
            newController.enterFailed(lastErrorMessage ?? "")
            throw CoordinatorError.authFailed
        }
        if requiresUnnamed, !(await invitationIdentityStillUnnamed(
            identityId, wallet: wallet, network: network, modelContainer: container)) {
            // A name or request appeared on Platform (another device), or it
            // could not be read: the invitation's username does not go on.
            Self.logger.info("🪪 IDENT-COORD :: invitation resume — the identity is no longer known to need a name; not registering")
            lastError = CoordinatorError.invitationOwnClaimRecorded
            newController.enterFailed(lastErrorMessage ?? "")
            throw CoordinatorError.invitationOwnClaimRecorded
        }
        do {
            // No keys are prepared here: after a restore from the seed the SDK
            // stores the derivation path of each of the identity's keys, and
            // `KeychainSigner` derives the signing key from it.
            try validateRegistrationContext(walletId: wallet.walletId, network: network)
        } catch {
            lastError = error
            newController.enterFailed(PlatformRefusal.text(for: error))
            throw error
        }
        return try await finishUsernameRegistration(
            identityId: identityId, username: username, temporaryUsername: temporaryUsername,
            wallet: wallet, network: network, signer: KeychainSigner(modelContainer: container, network: network),
            newController: newController, contestFundCredits: contestFundCredits,
            topUp: topUpSource.map {
                IdentityTopUpPlan(
                    source: $0, modelContainer: container, authorizedDuffs: authorizedTopUpDuffs,
                    authorizedShieldedFeeCredits: authorizedShieldedFeeCredits)
            })
    }

    /// Whether the wallet+network scope the UsernamePrefs registration records
    /// key off is still this registration's. Narrower than
    /// `validateRegistrationContext`: a record only needs the scope, not an
    /// identity snapshot that may be mid-refresh.
    private static func isRecordScopeCurrent(walletId: Data, network: Network) -> Bool {
        WalletEnvironment.network == network
            && (WalletEnvironment.activeWalletIdHex as String?) == walletId.hexEncodedString()
    }

    /// The host is running `walletId` on `network` and both are the selected
    /// ones. Shared with the standalone proof-link publication, which guards
    /// the same thing around its own awaits.
    static func isActiveContext(walletId: Data, network: Network) -> Bool {
        SwiftDashSDKHost.shared.wallet?.walletId == walletId
            && SwiftDashSDKHost.shared.runningNetwork == network
            && isRecordScopeCurrent(walletId: walletId, network: network)
    }

    private func validateRegistrationContext(walletId: Data, network: Network) throws {
        guard collaborators.isActiveContext(walletId, network) else {
            throw CoordinatorError.contextChanged
        }
        if let resumedIdentityId {
            let snapshot = DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
            guard !snapshot.isLoading, snapshot.identityId == resumedIdentityId else {
                throw CoordinatorError.contextChanged
            }
        }
    }

    func registrationNameState(
        _ username: String, identityId: Identifier, wallet: ManagedPlatformWallet
    ) async throws -> UsernameRegistrationRecoveryFlow.NameState {
        // A contested domain is not proof of ownership. Check the live vote first.
        if DWContestedNameStatusService.isContestedLabel(username),
           let vote = try await wallet.fetchContestVoteState(identityId: identityId, label: username) {
            switch vote.winner {
            case .none:
                if vote.contenders.contains(where: { $0.identityId == identityId }) { return .voting }
            case .wonByIdentity(let winner):
                guard winner == identityId else { throw CoordinatorError.usernameUnavailable }
                return .owned
            case .locked:
                throw CoordinatorError.usernameUnavailable
            }
        }
        if let owner = try await wallet.resolveDpnsName(username) {
            guard owner == identityId else { throw CoordinatorError.usernameUnavailable }
            return .owned
        }
        if DWContestedNameStatusService.isContestedLabel(username) {
            // The identity-scoped vote lookup can return nil for a resolved
            // contest or for another contender. A locked/closed poll still
            // prevents registration even though no identity owns the name.
            switch await UsernameMarketplaceService().contestPrecheck(label: username) {
            case .locked:
                throw CoordinatorError.usernameUnavailable
            case .activeContest(_, let endsAt):
                if let endsAt,
                   UsernameMarketplaceService.contenderJoinDeadline(voteEnd: endsAt) <= Date() {
                    throw CoordinatorError.usernameUnavailable
                }
            case .unknown:
                throw CoordinatorError.usernameAvailabilityUnknown
            case .fresh:
                break
            }
        }
        return .available
    }

    /// How an existing identity is topped up before its name is registered:
    /// the source the user chose, and the store its Platform inputs are read
    /// from.
    private struct IdentityTopUpPlan {
        let source: DWIdentityFundingSource
        let modelContainer: ModelContainer
        /// The top-up the user confirmed; nil when no amount was shown.
        var authorizedDuffs: UInt64? = nil
        /// The pool fee the user confirmed for a top-up from Shielded.
        var authorizedShieldedFeeCredits: UInt64? = nil
    }

    private func finishUsernameRegistration(
        identityId: Identifier, username: String, temporaryUsername: String?,
        wallet: ManagedPlatformWallet, network: Network, signer: KeychainSigner,
        newController: DWIdentityRegistrationController,
        authorize: () async throws -> Void = {},
        contestFundCredits: UInt64?,
        topUp: IdentityTopUpPlan? = nil
    ) async throws -> Identifier {
        defer { DWCurrentUserIdentityInfo.shared.refreshFromSDK() }
        do {
            return try await registerNames(
                identityId: identityId, username: username, temporaryUsername: temporaryUsername,
                wallet: wallet, network: network, signer: signer, newController: newController,
                authorize: authorize, contestFundCredits: contestFundCredits, topUp: topUp)
        } catch DWIdentityAuthorizer.AuthError.cancelled {
            throw DWIdentityAuthorizer.AuthError.cancelled
        } catch {
            Self.logger.error("🪪 IDENT-COORD :: username step failed: \(error)")
            isFundingExistingIdentity = false
            let isTopUpFailure = (error as? CoordinatorError)?.isIdentityTopUp == true
            failedAtPhase = isTopUpFailure ? .processingPayment : .registrationUsername
            lastError = error
            newController.enterFailed(PlatformRefusal.text(for: error))
            throw error
        }
    }

    /// The most a contested name's write states it pays into its contest
    /// (`ContestedUsernameFee.contestFundCeilingCredits`); nil for a name
    /// that joins no contest. A fund that cannot be resolved fails the
    /// attempt on `controller`.
    private func resolveContestFund(
        isContested: Bool, network: Network, controller: DWIdentityRegistrationController
    ) async throws -> UInt64? {
        guard isContested else { return nil }
        do {
            return try await ContestedUsernameFee.shared.contestFundCeilingCredits(scope: network.persistenceScope)
        } catch {
            let failure = Self.contestFundFailure(error)
            failedAtPhase = .registrationUsername
            lastError = failure
            controller.enterFailed(failure.localizedDescription)
            throw failure
        }
    }

    /// Tops up an existing identity so it can pay for the names about to be
    /// registered — Android's `CreateIdentityService` does the same with a
    /// fresh asset lock when the username costs more than the identity holds.
    ///
    /// The balance is read live from Platform, never from the persisted row:
    /// the row can lag, and after an app kill between a landed top-up and the
    /// registration it is the live figure that shows the identity is already
    /// funded, so a retry does not pay a second time. If the read fails the
    /// attempt stops rather than guess.
    ///
    /// Sources: Core builds a new asset lock (`topUpIdentityWithFunding`),
    /// Platform spends the credits on the wallet's own Platform addresses of
    /// both types, which the SDK selects (`topUpIdentityFromAccountAddresses`),
    /// and Shielded spends notes of the pool on a plan priced here
    /// (`shieldedTopUpQuote`).
    ///
    /// The live balance does not show a Shielded top-up that was sent and has
    /// no known result yet, so while the wallet holds one, no source tops up.
    private func fundExistingIdentityIfNeeded(
        identityId: Identifier, username: String, temporaryUsername: String?,
        plan: IdentityTopUpPlan, contestFundCredits: UInt64,
        wallet: ManagedPlatformWallet, network: Network,
        signer: KeychainSigner, newController: DWIdentityRegistrationController
    ) async throws {
        let requiredCredits = Self.requiredRegistrationCredits(
            username: username, temporaryUsername: temporaryUsername,
            contestFundCredits: contestFundCredits)
        let heldCredits: UInt64
        do {
            heldCredits = try await wallet.refreshIdentityBalance(identityId: identityId)
        } catch {
            Self.logger.error("🪪 IDENT-COORD :: identity balance read failed: \(error)")
            throw CoordinatorError.identityTopUp(CoordinatorError.identityBalanceUnavailable)
        }
        let topUpDuffs = Self.identityTopUpDuffs(requiredCredits: requiredCredits, heldCredits: heldCredits)
        Self.logger.info("🪪 IDENT-COORD :: existing identity requiredCredits=\(requiredCredits, privacy: .private) heldCredits=\(heldCredits, privacy: .private) topUpDuffs=\(topUpDuffs, privacy: .private) authorized=\(plan.authorizedDuffs == nil ? "none" : AppLogMessage.redacted, privacy: .public) source=\(plan.source.logLabel, privacy: .public)")
        switch Self.topUpDecision(neededDuffs: topUpDuffs, authorizedDuffs: plan.authorizedDuffs) {
        case .notNeeded:
            return
        case .notConfirmed:
            throw CoordinatorError.identityTopUp(CoordinatorError.topUpNotConfirmed(neededDuffs: topUpDuffs))
        case .exceedsConfirmed(let confirmedDuffs):
            throw CoordinatorError.identityTopUp(
                CoordinatorError.topUpExceedsConfirmed(neededDuffs: topUpDuffs, confirmedDuffs: confirmedDuffs))
        case .proceed:
            break
        }
        guard !Self.hasPendingShieldedTopUp(
            walletId: wallet.walletId, identityId: identityId, context: plan.modelContainer.mainContext)
        else {
            throw CoordinatorError.identityTopUp(CoordinatorError.shieldedTopUpPending)
        }

        // Re-emitting `.inFlight` is what makes the bridge re-read the step:
        // the flag alone publishes nothing.
        isFundingExistingIdentity = true
        newController.enterInFlight()
        do {
            try validateRegistrationContext(walletId: wallet.walletId, network: network)
            switch plan.source {
            case .core:
                let spendableDuffs = SwiftDashSDKWalletState.shared.feeAwareMaxSendable()
                guard spendableDuffs >= topUpDuffs else {
                    throw CoordinatorError.insufficientCoreBalanceForTopUp(
                        neededDuffs: topUpDuffs, availableDuffs: spendableDuffs)
                }
                let inputCheck = Self.coreInputCheck(amountDuffs: topUpDuffs)
                try AssetLockInputLimit.requireFits(inputCheck)
                _ = try await IdentityTopUpDidComplete.announcing(
                    walletId: wallet.walletId, network: network, identityId: identityId,
                    suppliedCredits: topUpDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff) {
                    try await AssetLockInputLimit.mappingRefusal(inputCheck) {
                        self.clearShieldedChargedFailureRecord(walletId: wallet.walletId, network: network)
                        return try await wallet.topUpIdentityWithFunding(
                            identityId: identityId,
                            amountDuffs: topUpDuffs,
                            accountIndex: Self.defaultAccountIndex)
                    }
                }
            case .platformPayment:
                let targetCredits = topUpDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff
                let clearedRecord = shieldedChargedFailureRecord(walletId: wallet.walletId, network: network)
                do {
                    _ = try await IdentityTopUpDidComplete.announcing(
                        walletId: wallet.walletId, network: network, identityId: identityId,
                        suppliedCredits: targetCredits) {
                        self.clearShieldedChargedFailureRecord(walletId: wallet.walletId, network: network)
                        return try await wallet.topUpIdentityFromAccountAddresses(
                            identityId: identityId,
                            accountIndex: Self.platformFundingAccountIndex,
                            amountCredits: targetCredits,
                            feeReserveCredits: PlatformPaymentIdentityFundingPolicy.feeHeadroomCredits,
                            signer: signer)
                    }
                } catch {
                    // The SDK's own shortfall check runs inside the call, so
                    // a refusal before sending puts the explanation back.
                    restoreShieldedChargedFailureRecord(clearedRecord, after: error)
                    throw Self.addressFundedTopUpFailure(
                        error,
                        candidates: (try? PlatformPaymentIdentityFundingPolicy.candidates(
                            walletId: wallet.walletId, modelContainer: plan.modelContainer)) ?? [],
                        targetCredits: targetCredits)
                }
                PlatformAddressSyncCoordinator.shared.syncAfterIdentityFunding()
                SwiftDashSDKWalletState.shared.refreshPlatformPaymentCredits()
            case .shielded:
                try await topUpFromShielded(
                    identityId: identityId, topUpDuffs: topUpDuffs, heldCredits: heldCredits,
                    plan: plan, wallet: wallet, network: network)
            case .invitation:
                // Callers never plan a voucher top-up; register on what is held.
                break
            }
        } catch {
            Self.logger.error("🪪 IDENT-COORD :: existing identity top-up failed: \(error)")
            unfinishedLocksRefusal = .refusal(
                in: error, payment: .topUp(identityId: identityId), walletId: wallet.walletId)
            throw Self.identityTopUpFailure(error)
        }
        Self.logger.info("🪪 IDENT-COORD :: existing identity topped up by \(topUpDuffs, privacy: .private) duffs")
        DWCurrentUserIdentityInfo.shared.refreshFromSDK()
        isFundingExistingIdentity = false
        newController.enterInFlight()
    }

    /// The top-up of `fundExistingIdentityIfNeeded` from the shielded pool.
    private func topUpFromShielded(
        identityId: Identifier, topUpDuffs: UInt64, heldCredits: UInt64,
        plan: IdentityTopUpPlan, wallet: ManagedPlatformWallet, network: Network
    ) async throws {
        guard let manager = SwiftDashSDKHost.shared.manager else { throw CoordinatorError.noWallet }
        let quote = try await Self.shieldedTopUpQuote(
            on: manager, walletId: wallet.walletId, neededDuffs: topUpDuffs,
            confirmedFeeCredits: plan.authorizedShieldedFeeCredits)
        // Pricing reads the notes and can outlast a wallet switch.
        try validateRegistrationContext(walletId: wallet.walletId, network: network)
        let clearedRecord = shieldedChargedFailureRecord(walletId: wallet.walletId, network: network)
        do {
            _ = try await IdentityTopUpDidComplete.announcing(
                walletId: wallet.walletId, network: network, identityId: identityId,
                suppliedCredits: quote.recipientCredits) {
                self.clearShieldedChargedFailureRecord(walletId: wallet.walletId, network: network)
                return try await ShieldedPoolSpend.topUpIdentity(
                    identityId, on: manager, quote: quote, wallet: wallet, balanceBefore: heldCredits)
            }
        } catch {
            restoreShieldedChargedFailureRecord(clearedRecord, after: error)
            throw IdentityTopUpViewModel.isOutcomeUnknown(error) ? CoordinatorError.platformWriteUnconfirmed : error
        }
    }

    /// Prices the top-up from the pool for what the identity needs now, which
    /// can be less than the confirmed amount. Throws, with nothing sent, when
    /// no fee was confirmed, the notes cannot pay it, or its fee is above the
    /// confirmed one.
    static func shieldedTopUpQuote(
        on sdk: ShieldedPoolSpending, walletId: Data, neededDuffs: UInt64, confirmedFeeCredits: UInt64?
    ) async throws -> ShieldedSpendQuote {
        guard let confirmedFeeCredits else {
            throw CoordinatorError.topUpNotConfirmed(neededDuffs: neededDuffs)
        }
        let quote: ShieldedSpendQuote
        do {
            quote = try await ShieldedSpendQuote.make(
                on: sdk, walletId: walletId, purpose: .identityTopUp,
                recipientCredits: neededDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff)
        } catch {
            throw CoordinatorError.shieldedTopUpNotPriced(
                ShieldedSpendQuote.pricingFailureText(error, purpose: .identityTopUp))
        }
        guard quote.feeCredits <= confirmedFeeCredits else {
            throw ShieldedTransferCoordinator.CoordinatorError.shieldedFeeChanged(quote)
        }
        return quote
    }

    /// Withdraws the step-2.9 bookmark of an attempt that never reached the
    /// network. Safe to call when none was written. Only a bookmark this
    /// attempt created is dropped: one it found belongs to an earlier attempt
    /// that may have been submitted, so it is handed back for reconciliation.
    private func withdrawPrematureBookmark(
        _ username: String, isContested: Bool, createdByThisAttempt: Bool,
        identityId: Identifier, network: Network, wallet: ManagedPlatformWallet
    ) {
        guard isContested else { return }
        if createdByThisAttempt {
            DWContestedNameStatusService.shared.clearPending(
                label: username, for: network, walletId: wallet.walletId)
        } else {
            DWContestedNameStatusService.shared.releaseProvisionalMarker(
                label: username, network: network, identityId: identityId, walletId: wallet.walletId)
        }
    }

    private func registerNames(
        identityId: Identifier, username: String, temporaryUsername: String?,
        wallet: ManagedPlatformWallet, network: Network, signer: KeychainSigner,
        newController: DWIdentityRegistrationController,
        authorize: () async throws -> Void,
        contestFundCredits: UInt64?,
        topUp: IdentityTopUpPlan?
    ) async throws -> Identifier {
        try validateRegistrationContext(walletId: wallet.walletId, network: network)
        isRegisteringUsername = true
        assetLockPollingTask?.cancel()
        let registrationContainer = SwiftDashSDKHost.shared.modelContainer
        let draftScope = UsernameRegistrationDraftStore.Scope(
            network: network.persistenceScope, walletId: wallet.walletId, identityId: identityId)
        try UsernameRegistrationDraftStore().save(
            .init(username: username, temporaryUsername: temporaryUsername), for: draftScope)
        let isContestedSubmission = DWContestedNameStatusService.isContestedLabel(username)
        var nameState = UsernameRegistrationRecoveryFlow.NameState.available
        // Step 2.9: bookmark a contested submission BEFORE the document exists.
        //
        // `registerDpnsName` below creates the DPNS domain document for a
        // contested label too — voting only decides who keeps it — while the
        // bookmark that marks it as "not ours yet" used to be written at step
        // 3.5. Everything that filters in-flight contested labels reads that
        // bookmark, so for the whole submission the app treated the name as
        // owned: More offered a Profile row for it, and the request-status
        // screen (whose entry guards on `pendingLabel`) could not be opened at
        // all, which made the row's ⓘ a dead control.
        //
        // Written from the local predicate — no network needed to know a label
        // is contested — and withdrawn again if the registration throws, or if
        // step 3.5 finds the name was already ours.
        //
        // Provisional until step 3.5 confirms it: an app killed before the DPNS
        // write returns never reaches either path, and a marker from an earlier
        // launch must not read as a submitted request (see
        // `reconcileProvisionalSubmission`).
        var createdBookmark = false
        if isContestedSubmission {
            createdBookmark = DWContestedNameStatusService.shared.recordSubmission(
                label: username, network: network, identityId: identityId, walletId: wallet.walletId,
                promoteOnWin: true, provisional: true)
        }

        // Step 3: reconcile first; an RPC failure never implies availability.
        do {
            nameState = try await UsernameRegistrationRecoveryFlow.run(
                authorize: authorize,
                validateContext: {
                    try self.validateRegistrationContext(walletId: wallet.walletId, network: network)
                },
                lookup: {
                    newController.enterInFlight()
                    return try await self.registrationNameState(
                        username, identityId: identityId, wallet: wallet)
                },
                register: {
                    // Not resolved yet only behind a recovered paid lock; a
                    // failure here is reported by `finishUsernameRegistration`.
                    var maxContestFund = contestFundCredits
                    if maxContestFund == nil, isContestedSubmission {
                        maxContestFund = try await ContestedUsernameFee.shared
                            .contestFundCeilingCredits(scope: network.persistenceScope)
                    }
                    // Only once the lookup says the name is still to be
                    // registered: a retry of a submission that already landed
                    // must not pay for it again.
                    if let topUp {
                        try await self.fundExistingIdentityIfNeeded(
                            identityId: identityId, username: username,
                            temporaryUsername: temporaryUsername, plan: topUp,
                            contestFundCredits: maxContestFund ?? 0,
                            wallet: wallet, network: network, signer: signer,
                            newController: newController)
                    }
                    try await UsernameRegistrationRecoveryFlow.registerOnceIdentityIsSeen(
                        validateContext: {
                            try self.validateRegistrationContext(walletId: wallet.walletId, network: network)
                        },
                        register: {
                            self.clearShieldedChargedFailureRecord(walletId: wallet.walletId, network: network)
                            _ = try await wallet.registerDpnsName(
                                identityId: identityId, name: username, signer: signer,
                                maxContestFund: maxContestFund)
                        })
                })
            Self.logger.info("🪪 IDENT-COORD :: DPNS name registered: \(username, privacy: .public)")
            // A request for another name is now on Platform: an earlier one's
            // missing instant name is no longer what to report. Settled here,
            // after authorization and the write, so a cancelled or refused
            // attempt — on any entry point, the invitation claim included —
            // leaves it in place; a retry of that same name keeps it too.
            if Self.isRecordScopeCurrent(walletId: wallet.walletId, network: network) {
                UsernamePrefs.shared.clearFailedCompanion(unlessUsername: username)
            }
        } catch DWIdentityAuthorizer.AuthError.cancelled {
            withdrawPrematureBookmark(
                username, isContested: isContestedSubmission, createdByThisAttempt: createdBookmark,
                identityId: identityId, network: network, wallet: wallet)
            throw DWIdentityAuthorizer.AuthError.cancelled
        } catch let error as CoordinatorError where error.isIdentityTopUp {
            // Nothing reached DPNS; keep the typed error so the failure is
            // reported at the payment step.
            withdrawPrematureBookmark(
                username, isContested: isContestedSubmission, createdByThisAttempt: createdBookmark,
                identityId: identityId, network: network, wallet: wallet)
            throw error
        } catch {
            Self.logger.error("🪪 IDENT-COORD :: DPNS registration failed: \(error)")
            let error = Self.preservingUnconfirmedOutcome(error)
            // A submitted write may still enter voting. Retain its provisional
            // bookmark and promotion intent for normal name reconciliation.
            if case CoordinatorError.platformWriteUnconfirmed = error {
                DWContestedNameStatusService.shared.markSubmissionUnconfirmed(
                    label: username, network: network, identityId: identityId, walletId: wallet.walletId)
                throw CoordinatorError.dpnsRegistration(error)
            }
            withdrawPrematureBookmark(
                username, isContested: isContestedSubmission, createdByThisAttempt: createdBookmark,
                identityId: identityId, network: network, wallet: wallet)
            throw CoordinatorError.dpnsRegistration(error)
        }

        if !isContestedSubmission || nameState == .owned {
            DWCurrentUserIdentityInfo.persistConfirmedUsername(
                username, identityId: identityId, walletId: wallet.walletId, container: registrationContainer)
        }

        // Step 3.5: branch on contested-name status. The SDK uses the
        // same `registerDpnsName` call for contested and uncontested
        // labels, but the on-chain effect differs: a contested name
        // is "preregistered" pending masternode voting (~90 min
        // testnet, ~2 weeks mainnet). The label is NOT actually
        // claimed until the vote resolves. We:
        //   1. Bookmark the submission via DWContestedNameStatusService
        //      so the CreateUsername form can detect the in-flight
        //      submission on relaunch and swap to the status screen.
        //   2. Refresh the SDK's contested-names cache so a
        //      subsequent `getContestedDpnsNames()` read sees the
        //      label (otherwise we'd race against the next idle
        //      sync).
        //   3. Skip the DWGlobalOptions mirror writes in
        //      `handlePhaseChange` — they run when
        //      `checkPendingContestResolution()` detects the win and
        //      calls `DWContestedNameStatusService.finalizeWon(username:)`.
        Self.logger.info("🪪 IDENT-COORD :: contested=\(isContestedSubmission, privacy: .public) label=\(username, privacy: .public)")
        if isContestedSubmission && nameState != .owned {
            // Persist a conservative network-scoped deadline together with
            // the label BEFORE the first vote-state read. Platform can
            // legitimately return nil until the contest is indexed; without
            // this fallback a relaunch after resolution would have no safe
            // point from which to query canonical ownership. Also confirms the
            // provisional step-2.9 marker: the request is in.
            DWContestedNameStatusService.shared.recordSubmission(
                label: username,
                network: network, identityId: identityId, walletId: wallet.walletId,
                promoteOnWin: true)
            do {
                _ = try await wallet.syncContestedDpnsNames(identityId: identityId)
                Self.logger.info("🪪 IDENT-COORD :: contested-names cache synced")
            } catch {
                Self.logger.warning("🪪 IDENT-COORD :: syncContestedDpnsNames failed: \(error)")
            }
            do {
                if let voteState = try await wallet.fetchContestVoteState(
                    identityId: identityId,
                    label: username) {
                    DWContestedNameStatusService.shared
                        .recordVotingEndTime(voteState.endTime, label: username, network: network, walletId: wallet.walletId)
                }
            } catch {
                Self.logger.warning("🪪 IDENT-COORD :: initial contest vote-state fetch failed: \(error)")
            }
        }

        // Step 3.6: companion (temporary) username. The contested label
        // above is only preregistered — it belongs to nobody until the
        // vote resolves — so the user asked for a second, non-contested
        // name to be reachable at in the meantime. Same identity, same
        // signer, no additional PIN prompt. Failure is deliberately
        // non-fatal: the contested submission (the primary intent, and
        // the user's locked funds) already succeeded, so the flow
        // completes and the form reports the partial outcome from
        // `temporaryUsernameError`.
        if let temporaryUsername, isContestedSubmission {
            do {
                _ = try await UsernameRegistrationRecoveryFlow.run(
                    authorize: {},
                    validateContext: {
                        try self.validateRegistrationContext(walletId: wallet.walletId, network: network)
                    },
                    lookup: {
                        try await self.registrationNameState(
                            temporaryUsername, identityId: identityId, wallet: wallet)
                    },
                    register: {
                        try await UsernameRegistrationRecoveryFlow.registerOnceIdentityIsSeen(
                            validateContext: {
                                try self.validateRegistrationContext(walletId: wallet.walletId, network: network)
                            },
                            register: {
                                self.clearShieldedChargedFailureRecord(walletId: wallet.walletId, network: network)
                                _ = try await wallet.registerDpnsName(
                                    identityId: identityId, name: temporaryUsername, signer: signer)
                            })
                    })
                DWCurrentUserIdentityInfo.persistConfirmedUsername(
                    temporaryUsername, identityId: identityId, walletId: wallet.walletId, container: registrationContainer)
                registeredTemporaryUsername = temporaryUsername
                if Self.isRecordScopeCurrent(walletId: wallet.walletId, network: network) {
                    // This request now has its instant name, whichever one
                    // failed before.
                    UsernamePrefs.shared.clearFailedCompanion(forContestedLabel: username)
                }
                Self.logger.info("🪪 IDENT-COORD :: temporary DPNS name registered: \(temporaryUsername, privacy: .public)")
                // Push the new label into the identity read model right
                // away (same post-registration refresh the marketplace's
                // `register(label:)` does) so profile/username surfaces
                // don't wait for the next Home-appear sync.
                DWCurrentUserIdentityInfo.shared.refreshFromSDK()
            } catch {
                temporaryUsernameError = error.localizedDescription
                Self.logger.error("🪪 IDENT-COORD :: temporary DPNS registration failed: \(error)")
                // Kept past this attempt: the form has usually handed off to
                // the status row by now, so Request details is where the user
                // learns the instant name is missing and can try it again.
                // Written only while the registration's wallet and network are
                // still the active ones, which is the scope the record uses.
                if Self.isRecordScopeCurrent(walletId: wallet.walletId, network: network) {
                    UsernamePrefs.shared.failedCompanion = .init(
                        username: temporaryUsername,
                        contestedLabel: username,
                        // Raw, worded when shown: the wording follows the
                        // app's language at display time.
                        reason: error.localizedDescription,
                        refusalCode: PlatformRefusal.storableCode(of: error))
                } else {
                    Self.logger.warning("🪪 IDENT-COORD :: failed instant username not recorded — the active wallet or network changed")
                }
            }
        }

        // Step 3.7: the proof-of-identity link, when the user gave one before
        // submitting. Published here for the same reason the companion name is:
        // the identity exists, the signer is authorized, and masternode owners
        // can only weigh the link while the vote is open. Non-fatal — the
        // request is already in, and the link can be added later from
        // "Request details".
        if let verificationURL = pendingVerificationURL, isContestedSubmission {
            pendingVerificationURL = nil
            do {
                // The awaits above (registration, contested-name sync, vote
                // state) leave room for a wallet or network switch; a document
                // written after one would land for the wrong context. Skipped,
                // not retried: the link can still be added from "Request
                // details".
                try validateRegistrationContext(walletId: wallet.walletId, network: network)
                try await IdentityVerifyService.shared.publish(
                    url: verificationURL,
                    forLabel: username,
                    identityId: identityId,
                    wallet: wallet,
                    network: network,
                    signer: signer)
            } catch CoordinatorError.contextChanged {
                Self.logger.info("🪪 IDENT-COORD :: identity-verify publish skipped: registration context changed")
            } catch {
                Self.logger.error("🪪 IDENT-COORD :: identity-verify publish failed: \(error)")
            }
        }

        // Refresh confirmed ownership in the SDK cache and persistence, including
        // reconciliation which skipped broadcasting an already-owned name.
        if !isContestedSubmission || nameState == .owned || registeredTemporaryUsername != nil {
            _ = try? await wallet.syncDpnsNames(identityId: identityId)
        }

        // Step 4: mark complete + mirror to DWGlobalOptions. Keep the captured
        // wallet/network guards inside the balance refresh so a later context
        // switch cannot publish into another wallet.
        return completeNameRegistration(
            identityId: identityId, username: username, nameState: nameState, draftScope: draftScope,
            walletId: wallet.walletId, network: network, newController: newController
        ) {
            await DWCurrentUserIdentityInfo.shared.refreshBalanceFromNetwork(
                identityId: identityId, wallet: wallet, network: network)
        }
    }

    /// Step 4 of `registerNames`: mark complete + mirror to DWGlobalOptions.
    /// The controller transition triggers the phaseSubscription sink which
    /// posts the notification + writes DWGlobalOptions (skipped for contested
    /// submissions — see handlePhaseChange).
    ///
    /// Completion bookkeeping and the success return must not depend on
    /// `refreshBalance`, the optional network read of the identity's credits:
    /// it starts in its own task after the completion is recorded.
    func completeNameRegistration(
        identityId: Identifier,
        username: String,
        nameState: UsernameRegistrationRecoveryFlow.NameState,
        draftScope: UsernameRegistrationDraftStore.Scope,
        walletId: Data,
        network: Network,
        newController: DWIdentityRegistrationController,
        refreshBalance: @escaping @MainActor () async -> Void
    ) -> Identifier {
        if nameState == .owned {
            collaborators.contestedNames.clearPending(label: username, for: network, walletId: walletId)
        }
        if temporaryUsernameError == nil {
            collaborators.draftStore.clear(for: draftScope)
        }
        // A registration succeeded: the registering wallet's charged failure is explained no more.
        collaborators.shieldedFailureStore.clear(walletId: walletId, network: network)
        do {
            try validateRegistrationContext(walletId: walletId, network: network)
        } catch {
            // Preserve the successful result and original scoped bookkeeping;
            // never mirror it into a newly selected wallet or report failure.
            resetState()
            completedRegistrationContextMessage = String(
                localized: "The name request succeeded for the original identity. Switch back to the original wallet and network to see its status.",
                comment: "DashPay › Username registration: message after a username request succeeded while the user switched to another wallet or network.")
            Self.logger.info("DPNS completed in original context; current UI reconciliation deferred")
            return identityId
        }
        DWCurrentUserIdentityInfo.shared.refreshFromSDK()
        newController.enterCompleted(identityId: identityId)
        Self.logger.info("🪪 IDENT-COORD :: registration complete")

        Task { @MainActor in
            await refreshBalance()
        }
        return identityId
    }

    /// DIP-13 invitation claim: register this wallet's identity funded
    /// by the invitation voucher, then register `username` via DPNS.
    /// Same PIN gate / key prep / phase reporting / resume semantics as
    /// `startCreateUsername` — a claim that lands IdentityCreate but
    /// fails DPNS retries past the (already consumed) voucher via the
    /// persisted-identity resume path.
    ///
    /// `invitationURI` must be the normalized `dashpay://invite` /
    /// applink URI (see `DWInvitationLinkNormalizer`); structural
    /// validation should have happened in the redeem UI, but claim-time
    /// SDK errors (malformed link, already-claimed voucher, wrong
    /// network) surface here as `.identityRegistration`.
    @discardableResult
    func startClaimInvitation(
        username: String,
        invitationURI: String,
        temporaryUsername: String? = nil,
        verificationURL: URL? = nil
    ) async throws -> Identifier {
        try await startCreateUsername(
            username,
            fundingSource: .invitation,
            invitationURI: invitationURI,
            temporaryUsername: temporaryUsername,
            verificationURL: verificationURL)
    }

    /// Credits a buyer identity must hold: the sale price plus the same
    /// 0.03-DASH headroom a fresh registration funds itself with, covering the
    /// purchase transition fee (and Core-side asset-lock conversion losses).
    static func purchaseRequiredCredits(priceCredits: UInt64) -> UInt64 {
        priceCredits + UInt64(DWDP_MIN_BALANCE_TO_CREATE_USERNAME) * 1_000
    }

    /// The Core funding of a fresh identity that buys a name needing
    /// `requiredCredits`, rounded up to whole duffs.
    static func purchaseIdentityFundingDuffs(requiredCredits: UInt64) -> UInt64 {
        (requiredCredits + 999) / 1_000
    }

    /// The input check for a Core asset lock of `amountDuffs` that funds or
    /// tops up an identity: the network's cap.
    static func coreInputCheck(amountDuffs: UInt64) -> AssetLockInputLimit.Check {
        AssetLockInputLimit.Check(amountDuffs: amountDuffs, inputBudget: AssetLockInputPolicy.platformInputBudget)
    }

    /// The Core top-up a purchase sends to an existing identity holding
    /// `heldCredits`; 0 when it already holds enough.
    static func purchaseTopUpDuffs(priceCredits: UInt64, heldCredits: UInt64) -> UInt64 {
        identityTopUpDuffs(requiredCredits: purchaseRequiredCredits(priceCredits: priceCredits), heldCredits: heldCredits)
    }

    /// Direct purchase of a marketplace-listed name from the
    /// create-username flow: ensure this wallet's identity exists and
    /// holds enough credits — creating it Core-funded, or topping it up
    /// from the wallet balance — then buy at exactly `priceCredits`.
    ///
    /// Core funding only: the form offers this purchase against the
    /// wallet balance, and the marketplace's own buy sheet remains the
    /// path for already-funded identities
    /// (`UsernameMarketplaceService.purchase`). Same PIN gate /
    /// single-flight / phase reporting as `startCreateUsername`; the
    /// `.completed` transition performs the DWGlobalOptions mirror
    /// writes (a purchase never writes a contested bookmark, so the
    /// deferral branch in `handlePhaseChange` cannot trigger).
    ///
    /// `resumingLock`: a paid registration lock the user chose to finish. The
    /// identity is created from it, and only what it lacks is topped up.
    @discardableResult
    func startPurchaseUsername(
        name: String, priceCredits: UInt64, resumingLock: AssetLockBuiltOutPoint? = nil
    ) async throws -> Identifier {
        Self.logger.info("🪪 IDENT-COORD :: startPurchaseUsername priceCredits=\(priceCredits, privacy: .private)")
        guard let wallet = SwiftDashSDKHost.shared.wallet else {
            throw CoordinatorError.noWallet
        }
        guard let network = SwiftDashSDKHost.shared.runningNetwork else {
            throw CoordinatorError.noNetwork
        }
        guard let modelContainer = SwiftDashSDKHost.shared.modelContainer else {
            throw CoordinatorError.noModelContainer
        }
        // The trade index keys on the protocol's normalization, which only
        // the SDK applies. Resolved before anything is paid, so a missing SDK
        // stops the purchase instead of leaving a funded identity without it.
        // `requireNormalizedLabel` tells "Platform not connected" from "label
        // not normalizable".
        let normalizedName = try ContestedNamesService().requireNormalizedLabel(for: name)

        let identitySnapshot = DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
        guard !identitySnapshot.isLoading else { throw CoordinatorError.noWallet }
        let selectedIdentityId = identitySnapshot.identityId

        // Single-flight — same rationale as `startCreateUsername`: the
        // funding FFI calls race to their terminal even if we stop
        // observing, and two funding attempts must never overlap.
        guard !isAttemptActive else {
            Self.logger.warning("🪪 IDENT-COORD :: rejecting concurrent purchase; phase=\(AppLogMessage.caseName(of: phase) ?? "-", privacy: .public)")
            throw CoordinatorError.alreadyInFlight
        }
        // Before the PIN prompt: the Core lock this purchase would build
        // (a top-up of the shortfall, or the new identity's funding) is
        // never built over the input limit (`AssetLockInputPolicy`).
        let requiredCredits = Self.purchaseRequiredCredits(priceCredits: priceCredits)
        let purchaseFundingDuffs = selectedIdentityId.map {
            Self.purchaseTopUpDuffs(
                priceCredits: priceCredits,
                heldCredits: UsernameMarketplaceService.identityBalanceCredits(identityId: $0, container: modelContainer))
        } ?? Self.purchaseIdentityFundingDuffs(requiredCredits: requiredCredits)
        let inputCheck = Self.coreInputCheck(amountDuffs: purchaseFundingDuffs)
        // A resumed lock is already paid: what its identity lacks is checked
        // once that identity's balance is known.
        if purchaseFundingDuffs > 0, resumingLock == nil {
            do {
                try AssetLockInputLimit.requireFits(inputCheck)
            } catch {
                throw CoordinatorError.identityRegistration(error)
            }
        }
        resetState()
        currentUsername = name
        registrationWalletId = wallet.walletId
        registrationNetwork = network
        currentFundingSource = .core

        let newController = DWIdentityRegistrationController()
        controller = newController
        wireController(newController)
        newController.enterPreparingKeys()
        // Both funding branches below (IdentityCreate, top-up) move value
        // through a Core asset lock, so the polling applies as in the
        // Core-funded registration path.
        startAssetLockPolling(walletId: wallet.walletId, modelContainer: modelContainer)

        do {
            try await authorizer.authorize()
        } catch DWIdentityAuthorizer.AuthError.cancelled {
            resetState()
            throw CoordinatorError.authCancelled
        } catch {
            lastError = CoordinatorError.authFailed
            newController.enterFailed(lastErrorMessage ?? "")
            throw CoordinatorError.authFailed
        }

        do {
            try validatePurchaseContext(walletId: wallet.walletId, network: network, identityId: selectedIdentityId)
        } catch {
            newController.enterFailed(PlatformRefusal.text(for: error))
            throw error
        }

        let signer = KeychainSigner(modelContainer: modelContainer, network: network)

        let identityId: Identifier
        /// The identity the purchase tops up; nil while it has none.
        var toppedUpIdentityId = selectedIdentityId
        do {
            if toppedUpIdentityId == nil, let resumingLock {
                let pubkeys = try await DWDashPayIdentityKeys.prepareRegistrationKeys(
                    wallet: wallet, identityIndex: Self.pinnedIdentityIndex, network: network)
                try validatePurchaseContext(
                    walletId: wallet.walletId, network: network, identityId: selectedIdentityId)
                newController.enterInFlight()
                toppedUpIdentityId = try await recoverIdentity(
                    from: RegistrationRecoveryLock(resuming: resumingLock), wallet: wallet, network: network,
                    pubkeys: pubkeys, signer: signer, modelContainer: modelContainer)
            }
            if let existingId = toppedUpIdentityId {
                identityId = existingId
                newController.enterInFlight()
                // Top up only the shortfall. The persisted balance can lag
                // the chain; the headroom absorbs small drift, and the SDK
                // still pre-flights the real balance inside the purchase.
                // An identity created just now may have no stored row yet.
                let heldCredits = selectedIdentityId == nil
                    ? try await wallet.refreshIdentityBalance(identityId: existingId)
                    : UsernameMarketplaceService.identityBalanceCredits(
                        identityId: existingId,
                        container: modelContainer)
                let shortfallDuffs = Self.purchaseTopUpDuffs(priceCredits: priceCredits, heldCredits: heldCredits)
                if shortfallDuffs > 0 {
                    Self.logger.info("🪪 IDENT-COORD :: purchase top-up shortfallDuffs=\(shortfallDuffs, privacy: .private)")
                    let shortfallCheck = Self.coreInputCheck(amountDuffs: shortfallDuffs)
                    try AssetLockInputLimit.requireFits(shortfallCheck)
                    _ = try await IdentityTopUpDidComplete.announcing(
                        walletId: wallet.walletId, network: network, identityId: existingId,
                        suppliedCredits: shortfallDuffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff) {
                        try await AssetLockInputLimit.mappingRefusal(shortfallCheck) {
                            self.clearShieldedChargedFailureRecord(walletId: wallet.walletId, network: network)
                            return try await wallet.topUpIdentityWithFunding(
                                identityId: existingId,
                                amountDuffs: shortfallDuffs,
                                accountIndex: Self.defaultAccountIndex)
                        }
                    }
                }
            } else {
                // Fresh identity, funded with the full purchase amount.
                // Key prep is identical to the registration path.
                newController.enterPreparingKeys()
                let pubkeys = try await DWDashPayIdentityKeys.prepareRegistrationKeys(
                    wallet: wallet, identityIndex: Self.pinnedIdentityIndex, network: network)
                try validatePurchaseContext(
                    walletId: wallet.walletId, network: network, identityId: selectedIdentityId)
                newController.enterInFlight()
                let fundingDuffs = Self.purchaseIdentityFundingDuffs(requiredCredits: requiredCredits)
                identityId = try await Self.registeringBesideEarlier(on: wallet) {
                    try await AssetLockInputLimit.mappingRefusal(Self.coreInputCheck(amountDuffs: fundingDuffs)) {
                        self.clearShieldedChargedFailureRecord(walletId: wallet.walletId, network: network)
                        return try await wallet.registerIdentityWithFunding(
                            amountDuffs: fundingDuffs,
                            accountIndex: Self.defaultAccountIndex,
                            identityIndex: Self.pinnedIdentityIndex,
                            identityPubkeys: pubkeys,
                            signer: signer)
                    }.0
                }.identityId
            }
        } catch {
            Self.logger.error("🪪 IDENT-COORD :: purchase funding failed: \(error)")
            unfinishedLocksRefusal = .refusal(
                in: error, payment: toppedUpIdentityId.map { .topUp(identityId: $0) } ?? .registration,
                walletId: wallet.walletId)
            let error = Self.preservingUnconfirmedOutcome(error)
            failedAtPhase = assetLockStatus < 2 ? .processingPayment : .creatingID
            lastError = error
            newController.enterFailed(PlatformRefusal.text(for: error))
            throw CoordinatorError.identityRegistration(error)
        }

        // The purchase itself — exact-price: the SDK pre-flights the
        // listing and the buyer's balance, and consensus rejects any
        // seller-side price change (typed `.priceChanged`). The trade
        // index keys on the normalized label.
        do {
            try validatePurchaseContext(walletId: wallet.walletId, network: network, identityId: selectedIdentityId)
            self.clearShieldedChargedFailureRecord(walletId: wallet.walletId, network: network)
            _ = try await wallet.purchaseDpnsName(
                purchaserIdentityId: identityId,
                name: normalizedName,
                expectedPriceCredits: priceCredits,
                signer: signer)
            Self.logger.info("🪪 IDENT-COORD :: purchased \(name, privacy: .public) for \(priceCredits, privacy: .private) credits")
            // Bought now: an earlier lost contest for it no longer hides it.
            // The label as asked for; the store matches DPNS-normalized forms.
            DWContestedNameStatusService.shared.clearRejected(
                label: name, for: network, identityId: identityId, walletId: wallet.walletId)
        } catch {
            Self.logger.error("🪪 IDENT-COORD :: purchase failed: \(error)")
            failedAtPhase = .registrationUsername
            let coordError = CoordinatorError.purchase(Self.preservingUnconfirmedOutcome(error))
            lastError = coordError
            newController.enterFailed(lastErrorMessage ?? "")
            throw coordError
        }

        // The name now points at this identity — but a purchase writes
        // marketplace rows, not the `dpns_names` cache every username
        // surface reads. Pull the name into that cache, then adopt the
        // identity through the same reconciliation the seed-recovery path
        // uses: main-identity bookmark, DWGlobalOptions mirrors from SDK
        // truth, contacts refresh, and the canonical registration
        // notification that installs the DashPay tabs. (The bare
        // phase-completion below is NOT enough for an identity that
        // arrived outside the bridge — DWDashPayModel deliberately
        // ignores bridge events without a registration username.)
        do {
            _ = try await wallet.syncDpnsNames(identityId: identityId)
        } catch {
            // The reconcile falls back to persisted rows; the Home-appear
            // syncFromNetwork retries the cache pull.
            Self.logger.warning("🪪 IDENT-COORD :: post-purchase syncDpnsNames failed: \(error)")
        }
        let adoptedInCurrentContext = UsernamePurchaseCompletion.reconcileIfCurrent(
            isCurrent: {
                SwiftDashSDKHost.shared.wallet?.walletId == wallet.walletId
                    && SwiftDashSDKHost.shared.runningNetwork == network
                    && WalletEnvironment.network == network
                    && DWCurrentUserIdentityInfo.shared.refreshedSnapshot().identityId == identityId
            },
            reconcile: {
                // Bought from the create-username flow, so it becomes the main
                // name — recorded before the reconcile, which mirrors
                // `usernames.first`.
                DWCurrentUserIdentityInfo.shared.promoteToMainName(
                    name, identityId: identityId, walletId: wallet.walletId, network: network)
                _ = DWCurrentUserIdentityInfo.shared.reconcileRecoveredIdentity()
            })
        guard adoptedInCurrentContext else {
            // The purchase is final. Do not mark it failed/retryable or mutate
            // the new wallet's mirrors through a normal completed transition.
            resetState()
            throw CoordinatorError.purchaseCompletedInOriginalContext(name: name, identityId: identityId)
        }
        // The reconcile adopted the CANONICAL SDK label into the mirrors.
        // Align `currentUsername` with it before the `.completed`
        // transition, whose mirror write would otherwise overwrite the
        // adopted label with the buyer's raw typed form (any casing that
        // normalizes equal can buy the name).
        if let adopted = DWGlobalOptions.sharedInstance().dashpayUsername, !adopted.isEmpty {
            currentUsername = adopted
        }
        newController.enterCompleted(identityId: identityId)
        Self.logger.info("🪪 IDENT-COORD :: purchase complete")
        return identityId
    }

    /// Revalidate the selected identity as well as wallet/network after authorization
    /// and funding, before another operation can spend the captured context's funds.
    private func validatePurchaseContext(walletId: Data, network: Network, identityId: Data?) throws {
        try validateRegistrationContext(walletId: walletId, network: network)
        if let identityId, DWCurrentUserIdentityInfo.shared.refreshedSnapshot().identityId != identityId {
            throw CoordinatorError.contextChanged
        }
    }

    /// Restart the flow after a `.failed` terminal phase. Identical
    /// to `startCreateUsername(_:fundingSource:)` — the prior
    /// controller is discarded and a fresh attempt runs end-to-end.
    /// The Keychain-persisted identity keys from the prior attempt
    /// are overwritten during pre-derive. Invitation attempts retry
    /// through `startClaimInvitation` (the URI is required), not here.
    @discardableResult
    func retry(
        _ username: String,
        fundingSource: DWIdentityFundingSource = .core,
        temporaryUsername: String? = nil,
        authorizedTopUpDuffs: UInt64? = nil,
        authorizedShieldedFeeCredits: UInt64? = nil
    ) async throws -> Identifier {
        Self.logger.info("🪪 IDENT-COORD :: retry contested=\(DWContestedNameStatusService.isContestedLabel(username)) funding=\(fundingSource.logLabel, privacy: .public)")
        return try await startCreateUsername(
            username,
            fundingSource: fundingSource,
            temporaryUsername: temporaryUsername,
            authorizedTopUpDuffs: authorizedTopUpDuffs,
            authorizedShieldedFeeCredits: authorizedShieldedFeeCredits)
    }

    /// Clear terminal state. An active FFI operation cannot be cancelled, so
    /// retain its single-flight guard until it actually completes.
    func cancel() {
        Self.logger.info("🪪 IDENT-COORD :: cancel")
        guard !isAttemptActive else { return }
        resetState()
    }

    /// Forward DPNS availability checks to the SDK. Used by
    /// `DWCheckExistenceUsernameValidationRule` (legacy form) and
    /// `CreateUsernameViewModel.checkIfBlocked` (SwiftUI form) to replace
    /// `DSIdentitiesManager.searchIdentityByDashpayUsername:`.
    func dpnsCheckAvailability(_ name: String) async throws -> Bool {
        guard let sdk = SwiftDashSDKHost.shared.sdk else {
            throw CoordinatorError.noSDK
        }
        do {
            return try await sdk.dpnsCheckAvailability(name: name)
        } catch {
            Self.logger.error("🪪 IDENT-COORD :: dpns availability check failed: \(error)")
            throw CoordinatorError.availabilityCheck(error)
        }
    }

    func registrationRecovery() -> UsernameRegistrationRecovery {
        guard DWCurrentUserIdentityInfo.shared.isCurrentNetworkContextReady,
              let wallet = SwiftDashSDKHost.shared.wallet,
              let container = SwiftDashSDKHost.shared.modelContainer else { return .none }
        DWCurrentUserIdentityInfo.shared.refreshFromSDK()
        let snapshot = DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
        guard !snapshot.isLoading else { return .none }
        if snapshot.hasIdentity { return snapshot.registrationRecovery }
        return lookupRegistrationRecoveryLock(walletId: wallet.walletId, modelContainer: container) == nil
            ? .none : .pendingCoreAssetLock
    }

    func pendingUsernameDraft() -> UsernameRegistrationDraftStore.Draft? {
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let network = SwiftDashSDKHost.shared.runningNetwork,
              let id = registrationRecovery().identityId else { return nil }
        return UsernameRegistrationDraftStore().draft(for: .init(
            network: network.persistenceScope, walletId: wallet.walletId, identityId: id))
    }

    // MARK: - Contested-name resolution

    /// Fire-and-forget reconciliation of the pending contested-DPNS
    /// submission (recorded by `recordSubmission` at submit time) against
    /// Platform's resolved state. Triggered from Home appear / app
    /// foreground; O(1) no-op when nothing is pending. Never throws — a
    /// failed check logs and retries on the next trigger.
    ///
    /// Outcomes: `ContestVoteState.winner` is us →
    /// `finalizeWon(username:)` performs the DWGlobalOptions mirror writes
    /// deferred by `handlePhaseChange`; another winner / locked / a contest
    /// that disappeared after its recorded deadline → clear the bookmark;
    /// still voting or not indexed yet → nothing. `getDpnsNames()` alone is
    /// never proof of a win because preregistration writes that document
    /// before voting begins.
    ///
    /// Appear/foreground alone left a vote that ended while the app stayed
    /// open reading "Voting" until the user happened to switch screens, so
    /// every pass also schedules the next one against the earliest deadline
    /// (`scheduleNextContestCheck`).
    func checkPendingContestResolution() {
        let service = DWContestedNameStatusService.shared
        guard !service.pendingLabels.isEmpty || !service.provisionalLabels.isEmpty else {
            // Nothing bookmarked. On a wallet restored mid-vote that is not
            // "nothing to do" — the bookmark lives in UserDefaults, scoped per
            // wallet + network, so a restore starts with none while the request
            // is still out for a vote. Ask Platform instead of offering the
            // user a second registration for a name they may already win.
            recoverPendingContestsIfNeeded()
            return
        }
        guard contestResolutionTask == nil else { return } // single-flight
        switch phase {
        case .preparingKeys, .inFlight:
            // Don't reconcile mid-registration — but keep watching. The timer
            // fires once, and a registration running when it does (a retry of
            // the instant companion, say) used to end the monitoring: nothing
            // restarts it after a plain name or a failure. Re-armed here, it
            // comes back until the coordinator is free. Re-arming only
            // schedules another look: what a bookmark means — confirmed, or a
            // marker from a submission that failed ambiguously — is still
            // decided by the check itself.
            scheduleNextContestCheck()
            return
        case .idle, .completed, .failed:
            break
        }
        contestResolutionTask = Task { [weak self] in
            await self?.runPendingContestResolution()
            self?.contestResolutionTask = nil
            self?.scheduleNextContestCheck()
        }
    }

    /// Re-check a pending contest shortly after its deadline, and keep
    /// re-checking every minute past it: Platform settles the poll at the
    /// first block after the end, and the vote state can lag that. Before
    /// the deadline the wait is capped, so a stale or fallback deadline
    /// cannot put the check to sleep for the whole mainnet window.
    /// A suspended app does not run the timer; foregrounding triggers a
    /// check of its own, which reschedules.
    private func scheduleNextContestCheck() {
        contestTimerTask?.cancel()
        contestTimerTask = nil
        guard let network = WalletEnvironment.network else { return }
        let service = DWContestedNameStatusService.shared
        let labels = service.pendingLabels(for: network)
        guard !labels.isEmpty else { return }

        let now = Date()
        let nextDeadline = labels
            .compactMap { service.pendingVotingEndTime(label: $0, for: network) }
            .filter { $0 > now }
            .min()
        let delay: TimeInterval
        if let nextDeadline {
            delay = min(nextDeadline.timeIntervalSince(now) + 20, 30 * 60)
        } else {
            delay = 60
        }
        contestTimerTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.checkPendingContestResolution()
        }
    }

    /// Rebuilds contested bookmarks for an identity whose local record is
    /// gone — a restore from seed, or a reinstall.
    ///
    /// Platform is the authority: our identity is a contender in an unresolved
    /// contest, or it is not. Read through `activeContests` (async, off the
    /// main thread) rather than the per-identity query, which is a synchronous
    /// main-actor FFI call and would freeze Home on every appear.
    ///
    /// Runs once per launch per wallet + network, and only for an identity
    /// with no username of its own — the state where the app would otherwise
    /// invite a second, paid registration.
    private func recoverPendingContestsIfNeeded() {
        guard contestRecoveryTask == nil else { return }
        switch phase {
        case .preparingKeys, .inFlight:
            return
        case .idle, .completed, .failed:
            break
        }
        guard let network = WalletEnvironment.network else { return }
        guard let identityId = DWCurrentUserIdentityInfo.shared.identityId else { return }
        // The wallet this identity belongs to, pinned now: the recovered
        // bookmarks are written after a network round trip, and an omitted
        // wallet scope resolves to whichever wallet is active by then.
        guard let walletId = SwiftDashSDKHost.shared.wallet?.walletId,
              (WalletEnvironment.activeWalletIdHex as String?) == walletId.hexEncodedString()
        else { return }
        // Deliberately NOT gated on "this wallet owns no username": the flow
        // this recovery exists for — a contested request with an instant
        // companion registered beside it — leaves the wallet owning a name
        // while its contested one is still out for a vote. The caller already
        // establishes the only condition that matters: no bookmark is held.

        let scope = "\(network.rawValue):\(ScriptAddressCodec.base58Encode(identityId))"
        guard Self.attemptedContestRecoveries.insert(scope).inserted else { return }

        contestRecoveryTask = Task { [weak self] in
            await self?.runPendingContestRecovery(identityId: identityId, walletId: walletId, network: network)
            self?.contestRecoveryTask = nil
        }
    }

    private func runPendingContestRecovery(identityId: Data, walletId: Data, network: Network) async {
        let myIdentity = ScriptAddressCodec.base58Encode(identityId)
        let contests: [DPNSContest]
        do {
            contests = try await ContestedNamesService().activeContests()
        } catch {
            // Transient: the scope stays marked for this launch, and the next
            // one retries. Recovery must not turn into a per-appear query.
            Self.logger.info("🪪 IDENT-COORD :: contest recovery — list failed: \(error)")
            return
        }

        let mine = contests.filter { contest in
            contest.contenders.contains { $0.identityId == myIdentity }
        }
        guard !mine.isEmpty else { return }

        let service = DWContestedNameStatusService.shared
        for contest in mine {
            // The spelling this identity actually requested, when the FFI could
            // decode it — the normalized form is what Platform indexes, not
            // what the user typed.
            let label = contest.contenders
                .first { $0.identityId == myIdentity }?
                .displayLabel
                // Our own contender document did not decode. When the whole
                // contest requested a single spelling, that spelling is also
                // ours — no guessing involved. With two or more, keep the
                // normalized form rather than adopt someone else's name.
                ?? (contest.requestedLabels.count == 1 ? contest.requestedLabels[0] : nil)
                ?? contest.normalizedLabel
            service.recordSubmission(label: label, network: network, identityId: identityId, walletId: walletId)
            if let endTime = contest.endTime {
                service.recordVotingEndTime(endTime, label: label, network: network, walletId: walletId)
            }
            Self.logger.info("🪪 IDENT-COORD :: contest recovery — restored bookmark for \(label, privacy: .public)")
        }

        // The bookmarks are the originating wallet's either way; the UI is
        // told only if that wallet is still the one on screen.
        guard WalletEnvironment.network == network,
              (WalletEnvironment.activeWalletIdHex as String?) == walletId.hexEncodedString(),
              DWCurrentUserIdentityInfo.shared.identityId == identityId
        else {
            Self.logger.info("🪪 IDENT-COORD :: contest recovery — context changed during the query; bookmarks kept for their wallet, UI not refreshed")
            return
        }

        // Every voting surface reads the bookmark on this notification.
        NotificationCenter.default.post(name: .DWDashPayRegistrationStatusUpdated, object: nil)
        // The restored bookmarks need the same monitoring a fresh submission
        // gets: resolution now, then the deadline timer.
        checkPendingContestResolution()
    }

    /// The three ways a contest ends for us. `lostVote` and `blocked` are
    /// kept apart all the way to the row: a blocked name belongs to nobody
    /// and never will, a lost one simply belongs to someone else.
    private enum ContestOutcome { case won, lostVote, blocked }

    private func runPendingContestResolution() async {
        guard let expectedNetwork = WalletEnvironment.network else { return }


        // Bounded wait for host hydration — the Home-appear trigger can
        // fire before SwiftDashSDKWalletRuntime finishes starting. Give up
        // quietly; the next trigger retries.
        var attempts = 0
        while SwiftDashSDKHost.shared.wallet == nil || SwiftDashSDKHost.shared.modelContainer == nil {
            attempts += 1
            if attempts > 30 {
                Self.logger.info("🪪 IDENT-COORD :: contest check — host never hydrated, retry on next trigger")
                return
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        guard SwiftDashSDKHost.shared.runningNetwork == expectedNetwork,
              let wallet = SwiftDashSDKHost.shared.wallet,
              SwiftDashSDKHost.shared.modelContainer != nil else { return }

        // nil can be the cold-launch SwiftData inverse-edge miss (see
        // DWCurrentUserIdentityInfo's wallet-side lookup rationale) —
        // transient, so never clear the bookmark on it.
        guard let identityId = DWCurrentUserIdentityInfo.shared.refreshedSnapshot().identityId
        else {
            Self.logger.info("🪪 IDENT-COORD :: contest check — no identity row yet, retry on next trigger")
            return
        }

        if let container = SwiftDashSDKHost.shared.modelContainer {
            do {
                try await DWCurrentUserIdentityInfo.shared.rehydrateLegacyContests(
                    wallet: wallet, network: expectedNetwork, container: container)
            } catch {
                Self.logger.warning("Legacy contest ownership is still unknown: \(error)")
            }
        }
        // A marker an earlier launch left before its DPNS write is settled
        // first: confirmed markers join the resolution below, the rest drop.
        for label in DWContestedNameStatusService.shared.provisionalLabels(
            for: expectedNetwork, identityId: identityId, walletId: wallet.walletId) {
            await reconcileProvisionalSubmission(
                label: label, wallet: wallet, identityId: identityId, expectedNetwork: expectedNetwork)
        }

        // Confirmed submissions only: an outcome (won / lost / blocked) is
        // never inferred for a request that may not have been sent.
        let labels = DWContestedNameStatusService.shared.pendingLabels(
            for: expectedNetwork, identityId: identityId, walletId: wallet.walletId, confirmedOnly: true)

        // Every in-flight contest resolves independently — a per-label
        // failure only skips that label for this pass.
        for label in labels {
            await resolvePendingContest(
                label: label,
                wallet: wallet,
                identityId: identityId,
                expectedNetwork: expectedNetwork)
        }
    }

    private func resolvePendingContest(
        label: String,
        wallet: ManagedPlatformWallet,
        identityId: Data,
        expectedNetwork: Network
    ) async {
        let outcome: ContestOutcome
        do {
            if let state = try await wallet.fetchContestVoteState(identityId: identityId, label: label) {
                DWContestedNameStatusService.shared
                    .recordVotingEndTime(state.endTime, label: label, network: expectedNetwork, walletId: wallet.walletId)
                switch state.winner {
                case .none:
                    return // still voting
                case .wonByIdentity(let winner):
                    outcome = (winner == identityId) ? .won : .lostVote
                case .locked:
                    outcome = .blocked
                }
            } else {
                // No vote state: contest pruned, or it never existed for
                // this identity. Re-sync the contested cache; if the label
                // dropped out (and it isn't in getDpnsNames — checked
                // above), the contest resolved against us.
                _ = try await wallet.syncContestedDpnsNames(identityId: identityId)
                let contested = try wallet.managedIdentity(identityId: identityId).getContestedDpnsNames()
                if contested.contains(where: {
                    DWContestedNameStatusService.labelsMatch($0, label)
                }) {
                    return // transient inconsistency — retry next trigger
                }
                // A missing vote state immediately after registration means
                // "not indexed yet", not "won". Only resolve the canonical
                // name owner after an authoritative deadline was observed and
                // has passed. The local getDpnsNames cache is intentionally
                // not consulted: preregistration puts the label there before
                // voting and therefore cannot prove ownership.
                guard let votingEnd = DWContestedNameStatusService.shared
                    .pendingVotingEndTime(label: label, for: expectedNetwork, walletId: wallet.walletId),
                      Date() >= votingEnd else {
                    return
                }
                // A name nobody owns after the deadline was locked; one
                // owned by another identity was voted away from us.
                let resolvedOwner = try await wallet.resolveDpnsName(label)
                if resolvedOwner == identityId {
                    outcome = .won
                } else if resolvedOwner == nil {
                    // Past the deadline, off the contested list and owned by
                    // nobody: the only ending that leaves a name unclaimed is
                    // a lock. A lookup that merely failed throws instead.
                    outcome = .blocked
                } else {
                    outcome = .lostVote
                }
            }
        } catch {
            Self.logger.warning("🪪 IDENT-COORD :: contest check for \(label, privacy: .public) failed (retry on next trigger): \(error)")
            return
        }

        if outcome == .won {
            // Pull the won name into the DPNS cache before finalizing, so the
            // persister can store it and a `promoteOnWin` promotion lands now
            // rather than on a later refresh. Best effort: the promotion
            // waits for the name either way.
            _ = try? await wallet.syncDpnsNames(identityId: identityId)
        }

        // Freshness guard: the bookmark may have been cleared or the
        // network switched while our awaits were in flight. Same MainActor
        // stretch as the mutation below, so it's atomic against
        // recordSubmission.
        guard Self.isActiveContext(walletId: wallet.walletId, network: expectedNetwork),
              DWCurrentUserIdentityInfo.shared.identityId == identityId,
              DWContestedNameStatusService.shared.pendingLabels(
                  for: expectedNetwork, identityId: identityId, walletId: wallet.walletId, confirmedOnly: true)
                  .contains(where: { DWContestedNameStatusService.labelsMatch($0, label) })
        else {
            Self.logger.info("🪪 IDENT-COORD :: contest check for \(label, privacy: .public) became stale after network/submission change")
            return
        }
        switch outcome {
        case .won:
            Self.logger.info("🪪 IDENT-COORD :: contest WON for \(label, privacy: .public) — finalizing")
            UsernamePrefs.shared.clearFailedCompanion(forContestedLabel: label)
            // The approved ending needs a record of its own. The row reached
            // Voting by clearing both the in-flight and the completed record,
            // and once `finalizeWon` makes the name owned its visibility rules
            // hide a row that has nothing to report — the win would go unsaid,
            // also after a restart. Written before `finalizeWon` announces the
            // resolution, in the wallet + network scope the guard above just
            // verified is the active one.
            UsernamePrefs.shared.completedTileUsername = label
            UsernamePrefs.shared.retireInFlightRegistration(matching: label)
            DWContestedNameStatusService.shared.finalizeWon(
                username: label,
                network: expectedNetwork,
                identityId: identityId,
                walletId: wallet.walletId)
        case .lostVote, .blocked:
            let reason = (outcome == .blocked) ? "blocked by the network" : "won by another identity"
            Self.logger.info("🪪 IDENT-COORD :: contest for \(label, privacy: .public) \(reason, privacy: .public) — clearing its bookmark; a new registration attempt is viable")
            // Kept out of the identity's names before the bookmark that hid it
            // goes: the SDK still lists the label as the identity's.
            DWContestedNameStatusService.shared.recordRejected(
                label: label, network: expectedNetwork, identityId: identityId, walletId: wallet.walletId)
            DWContestedNameStatusService.shared.clearPending(label: label, for: expectedNetwork)
            // Remember the outcome. Clearing the bookmark alone sent the row
            // straight back to "Join DashPay — request your username", so a
            // user who lost a two-week vote was never told: the request simply
            // vanished. The record drives the row's "Rejected — <name>" state
            // and its Try again, and is cleared when they act on it.
            UsernamePrefs.shared.lostContestUsername = label
            UsernamePrefs.shared.lostContestWasBlocked = (outcome == .blocked)
            // The request has its outcome, so its handoff record has nothing
            // left to report. A restart can leave that record unconsumed —
            // the bookmark is confirmed before the flow's later steps finish —
            // and the row reads it before the rejection: with the bookmark
            // gone it then said "interrupted" and kept offering a recovery for
            // a request that is over. Another request's record is not touched.
            UsernamePrefs.shared.retireInFlightRegistration(matching: label)
            // The vote is over; a missing instant name for it is no longer
            // what the user needs to hear about.
            UsernamePrefs.shared.clearFailedCompanion(forContestedLabel: label)
            // Same announcement `finalizeWon` makes. Without it the rejection
            // sat in UserDefaults until something else happened to refresh the
            // row — the tile only appeared after leaving the screen and coming
            // back.
            NotificationCenter.default.post(
                name: .DWDashPayRegistrationStatusUpdated,
                object: nil)
        }
    }

    /// Settles a marker from an ended, unconfirmed attempt or an earlier launch — the app
    /// ended between the step-2.9 marker and the DPNS write's result, so it is
    /// unknown whether the request was sent. Platform answers with the same
    /// lookup a registration retry makes:
    ///   - our identity contends in the vote → confirm; the normal resolution
    ///     takes it from there;
    ///   - the name is ours → finalize it as a win;
    ///   - still available, or taken / locked without us → drop the marker so
    ///     the row falls back to the interrupted registration and its retry.
    ///     Never reported as Rejected or Blocked: we may never have asked.
    ///   - lookup failed → keep the marker; the next trigger retries.
    private func reconcileProvisionalSubmission(
        label: String,
        wallet: ManagedPlatformWallet,
        identityId: Data,
        expectedNetwork: Network
    ) async {
        let state: UsernameRegistrationRecoveryFlow.NameState?
        do {
            state = try await registrationNameState(label, identityId: identityId, wallet: wallet)
        } catch CoordinatorError.usernameUnavailable {
            state = nil
        } catch {
            Self.logger.warning("🪪 IDENT-COORD :: provisional label lookup failed (retry on next trigger): \(error)")
            return
        }
        if state == .owned {
            _ = try? await wallet.syncDpnsNames(identityId: identityId)
        }

        // Same freshness guard as `resolvePendingContest`, and the marker must
        // still be eligible for reconciliation: a retry started meanwhile owns it.
        let service = DWContestedNameStatusService.shared
        guard Self.isActiveContext(walletId: wallet.walletId, network: expectedNetwork),
              DWCurrentUserIdentityInfo.shared.identityId == identityId,
              service.provisionalLabels(for: expectedNetwork, identityId: identityId, walletId: wallet.walletId)
                  .contains(where: { DWContestedNameStatusService.labelsMatch($0, label) })
        else { return }

        switch state {
        case .voting:
            Self.logger.info("🪪 IDENT-COORD :: provisional \(label, privacy: .public) is in the vote — confirmed")
            service.recordSubmission(
                label: label, network: expectedNetwork, identityId: identityId, walletId: wallet.walletId)
        case .owned:
            Self.logger.info("🪪 IDENT-COORD :: provisional \(label, privacy: .public) is already ours — finalizing")
            service.finalizeWon(
                username: label, network: expectedNetwork, identityId: identityId, walletId: wallet.walletId)
            return // finalizeWon announces the change itself
        case .available, nil:
            // An unknown-result write may not be indexed yet: reading the
            // name as available this soon does not prove it was never sent.
            guard !service.isAwaitingUnconfirmedSubmission(
                label: label, network: expectedNetwork, walletId: wallet.walletId)
            else {
                Self.logger.info("🪪 IDENT-COORD :: provisional label not visible yet after an unknown result — marker kept")
                return
            }
            Self.logger.info("🪪 IDENT-COORD :: provisional label was never submitted — marker dropped")
            service.clearPending(label: label, for: expectedNetwork, walletId: wallet.walletId)
        }
        NotificationCenter.default.post(name: .DWDashPayRegistrationStatusUpdated, object: nil)
    }

    // MARK: - Internal helpers

    private func wireController(_ controller: DWIdentityRegistrationController) {
        phaseSubscription = controller.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] newPhase in
                self?.handlePhaseChange(newPhase)
            }
    }

    private func handlePhaseChange(_ newPhase: DWIdentityRegistrationController.Phase) {
        phase = newPhase

        // Mirror to DWGlobalOptions on terminal success so existing
        // Obj-C consumers (87 sites referencing
        // DSBlockchainIdentity.currentDashpayUsername) keep working
        // until row #17 migrates them individually.
        //
        // Contested submissions defer these writes — the username
        // isn't actually claimed until masternode voting resolves
        // (~90 min testnet, ~2 weeks mainnet). The pending-submission
        // bookmark is the signal: `DWContestedNameStatusService.shared.pendingLabel`
        // matches `currentUsername` iff Step 3.5 wrote it just now.
        // `checkPendingContestResolution()` (Home appear/foreground)
        // calls `DWContestedNameStatusService.finalizeWon(username:)`
        // to perform them when the vote resolves in our favor.
        if case .completed(let completedIdentityId) = newPhase, let username = currentUsername,
           let walletId = registrationWalletId, let network = registrationNetwork,
           registrationWalletId == SwiftDashSDKHost.shared.wallet?.walletId,
           registrationNetwork == SwiftDashSDKHost.shared.runningNetwork,
           registrationNetwork == WalletEnvironment.network,
           registrationWalletId?.hexEncodedString() == (WalletEnvironment.activeWalletIdHex as String?) {
            // A name registered through this flow becomes the identity's main
            // name, even when the identity already owns others: it is the
            // name the user just asked to be known by.
            let isContestedSubmission = DWContestedNameStatusService.shared.isPendingLabel(username)
            if isContestedSubmission {
                if let temporaryUsername = registeredTemporaryUsername {
                    // The companion name registered in Step 3.6 is live
                    // immediately, so it is the main name while the
                    // contested label stays deferred. The contested bookmark
                    // carries `promoteOnWin`: `finalizeWon` makes the
                    // contested name main if the vote is won; a lost vote
                    // leaves the companion in place.
                    Self.logger.info("🪪 IDENT-COORD :: completed (contested) — temporary username \(temporaryUsername, privacy: .public) becomes main")
                    DWCurrentUserIdentityInfo.shared.promoteToMainName(
                        temporaryUsername, identityId: completedIdentityId, walletId: walletId, network: network)
                } else {
                    Self.logger.info("🪪 IDENT-COORD :: completed (contested) — deferring DWGlobalOptions mirror writes")
                }
            } else {
                DWCurrentUserIdentityInfo.shared.promoteToMainName(
                    username, identityId: completedIdentityId, walletId: walletId, network: network)
            }
        }

        // The registering wallet now owns an identity: drop its
        // generated-on-device marker so the next runtime start runs the
        // full pre-SPV bring-up (hygiene — the budget gate also checks local
        // rows). Independent of the username mirror above, and keyed by the
        // wallet this attempt started for, not the host's current wallet,
        // which a switch may have rebound meanwhile.
        if case .completed = newPhase, let walletId = registrationWalletId {
            GeneratedWalletIdentityMarker.clear(walletId: walletId)
        }

        // Stop asset-lock polling on terminal phases — no further
        // statusRaw transitions will arrive.
        switch newPhase {
        case .completed, .failed:
            assetLockPollingTask?.cancel()
            assetLockPollingTask = nil
            // The contest check refuses to run mid-registration, and the form
            // hands off on `.inFlight`, so a More appearance during the attempt
            // armed nothing. Start it once a request has completed — on the
            // next turn, once this phase is published; it keeps its own
            // single-flight and context guards. Not after a failure: a
            // timed-out DPNS write may still land, and judging its marker now
            // could drop a request that is about to be indexed.
            // Only after a contested request: a plain name or a purchase has
            // nothing to resolve, and the check would otherwise fall through
            // to a Platform-wide contest recovery query.
            if case .completed = newPhase, let username = currentUsername,
               DWContestedNameStatusService.isContestedLabel(username) {
                Task { @MainActor [weak self] in self?.checkPendingContestResolution() }
            }
        default:
            break
        }

        // The bridge observes this @Published surface and posts the
        // Obj-C notification; the coordinator stays Combine-only so
        // there's a single owner of NotificationCenter side-effects.
    }

    private func startAssetLockPolling(walletId: Data, modelContainer: ModelContainer) {
        assetLockPollingTask?.cancel()
        assetLockPollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.assetLockPollInterval * 1_000_000_000))
                guard !Task.isCancelled else { return }
                await self?.pollAssetLockStatus(walletId: walletId, modelContainer: modelContainer)
            }
        }
    }

    private func pollAssetLockStatus(walletId: Data, modelContainer: ModelContainer) async {
        // Only poll while the registration is in-flight; outside of
        // that, the published value should sit at 0 / last terminal.
        guard case .inFlight = phase else { return }

        let context = modelContainer.mainContext
        let pinnedIndex = Int32(Self.pinnedIdentityIndex)
        var descriptor = FetchDescriptor<PersistentAssetLock>(
            predicate: #Predicate { row in
                row.walletId == walletId && row.identityIndexRaw == pinnedIndex
            }
        )
        descriptor.fetchLimit = 1
        do {
            let rows = try context.fetch(descriptor)
            guard let row = rows.first else { return }
            if assetLockStatus != row.statusRaw {
                assetLockStatus = row.statusRaw
                Self.logger.info("🪪 IDENT-COORD :: assetLockStatus → \(row.statusRaw, privacy: .public)")
            }
        } catch {
            Self.logger.warning("🪪 IDENT-COORD :: asset-lock poll failed: \(error)")
        }
    }

    private(set) var completedRegistrationContextMessage: String?

    private func resetState() {
        completedRegistrationContextMessage = nil
        phaseSubscription?.cancel()
        phaseSubscription = nil
        assetLockPollingTask?.cancel()
        assetLockPollingTask = nil
        controller?.resetToIdle()
        controller = nil
        phase = .idle
        assetLockStatus = 0
        failedAtPhase = nil
        lastError = nil
        unfinishedLocksRefusal = nil
        currentUsername = nil
        registrationWalletId = nil
        registrationNetwork = nil
        resumedIdentityId = nil
        isRegisteringUsername = false
        isFundingExistingIdentity = false
        currentFundingSource = .core
        registeredTemporaryUsername = nil
        temporaryUsernameError = nil
    }

    /// Look up the persisted identity at `pinnedIdentityIndex` for
    /// the given wallet. Returns the 32-byte identifier if found, or
    /// `nil` if no prior attempt completed IdentityCreate.
    ///
    /// Used by `startCreateUsername` to skip the IdentityCreate step
    /// when a previous attempt landed the identity but failed before
    /// DPNS register completed. Re-running IdentityCreate in that
    /// state would always fail with a unique-key collision (the
    /// DIP-9 derived authentication keys are deterministic per
    /// identity index), so detection + resume is the only way to
    /// recover without bumping the index.
    private func lookupExistingIdentityId(
        walletId: Data,
        modelContainer: ModelContainer
    ) -> Identifier? {
        let context = modelContainer.mainContext
        var descriptor = FetchDescriptor<PersistentWallet>(
            predicate: #Predicate { $0.walletId == walletId })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first?.identities
            .first(where: { $0.identityIndex == Self.pinnedIdentityIndex })?.identityId
    }

    /// The paid registration lock an attempt finishes: the one the user chose
    /// (`resumingLock`), else the wallet's own lookup.
    static func registrationRecoveryLock(
        resuming outPoint: AssetLockBuiltOutPoint?, lookup: () -> RegistrationRecoveryLock?
    ) -> RegistrationRecoveryLock? {
        outPoint.map(RegistrationRecoveryLock.init(resuming:)) ?? lookup()
    }

    /// Whether a top-up of `identityId` from the shielded pool was sent and
    /// its result is not known yet: the SDK keeps its activity row pending
    /// until a shielded sync finds it executed or can rule it out. A store
    /// that cannot be read rules nothing out.
    static func hasPendingShieldedTopUp(walletId: Data, identityId: Data, context: ModelContext) -> Bool {
        let pending = ShieldedActivityItem.Status.pending.rawValue
        let descriptor = FetchDescriptor<PersistentShieldedActivity>(
            predicate: #Predicate { $0.walletId == walletId && $0.status == pending })
        guard let rows = try? context.fetch(descriptor) else { return true }
        return rows.contains {
            $0.kindTag == ShieldedActivityItem.Kind.identityTopUp.rawValue && $0.identityId == identityId
        }
    }

    /// Oldest unfinished IdentityRegistration lock for the pinned slot
    /// (`IdentityRegistrationLocks.unfinished`); nil also when the store
    /// cannot be read.
    ///
    /// A lock at 5 (RecoveredFromChain) with no identity is a genuinely
    /// incomplete registration — a stranded broadcast whose block
    /// chain-locked after an app kill, or a restored wallet whose
    /// registration never finished — and the SDK resume path explicitly
    /// supports consuming it (Platform rejects an already-spent outpoint
    /// with a typed error). Restored wallets whose registration DID complete
    /// never resume from this lock: `hasPendingRegistrationRecovery` checks
    /// the identity row first, and the start flow probes the local row and
    /// then the Platform slot (reconciling this lock to Consumed) before any
    /// resume.
    private func lookupRegistrationRecoveryLock(
        walletId: Data,
        modelContainer: ModelContainer
    ) -> RegistrationRecoveryLock? {
        guard let row = try? IdentityRegistrationLocks.unfinished(
            walletId: walletId, identityIndex: Self.pinnedIdentityIndex, in: modelContainer.mainContext)
        else {
            return nil
        }
        return RegistrationRecoveryLock(
            outPointHex: row.outPointHex,
            statusRaw: row.statusRaw)
    }

    /// If Platform already contains the identity derived from this
    /// outpoint, reconcile the stale local lock row to Consumed. This is
    /// the process-death window where Platform accepted IdentityCreate
    /// but the SDK did not get to flush its final cleanup callback.
    private func reconcileConsumedRecoveryLock(
        _ recoveryLock: RegistrationRecoveryLock?,
        identityId: Identifier,
        walletId: Data,
        modelContainer: ModelContainer
    ) {
        guard let recoveryLock,
              let outPoint = Self.parseOutPointHex(recoveryLock.outPointHex),
              Self.identityIdentifier(
                txidWire: outPoint.txidWire,
                vout: outPoint.vout) == identityId
        else {
            return
        }

        let context = modelContainer.mainContext
        let outPointHex = recoveryLock.outPointHex
        var descriptor = FetchDescriptor<PersistentAssetLock>(
            predicate: #Predicate { row in
                row.walletId == walletId && row.outPointHex == outPointHex
            })
        descriptor.fetchLimit = 1
        guard let row = try? context.fetch(descriptor).first else { return }
        row.statusRaw = 4
        row.updatedAt = Date()
        do {
            try context.save()
            assetLockStatus = 4
            Self.logger.info("🪪 IDENT-COORD :: recovery — reconciled accepted asset lock to Consumed")
        } catch {
            // Identity + DPNS recovery can still complete. Leaving the row
            // pending is recoverable and safer than turning this local
            // bookkeeping failure into another registration failure.
            Self.logger.warning("🪪 IDENT-COORD :: recovery — failed to reconcile asset lock: \(error)")
        }
    }

    /// Decode SwiftData's display-order `<txid>:<vout>` representation
    /// back to the raw wire-order outpoint expected by the SDK.
    nonisolated static func parseOutPointHex(
        _ value: String
    ) -> (txidWire: Data, vout: UInt32)? {
        let parts = value.split(
            separator: ":",
            maxSplits: 1,
            omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[0].count == 64,
              let vout = UInt32(parts[1])
        else {
            return nil
        }

        var displayTxid = Data(capacity: 32)
        var index = parts[0].startIndex
        for _ in 0..<32 {
            let end = parts[0].index(index, offsetBy: 2)
            guard let byte = UInt8(parts[0][index..<end], radix: 16) else {
                return nil
            }
            displayTxid.append(byte)
            index = end
        }
        return (Data(displayTxid.reversed()), vout)
    }

    /// DIP-27 identity id for an asset-lock outpoint:
    /// double-SHA256(txid_wire || vout_little_endian).
    nonisolated static func identityIdentifier(
        txidWire: Data,
        vout: UInt32
    ) -> Identifier? {
        guard txidWire.count == 32 else { return nil }
        var outPoint = txidWire
        var littleEndianVout = vout.littleEndian
        withUnsafeBytes(of: &littleEndianVout) {
            outPoint.append(contentsOf: $0)
        }
        let first = Data(SHA256.hash(data: outPoint))
        return Data(SHA256.hash(data: first))
    }

    /// Whether Platform refused an address-funded registration because the
    /// funding addresses hold too little together: the consensus code when
    /// the error carries one. One address holding less than the amount drawn
    /// from it is a different refusal, and the wallet's total does not
    /// describe it.
    ///
    /// TODO(platform-error-codes): the wallet layer reports this
    /// registration's failure as text with no consensus code, so the DPP
    /// type name and its message are matched as well.
    nonisolated static func isPlatformAddressInsufficientFunds(
        _ error: Error
    ) -> Bool {
        // A consensus code decides alone: the text is read only for an
        // error that carries none.
        if let refusal = PlatformRefusal.of(error) { return refusal == .combinedAddressBalanceTooLow }
        // An unconfirmed registration may have landed: its text names no
        // shortfall.
        guard PlatformRefusal.textMayNameRefusal(error) else { return false }
        let message = error.localizedDescription
        return message.localizedCaseInsensitiveContains(
            "AddressesNotEnoughFundsError")
            || message.localizedCaseInsensitiveContains(
                "Insufficient combined address balances")
    }

    /// What an address-funded registration that failed with `error` reports:
    /// `insufficientPlatformCredits` when Platform refused the addresses as
    /// holding too little, or when the SDK refused before sending and
    /// `candidates`, the addresses as the wallet last synced them, cannot pay
    /// for `fundingDuffs` and the fee either. Any other error is returned as it
    /// is.
    static func addressFundedCreateFailure(
        _ error: Error,
        candidates: [PlatformPaymentIdentityFundingPolicy.Candidate],
        totalCredits: UInt64,
        fundingDuffs: UInt64,
        feeReserveCredits: UInt64
    ) -> Error {
        typealias Policy = PlatformPaymentIdentityFundingPolicy
        if isPlatformAddressInsufficientFunds(error) {
            return CoordinatorError.insufficientPlatformCredits(
                required: Policy.requiredAvailableCredits(
                    fundingDuffs: fundingDuffs, feeReserveCredits: feeReserveCredits),
                available: totalCredits)
        }
        return insufficientCredits(for: Policy.shortfall(
            behind: error, candidates: candidates,
            targetCredits: fundingDuffs * Policy.creditsPerDuff, feeReserveCredits: feeReserveCredits))
    }

    /// What an existing identity's top-up from the Platform balance that
    /// failed with `error` reports: `insufficientPlatformCredits` when the SDK
    /// refused it before sending and `candidates` cannot pay for it either,
    /// any other error as it is.
    static func addressFundedTopUpFailure(
        _ error: Error,
        candidates: [PlatformPaymentIdentityFundingPolicy.Candidate],
        targetCredits: UInt64
    ) -> Error {
        insufficientCredits(for: PlatformPaymentIdentityFundingPolicy.shortfall(
            behind: error, candidates: candidates, targetCredits: targetCredits))
    }

    private static func insufficientCredits(for error: Error) -> Error {
        guard case PlatformPaymentIdentityFundingPolicy.PlanningError.insufficient(let required, let available) = error
        else { return error }
        return CoordinatorError.insufficientPlatformCredits(required: required, available: available)
    }

    /// The Platform payment account a registration or a top-up spends from:
    /// the one holding the most credits, as for a transfer.
    private static var platformFundingAccountIndex: UInt32 {
        PlatformAddressSyncCoordinator.shared.fundingAccountIndex ?? defaultAccountIndex
    }

    /// Shielded (Type-20) funding path: spend a fixed exit denomination
    /// from the wallet's Orchard pool into a brand-new identity via
    /// `shieldedIdentityCreateFromPool`.
    ///
    /// Pre-flighted against `ShieldedIdentityFundingReadiness` so the
    /// three gates (funding, maturity, pool size) fail with typed,
    /// user-explainable errors BEFORE the ~30 s Halo 2 proof starts.
    /// Drive re-enforces the pool minimum server-side, so an unknown
    /// pool count doesn't block here — the FFI error is the backstop.
    ///
    /// The denomination is the smallest current consensus exit covering
    /// the name's cost: 0.03 DASH standard, 0.25 DASH for contested names.
    /// The metered fee is
    /// taken FROM the denomination, so the new identity starts at
    /// denomination − fee and no extra headroom is required.
    ///
    /// `ShieldedIdentityCreateUnconfirmedError` (broadcast accepted but
    /// result unconfirmed) maps to `.shieldedCreateUnconfirmed` — NOT
    /// retryable immediately; if the create actually landed, the SDK's
    /// pending-spend redrive persists the identity row on a later sync
    /// and the next attempt resumes past IdentityCreate via
    /// `lookupExistingIdentityId`.
    private func createIdentityFromShieldedPool(
        _ context: IdentityCreationContext,
        proofTiming: ShieldedProofTiming
    ) async throws -> Identifier {
        let username = context.username
        let walletId = context.wallet.walletId
        let network = context.network
        let modelContainer = context.modelContainer
        let pubkeys = context.pubkeys
        let signer = context.signer
        guard let manager = SwiftDashSDKHost.shared.manager else {
            throw CoordinatorError.noSDK
        }

        let contested = DWContestedNameStatusService.isContestedLabel(username)
        let denomination = ShieldedIdentityFundingReadiness.requiredCredits(forContestedName: contested)

        guard let readiness = ShieldedIdentityFundingReadiness.shared
            .evaluate(requiredCredits: denomination) else {
            throw CoordinatorError.noWallet
        }
        switch readiness.state {
        case .needsFunding:
            throw CoordinatorError.insufficientShieldedBalance(
                requiredCredits: denomination,
                availableCredits: readiness.unspentCredits)
        case .maturing(let readyAt):
            throw CoordinatorError.shieldedBalanceImmature(readyAt: readyAt)
        case .poolTooSmall(let current):
            throw CoordinatorError.shieldedPoolTooSmall(currentNotes: current)
        case .ready:
            break
        }

        // REQUIRED Type-20 fallback: if identity creation fails a
        // stateful check, the spend still finalizes and the value lands
        // at this address (bound into the transition sighash). From
        // protocol 16 the network takes a post-quantum one only.
        let fallbackAddressBytes = try shieldedFallbackAddress(
            walletId: walletId,
            context: modelContainer.mainContext)
        // The fallback address's balance just before the Type-20 call; the returned funds are the
        // rise above it.
        let snapshotCredits = await syncedFallbackBalance(
            of: fallbackAddressBytes, walletId: walletId, modelContainer: modelContainer, manager: manager)
        let chargedRecord = ShieldedChargedFailureStore.Record.charged(
            username: username, isContested: contested, denominationCredits: denomination,
            fallbackAddress: fallbackAddressBytes, snapshotCredits: snapshotCredits)

        Self.logger.info("🪪 IDENT-COORD :: shielded create denomination=\(denomination, privacy: .private) contested=\(contested, privacy: .public)")
        do {
            let identityId = try await proofTiming.measure {
                self.clearShieldedChargedFailureRecord(walletId: walletId, network: network)
                return try await manager.shieldedIdentityCreateFromPool(
                    walletId: walletId,
                    // Per-operation Orchard spend authority (seedless
                    // shielded bind) — same pattern as the app's other
                    // shielded spends in `ShieldedTransferCoordinator`.
                    resolver: MnemonicResolver(),
                    account: 0,
                    identityIndex: Self.pinnedIdentityIndex,
                    identityPubkeys: pubkeys,
                    denomination: denomination,
                    sendToAddressOnCreationFailure: fallbackAddressBytes,
                    identitySigner: signer)
            }
            PlatformAddressSyncCoordinator.shared
                .refreshShieldedBalanceAfterSpend(using: manager)
            return identityId
        } catch let unconfirmed as ShieldedIdentityCreateUnconfirmedError {
            Self.logger.error("🪪 IDENT-COORD :: shielded create unconfirmed id=\(unconfirmed.identityId.map { String(format: "%02x", $0) }.joined().prefix(8), privacy: .public)…")
            PlatformAddressSyncCoordinator.shared
                .refreshShieldedBalanceAfterSpend(using: manager)
            throw shieldedCreateFailureError(
                unconfirmed, chargedRecord: chargedRecord, walletId: walletId, network: network)
        } catch {
            // Every outcome of the create refreshes the Shielded balance: a charged failure has
            // spent the notes, and a refusal before sending has released them.
            PlatformAddressSyncCoordinator.shared
                .refreshShieldedBalanceAfterSpend(using: manager)
            throw shieldedCreateFailureError(
                error, chargedRecord: chargedRecord, walletId: walletId, network: network)
        }
    }

    /// The error a failed Type-20 create throws. A charged failure first saves
    /// `chargedRecord` for `walletId` on `network`, the network the attempt ran
    /// on. A create the SDK reports unconfirmed saves nothing and throws
    /// `.shieldedCreateUnconfirmed`, as does any other create that may have been
    /// sent, except an unconfirmed write that keeps its own handling
    /// (`preservingUnconfirmedOutcome`), which is rethrown as it is.
    func shieldedCreateFailureError(
        _ error: Error,
        chargedRecord: @autoclosure () -> ShieldedChargedFailureStore.Record,
        walletId: Data,
        network: Network
    ) -> Error {
        let kind = ShieldedCreateFailureKind.classify(error)
        Self.logger.error("🪪 IDENT-COORD :: shielded create failed kind=\(kind, privacy: .public) error=\(error)")
        let networkRawValue = WalletEnvironment.networkKind(for: network).rawValue
        if error is ShieldedIdentityCreateUnconfirmedError {
            // Nothing is known about the money, so no record: the SDK reports a proven
            // charged failure only from the create call itself.
            return CoordinatorError.shieldedCreateUnconfirmed
        }
        guard let mapped = Self.shieldedCreateFailure(error) else {
            return Self.preservingUnconfirmedOutcome(error) is CoordinatorError
                ? error : CoordinatorError.shieldedCreateUnconfirmed
        }
        if case .charged = kind {
            collaborators.shieldedFailureStore.save(
                chargedRecord(), networkRawValue: networkRawValue, walletIdHex: walletId.hexEncodedString())
        }
        return mapped
    }

    /// The coordinator error for a failed Type-20 create, or nil for an unknown
    /// outcome, which keeps the `.shieldedCreateUnconfirmed` handling.
    nonisolated static func shieldedCreateFailure(_ error: Error) -> CoordinatorError? {
        switch ShieldedCreateFailureKind.classify(error) {
        case .unknownOutcome: return nil
        case .charged: return .shieldedRegistrationCharged
        case .notClassified: return .shieldedRegistrationNotClassified
        }
    }

    /// The error a contest fund lookup fails the attempt with.
    nonisolated static func contestFundFailure(_ error: Error) -> Error {
        guard error is ContestedUsernameFee.UnresolvedProtocolVersion else { return error }
        return CoordinatorError.contestFundUnavailable
    }

    /// Drops the charged-failure record of the wallet and network the attempt
    /// captured: a registration is about to pay there. Called right before each
    /// paid call (identity create, top-up, name registration or purchase), after
    /// the PIN, the wallet and network check and every pre-flight that can still
    /// refuse the attempt, so a cancelled prompt or a refusal keeps the
    /// explanation. Never the selected wallet: it can change while the attempt waits.
    private func clearShieldedChargedFailureRecord(walletId: Data, network: Network) {
        collaborators.shieldedFailureStore.clear(walletId: walletId, network: network)
    }

    /// A charged-failure record with the wallet and network it belongs to.
    struct ScopedChargedFailureRecord {
        let record: ShieldedChargedFailureStore.Record
        let networkRawValue: Int
        let walletIdHex: String?
    }

    /// The charged-failure record of the wallet and network the attempt captured.
    func shieldedChargedFailureRecord(walletId: Data, network: Network) -> ScopedChargedFailureRecord? {
        let networkRawValue = WalletEnvironment.networkKind(for: network).rawValue
        let walletIdHex = walletId.hexEncodedString()
        return collaborators.shieldedFailureStore
            .record(networkRawValue: networkRawValue, walletIdHex: walletIdHex)
            .map {
                ScopedChargedFailureRecord(
                    record: $0, networkRawValue: networkRawValue, walletIdHex: walletIdHex)
            }
    }

    /// Puts back the record cleared before a paid call that the SDK refused
    /// before sending anything: nothing was paid, so the earlier failure still
    /// needs its explanation. Any other error leaves it cleared.
    func restoreShieldedChargedFailureRecord(_ cleared: ScopedChargedFailureRecord?, after error: Error) {
        let sentNothing: Bool
        switch error {
        case ShieldedTransferCoordinator.CoordinatorError.shieldedFeeChanged,
             ShieldedTransferCoordinator.CoordinatorError.shieldedPlanChanged:
            sentNothing = true
        default:
            sentNothing = (error as? PlatformWalletError)?.payment?.delivery == .notSent
        }
        guard let cleared, sentNothing else { return }
        collaborators.shieldedFailureStore.save(
            cleared.record, networkRawValue: cleared.networkRawValue, walletIdHex: cleared.walletIdHex)
    }

    /// The fallback address's balance as Platform reports it now: a Platform address sync, then a
    /// read of the saved rows through a context of its own, so neither a stale cached balance nor
    /// an unmerged main context is the baseline. nil when the sync fails: no returned amount is
    /// then ever stated for this attempt.
    private func syncedFallbackBalance(
        of fallbackAddress: Data,
        walletId: Data,
        modelContainer: ModelContainer,
        manager: PlatformWalletManager
    ) async -> UInt64? {
        do {
            try await manager.syncPlatformAddressNow()
        } catch {
            Self.logger.warning("🪪 IDENT-COORD :: Platform address sync before the shielded create failed: \(error)")
            return nil
        }
        return Self.savedBalance(
            ofAddress: fallbackAddress, walletId: walletId, context: ModelContext(modelContainer))
    }

    /// The saved balance of one of the wallet's own Platform addresses, given
    /// by its storage bytes. nil when the wallet has no such row, or when no
    /// proof has spoken for a post-quantum one yet: not known, not zero.
    static func savedBalance(ofAddress storageBytes: Data, walletId: Data, context: ModelContext) -> UInt64? {
        guard let type = storageBytes.first else { return nil }
        let hash = Data(storageBytes.dropFirst())
        if type == PlatformPaymentIdentityFundingPolicy.Candidate.postQuantumAddressType {
            let rows = try? context.fetch(FetchDescriptor<PersistentPlatformP2pqkhAddress>(
                predicate: #Predicate { $0.walletId == walletId && $0.addressHash == hash }))
            return rows?.first?.balance
        }
        let accounts = try? context.fetch(FetchDescriptor<PersistentAccount>(
            predicate: #Predicate { $0.accountType == 14 && $0.wallet.walletId == walletId }))
        return accounts?
            .flatMap { $0.platformAddresses }
            .first { $0.addressType == type && $0.addressHash == hash }?.balance
    }

    /// The storage bytes of the Type-20 creation-failure fallback: from
    /// protocol 16 the wallet's next post-quantum receiving address, below it
    /// the lowest-indexed classical address. Throws before anything is sent
    /// when the wallet has no address of the type yet, or while the network's
    /// version, and so the type, is not known.
    private func shieldedFallbackAddress(walletId: Data, context: ModelContext) throws -> Data {
        let coordinator = PlatformAddressSyncCoordinator.shared
        let version = coordinator.verifiedProtocolVersion
        return try Self.shieldedFallbackAddress(
            type: PlatformRecipientPolicy.ownFundingType(verifiedVersion: version).get(),
            classical: shieldedFallbackAddressRow(walletId: walletId, context: context)
                .map { Data([$0.addressType]) + $0.addressHash },
            postQuantum: try? coordinator.ownFundingAddress(verifiedVersion: version).storageBytes)
    }

    /// The fallback of `type`; `postQuantum` is read only for that type.
    nonisolated static func shieldedFallbackAddress(
        type: PlatformRecipientPolicy.OwnAddressType,
        classical: Data?,
        postQuantum: @autoclosure () -> Data?
    ) throws -> Data {
        let address: Data?
        switch type {
        case .classical: address = classical
        case .postQuantum: address = postQuantum()
        }
        guard let address else { throw CoordinatorError.noShieldedFallbackAddress }
        return address
    }

    /// Lowest-indexed classical Platform Payment address row, the fallback
    /// below protocol 16. Deterministic — the same wallet always produces the
    /// same fallback. nil when no Platform address row exists yet
    /// (pre-first-platform-sync).
    private func shieldedFallbackAddressRow(
        walletId: Data,
        context: ModelContext
    ) -> PersistentPlatformAddress? {
        let accountDescriptor = FetchDescriptor<PersistentAccount>(
            predicate: #Predicate { account in
                account.accountType == 14
                    && account.wallet.walletId == walletId
            }
        )
        guard let accounts = try? context.fetch(accountDescriptor) else {
            return nil
        }
        return accounts
            .flatMap({ $0.platformAddresses })
            .min(by: { $0.addressIndex < $1.addressIndex })
    }
}
