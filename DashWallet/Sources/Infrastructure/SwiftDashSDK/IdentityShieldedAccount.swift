//
//  IdentityShieldedAccount.swift
//  DashWallet
//
//  Session-scoped store for the active identity's Identity Shielded balance.
//  It is the one place that decides what a reader may show: an amount only
//  for a balance the SDK scanned in this session, `syncing` while it is not
//  read yet, `unknown` after a failed read, never 0 for an unknown value.
//

import Combine
import Foundation
import SwiftDashSDK

/// What one published value is bound to. A result that arrives for another
/// scope is dropped.
struct IdentityShieldedScope: Equatable {
    let walletId: Data
    let network: String
    let identityId: Data
    let identityIndex: UInt32
    let managerInstance: ObjectIdentifier

    /// The network as this scope, the ownership scope and the live spend scope record it; the one form, so a
    /// scope recorded at one site compares equal to one built at another.
    static func networkKey(_ network: Network) -> String {
        String(network.rawValue)
    }
}

/// One identity of the open wallet, as the scope resolution reads it.
struct IdentityShieldedIdentityCandidate: Equatable {
    let identityId: Data
    let identityIndex: UInt32
    let isRegistered: Bool
    let isMain: Bool
}

/// The scope is the one identity that is registered and main. Without a wallet,
/// a network or an SDK manager, or without such an identity, there is no scope.
enum IdentityShieldedScopeResolver {
    static func scope(walletId: Data?, network: String?, candidates: [IdentityShieldedIdentityCandidate],
                      managerInstance: ObjectIdentifier?) -> IdentityShieldedScope? {
        guard let walletId, let network, let managerInstance,
              let active = candidates.first(where: { $0.isRegistered && $0.isMain }) else { return nil }
        return IdentityShieldedScope(walletId: walletId, network: network, identityId: active.identityId,
                                     identityIndex: active.identityIndex, managerInstance: managerInstance)
    }
}

enum IdentityShieldedState: Equatable {
    case noIdentity
    case syncing
    case unknown
    case available(UInt64)
}

/// The SDK's answer for the identity's account, reduced to what the store needs.
enum IdentityShieldedBalanceReading: Equatable {
    case noHistory
    case restored
    case scannedThisSession(UInt64)
    case accountMissing
    case unbound
}

/// The shielded accounts of an open wallet's registered identities, main or not.
struct IdentityShieldedWalletAccounts: Equatable {
    let walletId: Data
    let accounts: [UInt32]
}

/// The kind of source an Identity Shielded log line names: never the account number or the identity.
enum IdentityShieldedLog {
    static func source(_ account: UInt32) -> String {
        account == 0 ? "source=shielded" : "source=identityShielded"
    }
}

@MainActor
protocol IdentityShieldedSDKCalling: AnyObject {
    func prepare(scope: IdentityShieldedScope) async throws
    func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading
    /// Whether a read error is one a fresh read would not hit: the read is retried, not published as failed.
    func isTransientReadError(_ error: Error) -> Bool
    /// Whether a transient error may also be a lasting failure: the SDK reports both with one error.
    func mayBeLastingFailure(_ error: Error) -> Bool
}

@MainActor
final class IdentityShieldedAccountStore: ObservableObject {
    /// Identity Shielded is SDK shielded account `accountBase + identity index`.
    static let accountBase: UInt32 = 0x4000_0000

    @Published private(set) var state: IdentityShieldedState = .noIdentity
    private(set) var scope: IdentityShieldedScope?

    var accountIndex: UInt32? {
        scope.map { Self.accountBase + $0.identityIndex }
    }

    private let sdk: IdentityShieldedSDKCalling
    private var preparedScope: IdentityShieldedScope?
    /// The preparation started when the scope was set; a pass end waits for it before preparing again.
    private var preparationTask: Task<Void, Never>?
    /// Bumped by every scope change: a result started under another epoch is dropped, also when the scope went
    /// away and came back equal.
    private var scopeEpoch: UInt64 = 0
    /// The one pass-end read in flight, and whether a pass ended while it ran (it then reads once more).
    private var readTask: Task<Void, Never>?
    private var readRequested = false
    /// Pass ends in a row that kept the last state on an error that may also be a lasting failure: the SDK
    /// reports one with the same error as a busy store (dashpay/platform#7213), so after `keptPassLimit` of
    /// them the card turns Unknown (owner, 2026-12-20). A crossed bind and a cancelled read do not count.
    private var keptPasses = 0
    static let keptPassLimit = 3

    /// Asks the sync owner for a shielded sync pass; called once per scope, after its account is prepared, so a
    /// pass that starts after the identity became known scans it.
    var passRequest: (() -> Void)?

    init(sdk: IdentityShieldedSDKCalling) {
        self.sdk = sdk
    }

    /// A new scope prepares its account at once, so the next shielded sync pass scans it. A preparation the
    /// SDK refuses (before the wallet's shielded bind) changes nothing: the pass end prepares again.
    func setScope(_ newScope: IdentityShieldedScope?) {
        guard newScope != scope else { return }
        scope = newScope
        scopeEpoch &+= 1
        keptPasses = 0
        preparedScope = nil
        state = newScope == nil ? .noIdentity : .syncing
        preparationTask?.cancel()
        preparationTask = nil
        guard let newScope else { return }
        let epoch = scopeEpoch
        preparationTask = Task { [weak self, sdk] in
            do {
                try await sdk.prepare(scope: newScope)
            } catch {
                Self.logFailure("prepare", reason: AppLogMessage.errorSummary(error))
                return
            }
            guard let self, self.scopeEpoch == epoch else { return }
            self.preparedScope = newScope
            self.passRequest?()
        }
    }

    /// Waits for the preparation started by the last `setScope`.
    func preparation() async {
        await preparationTask?.value
    }

    /// Without a scope does nothing. One pass-end read runs at a time: a pass that ends while one runs makes it
    /// read once more when it is done, so results are published in read order. Returns when the read that
    /// covers this pass is done.
    func syncPassFinished() async {
        guard scope != nil else { return }
        if let running = readTask {
            readRequested = true
            await running.value
            return
        }
        let task = Task { [weak self] in
            repeat {
                self?.readRequested = false
                await self?.readOnce()
            } while self?.readRequested == true
            self?.readTask = nil
        }
        readTask = task
        await task.value
    }

    /// Waits for the running preparation. A scope change at any point ends the read with nothing published.
    /// Prepares the account if it is not prepared yet (a failed preparation turns the card Unknown and reads
    /// nothing), then reads its balance: Available when scanned this session, Syncing when restored or without
    /// history, Unknown when the read fails, the account is missing or the wallet is unbound. A transient error
    /// is read again (up to two more reads); when every read hit one, or the SDK cancelled the read (Clear,
    /// stop, a failed bind), the last state stays and the next pass end reads again (the SDK's contract). A
    /// busy store during the preparation keeps the last state too; `keptPassLimit` such pass ends in a row turn
    /// the card Unknown. A read of an earlier scope session publishes nothing.
    private func readOnce() async {
        guard let passScope = scope else { return }
        let epoch = scopeEpoch
        await preparation()
        guard scopeEpoch == epoch else { return }
        if preparedScope != passScope {
            do {
                try await sdk.prepare(scope: passScope)
            } catch {
                guard scopeEpoch == epoch else { return }
                // A busy store is not a refused preparation: the last state stays and the next pass end prepares
                // again (owner, 2026-12-20).
                if sdk.isTransientReadError(error) {
                    keepLastState("prepare", error, epoch: epoch)
                    return
                }
                Self.logFailure("prepare", reason: AppLogMessage.errorSummary(error))
                publish(.unknown, epoch: epoch)
                return
            }
            guard scopeEpoch == epoch else { return }
            preparedScope = passScope
        }
        let reading: IdentityShieldedBalanceReading
        do {
            reading = try await ShieldedBalanceController.readLocalSnapshot(
                load: { [sdk] in
                    guard self.scopeEpoch == epoch else { throw CancellationError() }
                    return try await sdk.readBalance(scope: passScope)
                },
                // Retries a bind that crossed the read and a busy store lock alike: both mean a fresh read is safe.
                isBindingChange: { [sdk] in sdk.isTransientReadError($0) })
        } catch {
            guard scopeEpoch == epoch else {
                DWLogger.log("IDENTITY-SHIELDED balance read skipped reason=scope changed")
                return
            }
            // A busy store, and a read the SDK cancelled (Clear, stop, a failed bind: their owner applies the
            // outcome), keep the last state; the next pass end reads again (SDK contract; owner, 2026-12-20).
            if sdk.isTransientReadError(error) || error is CancellationError {
                keepLastState("balance read", error, epoch: epoch)
                return
            }
            Self.logFailure("balance read", reason: AppLogMessage.errorSummary(error))
            publish(.unknown, epoch: epoch)
            return
        }
        switch reading {
        case .scannedThisSession(let amount): publish(.available(amount), epoch: epoch)
        // Bound but not scanned yet is not read yet in this session (AC-02);
        // a missing account or an unbound wallet is a failed read.
        case .restored, .noHistory: publish(.syncing, epoch: epoch)
        case .accountMissing:
            Self.logFailure("balance read", reason: "account missing")
            publish(.unknown, epoch: epoch)
        case .unbound:
            Self.logFailure("balance read", reason: "unbound")
            publish(.unknown, epoch: epoch)
        }
    }

    /// Why a preparation or a balance read failed: the step and the reason (the error's type and case, or the
    /// reading that is not a balance), never Platform's text or an id. The card turns Unknown, except after the
    /// early preparation, which leaves it Syncing.
    /// Keeps the last state for this pass end, or turns the card Unknown once `keptPassLimit` pass ends in a
    /// row kept it.
    private func keepLastState(_ step: String, _ error: Error, epoch: UInt64) {
        guard sdk.mayBeLastingFailure(error) else {
            DWLogger.log("IDENTITY-SHIELDED \(step) kept the last state reason=\(AppLogMessage.errorSummary(error))")
            return
        }
        keptPasses += 1
        guard keptPasses >= Self.keptPassLimit else {
            DWLogger.log("IDENTITY-SHIELDED \(step) kept the last state passes=\(keptPasses) reason=\(AppLogMessage.errorSummary(error))")
            return
        }
        Self.logFailure(step, reason: "\(AppLogMessage.errorSummary(error)) passes=\(keptPasses)")
        publish(.unknown, epoch: epoch)
    }

    private static func logFailure(_ step: String, reason: String) {
        DWLogger.log("IDENTITY-SHIELDED \(step) failed reason=\(reason)")
    }

    private func publish(_ newState: IdentityShieldedState, epoch: UInt64) {
        guard scopeEpoch == epoch else { return }
        keptPasses = 0
        state = newState
    }
}

/// Production calls over the SDK. The manager is resolved at call time, so a
/// manager that was replaced since the scope was set is refused.
@MainActor
final class SwiftDashSDKIdentityShieldedCalls: IdentityShieldedSDKCalling {
    enum CallError: Error {
        case managerChanged
        case noManager
    }

    /// Returns the running manager if it is the one the scope was set with; throws
    /// `noManager` when none is running and `managerChanged` when another one replaced it.
    static func checkedManager<M: AnyObject>(_ current: M?, expected: ObjectIdentifier) throws -> M {
        guard let current else { throw CallError.noManager }
        guard ObjectIdentifier(current) == expected else { throw CallError.managerChanged }
        return current
    }

    private let manager: () -> PlatformWalletManager?
    private let resolver: MnemonicResolver

    init(manager: @escaping () -> PlatformWalletManager?, resolver: MnemonicResolver) {
        self.manager = manager
        self.resolver = resolver
    }

    func prepare(scope: IdentityShieldedScope) async throws {
        let current = try currentManager(for: scope)
        _ = try await current.prepareShieldedIdentityAddress(walletId: scope.walletId,
                                                             identityId: scope.identityId,
                                                             resolver: resolver)
    }

    func readBalance(scope: IdentityShieldedScope) async throws -> IdentityShieldedBalanceReading {
        let current = try currentManager(for: scope)
        let local = try await current.localShieldedBalanceSnapshot(walletId: scope.walletId)
        return Self.reading(local, identityIndex: scope.identityIndex)
    }

    /// The reading of identity `identityIndex`'s account in the SDK's local balance snapshot.
    static func reading(_ local: ShieldedLocalBalanceState, identityIndex: UInt32) -> IdentityShieldedBalanceReading {
        switch local {
        case .unbound:
            return .unbound
        case .restoreIncomplete:
            return .restored
        case .ready(let snapshot):
            guard let account = snapshot.accounts[IdentityShieldedAccountStore.accountBase + identityIndex] else {
                return .accountMissing
            }
            switch account.source {
            case .noHistory: return .noHistory
            case .restored: return .restored
            case .scannedThisSession: return .scannedThisSession(account.spendableCredits)
            }
        }
    }

    /// A bind that crossed the read's delivery, or the store lock held past the read's budget (the FFI reports
    /// it as a wallet operation error with no type of its own): a fresh read is safe. Everything else is final.
    func isTransientReadError(_ error: Error) -> Bool {
        if let error = error as? ShieldedLocalBalanceReadError, error == .bindingChanged { return true }
        if let error = error as? PlatformWalletError, case .walletOperation = error { return true }
        return false
    }

    /// The busy store's error, which also covers lasting native failures.
    func mayBeLastingFailure(_ error: Error) -> Bool {
        if let error = error as? PlatformWalletError, case .walletOperation = error { return true }
        return false
    }

    private func currentManager(for scope: IdentityShieldedScope) throws -> PlatformWalletManager {
        try Self.checkedManager(manager(), expected: scope.managerInstance)
    }
}
