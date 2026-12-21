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
        case .core: return String(localized: "Core", comment: "External send")
        case .shielded: return String(localized: "Shielded", comment: "External send")
        case .platform: return String(localized: "Platform", comment: "External send")
        case .identity: return String(localized: "Identity", comment: "External send")
        case .identityShielded: return String(localized: "Identity Shielded", comment: "External send")
        }
    }
}
