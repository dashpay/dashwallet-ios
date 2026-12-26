import Combine
import Foundation
import SwiftData
import SwiftDashSDK

/// Gives the active identity the keys the wallet signs and messages with, when
/// one is missing: an identity made elsewhere, or by an earlier version. Runs in
/// the background without asking, since it only adds the wallet's own keys, and
/// pays from the identity's credits, never from the Core balance.
///
/// Shared, as it watches for the life of the app and must not run twice at once
/// for one identity.
@MainActor
final class DWIdentityKeyMaintenance: SyncingActivityMonitorObserver {
    static let shared = DWIdentityKeyMaintenance()

    private static let logger = AppLogger(category: "identity-key-maintenance")

    private var cancellables = Set<AnyCancellable>()
    private var task: Task<Void, Never>?
    /// The identities known to need nothing more in this run of the app.
    private var settled = Set<String>()
    /// Tries that failed, by identity. Platform can refuse an update for good.
    private var failures: [String: Int] = [:]
    private static let maxFailures = 3
    /// After a signal the app may still open the link that started it.
    private static let quietTime: Duration = .seconds(5)

    /// Looks now, and again after each sync and whenever the active identity
    /// may have become known or changed. A failed try waits for the next.
    func start() {
        guard cancellables.isEmpty else { return }
        for name in [Notification.Name.DWDashPayRegistrationStatusUpdated,
                     DWSameSeedIdentityRecoveryCoordinator.didSettleNotification,
                     DashConnectInbox.requestDidCloseNotification, Notification.Name("DWAppDidUnlockNotification")] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.run() }
                .store(in: &cancellables)
        }
        SyncingActivityMonitor.shared.add(observer: self)
        run()
    }

    nonisolated func syncingActivityMonitorProgressDidChange(_ progress: Double) {}

    nonisolated func syncingActivityMonitorStateDidChange(
        previousState: SyncingActivityMonitor.State, state: SyncingActivityMonitor.State
    ) {
        guard state == .syncDone, previousState != .syncDone else { return }
        Task { @MainActor in self.run() }
    }

    private func run() {
        guard task == nil, SyncingActivityMonitor.shared.state == .syncDone,
              let wallet = SwiftDashSDKHost.shared.wallet, let network = SwiftDashSDKHost.shared.runningNetwork,
              let identityId = DWCurrentUserIdentityInfo.shared.refreshedSnapshot().identityId else { return }
        let key = "\(wallet.walletId.hexEncodedString()) \(network.persistenceScope) \(identityId.hexEncodedString())"
        guard !settled.contains(key), failures[key, default: 0] < Self.maxFailures else { return }
        task = Task {
            defer { task = nil }
            // An app built its request on the identity as it is: an update of
            // the wallet's own would make it out of date. Closing it asks again.
            try? await Task.sleep(for: Self.quietTime)
            guard !DashConnectInbox.shared.hasRequestWaitingOrOpen else { return }
            do {
                // One turn with the DashConnect writes: each update names the
                // identity's next revision.
                let isSettled = try await DashConnectOperationGate.shared.run(for: wallet.walletId.hexEncodedString()) {
                    try await addMissingKeys(to: identityId, wallet: wallet, network: network)
                }
                if isSettled { settled.insert(key) }
            } catch {
                failures[key, default: 0] += 1
                Self.logger.warning("🪪 KEYS :: not checked or added, waits for the next sync: \(AppLogMessage.errorSummary(error), privacy: .public)")
            }
        }
    }

    /// False when there is something left to do once the identity has credits.
    private func addMissingKeys(to identityId: Data, wallet: ManagedPlatformWallet, network: Network) async throws -> Bool {
        // Keys may have been added or turned off on another device.
        try await wallet.refreshIdentity(identityId: identityId)
        guard let container = SwiftDashSDKHost.shared.modelContainer,
              SwiftDashSDKHost.shared.wallet?.walletId == wallet.walletId,
              let signer = SwiftDashSDKHost.shared.keychainSigner(over: container),
              let identity = DWIdentityKeyUpgrader.fetchIdentityRow(ownerId: identityId, modelContainer: container),
              identity.wallet?.walletId == wallet.walletId else { return false }
        guard let (keys, lastId) = Self.keys(of: identityId, in: container, signer: signer) else { return false }
        switch DWIdentityKeyUpgrader.missingKeys(in: keys, lastId: lastId) {
        case .none:
            return true
        case .cannotAdd:
            Self.logger.info("🪪 KEYS :: the wallet holds no master key of this identity, nothing added")
            return true
        case .add(let missing):
            var fee = AppSignFeeEstimate(transitionBytes: 0, feeIncrease: 0)
            fee.addKeys(missing.count)
            guard try await wallet.refreshIdentityBalance(identityId: identityId) >= fee.credits else {
                Self.logger.info("🪪 KEYS :: \(missing.count, privacy: .public) missing, not enough credits")
                return false
            }
            guard SwiftDashSDKHost.shared.wallet?.walletId == wallet.walletId else { return false }
            try await DWIdentityKeyUpgrader.add(missing, to: identity, wallet: wallet, signer: signer, network: network)
            Self.logger.info("🪪 KEYS :: \(missing.count, privacy: .public) added")
            AppConnectIdentityChange.announce()
            // The next look confirms them.
            return false
        }
    }

    /// The stored keys of the identity and the highest id among them; `nil`
    /// when none is stored.
    private static func keys(
        of identityId: Data, in container: ModelContainer, signer: KeychainSigner
    ) -> (keys: [DWIdentityKeyUpgrader.HeldKey], lastId: UInt32)? {
        // A context of its own, so that keys stored a moment ago are in it.
        let context = ModelContext(container)
        let owner = identityId.toBase58String()
        let descriptor = FetchDescriptor<PersistentPublicKey>(predicate: #Predicate { $0.identityId == owner })
        return withExtendedLifetime(context) {
            guard let rows = try? context.fetch(descriptor),
                  let lastId = rows.map({ UInt32(bitPattern: $0.keyId) }).max() else { return nil }
            let keys = rows.compactMap { key -> DWIdentityKeyUpgrader.HeldKey? in
                guard let purpose = key.purposeEnum, let level = key.securityLevelEnum, let type = key.keyTypeEnum else { return nil }
                return .init(
                    purpose: purpose, securityLevel: level, keyType: type,
                    isEnabled: !key.isDisabled,
                    // Also an expiry: the SDK signs no request with such a key.
                    isLimited: key.effectiveContractBoundsKind != 0 || key.totalBudgetCredits != nil || key.expiresAtMillis != nil,
                    isHeld: signer.canSign(identityPublicKey: key.publicKeyData))
            }
            return (keys, lastId)
        }
    }
}
