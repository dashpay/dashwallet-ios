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

/// One case per payable source and destination pair; the case names the call the executor makes.
/// There is no Identity to Shielded case: that pair stays unavailable (ADR-0041).
enum SendRoute: Equatable {
    case coreToCore
    case coreToShielded
    /// Core asset lock, then the Platform step: a top-up of the Current identity, or of someone else's identity
    /// through a lock that records it (platform#5931).
    case coreToIdentity
    /// Core asset lock paying someone else's Platform address; the lock records its recipients (platform#5930).
    case coreToPlatform
    case shieldedToCore
    case shieldedToShielded
    /// A Shielded payment to the private address a DashPay contact gave (`Destination.Kind.dashPayContact`).
    case shieldedToContact
    case shieldedToPlatform
    case shieldedToIdentity
    case platformToCore
    case platformToShielded
    case platformToPlatform
    case platformToIdentity
    case identityToCore
    case identityToPlatform
    case identityToIdentity
}

extension SendRoute {
    /// The source the route spends from.
    var source: SendSource {
        switch self {
        case .coreToCore, .coreToShielded, .coreToIdentity, .coreToPlatform: return .core
        case .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform, .shieldedToIdentity:
            return .shielded
        case .platformToCore, .platformToShielded, .platformToPlatform, .platformToIdentity: return .platform
        case .identityToCore, .identityToPlatform, .identityToIdentity: return .identity
        }
    }

    /// How Confirm marks the fee prepared at Continue, and the total with it.
    /// - Exact, the fee the send pays (ADR-0043): Core → Core (which also carries BIP70 payment requests) is built and
    ///   signed at Continue, and a Shielded source runs the SDK plan made there.
    /// - A limit (ADR-0125): a send from Platform addresses to Core, Platform or Shielded is refused before it is
    ///   signed when it would keep more for its fee than Confirm showed. Identity → Platform shows the reserve the app
    ///   keeps for the fee, which nothing holds the transfer to (`IdentityWithdrawViewModel.feeReserveCredits`).
    /// - An estimate: every other route, which has neither a price nor a limit from the SDK.
    var feePrecision: TransferCost.Precision {
        switch self {
        case .coreToCore, .shieldedToCore, .shieldedToShielded, .shieldedToContact, .shieldedToPlatform,
             .shieldedToIdentity:
            return .exact
        case .platformToCore, .platformToShielded, .platformToPlatform, .identityToPlatform:
            return .limit
        case .coreToShielded, .coreToIdentity, .coreToPlatform, .platformToIdentity, .identityToCore,
             .identityToIdentity:
            return .estimate
        }
    }
}
