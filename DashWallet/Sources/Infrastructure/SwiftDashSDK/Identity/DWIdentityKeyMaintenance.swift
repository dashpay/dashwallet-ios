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

    /// Whether an app's request rests on the identity as it is: one that is open
    /// or may still open, or an approved one whose result is not known, also
    /// when its sheet is closed (`AppSignRecordStore.openLifetime` ends that).
    private static func isInUse(_ identityId: Data, by scope: AppSignScope?) -> Bool {
        DashConnectInbox.shared.hasRequestWaitingOrOpen
            || scope.map { AppSignRecordStore().hasOpenRequest(ofIdentity: identityId, scope: $0, now: Date()) } == true
    }

    private func run() {
        guard task == nil, SyncingActivityMonitor.shared.state == .syncDone,
              let wallet = SwiftDashSDKHost.shared.wallet, let network = SwiftDashSDKHost.shared.runningNetwork,
              let identityId = DWCurrentUserIdentityInfo.shared.refreshedSnapshot().identityId else { return }
        let key = "\(wallet.walletId.hexEncodedString()) \(network.persistenceScope) \(identityId.hexEncodedString())"
        guard !settled.contains(key), failures[key, default: 0] < Self.maxFailures else { return }
        let platform = SwiftDashSDKAppSignPlatform()
        let scope = platform.scope(on: platform.network)
        task = Task {
            defer { task = nil }
            // An app built its request on the identity as it is: an update of
            // the wallet's own would make it out of date. Closing it asks
            // again, and so does the next sync.
            try? await Task.sleep(for: Self.quietTime)
            guard !Self.isInUse(identityId, by: scope) else { return }
            do {
                // One turn with the DashConnect writes: each update names the
                // identity's next revision.
                let outcome = try await DashConnectOperationGate.shared.run(for: wallet.walletId.hexEncodedString()) {
                    try await addMissingKeys(to: identityId, wallet: wallet, network: network, isInUse: { Self.isInUse(identityId, by: scope) })
                }
                if outcome == .settled { settled.insert(key) }
            } catch {
                failures[key, default: 0] += 1
                Self.logger.warning("🪪 KEYS :: not checked or added, waits for the next sync: \(AppLogMessage.errorSummary(error), privacy: .public)")
            }
        }
    }

    enum Outcome {
        /// The identity needs nothing more in this run of the app.
        case settled
        /// Something is left to do: the next signal looks again.
        case unfinished
    }

    private func addMissingKeys(
        to identityId: Data, wallet: ManagedPlatformWallet, network: Network, isInUse: @escaping @MainActor () -> Bool
    ) async throws -> Outcome {
        // Keys may have been added or turned off on another device.
        try await wallet.refreshIdentity(identityId: identityId)
        guard let container = SwiftDashSDKHost.shared.modelContainer,
              SwiftDashSDKHost.shared.wallet?.walletId == wallet.walletId,
              let signer = SwiftDashSDKHost.shared.keychainSigner(over: container),
              let identity = DWIdentityKeyUpgrader.fetchIdentityRow(ownerId: identityId, modelContainer: container),
              identity.wallet?.walletId == wallet.walletId,
              let (keys, lastId) = Self.keys(of: identityId, in: container, signer: signer) else { return .unfinished }
        return try await Self.add(
            DWIdentityKeyUpgrader.missingKeys(in: keys, lastId: lastId),
            balance: { try await wallet.refreshIdentityBalance(identityId: identityId) },
            mayAdd: { SwiftDashSDKHost.shared.wallet?.walletId == wallet.walletId && !isInUse() },
            add: {
                try await DWIdentityKeyUpgrader.add($0, to: identity, wallet: wallet, signer: signer, network: network)
                AppConnectIdentityChange.announce()
            })
    }

    /// Adds what is `missing` when the identity can pay for it. `mayAdd` is
    /// asked last, right before the update is sent: a request may have come
    /// while Platform was read. Giving way to one is no failure.
    static func add(
        _ missing: DWIdentityKeyUpgrader.MissingKeys, balance: () async throws -> UInt64, mayAdd: () -> Bool,
        add: ([DWDashPayIdentityKeys.KeySpecification]) async throws -> Void
    ) async throws -> Outcome {
        switch missing {
        case .none:
            return .settled
        case .cannotAdd:
            logger.info("🪪 KEYS :: the wallet holds no master key of this identity, nothing added")
            return .settled
        case .add(let keys):
            var fee = AppSignFeeEstimate(transitionBytes: 0, feeIncrease: 0)
            fee.addKeys(keys.count)
            guard try await balance() >= fee.credits else {
                logger.info("🪪 KEYS :: \(keys.count, privacy: .public) missing, not enough credits")
                return .unfinished
            }
            guard mayAdd() else {
                logger.info("🪪 KEYS :: \(keys.count, privacy: .public) missing, waits for an app's request to end")
                return .unfinished
            }
            try await add(keys)
            logger.info("🪪 KEYS :: \(keys.count, privacy: .public) added")
            // The next look confirms them.
            return .unfinished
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
