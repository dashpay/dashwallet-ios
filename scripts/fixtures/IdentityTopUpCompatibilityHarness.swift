import Foundation

enum SDKError: Error { case stateTransitionResultUnconfirmed(String); case networkError(String) }
enum PlatformWalletError: Error {
    case transactionBroadcastUnconfirmed(String)
    case shieldedSpendUnconfirmed(String)
    case walletOperation(String)
    case assetLockTooManyInputs
    case assetLockFeeAboveCeiling(feeDuffs: UInt64, maxFeeDuffs: UInt64, payment: PlatformPaymentClass? = nil)
    /// A refusal carrying the class Rust gave it.
    case classified(PlatformPaymentClass)

    var delivery: PlatformPaymentDelivery? {
        switch self {
        case .classified(let payment): return payment.delivery
        case .assetLockFeeAboveCeiling(_, _, let payment): return payment?.delivery
        case .transactionBroadcastUnconfirmed, .shieldedSpendUnconfirmed, .walletOperation, .assetLockTooManyInputs:
            return nil
        }
    }
}
enum PlatformPaymentDelivery: Equatable { case notSent, maybeSent, lockHeld }
struct PlatformPaymentClass { let delivery: PlatformPaymentDelivery }

/// The block reading `SpendFailureProof` consults (PlatformPaymentBlocking.swift, not copied: it names every SDK
/// case); these fixtures carry no refusal another payment causes.
extension PlatformWalletError {
    var mayBeBlockedByAnotherPayment: Bool { false }
    var isRetryable: Bool { false }
}
enum TestBoundaryError: Error { case unusedRoute }
final class ModelContainer {}
struct TestAuthorizer { func authorize() async throws {} }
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
enum AddressTransformer {
    static func parseBech32mAddress(_ address: String) -> Data? { Data(repeating: 1, count: 21) }
}
enum PlatformPaymentIdentityFundingPolicy {
    static let creditsPerDuff: UInt64 = 1_000
    static let feeHeadroomCredits: UInt64 = 5
    enum PlanningError: Error { case insufficient(UInt64, UInt64) }
    static func candidates(walletId: Data, modelContainer: ModelContainer) throws -> [Int] { [1] }
    static func makeInputs(candidates: [Int], targetCredits: UInt64) throws -> [ManagedPlatformWallet.IdentityAddressInput] {
        [ManagedPlatformWallet.IdentityAddressInput(addressType: 0, hash: Data([1]), credits: targetCredits)]
    }
}

@MainActor final class ManagedPlatformWallet {
    struct IdentityAddressInput { let addressType: UInt8; let hash: Data; let credits: UInt64 }
    var walletId = Data([1])
    /// Identities this wallet manages; `managedIdentity` throws for any other.
    var managedIdentityIds: Set<Data> = [Data([2])]
    var topUpCalls = 0
    /// The network of the signer each identity top-up was given.
    var signerNetworks: [Network] = []
    var failure: Error?
    var afterTopUp: () -> Void = {}
    func managedIdentity(identityId: Data) throws -> Data {
        guard managedIdentityIds.contains(identityId) else { throw TestBoundaryError.unusedRoute }
        return identityId
    }
    var fundingFailure: Error?
    func topUpIdentityWithFunding(identityId: Data, amountDuffs: UInt64, accountIndex: Int) async throws -> UInt64 {
        throw fundingFailure ?? TestBoundaryError.unusedRoute
    }
    func topUpIdentityFromAddresses(
        identityId: Data, inputs: [IdentityAddressInput], addressSigner: KeychainSigner
    ) async throws -> UInt64 {
        topUpCalls += 1
        signerNetworks.append(addressSigner.network)
        if let failure { throw failure }
        afterTopUp()
        return 97
    }
}

@MainActor final class NativeManager {
    var unshieldCalls = 0
    var failure: Error?
    var afterUnshield: () -> Void = {}
    func shieldedUnshield(
        walletId: Data, resolver: MnemonicResolver, account: Int, toPlatformAddress: String,
        amount: UInt64
    ) async throws {
        unshieldCalls += 1
        if let failure { throw failure }
        afterUnshield()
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
    struct Address { let address: String }
    struct Addresses { var nextReceiveAddress: Address? = .init(address: "destination") }
    enum SendError: Error { var isRaisedBeforeItsSDKCall: Bool { switch self {} } }
    static let shared = PlatformAddressSyncCoordinator()
    var derivedAddresses = Addresses()
    func syncNow() async {}
}

enum ShieldedHoldReason: Equatable {
    case pending
    case awaitingScan
    var heldBannerText: String { "held" }
}

enum ShieldedSpendRefusal: Error, Equatable {
    case held(ShieldedHoldReason)
    case balanceNotRead
}

/// The sync owner's spend gate as the top-up sees it: a refusal set by a test is thrown before the spend.
@MainActor var harnessShieldedSpendRefusal: ShieldedSpendRefusal?

@MainActor
func runShieldedSpend<T>(
    account: UInt32 = 0, walletId: Data, _ spend: () async throws -> T
) async throws -> T {
    if let harnessShieldedSpendRefusal { throw harnessShieldedSpendRefusal }
    return try await spend()
}

@MainActor final class IdentityTopUpViewModel {
    var shieldedHoldReason: @MainActor () -> ShieldedHoldReason? = { nil }
    // PRODUCTION_FUNDING_SOURCE
    var stepLabel: String?
    var isProcessing = false
    var submittedUnconfirmed = false
    var movedToPlatform = false
    var failedAfterPossibleSend = false
    var errorMessage: String?
    var inputLimitCheck: AssetLockInputLimit.Check?
    var failureSentNothing = false
    var spendCalled = false
    var secondLegCalled = false
    let authorizer = TestAuthorizer()
    // PRODUCTION_TOP_UP
}

// SDK and logging edges for the production input-limit policy.
enum ShieldedTransferCoordinator {
    enum CoordinatorError: Error {
        case transferFailed(Error), drainPreviewUnreadable(Error), platformShieldPreflightFailed(Error)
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

enum CoinJoinShieldPlanner { static let maxAssetLockInputs = 100 }

// History's record of the top-up from Platform addresses runs the SDK call it wraps; recording it is not under test
// here.
enum CreditSendDestinationOwner: Equatable { case spendingWallet(Data), someoneElse, unknownToSite }
@MainActor enum IdentityTopUpFromAddresses {
    /// The owner reading each top-up handed to History's record.
    static var owners: [CreditSendDestinationOwner] = []

    static func recordedTopUp(
        wallet: ManagedPlatformWallet, identityId: Data, inputs: [ManagedPlatformWallet.IdentityAddressInput],
        destinationOwner: CreditSendDestinationOwner, signer: KeychainSigner
    ) async throws -> UInt64 {
        owners.append(destinationOwner)
        return try await wallet.topUpIdentityFromAddresses(identityId: identityId, inputs: inputs, addressSigner: signer)
    }
}

// The runner's post-authorization identity dispatch and outcome handling are
// production methods; request metadata irrelevant to that dispatch is omitted.
enum ChainNetwork { case core, platform, shielded }
struct IdentityTopUpTransfer { let identityId: Data; let source: ChainNetwork }
struct InternalTransferRequest { let amountDuffsUnsigned: UInt64 }
@MainActor final class InternalTransferRunner {
    var phase: Phase = .idle
    var notice: Notice?
    var settlements: [Bool] = []
    func settle(sentNothing: Bool) { settlements.append(sentNothing) }
    // PRODUCTION_RUNNER
}

/// The review's notice as the runner carries it; its texts are not under test here.
enum IdentityShieldedReviewViewModel {
    enum Notice: Equatable {
        case done
        case failed
        case stillConfirming
        case busy
        var message: String { "notice" }
    }
}
