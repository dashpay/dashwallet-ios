//
//  DWIdentityKeyUpgrader.swift
//  DashWallet
//
//  Adds the keys for contact requests the current identity lacks via an
//  IdentityUpdate transition: the classical DashPay ENCRYPTION /
//  DECRYPTION pair, or the pair a private request needs.
//
//  New registrations include both keys in IdentityCreate where the SDK
//  takes them (before protocol version 16). This upgrader is the lazy
//  fallback for every identity without them: one created before that
//  policy, or with the post-quantum keys alone.
//
//  dashpay target only.
//

import Foundation
import SwiftData
import SwiftDashSDK

@MainActor
enum DWIdentityKeyUpgrader {

    private static let logger = AppLogger(category: "swift-sdk-migration.identity-key-upgrader")

    /// Ensure the identity has the classical DashPay key pair a contact
    /// request needs, broadcasting one IdentityUpdate that adds what it
    /// lacks. The SDK decides on the identity as the network holds it:
    /// whether a key is missing, which one, its id and its bounds. Caller
    /// must have passed the spend/PIN gate already. The update transition
    /// itself is signed by `signer` with the identity's existing MASTER key.
    ///
    /// The private keys are in the Keychain before the update is sent. The
    /// SDK reads the mnemonic of `wallet` itself, by the wallet's id.
    ///
    /// - Returns: true when an update transition was broadcast.
    /// - Throws: `PlatformWalletError.identityKeysUpdateRefused` where
    ///   Platform would refuse the keys: no key was derived, nothing was sent.
    @discardableResult
    static func ensureDashPayKeys(
        wallet: ManagedPlatformWallet,
        ownerId: Data,
        signer: KeychainSigner
    ) async throws -> Bool {
        try await ensureKeys(
            lacksKeys: { try await wallet.identityNeedsClassicalDashPayKeys(identityId: ownerId) },
            prepareKeys: { try await wallet.prePersistClassicalDashPayKeys(identityId: ownerId) },
            addKeys: { keys in
                try await wallet.updateIdentity(identityId: ownerId, addPublicKeys: keys, signer: signer)
            })
    }

    /// The same for the keys a private contact request needs, one a key
    /// exchange can be written to and one that signs it. An identity
    /// registered before protocol version 16 has neither.
    @discardableResult
    static func ensureKeyExchangeKeys(
        wallet: ManagedPlatformWallet,
        ownerId: Data,
        signer: KeychainSigner
    ) async throws -> Bool {
        try await ensureKeys(
            lacksKeys: { try await wallet.identityNeedsKeyExchangeKeys(identityId: ownerId) },
            prepareKeys: { try await wallet.prePersistKeyExchangeKeys(identityId: ownerId) },
            addKeys: { keys in
                try await wallet.updateIdentity(identityId: ownerId, addPublicKeys: keys, signer: signer)
            })
    }

    /// The upgrade last started, also when it has ended.
    private static var lastUpgrade: Task<Void, Never>?

    /// The steps of the functions above, injected so tests run without an SDK.
    /// The keys go to `addKeys` as `prepareKeys` gave them. An empty answer
    /// sends nothing: the keys were completed between the two questions.
    ///
    /// One upgrade runs at a time. The SDK numbers new keys after the ones the
    /// identity has, so two that ran together would give their keys the same
    /// ids. A later one asks once the earlier one has ended.
    static func ensureKeys(
        lacksKeys: @escaping @MainActor () async throws -> Bool,
        prepareKeys: @escaping @MainActor () async throws -> [ManagedPlatformWallet.IdentityPubkey],
        addKeys: @escaping @MainActor ([ManagedPlatformWallet.IdentityPubkey]) async throws -> Void
    ) async throws -> Bool {
        let earlier = lastUpgrade
        let upgrade = Task { @MainActor () async throws -> Bool in
            await earlier?.value
            guard try await lacksKeys() else { return false }
            let keys = try await prepareKeys()
            guard !keys.isEmpty else { return false }
            Self.logger.info("🪪 KEY-UPGRADE :: identity lacks \(keys.count, privacy: .public) DashPay key(s) — broadcasting IdentityUpdate")
            try await addKeys(keys)
            Self.logger.info("🪪 KEY-UPGRADE :: IdentityUpdate broadcast — added key(s) at ids \(keys.map(\.keyId).map(String.init).joined(separator: ","), privacy: .public)")
            return true
        }
        lastUpgrade = Task { _ = await upgrade.result }
        return try await upgrade.value
    }
}

/// Re-fetches an identity from Platform through the Rust load pipeline
/// (`loadIdentity(atIndex:)`), folding the authoritative state — public
/// keys included — back into the wallet and, via the persistence event
/// channel, the local SwiftData rows. Backs the Storage Explorer's
/// pull-to-refresh so keys added from another device become visible.
///
/// dashpay target only (same as the upgrader above).
@MainActor
enum DWIdentityReloader {

    private static let logger = AppLogger(category: "swift-sdk-migration.identity-reloader")

    /// Reload the identity persisted at `identityIndex`. Errors are logged,
    /// not thrown — pull-to-refresh has no failure UI, and the stale local
    /// rows remain an honest fallback.
    static func reload(identityIndex: UInt32) async {
        guard let wallet = SwiftDashSDKHost.shared.wallet else { return }
        do {
            let id = try await wallet.loadIdentity(atIndex: identityIndex)
            Self.logger.info("🪪 RELOAD :: identity at index \(identityIndex, privacy: .public) reloaded (found=\(id != nil, privacy: .public))")
        } catch {
            Self.logger.error("🪪 RELOAD :: identity reload failed at index \(identityIndex, privacy: .public): \(error)")
        }
    }

    /// Reload the current user's main identity, resolving its identity
    /// index from the persisted row. No-op when no identity is registered.
    static func reloadCurrentUserIdentity() async {
        guard let modelContainer = SwiftDashSDKHost.shared.modelContainer,
              let ownerId = DWCurrentUserIdentityInfo.shared.identityId else { return }
        var descriptor = FetchDescriptor<PersistentIdentity>(
            predicate: #Predicate { $0.identityId == ownerId })
        descriptor.fetchLimit = 1
        guard let row = (try? modelContainer.mainContext.fetch(descriptor))?.first else { return }
        await reload(identityIndex: row.identityIndex)
    }
}
