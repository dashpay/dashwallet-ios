//  
//  Created by Andrei Ashikhmin
//  Copyright © 2024 Dash Core Group. All rights reserved.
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
import SwiftDashSDK

private let logger = AppLogger(category: "create-username-view-model")

struct CreateUsernameUIState {
    var lengthRule: UsernameValidationRuleResult
    var allowedCharactersRule: UsernameValidationRuleResult
    var costRule: UsernameValidationRuleResult
    var usernameBlockedRule: UsernameValidationRuleResult
    var requiredDash: UInt64
    var canContinue: Bool
    
    init(lengthRule: UsernameValidationRuleResult, allowedCharactersRule: UsernameValidationRuleResult, costRule: UsernameValidationRuleResult, usernameBlockedRule: UsernameValidationRuleResult, requiredDash: UInt64, canContinue: Bool) {
        self.lengthRule = lengthRule
        self.allowedCharactersRule = allowedCharactersRule
        self.costRule = costRule
        self.usernameBlockedRule = usernameBlockedRule
        self.requiredDash = requiredDash
        self.canContinue = canContinue
    }
    
    init() {
        self.lengthRule = .empty
        self.allowedCharactersRule = .empty
        self.costRule = .hidden
        self.usernameBlockedRule = .hidden
        self.requiredDash = DWDP_MIN_BALANCE_TO_CREATE_USERNAME
        self.canContinue = false
    }
}

@MainActor
class CreateUsernameViewModel: ObservableObject {
    private var cancellableBag = Set<AnyCancellable>()
    private let prefs = UsernamePrefs.shared
    /// Stateless facade, instantiated per view model by design (see its
    /// type doc). Used here for `contestPrecheck` — the one vote-state
    /// query that distinguishes a locked name from one mid-vote.
    private let marketplaceService = UsernameMarketplaceService()
    private let illegalChars = TemporaryUsernameFieldModel.illegalCharacters
    /// The normalized label the running registration was submitted under.
    /// Read by the form for its handoff so both name the same attempt.
    private(set) var submittedRegistrationUsername: String?
    private var didNotifyRegistrationStarted = false
    private var onRegistrationStarted: (@MainActor () -> Void)?
    /// In-flight DPNS availability check. Cancelled and replaced when
    /// the typed label changes, so only the newest input hits the network.
    private var availabilityCheckTask: Task<Void, Never>?
    /// The trimmed label the current availability-check state belongs to,
    /// whether still in flight or already answered. Revalidations for the
    /// SAME label — balance and readiness publishes fire constantly while
    /// syncing — reuse the existing answer instead of hitting DAPI again.
    /// Cleared on screen appear (`refreshRegistrationRecoveryState`) so
    /// every visit re-verifies once.
    private var availabilityCheckLabel: String?
    /// Wallet-backed inputs used by the synchronous, per-keystroke validator.
    /// SwiftData can block on the background sync writer's WAL lock, so these
    /// snapshots are refreshed by wallet events instead of while typing.
    private var platformFundingCandidates: [PlatformPaymentIdentityFundingPolicy.Candidate] = []
    private var contestedShieldedReadiness: ShieldedIdentityFundingReadiness.Snapshot?
    /// What Core or Platform would pay for the typed name, as the last
    /// validation judged it. Not `uiState.requiredDash`: that is the active
    /// source's figure, and Shielded's fixed denomination can be higher than
    /// what the transparent sources are charged.
    private var transparentRequiredDuffs = UInt64(DWDP_MIN_BALANCE_TO_CREATE_USERNAME)
    /// One-shot revalidation alarm for a `.maturing` shielded snapshot.
    /// The shared readiness service arms its own flip timer only for
    /// the STANDARD denomination; a contested name's (0.25 DASH) ready
    /// moment can be later, so the form re-validates itself at the
    /// snapshot's own `readyAt`. Re-armed on every validation.
    private var shieldedMaturityRevalidationTask: Task<Void, Never>?
    /// One-shot re-check at the active contest's next boundary — the
    /// join-window close, then the vote end. The per-label answer cache
    /// deliberately keeps the verdict stable while the user sits on the
    /// screen; these two moments are exactly when it goes stale, so the
    /// form re-queries then instead of letting a submit fail at broadcast.
    private var contestBoundaryRevalidationTask: Task<Void, Never>?
    /// Mirrors the legacy `VALIDATION_DEBOUNCE_DELAY`
    /// (DWCheckExistenceUsernameValidationRule.m).
    private static let availabilityDebounceNanos: UInt64 = 400_000_000
    static let shared = CreateUsernameViewModel()
    
    var shouldRequestPayment: Bool {
        get { !prefs.alreadyPaid }
        set { prefs.alreadyPaid = !newValue }
    }
    
    @Published var uiState = CreateUsernameUIState()
    @Published var username: String = ""
    @Published private(set) var hasMinimumRequiredBalance = false
    @Published private(set) var hasRecommendedBalance = false
    /// What a contested name costs on the running network — mirrored from
    /// `ContestedUsernameFee` so the screens observing this model follow it.
    @Published private(set) var contestedFee = ContestedUsernameFee.Amounts.legacy
    @Published private(set) var balance: String = ""

    /// `true` when the trimmed input is a contested-eligible DPNS
    /// label (≤19 chars + only `[a-zA-Z0-9-]`) AND otherwise passes
    /// the local validators (length + chars + hyphen-placement).
    /// Drives the orange warning box and the Continue-button
    /// confirmation alert in `CreateUsernameView`. Computed
    /// client-side via the SDK's deterministic FFI helper
    /// `dash_sdk_dpns_is_contested_username` — no network call.
    @Published private(set) var isContestedCandidate: Bool = false

    /// Input + validation state for the companion ("temporary")
    /// username collected by the contested-name confirmation sheet.
    /// Submitted through `submitUsernameRequest(temporaryUsername:)`
    /// when the user confirms with it.
    let temporaryField = TemporaryUsernameFieldModel(acceptsOwnedName: true)

    /// The typed label lost an earlier contest to a masternode LOCK, so nobody
    /// can register it. It still reports as available (no owner holds the
    /// domain document), which is why this needs its own flag: the rule row
    /// would otherwise say "Username taken", and the user would keep retrying
    /// a name that can only fail at broadcast.
    @Published private(set) var isLockedContestedName: Bool = false

    /// Contender count when the typed name is already in an ACTIVE masternode
    /// vote started by someone else. Like a LOCK, a mid-vote label still reads
    /// as available (no domain document exists until the vote resolves), but
    /// submitting it joins the running vote as a contender instead of starting
    /// a fresh one — the warning callout and the Continue confirmation switch
    /// their copy on this. nil when no such contest is known (fresh name, our
    /// own request, or the best-effort query failed).
    @Published private(set) var activeContestContenders: Int?

    /// Deadline of that active vote, when the current-contests listing
    /// reports one. Lets the warning callout say WHEN the vote ends —
    /// and switch to "has ended, finalizing" wording once the deadline
    /// passes — instead of an unverifiable "in progress" claim.
    @Published private(set) var activeContestEndsAt: Date?

    /// Sale price (CREDITS, exactly as listed — the purchase call must
    /// echo the listed price verbatim or the SDK refuses it as changed)
    /// when the typed name is TAKEN but its owner has listed it in the
    /// Username Marketplace. Turns the dead-end "Username taken" into a
    /// pointer to the listing — or a direct buy, below. nil when the
    /// name is not for sale or the best-effort lookup failed.
    @Published private(set) var takenNameSalePriceCredits: UInt64?

    /// App policy ceiling for buying a listed name straight from this
    /// form: at 10 DASH or more the purchase belongs in the Username
    /// Marketplace, where the full listing context (trade history,
    /// owner, fiat price) is visible before committing that much.
    static let directPurchaseMaxDuffs: UInt64 = 10 * 100_000_000

    /// Prevent another purchase on this form while its result is unknown.
    @Published private(set) var purchaseSubmissionUnconfirmed = false

    /// The typed name's listing can be bought right here: priced under
    /// the direct-purchase ceiling, with a wallet balance that covers
    /// the price plus the identity fee headroom. Not offered in
    /// invitation mode (the voucher funds a registration, not a trade)
    /// or while a registration recovery is pending.
    var canPurchaseListedNameDirectly: Bool {
        guard !purchaseSubmissionUnconfirmed, let credits = takenNameSalePriceCredits,
              !isInvitationMode,
              !hasPendingRegistrationRecovery else { return false }
        let priceDuffs = credits / 1_000
        guard priceDuffs < Self.directPurchaseMaxDuffs else { return false }
        return coreSpendableDuffs >= priceDuffs + DWDP_MIN_BALANCE_TO_CREATE_USERNAME
    }

    /// Listed at or above the direct-purchase ceiling — the form points
    /// at the marketplace instead of offering the buy.
    var listedNameExceedsDirectPurchaseLimit: Bool {
        guard let credits = takenNameSalePriceCredits else { return false }
        return credits / 1_000 >= Self.directPurchaseMaxDuffs
    }

    /// The active vote's deadline has passed — the poll is being
    /// finalized on-chain. "Join as a contender" would be a stale claim
    /// at that point, so the callout switches to "ended" wording.
    var activeContestHasEnded: Bool {
        guard let endsAt = activeContestEndsAt else { return false }
        return endsAt <= Date()
    }

    /// The vote is still running but its contender-join window
    /// (`contenderJoinDeadline` — poll end − 45 min testnet / − 1 week
    /// mainnet) has closed: the name can no longer be requested until
    /// the vote resolves. Always true once the vote itself has ended.
    /// Consulted at render time AND as the last-moment gate behind the
    /// contested confirmation sheet's submit actions.
    var activeContestJoinClosed: Bool {
        guard let endsAt = activeContestEndsAt else { return false }
        return UsernameMarketplaceService.contenderJoinDeadline(voteEnd: endsAt) <= Date()
    }

    /// Whether the orange contested callout applies to the current
    /// answer. A plainly TAKEN name (someone owns its document) will
    /// never go to a vote — "requires a masternode vote" next to
    /// "Username taken" (or a for-sale listing) would contradict it.
    /// Locked and mid-vote answers keep the callout: it carries their
    /// detail.
    var showContestedWarning: Bool {
        // A non-contested-only invitation says why instead (the tier note).
        guard isContestedCandidate, !isNonContestedInvitation else { return false }
        if uiState.usernameBlockedRule == .invalidCritical {
            return isLockedContestedName || activeContestContenders != nil
        }
        return true
    }

    /// Per-funding-source eligibility flags. `hasMinimumRequiredBalance`
    /// (above) is kept as the legacy OR-of-both flag for any existing
    /// consumer; these say which source can actually pay — the privacy page
    /// offers Platform only on the second one, and the form pins to the first
    /// viable source when no choice was carried in.
    @Published private(set) var hasMinimumRequiredCoreBalance = false
    @Published private(set) var hasMinimumRequiredPlatformBalance = false
    /// Formatted Platform Payment balance (in DASH, derived from the
    /// duff-equivalent of `SwiftDashSDKWalletState.platformPaymentCredits`).
    @Published private(set) var platformPaymentBalance: String = ""
    /// Mirrors `DWGlobalOptions.advancedModeEnabled`. Paying for a username
    /// from Platform credits is one of the surfaces the mode unlocks — it
    /// spends a balance that only advanced mode even shows — and it has to
    /// appear and disappear with the switch rather than on the next launch.
    @Published private(set) var isAdvancedMode = DWGlobalOptions.sharedInstance().advancedModeEnabled

    /// Whether the Join DashPay entry offers the Platform balance: it covers
    /// the minimum and advanced mode — the only place that balance is visible —
    /// is on. Asked by the Join DashPay sheet and the privacy page, the two
    /// screens that offer a source. The form itself keeps accepting Platform
    /// regardless, so a retry or recovery of a Platform-funded attempt can
    /// still finish from it.
    var canOfferPlatformFunding: Bool {
        isAdvancedMode && hasMinimumRequiredPlatformBalance
    }

    /// Covers `duffs` from Platform only where the entry offers Platform.
    private func offersPlatform(covering duffs: UInt64) -> Bool {
        isAdvancedMode && canFundFromPlatform(duffs)
    }

    // MARK: - Confirmed top-up ceiling

    /// The requested pass's figure as confirmed. Kept apart from the running
    /// total so the companion sheet's amount does not move when its own
    /// Confirm updates that total.
    private(set) var requestedTopUpCeilingDuffs: UInt64?
    /// The most the coordinator may move to top up the identity without a new
    /// confirmation: what the sheets showed, captured on Confirm, so a balance
    /// refresh before submit cannot raise it.
    private var confirmedTopUpCeilingDuffs: UInt64?

    /// Records what a confirmation sheet just showed: the requested pass
    /// starts the ceiling, the companion pass adds what it showed.
    func captureConfirmedTopUp(shownDuffs: UInt64, isCompanionPass: Bool) {
        if isCompanionPass {
            confirmedTopUpCeilingDuffs = (requestedTopUpCeilingDuffs ?? 0) + shownDuffs
        } else {
            requestedTopUpCeilingDuffs = shownDuffs
            confirmedTopUpCeilingDuffs = shownDuffs
        }
    }

    /// The ceiling for the submission about to go out; clears the capture.
    func takeConfirmedTopUpCeiling() -> UInt64? {
        defer { discardConfirmedTopUp() }
        return confirmedTopUpCeilingDuffs
    }

    func discardConfirmedTopUp() {
        requestedTopUpCeilingDuffs = nil
        confirmedTopUpCeilingDuffs = nil
    }

    /// Which balance the user chose on the Join DashPay sheet's privacy page.
    ///
    /// The create form used to ask the same question a second time, with its
    /// own picker. It no longer does, so the answer has to travel — and the
    /// route between the two screens runs through Home's shortcut dispatcher,
    /// which carries no payload.
    ///
    /// Type-level, not per-instance, because the two screens do not share an
    /// instance: the privacy page runs on `shared`, while `CreateUsernameView`
    /// makes its own so each presentation of the form starts clean. An
    /// instance property here was read back as nil every time, and the form
    /// silently funded from whatever source happened to be viable instead of
    /// the one that was picked. The choice belongs to the flow, not to either
    /// object. `@MainActor` on the class covers it.
    ///
    /// Being process-global, it is also scoped: it carries the wallet and
    /// network it was made on, so a form opened for another wallet ignores it,
    /// and the Join DashPay sheet discards it when it closes without handing
    /// off to the form (`discardChosenFundingSource()`). Otherwise a pick made
    /// in an abandoned sheet was adopted by the next form — a recovery
    /// included — as an explicit choice, and auto-pinning then left Shielded
    /// in place for a top-up Shielded cannot pay, with no picker to change it.
    private static var chosenFundingSource: PendingFundingChoice?

    private struct PendingFundingChoice {
        let source: DWIdentityFundingSource
        let walletId: Data?
        let network: SwiftDashSDK.Network?
    }

    /// Which source will actually pay, once the form has adopted the pick.
    ///
    /// The cost rule is judged against THIS and nothing else. It used to pass
    /// whenever *any* balance could cover the name, which was right while the
    /// form carried its own picker — the user could switch to whichever source
    /// was funded. With the source fixed a screen earlier that became a false
    /// green: a Platform balance short of a contested name's cost reported
    /// that cost as satisfied because Core happened to hold
    /// enough.
    ///
    /// `nil` before the form has appeared, when the OR-of-all-sources is still
    /// the honest answer — no source has been committed to yet.
    @Published private(set) var activeFundingSource: DWIdentityFundingSource?

    /// Records the privacy page's pick.
    func chooseFundingSource(_ source: DWIdentityFundingSource) {
        Self.chosenFundingSource = PendingFundingChoice(
            source: source,
            walletId: SwiftDashSDKHost.shared.wallet?.walletId,
            network: WalletEnvironment.network)
    }

    /// Drops a pick that will not reach the form: the Join DashPay sheet
    /// closed some other way than handing off to it, or the form is being
    /// opened by an entry that never passes the privacy page.
    static func discardChosenFundingSource() {
        chosenFundingSource = nil
    }

    /// Told by the form which source it settled on, on appear and whenever it
    /// changes. Re-runs validation, because the cost rule's verdict depends on
    /// it.
    func setActiveFundingSource(_ source: DWIdentityFundingSource) {
        // An invitation claim is paid by the invitation, whatever the form's
        // picker state says.
        guard !isInvitationMode, activeFundingSource != source else { return }
        activeFundingSource = source
        validateUsername(username: username)
    }

    /// Hands the pick to the form and forgets it. Consume-once on purpose: a
    /// later visit that never passes the privacy page — a recovery, an
    /// invitation claim — must not inherit a choice made for a previous
    /// attempt.
    ///
    /// A pick made on another wallet or network is not this form's to adopt:
    /// it is dropped, and the form pins a viable source itself.
    func consumeChosenFundingSource() -> DWIdentityFundingSource? {
        defer { Self.chosenFundingSource = nil }
        guard let pending = Self.chosenFundingSource else { return nil }
        guard let walletId = pending.walletId,
              walletId == SwiftDashSDKHost.shared.wallet?.walletId,
              let network = pending.network,
              network == WalletEnvironment.network else {
            return nil
        }
        return pending.source
    }

    /// Shielded-funding readiness for the CURRENT typed name (contested
    /// names need the 0.25 DASH exit denomination instead of 0.03).
    /// Recomputed by `validateUsername` and on every readiness publish.
    /// nil while the SDK host has no hydrated wallet.
    @Published private(set) var shieldedReadiness: ShieldedIdentityFundingReadiness.Snapshot? = nil

    /// Distinguishes a paid Core lock from an existing identity. Neither
    /// recovery path asks the user to fund a second identity.
    @Published private(set) var registrationRecovery: UsernameRegistrationRecovery = .none
    @Published private(set) var isIdentityLoading = true
    /// Persisted credit balance of the wallet's existing identity; nil when
    /// there is none, so a registration creates and funds a new one. An
    /// unknown balance reads as 0, which asks for the full requirement.
    /// Cached with the other persistence-backed state, off the typing path.
    private var existingIdentityCredits: UInt64?
    /// What the wallet has to send to top up the existing identity for the
    /// typed name (`DWIdentityRegistrationCoordinator.identityTopUpDuffs`), or
    /// nil when there is no existing identity to top up. The coordinator
    /// re-reads the live balance at submit; this is the persisted estimate.
    @Published private(set) var identityTopUpDuffs: UInt64?
    var hasPendingRegistrationRecovery: Bool { registrationRecovery.isPending }
    var isResumingUsername: Bool { registrationRecovery.identityId != nil }

    /// Fee-aware spendable Core balance (duffs) — the real ceiling for funding
    /// a registration: an ordinary L1 spend draws on confirmed UTXOs only and
    /// still needs room for the miner fee, so the displayed total overstates it.
    ///
    /// Cached, not recomputed per validation: the underlying reserve estimate
    /// walks the account's whole UTXO set over the FFI on the main actor, and
    /// validation runs on every (throttled) keystroke. Refreshed from the
    /// balance publisher instead, which is when the number can actually change.
    private var coreSpendableDuffs: UInt64 = 0

    /// Shielded funding is offerable right now: funded + matured + pool
    /// minimum cleared (or pool count unknown — Drive enforces the real
    /// rule at submit).
    ///
    /// Readiness describes the exit that creates a new identity. An existing
    /// one is topped up instead, from any notes that cover its shortfall.
    var hasReadyShieldedFunding: Bool {
        if let topUp = identityTopUpDuffsOrStandard, topUp > 0 {
            return Self.shieldedPays(
                identityTopUpDuffs: topUp, shieldedReady: false, topUpCapacity: shieldedTopUpCapacity)
        }
        return shieldedReadiness?.state == .ready
    }

    /// What one top-up from the shielded pool can add to an identity now, and
    /// what it lacks for more. Cached like `coreSpendableDuffs`: it reads the
    /// wallet's notes and prices them over the FFI. The exact check is the
    /// price at submission.
    @Published private(set) var shieldedTopUpCapacity = ShieldedSpendCapacity.none

    private func refreshShieldedTopUpCapacity() {
        let capacity = ShieldedTransferCoordinator.identityTopUpCapacity()
        if shieldedTopUpCapacity != capacity { shieldedTopUpCapacity = capacity }
    }

    /// `identityTopUpDuffs` for the judged name; before a name is judged
    /// (the Join DashPay sheet and the privacy page it opens), the top-up a
    /// standard name needs. nil when there is no existing identity.
    var identityTopUpDuffsOrStandard: UInt64? {
        identityTopUpDuffs ?? existingIdentityTopUpDuffs(isContested: false, nameCount: 1)
    }

    /// Whether Shielded, the chosen source, settles the typed name: it covers
    /// what an existing identity is short of (nothing, for one that holds
    /// enough), or it is ready to create a new one.
    nonisolated static func shieldedPays(
        identityTopUpDuffs: UInt64?, shieldedReady: Bool, topUpCapacity: ShieldedSpendCapacity
    ) -> Bool {
        guard identityTopUpDuffs != nil else { return shieldedReady }
        return shieldedTopUpShortfallDuffs(
            identityTopUpDuffs: identityTopUpDuffs, topUpCapacity: topUpCapacity) == nil
    }

    /// Why Shielded, the chosen source, cannot pay for the typed name yet,
    /// when the reason is its readiness rather than the price itself.
    enum ShieldedCostBlocker: Equatable {
        /// Enough is shielded; the covering notes are still resting.
        case resting(readyAt: Date)
        /// Not enough is shielded.
        case short(shortfallDuffs: UInt64)
        /// The shared pool is below the consensus minimum.
        case poolTooSmall(current: UInt64)
    }

    /// nil when Shielded is not the source or can pay. Readiness describes
    /// the exit that creates a new identity; the top-up of an existing one is
    /// judged by the amount alone.
    var shieldedCostBlocker: ShieldedCostBlocker? {
        Self.shieldedCostBlocker(
            source: activeFundingSource,
            identityTopUpDuffs: identityTopUpDuffs,
            topUpCapacity: shieldedTopUpCapacity,
            readiness: shieldedReadiness?.state)
    }

    /// What Shielded lacks for the top-up of an existing identity, the pool fee
    /// included; nil when it covers it, and for a new identity. The privacy
    /// page's figure too.
    var shieldedTopUpShortfallDuffs: UInt64? {
        Self.shieldedTopUpShortfallDuffs(
            identityTopUpDuffs: identityTopUpDuffsOrStandard, topUpCapacity: shieldedTopUpCapacity)
    }

    nonisolated static func shieldedTopUpShortfallDuffs(
        identityTopUpDuffs: UInt64?, topUpCapacity: ShieldedSpendCapacity
    ) -> UInt64? {
        guard let identityTopUpDuffs else { return nil }
        let (credits, overflow) = identityTopUpDuffs
            .multipliedReportingOverflow(by: ContestedUsernameFee.Amounts.creditsPerDuff)
        return topUpCapacity.missingCredits(toDeliver: overflow ? .max : credits)
            .map(PlatformWithdrawalAmountPolicy.minimumDuffs)
    }

    static func shieldedCostBlocker(
        source: DWIdentityFundingSource?,
        identityTopUpDuffs: UInt64?,
        topUpCapacity: ShieldedSpendCapacity,
        readiness: ShieldedIdentityFundingReadiness.State?
    ) -> ShieldedCostBlocker? {
        guard source == .shielded else { return nil }
        if identityTopUpDuffs != nil {
            return shieldedTopUpShortfallDuffs(
                identityTopUpDuffs: identityTopUpDuffs, topUpCapacity: topUpCapacity)
                .map { .short(shortfallDuffs: $0) }
        }
        guard let readiness else { return nil }
        return shieldedCostBlocker(for: readiness)
    }

    static func shieldedCostBlocker(
        for state: ShieldedIdentityFundingReadiness.State
    ) -> ShieldedCostBlocker? {
        switch state {
        case .ready:
            return nil
        case .maturing(let readyAt):
            return .resting(readyAt: readyAt)
        case .needsFunding(let shortfallCredits):
            return .short(shortfallDuffs: shieldedShortfallDuffs(shortfallCredits))
        case .poolTooSmall(let current):
            return .poolTooSmall(current: current)
        }
    }

    /// A Shielded shortfall in duffs, rounded up: shielding the stated
    /// amount must never leave the balance short of the denomination.
    nonisolated static func shieldedShortfallDuffs(_ shortfallCredits: UInt64) -> UInt64 {
        let perDuff = ContestedUsernameFee.Amounts.creditsPerDuff
        return (shortfallCredits + perDuff - 1) / perDuff
    }

    /// The cost row when nothing but the price stops the name: the price,
    /// stated as the least the source must hold.
    nonisolated static func minimumCostMessage(requiredDuffs: UInt64) -> String {
        String(localized: "You need at least \(requiredDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol) Dash to create this username",
            comment: "DashPay › Create username: requirement in the checklist under the username field. %@ = the username's price in Dash (e.g. 0.25).")
    }

    /// Why a private registration waits on the shared pool rather than on
    /// the user's own funds. One wording for every screen that says it.
    nonisolated static func shieldedPoolTooSmallMessage(current: UInt64) -> String {
        let count: (UInt64) -> String = { NumberFormatter.localizedString(from: NSNumber(value: $0), number: .decimal) }
        return String(localized: "The shared privacy pool holds \(count(current)) of the \(count(ShieldedIdentityFundingReadiness.minimumPoolNotes)) notes a private registration needs. That count comes from everyone's shielded activity, so it grows on its own — try again later.",
            comment: "DashPay › Create username, private payment: status. First %@ = notes in the pool now, second %@ = notes needed. Note = a unit of private funds.")
    }

    /// What a ready Shielded balance pays for, where it changes what the
    /// Join DashPay sheet says about the price.
    enum ShieldedOnlyFunding: Equatable {
        /// A standard name, not a contested one, and the Dash balance pays
        /// for no name. `matureDuffs`: the shielded balance that can be
        /// spent now.
        case standardOnly(matureDuffs: UInt64)
        /// Any name, contested included, whatever the Dash balance holds.
        case everyName
    }

    /// nil when Shielded is not ready to pay, the registration reuses an
    /// existing identity (only its shortfall is paid then), or Shielded
    /// pays for a standard name only while the Dash balance covers one too.
    var shieldedOnlyFunding: ShieldedOnlyFunding? {
        Self.shieldedOnlyFunding(
            reusesIdentity: existingIdentityCredits != nil,
            dashBalanceCovers: hasMinimumRequiredCoreBalance,
            shieldedReady: hasReadyShieldedFunding,
            matureCredits: shieldedReadiness?.matureCredits ?? 0)
    }

    static func shieldedOnlyFunding(
        reusesIdentity: Bool,
        dashBalanceCovers: Bool,
        shieldedReady: Bool,
        matureCredits: UInt64
    ) -> ShieldedOnlyFunding? {
        guard !reusesIdentity, shieldedReady else { return nil }
        if matureCredits >= ShieldedIdentityFundingReadiness.contestedDenominationCredits {
            return .everyName
        }
        guard !dashBalanceCovers else { return nil }
        return .standardOnly(matureDuffs: matureCredits / ContestedUsernameFee.Amounts.creditsPerDuff)
    }

    /// What the Join DashPay sheet says above its button.
    enum JoinBalanceNote: Equatable {
        /// No source covers a standard name: names the minimum.
        case minimum
        /// Only Shielded pays, and only for a standard name.
        case shielded(matureDuffs: UInt64)
        /// The Dash balance pays for a standard name, not for every name.
        case dashBalance
    }

    /// nil when nothing needs saying: some source covers every name.
    nonisolated static func joinBalanceNote(
        canProceed: Bool,
        transparentCoversEveryName: Bool,
        transparentPays: Bool = true,
        shieldedOnlyFunding: ShieldedOnlyFunding?
    ) -> JoinBalanceNote? {
        guard canProceed else { return .minimum }
        guard !transparentCoversEveryName else { return nil }
        switch shieldedOnlyFunding {
        case .everyName: return nil
        case .standardOnly(let matureDuffs): return .shielded(matureDuffs: matureDuffs)
        // Only Shielded covers an existing identity's top-up: naming the Dash
        // balance would point at one that cannot pay.
        case nil: return transparentPays ? .dashBalance : nil
        }
    }

    /// Reads again what the network makes a name and a new identity cost; the
    /// subscriptions re-run validation if either figure moved. Called when the
    /// form appears, since an earlier read may not have reached the network.
    func refreshNetworkCosts() {
        Task { await ContestedUsernameFee.shared.refresh() }
        Task { await NewIdentityFeeReserve.shared.refresh() }
    }

    /// What a new identity is funded with for one name from `source` (the
    /// form's when nil) — the figure the form's cost rule states. Also the
    /// ceiling for an identity the create path reuses instead of funding.
    func newIdentityFundingDuffs(isContested: Bool, source: DWIdentityFundingSource? = nil) -> UInt64 {
        contestedFee.newIdentityFundingDuffs(
            isContested: isContested,
            fromShielded: (source ?? activeFundingSource) == .shielded)
    }

    /// Non-nil when `source` would take more for the typed contested name's
    /// new identity than its confirmation showed. The sheet states the
    /// figure for the source the form held then; one settled afterwards must
    /// not exceed it — Shielded's denomination can.
    func fundingExceedingConfirmation(
        source: DWIdentityFundingSource, nameCount: UInt64
    ) -> (neededDuffs: UInt64, confirmedDuffs: UInt64)? {
        guard !isInvitationMode, registrationRecovery != .pendingCoreAssetLock,
              isContestedCandidate,
              existingIdentityTopUpDuffs(isContested: true, nameCount: nameCount) == nil,
              let confirmedDuffs = requestedTopUpCeilingDuffs else { return nil }
        let neededDuffs = newIdentityFundingDuffs(isContested: true, source: source)
        return neededDuffs > confirmedDuffs ? (neededDuffs, confirmedDuffs) : nil
    }

    /// What the chosen source has to cover for a name: the shortfall of an
    /// existing identity (the coordinator tops it up), or a new identity's full
    /// funding. Updates `identityTopUpDuffs` for the label being judged.
    /// `source` nil is the form's; Core and Platform are judged with
    /// `.core`, at their own figure rather than Shielded's denomination.
    private func requiredFundingDuffs(isContested: Bool, source: DWIdentityFundingSource? = nil) -> UInt64 {
        // One name: the companion is chosen only after this verdict, and the
        // confirmation sheet states what it adds.
        let topUp = existingIdentityTopUpDuffs(isContested: isContested, nameCount: 1)
        if identityTopUpDuffs != topUp {
            identityTopUpDuffs = topUp
        }
        if let topUp { return topUp }
        return newIdentityFundingDuffs(isContested: isContested, source: source)
    }

    /// Whether registering the typed name as `nameCount` names moves money
    /// from the funding source: a new identity is funded from it, and an
    /// existing one is topped up from it when its credits fall short.
    func registrationMovesFunds(nameCount: UInt64) -> Bool {
        existingIdentityTopUpDuffs(isContested: isContestedCandidate, nameCount: nameCount).map { $0 > 0 } ?? true
    }

    /// Whether `source` can pay for registering the typed name as `nameCount`
    /// names. For an existing identity the companion can add a top-up the
    /// form's one-name flags did not count; its shortfall is topped up from
    /// Core, Platform or Shielded. A new identity is
    /// funded with the same amount for one name or two, so the one-name
    /// flags decide there.
    func canPay(from source: DWIdentityFundingSource, nameCount: UInt64) -> Bool {
        guard let topUp = existingIdentityTopUpDuffs(isContested: isContestedCandidate, nameCount: nameCount) else {
            switch source {
            case .shielded: return hasReadyShieldedFunding
            case .platformPayment: return hasMinimumRequiredPlatformBalance
            case .core: return coreSpendableDuffs >= newIdentityFundingDuffs(isContested: isContestedCandidate, source: .core)
            case .invitation: return isInvitationMode
            @unknown default: return false
            }
        }
        guard topUp > 0 else { return true }
        switch source {
        // On the figure `refreshCoreSpendable()` re-derived for this submission.
        case .core: return coreSpendableDuffs >= topUp
        case .platformPayment: return canFundFromPlatform(topUp)
        case .shielded:
            return Self.shieldedPays(
                identityTopUpDuffs: topUp, shieldedReady: false, topUpCapacity: shieldedTopUpCapacity)
        case .invitation: return false
        @unknown default: return false
        }
    }

    /// Re-derives the Core spendable figure from the live UTXO set — the fee
    /// reserve moves with the UTXO count while the cached figure can lag.
    /// One FFI walk; called once per submission, before `canPay` judges Core.
    func refreshCoreSpendable() {
        coreSpendableDuffs = SwiftDashSDKWalletState.shared.feeAwareMaxSendable()
    }

    // MARK: - Top-up from Shielded

    /// The top-up of an existing identity from Shielded, priced for its
    /// confirmation. The coordinator spends no more than either figure.
    struct ShieldedTopUpPrice: Equatable {
        let duffs: UInt64
        let feeCredits: UInt64
        /// What leaves the Shielded balance, rounded up to a whole duff.
        let totalDuffs: UInt64

        init(_ quote: ShieldedSpendQuote) {
            duffs = quote.recipientCredits / PlatformPaymentIdentityFundingPolicy.creditsPerDuff
            feeCredits = quote.feeCredits
            totalDuffs = PlatformWithdrawalAmountPolicy.minimumDuffs(quote.plan.totalDebited)
        }
    }

    enum ShieldedTopUpPricing: Equatable {
        case priced(ShieldedTopUpPrice)
        /// It cannot be paid now; the text says why.
        case refused(String)
    }

    /// Prices a spend from the pool; a test replaces it.
    var makeShieldedQuote: @MainActor (UInt64) async throws -> ShieldedSpendQuote = {
        try await ShieldedSpendQuote.current(purpose: .identityTopUp, recipientCredits: $0)
    }

    /// Whether this submission tops the identity up from Shielded, which asks
    /// for the priced amount first.
    func needsShieldedTopUp(source: DWIdentityFundingSource, nameCount: UInt64) -> Bool {
        guard source == .shielded, !isInvitationMode, registrationRecovery != .pendingCoreAssetLock else { return false }
        return (existingIdentityTopUpDuffs(isContested: isContestedCandidate, nameCount: nameCount) ?? 0) > 0
    }

    func priceShieldedTopUp(nameCount: UInt64) async -> ShieldedTopUpPricing {
        let duffs = existingIdentityTopUpDuffs(isContested: isContestedCandidate, nameCount: nameCount) ?? 0
        do {
            return .priced(ShieldedTopUpPrice(
                try await makeShieldedQuote(duffs * PlatformPaymentIdentityFundingPolicy.creditsPerDuff)))
        } catch {
            return .refused(ShieldedSpendQuote.pricingFailureText(error, purpose: .identityTopUp))
        }
    }

    /// Whether this submission would top the identity up while an earlier
    /// top-up from Shielded has no known result. The coordinator refuses it
    /// after the PIN; asked here, it is refused before.
    func hasPendingShieldedTopUp(nameCount: UInt64) -> Bool {
        guard !isInvitationMode, registrationRecovery != .pendingCoreAssetLock,
              let needed = existingIdentityTopUpDuffs(isContested: isContestedCandidate, nameCount: nameCount),
              needed > 0,
              let wallet = SwiftDashSDKHost.shared.wallet,
              let container = SwiftDashSDKHost.shared.modelContainer,
              let identityId = DWCurrentUserIdentityInfo.shared.snapshotForReading.identityId
        else { return false }
        return DWIdentityRegistrationCoordinator.hasPendingShieldedTopUp(
            walletId: wallet.walletId, identityId: identityId, context: container.mainContext)
    }

    /// The first of `candidates` that can pay for `nameCount` names.
    func firstPayableSource(of candidates: [DWIdentityFundingSource], nameCount: UInt64) -> DWIdentityFundingSource? {
        var seen = Set<DWIdentityFundingSource>()
        return candidates.first { seen.insert($0).inserted && canPay(from: $0, nameCount: nameCount) }
    }

    /// Whether a registration of `nameCount` names must name its funding
    /// source and ask first. A form that did not pass the privacy page this
    /// visit (`sourcePickedByUser` false) — a retry from Home or More, a
    /// recovery — picked the source by itself, and the contested confirmations
    /// state amounts, not the balance they come from: a request that went out
    /// from Shielded must not quietly move to transparent Core on its retry.
    /// Asked only when money can leave that source; not for an invitation (the
    /// voucher pays) or a paid Core lock being resumed. A purchase never comes
    /// here: it always pays from the wallet's Core balance, which its own
    /// confirmation names as the wallet balance.
    func fundingSourceNeedsConfirmation(nameCount: UInt64, sourcePickedByUser: Bool) -> Bool {
        !sourcePickedByUser
            && !isInvitationMode
            && registrationRecovery != .pendingCoreAssetLock
            && registrationMovesFunds(nameCount: nameCount)
    }

    /// What the chosen source sends to top up the existing identity so it can
    /// register `nameCount` names (the coordinator's own formula, from the
    /// persisted balance), or nil when there is no existing identity to top
    /// up. The confirmation sheet shows this figure and the submission carries
    /// it as the ceiling the coordinator may spend without asking again.
    func existingIdentityTopUpDuffs(isContested: Bool, nameCount: UInt64) -> UInt64? {
        existingIdentityCredits.map { held in
            DWIdentityRegistrationCoordinator.identityTopUpDuffs(
                requiredCredits: DWIdentityRegistrationCoordinator.requiredRegistrationCredits(
                    isContested: isContested, nameCount: nameCount,
                    contestFundCredits: contestedFee.fundCredits),
                heldCredits: held)
        }
    }

    /// Non-nil puts the form in invitation-claim mode (DIP-13): the
    /// registration is funded by the voucher in this normalized link,
    /// so the balance-based cost rule and the funding-source picker do
    /// not apply, and submit routes through
    /// `DWIdentityRegistrationCoordinator.startClaimInvitation`.
    @Published private(set) var invitationURI: String? = nil
    /// The inviter's DPNS username (`du`) when the invitation carries
    /// one — drives the post-claim "send a contact request?" offer.
    @Published private(set) var invitationInviterUsername: String? = nil

    var isInvitationMode: Bool { invitationURI != nil }

    /// What the invitation funds, read before the form opened. nil outside
    /// invitation mode, or when the form was opened without a checked
    /// invitation.
    @Published private(set) var invitationAmountDuffs: UInt64? = nil

    /// Which usernames the invitation pays for: judged against the contested
    /// cost as it stands, so a protocol version read after the form opened
    /// moves it too. nil when the amount is unknown, which gates no name.
    var invitationTier: InvitationTier? {
        invitationAmountDuffs.map {
            InvitationValidationPolicy.tier(amountDuffs: $0, contestedDuffs: contestedFee.fundingDuffs)
        }
    }

    /// The stored invitation being claimed (scope + link), when the form was
    /// opened from the Home card.
    private var pendingInvitation: PendingInvitation?

    /// The invitation pays for non-contested names only, so a name that
    /// would go to a masternode vote cannot be submitted with it.
    var isNonContestedInvitation: Bool { invitationTier == .nonContested }

    /// Whether an invitation of this tier pays for `label`; always true
    /// without a non-contested-only invitation.
    nonisolated static func invitationPays(
        for label: String, tier: InvitationTier?,
        isContested: (String) -> Bool = { DWContestedNameStatusService.isContestedLabel($0) }
    ) -> Bool {
        tier != .nonContested || !isContested(label)
    }

    /// The non-contested requirement ("20–23 characters" OR "a digit 2–9")
    /// for a non-contested-only invitation; `.hidden` otherwise.
    @Published private(set) var nonContestedRule: UsernameValidationRuleResult = .hidden

    /// Enter invitation-claim mode with a normalized invitation URI
    /// (see `DWInvitationLinkNormalizer`). Re-runs validation so the
    /// cost rule reflects the voucher funding.
    func configureInvitationMode(uri: String, amountDuffs: UInt64? = nil, invitation: PendingInvitation? = nil) {
        invitationURI = uri
        invitationAmountDuffs = amountDuffs
        pendingInvitation = invitation
        // A check started under the previous rules answers a different
        // question; its result must not enable Continue here.
        availabilityCheckTask?.cancel()
        availabilityCheckLabel = nil
        invitationInviterUsername = DWInvitationService.shared.preview(for: uri)?.inviterUsername
        // The invitation pays; no source is picked or judged, and an existing
        // identity is not topped up on this path.
        activeFundingSource = .invitation
        existingIdentityCredits = nil
        validateUsername(username: username)
    }

    func refreshRegistrationRecoveryState() {
        // Screen (re)appear — drop the cached DPNS answer so a stale
        // verdict from an earlier visit (name taken meanwhile, a vote
        // started or resolved) can't carry over into this one.
        refreshWalletBackedValidationState()
        if username.isEmpty, !isInvitationMode,
           let draft = DWIdentityRegistrationCoordinator.shared.pendingUsernameDraft() {
            username = draft.username
            temporaryField.restoreDraft(draft.temporaryUsername ?? "", for: draft.username)
        }
        availabilityCheckLabel = nil
        validateUsername(username: username)
        checkBalance()
        // The persisted identity balance is what the shortfall above is judged
        // on; ask Platform for the current one. A changed balance publishes
        // the registration-status notification this model re-validates on.
        if existingIdentityCredits != nil {
            Task { await DWCurrentUserIdentityInfo.shared.refreshCurrentBalanceFromNetwork() }
        }
    }
    
    var minimumRequiredBalance: String {
        return DWDP_MIN_BALANCE_TO_CREATE_USERNAME.dashAmount.formattedDashAmountWithoutCurrencySymbol
    }
    
    var recommendedBalance: String {
        return contestedFee.maximumUsernameCostDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol
    }
    
    var minimumRequiredBalanceFiat: String {
        let fiat: String

        if let fiatAmount = try? CurrencyExchanger.shared.convertDash(amount: DWDP_MIN_BALANCE_TO_CREATE_USERNAME.dashAmount, to: App.fiatCurrency) {
            fiat = NumberFormatter.fiatFormatter.string(from: fiatAmount as NSNumber)!
        } else {
            fiat = String(localized: "Syncing…",
                comment: "DashPay › Create username: shown in place of the minimum balance in local currency while the exchange rates are not loaded yet.")
        }

        return fiat
    }
    
    init() {
        $username
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] text in
                self?.validateUsername(username: text)
            }
            .store(in: &cancellableBag)

        DWIdentityRegistrationCoordinator.shared.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in
                self?.handleRegistrationPhase(phase)
            }
            .store(in: &cancellableBag)

        observeBalance()
    }

    #if DEBUG
    /// True only for `makeForPreview` instances. They never wired the
    /// balance observers, so nothing may reach for the SDK singletons a
    /// canvas process has no hydrated wallet for.
    private(set) var isPreviewInstance = false

    /// Lightweight init used only by SwiftUI previews. Skips `init()`'s
    /// Combine wiring — it touches `SwiftDashSDKWalletState`, the
    /// registration coordinator and the shielded readiness service — and
    /// just poses the published state the Join DashPay surfaces read.
    private init(previewBalance: String,
                 hasMinimumRequiredBalance: Bool,
                 hasRecommendedBalance: Bool,
                 shieldedReadiness: ShieldedIdentityFundingReadiness.Snapshot?,
                 contestedFee: ContestedUsernameFee.Amounts,
                 isContestedCandidate: Bool,
                 existingIdentityCredits: UInt64?,
                 shieldedTopUpCapacity: ShieldedSpendCapacity) {
        self.isPreviewInstance = true
        self.contestedFee = contestedFee
        self.isContestedCandidate = isContestedCandidate
        self.existingIdentityCredits = existingIdentityCredits
        self.shieldedTopUpCapacity = shieldedTopUpCapacity
        self.balance = previewBalance
        self.hasMinimumRequiredBalance = hasMinimumRequiredBalance
        // The Join DashPay sheet reads the per-source flag; a preview's
        // "enough" is a Core balance.
        self.hasMinimumRequiredCoreBalance = hasMinimumRequiredBalance
        self.hasRecommendedBalance = hasRecommendedBalance
        self.shieldedReadiness = shieldedReadiness
    }

    /// - Parameters:
    ///   - balance: formatted transparent balance, as the info line prints it.
    ///   - hasMinimumRequiredBalance: covers a standard name (0.03 DASH).
    ///   - hasRecommendedBalance: the Dash or Platform balance covers a
    ///     contested name.
    ///   - shieldedReadiness: poses the shielded route; `nil` stands for a
    ///     wallet that has not hydrated yet, which is what keeps Continue off.
    ///   - contestedFee: the contested cost of the network the form is on.
    ///   - isContestedCandidate: the typed name goes to a masternode vote.
    ///     Posed without a name in the field, so the next validation (a
    ///     funding-source change runs one) puts it back to false.
    ///   - existingIdentityCredits: the balance of an identity the wallet
    ///     already has; `nil` for none, so a registration funds a new one.
    ///     Replaced by the next recovery-state refresh.
    ///   - shieldedTopUpCapacity: what Shielded can add to that identity.
    static func makeForPreview(
        balance: String = "0.00000000",
        hasMinimumRequiredBalance: Bool = false,
        hasRecommendedBalance: Bool = false,
        shieldedReadiness: ShieldedIdentityFundingReadiness.Snapshot? = nil,
        contestedFee: ContestedUsernameFee.Amounts = .legacy,
        isContestedCandidate: Bool = false,
        existingIdentityCredits: UInt64? = nil,
        shieldedTopUpCapacity: ShieldedSpendCapacity = .none
    ) -> CreateUsernameViewModel {
        CreateUsernameViewModel(
            previewBalance: balance,
            hasMinimumRequiredBalance: hasMinimumRequiredBalance,
            hasRecommendedBalance: hasRecommendedBalance,
            shieldedReadiness: shieldedReadiness,
            contestedFee: contestedFee,
            isContestedCandidate: isContestedCandidate,
            existingIdentityCredits: existingIdentityCredits,
            shieldedTopUpCapacity: shieldedTopUpCapacity)
    }
    #endif
    
    /// Terminal outcome of a username-registration attempt, surfaced to
    /// the SwiftUI form so it can keep the screen up through the PIN +
    /// registration and then show the right native alert.
    ///
    /// `.submittedForVoting` carries the companion ("temporary")
    /// username's result: `temporaryUsername` is the non-contested label
    /// registered alongside the contested submission (nil when the user
    /// skipped it), `temporaryUsernameError` the failure description when
    /// it was requested but could not be registered (the contested
    /// submission itself still succeeded).
    enum UsernameRegistrationOutcome {
        case success
        case completedInOriginalContext(String)
        case submittedUnconfirmed(String)
        case submittedForVoting(temporaryUsername: String?, temporaryUsernameError: String?)
        case cancelled
        case failure(String)
        /// Nothing was sent: the Core asset lock would need more inputs than
        /// the network accepts. The screen offers `CoreCoinConsolidationSheet`
        /// for this lock.
        case needsCoinConsolidation(AssetLockInputLimit.Check)
        /// Nothing was sent: earlier payments for the same are unfinished.
        /// The screen shows `UnfinishedLocksWarningSheet`.
        case refusedBesideUnfinishedLocks(UnfinishedLocksRefusal)
    }

    /// The refusal the last attempt ended in, when this wallet's attempt was
    /// refused beside unfinished asset locks. An attempt handed off to the
    /// status row reports it here once the form is opened again.
    var lastUnfinishedLocksRefusal: UnfinishedLocksRefusal? {
        guard !isInvitationMode, let refusal = DWIdentityRegistrationCoordinator.shared.unfinishedLocksRefusal,
              refusal.walletId == SwiftDashSDKHost.shared.wallet?.walletId else { return nil }
        return refusal
    }

    /// The warning was closed: opening the form again does not repeat it.
    func unfinishedLocksWarningClosed() {
        DWIdentityRegistrationCoordinator.shared.forgetUnfinishedLocksRefusal()
    }

    /// Kick off SwiftDashSDK identity + DPNS registration and suspend
    /// until the terminal phase. Routes straight to
    /// `DWIdentityRegistrationBridge` (instead of
    /// `DWDashPayModel.createUsername:`) so the awaiting
    /// caller gets a one-shot success / cancel / failure signal to drive
    /// the on-screen popup. The model's `bridgeRegistrationStateChanged:`
    /// observer still mirrors progress to the home banner + writes the
    /// `DWGlobalOptions` success mirror, because it listens on the
    /// bridge's `stateChangedNotification`, not on this call path.
    ///
    /// The funding source is read from
    /// `DWIdentityRegistrationBridge.shared.preferredFundingSource`,
    /// written by `CreateUsernameView` immediately before this call.
    ///
    /// `temporaryUsername` — non-contested companion label to register
    /// in the same flow (contested submissions only; the confirmation
    /// sheet collects it). nil submits the typed name alone.
    func submitUsernameRequest(
        temporaryUsername: String? = nil,
        onRegistrationStarted: @escaping @MainActor () -> Void = {}
    ) async -> UsernameRegistrationOutcome {
        // The cached ceiling tracks the balance publisher, which is enough for
        // per-keystroke validation. Submission spends real UTXOs, so re-derive
        // it once here from the live set: one FFI walk on an explicit user
        // action costs nothing, and it closes the window where the fee reserve
        // moved with the UTXO count while the balance stayed put. Deliberately
        // without re-running `validateUsername` — that would restart the DPNS
        // check and put the spinner back up mid-submission.
        coreSpendableDuffs = SwiftDashSDKWalletState.shared.feeAwareMaxSendable()

        // Normalized ONCE, here, and used for everything that follows:
        // registration, the phase match below, and the handoff label the Home
        // row is keyed by. `validateUsername` trims only its local argument, so
        // a pasted label can reach this point with surrounding whitespace —
        // registering the raw form while the handoff persists the trimmed one
        // leaves the row reporting an interrupted registration for an attempt
        // that is actually running.
        let submittedUsername = username.trimmingCharacters(in: .whitespacesAndNewlines)
        submittedRegistrationUsername = submittedUsername
        didNotifyRegistrationStarted = false
        self.onRegistrationStarted = onRegistrationStarted

        // Invitation-claim mode: same coordinator, but the voucher in
        // the link funds the IdentityCreate, so the call carries the
        // URI and is awaited directly (no Obj-C bridge completion to
        // adapt). Phase-driven `onRegistrationStarted` still fires via
        // `handleRegistrationPhase` — the coordinator publishes the
        // same phases for every funding source.
        if let invitationURI {
            // The claim spends the voucher from the active wallet; an
            // invitation stored for another wallet or network must not.
            if let pendingInvitation, !InvitationScope.isActiveAndBound(pendingInvitation.scope) {
                DWLogger.log("CreateUsername: invitation belongs to another wallet or network; not claiming")
                submittedRegistrationUsername = nil
                self.onRegistrationStarted = nil
                return .cancelled
            }
            defer {
                submittedRegistrationUsername = nil
                didNotifyRegistrationStarted = false
                self.onRegistrationStarted = nil
            }
            // The form's rule again, on the name actually submitted: the
            // voucher cannot pay for a name that goes to a vote.
            guard Self.invitationPays(for: submittedUsername, tier: invitationTier) else {
                return .failure(String(
                    localized: "You can only create a non-contested username using this invitation",
                    comment: "DashPay › Create username with an invitation: hint and error. Non-contested = a name registered without a masternode vote."))
            }
            // The card's check again, right before the claim: an identity
            // that appeared since (a recovered one, another registration)
            // would otherwise take the username on a resume that never
            // spends the voucher. A definitive answer goes to the card, which
            // explains it and removes this copy; an undetermined one proceeds,
            // as it does on the card. One not chain-locked yet would fail the
            // claim after the PIN, so it is answered here.
            if let pendingInvitation {
                let verdict = await InvitationValidator.validate(pendingInvitation)
                // The query can outlast a wallet switch, and the validator
                // answers nil for that too; the claim spends from the
                // wallet active now, so the scope is checked again here.
                guard InvitationScope.isActiveAndBound(pendingInvitation.scope) else {
                    DWLogger.log("CreateUsername: wallet changed during the invitation check; not claiming")
                    return .cancelled
                }
                if let verdict, verdict.isDefinitive {
                    // The case only: the verdict carries the inviter's name.
                    logger.error("CreateUsername: invitation refused before the claim")
                    PendingInvitationViewModel.shared.recheck()
                    return .failure(InvitationClaimFailure.refused.message)
                }
                if verdict == .awaitingChainLock {
                    return .failure(InvitationClaimFailure.stillConfirming.message)
                }
            }
            do {
                _ = try await DWIdentityRegistrationCoordinator.shared.startClaimInvitation(
                    username: submittedUsername,
                    invitationURI: invitationURI,
                    temporaryUsername: temporaryUsername,
                    // The verification offer is made in this mode too, and the
                    // accepted link is held on the bridge; this path skips the
                    // bridge, so it has to fetch the link itself.
                    verificationURL: DWIdentityRegistrationBridge.shared
                        .verificationURL(forSubmissionOf: submittedUsername))
                // This path never REFERENCES `DWIdentityRegistrationBridge.shared`,
                // so on an invitation-first launch that singleton may never be
                // constructed, and then never observes the coordinator's phases
                // and never posts the canonical registration notification —
                // note "may": any earlier plain submit in the process builds the
                // bridge (`performSubmit` writes `preferredFundingSource` on
                // it), and from then on it mirrors this path's phases like any
                // other. What the Home row keys off is the handoff record, not
                // the bridge being blind to invitations.
                // `.shared` and `.stateChangedNotification` are independently
                // lazy statics, so referencing the notification name does not
                // build the bridge. Every consumer of app-wide "registered now"
                // state (the DashPay tab set, the More screen's Join DashPay
                // banner, `DWCurrentUserIdentityInfo`'s cached snapshot) then
                // kept its pre-registration value until the next launch rebuilt
                // it from disk. Announce it explicitly here, the same way
                // `DWCurrentUserIdentityInfo.reconcileRecoveredIdentity()` does
                // for identities that arrive outside the bridge's flow.
                // This wallet has its username, so its copy of the
                // invitation is done with. The coordinator already retired
                // every copy, both after a new claim and after finishing the
                // invitation's own earlier claim; this removes this wallet's
                // copy if that removal failed, so the card does not read the
                // new username as "already has one".
                if let pendingInvitation {
                    PendingInvitationStore.shared.retireFinished(pendingInvitation)
                }
                DWCurrentUserIdentityInfo.shared.refreshFromSDK()
                NotificationCenter.default.post(
                    name: .DWDashPayRegistrationStatusUpdated, object: nil)
                return registrationOutcome(for: submittedUsername)
            } catch DWIdentityRegistrationCoordinator.CoordinatorError.authCancelled {
                return .cancelled
            } catch {
                // The coordinator stopped the claim on what this wallet holds
                // or on the claim's typed refusal: caught before `classify`,
                // which would call it a generic refusal.
                if let stopped = error as? DWIdentityRegistrationCoordinator.CoordinatorError,
                   let outcome = Self.invitationOutcome(of: stopped) {
                    DWLogger.log("CreateUsername: invitation not claimed (\(outcome))")
                    switch outcome {
                    case .endsThisWalletsCopy:
                        // Final for this wallet, and decided before anything
                        // was broadcast: by its own identities, or by the
                        // claim's proved lookup of the keys' owner.
                        if let pendingInvitation {
                            PendingInvitationViewModel.shared.concludeClaimRefusal(
                                .alreadyHasOtherIdentity, for: pendingInvitation)
                        }
                    case .recheck:
                        // The card's next check says what to do (finish the
                        // paid registration, finish this wallet's own claim,
                        // retry).
                        PendingInvitationViewModel.shared.recheck()
                    }
                    return .failure(stopped.localizedDescription)
                }
                // A failure about the invitation itself, in its own words;
                // anything else keeps the generic wording and the invitation.
                // The registration-activity sink of the Home card re-checks
                // the invitation once this attempt has ended.
                if let failure = InvitationClaimFailure.classify(error) {
                    logger.error("CreateUsername: invitation claim refused (\(failure, privacy: .public)): \(error)")
                    return .failure(failure.message)
                }
                return .failure(
                    Self.registrationFailureMessage(error, username: submittedUsername))
            }
        }

        // Same lifecycle as `preferredFundingSource` (written by the
        // form right before this call): nil for a plain submission,
        // preserved across `.failed` so a retry keeps the choice.
        DWIdentityRegistrationBridge.shared.pendingTemporaryUsername = temporaryUsername

        return await withCheckedContinuation { (continuation: CheckedContinuation<UsernameRegistrationOutcome, Never>) in
            DWIdentityRegistrationBridge.shared.startCreateUsername(submittedUsername) { [weak self] _, error in
                Task { @MainActor in
                    self?.submittedRegistrationUsername = nil
                    self?.didNotifyRegistrationStarted = false
                    self?.onRegistrationStarted = nil

                    guard let error else {
                        continuation.resume(
                            returning: self?.registrationOutcome(for: submittedUsername)
                                ?? .success)
                        return
                    }
                    // PIN / biometric cancel surfaces as the canonical Cocoa
                    // user-cancel — a silent no-op, not an error popup.
                    if error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError {
                        continuation.resume(returning: .cancelled)
                    } else if let check = AssetLockInputLimit.check(for: error) {
                        logger.error("CreateUsername: registration refused over the asset-lock input limit")
                        continuation.resume(returning: .needsCoinConsolidation(check))
                    } else if let refusal = DWIdentityRegistrationCoordinator.shared.unfinishedLocksRefusal,
                              UnfinishedLocksRefusal.isRefusal(error) {
                        logger.error("CreateUsername: registration refused beside unfinished asset locks")
                        continuation.resume(returning: .refusedBesideUnfinishedLocks(refusal))
                    } else {
                        let paidFromShielded = DWIdentityRegistrationCoordinator.shared.currentFundingSource == .shielded
                        continuation.resume(
                            returning: Self.registrationFailureOutcome(
                                error, username: submittedUsername, paidFromShielded: paidFromShielded))
                    }
                }
            }
        }
    }

    /// What an invitation claim the coordinator stopped means for the stored
    /// invitation; nil for every other failure.
    enum InvitationClaimOutcome: Equatable {
        /// This wallet cannot take the invitation: its copy goes.
        case endsThisWalletsCopy
        /// The invitation stays; the card checks it again.
        case recheck
    }

    nonisolated static func invitationOutcome(
        of error: DWIdentityRegistrationCoordinator.CoordinatorError
    ) -> InvitationClaimOutcome? {
        switch error {
        case .invitationOtherIdentity, .invitationKeysTaken:
            return .endsThisWalletsCopy
        case .invitationRegistrationPending, .invitationUndetermined, .invitationNotSynced,
             .invitationOwnClaimRecorded:
            return .recheck
        case .noWallet, .noNetwork, .noModelContainer, .noSDK, .authCancelled, .authFailed, .keyDerivation,
             .identityRegistration, .dpnsRegistration, .availabilityCheck, .purchase,
             .purchaseCompletedInOriginalContext, .insufficientPlatformCredits, .insufficientShieldedBalance,
             .shieldedBalanceImmature, .shieldedPoolTooSmall, .noShieldedFallbackAddress, .shieldedCreateUnconfirmed,
             .platformWriteUnconfirmed, .identityTopUpRefused, .missingInvitation, .alreadyInFlight,
             .invalidTemporaryUsername,
             .contextChanged, .usernameUnavailable, .identityTopUp, .identityBalanceUnavailable,
             .insufficientCoreBalanceForTopUp, .shieldedTopUpNotPriced, .shieldedTopUpPending,
             .topUpExceedsConfirmed, .topUpNotConfirmed,
             .shieldedRegistrationCharged, .shieldedRegistrationNotClassified, .usernameAvailabilityUnknown,
             .contestFundUnavailable:
            return nil
        }
    }

    /// Buy `name` (the taken, listed label captured by the caller at
    /// confirmation time — the text field stays editable during the
    /// flow) at the exact price captured by the availability check.
    /// Routes through
    /// `DWIdentityRegistrationCoordinator.startPurchaseUsername`, which
    /// creates or tops up this wallet's identity from the Core balance
    /// and buys at exactly the captured credits — a seller-side price
    /// change is refused by consensus and surfaces as a typed failure,
    /// as does a price/name mismatch from a mid-flight edit.
    ///
    /// `resumingLock`: the paid registration lock the user chose to finish
    /// for this purchase.
    func purchaseListedUsername(
        name: String, resumingLock: AssetLockBuiltOutPoint? = nil
    ) async -> UsernameRegistrationOutcome {
        guard !purchaseSubmissionUnconfirmed else {
            return .submittedUnconfirmed(DWIdentityRegistrationCoordinator.CoordinatorError.platformWriteUnconfirmed.localizedDescription)
        }
        guard let credits = takenNameSalePriceCredits else {
            // The gate (`canPurchaseListedNameDirectly`) shouldn't let a
            // priceless state reach here; answer with the marketplace's
            // canonical wording rather than crashing.
            return .failure(String(localized: "This username is not for sale.",
                comment: "DashPay › Username marketplace and Create username: error when the user tries to buy a username that its owner has not listed for sale."))
        }
        do {
            _ = try await DWIdentityRegistrationCoordinator.shared.startPurchaseUsername(
                name: name,
                priceCredits: credits,
                resumingLock: resumingLock)
            return .success
        } catch let error as DWIdentityRegistrationCoordinator.CoordinatorError
            where error.isCompletedPurchase {
            return .completedInOriginalContext(error.localizedDescription)
        } catch DWIdentityRegistrationCoordinator.CoordinatorError.authCancelled {
            return .cancelled
        } catch {
            return purchaseFailureOutcome(error)
        }
    }

    /// Keep an uncertain purchase blocked for the lifetime of this form.
    func purchaseFailureOutcome(_ error: Error) -> UsernameRegistrationOutcome {
        if let error = error as? DWIdentityRegistrationCoordinator.CoordinatorError,
           error.isSubmissionUnconfirmed {
            purchaseSubmissionUnconfirmed = true
            return .submittedUnconfirmed(error.localizedDescription)
        }
        logger.error("CreateUsername: purchase failed: \(error)")
        if let check = AssetLockInputLimit.check(for: error) {
            return .needsCoinConsolidation(check)
        }
        if let refusal = DWIdentityRegistrationCoordinator.shared.unfinishedLocksRefusal,
           UnfinishedLocksRefusal.isRefusal(error) {
            return .refusedBesideUnfinishedLocks(refusal)
        }
        return .failure(error.localizedDescription)
    }

    /// How the form reports a failed submission. One that may have been sent
    /// (`isSubmissionUnconfirmed`) offers no second try.
    static func registrationFailureOutcome(
        _ error: Error, username: String, paidFromShielded: Bool
    ) -> UsernameRegistrationOutcome {
        let message = registrationFailureMessage(error, username: username, paidFromShielded: paidFromShielded)
        let isUnconfirmed = (error as? DWIdentityRegistrationCoordinator.CoordinatorError)?.isSubmissionUnconfirmed == true
        return isUnconfirmed ? .submittedUnconfirmed(message) : .failure(message)
    }

    /// Human wording for a failed registration — the shared mapping
    /// (`UsernameRegistrationFailureWording`) the Home / More row reports with
    /// too. The log gets the error's summary, never its text.
    static func registrationFailureMessage(
        _ error: Error,
        username: String,
        paidFromShielded: Bool = false
    ) -> String {
        logger.error("CreateUsername: registration failed: \(error)")
        return UsernameRegistrationFailureWording.message(
            for: error, username: username, paidFromShielded: paidFromShielded)
    }

    private func registrationOutcome(for username: String) -> UsernameRegistrationOutcome {
        if let message = DWIdentityRegistrationCoordinator.shared.completedRegistrationContextMessage {
            return .completedInOriginalContext(message)
        }
        // Membership across ALL pending entries, not the single-slot
        // `pendingLabel` (the oldest): an older unresolved contested
        // submission in the store must not make THIS submission read as
        // a completed registration. Same check the coordinator's
        // `handlePhaseChange` uses for the mirror-write decision.
        guard DWContestedNameStatusService.shared.isPendingLabel(username) else {
            return .success
        }
        // The coordinator's companion-name fields are still set here —
        // `resetState()` only clears them when the NEXT attempt starts.
        let coordinator = DWIdentityRegistrationCoordinator.shared
        return .submittedForVoting(
            temporaryUsername: coordinator.registeredTemporaryUsername,
            temporaryUsernameError: coordinator.temporaryUsernameError)
    }

    private func handleRegistrationPhase(_ phase: DWIdentityRegistrationController.Phase) {
        guard
            let submittedRegistrationUsername,
            DWIdentityRegistrationCoordinator.shared.currentUsername == submittedRegistrationUsername
        else {
            return
        }

        switch phase {
        case .inFlight:
            // Not `.preparingKeys`: both coordinator paths enter it before the
            // PIN prompt, so it would announce a registration the user may
            // still cancel. `.inFlight` is only reached once authorized.
            guard !didNotifyRegistrationStarted else { return }
            didNotifyRegistrationStarted = true
            onRegistrationStarted?()
        case .idle, .preparingKeys, .completed, .failed:
            break
        }
    }
    
    private func validateUsername(username: String) {
        let username = username.trimmingCharacters(in: .whitespacesAndNewlines)

        // Balance/readiness publishes re-run this method constantly while
        // syncing, but they only move the cost rules — the DPNS answer for
        // an unchanged label stays good for the whole screen visit. Only a
        // label change invalidates the check state; same-label runs reuse
        // it below.
        let labelChanged = username != availabilityCheckLabel
        if labelChanged {
            // Kill any in-flight availability check — its result belongs to
            // an input the user has already changed (including changed-to-empty).
            availabilityCheckTask?.cancel()
            contestBoundaryRevalidationTask?.cancel()
            contestBoundaryRevalidationTask = nil
            availabilityCheckLabel = nil
            isLockedContestedName = false
            activeContestContenders = nil
            activeContestEndsAt = nil
            takenNameSalePriceCredits = nil
        }

        let nonContestedVerdict: UsernameValidationRuleResult = !isNonContestedInvitation
            ? .hidden
            : (username.isEmpty ? .empty
                : (DWContestedNameStatusService.isContestedLabel(username) ? .invalid : .valid))
        if nonContestedRule != nonContestedVerdict {
            nonContestedRule = nonContestedVerdict
        }

        guard !username.isEmpty else {
            uiState = CreateUsernameUIState()
            if isContestedCandidate {
                isContestedCandidate = false
            }
            // Keep the shielded picker option + balance label live
            // before the user types — evaluated against the standard
            // (uncontested) denomination.
            let standardReadiness = ShieldedIdentityFundingReadiness.shared.standardSnapshot
            if shieldedReadiness != standardReadiness {
                shieldedReadiness = standardReadiness
            }
            let standardCost = requiredFundingDuffs(isContested: false, source: .core)
            transparentRequiredDuffs = standardCost
            updateCurrentFundingEligibility(
                coreEligible: coreSpendableDuffs >= standardCost,
                platformEligible: canFundFromPlatform(standardCost))
            return
        }

        let lengthValid = username.count >= DW_MIN_USERNAME_LENGTH && username.count <= DW_MAX_USERNAME_LENGTH
        let hasIllegalCharacters = username.rangeOfCharacter(from: illegalChars) != nil
        let startsOrEndsWithHyphen = username.first == "-" || username.last == "-"
        // The FFI helper returns 1 for labels ≤19 chars consisting
        // only of `[a-zA-Z0-9-]` (the masternode-vote threshold from
        // the DPNS contract). We still gate the published flag on
        // the other local validators so the warning doesn't flash
        // for unsubmittable names like "ab" (2 chars — contested-
        // eligible by FFI but length-invalid for the user anyway).
        let isContested = DWContestedNameStatusService.isContestedLabel(username)
        let contestedCandidate = isContested && lengthValid && !hasIllegalCharacters && !startsOrEndsWithHyphen
        if isContestedCandidate != contestedCandidate {
            isContestedCandidate = contestedCandidate
        }
        // A new identity is funded in full; an existing one only needs its
        // shortfall topped up, which is 0 when it already holds enough.
        let requiredCost = requiredFundingDuffs(isContested: isContested)
        // What each source spends: Core, BIP44 UTXOs via
        // `registerIdentityWithFunding` (or `topUpIdentityWithFunding`);
        // Platform Payment, DIP-17 credits via `registerIdentityFromAddresses`
        // (or `topUpIdentityFromAddresses`); Shielded, a fixed exit denomination via
        // `shieldedIdentityCreateFromPool`, viable only when its readiness
        // gates (funding, maturity, pool) all pass, or, for a top-up, any notes
        // that cover it via `shieldedIdentityTopUpFromPool`.
        // All three are measured here; `activeFundingSource` decides which
        // verdict the cost rule actually reports.
        let transparentCost = requiredFundingDuffs(isContested: isContested, source: .core)
        transparentRequiredDuffs = transparentCost
        let coreBalance = coreSpendableDuffs
        let hasEnoughCore = coreBalance >= transparentCost

        let hasEnoughPlatform = canFundFromPlatform(transparentCost)
        let currentShieldedReadiness = isContested
            ? contestedReadiness()
            : ShieldedIdentityFundingReadiness.shared.standardSnapshot
        if shieldedReadiness != currentShieldedReadiness {
            shieldedReadiness = currentShieldedReadiness
        }
        armShieldedMaturityRevalidation()
        updateCurrentFundingEligibility(
            coreEligible: hasEnoughCore,
            platformEligible: hasEnoughPlatform)
        // Invitation-claim mode: the voucher pays the registration, so
        // no local balance is required and the cost rule stays hidden.
        // Which names the voucher covers is `invitationTier`'s gate; with
        // the amount unknown nothing is gated, and a voucher that falls short
        // fails at claim time through the normal error alert.
        let voucherFunded = isInvitationMode
        // A paid Core lock is resumed, never paid again. An existing identity
        // is judged by its shortfall above instead.
        let recoveryFunded = registrationRecovery == .pendingCoreAssetLock && !voucherFunded
        // Only the source that will pay counts. `nil` is the window before the
        // form appears and commits to one; there, any source still could.
        let hasEnoughFunding: Bool
        switch activeFundingSource {
        case .core:
            hasEnoughFunding = hasEnoughCore
        case .platformPayment:
            hasEnoughFunding = hasEnoughPlatform
        case .shielded:
            hasEnoughFunding = Self.shieldedPays(
                identityTopUpDuffs: identityTopUpDuffs, shieldedReady: hasReadyShieldedFunding,
                topUpCapacity: shieldedTopUpCapacity)
        case .invitation, .none:
            hasEnoughFunding = hasEnoughCore || hasEnoughPlatform || hasReadyShieldedFunding
        }
        let hasEnoughBalance = recoveryFunded || voucherFunded || hasEnoughFunding
        // A non-contested-only invitation cannot pay for a contested name.
        let tierAllowsName = Self.invitationPays(for: username, tier: invitationTier, isContested: { _ in isContested })
        let canContinue = lengthValid && !hasIllegalCharacters && !startsOrEndsWithHyphen && hasEnoughBalance
            && tierAllowsName
            && !isIdentityLoading && DWCurrentUserIdentityInfo.shared.isCurrentNetworkContextReady

        // Same label as the existing check state → carry its rule forward
        // (a settled verdict stays settled; an in-flight `.loading` keeps
        // its task) instead of resetting to `.loading` and re-querying.
        // `.error` is deliberately NOT reused — it retries on the next
        // revalidation, as before. `.hidden` means the check never ran for
        // this label (cost rule was failing), so it must run now.
        let priorRule = uiState.usernameBlockedRule
        let reusePriorCheck = canContinue && !labelChanged
            && priorRule != .error && priorRule != .hidden

        uiState = CreateUsernameUIState(
            lengthRule: lengthValid ? .valid : .invalid,
            allowedCharactersRule: hasIllegalCharacters || startsOrEndsWithHyphen ? .invalid : .valid,
            costRule: isIdentityLoading || voucherFunded || recoveryFunded ? .hidden : (hasEnoughBalance ? .valid : .invalid),
            usernameBlockedRule: canContinue ? (reusePriorCheck ? priorRule : .loading) : .hidden,
            requiredDash: requiredCost,
            canContinue: reusePriorCheck && priorRule == .valid
        )

        if canContinue && !reusePriorCheck {
            availabilityCheckLabel = username
            availabilityCheckTask = Task {
                await checkIfBlocked(username: username)
            }
        }
    }

    /// Debounced real DPNS availability check (same coordinator call the
    /// legacy `DWCheckExistenceUsernameValidationRule` path uses), plus a
    /// vote-state precheck for contested candidates. Maps: available with
    /// no known contest → `.valid`; available but mid-vote by others →
    /// `.valid` while the join window is open (submitting joins the vote
    /// as a contender), `.invalidCritical` once it closed; available but
    /// locked by a past vote → `.invalidCritical`; taken →
    /// `.invalidCritical`; our OWN pending contested submission →
    /// `.warning` ("in voting"); RPC failure → `.error` (re-runs on the
    /// next keystroke or balance publish). A taken name additionally gets
    /// a best-effort marketplace lookup — `takenNameSalePriceCredits` when
    /// its owner listed it for sale. `canContinue` is true only for
    /// `.valid` — the submit-time `registerDpnsName` failure remains the
    /// second line of defense.
    private func checkIfBlocked(username: String) async {
        // Debounce: sleep throws on cancellation (the user kept typing).
        do { try await Task.sleep(nanoseconds: Self.availabilityDebounceNanos) }
        catch { return }
        guard !Task.isCancelled else { return }

        // Log the funding verdict only after typing settles. Logging it from
        // the local validator did synchronous file work for every keystroke.
        let isContested = DWContestedNameStatusService.isContestedLabel(username)
        DWLogger.log(
            "CreateUsername: checking "
                + "(contested=\(isContested)"
                + "\(identityTopUpDuffs != nil ? " top-up of existing identity" : "")) — "
                + "core=\(hasMinimumRequiredCoreBalance), "
                + "platform=\(hasMinimumRequiredPlatformBalance), "
                + "shielded=\(hasReadyShieldedFunding), "
                + "recovery=\(hasPendingRegistrationRecovery), voucher=\(isInvitationMode) — "
                + "judging \(activeFundingSource?.logLabel ?? "any (no choice committed)")")

        let checkingWalletId = SwiftDashSDKHost.shared.wallet?.walletId
        let checkingNetwork = SwiftDashSDKHost.shared.runningNetwork
        let checkingRecovery = registrationRecovery
        let result: UsernameValidationRuleResult
        var locked = false
        var activeContenders: Int?
        var activeContestEnd: Date?
        var salePriceCredits: UInt64?
        do {
            // Two independent questions about the same label, so ask both at
            // once. Chaining them put a second DAPI round trip behind the
            // first, and "Validating username…" sat there for the sum of the
            // two — painful whenever Platform is slow. The vote-state
            // precheck is scoped to contested candidates: only they can sit
            // in a vote poll (resolved to a LOCK, or still being voted on).
            async let availability = DWIdentityRegistrationCoordinator.shared
                .dpnsCheckAvailability(username)
            async let precheck: UsernameMarketplaceService.ContestPrecheck = isContestedCandidate
                ? marketplaceService.contestPrecheck(label: username)
                : .fresh

            let available = try await availability
            if let identityId = registrationRecovery.identityId,
               let wallet = SwiftDashSDKHost.shared.wallet {
                let recoveryState = try await DWIdentityRegistrationCoordinator.shared.registrationNameState(
                    username, identityId: identityId, wallet: wallet)
                if recoveryState != .available {
                    guard !Task.isCancelled,
                          self.username.trimmingCharacters(in: .whitespacesAndNewlines) == username,
                          SwiftDashSDKHost.shared.wallet?.walletId == checkingWalletId,
                          SwiftDashSDKHost.shared.runningNetwork == checkingNetwork,
                          WalletEnvironment.network == checkingNetwork,
                          registrationRecovery == checkingRecovery, !isIdentityLoading else { return }
                    isLockedContestedName = false
                    activeContestContenders = nil
                    activeContestEndsAt = nil
                    takenNameSalePriceCredits = nil
                    uiState.usernameBlockedRule = .valid
                    uiState.canContinue = Self.invitationPays(for: username, tier: invitationTier)
                    return
                }
            }
            if available {
                // "Available" only means no identity owns the domain document.
                // A contested label can still be spoken for: a vote that ended
                // in a LOCK refuses every new submission at broadcast, and a
                // still-running vote means a request joins it as a contender
                // rather than claiming a free name.
                switch await precheck {
                case .locked:
                    locked = true
                    result = .invalidCritical
                case let .activeContest(contenders, endsAt):
                    DWLogger.log(
                        "CreateUsername: the name is in an active vote "
                            + "(\(contenders) contenders, ends \(endsAt.map { "\($0)" } ?? "unknown"))")
                    // Our own running vote shows as "in voting", not as a
                    // joinable contest. The submission bookmark answers first;
                    // the SDK's local contested-names cache backs it up when
                    // the bookmark is gone (same two sources as the
                    // marketplace row's `hasRequestedContest`).
                    var isOwnRequest = false
                    if let pending = DWContestedNameStatusService.shared.pendingLabel,
                       DWContestedNameStatusService.labelsMatch(pending, username) {
                        isOwnRequest = true
                    } else {
                        isOwnRequest = await marketplaceService.myContestedNames()
                            .contains { DWContestedNameStatusService.labelsMatch($0, username) }
                    }
                    if isOwnRequest {
                        result = .warning
                    } else {
                        activeContenders = contenders
                        activeContestEnd = endsAt
                        // Contenders may only join for the first part of the
                        // poll (`contenderJoinDeadline`); past that a
                        // submission can only fail at broadcast, so Continue
                        // is blocked instead of promising a join the network
                        // will refuse. An unknown deadline stays submittable —
                        // the submit-time transition remains the authority.
                        if let endsAt,
                           UsernameMarketplaceService.contenderJoinDeadline(voteEnd: endsAt) <= Date() {
                            result = .invalidCritical
                        } else {
                            result = .valid
                        }
                    }
                case .fresh:
                    result = .valid
                case .unknown:
                    // A failed read cannot establish name availability.
                    result = .error
                }
            } else if let pending = DWContestedNameStatusService.shared.pendingLabel,
                      pending.caseInsensitiveCompare(username) == .orderedSame {
                // Our own contested submission — reads as taken on-chain
                // while masternode voting is still deciding the owner.
                result = .warning
            } else {
                // Taken — but the owner may have listed it in the Username
                // Marketplace. Best-effort: a failed lookup just leaves the
                // plain "taken" wording.
                if let sale = try? await marketplaceService.nameState(username),
                   sale.isForSale {
                    salePriceCredits = sale.priceCredits
                }
                result = .invalidCritical
            }
        } catch DWIdentityRegistrationCoordinator.CoordinatorError.usernameUnavailable {
            result = .invalidCritical
        } catch {
            result = .error
        }

        // Drop stale results: the input changed while the RPC was in
        // flight. Compare against the trimmed live value — validateUsername
        // trims before calling us.
        guard !Task.isCancelled,
              self.username.trimmingCharacters(in: .whitespacesAndNewlines) == username,
              SwiftDashSDKHost.shared.wallet?.walletId == checkingWalletId,
              SwiftDashSDKHost.shared.runningNetwork == checkingNetwork,
              WalletEnvironment.network == checkingNetwork,
              registrationRecovery == checkingRecovery, !isIdentityLoading
        else { return }

        isLockedContestedName = locked
        activeContestContenders = activeContenders
        activeContestEndsAt = activeContestEnd
        takenNameSalePriceCredits = salePriceCredits
        uiState.usernameBlockedRule = result
        // Availability alone does not allow the name: the invitation's tier
        // may have been set while this check ran.
        uiState.canContinue = (result == .valid) && Self.invitationPays(for: username, tier: invitationTier)
        armContestBoundaryRevalidation()
    }

    /// Schedule the one-shot re-check at the active contest's next
    /// boundary: the join-window close while joining is still open,
    /// otherwise the vote end. No-op when the current answer has no
    /// active contest or its deadline is unknown.
    private func armContestBoundaryRevalidation() {
        contestBoundaryRevalidationTask?.cancel()
        contestBoundaryRevalidationTask = nil
        guard activeContestContenders != nil, let endsAt = activeContestEndsAt else { return }
        let joinDeadline = UsernameMarketplaceService.contenderJoinDeadline(voteEnd: endsAt)
        let boundary = joinDeadline > Date() ? joinDeadline : endsAt
        let delay = boundary.timeIntervalSinceNow
        guard delay > 0 else { return }
        contestBoundaryRevalidationTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((delay + 1) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            // Drop the per-label cache first — the boundary is exactly
            // what invalidates it.
            self.availabilityCheckLabel = nil
            self.validateUsername(username: self.username)
        }
    }
    
    private func observeBalance() {
        // Trigger a fresh Platform-credit tally on viewmodel init —
        // the wallet-state's auto-refresh only fires on Core-balance
        // updates, so without this the picker would miss any PP
        // credits that landed before the view opened (e.g. a
        // long-standing wallet with PP credits but no recent Core tx).
        SwiftDashSDKWalletState.shared.refreshPlatformPaymentCredits()
        coreSpendableDuffs = SwiftDashSDKWalletState.shared.feeAwareMaxSendable()
        // The network's protocol version decides the contested cost. It can
        // arrive after the cost rule was first judged, so every change
        // re-runs the same validation a balance change does.
        contestedFee = ContestedUsernameFee.shared.amounts
        ContestedUsernameFee.shared.$amounts
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] amounts in
                guard let self, self.contestedFee != amounts else { return }
                self.contestedFee = amounts
                self.validateUsername(username: self.username)
                self.checkBalance()
            }
            .store(in: &cancellableBag)
        refreshNetworkCosts()
        // The network can turn out to register post-quantum keys, which need a
        // larger Platform balance: the same validation runs again then.
        NewIdentityFeeReserve.shared.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.validateUsername(username: self.username)
                self.checkBalance()
            }
            .store(in: &cancellableBag)
        // The reserve is read from the running wallet, which may start after
        // this form or restart on another network while it is open.
        NotificationCenter.default
            .publisher(for: SwiftDashSDKHost.runtimeDidStartNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                Task { await NewIdentityFeeReserve.shared.refresh() }
                self.validateUsername(username: self.username)
                self.checkBalance()
            }
            .store(in: &cancellableBag)
        refreshWalletBackedValidationState()
        checkBalance()
        // Source from SwiftDashSDKWalletState. After M6 retired DashSync's
        // SPV, DSWalletBalanceDidChange no longer fires. Function #5 follow-up.
        SwiftDashSDKWalletState.shared.$balance
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                // The only moment the spendable ceiling can move. Recomputing
                // it here keeps the FFI UTXO walk off the typing path.
                self.coreSpendableDuffs = SwiftDashSDKWalletState.shared.feeAwareMaxSendable()
                // A Core-balance event also kicks a throttled PP re-tally, which
                // publishes only when the aggregate moves — so a redistribution
                // across PP addresses arrives here and nowhere else.
                self.refreshPlatformFundingCandidates()
                self.refreshRegistrationRecoverySnapshot()
                self.validateUsername(username: self.username)
                self.checkBalance()
            }
            .store(in: &cancellableBag)
        // Mirror the Core-balance subscription so a BLAST-driven PP
        // credit refresh re-runs validation + updates the per-source
        // booleans / formatted strings the picker reads.
        SwiftDashSDKWalletState.shared.$platformPaymentCredits
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.refreshPlatformFundingCandidates()
                self.refreshRegistrationRecoverySnapshot()
                self.validateUsername(username: self.username)
                self.checkBalance()
            }
            .store(in: &cancellableBag)
        NotificationCenter.default.publisher(for: .advancedModeDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.isAdvancedMode = DWGlobalOptions.sharedInstance().advancedModeEnabled
                // The contested-balance caption counts Platform only in
                // advanced mode.
                self?.checkBalance()
            }
            .store(in: &cancellableBag)
        // Shielded readiness changes (a note maturing, a shielded sync
        // pass landing new notes, the pool count arriving) re-run the
        // same validation so the picker's shielded option and the
        // inline readiness hint stay live.
        ShieldedIdentityFundingReadiness.shared.$standardSnapshot
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.refreshShieldedReadinessSnapshots()
                self.validateUsername(username: self.username)
                self.checkBalance()
            }
            .store(in: &cancellableBag)
        // A spend or a settled one moves what a top-up can take before the
        // readiness snapshot changes, or without changing it.
        PlatformAddressSyncCoordinator.shared.$shieldedBalanceState
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let before = self.shieldedTopUpCapacity
                self.refreshShieldedTopUpCapacity()
                guard self.shieldedTopUpCapacity != before else { return }
                self.validateUsername(username: self.username)
                self.checkBalance()
            }
            .store(in: &cancellableBag)
        // The readiness service evaluates the standard denomination again
        // on its own and publishes; the contested one is this model's cache,
        // which validation evaluates again once it is past its ready time.
        NotificationCenter.default
            .publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self,
                      let contested = self.contestedShieldedReadiness,
                      Self.isPastReadyTime(contested.state, now: Date()) else { return }
                self.validateUsername(username: self.username)
                self.checkBalance()
            }
            .store(in: &cancellableBag)
        // Fires on create / import / migrate, a wallet switch, a network
        // change and a wipe — not on an ordinary launch, which enqueues
        // `.startIfReady` and publishes nothing. Cold-launch ordering is
        // covered by `contestedReadiness()` re-evaluating while its cache is
        // empty, not by this.
        NotificationCenter.default
            .publisher(for: SwiftDashSDKWalletState.activeWalletDidChangeNotification)
            .merge(with: NotificationCenter.default.publisher(for: .DWCurrentNetworkDidChange),
                   NotificationCenter.default.publisher(for: .DWDashPayRegistrationStatusUpdated))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.refreshWalletBackedValidationState()
                self.validateUsername(username: self.username)
                self.checkBalance()
            }
            .store(in: &cancellableBag)
    }

    /// Schedule a one-shot revalidation at the current snapshot's
    /// `readyAt` (+1 s of slack) so the `.maturing` hint flips to a
    /// selectable Shielded option without further user input.
    private func armShieldedMaturityRevalidation() {
        shieldedMaturityRevalidationTask?.cancel()
        shieldedMaturityRevalidationTask = nil
        guard case .maturing(let readyAt) = shieldedReadiness?.state else { return }
        let delay = readyAt.timeIntervalSinceNow
        guard delay > 0 else { return }
        shieldedMaturityRevalidationTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((delay + 1) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.refreshShieldedReadinessSnapshots()
            self.validateUsername(username: self.username)
            self.checkBalance()
        }
    }

    /// Refresh the persistence-backed pieces of validation state. This runs
    /// on screen entry and wallet-state events, never from the username input
    /// publisher, keeping the keyboard path free of SwiftData fetches.
    private func refreshWalletBackedValidationState() {
        refreshPlatformFundingCandidates()
        refreshShieldedReadinessSnapshots()
        refreshRegistrationRecoverySnapshot()
    }

    private func refreshPlatformFundingCandidates() {
        platformFundingCandidates =
            (try? PlatformPaymentIdentityFundingPolicy.currentCandidates()) ?? []
    }

    private func refreshShieldedReadinessSnapshots() {
        // Keep the last good snapshot when `evaluate` declines: publishing nil
        // takes Shielded out of the funding picker, and `contestedReadiness()`
        // is the only thing that would put it back.
        if let snapshot = ShieldedIdentityFundingReadiness.shared.evaluate(
            requiredCredits: ShieldedIdentityFundingReadiness.contestedDenominationCredits) {
            contestedShieldedReadiness = snapshot
        }
        refreshShieldedTopUpCapacity()
    }

    /// Contested-denomination readiness, evaluated lazily while the cache is
    /// empty. `evaluate` returns nil until `SwiftDashSDKHost` has a wallet and
    /// a model container, so a screen entered before the host is up would
    /// otherwise show no Shielded option for the whole visit — the refresh
    /// callers all fire before or at appear, and none of them run again on the
    /// typing path. The standard denomination has no equivalent problem: it
    /// reads `ShieldedIdentityFundingReadiness.shared.standardSnapshot`, which
    /// the service itself keeps current.
    ///
    /// A cached `.maturing` past its ready time is evaluated again: the
    /// maturity alarm is armed only for the name being typed, so a contested
    /// snapshot cached while a standard name was typed has none.
    private func contestedReadiness() -> ShieldedIdentityFundingReadiness.Snapshot? {
        if let contestedShieldedReadiness, !Self.isPastReadyTime(contestedShieldedReadiness.state, now: Date()) {
            return contestedShieldedReadiness
        }
        refreshShieldedReadinessSnapshots()
        return contestedShieldedReadiness
    }

    /// A `.maturing` state whose ready time has come: its notes may be
    /// spendable now, and the state no longer says so.
    nonisolated static func isPastReadyTime(_ state: ShieldedIdentityFundingReadiness.State, now: Date) -> Bool {
        guard case .maturing(let readyAt) = state else { return false }
        return readyAt <= now
    }

    private func refreshRegistrationRecoverySnapshot() {
        let snapshot = DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
        isIdentityLoading = snapshot.isLoading
        // An invitation never finishes another registration: the coordinator
        // finishes only the invitation's own identity, so the form offers no
        // recovery of its own (no banner, no "Finish registration").
        registrationRecovery = isInvitationMode
            ? .none
            : DWIdentityRegistrationCoordinator.shared.registrationRecovery()
        existingIdentityCredits = snapshot.hasIdentity && !isInvitationMode
            ? (snapshot.balanceCredits ?? 0)
            : nil
    }

    /// Platform Payment can cover `duffs`, with the fee of a new identity's
    /// keys, or of a top-up when the wallet has an identity. Nothing to cover
    /// always can: the planner would otherwise demand a fee-source address for
    /// a zero spend.
    private func canFundFromPlatform(_ duffs: UInt64) -> Bool {
        duffs == 0 || PlatformPaymentIdentityFundingPolicy.canFund(
            candidates: platformFundingCandidates,
            fundingDuffs: duffs,
            feeReserveCredits: existingIdentityCredits == nil
                ? NewIdentityFeeReserve.shared.credits
                : PlatformPaymentIdentityFundingPolicy.feeHeadroomCredits)
    }

    /// Update only the requirement-dependent picker flags while typing. The
    /// formatted balances and fixed recommendation are refreshed when their
    /// backing wallet values actually change.
    private func updateCurrentFundingEligibility(
        coreEligible: Bool,
        platformEligible: Bool
    ) {
        if hasMinimumRequiredCoreBalance != coreEligible {
            hasMinimumRequiredCoreBalance = coreEligible
        }
        if hasMinimumRequiredPlatformBalance != platformEligible {
            hasMinimumRequiredPlatformBalance = platformEligible
        }
        let transparentlyFunded = coreEligible || platformEligible
        if hasMinimumRequiredBalance != transparentlyFunded {
            hasMinimumRequiredBalance = transparentlyFunded
        }
    }

    private func checkBalance() {
        let balance = coreSpendableDuffs
        let platformDuffs = SwiftDashSDKWalletState.shared.platformPaymentCreditsAsDuffs
        let requiredDuffs = transparentRequiredDuffs
        self.balance = balance.dashAmount.formattedDashAmountWithoutCurrencySymbol
        self.platformPaymentBalance = platformDuffs.dashAmount.formattedDashAmountWithoutCurrencySymbol
        // These flags drive the actual funding-source picker. They must
        // follow the current name's cost, otherwise a Core/Platform
        // balance that covers 0.03 DASH but not a contested name's
        // cost is still offered and fails only inside the SDK.
        updateCurrentFundingEligibility(
            coreEligible: balance >= requiredDuffs,
            platformEligible: canFundFromPlatform(requiredDuffs))
        // `hasMinimumRequiredBalance` stays as the legacy OR view —
        // any pre-PR-5 consumer (banner gate, etc.) keeps seeing
        // "user has enough to register" without caring about source, Platform
        // included in either mode. The contested-cost caption below counts
        // Platform only where the entry offers it (advanced mode).
        // Judged at what Core or Platform pay for a contested name: the
        // existing identity's top-up, or a new identity's funding. The
        // caption it gates names the dearest route (`recommendedBalance`).
        let contestedCost = existingIdentityTopUpDuffs(isContested: true, nameCount: 1)
            ?? newIdentityFundingDuffs(isContested: true, source: .core)
        hasRecommendedBalance = balance >= contestedCost
            || offersPlatform(covering: contestedCost)
    }
}

// MARK: - TemporaryUsernameFieldModel

/// Input + validation state for a "temporary username" field — the
/// non-contested companion label offered next to a contested submission.
/// One shared implementation for its two surfaces (the signup flow's
/// contested confirmation sheet, and `UsernameRequestStatusScreen`'s
/// register section for an identity already waiting on a vote) so the
/// rules cannot drift: local length/character checks, a
/// must-not-be-contested gate, then a debounced DPNS availability check.
@MainActor
final class TemporaryUsernameFieldModel: ObservableObject {
    /// The companion label as typed. Bound to the field's `TextInput`;
    /// validated through the throttled pipeline below into `check`.
    @Published var text: String = ""

    /// Validation verdict for `text`. Only `.available` labels are
    /// submittable.
    @Published private(set) var check: Check = .empty

    enum Check: Equatable {
        case empty
        case invalidLength
        case invalidCharacters
        /// The label would itself go to a masternode vote — the whole
        /// point of a temporary username is to avoid that.
        case stillContested
        case checking
        case available
        case taken
        case error
    }

    var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Complement of the characters a DPNS label may contain. Shared
    /// with `CreateUsernameViewModel`'s main-field validation — one
    /// definition for the same rule.
    nonisolated static let illegalCharacters =
        CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-").inverted

    /// In-flight DPNS availability check — cancelled and replaced on
    /// every input change, like `CreateUsernameViewModel`'s
    /// `availabilityCheckTask` for the main field.
    private var availabilityTask: Task<Void, Never>?

    /// The trimmed label the current `check` belongs to (in flight or
    /// settled) — same role as the main field's `availabilityCheckLabel`.
    /// Lets `seedSuggestion` validate synchronously without the later
    /// throttled pipeline emission restarting the check for the
    /// unchanged label.
    private var checkLabel: String?

    /// Main label the current `text` was suggested from (or edited
    /// against). A different main label invalidates the companion — a
    /// name derived from an abandoned contested name must not survive
    /// into the next one's prompt.
    private var suggestionBase: String?

    private var cancellableBag = Set<AnyCancellable>()
    private let acceptsOwnedName: Bool

    init(acceptsOwnedName: Bool = false) {
        self.acceptsOwnedName = acceptsOwnedName
        $text
            .throttle(for: .milliseconds(500), scheduler: RunLoop.main, latest: true)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] value in
                self?.validate(value)
            }
            .store(in: &cancellableBag)
    }

    func restoreDraft(_ username: String, for mainLabel: String) {
        suggestionBase = mainLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        text = username
    }

    /// Seed the field with a variant of `mainLabel` that is guaranteed
    /// non-contested: any digit 2–9 in the label takes it out of the
    /// contested character set (`[a-z01-]` after homograph folding), so
    /// `<name>2` always qualifies. Availability is NOT guaranteed — the
    /// normal check runs on it and the user edits if it's taken.
    func seedSuggestion(from mainLabel: String) {
        let base = mainLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return }
        // Keep what the user already typed on a reopened surface — but
        // only when it was typed against THIS main label.
        if suggestionBase == base, !trimmedText.isEmpty {
            validate(text)
            return
        }
        suggestionBase = base
        var suggestion = base
        if suggestion.count >= DW_MAX_USERNAME_LENGTH {
            suggestion = String(suggestion.prefix(Int(DW_MAX_USERNAME_LENGTH) - 1))
        }
        text = suggestion + "2"
        // Validate synchronously so the rule row + submit button don't
        // sit blank/disabled through the pipeline's 500 ms throttle; the
        // later emission for the same label no-ops via `checkLabel`.
        validate(text)
    }

    /// Local rules + non-contested gate + debounced DPNS availability.
    /// Mirrors `CreateUsernameViewModel.validateUsername`'s structure,
    /// but as a single verdict enum — the surfaces show one rule row.
    private func validate(_ raw: String) {
        let label = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Same label as the existing check state → keep it (a settled
        // verdict stays settled, an in-flight `.checking` keeps its
        // task) instead of resetting and re-querying. `.error` retries,
        // as for the main field.
        if label == checkLabel, check != .error {
            return
        }
        availabilityTask?.cancel()
        checkLabel = label
        guard !label.isEmpty else {
            check = .empty
            return
        }
        guard label.count >= DW_MIN_USERNAME_LENGTH && label.count <= DW_MAX_USERNAME_LENGTH else {
            check = .invalidLength
            return
        }
        guard label.rangeOfCharacter(from: Self.illegalCharacters) == nil,
              label.first != "-", label.last != "-" else {
            check = .invalidCharacters
            return
        }
        guard !DWContestedNameStatusService.isContestedLabel(label) else {
            check = .stillContested
            return
        }
        check = .checking
        availabilityTask = Task { [weak self] in
            // Same debounce as the main field's availability check
            // (the legacy VALIDATION_DEBOUNCE_DELAY).
            do { try await Task.sleep(nanoseconds: 400_000_000) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            let walletId = SwiftDashSDKHost.shared.wallet?.walletId
            let network = SwiftDashSDKHost.shared.runningNetwork
            let verdict: Check
            do {
                if self.acceptsOwnedName,
                   let identityId = DWCurrentUserIdentityInfo.shared.refreshedSnapshot().identityId,
                   let wallet = SwiftDashSDKHost.shared.wallet {
                    // The create/recovery coordinator reconciles an owned
                    // companion instead of trying to register it again.
                    _ = try await DWIdentityRegistrationCoordinator.shared.registrationNameState(
                        label, identityId: identityId, wallet: wallet)
                    verdict = .available
                } else {
                    let available = try await DWIdentityRegistrationCoordinator.shared
                        .dpnsCheckAvailability(label)
                    verdict = available ? .available : .taken
                }
            } catch DWIdentityRegistrationCoordinator.CoordinatorError.usernameUnavailable {
                verdict = .taken
            } catch {
                verdict = .error
            }
            // Drop stale results — the field or wallet changed during the RPC.
            guard !Task.isCancelled, self.trimmedText == label,
                  SwiftDashSDKHost.shared.wallet?.walletId == walletId,
                  SwiftDashSDKHost.shared.runningNetwork == network,
                  WalletEnvironment.network == network else { return }
            self.check = verdict
        }
    }
}
