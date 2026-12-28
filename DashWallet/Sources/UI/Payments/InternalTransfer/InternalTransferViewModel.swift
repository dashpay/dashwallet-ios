//
//  InternalTransferViewModel.swift
//  DashWallet
//

import Combine
import Foundation
import SwiftDashSDK
import SwiftUI

enum InternalTransferUnit: String {
    case dash
    case fiat
}

/// Every balance-to-balance route the transfer engine can execute. The
/// canonical read for validation, fees, and execution — derived from the
/// current explicit (from, to) pair, whether the screen is standalone or
/// its destination is pinned by the receive sheet host.
enum InternalTransferRoute: Equatable {
    /// BIP44 UTXOs → asset lock → Type 18 shield.
    case coreToShielded
    /// DIP-17 credits → Type 15 shield.
    case platformToShielded
    /// Orchard notes → L1 transparent payout.
    case shieldedToCore
    /// Orchard notes → DIP-17 credits (unshield).
    case shieldedToPlatform
    /// BIP44 UTXOs → asset lock → Platform address credits (funding type 4).
    case coreToPlatform
    /// Address-credit withdrawal of a chosen amount → L1 payout.
    case platformToCore

    /// The balance this route spends from — the one an insufficient-funds
    /// message has to name, and the one Max draws its ceiling from.
    var source: ChainNetwork {
        switch self {
        case .coreToShielded, .coreToPlatform: return .core
        case .platformToShielded, .platformToCore: return .platform
        case .shieldedToCore, .shieldedToPlatform: return .shielded
        }
    }

    /// Whether executing this route builds an Orchard (Halo 2) proof.
    var buildsOrchardProof: Bool {
        switch self {
        case .coreToShielded, .platformToShielded, .shieldedToCore, .shieldedToPlatform: return true
        case .coreToPlatform, .platformToCore: return false
        }
    }
}

/// Where an internal transfer delivers. The FROM side is a `ChainNetwork`
/// balance; the DashPay identity's credit balance is additionally reachable
/// as a destination. Identity credits are the fuel for Platform state
/// transitions, not a fourth spendable balance, so `ChainNetwork` and
/// `InternalTransferRoute` never learn about it — an identity transfer is
/// executed by the identity top-up, not by a balance-to-balance route.
enum TransferDestination: Equatable, Hashable {
    case balance(ChainNetwork)
    case identity
}

/// Where an internal transfer draws from. The mirror of `TransferDestination`
/// — the identity's credit balance is spendable as well as fundable, through
/// its own state transition rather than through an `InternalTransferRoute`.
enum TransferSource: Equatable, Hashable {
    case balance(ChainNetwork)
    case identity
}

/// Where identity credits can land in ONE state transition.
///
/// Shielded has no case on purpose: nothing moves credits from an identity
/// straight into the Orchard pool. Reaching it means withdrawing here first
/// and shielding after, which is two user-visible transfers, not this one.
enum IdentityWithdrawalTarget: CaseIterable, Equatable, Hashable {
    /// IdentityCreditWithdrawal → the wallet's own Core receive address.
    case transparent
    /// Credit transfer → the wallet's own Platform receive address.
    case platform

    /// `nil` for `.shielded`, the balance no single transition reaches.
    init?(_ network: ChainNetwork) {
        switch network {
        case .core: self = .transparent
        case .platform: self = .platform
        case .shielded: return nil
        }
    }

    var network: ChainNetwork {
        switch self {
        case .transparent: return .core
        case .platform: return .platform
        }
    }
}

/// Confirm-sheet input for the Identity destination: the identity being
/// topped up and the balance the top-up spends.
struct IdentityTopUpTransfer: Equatable {
    let identityId: Data
    let source: ChainNetwork
}

/// Confirm-sheet input for the Identity source: the identity being drawn
/// down and where its credits land.
struct IdentityWithdrawalTransfer: Equatable {
    let identityId: Data
    let target: IdentityWithdrawalTarget
}

/// Shared Type-18 amount boundary for Core → Shielded transfers.
///
/// The pool fee rides ON TOP of the typed amount: the app locks
/// `amount + pool fee`, the SDK derives `shield_amount = lock − pool_fee`,
/// so the recipient receives the full typed amount (plus a sub-duff rounding
/// remainder in their favor) and the consensus surplus stays zero. Keep the
/// estimator here as the one source of truth for amount validation and both
/// transfer confirmation screens.
@MainActor
enum CoreToShieldedAmountPolicy {
    /// Asset-lock processing base cost folded into a ShieldFromAssetLock
    /// pool fee on top of `compute_minimum_shielded_fee`. Mirrors Rust
    /// `required_asset_lock_duff_balance_for_processing_start_for_address_funding`
    /// (50_000 duffs) × 1000 credits/duff.
    nonisolated static let assetLockBaseCostCredits: UInt64 = 50_000_000

    /// Estimated on every read, not cached: the fee follows the running
    /// manager's protocol version, which differs between networks (see
    /// `SwiftDashSDKHost.platformVersion(for:)`) and rises in place on an
    /// auto-detected network once a proof shows a newer one. The estimate is a
    /// local computation in the SDK with no network round-trip, read per
    /// render like `CoreToPlatformAmountPolicy.currentReserveCredits`.
    static var poolFeeCredits: UInt64? {
        poolFeeCredits(addingBaseCostTo: try? SwiftDashSDKHost.shared.manager?.estimateShieldedFee(
            kind: .transfer,
            numActions: 2))
    }

    /// A ShieldFromAssetLock pool fee from the shielded fee for the fixed
    /// `(transfer, 2)` shape: that fee plus the asset-lock base cost; nil
    /// when there is no estimate or the sum overflows, so callers fail closed.
    nonisolated static func poolFeeCredits(addingBaseCostTo shieldedFeeCredits: UInt64?) -> UInt64? {
        guard let shieldedFeeCredits else { return nil }
        let (total, overflow) = shieldedFeeCredits.addingReportingOverflow(assetLockBaseCostCredits)
        return overflow ? nil : total
    }

    /// Pool fee in whole duffs, rounded UP so a duff-denominated lock always
    /// covers the full credit-denominated fee.
    nonisolated static func poolFeeDuffs(poolFeeCredits: UInt64) -> UInt64 {
        poolFeeCredits / 1000 + (poolFeeCredits.isMultiple(of: 1000) ? 0 : 1)
    }

    /// Current pool fee in duffs; `nil` while the estimate is unavailable —
    /// callers fail closed.
    static var currentPoolFeeDuffs: UInt64? {
        poolFeeCredits.map(poolFeeDuffs(poolFeeCredits:))
    }

    /// Fee-on-top L1 lock value that delivers exactly `amountDuffs` to the
    /// shielded recipient (plus <1000 credits of round-up remainder, in the
    /// user's favor). `nil` on UInt64 overflow — callers fail closed.
    static func lockValueDuffs(forAmountDuffs amountDuffs: UInt64, poolFeeCredits: UInt64) -> UInt64? {
        let (total, overflow) = amountDuffs.addingReportingOverflow(
            poolFeeDuffs(poolFeeCredits: poolFeeCredits))
        return overflow ? nil : total
    }
}

/// Shared fee-on-top amount boundary for Core → Platform address topups,
/// sized from DPP's static minimum-required address-funding fee.
///
/// The app submits two Platform outputs: an explicit recipient amount and a
/// sender-owned remainder/change output. The reserve rides on top of the typed
/// amount in the L1 asset lock; Rust deducts the actual Platform fee from the
/// remainder, so the recipient receives exactly the requested amount and any
/// unused reserve remains in the sender's Platform balance.
enum CoreToPlatformAmountPolicy {
    static let addressFundingInputCount = 0
    static let addressFundingOutputCount = 2

    @MainActor static var currentReserveCredits: UInt64? {
        try? SwiftDashSDKHost.shared.manager?.estimateAddressFundingFee(
            inputCount: addressFundingInputCount,
            outputCount: addressFundingOutputCount)
    }

    @MainActor static var currentReserveDuffs: UInt64? {
        currentReserveCredits.map(reserveDuffs(reserveCredits:))
    }

    /// Funding reserve (duffs) the lock carries on top of `amountDuffs`,
    /// rounded UP so a duff-denominated lock always covers the
    /// credit-denominated minimum fee. `nil` when `amountDuffs` cannot be
    /// represented as credits.
    static func reserveDuffs(
        forAmountDuffs amountDuffs: UInt64,
        reserveCredits: UInt64
    ) -> UInt64? {
        let amountCredits = amountDuffs.multipliedReportingOverflow(by: 1000)
        guard !amountCredits.overflow else { return nil }
        return reserveDuffs(reserveCredits: reserveCredits)
    }

    nonisolated static func reserveDuffs(reserveCredits: UInt64) -> UInt64 {
        reserveCredits / 1000 + (reserveCredits.isMultiple(of: 1000) ? 0 : 1)
    }

    /// Fee-on-top L1 lock value: amount + static reserve. `nil` on overflow
    /// — callers fail closed.
    static func lockValueDuffs(
        forAmountDuffs amountDuffs: UInt64,
        reserveCredits: UInt64
    ) -> UInt64? {
        guard let reserve = reserveDuffs(
            forAmountDuffs: amountDuffs,
            reserveCredits: reserveCredits)
        else { return nil }
        let (total, overflow) = amountDuffs.addingReportingOverflow(reserve)
        return overflow ? nil : total
    }

    /// Largest topup amount the spendable balance can fund: the whole
    /// spendable envelope goes into the lock, minus the rounded-up reserve,
    /// capped at the largest amount `lockValueDuffs` accepts — beyond that
    /// the duffs→credits conversion overflows and Continue would fail
    /// closed on an amount Max itself filled.
    static func maxAmountDuffs(
        spendableDuffs: UInt64,
        reserveCredits: UInt64
    ) -> UInt64 {
        let reserveDuffs = reserveDuffs(reserveCredits: reserveCredits)
        guard spendableDuffs > reserveDuffs else { return 0 }
        return min(spendableDuffs - reserveDuffs, UInt64.max / 1000)
    }

    /// What actually STAYS in the Core balance after a Max fill executes:
    /// the total balance minus the executed lock (amount + reserve). The
    /// reserve itself leaves Core inside the asset lock, so it must never
    /// be described as held back. `nil` when nothing stays behind (or on
    /// overflow) — callers show no held-back notice.
    static func maxHeldBackDuffs(
        coreBalanceDuffs: UInt64,
        maxAmountDuffs: UInt64,
        reserveCredits: UInt64
    ) -> UInt64? {
        guard let lockDuffs = lockValueDuffs(
            forAmountDuffs: maxAmountDuffs,
            reserveCredits: reserveCredits),
              coreBalanceDuffs > lockDuffs
        else { return nil }
        return coreBalanceDuffs - lockDuffs
    }
}

/// Shared affordability boundary for every transfer route, whichever balance
/// it spends.
///
/// A spend debits both the requested amount and a route-specific fee/selection
/// reserve. Keeping the calculation here makes the inline validation, the
/// Continue gate, and the Max amount describe the same spendable envelope, and
/// makes every "you don't have that much" line read the same way.
enum TransferSpendAmountPolicy {
    static func spendableCredits(
        balanceCredits: UInt64,
        feeReserveCredits: UInt64
    ) -> UInt64 {
        balanceCredits > feeReserveCredits
            ? balanceCredits - feeReserveCredits
            : 0
    }

    /// Insufficient-balance line for a credit-denominated source (Shielded
    /// notes, DIP-17 Platform credits). `balanceName` is the user-facing name
    /// of the balance being spent, so a three-balance screen says which one is
    /// short. `nil` when the amount fits.
    static func insufficientBalanceMessage(
        balanceName: String,
        requestedCredits: UInt64,
        balanceCredits: UInt64,
        feeReserveCredits: UInt64
    ) -> String? {
        let spendableCredits = spendableCredits(
            balanceCredits: balanceCredits,
            feeReserveCredits: feeReserveCredits)
        guard requestedCredits > spendableCredits else { return nil }

        // The amount input supports duff precision, so report the largest
        // value the user can actually enter rather than rounding credits up.
        return message(balanceName: balanceName, spendableDuffs: spendableCredits / 1000)
    }

    /// Insufficient-balance line for a duff-denominated source (the BIP44 Core
    /// balance). `spendableDuffs` is the route's real ceiling, fee reserve
    /// already deducted.
    static func insufficientBalanceMessage(
        balanceName: String,
        requestedDuffs: UInt64,
        spendableDuffs: UInt64
    ) -> String? {
        guard requestedDuffs > spendableDuffs else { return nil }
        return message(balanceName: balanceName, spendableDuffs: spendableDuffs)
    }

    /// Short on purpose: it is shown in the amount row, in the slot the
    /// converted figure occupies. Which balance fell short and by how much is
    /// already on screen — the From card carries both.
    private static func message(balanceName: String, spendableDuffs: UInt64) -> String {
        String(
            localized: "Insufficient balance",
            comment: "Transfer amount exceeds the source balance")
    }
}

/// App-facing value copy of the SDK's Platform → Shielded preflight. Keeping
/// the policy below independent from FFI-owned types makes its duff flooring
/// and fail-closed behavior cheap to regression-test.
struct PlatformShieldCapacity: Equatable {
    let canShield: Bool
    let accountBalanceCredits: UInt64
    let usableBalanceCredits: UInt64
    let feeReserveCredits: UInt64
    let maxShieldableCredits: UInt64
    let reason: String?

    init(_ preflight: PlatformWalletManager.ShieldedShieldPreflight) {
        canShield = preflight.canShield
        accountBalanceCredits = preflight.accountBalanceCredits
        usableBalanceCredits = preflight.usableBalanceCredits
        feeReserveCredits = preflight.feeReserveCredits
        maxShieldableCredits = preflight.maxShieldableCredits
        reason = preflight.reason
    }

    init(
        canShield: Bool,
        accountBalanceCredits: UInt64,
        usableBalanceCredits: UInt64,
        feeReserveCredits: UInt64,
        maxShieldableCredits: UInt64,
        reason: String? = nil
    ) {
        self.canShield = canShield
        self.accountBalanceCredits = accountBalanceCredits
        self.usableBalanceCredits = usableBalanceCredits
        self.feeReserveCredits = feeReserveCredits
        self.maxShieldableCredits = maxShieldableCredits
        self.reason = reason
    }
}

enum PlatformShieldAmountPolicy {
    enum PreflightRefreshEvent {
        case balancePublished
        case other
    }

    /// A live Platform rejection proves the cache stale. While waiting for the
    /// requested sync, route/Max events must not immediately read that same
    /// cache again; only a balance publication re-arms preflight.
    static func shouldRefreshPreflight(
        after event: PreflightRefreshEvent,
        awaitingPlatformResync: Bool
    ) -> Bool {
        guard awaitingPlatformResync else { return true }
        if case .balancePublished = event { return true }
        return false
    }

    /// Cache freshness is independent of the currently displayed route. A
    /// Platform balance publication completes the wait even if the user has
    /// navigated elsewhere before the sync finishes.
    static func awaitingPlatformResync(
        current: Bool,
        after event: PreflightRefreshEvent
    ) -> Bool {
        if case .balancePublished = event { return false }
        return current
    }

    /// Max is the explicit escape hatch while a live rejection waits for a
    /// fresh Platform publication. At most one retry task may own `syncNow`;
    /// when it finishes without a publication, another tap may retry.
    static func shouldStartManualResync(
        awaitingPlatformResync: Bool,
        retryInFlight: Bool
    ) -> Bool {
        awaitingPlatformResync && !retryInFlight
    }

    /// Amount input and confirmation are duff-denominated, so never round an
    /// SDK credit ceiling up to an amount the transition cannot select.
    static func maximumDuffs(capacity: PlatformShieldCapacity) -> UInt64 {
        guard capacity.canShield else { return 0 }
        return capacity.maxShieldableCredits / 1000
    }

    /// Why Max filled in nothing: `empty` when no address of the account holds
    /// credits, of either type, `headroom` when they hold too little to move.
    static func maxUnavailableMessage(
        capacity: PlatformShieldCapacity, headroom: String, empty: String
    ) -> String {
        capacity.accountBalanceCredits > 0 ? headroom : empty
    }

    /// Unknown/loading/failed preflight is deliberately unaffordable. The SDK
    /// preflight is the sole authority; the aggregate Platform balance is not.
    static func canSubmit(
        requestedCredits: UInt64,
        capacity: PlatformShieldCapacity?
    ) -> Bool {
        guard requestedCredits > 0,
              let capacity,
              capacity.canShield
        else { return false }
        return requestedCredits <= capacity.maxShieldableCredits
    }

    /// The fee a confirmation of `requestedCredits` shows and is held to: the
    /// reserve the SDK keeps on the paying address for the largest shield of
    /// the account, so the most it budgets for a smaller one. The SDK has no
    /// quote for a single amount. `nil` when the amount cannot be shielded.
    static func feeLimitCredits(
        requestedCredits: UInt64,
        capacity: PlatformShieldCapacity?
    ) -> UInt64? {
        guard canSubmit(requestedCredits: requestedCredits, capacity: capacity) else { return nil }
        return capacity?.feeReserveCredits
    }

    /// A refreshed capacity may rewrite only an amount explicitly derived from
    /// Max. Manually entered text must remain untouched for the user to review.
    static func amountAfterCapacityChange(
        currentDuffs: UInt64,
        wasMaxDerived: Bool,
        maxShieldableCredits: UInt64?
    ) -> UInt64 {
        guard wasMaxDerived, let maxShieldableCredits else {
            return currentDuffs
        }
        return maxShieldableCredits / 1000
    }
}

@MainActor
final class InternalTransferViewModel: ObservableObject {

    private var isApplyingMax = false
    /// Set while a unit switch re-renders the amount.
    private var isConvertingUnit = false
    @Published var amountText: String = "0" {
        didSet {
            // Only the user's edit ends a hand-off (their Max tap ends it in
            // `fillMaxFromWallet`): Max re-applied after a quote or a
            // balance publication, the amount re-rendered in the other unit,
            // or a kept form cleared at the hand-off is not a new entry.
            if !isApplyingMax, !isConvertingUnit, !isClearingKeptForm, amountText != oldValue {
                endTransferHandOff()
            }
            warmShieldedProverIfNeeded()
            guard !isApplyingMax else { return }
            clearMaxSelection()
        }
    }
    @Published private(set) var isFullShieldedSweep = false
    /// Core → Shielded Max: status, estimate and recovery live in the shared
    /// controller; this form forwards and applies estimates to its amount.
    private(set) lazy var coreDrainMax = CoreShieldedDrainMaxController(dependencies: .init(
        insufficientFundsMessage: { [weak self] in
            guard let self else { return "" }
            return Self.coreDrainInsufficientFundsMessage(
                coreSpendableDuffs: self.coreSpendableDuffs, coreBalanceDuffs: self.coreBalanceDuffs)
        },
        applyEstimate: { [weak self] duffs in
            guard let self else { return }
            self.isApplyingMax = true
            self.applyMaxAmountText(duffs ?? 0)
            self.isApplyingMax = false
        },
        onContextChanged: { [weak self] in
            guard let self else { return }
            self.clearMaxSelection()
            self.amountText = "0"
        },
        completionMessage: { recipient in
            // An external drain started on Send can be found here too; it did
            // not land in this wallet's Shielded balance.
            recipient?.isExternal == false
                ? String(localized: "Transfer completed. Your funds are now in Shielded.",
                    comment: "Internal transfer: message after an interrupted transfer of all Core funds finished; Shielded is the name of the private balance.")
                : String(localized: "The pending Max transfer completed.", comment: "Send: Core drain recovery success")
        }))
    private var coreDrainMaxCancellable: AnyCancellable?

    var isCoreShieldedDrain: Bool { coreDrainMax.isActive }
    var isCoreDrainLoading: Bool { coreDrainMax.isLoading }
    var coreShieldedDrainConfirmation: CoreShieldedDrainConfirmation? { coreDrainMax.confirmation }
    var coreDrainPending: Bool { coreDrainMax.isPending }
    var coreDrainCompleted: Bool { coreDrainMax.isCompleted }

    var coreDrainDashDisplay: String? {
        guard isCoreShieldedDrain else { return nil }
        return CoreShieldedDrainDisplay.dashAmount(
            estimatedRecipientCredits: coreShieldedDrainConfirmation?.estimatedRecipientCredits)
    }

    var coreDrainFiatDisplay: String? {
        guard isCoreShieldedDrain else { return nil }
        return CoreShieldedDrainDisplay.fiatAmount(
            estimatedRecipientCredits: coreShieldedDrainConfirmation?.estimatedRecipientCredits,
            dashAmount: parsedDashAmount, currency: fiatCurrencyCode)
    }

    var canShowTransferPreview: Bool {
        canContinue && (!isCoreShieldedDrain || coreShieldedDrainConfirmation?.estimatedRecipientCredits != nil)
    }

    var coreDrainEstimateNotice: String? { coreDrainMax.estimateNotice }
    var coreDrainCompletionNotice: String? { coreDrainMax.completionNotice }
    var coreDrainActionTitle: String? { coreDrainMax.actionTitle }

    @discardableResult
    func performCoreDrainAction() -> Task<Void, Never>? {
        coreDrainMax.performAction()
    }

    /// The drain found nothing to move. With nothing spendable at all, the
    /// precise reason (still confirming, or only mixed coins) is the shared
    /// Core Max explanation, not the fees. Shared by both Max screens.
    static func coreDrainInsufficientFundsMessage(coreSpendableDuffs: UInt64, coreBalanceDuffs: UInt64) -> String {
        guard coreSpendableDuffs == 0 else {
            return String(localized: "Available funds do not cover the transfer fees.",
                comment: "Internal transfer › Max: error when the funds that can be spent are not enough to pay the transfer's fees.")
        }
        return coreZeroMaxMessage(
            totalDuffs: coreBalanceDuffs,
            confirmedSpendableDuffs: SwiftDashSDKWalletState.shared.balance?.spendable ?? 0,
            excludedFromPoolDuffs: SwiftDashSDKWalletState.shared.excludedFromSendPoolDuffs)
    }

    /// Why Max could not produce an amount, is still resolving one, or has
    /// an estimate to explain. Estimates are shown separately from errors.
    /// A Core drain's notice comes from its controller while one is set.
    var maxNotice: String? { coreDrainMax.notice ?? routeMaxNotice }
    @Published private var routeMaxNotice: String?
    /// Exact duff amount selected by Max. Fiat text is presentation-only and
    /// may round to two decimals, so reparsing it must never move the transfer
    /// above (or below) the source's real spendable ceiling.
    private var maxAmountDuffs: UInt64?
    private var shieldedSweepAmountCredits: UInt64?
    private var isPlatformShieldMaxDerived = false
    private var isPlatformShieldMaxQueued = false
    private var hasPlatformShieldCapacityChangeNotice = false
    @Published var unit: InternalTransferUnit = .dash {
        didSet {
            guard oldValue != unit else { return }
            if isCoreShieldedDrain && maxAmountDuffs == nil { return }
            if let maxAmountDuffs {
                isApplyingMax = true
                defer { isApplyingMax = false }
                applyMaxAmountText(maxAmountDuffs)
            } else {
                // The same amount in the other unit: not a new entry.
                isConvertingUnit = true
                defer { isConvertingUnit = false }
                convertAmountText(from: oldValue, to: unit)
            }
        }
    }

    /// Standalone screen's selected source balance. Defaults to `.core`
    /// because most users have BIP44 funds before they have Platform or
    /// Shielded balance.
    @Published var source: ChainNetwork = .core {
        didSet { guard oldValue != source else { return }; routeEndpointDidChange() }
    }

    /// Fixed destination when this VM drives the receive sheet's embedded
    /// form: the balance being received into. `nil` = the standalone form.
    @Published private(set) var receiveTarget: ChainNetwork? = nil {
        didSet { guard oldValue != receiveTarget else { return }; routeEndpointDidChange() }
    }

    /// The selected To balance of the standalone screen.
    @Published var sendTarget: ChainNetwork = .shielded {
        didSet { guard oldValue != sendTarget else { return }; routeEndpointDidChange() }
    }

    /// The source balance picked on the receive sheet's From rows. Only
    /// meaningful while `receiveTarget` is set.
    @Published var receiveSource: ChainNetwork = .shielded {
        didSet { guard oldValue != receiveSource else { return }; routeEndpointDidChange() }
    }

    /// True while the standalone destination is the DashPay identity rather
    /// than a balance. An overlay on the balance-route state: `source` stays
    /// the spendable FROM balance, `route` keeps meaning balance-to-balance
    /// and is not consulted while this is set — validation, Continue and
    /// execution go through the identity top-up path instead. Standalone
    /// only; the receive-pinned variant stays balance-to-balance.
    @Published private(set) var isIdentityDestination = false {
        didSet { guard oldValue != isIdentityDestination else { return }; routeEndpointDidChange() }
    }

    /// Standalone screen: the FROM side is the identity's credit balance
    /// rather than `source`. Mutually exclusive with `isIdentityDestination`
    /// — an identity cannot fund itself. While set, `route` is a stale
    /// balance pair and only `identityWithdrawalTransfer` describes the
    /// transfer, exactly as with the destination overlay.
    @Published private(set) var isIdentitySource = false {
        didSet { guard oldValue != isIdentitySource else { return }; routeEndpointDidChange() }
    }

    /// The 32-byte id of the identity a transfer would top up, loaded when
    /// the Identity destination is selected. `nil` when the wallet has no
    /// registered identity — affordability then fails closed with an
    /// explanatory message instead of offering a transfer with nowhere to go.
    /// Whether Platform and the identity are reachable endpoints at all.
    ///
    /// Advanced mode is what admits them; without it a transfer is Transparent
    /// to Shielded and back, which is the pair an ordinary user is offered.
    ///
    /// Published rather than read at each use: the switch lives in Settings and
    /// can be flipped while this screen is on display, and a view that read the
    /// flag once would keep offering an endpoint the transfer can no longer
    /// reach. `advancedModeDidChange` is the announcement it exists for.
    @Published private(set) var isAdvancedMode = DWGlobalOptions.sharedInstance().advancedModeEnabled

    @Published private(set) var identityId: Data?

    /// The identity's own credit balance for the destination card (credits,
    /// 1000 per duff). The cached value is reconciled through the shared
    /// network refresh before it can be used for an identity withdrawal.
    @Published private(set) var identityBalanceCredits: UInt64 = 0
    @Published private(set) var isIdentityBalanceRefreshing = false
    private var identityBalanceRefreshTask: Task<Void, Never>?

    /// Ceiling (duffs) for an identity top-up funded from the Platform
    /// balance, per the funding policy
    /// (`PlatformPaymentIdentityFundingPolicy.maxFundableDuffs`). `nil`
    /// while the candidates are unread — affordability fails closed. Cached
    /// because reading candidates is a SwiftData fetch: refreshed on
    /// destination changes and Platform balance publications, not per
    /// keystroke.
    @Published private(set) var platformIdentityFundableDuffs: UInt64?

    /// The SDK's range for a Platform → Core withdrawal, asked with one
    /// credit (`PlatformWithdrawalAmountPolicy.maxProbeCredits`) for the
    /// maximum it carries: Max fills from it. Whether the amount on screen
    /// can be withdrawn is `withdrawalAmountState`'s call, not this one's.
    @Published private(set) var withdrawalMaxProbe: PlatformWithdrawalMaxProbe = .idle
    private var withdrawalPreflightTask: Task<Void, Never>?
    /// The cached balance when the probe was asked; a changed balance asks again.
    private var withdrawalMaxProbeBalance: UInt64?

    /// The SDK's answer about withdrawing the amount on screen (Platform →
    /// Core): whether it can be done, the fee, and the range. Anything but a
    /// positive answer for exactly this amount keeps Continue closed.
    @Published private(set) var withdrawalAmountState: PlatformWithdrawalAmountCheckState = .idle
    private lazy var withdrawalAmountChecker = PlatformWithdrawalAmountChecker(
        preflight: { request in
            try await PlatformWithdrawalAmountCheck.preflight(recipientCredits: request.amountCredits)
        },
        onChange: { [weak self] state in
            guard let self, self.withdrawalAmountState != state else { return }
            self.withdrawalAmountState = state
            if PlatformWithdrawalAmountPolicy.amountAnswerClearsMaxNotice(state: state) {
                self.updateWithdrawalMaxNotice(to: nil)
            }
        })
    /// The line Max put under the amount when it had no Platform → Core
    /// maximum to fill. Kept so the answers that arrive later can take it
    /// down or replace it, and only while it is still the line on screen.
    private var withdrawalMaxNotice: String?

    /// SDK-owned selection capacity for Platform → Shielded. `nil` while a
    /// request is loading or after it fails; both states fail closed rather
    /// than falling back to the aggregate Platform balance.
    @Published private(set) var platformShieldCapacity: PlatformShieldCapacity?
    @Published private(set) var isPlatformShieldPreflightLoading = false
    private var platformShieldPreflightTask: Task<Void, Never>?
    private var platformShieldPreflightGeneration: UInt64 = 0
    private var awaitingPlatformShieldResync = false
    private var platformShieldManualResyncTask: Task<Void, Never>?

    /// Captured by Confirm so a capacity-change response knows whether it may
    /// replace the amount with the newly preflighted Max.
    var platformShieldAmountWasMax: Bool {
        route == .platformToShielded && isPlatformShieldMaxDerived
    }

    /// Pins the route for the receive sheet: a transfer INTO `target`.
    /// The From rows then pick the source among the other two balances.
    func applyReceiveRoute(into target: ChainNetwork) {
        applyingRouteChange {
            receiveTarget = target
            receiveSource = Self.sanitizedSource(into: target, proposed: receiveSource)
        }
    }

    /// Endpoint picks always apply. A pick that collides with the opposite
    /// endpoint moves THAT endpoint to its default instead — the two sides
    /// can never be the same balance.
    func selectStandaloneSource(_ network: ChainNetwork) {
        applyingRouteChange {
            source = network
            sendTarget = Self.sanitizedDestination(from: network, proposed: sendTarget)
        }
    }

    func selectStandaloneTarget(_ network: ChainNetwork) {
        applyingRouteChange {
            sendTarget = network
            source = Self.sanitizedSource(into: network, proposed: source)
        }
    }

    /// Destination-typed standalone pick: a balance keeps the pre-existing
    /// endpoint behavior; Identity overlays it without moving the source —
    /// every balance is a valid FROM for a top-up, so there is nothing to
    /// sanitise away from.
    func selectStandaloneDestination(_ destination: TransferDestination) {
        applyingRouteChange {
            switch destination {
            case .balance(let network):
                isIdentityDestination = false
                // With the identity on the FROM side, `source` is not in play
                // and `selectStandaloneTarget`'s collision sanitising would
                // move a balance the transfer never touches.
                if isIdentitySource {
                    sendTarget = network
                } else {
                    selectStandaloneTarget(network)
                }
            case .identity:
                // An identity cannot fund itself: taking the TO side releases
                // the FROM side back to a balance.
                isIdentitySource = false
                isIdentityDestination = true
                refreshIdentitySnapshot()
            }
        }
    }

    /// Source-typed standalone pick, the mirror of
    /// `selectStandaloneDestination`. Identity releases the destination back
    /// to a balance and moves it off Shielded, which no single transition
    /// reaches from an identity.
    func selectStandaloneSource(_ source: TransferSource) {
        applyingRouteChange {
            switch source {
            case .balance(let network):
                isIdentitySource = false
                if isIdentityDestination {
                    // Top-up mode: every balance is a valid funding source,
                    // and the TO side is the identity, so there is no
                    // collision to sanitise.
                    self.source = network
                } else {
                    selectStandaloneSource(network)
                }
            case .identity:
                isIdentityDestination = false
                isIdentitySource = true
                sendTarget = Self.sanitizedWithdrawalTarget(sendTarget)
                refreshIdentitySnapshot()
            }
        }
    }

    /// The standalone destination as the screen and the confirm flow see it.
    ///
    /// With the identity as the source it is `resolvedWithdrawalTarget`, not
    /// `resolvedSendTarget`: the latter sanitises against `source`, which is
    /// a stale balance while the overlay is on, and would name a target the
    /// transfer does not use.
    var destination: TransferDestination {
        if isIdentityDestination { return .identity }
        if isIdentitySource { return .balance(resolvedWithdrawalTarget.network) }
        return .balance(resolvedSendTarget)
    }

    /// The standalone source as the screen and the confirm flow see it.
    var transferSource: TransferSource {
        isIdentitySource ? .identity : .balance(source)
    }

    /// The TO selection while the identity is the source: `sendTarget`
    /// guarded onto a balance a withdrawal can actually reach.
    var resolvedWithdrawalTarget: IdentityWithdrawalTarget {
        IdentityWithdrawalTarget(Self.sanitizedWithdrawalTarget(sendTarget)) ?? .transparent
    }

    /// Shielded is unreachable from an identity, so it falls back to
    /// Transparent — the target a withdrawal always supports.
    private static func sanitizedWithdrawalTarget(_ proposed: ChainNetwork) -> ChainNetwork {
        IdentityWithdrawalTarget(proposed) == nil ? .core : proposed
    }

    /// Confirm-flow input for the Identity source. `nil` unless the source
    /// is Identity AND an identity exists (`canContinue` has already refused
    /// the transfer otherwise).
    var identityWithdrawalTransfer: IdentityWithdrawalTransfer? {
        guard isIdentitySource, let identityId else { return nil }
        return IdentityWithdrawalTransfer(
            identityId: identityId,
            target: resolvedWithdrawalTarget)
    }

    /// Confirm-sheet input for the Identity destination. `nil` unless the
    /// destination is Identity AND an identity exists (`canContinue` has
    /// already refused the transfer otherwise).
    var identityTopUpTransfer: IdentityTopUpTransfer? {
        guard isIdentityDestination, let identityId else { return nil }
        return IdentityTopUpTransfer(identityId: identityId, source: source)
    }

    /// Whether the two endpoints can trade places.
    ///
    /// False for exactly one pair: Shielded → Identity. Its reverse would be
    /// Identity → Shielded, which no single transition performs, so the
    /// screen shows the static arrow instead of a swap the tap could not
    /// honour. Every other pair reverses into a transfer that exists.
    var canSwapEndpoints: Bool {
        if isIdentitySource { return true }
        if isIdentityDestination { return IdentityWithdrawalTarget(source) != nil }
        return true
    }

    /// Standalone screen: exchange the two endpoints. Assigned directly rather
    /// than through `selectStandaloneSource`/`Target` — those sanitise the
    /// opposite side away from a collision, and a swap can't collide.
    func swapStandaloneEndpoints() {
        guard canSwapEndpoints else { return }

        // Every branch below moves two or three endpoints; the `return`s exit
        // the batch, exactly as they exited the function before.
        applyingRouteChange {
            if isIdentitySource {
                // Withdrawal → top-up: the target balance becomes the funding
                // source. Read the target before clearing the overlay, since
                // `resolvedWithdrawalTarget` is only meaningful while it is on.
                let fundingSource = resolvedWithdrawalTarget.network
                isIdentitySource = false
                isIdentityDestination = true
                source = fundingSource
                refreshIdentitySnapshot()
                return
            }

            if isIdentityDestination {
                // Top-up → withdrawal: the funding balance becomes the payout
                // target. `canSwapEndpoints` has already ruled out Shielded.
                let payoutTarget = source
                isIdentityDestination = false
                isIdentitySource = true
                sendTarget = Self.sanitizedWithdrawalTarget(payoutTarget)
                refreshIdentitySnapshot()
                return
            }

            let newSource = resolvedSendTarget
            let newTarget = source
            source = newSource
            sendTarget = newTarget
        }
    }

    func selectReceiveSource(_ network: ChainNetwork) {
        guard let receiveTarget else { return }
        receiveSource = Self.sanitizedSource(into: receiveTarget, proposed: network)
    }

    /// The To selection the pickers display: `sendTarget` guarded against
    /// ever equaling the active From — always the same endpoint `route`
    /// executes, so a radio can't highlight a balance the transfer won't use.
    var resolvedSendTarget: ChainNetwork {
        Self.sanitizedDestination(from: source, proposed: sendTarget)
    }

    /// The From selection the receive sheet's pickers display, guarded
    /// against equaling the pinned destination.
    var resolvedReceiveSource: ChainNetwork {
        guard let receiveTarget else { return receiveSource }
        return Self.sanitizedSource(into: receiveTarget, proposed: receiveSource)
    }

    /// The canonical route for validation/fees/execution.
    var route: InternalTransferRoute {
        if let target = receiveTarget {
            return Self.route(
                from: Self.sanitizedSource(into: target, proposed: receiveSource),
                to: target)
        }
        return Self.route(
            from: source,
            to: Self.sanitizedDestination(from: source, proposed: sendTarget))
    }

    /// The balances a transfer may touch right now.
    var availableNetworks: [ChainNetwork] {
        isAdvancedMode ? ChainNetwork.allCases : [.core, .shielded]
    }

    /// The identity is a Platform surface, so it comes and goes with the rest
    /// of them rather than having a rule of its own.
    var offersIdentityEndpoints: Bool { isAdvancedMode }

    /// Pull every endpoint back inside what the mode now allows.
    ///
    /// Only ever narrows. Turning the mode ON leaves the current pair alone —
    /// it was already legal — while turning it OFF has to move a selection that
    /// has just become unreachable, or the screen would sit on a route it is no
    /// longer allowed to execute.
    ///
    /// The pinned variant (`receiveTarget`) is deliberately not
    /// touched: it is entered from a balance row that still exists, and
    /// rewriting the endpoint the user tapped would be a different bug.
    private func applyAdvancedMode() {
        isAdvancedMode = DWGlobalOptions.sharedInstance().advancedModeEnabled
        guard !isAdvancedMode else { return }

        // Withdrawing the mode retires both identity overlays and moves every
        // endpoint that was sitting on Platform — up to five in a row, and one
        // recompute each, all but the last against a route the next line
        // replaced.
        applyingRouteChange {
            isIdentitySource = false
            isIdentityDestination = false

            if source == .platform {
                source = .core
            }
            if sendTarget == .platform {
                sendTarget = Self.defaultDestination(for: source)
            }
            if receiveSource == .platform {
                receiveSource = .shielded
            }
        }
    }

    private static func defaultDestination(for source: ChainNetwork) -> ChainNetwork {
        switch source {
        case .core, .platform:
            return .shielded
        case .shielded:
            return .core
        }
    }

    private static func defaultSource(for target: ChainNetwork) -> ChainNetwork {
        switch target {
        case .shielded:
            return .core
        case .core, .platform:
            return .shielded
        }
    }

    private static func sanitizedDestination(from source: ChainNetwork, proposed target: ChainNetwork) -> ChainNetwork {
        source == target ? defaultDestination(for: source) : target
    }

    private static func sanitizedSource(into target: ChainNetwork, proposed source: ChainNetwork) -> ChainNetwork {
        source == target ? defaultSource(for: target) : source
    }

    private static func route(from source: ChainNetwork, to target: ChainNetwork) -> InternalTransferRoute {
        switch (source, target) {
        case (.core, .shielded): return .coreToShielded
        case (.core, .platform): return .coreToPlatform
        case (.platform, .shielded): return .platformToShielded
        case (.platform, .core): return .platformToCore
        case (.shielded, .core): return .shieldedToCore
        case (.shielded, .platform): return .shieldedToPlatform
        case (.core, .core), (.platform, .platform), (.shielded, .shielded):
            return route(from: source, to: defaultDestination(for: source))
        }
    }

    /// Refreshes route-dependent async state. Both Platform-funded routes use
    /// SDK preflights so their UI amount always matches the builder's real
    /// input-selection envelope. While the destination is Identity, `route`
    /// is a stale balance pair, so the route preflights stay down and the
    /// identity ceiling refreshes instead.
    /// True while one user action is moving more than one endpoint.
    private var isApplyingRouteChange = false
    /// Set when an endpoint moved during such an action, so the recompute
    /// runs once at the end instead of once per endpoint.
    private var routeChangeIsPending = false

    /// Every endpoint `didSet` reports here rather than straight to
    /// `routeDidChange`.
    ///
    /// Pinning a route moves two endpoints — the pinned side and the other
    /// side sanitised against it — and each move used to recompute all of the
    /// route-dependent state: the shielded spend ceiling (two SwiftData
    /// fetches plus a run of `estimateShieldedFee` calls across the FFI) and
    /// whichever Platform preflight the route needs. Twice, for one tap, with
    /// the first pass computed against a half-applied route that the second
    /// immediately replaced.
    private func routeEndpointDidChange() {
        guard !isApplyingRouteChange else {
            routeChangeIsPending = true
            return
        }
        routeDidChange()
    }

    /// Applies a multi-endpoint change as one route change.
    private func applyingRouteChange(_ mutate: () -> Void) {
        // Re-entrant callers (a standalone pick made from inside another) must
        // not close the outer batch early.
        guard !isApplyingRouteChange else {
            mutate()
            return
        }
        isApplyingRouteChange = true
        routeChangeIsPending = false
        mutate()
        isApplyingRouteChange = false
        guard routeChangeIsPending else { return }
        routeChangeIsPending = false
        routeDidChange()
    }

    private func routeDidChange() {
        endTransferHandOff()
        clearMaxSelection()
        refreshShieldedSpendCeiling()
        refreshIdentityPlatformCeiling()
        warmShieldedProverIfNeeded()

        // With the identity as the source, no balance route is active at all:
        // `route` is a stale pair, so every route preflight stays down.
        guard !isIdentitySource else {
            withdrawalPreflightTask?.cancel()
            withdrawalPreflightTask = nil
            withdrawalMaxProbe = .idle
            cancelPlatformShieldPreflight()
            return
        }

        if !isIdentityDestination, route == .platformToCore {
            startWithdrawalPreflightIfNeeded()
        } else {
            withdrawalPreflightTask?.cancel()
            withdrawalPreflightTask = nil
            withdrawalMaxProbe = .idle
        }

        if !isIdentityDestination, route == .platformToShielded {
            refreshPlatformShieldPreflight()
        } else {
            cancelPlatformShieldPreflight()
        }

    }

    /// Show the cached identity immediately, then reconcile it before Max or
    /// Continue can spend its balance. The shared refresh owns SDK persistence
    /// and best-effort error handling, just as it does for My Profile.
    private func refreshIdentitySnapshot() {
        #if DEBUG
        if isPreviewInstance { return }
        #endif
        let cached = Self.currentIdentitySnapshot()
        identityId = cached.identityId
        identityBalanceCredits = cached.balanceCredits
        let wallet = SwiftDashSDKHost.shared.wallet
        let network = WalletEnvironment.network
        refreshIdentityBalanceSnapshot(
            refresh: { await DWCurrentUserIdentityInfo.shared.refreshCurrentBalanceFromNetwork() },
            snapshot: {
                guard SwiftDashSDKHost.shared.wallet === wallet,
                      WalletEnvironment.network == network,
                      DWCurrentUserIdentityInfo.shared.identityId == cached.identityId
                else { return nil }
                return Self.currentIdentitySnapshot()
            })
    }

    private static func currentIdentitySnapshot() -> (identityId: Data?, balanceCredits: UInt64) {
        let snapshot = DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
        return (snapshot.identityId, snapshot.balanceCredits ?? 0)
    }

    /// Dependency seam for the asynchronous refresh and its persisted snapshot.
    /// A superseded request cannot publish or clear the newer request's gate.
    @discardableResult
    func refreshIdentityBalanceSnapshot(
        refresh: @escaping () async -> Void,
        snapshot: @escaping () -> (identityId: Data?, balanceCredits: UInt64)?
    ) -> Task<Void, Never> {
        identityBalanceRefreshTask?.cancel()
        isIdentityBalanceRefreshing = true
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await refresh()
            guard !Task.isCancelled, let self else { return }
            let refreshed = snapshot()
            self.identityId = refreshed?.identityId
            self.identityBalanceCredits = refreshed?.balanceCredits ?? 0
            self.isIdentityBalanceRefreshing = false
            self.identityBalanceRefreshTask = nil
            if self.maxNotice == Self.identityBalanceRefreshingMessage {
                self.routeMaxNotice = nil
            }
        }
        identityBalanceRefreshTask = task
        return task
    }

    /// Recomputes `platformIdentityFundableDuffs` from the persisted
    /// Platform-address candidates. Only meaningful while the Identity
    /// destination spends the Platform balance; `nil` otherwise.
    private func refreshIdentityPlatformCeiling() {
        #if DEBUG
        if isPreviewInstance { return }
        #endif
        guard isIdentityDestination, source == .platform else {
            platformIdentityFundableDuffs = nil
            return
        }
        guard let candidates = try? PlatformPaymentIdentityFundingPolicy.currentCandidates() else {
            platformIdentityFundableDuffs = nil
            return
        }
        platformIdentityFundableDuffs =
            PlatformPaymentIdentityFundingPolicy.maxFundableDuffs(candidates: candidates)
    }

    /// The most one Platform → Core withdrawal can carry, in duffs: the
    /// latest maximum the SDK's amount planner reported. `nil` until it
    /// reported one.
    var platformWithdrawableDuffs: UInt64? {
        PlatformWithdrawalAmountPolicy.latestMaximumDuffs(
            probe: withdrawalMaxProbe, amountState: withdrawalAmountState)
    }

    /// The fee the SDK reported for the amount on screen, with the Core fee
    /// (`PlatformWithdrawalAmountCheck.estimatedFeeCredits`). `nil` until it
    /// confirmed that amount.
    var platformWithdrawalFeeCredits: UInt64? {
        PlatformWithdrawalAmountPolicy.feeCredits(
            requestedCredits: creditsPreview, state: withdrawalAmountState)
    }

    /// The transition fee the SDK reported for the amount on screen, which
    /// the withdrawal is held to. `nil` until it confirmed that amount.
    var platformWithdrawalFeeLimitCredits: UInt64? {
        PlatformWithdrawalAmountPolicy.feeLimitCredits(
            requestedCredits: creditsPreview, state: withdrawalAmountState)
    }

    /// The Platform fee the confirmation is held to on the routes that spend
    /// Platform addresses; `nil` on the others.
    var platformFeeLimitCredits: UInt64? {
        switch route {
        case .platformToCore:
            return platformWithdrawalFeeLimitCredits
        case .platformToShielded:
            return PlatformShieldAmountPolicy.feeLimitCredits(
                requestedCredits: creditsPreview, capacity: platformShieldCapacity)
        case .coreToShielded, .coreToPlatform, .shieldedToCore, .shieldedToPlatform:
            return nil
        }
    }

    /// Asks the SDK again about the amount on screen. After a confirmation
    /// closes: a withdrawal it refused over its fee limit leaves an answer
    /// that no longer holds.
    func recheckPlatformWithdrawalAmount() {
        guard route == .platformToCore else { return }
        withdrawalAmountChecker.retry()
    }

    /// Tells the amount checker what is on screen. Runs after every published
    /// change, so the amount, the unit, the fiat rate, the route and the
    /// Platform balance all reach it; an unchanged request is left alone.
    private func syncWithdrawalAmountCheck() {
        #if DEBUG
        if isPreviewInstance { return }
        #endif
        let routeActive = !isIdentitySource && !isIdentityDestination && route == .platformToCore
        // Max was asked about another balance: ask again.
        if routeActive, withdrawalPreflightTask == nil,
           let asked = withdrawalMaxProbeBalance, asked != platformCredits {
            withdrawalMaxProbe = .idle
            startWithdrawalPreflightIfNeeded()
        }
        let credits = creditsPreview
        // Whether the balance covers the amount is the SDK's call: it reads
        // the balances on chain, and the figure held here can be behind.
        guard routeActive, credits > 0
        else {
            withdrawalAmountChecker.update(nil)
            return
        }
        withdrawalAmountChecker.update(
            .init(amountCredits: credits, balanceCredits: platformCredits))
    }

    /// BIP44-only Core balance in duffs — the same number as
    /// `SwiftDashSDKWalletState.balance.total`. Used to validate
    /// `.core` source transfers (which go through `shieldedFundFromAssetLock`,
    /// drawing from BIP44 UTXOs only).
    @Published private(set) var coreBalanceDuffs: UInt64 = 0

    /// The most a Core-funded route can actually lock, in duffs: the fee-aware
    /// spendable balance (confirmed − InstantSend-locked − the L1 fee reserve).
    ///
    /// NOT `coreBalanceDuffs`, which is the displayed total and includes
    /// unconfirmed/immature coins the asset lock cannot spend. Validation, the
    /// Continue gate and Max all read this one number so the screen can't offer
    /// an amount the transaction builder must then reject.
    ///
    /// Recomputed on every raw balance or pooled-spendable publication, rather
    /// than per view render — the underlying reserve estimate walks the
    /// account's UTXO set over the FFI. Validation, Continue and Max all use
    /// this cached value.
    @Published private(set) var coreSpendableDuffs: UInt64 = 0

    /// The ordinary L1 reserve paired with `coreSpendableDuffs`. It is cached
    /// with the same envelope read so a funds verdict can include both the
    /// ordinary send reserve and the route-specific asset-lock cost without
    /// walking the UTXO set during a render.
    private(set) var coreL1FeeReserveDuffs: UInt64 = 0

    /// DIP-17 Platform Payment credits (1e11 per DASH). Sourced from
    /// `PlatformAddressSyncCoordinator.platformBalance`. Used to validate
    /// `.platform` source transfers (which go through `PlatformShieldSpend`,
    /// drawing transparent credits directly).
    @Published private(set) var platformCredits: UInt64 = 0
    @Published private(set) var platformBalanceState: PlatformBalanceState = .unavailable

    /// Real shielded balance in credits, fed by the coordinator's reconciled
    /// balance mirror. Updates whenever a shielded sync pass completes.
    @Published private(set) var shieldedBalanceState: ShieldedBalanceState = .unavailable
    var shieldedBalance: UInt64 { shieldedBalanceState.credits ?? 0 }
    /// Shielded credits a payment in progress holds. Not in `shieldedBalance`, and no amount may use them.
    @Published private(set) var shieldedHeldCredits: UInt64 = 0
    /// The note under the Shielded balance a transfer is paid from; nil when nothing is held.
    var shieldedHeldText: String? { ShieldedHeldAmount.text(heldCredits: shieldedHeldCredits) }

    /// Largest amount the pool can fund inside ONE transition — see
    /// `ShieldedTransferCoordinator.spendCeilingCredits`: its notes, and on a
    /// withdrawal at most the maximum withdrawal; 0 when no note pays its fee.
    /// `nil` while the note set is reconciling: the balance envelope, within
    /// the withdrawal range (`withdrawalRangeError`, both bounds), is then this
    /// screen's bound; the coordinator still fails closed.
    @Published private(set) var shieldedSpendCeilingCredits: UInt64?

    /// Drives the one-time restore gate reactively. A normal catch-up may set
    /// this to false, but it only blocks while the recovery marker is active.
    ///
    /// Seeded from the monitor in `init()` rather than here: a property default
    /// runs in EVERY initializer, and the preview initializer must not spin up
    /// the sync monitor singleton.
    @Published private(set) var isChainSynced = false

    private var cancellables = Set<AnyCancellable>()

    #if DEBUG
    /// Stands in for `DWGlobalOptions.isResyncingWallet` in a canvas.
    private var previewIsResyncingWallet: Bool?

    /// True only for `makeForPreview` instances. They never registered with the
    /// sync monitor, so `deinit` must not reach for that singleton to
    /// unregister — building it inside a preview process starts reachability
    /// and SPV observation this instance never wanted.
    private var isPreviewInstance = false
    #endif

    deinit {
        identityBalanceRefreshTask?.cancel()
        #if DEBUG
        if isPreviewInstance { return }
        #endif
        // The monitor holds observers strongly — remove or leak the VM.
        SyncingActivityMonitor.shared.remove(observer: self)
    }

    /// Preserve every balance event as an envelope-refresh trigger, even when
    /// its aggregate buckets are unchanged. The fee reserve depends on the
    /// UTXO count, not just those aggregates. Pooled publications also refresh
    /// the envelope, including the first read after a wallet balance event.
    nonisolated static func coreEnvelopeRefreshPublisher(
        pooled: AnyPublisher<UInt64?, Never>,
        balance: AnyPublisher<WalletBalance?, Never>
    ) -> AnyPublisher<Void, Never> {
        Publishers.CombineLatest(pooled, balance)
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    init() {
        SyncingActivityMonitor.shared.add(observer: self)

        // A nested `ObservableObject` does not announce through its owner.
        coreDrainMaxCancellable = coreDrainMax.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }

        // `objectWillChange` fires before the change; the hop to the run loop
        // reads the state after it.
        objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.syncWithdrawalAmountCheck() }
            .store(in: &cancellables)

        // A typed fiat amount is another DASH amount after a rate change, and
        // nothing publishes that: announce it, so the screen and the amount
        // check both follow.
        CurrencyExchanger.shared
            .observeRateChanges { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // Another wallet can hold the same total: an answer about the
        // previous one must not stand.
        NotificationCenter.default.publisher(for: SwiftDashSDKWalletState.activeWalletDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.withdrawalAmountChecker.reset()
                self.withdrawalPreflightTask?.cancel()
                self.withdrawalPreflightTask = nil
                self.withdrawalMaxProbe = .idle
                self.startWithdrawalPreflightIfNeeded()
                self.syncWithdrawalAmountCheck()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .advancedModeDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyAdvancedMode() }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: SwiftDashSDKWalletState.activeWalletDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.activeWalletDidChange() }
            .store(in: &cancellables)

        isChainSynced = SyncingActivityMonitor.shared.state == .syncDone
        coreBalanceDuffs = SwiftDashSDKWalletState.shared.balance?.total ?? 0
        let initialCoreEnvelope = SwiftDashSDKWalletState.shared.feeAwareMaxSendableAndReserve()
        coreL1FeeReserveDuffs = initialCoreEnvelope.reserve
        coreSpendableDuffs = initialCoreEnvelope.max
        platformBalanceState = PlatformAddressSyncCoordinator.shared.platformBalanceState
        platformCredits = platformBalanceState.credits ?? 0

        SwiftDashSDKWalletState.shared.$balance
            .receive(on: RunLoop.main)
            .sink { [weak self] balance in
                self?.coreBalanceDuffs = balance?.total ?? 0
            }
            .store(in: &cancellables)

        // Keep the base branch's raw balance-event refreshes as well as the
        // pooled updates. Do not deduplicate aggregates here: the envelope's
        // reserve is based on the UTXO set, not just the published sums.
        let state = SwiftDashSDKWalletState.shared
        Self.coreEnvelopeRefreshPublisher(
            pooled: state.$pooledSpendableDuffs.eraseToAnyPublisher(),
            balance: state.$balance.eraseToAnyPublisher())
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                let envelope = SwiftDashSDKWalletState.shared.feeAwareMaxSendableAndReserve()
                self?.coreL1FeeReserveDuffs = envelope.reserve
                // Publish the max after its paired inputs are cached, so a
                // render never observes a mixed envelope.
                self?.coreSpendableDuffs = envelope.max
            }
            .store(in: &cancellables)

        // The balance is republished on every wallet event, unchanged or not.
        // A drain refresh drops the estimate (disabling Continue) and, with a
        // pending marker, queries the SDK, so only a changed balance earns one.
        SwiftDashSDKWalletState.shared.$balance
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.coreDrainMax.refresh() }
            .store(in: &cancellables)

        PlatformAddressSyncCoordinator.shared.$platformBalanceState
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self else { return }
                self.platformBalanceState = state
                let credits = state.credits ?? 0
                self.platformCredits = credits
                // Clear the stale-cache barrier on publication regardless of
                // route. If this route is inactive, the next route entry will
                // preflight the now-refreshed cache normally.
                self.awaitingPlatformShieldResync =
                    PlatformShieldAmountPolicy.awaitingPlatformResync(
                        current: self.awaitingPlatformShieldResync,
                        after: .balancePublished)
                if self.isIdentityDestination {
                    // A fresh Platform snapshot moves the identity top-up's
                    // planner ceiling, not the route preflights.
                    self.refreshIdentityPlatformCeiling()
                } else if self.route == .platformToShielded {
                    self.refreshPlatformShieldPreflight(after: .balancePublished)
                }
            }
            .store(in: &cancellables)

        shieldedBalanceState = PlatformAddressSyncCoordinator.shared.shieldedBalanceState
        PlatformAddressSyncCoordinator.shared.$shieldedBalanceState
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                self?.shieldedBalanceState = state
                self?.refreshShieldedSpendCeiling()
            }
            .store(in: &cancellables)

        PlatformAddressSyncCoordinator.shared.$shieldedHeldCredits
            .receive(on: RunLoop.main)
            .assign(to: &$shieldedHeldCredits)

        // Eager, not deferred to the first Identity pick: the destination
        // picker lists the identity's balance alongside the other three, so
        // the number has to be there before the destination is selected.
        refreshIdentitySnapshot()
    }

    #if DEBUG
    /// Lightweight initializer used only by SwiftUI previews. Assigns the
    /// balances and the endpoint selection directly and skips the wallet /
    /// sync / preflight wiring the real `init()` sets up.
    ///
    /// Property observers do not fire during initialization, so assigning the
    /// endpoints here also skips `routeDidChange()` — no preflight task is
    /// started and no SwiftData note read happens.
    private init(
        previewSource: ChainNetwork,
        previewTarget: ChainNetwork,
        previewReceiveInto: ChainNetwork?,
        previewIdentityDestination: Bool,
        previewIdentitySource: Bool,
        previewIdentityCredits: UInt64,
        previewAmountText: String,
        previewCoreDuffs: UInt64,
        previewPlatformCredits: UInt64,
        previewShieldedCredits: UInt64,
        previewIsChainSynced: Bool,
        previewIsResyncingWallet: Bool
    ) {
        isPreviewInstance = true
        source = previewSource
        sendTarget = previewTarget
        receiveSource = previewSource
        receiveTarget = previewReceiveInto
        amountText = previewAmountText
        coreBalanceDuffs = previewCoreDuffs
        // No fee reserve to subtract without a wallet — previews want the
        // whole balance to read as spendable so Max and Continue behave.
        coreSpendableDuffs = previewCoreDuffs
        platformBalanceState = .available(previewPlatformCredits)
        platformCredits = previewPlatformCredits
        shieldedBalanceState = .refreshed(previewShieldedCredits)
        isChainSynced = previewIsChainSynced
        self.previewIsResyncingWallet = previewIsResyncingWallet
        if previewIdentityDestination {
            isIdentityDestination = true
            identityId = Data(repeating: 0x07, count: 32)
            identityBalanceCredits = previewIdentityCredits
            // Stands in for the planner ceiling the real instance derives
            // from the persisted Platform-address candidates.
            platformIdentityFundableDuffs = previewPlatformCredits / 1000
        }
        if previewIdentitySource {
            isIdentitySource = true
            identityId = Data(repeating: 0x07, count: 32)
            identityBalanceCredits = previewIdentityCredits
            // Shielded is unreachable from an identity, so a preview asking
            // for it would render a target the real screen never allows.
            sendTarget = Self.sanitizedWithdrawalTarget(previewTarget)
        }
    }

    /// Preview view model with stubbed balances.
    ///
    /// Balances are in their published units: Core in duffs (1e8 per DASH),
    /// Platform and Shielded in credits (1e11 per DASH). Defaults are
    /// 2.45 / 1.2 / 0.785 DASH.
    ///
    /// Routes that spend the shielded pool (and `.coreToShielded`) ask the
    /// SDK for a fee estimate while rendering; without a wallet those return
    /// `nil` and the screen falls back to its "fee unavailable" state. Pick a
    /// `.coreToPlatform` pair to preview an enabled Continue button.
    static func makeForPreview(
        source: ChainNetwork = .core,
        target: ChainNetwork = .platform,
        receiveInto: ChainNetwork? = nil,
        identityDestination: Bool = false,
        identitySource: Bool = false,
        identityCredits: UInt64 = 25_000_000_000,
        amountText: String = "0",
        coreDuffs: UInt64 = 245_000_000,
        platformCredits: UInt64 = 120_000_000_000,
        shieldedCredits: UInt64 = 78_500_000_000,
        isChainSynced: Bool = true,
        isResyncingWallet: Bool = false
    ) -> InternalTransferViewModel {
        InternalTransferViewModel(
            previewSource: source,
            previewTarget: target,
            previewReceiveInto: receiveInto,
            previewIdentityDestination: identityDestination,
            previewIdentitySource: identitySource,
            previewIdentityCredits: identityCredits,
            previewAmountText: amountText,
            previewCoreDuffs: coreDuffs,
            previewPlatformCredits: platformCredits,
            previewShieldedCredits: shieldedCredits,
            previewIsChainSynced: isChainSynced,
            previewIsResyncingWallet: isResyncingWallet)
    }
    #endif

    /// Fee kind for the pool-spending routes; `nil` for every other route.
    private func shieldedFeeKind(for route: InternalTransferRoute) -> PlatformWalletManager.ShieldedFeeKind? {
        switch route {
        case .shieldedToCore: return .withdrawal
        case .shieldedToPlatform: return .unshield
        case .coreToShielded, .platformToShielded, .coreToPlatform, .platformToCore: return nil
        }
    }

    /// Fee kind of the shielded spend the CURRENT selection would execute.
    /// The Identity destination's shielded funding pays the identity straight
    /// from the pool.
    private var activeShieldedFeeKind: PlatformWalletManager.ShieldedFeeKind? {
        if isIdentityDestination {
            return source == .shielded ? .identityTopUpFromPool : nil
        }
        return shieldedFeeKind(for: route)
    }

    /// Whether executing the CURRENT selection builds an Orchard proof. An
    /// Identity source withdraws without a proof, and the Identity destination
    /// proves only when it starts with an unshield.
    private var currentSelectionBuildsOrchardProof: Bool {
        if isIdentitySource { return false }
        if isIdentityDestination { return source == .shielded }
        return route.buildsOrchardProof
    }

    /// Start building the proving key once a non-zero amount sits on a route
    /// that proves, so the proof after Confirm does not pay for it. The route
    /// alone is no signal: the Payments landing builds this view model for
    /// every Send/Receive sheet, and its default selection always proves.
    private func warmShieldedProverIfNeeded() {
        guard currentSelectionBuildsOrchardProof, rawTypedDecimal > 0 else { return }
        ShieldedProverWarmup.shared.request(.shieldedRoute)
    }

    /// Recomputes `shieldedSpendCeilingCredits` from the current note set.
    /// Cached rather than computed per keystroke — it reads SwiftData.
    private func refreshShieldedSpendCeiling() {
        guard let feeKind = activeShieldedFeeKind else {
            shieldedSpendCeilingCredits = nil
            return
        }
        shieldedSpendCeilingCredits = ShieldedTransferCoordinator.spendCeilingCredits(feeKind: feeKind)
    }

    /// The raw numeric value the user has typed, with locale comma normalised
    /// to a dot. Interpretation depends on `unit` — this is *not yet* the DASH
    /// amount when in `.fiat` mode.
    private var rawTypedDecimal: Decimal {
        let sanitized = amountText.replacingOccurrences(of: ",", with: ".")
        return Decimal(string: sanitized, locale: Locale(identifier: "en_US_POSIX")) ?? 0
    }

    var parsedDashAmount: Decimal {
        if isCoreShieldedDrain {
            guard let credits = coreShieldedDrainConfirmation?.estimatedRecipientCredits else { return 0 }
            return Decimal(credits) / Decimal(100_000_000_000 as UInt64)
        }
        if let maxAmountDuffs {
            return maxAmountDuffs.dashAmount
        }
        let raw = rawTypedDecimal
        switch unit {
        case .dash:
            return raw
        case .fiat:
            guard raw > 0 else { return 0 }
            return (try? CurrencyExchanger.shared.convertToDash(amount: raw, currency: App.fiatCurrency)) ?? 0
        }
    }

    /// Continue is enabled when the typed amount is > 0 AND fits in the
    /// currently-selected source bucket. Each route has its own balance
    /// envelope — asset-lock spends BIP44 duffs, transparent shield spends
    /// DIP-17 credits.
    /// Only Core-funded transfers during a restored wallet's first sync
    /// block — including an identity top-up spending the Core balance,
    /// which is the same asset-lock L1 spend.
    var isBlockedBySync: Bool {
        let spendsCore: Bool
        if isIdentitySource {
            // Credits leave the identity; the payout is produced by the
            // network, not by an L1 spend of this wallet's UTXOs, so the
            // restore gate has nothing to protect here.
            spendsCore = false
        } else if isIdentityDestination {
            spendsCore = source == .core
        } else {
            spendsCore = route.source == .core
        }
        guard spendsCore else { return false }
        return WalletSendService.isBlockedByInitialRestoreSync(
            isResyncingWallet: isResyncingWallet,
            isChainSynced: isChainSynced)
    }

    /// The restore marker, read live so the gate lifts as soon as it clears.
    ///
    /// A preview can override it: the real one lives in `NSUserDefaults` and is
    /// false in a canvas, so a sync-gate preview could otherwise never show the
    /// gate — the gate needs a restored wallet AND an unfinished sync.
    private var isResyncingWallet: Bool {
        #if DEBUG
        if let previewIsResyncingWallet { return previewIsResyncingWallet }
        #endif
        return DWGlobalOptions.sharedInstance().isResyncingCurrentNetworkWallet
    }

    /// The embedded receive sheet pins the route independently of `source`.
    /// Identity top-ups keep their separate funding-source selection.
    private var sourceBalanceNetwork: ChainNetwork {
        isIdentityDestination ? source : route.source
    }

    private var hasUnavailableSourceBalance: Bool {
        !isIdentitySource && ((sourceBalanceNetwork == .shielded && !shieldedBalanceState.isAvailable)
            || (sourceBalanceNetwork == .platform && !platformBalanceState.isAvailable))
    }

    /// Pure route arithmetic for a Core-funded asset-lock message. These
    /// routes spend only confirmed or InstantSend-locked coins, so waiting is
    /// the correct advice when the confirming pool can cover the shortfall.
    /// The raw `sendableDuffs` and `pooledKnown` inputs mirror `sendVerdict`.
    /// The caller supplies its exact route ceiling, including any conversion
    /// cap, so validation uses the same envelope as Continue and Max. The pool
    /// is read only above that ceiling while the pooled figure is known.
    /// Waiting is advised only when `lockFundedOnceFinal` says the coins fund
    /// the lock, miner fee included, once they are all final.
    /// A confirming shortfall never says nothing is usable: the ceiling does
    /// not bound what a drain Max can lock.
    nonisolated static func coreTransferFundsMessage(
        requestedDuffs: UInt64,
        ceilingDuffs: UInt64,
        sendableDuffs: UInt64,
        l1ReserveDuffs: UInt64,
        routeCostDuffs: UInt64,
        pooledKnown: Bool,
        pool: () -> SendPoolConfirmationSnapshot?,
        lockFundedOnceFinal: () -> Bool = { true }
    ) -> String? {
        guard requestedDuffs > ceilingDuffs else { return nil }
        let reserve = l1ReserveDuffs.addingReportingOverflow(routeCostDuffs)
        guard pooledKnown, !reserve.overflow else {
            return TransferSpendAmountPolicy.insufficientBalanceMessage(
                balanceName: ChainNetwork.core.balanceName,
                requestedDuffs: requestedDuffs,
                spendableDuffs: ceilingDuffs)
        }

        let verdict = SwiftDashSDKWalletState.judgeShortfall(
            requested: requestedDuffs,
            sendable: sendableDuffs,
            pool: pool(),
            reserve: { reserve.partialValue })
        switch verdict {
        case .fits:
            return nil
        case .confirming(let duffs) where lockFundedOnceFinal():
            return SendAmountError.fundsStillConfirming(duffs, nothingUsableYet: false).errorDescription
        case .confirming, .insufficient:
            return TransferSpendAmountPolicy.insufficientBalanceMessage(
                balanceName: ChainNetwork.core.balanceName,
                requestedDuffs: requestedDuffs,
                spendableDuffs: ceilingDuffs)
        }
    }

    /// `coreTransferFundsMessage` for the typed amount: the caller gives its
    /// route's ceiling and the cost the route adds on top of the L1 reserve;
    /// the L1 reserve is the cached one and the pooled figures are read live.
    /// A route that builds its lock from the final coins passes whether the
    /// coins fund that lock once final, so waiting is advised only then; it is
    /// evaluated only for a confirming shortfall.
    private func coreRouteFundsMessage(
        ceilingDuffs: UInt64, routeCostDuffs: UInt64, lockFundedOnceFinal: () -> Bool = { true }
    ) -> String? {
        let state = SwiftDashSDKWalletState.shared
        return Self.coreTransferFundsMessage(
            requestedDuffs: dashDuffsUnsigned,
            ceilingDuffs: ceilingDuffs,
            sendableDuffs: state.sendableDuffs,
            l1ReserveDuffs: coreL1FeeReserveDuffs,
            routeCostDuffs: routeCostDuffs,
            pooledKnown: state.pooledSpendableDuffs != nil,
            pool: SwiftDashSDKTransactionSender.sendPoolConfirmationSnapshot,
            lockFundedOnceFinal: lockFundedOnceFinal)
    }

    /// Set when the confirm sheet handed the transfer to the runner, until the
    /// user changes the amount or the route, or the transfer is known to have
    /// sent nothing. The form stays on screen while that sheet closes, and the
    /// transfer spends the balance the amount was checked against meanwhile:
    /// the amount is not judged against that balance then. A host that keeps
    /// the form after the transfer (the Payments tab) says so with
    /// `keepFormAfterHandOff()`, and the hand-off then ends with the transfer.
    @Published private(set) var isTransferHandedOff = false
    /// The runner's settlement of the handed-off transfer, read until it comes.
    private var handOffSettlement: AnyCancellable?
    /// The handed-off transfer may have sent funds.
    private var handOffMayHaveSent = false
    /// The host keeps this form after the handed-off transfer.
    private var keepsFormAfterHandOff = false
    /// The typed amount a kept form cleared at the hand-off, and its unit,
    /// given back if the transfer sends nothing. An amount Max filled in is
    /// not kept: the text alone would not carry what Max selected (exact
    /// duffs behind fiat, a sweep, a drain), and Max is one tap away.
    private var amountClearedAtHandOff: (text: String, unit: InternalTransferUnit)?
    /// Set while a kept form clears its amount at the hand-off: not an edit.
    private var isClearingKeptForm = false
    /// The wallet and network the handed-off transfer spends.
    private var handOffWalletContext: ActiveWalletContext?
    /// Reads the active wallet and network; a test replaces it.
    var activeWalletContext: () -> ActiveWalletContext = { .current }

    /// Another wallet's form: a handed-off transfer was the previous wallet's,
    /// and its amount is not given back here; a drain Max was that wallet's.
    /// The notification also comes for a rebind of the same wallet, which
    /// keeps the hand-off.
    func activeWalletDidChange() {
        if activeWalletContext() != handOffWalletContext { endTransferHandOff() }
        guard isCoreShieldedDrain else { return }
        clearMaxSelection()
        amountText = "0"
        routeMaxNotice = CoreShieldedDrainService.ServiceError.contextChanged.localizedDescription
    }

    /// The confirm sheet handed the transfer to the shared runner.
    func transferWasHandedOff() {
        transferWasHandedOff(settlement: InternalTransferRunner.shared.$lastSettlement.eraseToAnyPublisher())
    }

    /// `settlement` publishes nil until the outcome of the handed-off transfer
    /// is known, then that outcome.
    func transferWasHandedOff(settlement: AnyPublisher<InternalTransferRunner.Settlement?, Never>) {
        guard !isTransferHandedOff else { return }
        DWLogger.log("Internal transfer: handed off, the balance check stops until it settles or the entry changes")
        isTransferHandedOff = true
        handOffWalletContext = activeWalletContext()
        handOffSettlement = settlement
            .compactMap { $0 }
            .first()
            .sink { [weak self] in self?.transferHandOffDidSettle($0) }
    }

    /// A transfer that sent nothing gives a kept form its amount back, for a
    /// retry, and the amount is judged again. One that may have sent ends the
    /// hand-off of a kept form, already cleared; a form that leaves stays
    /// quiet until it is gone.
    private func transferHandOffDidSettle(_ settlement: InternalTransferRunner.Settlement) {
        DWLogger.log("Internal transfer: the handed-off transfer settled: \(settlement)")
        switch settlement {
        case .sentNothing:
            // Only into the form's own clear, and only in the wallet it was
            // typed in: anything written since stays.
            if let cleared = amountClearedAtHandOff, cleared.unit == unit, amountText == "0",
               activeWalletContext() == handOffWalletContext {
                amountText = cleared.text
            }
            endTransferHandOff()
        case .mayHaveSent:
            handOffMayHaveSent = true
            if keepsFormAfterHandOff { endTransferHandOff() }
        }
    }

    /// A host that keeps the form (the Payments tab): the amount of the
    /// handed-off transfer is cleared now, so it is not offered again while
    /// the transfer runs, and a typed one is given back if the transfer sends
    /// nothing. A
    /// refused transfer was never handed off, so its amount stays for a retry.
    func keepFormAfterHandOff() {
        guard isTransferHandedOff, !keepsFormAfterHandOff else { return }
        keepsFormAfterHandOff = true
        if handOffMayHaveSent {
            amountText = "0"
            endTransferHandOff()
            return
        }
        if !isMaxSelected { amountClearedAtHandOff = (amountText, unit) }
        isClearingKeptForm = true
        amountText = "0"
        isClearingKeptForm = false
    }

    /// Max filled the amount on screen, on any route.
    private var isMaxSelected: Bool {
        maxAmountDuffs != nil || isFullShieldedSweep || isPlatformShieldMaxDerived || isCoreShieldedDrain
    }

    /// The entry changed or the transfer settled: the amount is judged against
    /// the balance again, and a later outcome of that transfer is ignored.
    private func endTransferHandOff() {
        guard isTransferHandedOff else { return }
        DWLogger.log("Internal transfer: hand-off ended, the balance check resumes")
        isTransferHandedOff = false
        handOffSettlement = nil
        handOffMayHaveSent = false
        keepsFormAfterHandOff = false
        amountClearedAtHandOff = nil
    }

    /// Inline, user-facing explanation for an amount rejected before Confirm.
    /// Zero stays quiet while the user has not entered an amount; a
    /// fee-estimation failure fails closed with a generic retry.
    var amountValidationMessage: String? {
        if coreDrainCompleted { return nil }
        if isCoreShieldedDrain && !isChainSynced {
            return CoreShieldedDrainService.ServiceError.requiresSync.localizedDescription
        }
        if isCoreShieldedDrain && coreShieldedDrainConfirmation != nil { return nil }
        if let maxNotice { return maxNotice }
        guard dashDuffsUnsigned > 0 else { return nil }
        if hasUnavailableSourceBalance {
            return String(localized: "Balance unavailable", comment: "Internal transfer › Enter amount: error when the balance of the chosen source could not be loaded.")
        }

        // The checks against a balance stay quiet while a handed-off transfer
        // is spending it.
        if isIdentitySource { return isTransferHandedOff ? nil : identityWithdrawalValidationMessage }
        if isIdentityDestination { return isTransferHandedOff ? nil : identityAmountValidationMessage }

        // The Core → Shielded pool fee rides on top of the amount, so there
        // is no route minimum — but without the estimate the lock value
        // cannot be derived, so fail closed before Confirm.
        if route == .coreToShielded,
           CoreToShieldedAmountPolicy.currentPoolFeeDuffs == nil {
            return Self.feeEstimateUnavailableMessage
        }
        if isTransferHandedOff { return nil }
        return platformOutputMinimumMessage ?? insufficientBalanceMessage
    }

    /// The smallest amount the transfer's own Platform address takes (`ExternalSendExecutor.routeMinimum`, the table
    /// Send reads), in credits: Platform's minimum output on Core → Platform and on Identity → Platform; 0 on the
    /// other transfers, nil while it cannot be read. Continue, its message and the transfer's own check before the PIN
    /// (`ShieldedTransferCoordinator.performFundPlatform`, `IdentityWithdrawViewModel.withdraw`) read the same table.
    var platformOutputMinimumCredits: UInt64? {
        if isIdentitySource {
            switch resolvedWithdrawalTarget {
            case .platform: return ExternalSendExecutor.routeMinimum(.identityToPlatform).floorCredits
            case .transparent: return 0
            }
        }
        if isIdentityDestination { return 0 }
        switch route {
        case .coreToPlatform: return ExternalSendExecutor.routeMinimum(.coreToPlatform).floorCredits
        case .coreToShielded, .platformToShielded, .shieldedToCore, .shieldedToPlatform, .platformToCore: return 0
        }
    }

    /// Why the amount is below `platformOutputMinimumCredits`, or that it cannot be read now; nil otherwise.
    private var platformOutputMinimumMessage: String? {
        guard let minimum = platformOutputMinimumCredits else { return Self.feeEstimateUnavailableMessage }
        guard creditsPreview < minimum else { return nil }
        return SendAmountViewModel.minimumAmountText(PlatformWithdrawalAmountPolicy.minimumDuffs(minimum))
    }

    /// Whether the amount reaches `platformOutputMinimumCredits`; false while it cannot be read.
    private var meetsPlatformOutputMinimum: Bool {
        platformOutputMinimumCredits.map { creditsPreview >= $0 } ?? false
    }

    /// "You don't have that much" for the ACTIVE route, named after the balance
    /// it spends. Mirrors `canContinue`'s envelope route by route, so a Continue
    /// button disabled on affordability is never left unexplained.
    private var insufficientBalanceMessage: String? {
        let balanceName = route.source.balanceName

        switch route {
        case .coreToShielded:
            // The pool fee rides on top of the amount, so the spendable
            // envelope shrinks by the fee. Mirrors `canContinue`:
            // requested > spendable − fee ⟺ requested + fee > spendable.
            // One coin read serves the ceiling and the once-final check.
            guard let feeDuffs = CoreToShieldedAmountPolicy.currentPoolFeeDuffs,
                  let coins = AssetLockFeeQuote.pooledCoins() else {
                return Self.feeEstimateUnavailableMessage
            }
            let lockMaxDuffs = AssetLockInputPolicy.maxLockDuffs(utxoValues: coins.finalValues)
            return coreRouteFundsMessage(
                ceilingDuffs: SwiftDashSDKWalletState.feeAwareMax(
                    spendable: min(coreSpendableDuffs, lockMaxDuffs),
                    reserve: feeDuffs),
                routeCostDuffs: feeDuffs,
                lockFundedOnceFinal: { self.coreRouteLockDuffs.map { coins.fundsOnceFinal(lockDuffs: $0) } ?? true })

        case .coreToPlatform:
            // The static address-funding reserve rides on top of the amount,
            // so the spendable envelope shrinks by it — same shape as Core →
            // Shielded above. Missing SDK estimate → fail closed with why.
            guard let reserveCredits = CoreToPlatformAmountPolicy.currentReserveCredits,
                  let coins = AssetLockFeeQuote.pooledCoins() else {
                return Self.feeEstimateUnavailableMessage
            }
            let lockMaxDuffs = AssetLockInputPolicy.maxLockDuffs(utxoValues: coins.finalValues)
            let routeReserveDuffs = CoreToPlatformAmountPolicy.reserveDuffs(
                reserveCredits: reserveCredits)
            return coreRouteFundsMessage(
                ceilingDuffs: CoreToPlatformAmountPolicy.maxAmountDuffs(
                    spendableDuffs: min(coreSpendableDuffs, lockMaxDuffs),
                    reserveCredits: reserveCredits),
                routeCostDuffs: routeReserveDuffs,
                lockFundedOnceFinal: { self.coreRouteLockDuffs.map { coins.fundsOnceFinal(lockDuffs: $0) } ?? true })

        case .platformToShielded:
            if awaitingPlatformShieldResync {
                return Self.platformShieldCapacityRefreshRequiredMessage
            }
            if isPlatformShieldPreflightLoading {
                return Self.platformShieldPreflightLoadingMessage
            }
            guard let capacity = platformShieldCapacity else {
                return Self.platformShieldPreflightUnavailableMessage
            }
            guard capacity.canShield else {
                return Self.platformShieldHeadroomUnavailableMessage
            }
            return TransferSpendAmountPolicy.insufficientBalanceMessage(
                balanceName: balanceName,
                requestedCredits: creditsPreview,
                balanceCredits: capacity.maxShieldableCredits,
                feeReserveCredits: 0)

        case .shieldedToCore, .shieldedToPlatform:
            // The protocol refuses a withdrawal whose Core recipient would
            // receive less than the withdrawal minimum, Max included.
            if route == .shieldedToCore, creditsPreview < IdentityWithdrawViewModel.minimumWithdrawalCredits {
                return Self.coreWithdrawalMinimumMessage
            }
            // A Max sweep is planned against the real note set rather than the
            // amount+reserve envelope, so it is affordable by construction;
            // only Platform's withdrawal range bounds it.
            if isFullShieldedSweep {
                return ShieldedTransferCoordinator.withdrawalRangeError(
                    shieldedSweepAmountCredits ?? 0, feeKind: activeShieldedFeeKind)?.errorDescription
            }
            return shieldedSpendValidationMessage(reserveCredits: feeReserveCredits)

        case .platformToCore:
            // The SDK's answer for this amount: quiet while it is still
            // being asked, the SDK's limits or reason when it refuses. When
            // the call itself failed, the balance envelope explains it where
            // the amount is above the balance; otherwise the failed attempt
            // is named.
            return PlatformWithdrawalAmountPolicy.validationMessage(
                requestedCredits: creditsPreview,
                state: withdrawalAmountState,
                localShortfallMessage: TransferSpendAmountPolicy.insufficientBalanceMessage(
                    balanceName: balanceName,
                    requestedCredits: creditsPreview,
                    balanceCredits: platformCredits,
                    feeReserveCredits: 0),
                unavailableMessage: Self.platformWithdrawalPreflightUnavailableMessage)
        }
    }

    /// The shielded-pool "doesn't fit" line shared by the Shielded → balance
    /// routes and the Identity destination (whose funding starts with the
    /// same unshield): balance overrun first, then the note-priced ceiling,
    /// then the flat worst-case reserve as the fallback while notes are
    /// reconciling. `nil` when the amount fits.
    private func shieldedSpendValidationMessage(reserveCredits: UInt64?) -> String? {
        let balanceName = ChainNetwork.shielded.balanceName
        // A withdrawal the balance holds but outside Platform's range says so first.
        if creditsPreview <= shieldedBalance,
           let outside = ShieldedTransferCoordinator.withdrawalRangeError(creditsPreview, feeKind: activeShieldedFeeKind) {
            return outside.errorDescription
        }
        // The ceiling is priced from the notes that would actually be
        // spent, so it supersedes the flat reserve — which always charges
        // a full-size bundle and would reject amounts a one- or two-note
        // spend can afford.
        if let ceiling = shieldedSpendCeilingCredits {
            if creditsPreview > shieldedBalance {
                // Simply more than the wallet holds: name that, rather than
                // blaming note fragmentation.
                return TransferSpendAmountPolicy.insufficientBalanceMessage(
                    balanceName: balanceName,
                    requestedDuffs: creditsPreview / 1000,
                    spendableDuffs: ceiling / 1000)
            }
            return creditsPreview > ceiling
                ? SendViewModel.shieldedSpendLimitMessage(ceiling, feeKind: activeShieldedFeeKind) : nil
        }
        guard let reserve = reserveCredits else {
            return Self.feeEstimateUnavailableMessage
        }
        return TransferSpendAmountPolicy.insufficientBalanceMessage(
            balanceName: balanceName,
            requestedCredits: creditsPreview,
            balanceCredits: shieldedBalance,
            feeReserveCredits: reserve)
    }

    /// Amount-affordability of a shielded-pool spend, mirroring
    /// `shieldedSpendValidationMessage` gate for gate.
    private func canAffordShieldedSpend(reserveCredits: UInt64?) -> Bool {
        guard ShieldedTransferCoordinator.withdrawalRangeError(creditsPreview, feeKind: activeShieldedFeeKind) == nil
        else { return false }
        if let ceiling = shieldedSpendCeilingCredits {
            return creditsPreview <= ceiling
        }
        guard let reserve = reserveCredits else { return false }
        return shieldedBalance >= reserve
            && creditsPreview <= shieldedBalance - reserve
    }

    /// The Identity destination's inline rejection, mirroring
    /// `canContinueToIdentity` gate for gate so a disabled Continue is never
    /// unexplained: no identity, below the top-up floor, or over the
    /// source's envelope.
    private var identityAmountValidationMessage: String? {
        guard identityId != nil else { return Self.noIdentityMessage }
        if dashDuffsUnsigned < IdentityTopUpViewModel.customMinimumDuffs {
            return Self.identityMinimumMessage
        }
        switch source {
        case .core:
            // The SDK builds the top-up's asset lock with the same pooled
            // funding as Core → Platform; the lock holds nothing back beyond
            // the ordinary L1 reserve, so the ceiling is the cached envelope.
            return coreRouteFundsMessage(
                ceilingDuffs: coreSpendableDuffs,
                routeCostDuffs: 0)
        case .platform:
            guard let ceiling = platformIdentityFundableDuffs else {
                return Self.feeEstimateUnavailableMessage
            }
            return TransferSpendAmountPolicy.insufficientBalanceMessage(
                balanceName: source.balanceName,
                requestedDuffs: dashDuffsUnsigned,
                spendableDuffs: ceiling)
        case .shielded:
            return shieldedSpendValidationMessage(reserveCredits: feeReserveCredits)
        }
    }

    /// The Identity source's inline rejection, mirroring
    /// `canContinueFromIdentity` gate for gate: no identity, outside the
    /// consensus withdrawal range, or over what the credit balance can send
    /// once the fee reserve is held back.
    private var identityWithdrawalValidationMessage: String? {
        if isIdentityBalanceRefreshing { return Self.identityBalanceRefreshingMessage }
        guard identityId != nil else { return Self.noIdentityToWithdrawFromMessage }
        if resolvedWithdrawalTarget == .transparent,
           !IdentityWithdrawViewModel.withdrawalCreditsRange.contains(creditsPreview) {
            return creditsPreview < IdentityWithdrawViewModel.minimumWithdrawalCredits
                ? IdentityWithdrawViewModel.minimumWithdrawalMessage : IdentityWithdrawViewModel.maximumWithdrawalMessage
        }
        if let message = platformOutputMinimumMessage { return message }
        let spendable = IdentityWithdrawViewModel.spendableCredits(
            balanceCredits: identityBalanceCredits,
            target: resolvedWithdrawalTarget)
        guard creditsPreview > spendable else { return nil }
        return TransferSpendAmountPolicy.insufficientBalanceMessage(
            balanceName: Self.identityBalanceName,
            requestedDuffs: creditsPreview / 1000,
            spendableDuffs: spendable / 1000)
    }

    private static let noIdentityMessage = String(
        localized: "You need a DashPay identity before you can top up its balance.",
        comment: "Identity transfer destination without a registered identity")

    private static let noIdentityToWithdrawFromMessage = String(
        localized: "You need a DashPay identity before you can move credits out of it.",
        comment: "Identity transfer source without a registered identity")

    /// The consensus floor of what a withdrawal's Core recipient receives (`IdentityWithdrawViewModel.minimumWithdrawalMessage`),
    /// shown by the Identity and Shielded withdrawals to Core, here and on the Send screen.
    static var coreWithdrawalMinimumMessage: String { IdentityWithdrawViewModel.minimumWithdrawalMessage }

    /// Card-length name for the identity's credit balance, matching how
    /// `ChainNetwork.balanceName` labels the other three.
    static let identityBalanceName = String(localized: "Identity",
        comment: "Internal transfer: name of the balance held by the user's Dash identity, on a balance card. Keep it short.")

    /// Same floor (and nearly the same wording) as the top-up sheet's custom
    /// amount field — both feed `IdentityTopUpViewModel.topUp`.
    private static let identityMinimumMessage = String.localizedStringWithFormat(
        String(
            localized: "Enter at least %@ DASH",
            comment: "Internal transfer › Identity top-up: error under the amount when it is below the smallest top-up. %@ = the minimum, a number of Dash."),
        IdentityTopUpViewModel.customMinimumDuffs.dashAmount
            .formattedDashAmountWithoutCurrencySymbol)

    private static let feeEstimateUnavailableMessage = String(
        localized: "There was an error, please try again later",
        comment: "Internal transfer: error when the network fee for the transfer could not be calculated.")

    var canContinue: Bool {
        if isCoreShieldedDrain {
            return route == .coreToShielded && !isIdentitySource && !isIdentityDestination
                && isChainSynced && !isCoreDrainLoading && !coreDrainPending
                // A whole-wallet spend is never authorized without an amount
                // and fee to show (an input-limit preview has neither).
                && coreShieldedDrainConfirmation?.estimatedRecipientCredits != nil
                && coreShieldedDrainConfirmation?.totalFeeCredits != nil
                && (try? CoreShieldedDrainService.currentContext()) == coreShieldedDrainConfirmation?.context
        }
        if hasUnavailableSourceBalance { return false }
        // Gate on duffs, not raw DASH: a sub-duff amount (e.g. 1e-9 DASH)
        // renders as 0 in the confirm sheet, so it must not enable Continue —
        // otherwise the credit routes would submit a nonzero amount while the
        // UI shows 0.
        guard dashDuffsUnsigned > 0, !isBlockedBySync else { return false }
        if isIdentitySource { return canContinueFromIdentity }
        if isIdentityDestination { return canContinueToIdentity }
        switch route {
        case .coreToShielded:
            // Fee-on-top: the lock value is amount + pool fee, so the balance
            // must cover both. Fails closed when the estimate is unavailable
            // or the sum overflows.
            guard let poolFeeCredits = CoreToShieldedAmountPolicy.poolFeeCredits,
                  let lockDuffs = CoreToShieldedAmountPolicy.lockValueDuffs(
                      forAmountDuffs: dashDuffsUnsigned,
                      poolFeeCredits: poolFeeCredits)
            else { return false }
            // The confirm sheet's Network fee and Total need the lock's
            // miner fee; never authorize with them unavailable.
            return lockDuffs <= coreSpendableDuffs && coreLockCost.totalDuffs != nil
        case .coreToPlatform:
            guard meetsPlatformOutputMinimum else { return false }
            // Fee-on-top: the lock value is amount + static reserve (the ST's
            // fee is taken from the sender change output, not the recipient
            // amount), so the L1 spendable balance must cover both.
            guard let reserveCredits = CoreToPlatformAmountPolicy.currentReserveCredits,
                  let lockDuffs = CoreToPlatformAmountPolicy.lockValueDuffs(
                      forAmountDuffs: dashDuffsUnsigned,
                      reserveCredits: reserveCredits)
            else { return false }
            return lockDuffs <= coreSpendableDuffs && coreLockCost.totalDuffs != nil
        case .platformToShielded:
            return !isPlatformShieldPreflightLoading
                && PlatformShieldAmountPolicy.canSubmit(
                    requestedCredits: creditsPreview,
                    capacity: platformShieldCapacity)
        case .shieldedToCore, .shieldedToPlatform:
            if route == .shieldedToCore, creditsPreview < IdentityWithdrawViewModel.minimumWithdrawalCredits {
                return false
            }
            if isFullShieldedSweep {
                return shieldedSweepAmountCredits.map {
                    ShieldedTransferCoordinator.withdrawalRangeError($0, feeKind: activeShieldedFeeKind) == nil
                } ?? false
            }
            // Unshield/withdraw: the SDK debits amount + fee from the shielded
            // pool (recipient receives the full amount; a withdrawal also
            // carries the Core fee, part of its reserve), so the balance must
            // cover amount + reserve. Fails closed if the reserve is unavailable.
            return canAffordShieldedSpend(reserveCredits: feeReserveCredits)
        case .platformToCore:
            // The SDK planned exactly this amount. Fails closed while the
            // check is running, failed, or about another amount.
            return PlatformWithdrawalAmountPolicy.canSubmit(
                requestedCredits: creditsPreview, state: withdrawalAmountState)
        }
    }

    /// Continue gate for the Identity destination. Each funding source
    /// carries the envelope its executor really enforces:
    /// - Core: an asset lock that carves its processing fee from the locked
    ///   value — bounded by the fee-aware spendable balance, exactly like
    ///   Core → Platform.
    /// - Platform: the funding policy's ceiling
    ///   (`platformIdentityFundableDuffs`); `nil` fails closed.
    /// - Shielded: the pool pays the top-up's fee on top of the amount.
    /// The floor is the top-up executor's own minimum; the executor's plan
    /// remains the final authority at Confirm and surfaces its own error.
    /// Continue gate for the Identity source: an identity exists, the amount
    /// is within the consensus withdrawal range (transparent payouts only), and
    /// it fits under the credit balance less the fee reserve the transition
    /// is charged on top. The executor's own failure remains the final
    /// authority at Confirm.
    private var canContinueFromIdentity: Bool {
        guard !isIdentityBalanceRefreshing, identityId != nil, meetsPlatformOutputMinimum else { return false }
        if resolvedWithdrawalTarget == .transparent,
           !IdentityWithdrawViewModel.withdrawalCreditsRange.contains(creditsPreview) {
            return false
        }
        return creditsPreview <= IdentityWithdrawViewModel.spendableCredits(
            balanceCredits: identityBalanceCredits,
            target: resolvedWithdrawalTarget)
    }

    private var canContinueToIdentity: Bool {
        guard identityId != nil,
              dashDuffsUnsigned >= IdentityTopUpViewModel.customMinimumDuffs
        else { return false }
        switch source {
        case .core:
            return dashDuffsUnsigned <= coreSpendableDuffs
        case .platform:
            guard let ceiling = platformIdentityFundableDuffs else { return false }
            return dashDuffsUnsigned <= ceiling
        case .shielded:
            return canAffordShieldedSpend(reserveCredits: feeReserveCredits)
        }
    }

    /// Fee/selection headroom (credits) the SDK requires ON TOP of the amount
    /// for the active route, used by `canContinue` and Max. `nil` means the
    /// requirement is currently unavailable for a fee-reserved route → callers
    /// fail closed (block). A literal `0` (the asset-lock route) is NOT `nil` —
    /// that route reserves nothing from the source balance.
    private var feeReserveCredits: UInt64? {
        if isIdentitySource {
            // Charged to the identity on top of the amount, and unpriced by
            // the SDK — the conservative reserve is what bounds the spend.
            return IdentityWithdrawViewModel.feeReserveCredits(
                target: resolvedWithdrawalTarget)
        }
        if isIdentityDestination {
            switch source {
            case .core:
                // Asset lock — the processing fee is carved from the locked
                // value, nothing is reserved from the source balance.
                return 0
            case .platform:
                // Governed by the funding planner's own headroom, already
                // folded into `platformIdentityFundableDuffs`.
                return nil
            case .shielded:
                // The pool fee scales with the spent notes — reserve the
                // worst case, as the Shielded → Platform route below does.
                return try? SwiftDashSDKHost.shared.manager?.estimateShieldedFee(
                    kind: .identityTopUpFromPool,
                    numActions: ShieldedActionBudget.maxActionsPerTransition)
            }
        }
        switch route {
        case .coreToShielded, .coreToPlatform:
            // Both Core-funded routes charge their fee/headroom ON TOP of the
            // amount, but duff-denominated and enforced in the route branches
            // (`canContinue`, Max) directly. Neither reserves credits from
            // the source balance here.
            return 0
        case .platformToShielded:
            // Governed by the SDK's account/address-aware shield preflight.
            return nil
        case .shieldedToCore:
            // The withdraw/unshield fee scales with the number of spent notes;
            // the SDK recomputes it from real note selection at send time.
            // Reserve the worst case the 20 KiB state-transition limit admits
            // (`ShieldedActionBudget.maxActionsPerTransition`) so a fragmented
            // wallet can't pass the affordability check and then fail SDK note
            // selection. The withdrawal also carries the Core fee on top of
            // what the recipient receives.
            return Self.shieldedWithdrawalFeeCredits(
                numActions: ShieldedActionBudget.maxActionsPerTransition)
        case .shieldedToPlatform:
            return try? SwiftDashSDKHost.shared.manager?.estimateShieldedFee(
                kind: .unshield,
                numActions: ShieldedActionBudget.maxActionsPerTransition)
        case .platformToCore:
            // The SDK reserves the transition fee when it plans the amount;
            // the app adds no reserve of its own.
            return 0
        }
    }

    /// Fee and Total of the confirm sheet for the transfer on screen, frozen
    /// into the submission at Continue. Lives here because fee math is banned
    /// inside View structs. `shieldedQuote`: the plan a spend from the shielded
    /// pool was priced with (`priceShieldedSpend`); without it such a spend
    /// has no figures.
    func confirmCost(shieldedQuote: ShieldedSpendQuote?) -> TransferCost {
        if isCoreShieldedDrain { return .coreDrain(coreShieldedDrainConfirmation) }
        if isIdentitySource {
            // The SDK has no estimate for either transition.
            return IdentityWithdrawViewModel.confirmCost(
                amountDuffs: dashDuffsUnsigned, target: resolvedWithdrawalTarget)
        }
        if isIdentityDestination {
            switch source {
            case .shielded:
                return .shieldedPool(shieldedQuote)
            case .platform:
                return .estimatedOnTop(
                    amountDuffs: dashDuffsUnsigned, feeCredits: IdentityTopUpViewModel.observedTopUpTransitionFeeCredits)
            case .core:
                return .estimatedFromAmount(
                    amountDuffs: dashDuffsUnsigned, feeCredits: IdentityTopUpViewModel.observedTopUpTransitionFeeCredits)
            }
        }
        switch route {
        case .coreToShielded, .coreToPlatform:
            return coreLockCost
        case .shieldedToCore, .shieldedToPlatform:
            return .shieldedPool(shieldedQuote)
        case .platformToShielded:
            // Shield (Type 15): the most the SDK budgets for it.
            return .platformAddresses(amountDuffs: dashDuffsUnsigned, feeCredits: platformFeeLimitCredits)
        case .platformToCore:
            // The transition fee the SDK reported for this amount and holds
            // the withdrawal to, and the Core fee.
            return .platformAddresses(amountDuffs: dashDuffsUnsigned, feeCredits: platformWithdrawalFeeCredits)
        }
    }

    /// The cost of a Core-funded route: the lock charges the pool fee rounded
    /// up to a whole duff, or the whole static reserve of the address funding,
    /// and its inputs pay the Core miner fee on top. Any reserve the funding
    /// does not use stays in the Platform balance.
    private var coreLockCost: TransferCost {
        .coreLock(
            lockDuffs: coreRouteLockDuffs,
            feeDuffs: route == .coreToShielded
                ? CoreToShieldedAmountPolicy.currentPoolFeeDuffs : CoreToPlatformAmountPolicy.currentReserveDuffs,
            minerFeeDuffs: coreAssetLockFeeDuffs)
    }

    // MARK: - Pricing a spend from the shielded pool

    /// Set while Continue waits for the plan of a spend from the shielded pool.
    @Published private(set) var isPricingShieldedSpend = false

    /// Prices a spend on the wallet's notes; a test replaces it.
    var makeShieldedQuote: @MainActor (ShieldedSpendQuote.Purpose, UInt64) async throws -> ShieldedSpendQuote = {
        try await ShieldedSpendQuote.current(purpose: $0, recipientCredits: $1)
    }

    /// Whether the transfer on screen spends notes of the shielded pool.
    var spendsShieldedPool: Bool {
        if isIdentitySource { return false }
        if isIdentityDestination { return source == .shielded }
        return route == .shieldedToCore || route == .shieldedToPlatform
    }

    private var shieldedSpendPurpose: ShieldedSpendQuote.Purpose? {
        if isIdentityDestination { return .identityTopUp }
        return route == .shieldedToCore ? ShieldedSpendQuote.ownWithdrawalPurpose() : .unshield
    }

    /// The exact fee and total of the amount on screen, for the confirm sheet.
    /// `nil` when the notes could not be priced, which the line under the
    /// amount then says, or when the transfer on screen changed meanwhile.
    func priceShieldedSpend() async -> ShieldedSpendQuote? {
        guard spendsShieldedPool, !isPricingShieldedSpend else { return nil }
        guard let purpose = shieldedSpendPurpose else {
            routeMaxNotice = ShieldedTransferCoordinator.CoordinatorError.noReceiveAddress.localizedDescription
            return nil
        }
        let asked = (route: route, toIdentity: isIdentityDestination, credits: creditsPreview)
        isPricingShieldedSpend = true
        defer { isPricingShieldedSpend = false }
        routeMaxNotice = nil
        let result: Result<ShieldedSpendQuote, Error>
        do {
            result = .success(try await makeShieldedQuote(purpose, asked.credits))
        } catch {
            result = .failure(error)
        }
        guard spendsShieldedPool, asked == (route, isIdentityDestination, creditsPreview) else { return nil }
        switch result {
        case .success(let quote):
            return quote
        case .failure(let error):
            DWLogger.log("Internal transfer: a Shielded spend could not be priced (\(type(of: error)))")
            routeMaxNotice = ShieldedSpendQuote.pricingFailureText(error, purpose: purpose)
            return nil
        }
    }

    /// The fee of a Shielded → Core withdrawal spending `numActions` actions:
    /// the shielded withdrawal fee and the Core fee (`WithdrawalCoreFee`),
    /// both carried on top of what the recipient receives. `nil` when the
    /// SDK has no estimate. The Send screen shows the same figure.
    static func shieldedWithdrawalFeeCredits(numActions: Int) -> UInt64? {
        guard let shieldedFee = try? SwiftDashSDKHost.shared.manager?.estimateShieldedFee(
            kind: .withdrawal, numActions: numActions)
        else { return nil }
        let (total, overflow) = shieldedFee.addingReportingOverflow(WithdrawalCoreFee.feeCredits)
        return overflow ? nil : total
    }

    /// The exact L1 lock value the Core → Platform submission will execute:
    /// amount + static reserve. Resolved here (fee math is banned in View
    /// structs) and FROZEN into the confirmation at Continue — the coordinator
    /// receives this value verbatim and never recomputes it, so the Total the
    /// user confirms is exactly the lock executed.
    var coreToPlatformLockValueDuffs: UInt64? {
        guard route == .coreToPlatform,
              let reserveCredits = CoreToPlatformAmountPolicy.currentReserveCredits
        else { return nil }
        return CoreToPlatformAmountPolicy.lockValueDuffs(
            forAmountDuffs: dashDuffsUnsigned,
            reserveCredits: reserveCredits)
    }

    /// The asset-lock value a Core-funded route builds for the typed amount.
    private var coreRouteLockDuffs: UInt64? {
        switch route {
        case .coreToShielded:
            guard let poolFeeCredits = CoreToShieldedAmountPolicy.poolFeeCredits else { return nil }
            return CoreToShieldedAmountPolicy.lockValueDuffs(forAmountDuffs: dashDuffsUnsigned, poolFeeCredits: poolFeeCredits)
        case .coreToPlatform:
            return coreToPlatformLockValueDuffs
        case .platformToShielded, .shieldedToCore, .shieldedToPlatform, .platformToCore:
            return nil
        }
    }

    /// The Core miner fee of that lock (`AssetLockFeeQuote`): what the
    /// confirmation shows and the SDK takes as the lock's fee ceiling. Nil
    /// when the coins cannot be read or cannot cover the lock.
    var coreAssetLockFeeDuffs: UInt64? {
        if let pinnedCoreAssetLockFeeDuffs { return pinnedCoreAssetLockFeeDuffs }
        guard let lockDuffs = coreRouteLockDuffs, let values = finalPooledUtxoValues else { return nil }
        return AssetLockFeeQuote.feeDuffs(lockDuffs: lockDuffs, finalCoinValues: values)
    }

    /// Set only while `withOneCoinSnapshot` runs.
    private var pinnedCoreAssetLockFeeDuffs: UInt64??

    /// Runs `body` with the asset lock's miner fee read once, so the confirm
    /// sheet's cost and the fee ceiling passed to the SDK come from the same
    /// coins.
    func withOneCoinSnapshot<Result>(_ body: () -> Result) -> Result {
        pinnedCoreAssetLockFeeDuffs = .some(coreAssetLockFeeDuffs)
        defer { pinnedCoreAssetLockFeeDuffs = nil }
        return body()
    }

    /// The largest asset lock the Core-funded routes can build, or nil when
    /// the coins cannot be read.
    private var coreAssetLockMaxDuffs: UInt64? {
        finalPooledUtxoValues.map { AssetLockInputPolicy.maxLockDuffs(utxoValues: $0) }
    }

    /// The values of the pooled coins an asset lock may spend (final only).
    private var finalPooledUtxoValues: [UInt64]? {
        AssetLockFeeQuote.finalPooledCoinValues()
    }

    /// `parsedDashAmount` in duffs, for SDK calls and balance compares.
    var dashDuffsUnsigned: UInt64 {
        parsedDashAmount.plainDashAmount
    }

    /// Fiat-formatted DASH amount — always returns the fiat representation
    /// regardless of `unit`. Used by the confirm sheet which always shows
    /// fiat alongside the credits.
    var fiatAmountString: String {
        CurrencyExchanger.shared.fiatAmountString(for: parsedDashAmount)
    }

    /// Currency symbol for the active fiat (e.g. `$`). Used by the view to
    /// prefix the big-number text in FIAT mode.
    var primaryCurrencySymbol: String {
        NumberFormatter.fiatFormatter.currencySymbol ?? ""
    }

    /// The small grey line under the big number. Shows whichever unit is *not*
    /// currently the input unit.
    var secondaryDisplayString: String {
        switch unit {
        case .dash:
            return CurrencyExchanger.shared.fiatAmountString(for: parsedDashAmount)
        case .fiat:
            return parsedDashAmount.formattedDashAmount
        }
    }

    /// Credit amount handed to the SDK, aligned to the displayed duff precision
    /// (1 duff = 1000 credits) so the confirm sheet's DASH amount exactly equals
    /// what gets submitted — no sub-duff dust that shows as 0 but transfers a
    /// nonzero credit amount. Decimal keeps the conversion overflow-safe for
    /// absurd inputs (saturates rather than trapping).
    var creditsPreview: UInt64 {
        if isFullShieldedSweep, let shieldedSweepAmountCredits {
            return shieldedSweepAmountCredits
        }
        return NSDecimalNumber(decimal: Decimal(dashDuffsUnsigned) * 1000).uint64Value
    }

    /// The transfer amount as DASH (no currency symbol), for the
    /// "You will transfer" preview line. Credits are never shown to the user;
    /// `creditsPreview` (the raw integer) is kept only for SDK args + the
    /// reverse balance check.
    var dashAmountFormatted: String {
        parsedDashAmount.formattedDashAmountWithoutCurrencySymbol
    }

    /// Formatted BIP44 balance as DASH for the balance cards — display
    /// precision only (max 5 fraction digits); full precision stays
    /// everywhere amounts are typed or submitted.
    var coreBalanceFormatted: String {
        Self.cardBalanceString(duffs: coreBalanceDuffs)
    }

    /// Formatted Platform Payment balance as DASH for the balance cards
    /// (max 5 fraction digits). The credits-to-duffs conversion is `/ 1000`
    /// (1e8 duffs per DASH vs 1e11 credits per DASH).
    var platformCreditsFormatted: String {
        guard platformBalanceState.isAvailable else { return "—" }
        return Self.cardBalanceString(duffs: platformCredits / 1000)
    }

    /// Formatted live shielded balance as DASH for the balance cards
    /// (max 5 fraction digits). Credits → duffs is `/ 1000`.
    var shieldedBalanceFormatted: String {
        guard shieldedBalanceState.isAvailable else { return "—" }
        return Self.cardBalanceString(duffs: shieldedBalance / 1000)
    }

    /// Formatted identity credit balance as DASH for the destination picker's
    /// Identity row (max 5 fraction digits). Reads zero until
    /// `refreshIdentitySnapshot` has run, which `init` does eagerly so the row
    /// is right before the destination is ever selected.
    var identityBalanceFormatted: String {
        Self.cardBalanceString(duffs: identityBalanceCredits / 1000)
    }

    /// Active fiat currency code (e.g. "THB") — the amount row's second
    /// unit pill label.
    var fiatCurrencyCode: String {
        App.fiatCurrency
    }

    /// Card-row balance display: plain decimal, no grouping, at most 5
    /// fraction digits so long balances don't wrap the card.
    /// Internal — the Send screen's source cards use the same format.
    ///
    /// Truncates rather than rounds: half-even rounding would render 0.39999999
    /// as "0.4", so the card would claim more than Max can ever fill and the
    /// difference reads as a broken Max button.
    static func cardBalanceString(duffs: UInt64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 5
        formatter.roundingMode = .down
        return formatter.string(from: NSDecimalNumber(decimal: duffs.dashAmount))
            ?? duffs.formattedDashAmountWithoutCurrencySymbol
    }

    /// Source-aware Max fill. Keeps the same unit semantics — DASH or fiat —
    /// but draws the upper bound from whichever bucket the user picked.
    func fillMaxFromWallet() {
        // The user's Max is their edit, like typing, even when it writes the
        // amount already there: it ends the hand-off, and a cleared amount is
        // not given back over it.
        endTransferHandOff()
        if route == .coreToShielded, !isIdentitySource, !isIdentityDestination {
            clearMaxSelection()
            coreDrainMax.select()
            return
        }
        if hasUnavailableSourceBalance {
            clearMaxSelection()
            routeMaxNotice = String(localized: "Balance unavailable", comment: "Internal transfer › Max: error when Max is tapped but the source balance could not be loaded.")
            return
        }
        if isIdentitySource {
            fillIdentityWithdrawalMax()
            return
        }
        if route == .platformToShielded {
            fillPlatformShieldMax()
            return
        }

        // Platform → Core looks its maximum up first: with none known the tap
        // must leave the amount as it is, and clearing the selection would
        // already change it (an earlier Max keeps its exact duffs behind a
        // rounded fiat text).
        var platformWithdrawalMaximum: UInt64?
        if route == .platformToCore {
            guard let maximum = platformWithdrawalMaximumForMax() else { return }
            platformWithdrawalMaximum = maximum
        }
        // A sweep outside Platform's withdrawal range is no Max either: a typed amount stays, an earlier Max goes
        // with its amount (its text is no typed amount), and the notice says why.
        let sweep = shieldedSweepForMax()
        if let refusal = SendViewModel.sweepRangeRefusal(sweep) {
            if maxAmountDuffs != nil || isFullShieldedSweep {
                clearMaxSelection()
                isApplyingMax = true
                applyMaxAmountText(0)
                isApplyingMax = false
            }
            routeMaxNotice = refusal
            return
        }

        clearMaxSelection()
        let sourceDuffs: UInt64
        switch route {
        case .coreToShielded:
            // The eligible Core-to-own-Shielded route was handled above.
            // Identity destinations do not offer Max.
            return
        case .coreToPlatform:
            // Fee-on-top Max: the lock is amount + static reserve, so the
            // largest topup is the largest lock the final coins fund (all of
            // them, no change) minus that reserve.
            guard let reserveCredits = CoreToPlatformAmountPolicy.currentReserveCredits,
                  let lockMaxDuffs = coreAssetLockMaxDuffs else {
                routeMaxNotice = Self.feeEstimateUnavailableMessage
                sourceDuffs = 0
                break
            }
            sourceDuffs = CoreToPlatformAmountPolicy.maxAmountDuffs(
                spendableDuffs: min(coreSpendableDuffs, lockMaxDuffs),
                reserveCredits: reserveCredits)
            if coreSpendableDuffs == 0 {
                routeMaxNotice = Self.coreZeroMaxMessage(
                    totalDuffs: coreBalanceDuffs,
                    confirmedSpendableDuffs: SwiftDashSDKWalletState.shared.balance?.spendable ?? 0,
                    excludedFromPoolDuffs: SwiftDashSDKWalletState.shared.excludedFromSendPoolDuffs)
            } else if sourceDuffs == 0 {
                // New with the fee-on-top reserve: a balance that cannot carry
                // the reserve fills 0, which needs a reason like the shielded
                // branch above rather than a silently empty amount.
                routeMaxNotice = Self.feeReserveExceedsBalanceMessage(route.source)
            }
            // No notice for a Max below the total — same reason as the
            // shielded branch above.
        case .platformToShielded:
            // Handled above because an unresolved async preflight must preserve
            // the user's current text while queueing the Max request.
            return
        case .shieldedToCore, .shieldedToPlatform:
            guard let sweep else { return }
            switch sweep.availability {
            case .ready(let plan):
                // A remainder the plan leaves behind gets no notice either:
                // the slot under the amount carries errors only. A
                // withdrawal's recipient receives the plan less the Core fee.
                let recipientCredits = ShieldedTransferCoordinator.recipientCredits(
                    ofSpend: plan.amountCredits, feeKind: sweep.feeKind)
                if sweep.feeKind == .withdrawal,
                   recipientCredits < IdentityWithdrawViewModel.minimumWithdrawalCredits {
                    // The notes cover the pool fee but not the Core fee and
                    // the withdrawal minimum on top: say so rather than fill 0.
                    routeMaxNotice = InternalTransferViewModel.feeReserveExceedsBalanceMessage(.shielded)
                    sourceDuffs = 0
                    break
                }
                isFullShieldedSweep = true
                shieldedSweepAmountCredits = recipientCredits
                sourceDuffs = recipientCredits / 1000
            case .waitingForConfirmation(let credits):
                routeMaxNotice = Self.shieldedConfirmingMessage(credits)
                sourceDuffs = 0
            case .insufficientForFee:
                routeMaxNotice = Self.feeReserveExceedsBalanceMessage(.shielded)
                sourceDuffs = 0
            case .unavailable:
                routeMaxNotice = String(
                    localized: "Your Shielded balance is not ready to spend. Sync and try Max again.",
                    comment: "Internal transfer › Max: error when the private (Shielded) balance is not ready to spend yet; Max = the button that fills in the largest amount.")
                sourceDuffs = 0
            }
        case .platformToCore:
            guard let platformWithdrawalMaximum else { return }
            sourceDuffs = platformWithdrawalMaximum
        }

        isApplyingMax = true
        defer { isApplyingMax = false }
        applyMaxAmountText(sourceDuffs)
    }

    /// Identity Max: the credit balance less the fee reserve the transition
    /// is charged on top. Wait for the shared balance refresh before deriving
    /// an amount from the persisted snapshot.
    ///
    /// A Max below the balance card is not worth a notice — the slot under
    /// the amount carries errors only, and the fee belongs on the confirm
    /// sheet, not in a line that reads as one.
    private func fillIdentityWithdrawalMax() {
        guard !isIdentityBalanceRefreshing else {
            routeMaxNotice = Self.identityBalanceRefreshingMessage
            return
        }
        clearMaxSelection()
        // A withdrawal to Core is not a sweep: above Platform's maximum it fills the maximum.
        let spendable = min(IdentityWithdrawViewModel.spendableCredits(
            balanceCredits: identityBalanceCredits, target: resolvedWithdrawalTarget),
            resolvedWithdrawalTarget == .transparent ? IdentityWithdrawViewModel.maximumWithdrawalCredits : .max)
        // Credits below one duff cannot be sent either, so a remainder under
        // 1000 credits fills "0" just like an empty one and needs the same
        // explanation.
        let spendableDuffs = spendable / 1000
        if spendableDuffs == 0 {
            routeMaxNotice = Self.feeReserveExceedsIdentityBalanceMessage
        }

        isApplyingMax = true
        defer { isApplyingMax = false }
        applyMaxAmountText(spendableDuffs)
    }

    private static let identityBalanceRefreshingMessage = String(
        localized: "Refreshing balance…", comment: "Identity transfer waits for the network balance before Max or Continue")

    private static let feeReserveExceedsIdentityBalanceMessage = String(
        localized: "Your Identity balance is too low to cover the transfer fee.",
        comment: "Identity withdrawal — balance below the fee reserve")

    /// Platform Max is asynchronous because only the Rust wallet knows which
    /// address suffix its shield builder can select. If that answer is not
    /// ready, remember the user's intent and leave the current text untouched.
    private func fillPlatformShieldMax() {
        if awaitingPlatformShieldResync {
            isPlatformShieldMaxQueued = true
            routeMaxNotice = Self.platformShieldResyncInProgressMessage
            startManualPlatformShieldResyncIfNeeded()
            return
        }
        guard !isPlatformShieldPreflightLoading,
              let capacity = platformShieldCapacity
        else {
            isPlatformShieldMaxQueued = true
            routeMaxNotice = Self.platformShieldPreflightLoadingMessage
            refreshPlatformShieldPreflightIfNeeded()
            return
        }

        applyPlatformShieldMax(capacity)
    }

    private func applyPlatformShieldMax(_ capacity: PlatformShieldCapacity) {
        let preservesCapacityChangeNotice = hasPlatformShieldCapacityChangeNotice
        let preservedNotice = preservesCapacityChangeNotice ? maxNotice : nil
        clearMaxSelection()

        let sourceDuffs = PlatformShieldAmountPolicy.maximumDuffs(capacity: capacity)
        isApplyingMax = true
        applyMaxAmountText(sourceDuffs)
        isApplyingMax = false
        isPlatformShieldMaxDerived = true

        if let preservedNotice {
            routeMaxNotice = preservedNotice
            hasPlatformShieldCapacityChangeNotice = true
        } else if sourceDuffs == 0 {
            routeMaxNotice = PlatformShieldAmountPolicy.maxUnavailableMessage(
                capacity: capacity,
                headroom: Self.platformShieldHeadroomUnavailableMessage,
                empty: Self.emptyBalanceMessage(.platform))
        }
        // No notice for a Max below the balance card — same reason as the
        // Core branches of `fillMaxFromWallet`.
    }

    /// Render Max in the selected input unit while retaining `duffs` as the
    /// executable amount. In fiat mode the visible cents are approximate;
    /// converting those rounded cents back to DASH caused Max to exceed the
    /// balance and disabled Continue.
    private func applyMaxAmountText(_ duffs: UInt64) {
        guard duffs > 0 else {
            maxAmountDuffs = nil
            amountText = "0"
            return
        }

        maxAmountDuffs = duffs
        switch unit {
        case .dash:
            amountText = duffs.formattedDashAmountWithoutCurrencySymbol
        case .fiat:
            let dashDecimal = duffs.dashAmount
            if let fiat = try? CurrencyExchanger.shared.convertDash(amount: dashDecimal, to: App.fiatCurrency) {
                amountText = Self.formatTyped(fiat, fractionDigits: 2)
            } else {
                maxAmountDuffs = nil
                amountText = "0"
            }
        }
    }

    /// The pool's sweep on the current route, read once per Max tap: the
    /// range check (`SendViewModel.sweepRangeRefusal`) and the amount it
    /// fills come from the same plan.
    private func shieldedSweepForMax() -> ShieldedSweepForMax? {
        let feeKind: PlatformWalletManager.ShieldedFeeKind
        switch route {
        case .shieldedToCore: feeKind = .withdrawal
        case .shieldedToPlatform: feeKind = .unshield
        case .coreToShielded, .platformToShielded, .coreToPlatform, .platformToCore: return nil
        }
        return (feeKind, ShieldedTransferCoordinator.sweepAvailability(feeKind: feeKind))
    }

    private func clearMaxSelection() {
        coreDrainMax.clear()
        maxAmountDuffs = nil
        isFullShieldedSweep = false
        shieldedSweepAmountCredits = nil
        isPlatformShieldMaxDerived = false
        isPlatformShieldMaxQueued = false
        hasPlatformShieldCapacityChangeNotice = false
        routeMaxNotice = nil
    }

    /// The amount Max fills on Platform → Core: the latest maximum the SDK's
    /// amount planner reported. `nil` when none is known; the reason is then
    /// on screen, the question is asked again for the next tap, and the
    /// caller must leave the amount and the current Max selection untouched.
    private func platformWithdrawalMaximumForMax() -> UInt64? {
        // Read before the retry below, which clears the answer it is read
        // from.
        let knownMaximum = platformWithdrawableDuffs
        if PlatformWithdrawalAmountPolicy.shouldRecheckOnMax(state: withdrawalAmountState) {
            withdrawalAmountChecker.retry()
        }
        if knownMaximum == nil {
            let notice = PlatformWithdrawalAmountPolicy.maxUnavailableNotice(
                probe: withdrawalMaxProbe,
                noReasonMessage: Self.feeReserveExceedsBalanceMessage(route.source),
                unavailableMessage: Self.platformWithdrawalPreflightUnavailableMessage)
            routeMaxNotice = notice
            withdrawalMaxNotice = notice
            if withdrawalPreflightTask == nil {
                withdrawalMaxProbe = .idle
                startWithdrawalPreflightIfNeeded()
            }
        }
        return knownMaximum
    }

    /// Takes down or replaces the line Max left, but only if it is still the
    /// one on screen: an amount edit or another route's notice has otherwise
    /// already replaced it.
    private func updateWithdrawalMaxNotice(to notice: String?) {
        guard let shown = withdrawalMaxNotice else { return }
        withdrawalMaxNotice = nil
        guard routeMaxNotice == shown else { return }
        routeMaxNotice = notice
        withdrawalMaxNotice = notice
    }

    /// Kick off (or re-arm) the question Max fills from: what is the most one
    /// Platform → Core withdrawal can carry. Split out of `routeDidChange` so
    /// Max can retry an attempt that failed, instead of leaving the route
    /// stuck at 0 until the user toggles the route.
    private func startWithdrawalPreflightIfNeeded() {
        guard route == .platformToCore, withdrawalPreflightTask == nil else { return }
        let balance = platformCredits
        withdrawalMaxProbeBalance = balance
        let amount = PlatformWithdrawalAmountPolicy.maxProbeCredits
        withdrawalMaxProbe = .asking
        withdrawalPreflightTask = Task { [weak self] in
            let result = try? await PlatformWithdrawalAmountCheck.preflight(recipientCredits: amount)
            guard let self, !Task.isCancelled else { return }
            self.withdrawalMaxProbe = result.map { .answered($0) } ?? .failed
            self.withdrawalPreflightTask = nil
            if self.withdrawalMaxNotice != nil {
                self.updateWithdrawalMaxNotice(to: PlatformWithdrawalAmountPolicy.maxNoticeAfterProbe(
                    probe: self.withdrawalMaxProbe,
                    amountState: self.withdrawalAmountState,
                    noReasonMessage: Self.feeReserveExceedsBalanceMessage(self.route.source),
                    unavailableMessage: Self.platformWithdrawalPreflightUnavailableMessage))
            }
        }
    }

    private func refreshPlatformShieldPreflightIfNeeded() {
        guard route == .platformToShielded,
              platformShieldPreflightTask == nil
        else { return }
        refreshPlatformShieldPreflight()
    }

    /// User-driven escape for an offline/failed scheduled resync. It retries
    /// Platform sync, never the cache-only preflight. The stale-cache barrier
    /// remains until `$platformBalance` publishes; completion merely re-arms
    /// the button so a later tap can try one more time.
    private func startManualPlatformShieldResyncIfNeeded() {
        guard PlatformShieldAmountPolicy.shouldStartManualResync(
            awaitingPlatformResync: awaitingPlatformShieldResync,
            retryInFlight: platformShieldManualResyncTask != nil)
        else { return }

        platformShieldManualResyncTask = Task { [weak self] in
            await PlatformAddressSyncCoordinator.shared.syncNow()
            guard let self, !Task.isCancelled else { return }
            self.platformShieldManualResyncTask = nil
            if self.awaitingPlatformShieldResync {
                self.routeMaxNotice = Self.platformShieldCapacityRefreshRequiredMessage
            }
        }
    }

    /// Replaces any in-flight result and advances a generation token. The SDK
    /// call may not observe Swift task cancellation immediately, so the token
    /// also prevents a late result from an older balance snapshot winning.
    private func refreshPlatformShieldPreflight(
        after event: PlatformShieldAmountPolicy.PreflightRefreshEvent = .other
    ) {
        guard route == .platformToShielded,
              PlatformShieldAmountPolicy.shouldRefreshPreflight(
                after: event,
                awaitingPlatformResync: awaitingPlatformShieldResync)
        else { return }

        if case .balancePublished = event {
            awaitingPlatformShieldResync = false
        }

        platformShieldPreflightGeneration &+= 1
        let generation = platformShieldPreflightGeneration
        platformShieldPreflightTask?.cancel()
        platformShieldCapacity = nil
        isPlatformShieldPreflightLoading = true
        if isPlatformShieldMaxDerived && !hasPlatformShieldCapacityChangeNotice {
            routeMaxNotice = Self.platformShieldPreflightLoadingMessage
        }

        platformShieldPreflightTask = Task { [weak self] in
            do {
                let result = try await PlatformAddressSyncCoordinator.shared.preflightShield()
                guard let self,
                      !Task.isCancelled,
                      self.route == .platformToShielded,
                      self.platformShieldPreflightGeneration == generation
                else { return }

                let capacity = PlatformShieldCapacity(result)
                self.platformShieldCapacity = capacity
                self.isPlatformShieldPreflightLoading = false
                self.platformShieldPreflightTask = nil

                if self.hasPlatformShieldCapacityChangeNotice {
                    self.routeMaxNotice = Self.platformShieldCapacityChangedMessage(
                        maxShieldableCredits: capacity.maxShieldableCredits)
                }

                if self.isPlatformShieldMaxDerived || self.isPlatformShieldMaxQueued {
                    self.applyPlatformShieldMax(capacity)
                }
            } catch {
                guard let self,
                      !Task.isCancelled,
                      self.route == .platformToShielded,
                      self.platformShieldPreflightGeneration == generation
                else { return }

                self.platformShieldCapacity = nil
                self.isPlatformShieldPreflightLoading = false
                self.platformShieldPreflightTask = nil
                if !self.hasPlatformShieldCapacityChangeNotice
                    && (self.isPlatformShieldMaxQueued || self.isPlatformShieldMaxDerived) {
                    self.routeMaxNotice = Self.platformShieldPreflightUnavailableMessage
                }
            }
        }
    }

    private func cancelPlatformShieldPreflight() {
        platformShieldPreflightGeneration &+= 1
        platformShieldPreflightTask?.cancel()
        platformShieldPreflightTask = nil
        platformShieldCapacity = nil
        isPlatformShieldPreflightLoading = false
        isPlatformShieldMaxQueued = false
        awaitingPlatformShieldResync =
            PlatformShieldAmountPolicy.awaitingPlatformResync(
                current: awaitingPlatformShieldResync,
                after: .other)
    }

    /// Called when Confirm's last-moment preflight no longer covers the frozen
    /// submitted amount. The sheet is dismissed by its host. A Max-derived
    /// amount follows the new ceiling; manual input remains verbatim and fails
    /// validation until the user edits it.
    func handlePlatformShieldCapacityChanged(
        maxShieldableCredits: UInt64?,
        submittedAmountWasMax: Bool
    ) {
        guard route == .platformToShielded else { return }

        let refreshedDuffs = PlatformShieldAmountPolicy.amountAfterCapacityChange(
            currentDuffs: dashDuffsUnsigned,
            wasMaxDerived: submittedAmountWasMax,
            maxShieldableCredits: maxShieldableCredits)

        if submittedAmountWasMax, maxShieldableCredits != nil {
            isApplyingMax = true
            applyMaxAmountText(refreshedDuffs)
            isApplyingMax = false
            isPlatformShieldMaxDerived = true
        } else if submittedAmountWasMax {
            // The typed SDK failure proves the submitted Max is stale, but the
            // cache cannot yet provide a truthful replacement.
            // Preserve it visually and keep its Max provenance so the next
            // successful refresh can replace it; affordability stays closed.
            isPlatformShieldMaxDerived = true
        } else {
            maxAmountDuffs = nil
            isPlatformShieldMaxDerived = false
        }

        isPlatformShieldMaxQueued = false
        hasPlatformShieldCapacityChangeNotice = true
        if let maxShieldableCredits {
            awaitingPlatformShieldResync = false
            routeMaxNotice = Self.platformShieldCapacityChangedMessage(
                maxShieldableCredits: maxShieldableCredits)
            refreshPlatformShieldPreflight()
        } else {
            routeMaxNotice = Self.platformShieldCapacityRefreshRequiredMessage
            // Fail closed until the coordinator's scheduled Platform sync
            // publishes a balance snapshot. Do not re-read the cache here.
            platformShieldPreflightGeneration &+= 1
            platformShieldPreflightTask?.cancel()
            platformShieldPreflightTask = nil
            platformShieldCapacity = nil
            isPlatformShieldPreflightLoading = false
            awaitingPlatformShieldResync = true
        }
    }

    /// Why a Core Max produced nothing, told apart by the three states that
    /// reach it: no funds at all, funds that are still confirming, and a
    /// confirmed balance too small to also cover the L1 fee.
    ///
    /// Shared with the classic send amount screen (`SendAmountModel`), which
    /// runs the same Core Max against the same balance and must explain a
    /// zero result in the same words. `nonisolated` so that caller — which
    /// is not main-actor bound — can reach it; the body is pure string work.
    nonisolated static func coreZeroMaxMessage(
        totalDuffs: UInt64,
        confirmedSpendableDuffs: UInt64,
        excludedFromPoolDuffs: UInt64 = 0
    ) -> String {
        guard totalDuffs > 0 else { return emptyBalanceMessage(.core) }
        guard confirmedSpendableDuffs > 0 else {
            return String(localized: "None of your \(totalDuffs.formattedDashAmountWithoutCurrencySymbol) DASH is spendable yet — it is still confirming.",
                comment: "Send or Internal transfer › Max: error when none of the Core balance is confirmed yet. %@ = the balance, a number of Dash.")
        }
        // Confirmed, but none of it in an account a send draws on — the
        // CoinJoin-only wallet. Saying the balance cannot cover the fee would
        // be false: it is large enough, it is simply the wrong kind of money,
        // and no amount of waiting changes that.
        let poolable = confirmedSpendableDuffs
            - min(excludedFromPoolDuffs, confirmedSpendableDuffs)
        guard poolable > 0 else {
            return String(localized: "Your \(confirmedSpendableDuffs.formattedDashAmountWithoutCurrencySymbol) DASH is in mixed coins, which a send cannot use — move them to your spendable balance first.",
                comment: "Send or Internal transfer › Max: error, all confirmed funds are mixed (CoinJoin) coins a send cannot use. %@ = their amount (Dash).")
        }
        return feeReserveExceedsBalanceMessage(.core)
    }

    // Shared with `SendViewModel`'s Platform → external Shielded route,
    // which runs the same preflight — hence `internal`, not `private`.
    static let platformShieldPreflightLoadingMessage = String(
        localized: "Checking how much of your Platform balance can be moved…",
        comment: "Platform to Shielded preflight in progress")

    static let platformShieldPreflightUnavailableMessage = String(
        localized: "Could not check the available Platform balance. Sync and try again.",
        comment: "Platform to Shielded preflight failed")

    /// The withdrawal preflight threw rather than returning a verdict. Shared
    /// with the external Send form, which runs the same route.
    static let platformWithdrawalPreflightUnavailableMessage = String(
        localized: "Could not check the withdrawable Platform balance. Sync and try again.",
        comment: "Platform to Core withdrawal preflight failed")

    private static let platformShieldCapacityRefreshRequiredMessage = String(
        localized: "Your available Platform balance changed, but the new maximum could not be checked. The amount was not changed. Sync and try again.",
        comment: "Platform Shield capacity changed but refresh failed")

    private static let platformShieldResyncInProgressMessage = String(
        localized: "Refreshing your Platform balance before checking the new maximum…",
        comment: "Platform Shield manual resync in progress")

    // Shared with `SendViewModel` — see the note above.
    static let platformShieldHeadroomUnavailableMessage = String(
        localized: "Your Platform balance cannot currently cover the Shield transfer selection headroom.",
        comment: "Platform balance cannot fund shield selection headroom")

    private static func platformShieldCapacityChangedMessage(
        maxShieldableCredits: UInt64
    ) -> String {
        let maxDuffs = maxShieldableCredits / 1000
        guard maxDuffs > 0 else {
            return String(
                localized: "Your available Platform balance changed and can no longer cover this Shield transfer. Review the amount and try again.",
                comment: "Platform Shield capacity changed to zero")
        }
        let formatted = maxDuffs.formattedDashAmountWithoutCurrencySymbol
        return String(localized: "Your available Platform balance changed. The new maximum is \(formatted) DASH. Review it and confirm again.",
            comment: "Internal transfer: error when the available Platform balance changed before the user confirmed. %@ = the new maximum, a number of Dash.")
    }

    /// Shared with `SendViewModel`'s Core → Shielded Max (same fee-on-top
    /// envelope) — keep `internal`.
    nonisolated static func feeReserveExceedsBalanceMessage(_ source: ChainNetwork) -> String {
        String(localized: "Your \(source.balanceName) balance is too low to cover the transfer fee.",
            comment: "Send or Internal transfer › Max: error when the balance cannot pay the transfer fee. %@ = the balance's name (e.g. Core, Platform or Shielded).")
    }

    nonisolated private static func emptyBalanceMessage(_ source: ChainNetwork) -> String {
        String(localized: "Your \(source.balanceName) balance is empty.",
            comment: "Send or Internal transfer › Max: error when Max is tapped on an empty balance. %@ = the balance's name (e.g. Core, Platform or Shielded).")
    }

    private static func shieldedConfirmingMessage(_ credits: UInt64) -> String {
        let formatted = (credits / 1000).formattedDashAmountWithoutCurrencySymbol
        return String(localized: "\(formatted) DASH is still confirming. Use Max again once it settles.",
            comment: "Send or Internal transfer › Max: message when some private (Shielded) funds are not confirmed yet. %@ = their amount, a number of Dash.")
    }

    // MARK: - Conversion on unit toggle

    private func convertAmountText(from old: InternalTransferUnit, to new: InternalTransferUnit) {
        let raw = rawTypedDecimal
        guard raw > 0 else { return }
        let currency = App.fiatCurrency
        do {
            switch (old, new) {
            case (.dash, .fiat):
                let fiat = try CurrencyExchanger.shared.convertDash(amount: raw, to: currency)
                amountText = Self.formatTyped(fiat, fractionDigits: 2)
            case (.fiat, .dash):
                let dash = try CurrencyExchanger.shared.convertToDash(amount: raw, currency: currency)
                amountText = Self.formatTyped(dash, fractionDigits: 8)
            default:
                break
            }
        } catch {
            // Rate fetch failed — leave `amountText` as-is so the user can re-type.
        }
    }

    /// Formats a Decimal as a user-typed-style string: no grouping separator,
    /// dot as the decimal mark, trailing zeros trimmed. Capped at
    /// `fractionDigits` decimals. Internal — reused by the Send screen's
    /// amount handling.
    static func formatTyped(_ value: Decimal, fractionDigits: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = false
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = fractionDigits
        formatter.decimalSeparator = "."
        let rounded = NSDecimalNumber(decimal: value)
        return formatter.string(from: rounded) ?? "\(value)"
    }

    /// Keypad text with its leading zero: the keypad edits a field that reads
    /// "0" as empty, so a separator typed first arrives without a digit.
    static func keypadText(_ typed: String) -> String {
        typed.hasPrefix(".") || typed.hasPrefix(",") ? "0" + typed : typed
    }

    /// Whether keypad text stays within what `unit` can express: 8 decimals
    /// for DASH (one duff), 2 for fiat. A ninth DASH decimal is below a duff,
    /// so the amount would read as zero duffs — Continue disabled with no
    /// message to say why — so the keypad refuses that digit instead.
    static func typedTextFitsPrecision(_ text: String, unit: InternalTransferUnit) -> Bool {
        let maxFractionDigits = unit == .dash ? 8 : 2
        let normalized = text.replacingOccurrences(of: ",", with: ".")
        guard let separator = normalized.firstIndex(of: ".") else { return true }
        return normalized[normalized.index(after: separator)...].count <= maxFractionDigits
    }
}


// MARK: - SyncingActivityMonitorObserver

extension InternalTransferViewModel: SyncingActivityMonitorObserver {
    nonisolated func syncingActivityMonitorProgressDidChange(_ progress: Double) {}

    nonisolated func syncingActivityMonitorStateDidChange(previousState: SyncingActivityMonitor.State,
                                                          state: SyncingActivityMonitor.State) {
        Task { @MainActor in
            self.isChainSynced = state == .syncDone
        }
    }
}
