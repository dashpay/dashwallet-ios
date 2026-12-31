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
import SwiftDashSDK

/// A note Confirm lists for a source and destination pair.
enum ConfirmWarning: Equatable, Hashable {
    /// Shielded to a non-Shielded destination makes the amount and the destination public.
    case shieldedMadePublic
    /// Shielded to Core is not instant: it takes the place of "Processing time" on that pair.
    case shieldedNotInstant
    /// "Double-check the address": the default note of the current Send.
    case wrongAddressReminder
    /// "Processing time": Platform to Core.
    case processingTime
    /// Core to Shielded for the whole Core balance.
    case emptyingCoreBalance
    /// A contact payment: the contact won't see who sent it (pay-contact-shielded AC-04).
    case contactWontSeePayer
    /// A contact payment whose recipient differs from the one on file for the contact (AC-12): a caution that
    /// keeps Confirm off until the payer acknowledges it on this screen.
    case contactAddressChanged
    /// The username now belongs to another person than the one this source last paid,
    /// or tried to pay (pay-any-username AC-13).
    case contactNewOwner
    /// An earlier payment from this source to the recipient may have gone, and the wallet cannot tell (AC-13).
    case contactMayHaveBeenPaid

    /// The caution for how the recipient a username pays now (`payee`, its identity) compares with the one on file
    /// for the paying source; nil for none (pay-any-username AC-13).
    static func recipientCaution(for change: ShieldedTipRecipientChange, payee: Data) -> ConfirmWarning? {
        switch change {
        case .new, .unchanged: return nil
        case .changed(let previous):
            return previous.identityId == payee ? .contactAddressChanged : .contactNewOwner
        case .maybePaid: return .contactMayHaveBeenPaid
        }
    }
}

/// The wording of the warnings the current Send already shows (AC-18), shared by its confirm sheet and Confirm.
enum SendWarningText {
    static var coreDrainTitle: String {
        String(localized: "Sends all eligible Core funds", comment: "Send confirm sheet: Core drain")
    }

    static var coreDrainBody: String {
        // swiftlint:disable line_length
        String(
            localized: "All eligible funds in your Core balance will be sent to this address when you confirm. Nothing is kept as change. The amount and fees are estimates. CoinJoin funds are excluded. Dash sent to a wrong address can't be recovered.",
            comment: "Send confirm sheet: Core drain")
        // swiftlint:enable line_length
    }

    static var processingTimeTitle: String { String(localized: "Processing time", comment: "") }

    static var doubleCheckTitle: String {
        String(localized: "Double-check the address", comment: "Send › Confirm sheet: title of the warning that reminds the user to check the address before paying. Verb.")
    }

    static var doubleCheckBody: String {
        // swiftlint:disable line_length
        String(
            localized: "Dash sent to a wrong address can't be recovered. Make sure the address is exactly the one you intend to pay.",
            comment: "Send › Confirm sheet: message under 'Double-check the address': a payment to a wrong address cannot be recovered.")
        // swiftlint:enable line_length
    }

    static var shieldedWithdrawalBody: String {
        // swiftlint:disable line_length
        String(
            localized: "The Dash arrives at the recipient's address after the network processes the withdrawal — this can take up to 10 minutes.",
            comment: "Send › Confirm sheet: note on a withdrawal from Platform to Core: the Dash arrives after the network processes it, which can take up to 10 minutes.")
        // swiftlint:enable line_length
    }

    static var platformWithdrawalBody: String {
        String(
            localized: "The Dash arrives at the recipient's address once the network processes the withdrawal.",
            comment: "Send › Confirm sheet: note on a withdrawal from Platform to Core: the Dash arrives once the network processes it.")
    }
}
