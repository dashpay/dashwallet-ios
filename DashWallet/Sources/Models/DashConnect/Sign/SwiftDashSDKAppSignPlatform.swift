import Foundation
import SwiftData
import SwiftDashSDK

/// The running wallet and SDK behind `dashpay://sign`. The checks of a
/// transition, the choice of its key, and what an answer to a broadcast means
/// are all the SDK's.
@MainActor
final class SwiftDashSDKAppSignPlatform: AppSignPlatform {
    /// How long a request that started the app waits for the SDK and the
    /// identity.
    private static let startTimeout: Duration = .seconds(30)
    private static let startPoll: Duration = .milliseconds(300)

    private static let logger = AppLogger(category: "dashconnect.app-sign-platform")

    private let authorizer = DWIdentityAuthorizer()

    var network: DashConnectNetwork { PlatformDashConnectDataSource.currentEnvironmentNetwork() }

    func scope(on network: DashConnectNetwork) -> AppSignScope? {
        UserDefaultsDashConnectStore(network: network).scopeKey.map {
            AppSignScope(storeKey: $0, endpoint: network == .devnet ? DevnetConfiguration.quorumURL : nil)
        }
    }

    func openedScope(on network: DashConnectNetwork) async throws -> AppSignScope {
        try await Self.waiting { scope(on: network) }
    }

    /// What `read` gives once it gives anything, polled for as long as the
    /// wallet may take to start.
    private static func waiting<Value>(_ read: () -> Value?) async throws -> Value {
        let deadline = ContinuousClock.now + startTimeout
        while true {
            if let value = read() { return value }
            guard ContinuousClock.now < deadline else { throw AppTransitionError.readFailed(message: "The wallet is not running") }
            try await Task.sleep(for: startPoll)
        }
    }

    // MARK: - The wallet

    private struct Runtime {
        let wallet: ManagedPlatformWallet
        let signer: KeychainSigner
        let identityId: Data?
    }

    /// The runtime, once its identity is known or known to be missing; `nil`
    /// before that.
    private func runtime() -> Runtime? {
        let host = SwiftDashSDKHost.shared
        guard let wallet = host.wallet, let network = host.runningNetwork, network == WalletEnvironment.network, host.sdk != nil,
              let modelContainer = host.modelContainer,
              let signer = host.keychainSigner(over: modelContainer),
              WalletEnvironment.activeWalletIdHex as String? == wallet.walletId.hexEncodedString() else { return nil }
        let identity = DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
        if identity.identityId == nil {
            guard !identity.isLoading, Self.isIdentityRecoverySettled(walletId: wallet.walletId, network: network) else {
                return nil
            }
        }
        return Runtime(wallet: wallet, signer: signer, identityId: identity.identityId)
    }

    private static func isIdentityRecoverySettled(walletId: Data, network: Network) -> Bool {
        #if DASHPAY
        return DWSameSeedIdentityRecoveryCoordinator.shared.isSettled(walletId: walletId, network: network)
        #else
        return true
        #endif
    }

    private func requireRuntime() throws -> Runtime {
        guard let runtime = runtime() else { throw AppTransitionError.readFailed(message: "The wallet is not running") }
        return runtime
    }

    func context() async throws -> AppSignContext {
        try await Self.waiting {
            guard let runtime = runtime(), let scope = scope(on: network) else { return nil }
            return AppSignContext(
                network: network, scope: scope, walletIdHex: runtime.wallet.walletId.hexEncodedString(),
                identityId: runtime.identityId)
        }
    }

    private func identity(_ identityId: Data) -> PersistentIdentity? {
        SwiftDashSDKHost.shared.modelContainer.flatMap {
            PersistentIdentity.fetch(in: $0.mainContext, identityId: identityId)
        }
    }

    func name(ofIdentity identityId: Data) -> String? {
        guard let identity = identity(identityId) else { return nil }
        let name = [identity.alias, identity.ownedMainDpnsName, identity.dpnsName]
            .compactMap { $0 }
            .first { !$0.isEmpty }
        return name.map(AppSignText.escaped)
    }

    func keys(ofIdentity identityId: Data) -> [UInt32: AppSignIdentityKey] {
        guard let container = SwiftDashSDKHost.shared.modelContainer else { return [:] }
        // A context of its own, so that keys stored a moment ago are in it.
        // The rows are only readable while it is alive.
        let context = ModelContext(container)
        let owner = identityId.toBase58String()
        let descriptor = FetchDescriptor<PersistentPublicKey>(predicate: #Predicate { $0.identityId == owner })
        return withExtendedLifetime(context) { Self.keys((try? context.fetch(descriptor)) ?? []) }
    }

    private static func keys(_ keys: [PersistentPublicKey]) -> [UInt32: AppSignIdentityKey] {
        Dictionary(keys.compactMap { key -> (UInt32, AppSignIdentityKey)? in
            let bound = AppConnect.storedBound(
                boundsKind: key.effectiveContractBoundsKind, boundIds: key.contractBounds,
                documentTypeName: key.contractBoundsDocumentTypeName)
            // A key with a bound that does not read is not described.
            guard let purpose = key.purposeEnum, let level = key.securityLevelEnum,
                  bound != nil || key.effectiveContractBoundsKind == 0 else { return nil }
            return (UInt32(bitPattern: key.keyId), AppSignIdentityKey(
                purpose: purpose, securityLevel: level, bounds: bound.map(bounds),
                totalBudget: key.totalBudgetCredits, expiresAt: key.expiresAtMillis))
        }, uniquingKeysWith: { first, _ in first })
    }

    private static func bounds(_ bound: AppConnect.StoredBound) -> ManagedPlatformWallet.ContractBounds {
        switch bound {
        case .contractGroup(let id): return .contractGroup(id: id)
        case .singleContract(let id): return .singleContract(id: id)
        case .documentType(let id, let name): return .singleContractDocumentType(id: id, documentTypeName: name)
        }
    }

    func activate(identity identityId: Data, scope: AppSignScope) {
        guard self.scope(on: network) == scope, let wallet = wallet(of: scope) else { return }
        DWCurrentUserIdentityInfo.shared.selectMainIdentity(identityId, walletId: wallet.walletId)
    }

    func authorize() async throws {
        try await authorizer.authorizeForDashConnect()
    }

    // MARK: - The SDK

    func review(_ transition: Data) async throws -> AppTransitionReview {
        let runtime = try requireRuntime()
        return try await runtime.wallet.reviewAppTransition(transition, signer: runtime.signer)
    }

    func sign(_ transition: Data, keyId: UInt32, reviewedHash: Data) async throws -> SignedAppTransition {
        let runtime = try requireRuntime()
        return try await runtime.wallet.signAppTransition(
            transition, expectedKeyId: keyId, expectedHash: reviewedHash, signer: runtime.signer)
    }

    /// An error the SDK throws here means that nothing was sent.
    func submit(_ signed: Data, mayHaveBeenSent: Bool, scope: AppSignScope) async throws -> AppTransitionOutcome {
        // Another network would refuse it for good, and that says nothing
        // about the one it was signed for.
        guard self.scope(on: network) == scope else { return .notSent }
        do {
            return try await requireRuntime().wallet.submitAppTransition(signed, mayHaveBeenSent: mayHaveBeenSent)
        } catch let error as CancellationError {
            throw error
        } catch {
            Self.logger.error(
                "🔗 DASHCONNECT :: signed request not sent: \(AppConnectWriteExecutor.logDescription(of: error), privacy: .public)")
            return .notSent
        }
    }

    func refresh(identity identityId: Data, scope: AppSignScope) async throws {
        do {
            guard let wallet = wallet(of: scope) else { throw AppTransitionError.readFailed(message: "The wallet is not loaded") }
            try await wallet.refreshIdentity(identityId: identityId)
        } catch {
            Self.logger.warning(
                "🔗 DASHCONNECT :: identity not read again: \(AppConnectWriteExecutor.logDescription(of: error), privacy: .public)")
            throw error
        }
        await DWCurrentUserIdentityInfo.shared.refreshCurrentBalanceFromNetwork()
    }

    /// The loaded wallet that `scope` names, active or not; `nil` when the
    /// app runs on another network or devnet.
    private func wallet(of scope: AppSignScope) -> ManagedPlatformWallet? {
        let host = SwiftDashSDKHost.shared
        guard host.runningNetwork == WalletEnvironment.network, self.scope(on: network)?.endpoint == scope.endpoint,
              let wallets = host.manager?.wallets else { return nil }
        let store = UserDefaultsDashConnectStore(network: network)
        return wallets.values.first {
            store.pinned(toWalletIdHex: $0.walletId.hexEncodedString()).scopeKey == scope.storeKey
        }
    }
}
