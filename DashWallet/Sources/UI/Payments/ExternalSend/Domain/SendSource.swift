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

/// Where an external send takes its funds from.
enum SendSource: CaseIterable {
    case core
    case shielded
    case platform
    case identity
    /// The active identity's own Shielded account. Offered only for a contact payment
    /// (`SendPairPolicy.offers(_:for:)`).
    case identityShielded
}

extension SendSource {
    /// The source's name on Select source and Send.
    var title: String {
        switch self {
        case .core: return String(localized: "Core", comment: "Send › Select source and Enter amount: name of the balance on the main Dash chain (Dash Core). Keep it short.")
        case .shielded: return String(localized: "Shielded", comment: "Send › Select source and Enter amount: name of the private Shielded balance. Adjective used as a name; keep it short.")
        case .platform: return String(localized: "Platform", comment: "Send › Select source and Enter amount: name of the balance on Dash Platform, a proper name. Keep it short.")
        case .identity: return String(localized: "Identity", comment: "Send › Select source and Enter amount: name of the balance of the user's identity, an account on Dash Platform. Keep it short.")
        case .identityShielded: return String(localized: "Identity Shielded", comment: "Send › Select source and Enter amount: name of the shielded balance of the user's identity. Keep it short.")
        }
    }
}
