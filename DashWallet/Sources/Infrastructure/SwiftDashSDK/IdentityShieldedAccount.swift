//
//  IdentityShieldedAccount.swift
//  DashWallet
//
//  Copyright © 2026 Dash Core Group. All rights reserved.
//
//  Licensed under the MIT License (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//  https://opensource.org/licenses/MIT
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.
//

import Combine
import Foundation
import SwiftDashSDK

/// The private balance of the user's identity, as screens name it.
enum IdentityShieldedBalance {
    static var name: String {
        String(localized: "Identity Shielded",
            comment: "More › card title, and the source label of a Home history row: the private balance of the user's identity, separate from the wallet's Shielded balance. A balance name, noun.")
    }
}

/// The identity whose own shielded account is read, and the SDK manager that
/// answers for it. An answer for another scope is dropped.
struct IdentityShieldedScope: Equatable {
    let walletId: Data
    let identityId: Data
    let network: String
    let manager: ObjectIdentifier
}

/// Whose private balance there is to show, as far as the wallet knows.
enum IdentityShieldedOwner: Equatable {
    /// No wallet is running, or its identity is not known yet.
    case undecided
    /// The wallet has no identity.
    case noIdentity
    case identity(IdentityShieldedScope)
}

enum IdentityShieldedState: Equatable {
    /// The balance was not asked for yet, or it is not known whether there is an identity to ask for.
    case unresolved
    case noIdentity
    /// The preparation or the read failed: the balance is not known, which is not zero.
    case unknown
    /// The SDK holds the account and has not scanned it yet.
    case syncing
    case available(credits: UInt64)

    var credits: UInt64? {
        guard case .available(let credits) = self else { return nil }
        return credits
    }
}

/// What the wallet asks the SDK about an identity's own shielded account.
@MainActor
protocol IdentityShieldedReading: AnyObject {
    /// Proves with the seed that the account is the identity's, for this process. Pays nothing and sends nothing.
    func prepare(_ scope: IdentityShieldedScope) async throws
    func balance(_ scope: IdentityShieldedScope) async throws -> ShieldedIdentityBalance
    func received(_ scope: IdentityShieldedScope) async throws -> ReceivedShieldedPayments
}

@MainActor
final class LiveIdentityShieldedReader: IdentityShieldedReading {
    private let manager: @MainActor () -> PlatformWalletManager?
    private let resolver: MnemonicResolver

    init(manager: @escaping @MainActor () -> PlatformWalletManager?, resolver: MnemonicResolver) {
        self.manager = manager
        self.resolver = resolver
    }

    func prepare(_ scope: IdentityShieldedScope) async throws {
        _ = try await manager(for: scope).prepareShieldedIdentityAddress(
            walletId: scope.walletId, identityId: scope.identityId, resolver: resolver)
    }

    func balance(_ scope: IdentityShieldedScope) async throws -> ShieldedIdentityBalance {
        try await manager(for: scope).shieldedIdentityBalance(walletId: scope.walletId, identityId: scope.identityId)
    }

    func received(_ scope: IdentityShieldedScope) async throws -> ReceivedShieldedPayments {
        try await manager(for: scope).receivedShieldedPayments(walletId: scope.walletId, identityId: scope.identityId)
    }

    /// The running manager, while it is still the one the scope was set for.
    private func manager(for scope: IdentityShieldedScope) throws -> PlatformWalletManager {
        guard let manager = manager(), ObjectIdentifier(manager) == scope.manager else { throw CancellationError() }
        return manager
    }
}

/// One local read of the SDK that is asked for at every sync. One runs at a
/// time: a request made while it runs starts it again, and the answer that was
/// on its way is not published. A busy SDK is asked again after `retryDelay`,
/// at most `busyRetryLimit` times; then the last answer stays until the next request.
@MainActor
final class IdentityShieldedRead<Value> {
    static var busyRetryLimit: Int { 3 }

    private let retryDelay: Duration
    private var task: Task<Void, Never>?
    private var isRequestedAgain = false

    init(retryDelay: Duration) {
        self.retryDelay = retryDelay
    }

    func request(
        _ load: @escaping @MainActor () async throws -> Value,
        publish: @escaping @MainActor (Result<Value, Error>) -> Void
    ) {
        guard task == nil else {
            isRequestedAgain = true
            return
        }
        task = Task { [weak self] in
            await self?.run(load, publish: publish)
        }
    }

    /// Ends the read under way; its answer is not published.
    func cancel() {
        task?.cancel()
        task = nil
        isRequestedAgain = false
    }

    private func run(
        _ load: @MainActor () async throws -> Value,
        publish: @MainActor (Result<Value, Error>) -> Void
    ) async {
        repeat {
            isRequestedAgain = false
            let answer = await answer(of: load)
            // A cancelled run owns nothing any more: another one may have started.
            guard !Task.isCancelled else { return }
            if let answer, !isRequestedAgain { publish(answer) }
        } while isRequestedAgain
        task = nil
    }

    /// nil when the SDK stayed busy, or gave the read up.
    private func answer(of load: @MainActor () async throws -> Value) async -> Result<Value, Error>? {
        var busyRetries = 0
        while true {
            do {
                return .success(try await load())
            } catch PlatformWalletError.shieldedBalanceBusy {
                guard busyRetries < Self.busyRetryLimit else { return nil }
                busyRetries += 1
                do { try await Task.sleep(for: retryDelay) } catch { return nil }
            } catch is CancellationError {
                return nil
            } catch {
                return .failure(error)
            }
        }
    }
}

/// The private balance of the active identity: what its own shielded account
/// holds, apart from the wallet's Shielded balance. Lives in memory only, for
/// the running wallet. Private payments from contacts arrive in this account.
///
/// Owned by `PlatformAddressSyncCoordinator`, which says whose balance to read
/// and when something may have changed.
@MainActor
final class IdentityShieldedAccountStore: ObservableObject {
    @Published private(set) var state: IdentityShieldedState = .unresolved
    /// Credits that payments in progress hold in this account. Not in `state`, and in no total.
    @Published private(set) var heldCredits: UInt64 = 0
    /// Whether the seed proved in this process that the account is the identity's.
    @Published private(set) var isProved = false
    /// Set while the wallet has an identity.
    @Published private(set) var scope: IdentityShieldedScope?
    /// The SDK account of the identity, known from the first answer on.
    private(set) var account: UInt32?

    private static let logger = AppLogger(category: "swift-sdk-migration.identity-shielded")

    private let sdk: IdentityShieldedReading
    private let read: IdentityShieldedRead<ShieldedIdentityBalance>
    private var owner: IdentityShieldedOwner = .undecided
    private var preparation: Task<Void, Never>?
    private var latestUpdate: ShieldedBalanceUpdate?

    init(sdk: IdentityShieldedReading, busyRetryDelay: Duration = .seconds(1)) {
        self.sdk = sdk
        read = IdentityShieldedRead(retryDelay: busyRetryDelay)
    }

    /// A new identity is prepared at once. The same owner again changes nothing.
    func setOwner(_ newOwner: IdentityShieldedOwner) {
        guard newOwner != owner else { return }
        owner = newOwner
        preparation?.cancel()
        preparation = nil
        read.cancel()
        latestUpdate = nil
        account = nil
        isProved = false
        heldCredits = 0
        switch newOwner {
        case .undecided:
            scope = nil
            state = .unresolved
        case .noIdentity:
            scope = nil
            state = .noIdentity
        case .identity(let newScope):
            scope = newScope
            state = .unresolved
            prepare(newScope)
        }
    }

    /// Reads the balance again, or prepares the account first when that has not succeeded yet.
    func refresh() {
        guard let scope else { return }
        guard isProved else {
            prepare(scope)
            return
        }
        read.request({ [sdk] in try await sdk.balance(scope) }, publish: { [weak self] in self?.publish($0) })
    }

    /// The SDK's latest reading of the wallet's accounts, pushed when a payment takes notes or gives them back.
    func accept(_ update: ShieldedBalanceUpdate) {
        guard let scope, update.walletId == scope.walletId else { return }
        latestUpdate = update
        guard isProved, let account else { return }
        heldCredits = update.accountReservedCredits(account)
        if let credits = update.accountBalance(account) { state = .available(credits: credits) }
    }

    private func prepare(_ scope: IdentityShieldedScope) {
        guard preparation == nil else { return }
        preparation = Task { [weak self, sdk] in
            let started = ContinuousClock.now
            var failure: Error?
            do {
                try await sdk.prepare(scope)
            } catch {
                failure = error
            }
            // A cancelled preparation is another scope's: `setOwner` has replaced it.
            guard let self, !Task.isCancelled else { return }
            self.preparation = nil
            let duration = (ContinuousClock.now - started).formatted(.units(allowed: [.milliseconds], width: .narrow))
            if let failure {
                Self.logger.error("identity account not prepared after \(duration, privacy: .public): \(AppLogMessage.errorSummary(failure), privacy: .public)")
                self.state = .unknown
                return
            }
            Self.logger.info("identity account prepared in \(duration, privacy: .public)")
            self.isProved = true
            self.refresh()
        }
    }

    private func publish(_ answer: Result<ShieldedIdentityBalance, Error>) {
        switch answer {
        case .success(.available(let account, let credits)):
            know(account)
            state = .available(credits: credits)
        case .success(.unavailable(let account)):
            know(account)
            state = .syncing
        case .success(.unverified):
            // The proof no longer stands (the identity left its slot). The next event prepares the account again.
            isProved = false
            account = nil
            heldCredits = 0
            state = .unknown
        case .failure(let error):
            Self.logger.error("identity balance not read: \(AppLogMessage.errorSummary(error), privacy: .public)")
            state = .unknown
        }
    }

    private func know(_ account: UInt32) {
        guard account != self.account else { return }
        self.account = account
        heldCredits = latestUpdate?.accountReservedCredits(account) ?? 0
    }
}
