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

/// What the user is told about a contact request, or an answer to one, that did
/// not simply go out.
struct ContactActionNotice: Identifiable, Equatable {
    enum Action {
        case request
        /// The answer that accepts the contact's own request.
        case answer
    }

    let contactId: Data
    let title: String
    let message: String
    /// Only a request that was certainly not sent is offered again.
    let offersRetry: Bool

    var id: Data { contactId }

    /// `nil` for one that went out: its screen says so without a notice.
    /// `name` is how the user knows the contact.
    init?(outcome: ContactActionOutcome, of action: Action, contactId: Data, name: String) {
        self.contactId = contactId
        switch (outcome, action) {
        case (.sent, _):
            return nil
        case (.alreadySent, .request):
            title = String(
                localized: "Already sent",
                comment: "DashPay › Add contact: title of a message; the other person already has the user's contact request.")
            message = String(
                localized: "\(name) already has your contact request. Nothing was sent and nothing was paid.",
                comment: "DashPay › Add contact: message when the user sends a private contact request to someone who has one from them. %@ = the other person's username.")
        case (.alreadySent, .answer):
            title = String(
                localized: "Already connected",
                comment: "DashPay › Contacts: title of a message; the contact request the user accepts was answered before.")
            message = String(
                localized: "You and \(name) are already connected. Nothing was sent and nothing was paid.",
                comment: "DashPay › Contacts: message when the user accepts a contact request that is answered already. %@ = the other person's username.")
        case (.paidNotReadBack, .answer):
            title = String(
                localized: "Waiting for the network",
                comment: "DashPay › Add contact: title of a message; a contact request is paid for and the network has not confirmed it yet.")
            message = String(
                localized: "Your answer to \(name) is on its way, but the network has not confirmed it yet. Do not accept again. The app keeps checking and shows the result in your contacts.",
                comment: "DashPay › Contacts: message when the user's private answer to a contact request is not confirmed yet. %@ = the other person's username.")
        case (.mayHaveBeenSent, .answer):
            title = String(
                localized: "Answer not confirmed",
                comment: "DashPay › Contacts: title of a message; the app does not know whether the user's answer to a contact request reached the network.")
            message = String(
                localized: "Your answer to \(name) may have been sent. Do not accept again. The app keeps checking and shows the result in your contacts.",
                comment: "DashPay › Contacts: message when the app does not know whether the user's answer to a contact request reached the network. %@ = the other person's username.")
        case (.paidNotReadBack, .request):
            title = String(
                localized: "Waiting for the network",
                comment: "DashPay › Add contact: title of a message; a contact request is paid for and the network has not confirmed it yet.")
            message = String(
                localized: "Your contact request to \(name) is paid for, but the network has not confirmed it yet. Do not send it again. It will show in your contacts.",
                comment: "DashPay › Add contact: message when a private contact request was paid for and is not confirmed yet. %@ = the other person's username.")
        case (.mayHaveBeenSent, .request):
            title = String(
                localized: "Request not confirmed",
                comment: "DashPay › Add contact: title of a message; the app does not know whether the contact request reached the network.")
            message = String(
                localized: "Your contact request to \(name) may have been sent. Do not send it again. The app keeps checking and shows the result in your contacts.",
                comment: "DashPay › Add contact: message when the app does not know whether a contact request reached the network. %@ = the other person's username.")
        case (.pending, _):
            title = String(
                localized: "Earlier request not confirmed",
                comment: "DashPay › Add contact: title of a message; an earlier contact request to the same person still waits for the network.")
            message = String(
                localized: "Your earlier contact request to \(name) is still waiting for the network. Nothing new was sent.",
                comment: "DashPay › Add contact: message when the user sends a contact request while an earlier one to the same person is not confirmed. %@ = the other person's username.")
        case (.refused(let text), .answer), (.notSent(let text), .answer):
            title = String(
                localized: "Contact request not accepted",
                comment: "DashPay › Contacts: title of the error when a contact request was not accepted. The message says why.")
            message = text
        case (.refused(let text), .request), (.notSent(let text), .request):
            title = String(
                localized: "Contact request not sent",
                comment: "DashPay › Add contact: title of the error when a contact request was not sent. The message says why.")
            message = text
        }
        if case .notSent = outcome { offersRetry = true } else { offersRetry = false }
    }
}

/// How the last request or answer of each identity ended whose screen was gone
/// by then. An identity is told only about its own: the user may have switched
/// to another wallet meanwhile.
struct MissedContactNotices: Equatable {
    private var byOwner: [Data?: ContactActionNotice] = [:]

    /// `ownerId` is `nil` where the wallet had no identity.
    func notice(for ownerId: Data?) -> ContactActionNotice? { byOwner[ownerId] }

    mutating func keep(_ notice: ContactActionNotice, for ownerId: Data?) {
        byOwner.updateValue(notice, forKey: ownerId)
    }

    mutating func drop(for ownerId: Data?) {
        byOwner.removeValue(forKey: ownerId)
    }
}
