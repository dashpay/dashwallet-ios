import Foundation

enum SDKError: Error { case stateTransitionResultUnconfirmed(String); case networkError(String) }
/// No error of this harness has a refusal sentence, so each keeps its own text.
enum PlatformRefusal {
    static func text(for error: Error) -> String { error.localizedDescription }
    static func userMessage(for error: Error) -> String? { nil }
    static func codeBehindUnconfirmedSpend(_ error: Error) -> UInt32? { nil }
    static func heldSpendMessage(code: UInt32) -> String { "held" }
    static func codeBehindRefusedTopUp(_ error: Error) -> UInt32? { nil }
    static func refusedTopUpMessage(code: UInt32) -> String { "refused" }
}

enum PlatformWalletError: Error {
    case transactionBroadcastUnconfirmed(String)
    case shieldedSpendUnconfirmed(String)
    case shieldedPlanChanged(String)
    case shieldedInsufficientBalance(String)
    case shieldedBalanceHeld(String)
    case shieldedSpendTooManyNotes(String)
    case walletOperation(String)
    case assetLockTooManyInputs
    case assetLockFeeAboveCeiling(feeDuffs: UInt64, maxFeeDuffs: UInt64, payment: PlatformPaymentClass? = nil)
    case unknown(String, payment: PlatformPaymentClass? = nil)
    case unfinishedAssetLocks(outPoints: [String], payment: PlatformPaymentClass? = nil)

    var payment: PlatformPaymentClass? {
        switch self {
        case .assetLockFeeAboveCeiling(_, _, let payment), .unknown(_, let payment),
             .unfinishedAssetLocks(_, let payment): return payment
        default: return nil
        }
    }
    var delivery: PlatformPaymentDelivery? { payment?.delivery }
}
/// The one Send reason the pricing of a Shielded spend names (SendOutcome.swift, not copied); its text is not tested here.
enum NotSentReason {
    case earlierPaymentPending
    case earlierPaymentUnfinished(UnfinishedLocksRefusal?)
    var localizedMessage: String { "earlier payment pending or unfinished" }
}
/// The refusals of a Platform address `SpendFailureProof` names (PlatformRecipientPolicy.swift, not copied): a top-up pays
/// no Platform address, so no error of this harness is one.
enum PlatformRecipientPolicy {
    enum Refusal: Error {}
    enum OwnFundingRefusal: Error {}
}
enum PlatformPaymentDelivery: Equatable { case notSent, maybeSent, lockHeld }
struct PlatformPaymentClass { let delivery: PlatformPaymentDelivery }
/// The SDK's outpoint value, as text only.
struct AssetLockBuiltOutPoint: Equatable {
    let outPointHex: String
    init?(outPointHex: String) { self.outPointHex = outPointHex }
}

/// The block reading `SpendFailureProof` consults (PlatformPaymentBlocking.swift, not copied: it names every SDK
/// case); these fixtures carry no refusal another payment causes.
extension PlatformWalletError {
    var mayBeBlockedByAnotherPayment: Bool { false }
    var isRetryable: Bool { false }
}
enum TestBoundaryError: Error { case unusedRoute }
final class ModelContainer {}
@MainActor final class TestAuthorizer {
    /// What happens while the PIN prompt is up.
    var whilePrompted: () -> Void = {}
    func authorize() async throws { whilePrompted() }
}
extension UInt64 {
    var dashAmount: UInt64 { self }
    var formattedDashAmountWithoutCurrencySymbol: String { String(self) }
}
struct MnemonicResolver {}
struct KeychainSigner {
    let network: Network
    init(modelContainer: ModelContainer, network: Network) { self.network = network }
}
enum SwiftDashSDKContactsService { enum ServiceError: Error { case noWallet } }
enum PlatformPaymentIdentityFundingPolicy {
    static let creditsPerDuff: UInt64 = 1_000
    static let feeHeadroomCredits: UInt64 = 5
    enum PlanningError: Error { case insufficient(required: UInt64, available: UInt64) }
    static func candidates(walletId: Data, modelContainer: ModelContainer) throws -> [UInt64] { [7] }
    /// The production mapping is tested in the app; here a refusal before
    /// sending stands for a shortfall.
    static func shortfall(behind error: Error, candidates: [UInt64], targetCredits: UInt64) -> Error {
        guard case PlatformWalletError.unknown(_, let payment) = error, payment?.delivery == .notSent
        else { return error }
        return PlanningError.insufficient(required: targetCredits, available: candidates.reduce(0, +))
    }
}

@MainActor final class ManagedPlatformWallet {
    struct ManagedIdentity {
        let balance: UInt64
        func getBalance() throws -> UInt64 { balance }
    }
    var walletId = Data([1])
    /// Identities this wallet manages; `managedIdentity` throws for any other.
    var managedIdentityIds: Set<Data> = [Data([2])]
    /// The managed identity's balance, which the SDK moves after a pool top-up.
    var identityBalance: UInt64 = 40
    var topUpCalls = 0
    var topUpAccounts: [UInt32] = []
    var topUpCredits: [UInt64] = []
    var topUpReserves: [UInt64] = []
    /// The network of the signer each identity top-up was given.
    var signerNetworks: [Network] = []
    var failure: Error?
    func managedIdentity(identityId: Data) throws -> ManagedIdentity {
        guard managedIdentityIds.contains(identityId) else { throw TestBoundaryError.unusedRoute }
        return ManagedIdentity(balance: identityBalance)
    }
    /// What Platform answers for the balance; `nil` fails the read.
    var networkBalance: UInt64?
    func refreshIdentityBalance(identityId: Data) async throws -> UInt64 {
        guard let networkBalance else { throw TestBoundaryError.unusedRoute }
        return networkBalance
    }
    var fundingFailure: Error?
    func topUpIdentityWithFunding(identityId: Data, amountDuffs: UInt64, accountIndex: Int) async throws -> UInt64 {
        throw fundingFailure ?? TestBoundaryError.unusedRoute
    }
    func topUpIdentityFromAccountAddresses(
        identityId: Data, accountIndex: UInt32, amountCredits: UInt64, feeReserveCredits: UInt64,
        signer: KeychainSigner
    ) async throws -> UInt64 {
        topUpCalls += 1
        topUpAccounts.append(accountIndex)
        topUpCredits.append(amountCredits)
        topUpReserves.append(feeReserveCredits)
        signerNetworks.append(signer.network)
        if let failure { throw failure }
        return 97
    }
}

// The SDK's plan of a spend from the shielded pool, with the fields the app reads.
enum ShieldedSpendKind { case transfer, unshield, withdrawal, identityTopUp }
enum ShieldedSpendAmount: Equatable { case exact(UInt64), sweepAll }
struct ShieldedSpendPlan: Equatable {
    let amount: UInt64
    let fee: UInt64
    var coreFeePerByte: UInt32 = 0
    var totalDebited: UInt64 { amount + fee }
}
enum WithdrawalFees { static let defaultCoreFeePerByte: UInt32 = 1 }
enum SwiftDashSDKReceiveAddressReader { static func receiveAddress() -> String? { nil } }

typealias PlatformWalletManager = NativeManager
@MainActor final class NativeManager {
    enum ShieldedFeeKind { case transfer, unshield, withdrawal, identityTopUpFromPool }
    /// The pool fee of a plan made now; the notes the wallet holds decide it.
    var poolFeeCredits: UInt64 = 10
    /// The plan each pool top-up was told to run.
    var poolTopUpPlans: [ShieldedSpendPlan] = []
    func shieldedPlanSpend(
        walletId: Data, account: UInt32, kind: ShieldedSpendKind, amount: ShieldedSpendAmount, coreFeePerByte: UInt32?
    ) async throws -> ShieldedSpendPlan {
        guard kind == .identityTopUp, case .exact(let credits) = amount else { throw TestBoundaryError.unusedRoute }
        return ShieldedSpendPlan(amount: credits, fee: poolFeeCredits)
    }
    func shieldedPlanWithdrawal(
        walletId: Data, account: UInt32, toCoreAddress: String, amount: ShieldedSpendAmount, coreFeePerByte: UInt32
    ) async throws -> ShieldedSpendPlan { throw TestBoundaryError.unusedRoute }
    func shieldedTransfer(
        walletId: Data, resolver: MnemonicResolver, account: UInt32, recipientRaw43: Data, amount: UInt64,
        memo: String?, plan: ShieldedSpendPlan
    ) async throws { throw TestBoundaryError.unusedRoute }
    func shieldedUnshield(
        walletId: Data, resolver: MnemonicResolver, account: UInt32, toPlatformAddress: String, amount: UInt64,
        plan: ShieldedSpendPlan
    ) async throws { throw TestBoundaryError.unusedRoute }
    func shieldedWithdraw(
        walletId: Data, resolver: MnemonicResolver, account: UInt32, toCoreAddress: String, amount: UInt64,
        coreFeePerByte: UInt32, plan: ShieldedSpendPlan
    ) async throws { throw TestBoundaryError.unusedRoute }

    var poolTopUpCredits: [UInt64] = []
    var failure: Error?
    /// What the SDK does to the wallet once the top-up landed.
    var afterTopUp: () -> Void = {}
    func shieldedIdentityTopUpFromPool(
        walletId: Data, resolver: MnemonicResolver, account: UInt32, identityId: Data, amount: UInt64,
        plan: ShieldedSpendPlan
    ) async throws {
        poolTopUpCredits.append(amount)
        poolTopUpPlans.append(plan)
        if let failure { throw failure }
        afterTopUp()
    }
}

@MainActor final class SwiftDashSDKHost {
    static let shared = SwiftDashSDKHost()
    var wallet: ManagedPlatformWallet? = ManagedPlatformWallet()
    var manager: NativeManager? = NativeManager()
    var modelContainer: ModelContainer? = ModelContainer()
    var runningNetwork: Network? = .testnet
    // PRODUCTION_HOST_SIGNER
}

enum Network: Hashable { case testnet, mainnet }

@MainActor final class PlatformAddressSyncCoordinator {
    enum SendError: Error { var isRaisedBeforeItsSDKCall: Bool { switch self {} } }
    static let shared = PlatformAddressSyncCoordinator()
    var fundingAccountIndex: UInt32?
    var platformSyncs = 0
    var shieldedRefreshes = 0
    func syncAfterIdentityFunding() { platformSyncs += 1 }
    func refreshShieldedBalanceAfterSpend(using manager: NativeManager) { shieldedRefreshes += 1 }
}

@MainActor final class IdentityTopUpViewModel {
    // PRODUCTION_FUNDING_SOURCE
    var isProcessing = false
    var submittedUnconfirmed = false
    var failedAfterPossibleSend = false
    var errorMessage: String?
    var possibleSendNote: String?
    var inputLimitCheck: AssetLockInputLimit.Check?
    var unfinishedLocksRefusal: UnfinishedLocksRefusal?
    var failureSentNothing = false
    var spendCalled = false
    let authorizer = TestAuthorizer()
    // PRODUCTION_TOP_UP
}

// SDK and logging edges for the production input-limit policy.
enum ShieldedTransferCoordinator {
    enum CoordinatorError: Error {
        case transferFailed(Error), drainPreviewUnreadable(Error), platformShieldPreflightFailed(Error)
        case shieldedFeeChanged(ShieldedSpendQuote), shieldedPlanChanged
        case shieldedPoolFeeUnavailable, shieldedAmountExceedsBundle(UInt64), noManager
        case shieldedPoolTooSmall(current: UInt64)
    }
    static func spendCeilingCredits(feeKind: PlatformWalletManager.ShieldedFeeKind) -> UInt64? { nil }
    /// The rule is tested in the app; a known count here is one too small.
    static func poolSizeRefusal(poolNoteCount: UInt64?) -> CoordinatorError? {
        poolNoteCount.map { .shieldedPoolTooSmall(current: $0) }
    }
}
enum DWIdentityRegistrationCoordinator {
    enum CoordinatorError: Error { case identityRegistration(Error), identityTopUp(Error), purchase(Error) }
}
enum DWLogger {
    static func log(_ message: String, className: String = "") {}
}
// The SDK prices a size at 100 duffs per byte, rounded up as its builder rounds.
enum CoreTransactionBuilder {
    static func defaultFee(forSizeBytes bytes: UInt64) -> UInt64 { (bytes * 100_000 + 999) / 1000 }
}
enum SwiftDashSDKTransactionSender {
    static let maxInputsPerSweep = 500
    // PRODUCTION_SENDER_HELPERS
    struct Coin { let isFinal: Bool; let valueDuffs: UInt64; let isCombinable: Bool }
    @MainActor static var coins: [Coin]?
    @MainActor static func pooledSpendableUtxos() -> [Coin]? { coins }
}

@MainActor final class ShieldedIdentityFundingReadiness {
    static let shared = ShieldedIdentityFundingReadiness()
    var latchedPoolNoteCount: UInt64?
}

enum CoinJoinShieldPlanner { static let maxAssetLockInputs = 100 }

// History's record of the top-up from Platform addresses runs the SDK call it wraps; recording it is not under test
// here.
enum CreditSendDestinationOwner: Equatable { case spendingWallet(Data), someoneElse, unknownToSite }
enum CreditSendLedger { struct Context { static var live: Context { Context() } } }
@MainActor enum IdentityTopUpFromAddresses {
    /// The owner reading each top-up handed to History's record.
    static var owners: [CreditSendDestinationOwner] = []

    static func recordedTopUp(
        spendingWalletId: Data, identityId: Data, amountCredits: UInt64,
        destinationOwner: CreditSendDestinationOwner, ledger: CreditSendLedger.Context,
        _ spend: () async throws -> UInt64
    ) async throws -> UInt64 {
        owners.append(destinationOwner)
        return try await spend()
    }
}

// The runner's post-authorization identity dispatch and outcome handling are
// production methods; request metadata irrelevant to that dispatch is omitted.
enum ChainNetwork { case core, platform, shielded }
struct IdentityTopUpTransfer { let identityId: Data; let source: ChainNetwork }
struct InternalTransferRequest { let amountDuffsUnsigned: UInt64; let shieldedQuote: ShieldedSpendQuote? }
@MainActor final class InternalTransferRunner {
    var phase: Phase = .idle
    var notice: Notice?
    var settlements: [Bool] = []
    func settle(sentNothing: Bool) { settlements.append(sentNothing) }
    // PRODUCTION_RUNNER
}
