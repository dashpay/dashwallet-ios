//
//  Created by Claude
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

/// The one place that decides the sign, text and visibility of a gift card savings figure from
/// signed basis points (positive = discount, negative = premium over face value, 0 = none).
/// A premium is never shown as a saving. The colour is not decided here: the picker row and the
/// single-provider block draw every figure, discount or premium, in the primary text colour.
struct GiftCardSavingsFigure: Equatable {
    let basisPoints: Int

    init(basisPoints: Int) {
        self.basisPoints = basisPoints
    }

    var text: String? {
        if basisPoints > 0 {
            return PercentageFormatter.format(basisPoints: basisPoints, includeSign: true)
        } else if basisPoints < 0 {
            // Negated as a Double: the value comes from the explore database, and abs(Int.min) traps.
            return "+" + PercentageFormatter.format(percent: -Double(basisPoints) / 100.0)
        }
        return nil
    }

    var isVisible: Bool { text != nil }
}
