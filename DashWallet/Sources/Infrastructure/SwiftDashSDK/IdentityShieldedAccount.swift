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

    /// The account once its preparation finished: the SDK has bound it and can answer for it this session.
    var preparedAccountIndex: UInt32? {
        preparedScope.map { Self.accountBase + $0.identityIndex }
    }

    private let sdk: IdentityShieldedSDKCalling
    private var preparedScope: IdentityShieldedScope?
    /// The preparation started when the scope was set; a pass end waits for it before preparing again.
    private var preparationTask: Task<Void, Never>?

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
        isHeld = false
        holdEndRead?.cancel()
        holdEndRead = nil
        preparedScope = nil
        state = newScope == nil ? .noIdentity : .syncing
        preparationTask?.cancel()
        preparationTask = nil
        guard let newScope else { return }
        preparationTask = Task { [weak self, sdk] in
            do {
                try await sdk.prepare(scope: newScope)
            } catch {
                Self.logFailure("prepare", reason: AppLogMessage.errorSummary(error))
                return
            }
            guard let self, self.scope == newScope else { return }
            self.preparedScope = newScope
            self.passRequest?()
        }
    }

    /// Whether the published hold (T70) holds the identity's account; a new scope starts not held.
    private var isHeld = false
    private var holdEndRead: Task<Void, Never>?

    /// The published hold of the identity's account: while held the card says Syncing with no amount, the one read
    /// before included; when the hold ends the balance is read again at once, not at the next pass.
    func setHeld(_ held: Bool) {
        guard let heldScope = scope, held != isHeld else { return }
        isHeld = held
        if held {
            state = .syncing
        } else {
            holdEndRead = Task { [weak self] in
                guard let self, self.scope == heldScope else { return }
                await self.syncPassFinished()
            }
        }
    }

    /// Waits for the preparation started by the last `setScope`.
    func preparation() async {
        await preparationTask?.value
    }

    /// Without a scope does nothing. Waits for the running preparation. A scope that changes at any
    /// point in the pass ends it with nothing published. Prepares the account if it is not prepared yet
    /// (a failed preparation turns the card Unknown and reads nothing), then reads its balance: Available
    /// when scanned this session, Syncing when restored or without history, Unknown when the read fails,
    /// the account is missing or the wallet is unbound.
    func syncPassFinished() async {
        guard let passScope = scope else { return }
        await preparation()
        guard scope == passScope else { return }
        if preparedScope != passScope {
            do {
                try await sdk.prepare(scope: passScope)
            } catch {
                Self.logFailure("prepare", reason: AppLogMessage.errorSummary(error))
                publish(.unknown, for: passScope)
                return
            }
            guard scope == passScope else { return }
            preparedScope = passScope
        }
        let reading: IdentityShieldedBalanceReading
        do {
            reading = try await sdk.readBalance(scope: passScope)
        } catch {
            Self.logFailure("balance read", reason: AppLogMessage.errorSummary(error))
            publish(.unknown, for: passScope)
            return
        }
        switch reading {
        case .scannedThisSession(let amount): publish(.available(amount), for: passScope)
        // Bound but not scanned yet is not read yet in this session (AC-02);
        // a missing account or an unbound wallet is a failed read.
        case .restored, .noHistory: publish(.syncing, for: passScope)
        case .accountMissing:
            Self.logFailure("balance read", reason: "account missing")
            publish(.unknown, for: passScope)
        case .unbound:
            Self.logFailure("balance read", reason: "unbound")
            publish(.unknown, for: passScope)
        }
    }

    /// Why a preparation or a balance read failed: the step and the reason (the error's type and case, or the
    /// reading that is not a balance), never Platform's text or an id. The card turns Unknown, except after the
    /// early preparation, which leaves it Syncing.
    private static func logFailure(_ step: String, reason: String) {
        DWLogger.log("IDENTITY-SHIELDED \(step) failed reason=\(reason)")
    }

    private func publish(_ newState: IdentityShieldedState, for readScope: IdentityShieldedScope) {
        guard scope == readScope else { return }
        switch newState {
        case .available where isHeld: state = .syncing
        case .available, .noIdentity, .syncing, .unknown: state = newState
        }
    }
}

/// Production calls over the SDK. The manager is resolved at call time, so a
/// manager that was replaced since the scope was set is refused.
@MainActor
final class SwiftDashSDKIdentityShieldedCalls: IdentityShieldedSDKCalling {
    enum CallError: Error {
        case managerChanged
        case restoreIncomplete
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

    private func currentManager(for scope: IdentityShieldedScope) throws -> PlatformWalletManager {
        try Self.checkedManager(manager(), expected: scope.managerInstance)
    }
}
