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

import Foundation
import SwiftDashSDK

/// The private (Shielded) address a contact is paid at, as the wallet holds it.
enum ContactPrivateAddress: Equatable {
    /// The 43 bytes of the address the contact's latest request gave.
    case address(Data)
    /// The contact gave none, or the identity has no request from them.
    case none
    /// The wallet could not be asked: no identity is loaded, or the read failed.
    case notKnown
}

/// Reads the address a contact asked to be paid at privately, from the wallet's own state and without the network.
/// Whether that state is current is `SwiftDashSDKContactsService.keyExchangeRead`'s to say.
@MainActor
protocol ContactRequestAddressReading {
    func privateAddress(of contactId: Data) -> ContactPrivateAddress
}

/// The contacts of the active identity in the active wallet.
struct LiveContactRequestAddressReader: ContactRequestAddressReading {
    nonisolated init() {}

    func privateAddress(of contactId: Data) -> ContactPrivateAddress {
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let ownerId = DWCurrentUserIdentityInfo.shared.identityId else { return .notKnown }
        do {
            let identity = try wallet.managedIdentity(identityId: ownerId)
            return try Self.latestAddress(of: contactId, in: identity).map { .address($0) } ?? .none
        } catch {
            DWLogger.log("External send: a contact's private address could not be read (\(type(of: error)))")
            return .notKnown
        }
    }

    /// Callable off the main actor: the SDK's reads wait for its locks.
    nonisolated static func latestAddress(of contactId: Data, in identity: ManagedIdentity) throws -> Data? {
        let privateContact = try identity.privateContact(contactId: contactId)
        return try latestAddress(
            receivedPrivately: privateContact?.receivedPrivately == true,
            ofPrivateRequest: privateContact?.shieldedAddress,
            ofPublicRequest: { try identity.getEstablishedContact(contactId: contactId)?.getShieldedAddress() })
    }

    /// The wallet keeps the address of a request that came privately apart from the one of a public request, and says
    /// which request is the latest. A private request without an address gives none: the public one's is older.
    nonisolated static func latestAddress(
        receivedPrivately: Bool, ofPrivateRequest: Data?, ofPublicRequest: () throws -> Data?
    ) rethrows -> Data? {
        receivedPrivately ? ofPrivateRequest : try ofPublicRequest()
    }
}
