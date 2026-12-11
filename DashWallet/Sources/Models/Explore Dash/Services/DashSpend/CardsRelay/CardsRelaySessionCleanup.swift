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

import Foundation

/// Removes CardsRelay sessions that belong to a removed wallet and retries the removals that failed.
/// Built on the same client and store as the repository, so the client's in-memory state drops the session too.
final class CardsRelaySessionCleanup {
    /// Posted on the main thread after every change this cleanup makes to the stored sessions, so a published
    /// signed-in state is read again from the store.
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
    private func didChangeSessions() {
        NotificationCenter.default.post(name: Self.sessionsDidChange, object: nil)
    }
}

/// The launch entry point `AppDelegate.m` calls. The sweep runs on its own task, off the launch path.
@objc(DWCardsRelayLaunch)
final class DWCardsRelayLaunch: NSObject {
    @objc
    static func sweepAtLaunch() {
        Task { @MainActor in
            await DashSpendRepositoryFactory.shared.cardsRelaySessionCleanup.sweepAtLaunch()
        }
    }
}
