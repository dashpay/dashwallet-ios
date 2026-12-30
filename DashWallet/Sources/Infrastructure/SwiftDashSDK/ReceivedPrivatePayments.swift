//
//  ReceivedPrivatePayments.swift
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

/// The private payments the active identity received in its own shielded
/// account, as the SDK last listed them. Lives in memory only. It says whom
/// the wallet gave the paid address to, never who paid.
///
/// The list is not a balance: until the account is proved it holds only the
/// payments to a known contact's address. `IdentityShieldedAccountStore` has the balance.
@MainActor
final class ReceivedPrivatePayments: ObservableObject {
    /// nil until the list was read, and after a read failed.
    @Published private(set) var received: ReceivedShieldedPayments?
    /// Whether the last read failed. False while the first one is awaited.
    @Published private(set) var isReadFailed = false

    private static let logger = AppLogger(category: "swift-sdk-migration.identity-shielded")

    private let sdk: IdentityShieldedReading
    private let read: IdentityShieldedRead<ReceivedShieldedPayments>
    private var scope: IdentityShieldedScope?

    init(sdk: IdentityShieldedReading, busyRetryDelay: Duration = .seconds(1)) {
        self.sdk = sdk
        read = IdentityShieldedRead(retryDelay: busyRetryDelay)
    }

    func setScope(_ newScope: IdentityShieldedScope?) {
        guard newScope != scope else { return }
        scope = newScope
        read.cancel()
        received = nil
        isReadFailed = false
        refresh()
    }

    func refresh() {
        guard let scope else { return }
        read.request({ [sdk] in try await sdk.received(scope) }, publish: { [weak self] answer in
            guard let self else { return }
            switch answer {
            case .success(let received):
                // Every sync reads the list; most find nothing new.
                if received != self.received { self.received = received }
                if self.isReadFailed { self.isReadFailed = false }
            case .failure(let error):
                Self.logger.error("received payments not read: \(AppLogMessage.errorSummary(error), privacy: .public)")
                self.received = nil
                self.isReadFailed = true
            }
        })
    }
}

extension ReceivedShieldedPayments {
    /// The payments these notes hold, by the notes' commitments.
    func payments(withNotes commitments: Set<Data>) -> [ReceivedShieldedPayment] {
        payments.filter { commitments.contains($0.noteCommitment) }
    }

    /// The payments to an address the identity gave this contact.
    func payments(ofContact contactId: Data) -> [ReceivedShieldedPayment] {
        payments.filter { $0.paidTo == .ofContact(contactId) }
    }
}
