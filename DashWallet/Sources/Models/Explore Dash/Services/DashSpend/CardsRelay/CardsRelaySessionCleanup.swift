//
//  CardsRelaySessionCleanup.swift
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

import Combine
import Foundation
import UIKit

/// Removes CardsRelay sessions that belong to a removed wallet and retries the removals that failed.
/// Built on the same client and store as the repository, so the client's in-memory state drops the session too.
final class CardsRelaySessionCleanup {
    /// Posted on the main thread after every change this cleanup makes to the stored sessions, and after a call to
    /// CardsRelay found a session ended, so a published signed-in state is read again from the store.
    static let sessionsDidChange = Notification.Name("CardsRelaySessionCleanupSessionsDidChange")

    private let api: CardsRelayAPI
    private let store: KeychainCardsRelaySessionStore

    init(api: CardsRelayAPI, store: KeychainCardsRelaySessionStore) {
        self.api = api
        self.store = store
    }

    /// Run once per launch: deletes the items an earlier install left and the ones whose removal failed before.
    func sweepAtLaunch() async {
        await store.sweep()
        await didChangeSessions()
    }

    /// Signs the wallet out of CardsRelay on every network. A failure is logged by the client and retired by the
    /// store, so the other networks still run and the next launch's sweep retries the item.
    func signOutEverywhere(walletId: Data) async {
        for network in WalletEnvironment.NetworkKind.allCases {
            try? await api.signOut(walletId: walletId, network: network)
        }
        await didChangeSessions()
    }

    @MainActor
    private func didChangeSessions() { Self.postSessionsDidChange() }

    @MainActor
    static func postSessionsDidChange() {
        NotificationCenter.default.post(name: sessionsDidChange, object: nil)
    }
}

/// The launch entry point `AppDelegate.m` calls: sweeps the stored sessions, starts the reconciler of saved orders, and
/// brings the states of shielded payments up to date before CardsRelay is asked about those still possibly paid.
/// The sweep runs on its own task, off the launch path, and only once
/// the device's protected data can be read: launched while the device is locked (in the background, before the first
/// unlock after a reboot included), UserDefaults may read as empty and the Keychain is locked, so it waits (ADR-0098).
@objc(DWCardsRelayLaunch)
final class DWCardsRelayLaunch: NSObject {
    @MainActor @objc
    static func sweepAtLaunch() {
        whenProtectedDataIsAvailable({ UIApplication.shared.isProtectedDataAvailable }, center: .default) {
            Task { @MainActor in
                await DashSpendRepositoryFactory.shared.cardsRelaySessionCleanup.sweepAtLaunch()
            }
            DashSpendRepositoryFactory.shared.cardsRelayOrderReconciler
                .start(on: DashSpendRepositoryFactory.cardsRelayOrderTriggers)
            follow(DashSpendRepositoryFactory.shared.cardsRelayShieldedPayments,
                   on: CardsRelayShieldedPayments.changes(),
                   thenAsk: DashSpendRepositoryFactory.shared.cardsRelayLaunchCheck)
        }
    }

    /// Keeps the states of shielded payments up to date from now on, and asks CardsRelay once they are.
    @MainActor
    static func follow(_ payments: CardsRelayShieldedPayments, on changes: AnyPublisher<Void, Never>,
                       thenAsk check: CardsRelayLaunchCheck) {
        payments.start(on: changes)
        Task { @MainActor in await check.run { await payments.broughtUpToDate() } }
    }

    /// Runs `action` once: now when protected data is available, else at the first of
    /// `protectedDataDidBecomeAvailableNotification` and `didBecomeActiveNotification` that finds it available. The
    /// activation is the fallback for a process that was suspended when the device was unlocked.
    @MainActor
    static func whenProtectedDataIsAvailable(_ isAvailable: @escaping @MainActor () -> Bool, center: NotificationCenter,
                                             _ action: @escaping @MainActor () -> Void) {
        guard !isAvailable() else { return action() }
        let token = ObserverToken()
        let names = [UIApplication.protectedDataDidBecomeAvailableNotification, UIApplication.didBecomeActiveNotification]
        token.observers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    guard !token.observers.isEmpty, isAvailable() else { return }
                    token.observers.forEach(center.removeObserver)
                    token.observers = []
                    action()
                }
            }
        }
    }

    /// Holds the one-shot observers so their own blocks can remove them.
    private final class ObserverToken: @unchecked Sendable {
        var observers: [NSObjectProtocol] = []
    }
}
