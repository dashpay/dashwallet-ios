//
//  EditProfileSaveGate.swift
//  DashWallet
//
//  Edit Profile's Save while a profile change is being written (OD-34): both
//  save handlers take their next step here, before they dismiss the editor and
//  before the credit gate, so the holder is told and the editor keeps its
//  input. The save itself takes the profile coordinator's one write slot
//  when it starts; a shielded-address change cannot start meanwhile, because
//  My Profile is dismissed before the editor opens.
//

import UIKit

#if DASHPAY
enum EditProfileSaveGate {
    /// Why a Save is refused before the editor closes.
    enum Refusal: Equatable {
        /// A profile change holds the write slot (OD-34).
        case writeInFlight
        /// The main identity is one a registration is still creating: the save would have nothing to write to
        /// (AC-11, OD-39).
        case identityRegistering
        /// The wallet is not running, its identities cannot be read, or none is the main one (AC-11).
        case identityNotReady
    }

    /// What a Save does next: refused (the editor keeps its input), else the credit gate's answer.
    enum Step: Equatable {
        case refused(Refusal)
        case credits(IdentityCreditGate)
    }

    /// The Save step of both handlers. Refused, with the reason shown and the credit gate not asked, while a
    /// profile change holds the write slot or while the wallet has no active identity; otherwise the credit gate
    /// answers. The save takes the slot itself when it starts (`DWProfileUpdateCoordinator.updateProfile`).
    @MainActor
    static func step(isWriting: @MainActor () -> Bool,
                     readiness: @MainActor () -> DWProfileUpdateCoordinator.EditProfileReadiness,
                     refuse: @MainActor (Refusal) async -> Void,
                     creditGate: @MainActor () async -> IdentityCreditGate) async -> Step {
        if let refusal = refusal(isWriting: isWriting, readiness: readiness) {
            return await refused(refusal, refuse)
        }
        let answer = await creditGate()
        switch answer {
        case .proceed:
            // The credit question may have stayed open a while: what it was asked for is checked again before the
            // editor closes, so a refusal still keeps the input.
            if let refusal = refusal(isWriting: isWriting, readiness: readiness) {
                return await refused(refusal, refuse)
            }
        case .stop, .topUp:
            break
        }
        return .credits(answer)
    }

    @MainActor
    private static func refusal(isWriting: @MainActor () -> Bool,
                                readiness: @MainActor () -> DWProfileUpdateCoordinator.EditProfileReadiness)
        -> Refusal? {
        if isWriting() { return .writeInFlight }
        switch readiness() {
        case .ready: return nil
        case .identityRegistering: return .identityRegistering
        case .identityNotReady: return .identityNotReady
        }
    }

    @MainActor
    private static func refused(_ refusal: Refusal, _ refuse: @MainActor (Refusal) async -> Void) async -> Step {
        DWLogger.log("PROFILE-WRITE fields refused reason=\(refusal) source=editProfile")
        await refuse(refusal)
        return .refused(refusal)
    }

    /// The live step: the app's profile coordinator holds the slot and knows the host's active identity.
    @MainActor
    static func liveStep(refuse: @MainActor (Refusal) async -> Void,
                         creditGate: @MainActor () async -> IdentityCreditGate) async -> Step {
        let coordinator = DWProfileUpdateCoordinator.shared
        return await step(isWriting: { coordinator.isWriting },
                          readiness: { coordinator.editProfileReadiness },
                          refuse: refuse, creditGate: creditGate)
    }

    static func text(for refusal: Refusal) -> String {
        switch refusal {
        case .writeInFlight: refusalText
        case .identityRegistering:
            String(localized: "Your identity is still being registered. Save again when it is ready.",
                   comment: "DashPay › Edit profile: message when Save is refused because the user's identity (their Dash Platform account) is still being registered.")
        case .identityNotReady:
            String(localized: "Your identity is not ready yet. Save again in a moment.", comment: "DashPay › Edit profile: message when Save is refused because the user's identity (their Dash Platform account) is not loaded yet.")
        }
    }

    static var refusalText: String {
        String(localized: "A profile change is being written. Save again when it has finished.",
               comment: "DashPay › Edit profile: message when Save is refused because another change to the profile is still being written to Dash Platform.")
    }
}

extension UIViewController {
    /// Tells the holder why Save is refused; the editor stays open.
    @MainActor
    func showProfileSaveRefusal(_ refusal: EditProfileSaveGate.Refusal) async {
        _ = await showModalDialog(
            style: .warning,
            icon: .system("exclamationmark.triangle.fill"),
            heading: EditProfileSaveGate.text(for: refusal),
            positiveButtonText: String(localized: "OK", comment: ""))
    }
}
#endif
