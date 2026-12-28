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

/// A refresh of a contact's profile, asked for when a screen that shows the contact before paying opens (MO-1237
/// AC-3): the pay choice and the contact's profile.
@MainActor
protocol ContactProfileRefreshing {
    /// Asks the SDK to refresh the contact's profile now. The SDK's cache is the one holder of the profile: the contact
    /// list, and every screen following it, shows what the SDK stores once it lands. A failed request changes nothing.
    func refresh(contactIdentityId: Data) async
}

/// The SDK's DashPay pass, run now.
@MainActor
protocol DashPaySyncRequesting {
    /// The SDK's summary of the pass; `syncUnixSeconds` is 0 when no pass ran: one was already running, or the SDK is
    /// shutting down.
    func syncNow() async throws -> DashPaySyncSummary
}

/// The one place the screens ask for a contact's profile to be refreshed on opening (MO-1237 AC-3). It holds nothing:
/// the SDK's DashPay pass reads the contacts whose profile is due, with its own guard against a node that is behind,
/// and stores what changed, so the contact list updates in place.
///
/// TODO(platform#8019): the pass reads a contact only when its profile is due (a stream reported a change,
/// or its refresh window passed), so a change the stream did not report can show up to a window later. The SDK's
/// single-contact refresh, once it exists, reads `contactIdentityId` now; it replaces the pass here.
@MainActor
final class ContactProfileRefresher: ContactProfileRefreshing {
    private let syncing: DashPaySyncRequesting

    nonisolated init(syncing: DashPaySyncRequesting = LiveDashPaySync()) {
        self.syncing = syncing
    }

    /// The log's outcome of a pass: whether it ran, and how many wallets it synced and failed. The counts cover every
    /// wallet of the pass, not the opened contact.
    static func outcome(of summary: DashPaySyncSummary) -> String {
        guard summary.syncUnixSeconds != 0 else { return "no pass ran, one was running or the SDK was stopping" }
        return "DashPay pass ran, \(summary.success) wallets synced, \(summary.errors) failed"
    }

    func refresh(contactIdentityId: Data) async {
        do {
            DWLogger.log("Contact profile refresh: \(Self.outcome(of: try await syncing.syncNow()))")
        } catch {
            DWLogger.log("Contact profile refresh: not answered, \(AppLogMessage.errorSummary(error))")
        }
    }
}

/// The host's manager. A pass already running answers at once, and the running pass stores what it reads.
@MainActor
struct LiveDashPaySync: DashPaySyncRequesting {
    enum Unavailable: Error {
        case noManager
    }

    // Not the synthesized one: a default argument outside the main actor creates it.
    // swiftlint:disable:next unneeded_synthesized_initializer
    nonisolated init() {}

    func syncNow() async throws -> DashPaySyncSummary {
        guard let manager = SwiftDashSDKHost.shared.manager else { throw Unavailable.noManager }
        // The SDK answers a pass it did not run with its all-zero summary.
        return try await manager.dashPaySyncNow()
    }
}

#endif
