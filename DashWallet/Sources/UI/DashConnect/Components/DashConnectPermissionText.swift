//
//  DashConnectPermissionText.swift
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

import Foundation

/// The lines that say what an App Connect v2 key lets an app do, shared by
/// the approval sheet and the connection sheet.
enum DashConnectPermissionText {
    /// Whether the lines describe a connection that is on (the approval
    /// sheet, an active connection) or one that ended.
    enum Tense {
        case present
        case past
    }

    /// What one key can do, what it can spend and until when. `isAdministered`:
    /// the group has administrators who can add their own contracts to it.
    static func key(
        bound: AppConnect.StoredBound,
        isCritical: Bool,
        totalBudget: UInt64?,
        expiresAt: UInt64,
        isAdministered: Bool,
        appLabel: String,
        tense: Tense = .present
    ) -> String {
        let expiry = expiryFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(expiresAt) / 1000))
        if case .contractGroup = bound, isCritical, let totalBudget {
            return criticalGroupKey(
                appLabel: appLabel, budget: PlatformCreditsFormatter.dashString(totalBudget), expiry: expiry,
                isAdministered: isAdministered, tense: tense)
        }
        let action: String
        var isGroup = false
        switch bound {
        case .contractGroup:
            isGroup = true
            action = String(
                format: isCritical
                    ? String(
                        localized: "Act as you in all of %@'s contracts, including claiming and spending its tokens",
                        comment: "DashConnect: start of a line of what an app key may do; a limit and a date follow. %@ = the app's name. Contracts: Platform data contracts.")
                    : String(
                        localized: "Act as you in all of %@'s contracts",
                        comment: "DashConnect: start of a line of what an app key may do; a limit and a date follow. %@ = the app's name. Contracts: Platform data contracts."),
                appLabel)
        case .singleContract:
            action = String(localized: "Act as you in one of \(appLabel)'s contracts",
                comment: "DashConnect: start of a line of what an app key may do; a limit and a date follow. %@ = the app's name. Contracts: Platform data contracts.")
        case let .documentType(contractId, name):
            if contractId.toBase58String() == AppConnect.dashPayContractId, name == "profile" {
                action = String(localized: "Edit your DashPay profile",
                    comment: "DashConnect: start of a line of what an app key may do; a limit and a date follow. DashPay is the app's name.")
            } else {
                action = String(localized: "Write \"\(name)\" documents as you",
                    comment: "DashConnect: start of a line of what an app key may do; a limit and a date follow. %@ = a document type name (e.g. post).")
            }
        }
        var text: String
        if let totalBudget {
            text = String(localized: "\(action), spending up to \(PlatformCreditsFormatter.dashString(totalBudget)) of your identity's credits until \(expiry)",
                comment: "DashConnect: what an app key may do. First %@ = the action (e.g. Edit your DashPay profile), second %@ = an amount (e.g. 0.5 DASH), third %@ = a date.")
        } else {
            // No budget was asked for, and the wallet adds none: the key can
            // spend the identity's credits without a cap.
            text = String(localized: "\(action), with no limit on spending your identity's credits, until \(expiry)",
                comment: "DashConnect: what an app key may do. First %@ = the action (e.g. Edit your DashPay profile), second %@ = a date (e.g. 29 Oct 2027).")
        }
        // A budget is in credits: Platform checks a token transfer against
        // the token balance, not against the key's credit budget.
        if isGroup, isCritical {
            text += " " + String(
                localized: "The credit limit does not limit how many of your tokens it can move.",
                comment: "DashConnect › approval and connection details sheets: sentence added to what an app key may do. Credits: the identity's Platform balance.")
        }
        // Group membership is read when the key signs, not when it is granted.
        if isGroup, isAdministered {
            text += " " + String(
                localized: "Other identities can add their own contracts to this group, and the key will act as you in those too.",
                comment: "DashConnect › approval and connection details sheets: sentence added to what an app key may do when others manage the app's group of data contracts.")
        }
        return text
    }

    /// A CRITICAL key on the app's contract group: it acts in all of the
    /// app's contracts and moves its tokens, which its credit budget does not
    /// limit. Who receives a token purchase is left out: the user approves an
    /// amount, and the limit caps it.
    static func criticalGroupKey(
        appLabel: String,
        budget: String,
        expiry: String,
        isAdministered: Bool,
        tense: Tense
    ) -> String {
        var text: String
        switch tense {
        case .present:
            text = String(
                format: String(
                    localized: "Act as you in %1$@ until %2$@, including buying and sending its tokens. It can spend up to %3$@ of your identity balance on fees and token purchases, but can send any amount of your %1$@ tokens.",
                    comment: "DashConnect: what an app key may do. %1$@ = the app's name (twice), %2$@ = a date (e.g. 29 Oct 2027), %3$@ = an amount (e.g. 0.5 DASH)."),
                appLabel, expiry, budget)
        case .past:
            text = String(
                format: String(
                    localized: "Could act as you in %1$@ until %2$@, including buying and sending its tokens. It could spend up to %3$@ of your identity balance on fees and token purchases, but could send any amount of your %1$@ tokens.",
                    comment: "DashConnect › connection details, ended connection: what the app key could do. %1$@ = the app's name (twice), %2$@ = a date, %3$@ = an amount."),
                appLabel, expiry, budget)
        }
        // Group membership is read when the key signs, not when it is granted.
        if isAdministered {
            text += " " + String(
                localized: "Other identities can add their own contracts to this group, and the key will act as you in those too.",
                comment: "DashConnect › approval and connection details sheets: sentence added to what an app key may do when others manage the app's group of data contracts.")
        }
        return text
    }

    /// What an approval gave the app, one line each, as its sheet listed it.
    static func granted(_ access: AppConnect.GrantedAccess, appLabel: String, tense: Tense = .present) -> [String] {
        [String(localized: "See your username", comment: "DashConnect › approval and connection details sheets: an item in the list of what the app can do.")]
            + access.keys.map {
                key(bound: $0.bound, isCritical: $0.isCritical, totalBudget: $0.totalBudget, expiresAt: $0.expiresAt,
                    isAdministered: $0.isAdministered, appLabel: appLabel, tense: tense)
            }
            + (access.receivesMessages ? [receivesMessages(appLabel: appLabel)] : [])
    }

    /// What an approval of `plan` would give, one line each, as the approve
    /// sheet lists it. Whether the app gets a key for messages is known only
    /// once the approval reads the identity's current key, so it is said as
    /// a maybe.
    static func requested(_ plan: AppConnect.GrantPlan, appLabel: String) -> [String] {
        granted(AppConnect.GrantedAccess(plan: plan, receivesMessages: false), appLabel: appLabel)
            + (plan.encryption.isEmpty ? [] : [mayReceiveMessages(appLabel: appLabel)])
    }

    static func mayReceiveMessages(appLabel: String) -> String {
        String(localized: "May receive messages encrypted to you in \(appLabel)",
            comment: "DashConnect › approval sheet: a line of what the app may be able to do; whether it gets this is known only after approval. %@ = the app's name.")
    }

    static func receivesMessages(appLabel: String) -> String {
        String(localized: "Receive messages encrypted to you in \(appLabel)",
            comment: "DashConnect › connection details sheet: a line of what the app can do. %@ = the app's name.")
    }

    /// What an App Connect v2 key never gives an app.
    static var withheld: [String] {
        [
            String(localized: "Your recovery phrase or wallet keys",
                comment: "DashConnect › approval and connection details sheets: an item in the list of what the app will NOT have access to."),
            String(localized: "Your Dash balance", comment: "DashConnect › approval and connection details sheets: an item in the list of what the app will NOT have access to."),
            String(localized: "Registering names or changing your keys",
                comment: "DashConnect › approval and connection details sheets: an item in the list of what the app will NOT have access to."),
        ]
    }

    /// Dates as the design writes them: "29 Oct 2027".
    static let expiryFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("d MMM yyyy")
        return formatter
    }()
}

/// When a v2 request was made, as the approval sheet says it.
enum AppConnectOriginText {
    /// How long ago the request was made, e.g. "14 seconds ago".
    static func age(_ plan: AppConnect.GrantPlan, now: Date = Date()) -> String {
        ageFormatter.localizedString(
            for: Date(timeIntervalSince1970: TimeInterval(plan.createdAt) / 1000), relativeTo: now)
    }

    private static let ageFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()
}
