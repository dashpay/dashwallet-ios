import Foundation

enum SDKError: Error { case stateTransitionResultUnconfirmed(String); case networkError(String) }
enum PlatformWalletError: Error {
    case transactionBroadcastUnconfirmed(String)
    case shieldedSpendUnconfirmed(String)
    case walletOperation(String)
    case assetLockTooManyInputs
    case assetLockFeeAboveCeiling(feeDuffs: UInt64, maxFeeDuffs: UInt64, payment: PlatformPaymentClass? = nil)
}
enum PlatformPaymentClass {}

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
    static func candidates(walletId: Data, modelContainer: ModelContainer) throws -> [Int] {
        throw TestBoundaryError.unusedRoute
    }
    static func makeInputs(candidates: [Int], targetCredits: UInt64) throws -> [ManagedPlatformWallet.IdentityAddressInput] {
        throw TestBoundaryError.unusedRoute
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
    func topUpIdentityWithFunding(identityId: Data, amountDuffs: UInt64, accountIndex: Int) async throws -> UInt64 {
        throw TestBoundaryError.unusedRoute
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

enum PlatformRecipientPolicy {
    enum OwnAddressType { case classical, postQuantum }
    enum OwnFundingRefusal: Error { case versionUnknown }
}

/// The note about credits on post-quantum addresses is not under test here.
enum OwnPlatformFunds {
    static func notUsableForIdentityNote(postQuantumCredits: UInt64) -> String? { nil }
}

@MainActor final class PlatformAddressSyncCoordinator {
    struct Address { let address: String }
    struct Addresses { var nextReceiveAddress: Address? = .init(address: "destination") }
    static let shared = PlatformAddressSyncCoordinator()
    var derivedAddresses = Addresses()
    var postQuantumPlatformBalance: UInt64 = 0
    /// The network's proved protocol version; below 16 unless a test moves it.
    var verifiedProtocolVersion: UInt32? = 15
    struct OwnFundingAddress {
        let bech32m: String
        let storageBytes: Data
        let type: PlatformRecipientPolicy.OwnAddressType
    }
    func ownFundingAddress(verifiedVersion: UInt32?) throws -> OwnFundingAddress {
        guard let verifiedVersion else { throw PlatformRecipientPolicy.OwnFundingRefusal.versionUnknown }
        guard let address = derivedAddresses.nextReceiveAddress?.address,
              let storageBytes = AddressTransformer.parseBech32mAddress(address) else { throw NoOwnAddress() }
        return OwnFundingAddress(
            bech32m: address, storageBytes: storageBytes,
            type: verifiedVersion < 16 ? .classical : .postQuantum)
    }
    struct NoOwnAddress: Error {}
    func refreshShieldedBalanceAfterSpend(using manager: NativeManager) {}
    func syncNow() async {}
}

@MainActor final class IdentityTopUpViewModel {
    // PRODUCTION_FUNDING_SOURCE
    var stepLabel: String?
    var isProcessing = false
    var submittedUnconfirmed = false
    var movedToPlatform = false
    var errorMessage: String?
    var inputLimitCheck: AssetLockInputLimit.Check?
    let authorizer = TestAuthorizer()
    // PRODUCTION_TOP_UP
}

// SDK and logging edges for the production input-limit policy.
enum ShieldedTransferCoordinator {
    enum CoordinatorError: Error { case transferFailed(Error) }
}
enum DWIdentityRegistrationCoordinator {
    enum CoordinatorError: Error { case identityRegistration(Error), identityTopUp(Error), purchase(Error) }
}
enum DWLogger {
    static func log(_ message: String, className: String) {}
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

// The runner's post-authorization identity dispatch and outcome handling are
// production methods; request metadata irrelevant to that dispatch is omitted.
enum ChainNetwork { case core, platform, shielded }
struct IdentityTopUpTransfer { let identityId: Data; let source: ChainNetwork }
struct InternalTransferRequest { let amountDuffsUnsigned: UInt64 }
@MainActor final class InternalTransferRunner {
    var phase: Phase = .idle
    var notice: Notice?
    // PRODUCTION_RUNNER
}
