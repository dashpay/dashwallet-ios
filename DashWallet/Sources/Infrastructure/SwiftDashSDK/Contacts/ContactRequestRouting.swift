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

// MARK: - ContactRequestStep

/// What sending a contact request to someone, or answering one from them,
/// takes. The SDK decides it (`ContactRequestRoute`); below protocol version
/// 16, which has no key exchanges, the contact's own keys do.
enum ContactRequestStep: Equatable {
    /// A classical request.
    case classical
    /// A request through a key exchange, paid from the Shielded balance.
    case keyExchange
    /// The own identity lacks the classical pair the request needs.
    case enableDashPay
    /// The own identity lacks the keys a key exchange needs.
    case addKeyExchangeKeys
    /// No request can reach the contact.
    case notAvailable(Reason)

    enum Reason: Equatable {
        /// The contact holds no key a classical request can be written to, and
        /// the network has no other kind.
        case contactHasNoKeys
    }

    /// `route` is the SDK's answer, or `nil` where the network has no key
    /// exchanges and the SDK was not asked. `eligibleClassically` is
    /// `contactRequestEligibility(for:)`'s answer for the contact, `nil` when
    /// it is not known: the send then says so itself.
    static func step(route: ContactRequestRoute?, eligibleClassically: Bool?) -> ContactRequestStep {
        switch route {
        case .classical?: return .classical
        case .keyExchange?: return .keyExchange
        case .classicalKeysMissing?: return .enableDashPay
        case .keyExchangeKeysMissing?: return .addKeyExchangeKeys
        case nil: return eligibleClassically == false ? .notAvailable(.contactHasNoKeys) : .classical
        }
    }
}

// MARK: - RequestToAnswer

/// The contact's request when the user accepts it. The read that comes before
/// every answer can find one this identity sent before, for a pair that was
/// held or before a restart: the two are contacts from then on, and the request
/// is no longer among the incoming ones.
enum RequestToAnswer<Request> {
    /// It waits for an answer.
    case waiting(Request)
    /// The two are contacts: nothing is left to send.
    case answered
    /// The wallet has neither.
    case missing

    /// `isContact` is asked only where there is no `incoming` request.
    static func find(incoming: () throws -> Request?, isContact: () throws -> Bool) rethrows -> RequestToAnswer {
        if let request = try incoming() { return .waiting(request) }
        return try isContact() ? .answered : .missing
    }
}

// MARK: - ContactActionOutcome

/// How a contact request or an answer to one ended.
enum ContactActionOutcome: Equatable {
    case sent
    /// The contact already had the request: nothing was sent or paid.
    case alreadySent
    /// Paid for and settled, and not read back from the network yet.
    case paidNotReadBack
    /// It may have gone out. It is never offered again; a later read settles it.
    case mayHaveBeenSent
    /// An earlier private request to the contact is not settled yet, so
    /// nothing new was sent.
    case pending
    /// Refused before anything was sent, for a reason that trying again does
    /// not change.
    case refused(String)
    /// Nothing was sent, and it may be tried again.
    case notSent(String)

    /// The outcome of an attempt that threw. `step` is the one the call was
    /// made on, `nil` while none was made.
    ///
    /// The SDK's delivery class is read before the kind of the error. A
    /// request through a key exchange pays, so an error of it that carries no
    /// class counts as "may have been sent".
    static func of(_ error: Error, sentOn step: ContactRequestStep?) -> ContactActionOutcome {
        guard let serviceError = error as? SwiftDashSDKContactsService.ServiceError else {
            return ofUnderlying(error, sentOn: step)
        }
        // The service raises its own errors only before it calls the SDK.
        switch serviceError {
        case .sdk(let underlying):
            return ofUnderlying(underlying, sentOn: step)
        case .noWallet, .authCancelled, .authFailed, .requestsNotRead, .requestWayChanged:
            return .notSent(error.localizedDescription)
        case .noModelContainer, .noIdentity, .requestNotFound, .needsAgreement, .contactAskedFirst:
            return .refused(error.localizedDescription)
        }
    }

    /// Whether the contact has the request, or may have it.
    var mayHaveReachedContact: Bool {
        switch self {
        case .sent, .alreadySent, .paidNotReadBack, .mayHaveBeenSent, .pending: return true
        case .refused, .notSent: return false
        }
    }

    /// What keeps the pair until a later read settles it.
    var hold: ContactHold? {
        switch self {
        case .paidNotReadBack, .pending: return .pending
        case .mayHaveBeenSent: return .mayHaveBeenSent
        case .sent, .alreadySent, .refused, .notSent: return nil
        }
    }

    /// The outcome without its text, for the log.
    var logName: String {
        switch self {
        case .sent: return "sent"
        case .alreadySent: return "alreadySent"
        case .paidNotReadBack: return "paidNotReadBack"
        case .mayHaveBeenSent: return "mayHaveBeenSent"
        case .pending: return "pending"
        case .refused: return "refused"
        case .notSent: return "notSent"
        }
    }

    private static func ofUnderlying(_ error: Error, sentOn step: ContactRequestStep?) -> ContactActionOutcome {
        guard let step else { return nothingSent(error) }
        if let walletError = error as? PlatformWalletError {
            let payment = walletError.payment
            switch walletError {
            case .invalidHandle where payment == nil, .invalidParameter where payment == nil:
                // Refused before the call reached the wallet, which classes
                // each of its own failures.
                return .notSent(text(for: error))
            case .privateContactRequestPending:
                return payment?.delivery == .maybeSent ? .paidNotReadBack : .pending
            case .publicContactRequestUnconfirmed:
                return .mayHaveBeenSent
            default:
                break
            }
            switch payment?.delivery {
            case .maybeSent?, .lockHeld?: return .mayHaveBeenSent
            case .notSent?: return nothingSent(error)
            case nil: break
            }
        }
        if step == .keyExchange || PlatformRefusal.isUnconfirmedOutcome(error) { return .mayHaveBeenSent }
        return .refused(text(for: error))
    }

    private static func nothingSent(_ error: Error) -> ContactActionOutcome {
        switch error {
        case PlatformWalletError.privateContactRequestPending, PlatformWalletError.keyExchangePending:
            return .pending
        case PlatformWalletError.privateContactRequestNeedsPrivateReply,
             PlatformWalletError.privateContactPaymentsNotRestored,
             PlatformWalletError.privateContactRecoveryUnsupported,
             PlatformWalletError.sdkPinnedBelowProtocolVersion,
             PlatformWalletError.shieldedTipRecipientMismatch,
             PlatformWalletError.documentTypeClosedToNewDocuments,
             PlatformWalletError.keyExchangeNoShieldedFunds,
             PlatformWalletError.keyExchangeShieldedBalanceNotKnown,
             PlatformWalletError.keyExchangeSigningKeyMissing,
             PlatformWalletError.keyExchangeRecipientUnavailable,
             PlatformWalletError.keyExchangeAlreadyEstablished,
             PlatformWalletError.keyExchangeSigningTurnedOff,
             PlatformWalletError.keyExchangeRequestsUsedUp,
             PlatformWalletError.shieldedBalanceHeld,
             // The contact has the public request; the app offers no second one.
             PlatformWalletError.publicContactRequestAlreadyDelivered:
            return .refused(text(for: error))
        case PlatformWalletError.keyExchangeReadNotSettled:
            let retryable = (error as? PlatformWalletError)?.isRetryable ?? false
            return retryable ? .notSent(text(for: error)) : .refused(text(for: error))
        default:
            return .notSent(text(for: error))
        }
    }

    private static func text(for error: Error) -> String {
        SwiftDashSDKContactsService.ServiceError.sdk(error).localizedDescription
    }
}

// MARK: - KeyExchangeRead

/// What the last read of the contact requests that come through key exchanges
/// left. It is kept for the process only: the SDK reads them anew after every
/// launch.
enum KeyExchangeRead: Equatable {
    /// The network runs a protocol version below 16: there are none.
    case notActive
    /// Everything the network held was read.
    case complete
    /// Some are left for a later read, as `disposition` says.
    case unsettled(KeyExchangeReadDisposition)
    /// Some could not be opened because the device was locked.
    case keyUnavailable

    init(disposition: KeyExchangeReadDisposition, wrappingKeyUnavailable: Bool) {
        if wrappingKeyUnavailable {
            self = .keyUnavailable
        } else if disposition == .complete {
            self = .complete
        } else {
            self = .unsettled(disposition)
        }
    }
}

// MARK: - ContactRequestState

/// What the SDK tracks about the requests between the user and one contact,
/// beside the stored rows.
struct ContactRequestState: Equatable, Sendable {
    var sentKind: ContactRequestKind = .unknown
    var receivedKind: ContactRequestKind = .unknown
    var hold: ContactHold?
    /// The wallet holds a private address the contact's latest request gave.
    var holdsPrivateAddress = false

    /// The kind a row of `relationship` shows: of the user's own request while
    /// it is the only one, and of the contact's otherwise.
    func kind(for relationship: ContactRelationship) -> ContactRequestKind {
        relationship == .outgoing ? sentKind : receivedKind
    }
}

extension ContactRequestKind {
    init(_ latest: LatestContactRequest) {
        switch latest {
        case .none: self = .unknown
        case .olderType: self = .older
        case .throughKeyExchange: self = .keyExchange
        }
    }
}

extension ContactHold {
    /// The hold the SDK's three reads for a pair add up to. A request whose
    /// outcome is unknown wins over one that is paid for and still settling.
    static func hold(publicRequestUnconfirmed: Bool, privatePairHeld: Bool, keyExchangePending: Bool) -> ContactHold? {
        if publicRequestUnconfirmed { return .mayHaveBeenSent }
        return privatePairHeld || keyExchangePending ? .pending : nil
    }
}
