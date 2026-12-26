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

import SwiftUI

#if DASHPAY

/// The identity's credit balance, read against the cost of one Platform
/// operation.
///
/// Credits pay for state transitions — a profile update, a contact request —
/// and an identity that runs out can still receive payments but cannot write
/// anything. Android answers this with `CreditBalanceInfo`; the thresholds
/// here are its thresholds, so both wallets warn at the same point.
enum IdentityCreditBalance {
    private static let logger = AppLogger(category: "identity-credits")

    /// The most expensive single operation, from Android's measurements (July
    /// 2024): a contact request cost 80–90M credits, a profile update 10–100M.
    /// A balance below this cannot pay for one write at all.
    static let maxOperationCost: UInt64 = 100_000_000
    /// Ten operations' worth. Above it nothing is said; below it the user is
    /// told while they still have room to act.
    static let lowBalance: UInt64 = maxOperationCost * 10

    struct Info {
        let credits: UInt64

        /// Enough for one write.
        var isEnough: Bool { credits >= IdentityCreditBalance.maxOperationCost }
        /// Running out — warn, but let the write through.
        var isWarning: Bool { credits <= IdentityCreditBalance.lowBalance }
        /// Not enough for even one write.
        var isEmpty: Bool { !isEnough }
    }

    /// The live balance, or `nil` when it cannot be read — no identity yet, or
    /// the SDK host is not up. `nil` is not "zero": Android refuses the write
    /// and says so rather than guessing, and so does the caller here.
    @MainActor
    static func current() -> Info? {
        guard let wallet = SwiftDashSDKHost.shared.wallet,
              let identityId = DWCurrentUserIdentityInfo.shared.identityId else {
            return nil
        }

        do {
            let credits = try wallet.managedIdentity(identityId: identityId).getBalance()
            return Info(credits: credits)
        } catch {
            logger.error("💳 CREDITS :: balance read failed: \(error)")
            return nil
        }
    }
}

extension UIViewController {
    /// The credit gate Android runs on Save (`EditProfileActivity.saveButton`),
    /// as one call: returns whether the write may go ahead, having shown
    /// whatever the balance requires the user to answer first.
    ///
    /// - A balance that cannot be read stops the write with an error, because
    ///   an unknown balance is not a safe one to spend from.
    /// - Empty: the warning is the answer — "Maybe later" does not write.
    /// - Low: the user is warned and "Maybe later" writes anyway, since the
    ///   balance still covers this one operation.
    @MainActor
    func confirmAgainstIdentityCredits() async -> IdentityCreditGate {
        guard let balance = IdentityCreditBalance.current() else {
            _ = await showModalDialog(
                style: .warning,
                icon: .system("exclamationmark.triangle.fill"),
                heading: String(localized: "Platform credits error",
                    comment: "DashPay › Edit profile › Save, credits warning: title when the credit balance could not be read. Credits pay Dash Platform fees."),
                textBlock1: String(
                    localized: "Your credit balance could not be read. Check your connection and try again.",
                    comment: "DashPay › Edit profile › Save, credits warning: text of the error 'Platform credits error'."),
                positiveButtonText: String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."))
            return .stop
        }

        guard balance.isWarning || balance.isEmpty else { return .proceed }

        let buysCredits = await showModalDialog(
            style: .warning,
            icon: .system("exclamationmark.triangle.fill"),
            heading: balance.isEmpty
                ? String(localized: "Your credit balance has been fully depleted",
                    comment: "DashPay › Edit profile › Save, credits warning: title when no credits are left. Credits pay Dash Platform fees.")
                : String(localized: "Your credit balance is low",
                    comment: "DashPay › Edit profile › Save, credits warning: title when few credits are left. Credits pay Dash Platform fees."),
            textBlock1: balance.isEmpty
                ? String(
                    localized: "You can continue to use DashPay for payments but you cannot update your profile or add more contacts until you top up your credit balance",
                    comment: "DashPay › Edit profile › Save, credits warning: text when no credits are left. Top up = add credits.")
                : String(
                    localized: "Top-up your credits to continue making changes to your profile and adding contacts",
                    comment: "DashPay › Edit profile › Save, credits warning: text when few credits are left. Top up = add credits."),
            positiveButtonText: String(localized: "Buy credits",
                comment: "DashPay › Edit profile › Save, credits warning: button, a verb: open the screen to buy more Platform credits."),
            negativeButtonText: String(localized: "Maybe later", comment: "DashPay › Edit profile › Save, credits warning: button that closes the warning without buying credits."))

        return IdentityCreditGate.afterWarning(answer: buysCredits, isWarning: balance.isWarning,
                                               isEmpty: balance.isEmpty)
    }
}

extension IdentityCreditGate {
    /// What the low or empty balance warning's answer lets the write do. `answer` is `true` for «Buy credits»,
    /// `false` for «Maybe later», and `nil` when the warning was not shown or not answered: the write then does not
    /// go ahead, since it never goes ahead unwarned.
    static func afterWarning(answer: Bool?, isWarning: Bool, isEmpty: Bool) -> IdentityCreditGate {
        guard let buysCredits = answer else { return .stop }
        if buysCredits {
            // Answered here, presented by the caller. This screen is dismissed
            // the moment the gate says no, so anything pushed onto it now would
            // be torn down with it — the top-up has to be presented after that
            // dismissal, by whoever owns it.
            return .topUp
        }

        // Warned but still able to pay for this one: let it through, as Android
        // does. Empty means there is nothing to pay with.
        return isWarning && !isEmpty ? .proceed : .stop
    }
}

/// What the credit balance says a profile write should do next.
enum IdentityCreditGate {
    /// Enough credits, or warned and still able to pay for this one write.
    case proceed
    /// The write must not go out, and there is nothing else to offer.
    case stop
    /// The user asked to top up: dismiss the editor, then present the transfer.
    case topUp
}

extension IdentityCreditGate {
    /// The top-up screen, wrapped so it can be presented from anywhere once the
    /// screen that asked has gone away.
    @MainActor
    static func makeTopUpController() -> UIViewController {
        let controller = InternalTransferHostingController(transferTo: .identity)
        controller.hidesBottomBarWhenPushed = true
        let navigation = BaseNavigationController(rootViewController: controller)
        navigation.modalPresentationStyle = .fullScreen
        return navigation
    }
}

#endif
