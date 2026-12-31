//
//  Created by Roman Chornyi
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
import Foundation

/// The state a username payment is prepared, reviewed and re-checked in (ADR-0132): as `IdentityShieldedScope`,
/// but the payer may have no identity. A payment is re-checked with `stillHolds(in:)`: a won vote or a name
/// registered on the same identity changes `hasUsername`, so a payment reviewed before it starts again.
struct PayerScope: Equatable {
    let walletId: Data
    let network: String
    let managerInstance: ObjectIdentifier
    /// The active identity; nil when the wallet has none.
    let identityId: Data?
    /// Whether that identity has a registered username: a name still in a network vote is not one. nil while the
    /// identity's names are not read.
    let hasUsername: Bool?

    /// nil without the inputs (no bound wallet, manager or running network): then nothing can be paid.
    static func resolve(inputs: PlatformAddressSyncCoordinator.IdentityShieldedScopeInputs?,
                        snapshotIdentityId: Data?, usernames: [String],
                        namesAreLoaded: Bool) -> PayerScope? {
        guard let inputs else { return nil }
        let identity = IdentityShieldedScopeResolver.scope(
            walletId: inputs.walletId, network: inputs.network, candidates: inputs.candidates,
            managerInstance: inputs.managerInstance)
        #if DASHPAY
        let hasUsername: Bool?
        if let identity {
            let registered = PlatformAddressSyncCoordinator.AutoPublishDependencies.hasRegisteredUsername(
                scope: identity, snapshotIdentityId: snapshotIdentityId, usernames: usernames)
            // A snapshot of another identity, or one still reading its names, says nothing about this one's.
            let isRead = snapshotIdentityId == identity.identityId && namesAreLoaded
            hasUsername = registered ? true : (isRead ? false : nil)
        } else {
            hasUsername = false
        }
        #else
        // Identities and usernames are a DashPay feature.
        let hasUsername: Bool? = false
        #endif
        return PayerScope(walletId: inputs.walletId, network: inputs.network,
                          managerInstance: inputs.managerInstance, identityId: identity?.identityId,
                          hasUsername: hasUsername)
    }

    /// Whether a payment reviewed in this state may still be sent in `live`: the same wallet, network, manager and
    /// identity, and no change of the username. One not read at either end is no change (AC-14).
    func stillHolds(in live: PayerScope?) -> Bool {
        guard let live else { return false }
        let usernameChanged = hasUsername != nil && live.hasUsername != nil && hasUsername != live.hasUsername
        return walletId == live.walletId && network == live.network && managerInstance == live.managerInstance
            && identityId == live.identityId && !usernameChanged
    }

    #if DASHPAY
    /// `PayerUsername` of the payer now.
    @MainActor
    static func payerUsername() -> PayerUsername {
        let info = DWCurrentUserIdentityInfo.shared
        let contextReady = info.isCurrentNetworkContextReady
        let snapshot = info.refreshedSnapshot()
        return .of(contextReady: contextReady, isLoading: snapshot.isLoading,
                   namesAreLoaded: snapshot.namesAreLoaded, hasIdentity: snapshot.hasIdentity,
                   ownsUsername: snapshot.ownsUsername)
    }

    /// A names read that failed is not repeated on its own: ask for it again while the answer is missing.
    @MainActor
    static func readUsernamesIfUnknown() {
        if payerUsername() == .unknown { _ = DWCurrentUserIdentityInfo.shared.syncFromNetwork() }
    }
    #endif

    /// The payer's scope now.
    @MainActor
    static func current() -> PayerScope? {
        let inputs = PlatformAddressSyncCoordinator.shared.currentIdentityShieldedScopeInputs()
        #if DASHPAY
        let snapshot = DWCurrentUserIdentityInfo.shared.refreshedSnapshot()
        return resolve(inputs: inputs, snapshotIdentityId: snapshot.identityId, usernames: snapshot.usernames,
                       namesAreLoaded: snapshot.namesAreLoaded)
        #else
        return resolve(inputs: inputs, snapshotIdentityId: nil, usernames: [], namesAreLoaded: false)
        #endif
    }
}

/// What the app knows about the payer's username, for the screens that decide from it.
enum PayerUsername: Equatable {
    /// The host, the identity or its names are not read yet, or the read failed.
    case unknown
    /// No identity, or an identity that owns no username, one in a vote included.
    case none
    case registered

    /// Core pays a username only for a payer known to have one (pay-any-username AC-07).
    var offersCore: Bool {
        switch self {
        case .registered: return true
        case .unknown, .none: return false
        }
    }

    /// The contact list is kept until it is known there is no username (AC-02, AC-06).
    var listsContacts: Bool {
        switch self {
        case .unknown, .registered: return true
        case .none: return false
        }
    }

    static func of(contextReady: Bool, isLoading: Bool, namesAreLoaded: Bool, hasIdentity: Bool,
                   ownsUsername: Bool) -> PayerUsername {
        guard contextReady, !isLoading else { return .unknown }
        if ownsUsername { return .registered }
        return hasIdentity && !namesAreLoaded ? .unknown : .none
    }
}
