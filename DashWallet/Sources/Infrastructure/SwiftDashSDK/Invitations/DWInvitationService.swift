//
//  DWInvitationService.swift
//  DashWallet
//
//  App boundary for DashPay invitations on SwiftDashSDK (DIP-13).
//  PR-1 scope is the invitee side: recognizing/previewing invitation
//  links and the post-claim contact request back to the inviter. The
//  inviter side (create, history, claimed-status watcher, reclaim)
//  lands with the invitation-history UI — see INVITATIONS_REBUILD_PLAN.md.
//
//  The claim itself (IdentityCreate funded by the voucher + DPNS
//  register) runs through `DWIdentityRegistrationCoordinator`, which
//  owns the PIN gate, key pre-persist, phase reporting, and resume
//  semantics shared by every funding source.
//
//  Singleton justification (arch guardrail #4): the service is a
//  stateless facade over `SwiftDashSDKHost.shared` (itself the single
//  SDK owner) and `SwiftDashSDKContactsService.shared`; the protocol
//  seam (`DWInvitationServicing`) is the injection point for tests and
//  future callers.
//

import Foundation
import SwiftDashSDK

@MainActor
protocol DWInvitationServicing: AnyObject {
    /// Read-only structural preview of a normalized invitation URI.
    /// nil while the wallet is not hydrated or on a hard parse error;
    /// a malformed-but-recognized link returns a preview with
    /// `structurallyValid == false`.
    func preview(for uri: String) -> ManagedPlatformWallet.InvitationPreview?
    /// Resolve the inviter's DPNS username and send them a contact
    /// request from the (just-claimed) local identity. PIN-gated by the
    /// contacts service; throws when the inviter cannot be resolved or the
    /// user backs out of the PIN prompt.
    func sendContactRequestToInviter(username: String) async throws -> InviterContactRequest
}

/// What became of the contact request to the person who sent an invitation.
enum InviterContactRequest: Equatable {
    /// It was handed over and ended so.
    case ended(ContactActionOutcome, inviterId: Data)
    /// It would be paid from the Shielded balance, which the user was not asked
    /// about: nothing was sent. The link opens the screen that asks.
    case needsAgreement(DashPayUserLink)
}

@MainActor
final class DWInvitationService: DWInvitationServicing {

    static let shared = DWInvitationService()

    private static let logger = AppLogger(category: "swift-sdk-migration.invitations")

    enum ServiceError: LocalizedError {
        case noWallet
        case inviterNotFound(String)

        var errorDescription: String? {
            switch self {
            case .noWallet:
                return String(localized: "Wallet is not ready for identity registration",
                    comment: "DashPay › Invitations: error when no wallet is loaded yet to register an identity. Identity = the user's account on Dash Platform.")
            case .inviterNotFound(let username):
                return String(localized: "\(username) couldn't be found on the Dash network to send them a contact request.",
                    comment: "DashPay › Invitations: error when the person who sent the invitation could not be found. %@ = that person's username.")
            }
        }
    }

    private init() {}

    func preview(for uri: String) -> ManagedPlatformWallet.InvitationPreview? {
        guard let wallet = SwiftDashSDKHost.shared.wallet else { return nil }
        return try? wallet.parseInvitation(uri: uri)
    }

    func sendContactRequestToInviter(username: String) async throws -> InviterContactRequest {
        guard let wallet = SwiftDashSDKHost.shared.wallet else {
            throw ServiceError.noWallet
        }
        // The caller reaches this straight off the "Username registered"
        // alert, so the identity is seconds old. `DWCurrentUserIdentityInfo`
        // serves a cached snapshot that only rebuilds when something
        // invalidates it, and the registration coordinator's own
        // notification has not necessarily round-tripped yet — the contacts
        // service then reads no owner id and fails with "No DashPay identity
        // is registered" for an identity that plainly exists.
        //
        // Rebuild before the read rather than waiting for the cascade.
        DWCurrentUserIdentityInfo.shared.refreshFromSDK()
        if DWCurrentUserIdentityInfo.shared.identityId == nil {
            // Discovery, not just staleness: adopt what the SDK holds so the
            // app-level pick (main identity) is set too.
            DWCurrentUserIdentityInfo.shared.reconcileRecoveredIdentity()
        }
        // The link carries only the inviter's username (`du`), not their
        // identity id — resolve via DPNS first (mirrors Android's
        // `identityRepository.getUser(invite.user)` and the SDK example's
        // claim sheet).
        guard let inviterId = try await wallet.resolveDpnsName(username) else {
            throw ServiceError.inviterNotFound(username)
        }
        // The contacts service owns the send: PIN gate, lazy DashPay
        // enc/dec key upgrade for the new identity, and the local
        // pending-row bookkeeping the contacts UI reads.
        do {
            let outcome = try await SwiftDashSDKContactsService.shared.sendContactRequest(
                to: inviterId,
                usernameHint: username,
                agreed: nil)
            return .ended(outcome, inviterId: inviterId)
        } catch SwiftDashSDKContactsService.ServiceError.needsAgreement {
            return .needsAgreement(DashPayUserLink(identityId: inviterId, username: username.withoutDashSuffix))
        }
    }
}
