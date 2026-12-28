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

#if DASHPAY

import Foundation
import SwiftDashSDK

/// A fresh read of a contact's profile, made when a screen that shows the contact before paying opens (MO-1237 AC-3).
@MainActor
protocol ContactProfileRefreshing {
    /// Reads the contact's profile from Platform once. The contact list shows what it read once it lands; until
    /// then, and when the read fails, the list keeps the cached profile.
    func refresh(contactIdentityId: Data) async
}

/// The SDK's read of an identity's DashPay profile on Platform.
@MainActor
protocol ContactProfileFetching {
    /// nil when the identity publishes no profile.
    func fetchProfile(identityId: Data) async throws -> DashPayProfile?
}

/// The one place a contact's profile is read fresh on opening, and the one place the contact list takes it from
/// (MO-1237 AC-3). A read is kept only for the wallet, network and identity it was made under, and only until the
/// cached profile is at least as recent: a cached profile the SDK checked at or after the read started replaces it.
/// A read that lands after a switch or a wipe is dropped; a failed read changes nothing.
///
/// `shared` because the reads it keeps are one fact read by every consumer of the contact list
/// (`SwiftDashSDKContactsService`, itself shared); the screens reach it through `ContactProfileRefreshing`.
@MainActor
final class ContactProfileRefresher: ContactProfileRefreshing {
    static let shared = ContactProfileRefresher()

    /// The public profile fields a fresh read shows in place of the cached ones.
    struct Profile: Equatable {
        let displayName: String?
        let avatarURL: String?
        let publicMessage: String?
    }

    private struct Read {
        let startedAtMs: UInt64
        let profile: Profile
    }

    private let fetching: ContactProfileFetching
    private let scope: @MainActor () -> IdentityShieldedScope?
    private let now: () -> Date
    private let changed: @MainActor () -> Void
    /// The reads kept, all of `readsScope`.
    private var reads: [Data: Read] = [:]
    private var readsScope: IdentityShieldedScope?

    nonisolated init(
        fetching: ContactProfileFetching = LiveContactProfileFetching(),
        scope: @escaping @MainActor () -> IdentityShieldedScope? = {
            PlatformAddressSyncCoordinator.shared.identityShielded.scope
        },
        now: @escaping () -> Date = Date.init,
        changed: @escaping @MainActor () -> Void = { SwiftDashSDKContactsService.shared.refresh() }
    ) {
        self.fetching = fetching
        self.scope = scope
        self.now = now
        self.changed = changed
    }

    func refresh(contactIdentityId: Data) async {
        guard let started = scope() else {
            DWLogger.log("Contact profile refresh: skipped, no active identity")
            return
        }
        let startedAtMs = Self.milliseconds(now())
        let profile: DashPayProfile?
        do {
            profile = try await fetching.fetchProfile(identityId: contactIdentityId)
        } catch {
            DWLogger.log("Contact profile refresh: not answered, \(AppLogMessage.errorSummary(error))")
            return
        }
        guard scope() == started else {
            DWLogger.log("Contact profile refresh: dropped, the wallet, network or identity changed")
            return
        }
        if readsScope != started {
            reads = [:]
            readsScope = started
        }
        if let kept = reads[contactIdentityId], kept.startedAtMs > startedAtMs {
            DWLogger.log("Contact profile refresh: dropped, a later read is kept")
            return
        }
        reads[contactIdentityId] = Read(
            startedAtMs: startedAtMs,
            profile: Profile(displayName: profile?.displayName, avatarURL: profile?.avatarUrl,
                             publicMessage: profile?.publicMessage))
        DWLogger.log("Contact profile refresh: read, \(profile == nil ? "no profile" : "a profile")")
        changed()
    }

    /// `contact` as the contact list shows it: with the kept read's profile when one is kept for `ownerIdentityId`'s
    /// scope and the cached profile (checked at `cachedCheckedAtMs`, nil without one) is older than the read. The
    /// reads of a scope that is no longer the current one are dropped.
    func shown(_ contact: ContactItem, ownerIdentityId: Data, cachedCheckedAtMs: UInt64?) -> ContactItem {
        guard let read = reads[contact.contactIdentityId] else { return contact }
        guard let current = scope(), current == readsScope else {
            reads = [:]
            readsScope = nil
            return contact
        }
        guard current.identityId == ownerIdentityId else { return contact }
        if let cachedCheckedAtMs, cachedCheckedAtMs >= read.startedAtMs {
            reads[contact.contactIdentityId] = nil
            return contact
        }
        return contact.withProfile(read.profile)
    }

    private static func milliseconds(_ date: Date) -> UInt64 {
        UInt64(max(0, date.timeIntervalSince1970 * 1000))
    }
}

/// The host's manager: the SDK's proved read of the profile, which writes nothing to the wallets' caches.
@MainActor
struct LiveContactProfileFetching: ContactProfileFetching {
    enum Unavailable: Error {
        case noManager
    }

    // Not the synthesized one: a default argument outside the main actor creates it.
    // swiftlint:disable:next unneeded_synthesized_initializer
    nonisolated init() {}

    func fetchProfile(identityId: Data) async throws -> DashPayProfile? {
        guard let manager = SwiftDashSDKHost.shared.manager else { throw Unavailable.noManager }
        return try await manager.fetchDashPayProfile(identityId: identityId)
    }
}

extension ContactItem {
    /// The contact with `profile`'s fields in place of the cached profile's; everything else, the shielded address
    /// History names payments by included, stays as cached.
    func withProfile(_ profile: ContactProfileRefresher.Profile) -> ContactItem {
        var item = ContactItem(
            contactIdentityId: contactIdentityId, relationship: relationship, username: username,
            profileDisplayName: profile.displayName, alias: alias, note: note, isHidden: isHidden,
            paymentChannelBroken: paymentChannelBroken, avatarURL: profile.avatarURL,
            publicMessage: profile.publicMessage, shieldedAddress: nil, createdAt: createdAt,
            incomingCreatedAt: incomingCreatedAt, outgoingCreatedAt: outgoingCreatedAt)
        item.shieldedAddress = shieldedAddress
        return item
    }
}

#endif
