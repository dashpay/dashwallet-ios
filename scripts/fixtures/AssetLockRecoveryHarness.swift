import Foundation
import os

typealias NewAssetLockCapture = OSAllocatedUnfairLock<ShieldedAssetLocksInFlight.OutPoint?>

enum WalletEnvironment {
    static var activeWalletIdHex: String?
}
enum SDKError: Error { case stateTransitionResultUnconfirmed(String) }
enum PlatformWalletError: Error {
    struct Consensus { let code: Int; let kind: String }
    case consensusRejection(Consensus, String)
    var errorDescription: String? { String(describing: self) }
    var failureReason: String? { nil }
    case assetLockAlreadyConsumed
    case shieldedSpendUnconfirmed
    case transactionBroadcastUnconfirmed(String)
    case walletOperation(String)
    case assetLockRecipientMismatch(String)
    case transactionBroadcastRejected(String)
    var isRetryable: Bool { false }
    /// Rust's class for each case the tests raise (`payment_delivery`).
    var delivery: PlatformPaymentDelivery? {
        switch self {
        // A consensus verdict comes after the broadcast.
        case .transactionBroadcastUnconfirmed, .shieldedSpendUnconfirmed, .assetLockAlreadyConsumed,
             .consensusRejection: return .maybeSent
        case .transactionBroadcastRejected: return .notSent
        // Rust names the lock it refused; the tests do not read which one.
        // Rust names no lock for a mismatch on a consumption-unknown row.
        case .assetLockRecipientMismatch(let detail) where detail == "consumption unknown":
            return .maybeSent
        case .assetLockRecipientMismatch:
            return .lockHeld(AssetLockBuiltOutPoint(txid: Data(repeating: 0, count: 32), vout: 0))
        // The stand-in for a failure Rust gave no class.
        case .walletOperation: return nil
        }
    }
}
/// Stands in for `PlatformRefusal`'s extractor the copied
/// `AssetLockFailureStore` calls.
enum PlatformRefusal {
    static func consensusError(in error: Error) -> PlatformWalletError.Consensus? {
        guard case PlatformWalletError.consensusRejection(let consensus, _)? = error as? PlatformWalletError else { return nil }
        return consensus
    }
}
struct WalletDrainOutpoint: Sendable {
    let txidWire: Data
    let vout: UInt32
}
struct WalletDrainOutcome: Sendable {
    enum State: UInt8, Sendable { case notSent, pending, completed }
    let state: State
    let outpoint: WalletDrainOutpoint?
}
struct ShieldedFundFromAssetLockRecipient {
    let recipientRaw43: Data
    let credits: UInt64?
}
typealias PlatformWalletManager = TestManager

@MainActor
final class TestManager {
    var error: Error?
    var calls = 0
    var receivedTxid: Data?
    var receivedVout: UInt32?
    var receivedRecipients: [ShieldedFundFromAssetLockRecipient] = []
    func shieldedResumeFundFromAssetLock(walletId: Data, outPointTxid: Data, outPointVout: UInt32,
                                         recipients: [ShieldedFundFromAssetLockRecipient]) async throws {
        calls += 1
        receivedTxid = outPointTxid
        receivedVout = outPointVout
        receivedRecipients = recipients
        if let error { throw error }
    }
}
@MainActor final class SwiftDashSDKHost {
    static let shared = SwiftDashSDKHost()
    var manager: TestManager?
}

// Dependency seam for the drain context check added by develop. Recovery
// tests must explicitly supply an outcome instead of fabricating a manager.
@MainActor
struct CoreShieldedDrainService {
    enum TestError: Error { case contextChanged, unavailable, requiresSync }
    typealias ServiceError = TestError
    static var marker: CoreShieldedDrainMarkerLookup = .unavailable
    /// The wallet/network context the service reports; `nil` reads as a
    /// wallet that is not ready, as in production.
    static var context: CoreShieldedDrainContext?
    func markerLookup() -> (CoreShieldedDrainMarkerLookup, CoreShieldedDrainContext?) { (Self.marker, Self.context) }
    static func currentContext() throws -> CoreShieldedDrainContext {
        guard let context else { throw TestError.unavailable }
        return context
    }
    static var resolveManager: ((CoreShieldedDrainContext) throws -> TestManager)?
    func manager(for context: CoreShieldedDrainContext) throws -> TestManager {
        guard let resolveManager = Self.resolveManager else { throw TestError.unavailable }
        return try resolveManager(context)
    }
    /// The drain the runner looks up, and what each later status read returns.
    static var operation: (operation: CoreShieldedDrainOperation, outcome: WalletDrainOutcome)?
    static var statusReads: [Result<WalletDrainOutcome, Error>] = []
    func operationStatus(_ context: CoreShieldedDrainContext) async throws
        -> (operation: CoreShieldedDrainOperation, outcome: WalletDrainOutcome)? {
        Self.operation
    }
    func status(for operation: CoreShieldedDrainOperation) async throws -> WalletDrainOutcome {
        guard !Self.statusReads.isEmpty else { preconditionFailure("Test must supply each drain status read") }
        return try Self.statusReads.removeFirst().get()
    }
}
@MainActor
final class ShieldedTxLookup {
    static let shared = ShieldedTxLookup()
    struct Info { let statusRaw: Int; var drainOperation: UUID? { nil } }
    var consumed = Set<Data>()
    func markConsumed(txidWire: Data) { consumed.insert(txidWire) }
    func info(forTxidHex: String) -> Info? { nil }
    func platformFundingInfo(forTxidHex: String) -> Info? { nil }
    func refresh(reason: String) async {}
}
extension Notification.Name {
    static let swiftDashSDKTransactionProjectionDidChange = Notification.Name("projection")
}
@MainActor
final class ShieldedTransferCoordinator {
    enum CoordinatorError: Error {
        case transferFailed(Error), assetLockInFlight, walletReloading, authCancelled, drainRecipientUnavailable, drainRecipientUnknown, resumeRecipientMismatch, noWallet, addressFundingFeeUnavailable
        case assetLockFeeRose(feeDuffs: UInt64)
        case platformShieldCapacityChanged(maxShieldableCredits: UInt64?)
        // The rest of production's cases, for its exhaustive switches.
        case noNetwork, noModelContainer, noManager, noShieldedAddress, noReceiveAddress, noPlatformAddress
        case authFailed, shieldedBalanceUnavailable, shieldedPoolFeeUnavailable, shieldedSweepChanged
        case shieldedSweepWaiting(UInt64), shieldedAmountExceedsBundle(UInt64)
        case coinJoinDrainRequiresSync, drainBalanceChanged
        case assetLockRowMissing
        var errorDescription: String? { "Authentication cancelled" }
    }
    enum Phase: Equatable {
        case idle, signing, locking, proving, broadcasting, success, submittedUnconfirmed, failed(String)
        var isInFlight: Bool { self == .signing || self == .locking || self == .proving || self == .broadcasting }
    }
    enum ResumeReport { case alreadyConsumed }
    struct Environment {
        let manager: TestManager
        let walletId: Data
        let shieldedRecipient: Data
        var network: String { "testnet" }
        var modelContainer: Void { () }
    }
    struct ResumeRow {
        let identity: CoreShieldedDrainRowIdentity
        let recordedRecipientRaw43: Data?
    }
    static var rowLookup: (() -> CoreShieldedDrainRowIdentity?)?
    /// The recipient the SDK recorded on the row; `nil` for a row tracked
    /// before the SDK recorded recipients.
    static var recordedRecipient: Data?
    static func resumeRow(outPointTxidWire: Data, vout: UInt32, walletId: Data, in container: Void) -> ResumeRow? {
        guard let rowLookup else { preconditionFailure("Test must configure the asset-lock row") }
        return rowLookup().map { ResumeRow(identity: $0, recordedRecipientRaw43: recordedRecipient) }
    }
    typealias BasicEnvironment = Environment
    var basicEnvironmentOverride: Environment?
    func resolveBasicEnvironment() throws -> BasicEnvironment { basicEnvironmentOverride ?? environment }
    static let addressAssetLockFundingType = 4
    static let shieldedAssetLockFundingType = 5
    let failureStore = AssetLockFailureStore(defaults: UserDefaults(suiteName: "RecoveryHarness." + UUID().uuidString)!)
    static let logger = AppLogger(category: "test")
    var phase: Phase = .idle {
        didSet {
            if !phase.isInFlight { releaseInFlightOutPoint() }
            onPhaseChange?(phase)
        }
    }
    var onPhaseChange: ((Phase) -> Void)?
    var inFlightOutPoint: ShieldedAssetLocksInFlight.OutPoint?
    static let drainSettleTimeout: TimeInterval = 30
    var lastResumeReport: ResumeReport?
    var lastResumeRecipientSource: ShieldedResumeRecipient.Source?
    var lastFailure: Error?
    var lastFailureSentNothing = false
    var lastFailureMaySendAgain = false
    var spendCalled = false
    var lockHeld = false
    var resuming = false
    var unconfirmedMayResume = false
    var resumeNext: ResumeNext?
    var lastAssetLockContext: CoreShieldedDrainContext?
    var lastAssetLockOutPoint: ShieldedAssetLocksInFlight.OutPoint?
    let environment: Environment
    var authorizations = 0
    var onAuthorize: (() -> Void)?
    var authorizationError: Error?
    init(environment: Environment) { self.environment = environment }
    func resolveEnvironment() throws -> Environment { environment }
    func authorize() async throws {
        authorizations += 1
        onAuthorize?()
        // Production's `authorize()` maps a cancelled prompt to `authCancelled`.
        if authorizationError is CancellationError { throw CoordinatorError.authCancelled }
        if let authorizationError { throw authorizationError }
    }
    func stopAssetLockPolling() {}
    // `handleFailure` is production's (PRODUCTION_METHODS); only its text is the harness's.
    static func failureMessage(for error: Error, sentNothing: Bool) -> String {
        if error is CancellationError { return CoordinatorError.authCancelled.errorDescription! }
        if case CoordinatorError.authCancelled? = error as? CoordinatorError {
            return CoordinatorError.authCancelled.errorDescription!
        }
        // Production's input-limit branch, so a test sees which proof `handleFailure` passed.
        if AssetLockInputLimit.check(for: error) != nil, !sentNothing { return PossibleSendText.message }
        return "test failure"
    }
    enum Funding { case coinJoinDrain }
    var newAssetLockCalls = 0
    func performAssetLock(funding: Funding) async { newAssetLockCalls += 1 }
    func scheduleShieldedResync(manager: TestManager) {}
    func schedulePlatformResync() {}
    // PRODUCTION_METHODS
}

// Actual caller retry methods are inserted by the runner. Presentation and
// fresh-send boundaries only record calls; native work uses the coordinator above.
@MainActor final class SwiftDashSDKWalletState {
    static let shared = SwiftDashSDKWalletState()
    func refreshCoinJoinBalance() {}
}
@MainActor final class CoinJoinRetryHarness {
    enum Destination { case shielded }
    enum Stage: Equatable {
        case choice, movingToWallet, shielding, success(Destination), submittedUnconfirmed
        case failed(message: String, destination: Destination?)
    }
    var stage: Stage = .choice
    var isInFlight = false
    let coordinator: ShieldedTransferCoordinator
    var newDrainCalls: Int { coordinator.newAssetLockCalls }
    init(_ coordinator: ShieldedTransferCoordinator) { self.coordinator = coordinator }
    var binding: SwiftDashSDKTransactionSender.CoinJoinWalletBinding?
    var unresumedLock: ShieldedAssetLocksInFlight.OutPoint?
    var resumeOfUnconfirmedStopped = false
    var lockContextGone = false
    enum Preparation { case authorizing }
    var preparation: Preparation?
    var consolidationSent = false
    static let genericFailureMessage = "generic CoinJoin failure"
    nonisolated static var unresumedLockMessage: String { "Resume the existing lock" }
    static func log(_ message: String) {}
    static func logFailure(_ message: String) {}
    func unobservedConsolidationRefusal() -> String? { preconditionFailure("Unexpected fresh drain") }
    struct Plan {
        struct State { let binding: SwiftDashSDKTransactionSender.CoinJoinWalletBinding }
        let state: State?
        let needsPreparation: Bool
        let description: String
    }
    static func plan(expecting binding: SwiftDashSDKTransactionSender.CoinJoinWalletBinding?) -> Plan {
        preconditionFailure("Unexpected fresh drain planning")
    }
    func authorizeShieldedMove() async -> Bool { preconditionFailure("Unexpected fresh drain authorization") }
    func prepareForDrain(needed: Bool, from state: Plan.State) async -> Bool { preconditionFailure("Unexpected fresh drain preparation") }
    func drainToShielded(expecting binding: SwiftDashSDKTransactionSender.CoinJoinWalletBinding) async { preconditionFailure("Unexpected second drain") }
    // COINJOIN_HELPERS
    // COINJOIN_MOVE
    // COINJOIN_FINISH
    // COINJOIN_RETRY
}

@MainActor final class SendRetryHarness {
    enum Route { case coreToShielded, platformToShielded }
    var route: Route = .platformToShielded
    var isCoreDrain = false
    var destinationRaw43: Data?
    let coordinator: ShieldedTransferCoordinator
    var cancellations = 0
    var completions = 0
    /// The fee confirmed at Continue, and the fee a refusal raised it to.
    var confirmedLockMinerFeeDuffs: UInt64?
    var raisedLockMinerFeeDuffs: UInt64?
    /// The fee ceiling of every fresh submission.
    var submittedCeilings: [UInt64?] = []
    var confirmations: Int { submittedCeilings.count }
    init(_ coordinator: ShieldedTransferCoordinator) { self.coordinator = coordinator }
    func onCancel() { cancellations += 1 }
    func onCompleted() { completions += 1 }
    func submit(lockMinerFeeDuffs: UInt64?) { submittedCeilings.append(lockMinerFeeDuffs) }
    // SEND_RETRY
}

// The Max drain runner's resume and its mirroring of the coordinator's phase
// are production methods; authorization and request metadata are fakes.
struct InternalTransferRequest {
    enum Kind { case route(Int) }
    let kind: Kind
    var coreShieldedDrain: Int?
    var platformShieldAmountWasMax = false
}
@MainActor final class RunnerAuthorizer {
    var authorizations = 0
    func authorize() async throws { authorizations += 1 }
}
enum DWIdentityAuthorizer {
    static func preauthorized<T>(_ body: () async -> T) async -> T { await body() }
}
@MainActor final class InternalTransferRunner {
    var phase: Phase = .idle
    var notice: Notice?
    var request: InternalTransferRequest?
    var isAwaitingAuthorization = false
    var isCoreDrainRecovery = false
    let coordinator: ShieldedTransferCoordinator
    let authorizer = RunnerAuthorizer()
    init(_ coordinator: ShieldedTransferCoordinator) {
        self.coordinator = coordinator
        coordinator.onPhaseChange = { [weak self] in self?.apply($0) }
    }
    var platformShieldCapacityChange: PlatformShieldCapacityChange?
    var settlements: [Bool] = []
    func settle(sentNothing: Bool) { settlements.append(sentNothing) }
    // RUNNER_RESUME
}

// Input-limit edge: no recovery test exceeds it, and the coordinator's only
// envelope is `transferFailed`.
/// Stands in for an SDK refusal Rust classed `.notSent`; with `feeDuffs`, the
/// SDK's refusal of a lock over its confirmed fee; with `inputLimit`, the
/// asset-lock input limit.
struct NotSentRefusal: Error { var feeDuffs: UInt64? = nil; var inputLimit = false }
/// The input limit, with no class from Rust.
struct UnclassifiedInputLimit: Error {}
/// An SDK refusal of a lock over its confirmed fee that Rust did not class.
struct UnclassifiedFeeRefusal: Error { let feeDuffs: UInt64 }
enum AssetLockFeeQuote {
    static func refusedFeeDuffs(_ error: Error) -> UInt64? {
        (error as? NotSentRefusal)?.feeDuffs ?? (error as? UnclassifiedFeeRefusal)?.feeDuffs
    }
    static func recordRefusal(lockDuffs: UInt64, feeDuffs: UInt64) {}
}
/// The production proof reads Rust's class; here only `NotSentRefusal` has one.
enum SpendFailureProof {
    static func sentNothing(_ error: Error, afterSpendCall: Bool) -> Bool {
        !afterSpendCall || delivery(of: error) == .notSent
    }
    /// The production proof reads Rust's class from the SDK's error; here the
    /// three stand-ins carry one.
    static func delivery(of error: Error) -> PlatformPaymentDelivery? {
        switch AssetLockInputLimit.innermost(error) {
        case let refusal as PlatformWalletError: return refusal.delivery
        case is NotSentRefusal: return .notSent
        case is MaybeSentRefusal: return .maybeSent
        case let refusal as LockHeldRefusal: return .lockHeld(refusal.outPoint)
        default: return nil
        }
    }
}
/// The SDK's class of a failed payment (`PlatformWalletResult.swift`).
enum PlatformPaymentDelivery: Equatable {
    case notSent, maybeSent
    case lockHeld(AssetLockBuiltOutPoint)
}
struct AssetLockBuiltOutPoint: Equatable { let txid: Data; let vout: UInt32 }
/// An SDK failure Rust classed `.maybeSent`.
struct MaybeSentRefusal: Error {}
/// An SDK failure Rust classed `.lockHeld(outPoint)`.
struct LockHeldRefusal: Error { let outPoint: AssetLockBuiltOutPoint }
enum AssetLockInputLimit {
    struct Check: Equatable {}
    static func check(for error: Error) -> Check? {
        switch innermost(error) {
        case let refusal as NotSentRefusal: return refusal.inputLimit ? Check() : nil
        case is UnclassifiedInputLimit: return Check()
        default: return nil
        }
    }
    static func innermost(_ error: Error) -> Error {
        if case ShieldedTransferCoordinator.CoordinatorError.transferFailed(let underlying) = error {
            return innermost(underlying)
        }
        return error
    }
}

@MainActor enum SwiftDashSDKTransactionSender {
    struct CoinJoinWalletBinding: Equatable {
        let walletId: Data
        let network: String
        static var selected: Self?
        static func current() -> Self? { selected }
    }
}

// Diagnostic output edges; retry decisions and failure persistence are production code.
enum AssetLockRecoveryService {
    enum RecoveryError: Error { case failed(String, Error?) }
}
enum DiagnosticLogExporter {
    static func fundingTypeName(_ value: Int) -> String { String(value) }
    static func assetLockStatusName(_ value: Int) -> String { String(value) }
}
enum DWLogger {
    static func log(_ message: String) {}
    static func log(_ message: String, className: String) {}
    static func logDebug(_ message: String, className: String) {}
    static func logWarning(_ message: String, className: String) {}
    static func logError(_ message: String, className: String) {}
    static func sharedInstance() -> Any? { nil }
}

@MainActor final class DrainClaimSettler {
    init(operation: UUID, timeout: TimeInterval, lookup: ShieldedTxLookup) {}
    func start() { preconditionFailure("Completed drain settling belongs to the application tests") }
}

@MainActor final class PlatformAddressSyncCoordinator {
    enum SendError: Error {}
    static let shared = PlatformAddressSyncCoordinator()
    var resume: ((Data, UInt32, UInt64) async throws -> Void)?
    func resumeFundFromCore(outPointTxid: Data, outPointVout: UInt32, recipientAmountDuffs: UInt64) async throws {
        guard let resume else { preconditionFailure("Test must supply the native resume outcome") }
        try await resume(outPointTxid, outPointVout, recipientAmountDuffs)
    }
}
