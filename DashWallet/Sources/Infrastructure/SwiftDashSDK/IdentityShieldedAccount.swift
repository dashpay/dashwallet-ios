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

extension IdentityShieldedIdentityCandidate {
    /// The active identity: the one that is registered and main.
    static func active(in candidates: [IdentityShieldedIdentityCandidate]) -> IdentityShieldedIdentityCandidate? {
        candidates.first { $0.isRegistered && $0.isMain }
    }
}

/// The scope is the one identity that is registered and main. Without a wallet,
/// a network or an SDK manager, or without such an identity, there is no scope.
enum IdentityShieldedScopeResolver {
    static func scope(walletId: Data?, network: String?, candidates: [IdentityShieldedIdentityCandidate],
                      managerInstance: ObjectIdentifier?) -> IdentityShieldedScope? {
        guard let walletId, let network, let managerInstance,
              let active = IdentityShieldedIdentityCandidate.active(in: candidates) else { return nil }
        return IdentityShieldedScope(walletId: walletId, network: network, identityId: active.identityId,
                                     identityIndex: active.identityIndex, managerInstance: managerInstance)
    }
}

enum IdentityShieldedState: Equatable {
    /// The sync owner has not decided yet whether the wallet has an active identity (launch, a runtime stop, a
    /// network switch): a balance may exist and is not known.
    case unresolved
    /// Decided: the wallet has no active identity.
    case noIdentity
    case syncing
    case unknown
    case available(UInt64)
    /// Held after a transfer: the balance once the transfer's own outputs are found (a read made while held, plus
    /// what the hold still has to find), shown with Syncing, or nil while that is not known; not spendable until
    /// the hold ends.
    case held(expected: UInt64?)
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

    @Published private(set) var state: IdentityShieldedState = .unresolved
    private(set) var scope: IdentityShieldedScope?
    /// Whether the sync owner has decided the scope (an identity's, or none); `markUnresolved` takes it back.
    private(set) var isResolved = false
    /// The wallet a "no identity" verdict was decided for: the verdict is that wallet's only. `nil` while the scope
    /// is an identity's, while not decided, or when it was decided with no wallet named.
    private(set) var noIdentityWalletId: Data?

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
    /// `noIdentityWallet` names the wallet a `nil` scope ("no identity") was decided for; it is ignored for an
    /// identity's scope, which names its wallet itself.
    func setScope(_ newScope: IdentityShieldedScope?, noIdentityWallet: Data? = nil) {
        let decidedWallet = newScope == nil ? noIdentityWallet : nil
        guard newScope != scope || decidedWallet != noIdentityWalletId || !isResolved else { return }
        isResolved = true
        reset(to: newScope)
        noIdentityWalletId = decidedWallet
        state = newScope == nil ? .noIdentity : .syncing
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

    /// The sync owner no longer knows whether the wallet has an active identity: the scope and any hold are
    /// dropped and the balance is not known until the scope is decided again.
    func markUnresolved() {
        guard isResolved else { return }
        isResolved = false
        reset(to: nil)
        noIdentityWalletId = nil
        state = .unresolved
    }

    private func reset(to newScope: IdentityShieldedScope?) {
        scope = newScope
        scopeEpoch &+= 1
        keptPasses = 0
        holdGeneration += 1
        isHeld = false
        heldMissingCredits = nil
        heldRead = nil
        holdEndRead?.cancel()
        holdEndRead = nil
        holdStartRead?.cancel()
        holdStartRead = nil
        preparedScope = nil
        preparationTask?.cancel()
        preparationTask = nil
    }

    /// Whether the published hold holds the identity's account; a new scope starts not held.
    private var isHeld = false
    /// What the hold still has to find for this account (`ShieldedBalanceHold.missingCredits`), nil when not known.
    private var heldMissingCredits: UInt64?
    /// A balance read while held, started after the hold and after its figure last changed: an earlier one may still
    /// count the spent notes.
    private var heldRead: UInt64?
    /// Changes at each hold start and end, each change of its figure and each scope: a read publishes only into the
    /// generation it started in, so a read from before the hold or its figure never becomes the held read.
    private var holdGeneration = 0
    private var holdEndRead: Task<Void, Never>?
    private var holdStartRead: Task<Void, Never>?

    /// The published hold of the identity's account. While held the card says Syncing, with the expected balance
    /// once a read made while held and the hold's missing credits are known, else with no amount; the hold's start
    /// reads again at once. When the hold ends the balance is read again at once, not at the next pass.
    func setHeld(_ held: Bool, missingCredits: UInt64? = nil) {
        guard let heldScope = scope else { return }
        guard held else {
            guard isHeld else { return }
            isHeld = false
            holdGeneration += 1
            heldMissingCredits = nil
            heldRead = nil
            // The held state, with or without a figure, stays until the hold end's read replaces it: a screen that
            // keeps a held source's amount plans it again then.
            holdStartRead?.cancel()
            holdStartRead = nil
            holdEndRead = Task { [weak self] in
                guard let self, self.scope == heldScope else { return }
                await self.syncPassFinished()
            }
            return
        }
        guard !isHeld else {
            if missingCredits != heldMissingCredits {
                // A read from before the figure changed may still count the notes it describes: only a read started
                // from now on is added to it, and one starts now.
                heldMissingCredits = missingCredits
                holdGeneration += 1
                heldRead = nil
                holdStartRead?.cancel()
                holdStartRead = Task { [weak self] in
                    guard let self, self.scope == heldScope else { return }
                    await self.syncPassFinished()
                }
            }
            showHeld(keepingUnknown: true)
            return
        }
        heldMissingCredits = missingCredits
        isHeld = true
        holdGeneration += 1
        heldRead = nil
        state = .held(expected: nil)
        holdStartRead = Task { [weak self] in
            guard let self, self.scope == heldScope else { return }
            await self.syncPassFinished()
        }
    }

    /// `keepingUnknown`: the hold was published again with no new read, so a failed read keeps saying Unknown until
    /// a read answers (AC-02); a read that answers replaces it.
    private func showHeld(keepingUnknown: Bool = false) {
        guard let heldRead, let heldMissingCredits else {
            if !(keepingUnknown && state == .unknown) { state = .held(expected: nil) }
            return
        }
        let (expected, overflow) = heldRead.addingReportingOverflow(heldMissingCredits)
        state = .held(expected: overflow ? nil : expected)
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
        let generation = holdGeneration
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
                    keepLastState("prepare", error, epoch: epoch, generation: generation)
                    return
                }
                Self.logFailure("prepare", reason: AppLogMessage.errorSummary(error))
                publish(.unknown, epoch: epoch, generation: generation)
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
                keepLastState("balance read", error, epoch: epoch, generation: generation)
                return
            }
            Self.logFailure("balance read", reason: AppLogMessage.errorSummary(error))
            publish(.unknown, epoch: epoch, generation: generation)
            return
        }
        switch reading {
        case .scannedThisSession(let amount): publish(.available(amount), epoch: epoch, generation: generation)
        // Bound but not scanned yet is not read yet in this session (AC-02);
        // a missing account or an unbound wallet is a failed read.
        case .restored, .noHistory: publish(.syncing, epoch: epoch, generation: generation)
        case .accountMissing:
            Self.logFailure("balance read", reason: "account missing")
            publish(.unknown, epoch: epoch, generation: generation)
        case .unbound:
            Self.logFailure("balance read", reason: "unbound")
            publish(.unknown, epoch: epoch, generation: generation)
        }
    }

    /// Why a preparation or a balance read failed: the step and the reason (the error's type and case, or the
    /// reading that is not a balance), never Platform's text or an id. The card turns Unknown, except after the
    /// early preparation, which leaves it Syncing.
    /// Keeps the last state for this pass end, or turns the card Unknown once `keptPassLimit` pass ends in a
    /// row kept it.
    private func keepLastState(_ step: String, _ error: Error, epoch: UInt64, generation: Int) {
        // A read of an earlier hold generation is not a pass end of this one: the read of the new generation counts.
        guard generation == holdGeneration, sdk.mayBeLastingFailure(error) else {
            DWLogger.log("IDENTITY-SHIELDED \(step) kept the last state reason=\(AppLogMessage.errorSummary(error))")
            return
        }
        keptPasses += 1
        guard keptPasses >= Self.keptPassLimit else {
            DWLogger.log("IDENTITY-SHIELDED \(step) kept the last state passes=\(keptPasses) reason=\(AppLogMessage.errorSummary(error))")
            return
        }
        Self.logFailure(step, reason: "\(AppLogMessage.errorSummary(error)) passes=\(keptPasses)")
        publish(.unknown, epoch: epoch, generation: generation)
    }

    private static func logFailure(_ step: String, reason: String) {
        DWLogger.log("IDENTITY-SHIELDED \(step) failed reason=\(reason)")
    }

    /// A read's answer, started in scope epoch `epoch` and hold generation `generation`: dropped when the scope or
    /// the hold changed since (the read of the new generation answers). While held a balance becomes the held read,
    /// and any other answer clears it, so no older figure comes back.
    private func publish(_ newState: IdentityShieldedState, epoch: UInt64, generation: Int) {
        guard scopeEpoch == epoch, generation == holdGeneration else { return }
        keptPasses = 0
        switch newState {
        case .available(let credits) where isHeld:
            heldRead = credits
            showHeld()
        case .syncing where isHeld:
            // Not read yet: the held figure is dropped, and the account stays held with no amount. A failed read
            // still says Unknown (AC-02).
            heldRead = nil
            state = .held(expected: nil)
        case .unresolved, .noIdentity, .syncing, .unknown, .held:
            heldRead = nil
            state = newState
        case .available:
            state = newState
        }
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
