//
//  EditProfileSaveGate.swift
//  DashWallet
//
//  Edit Profile's Save while a profile change is being written (OD-34): both
//  save handlers take their next step here, before they dismiss the editor and
//  before the credit gate, so the holder is told and the editor keeps its
//  input. The profile coordinator's own gate still refuses a save that gets
//  past this check.
//

import UIKit

#if DASHPAY
enum EditProfileSaveGate {
    /// What a Save does next: refused while a profile change is being written, else the credit gate's answer.
    enum Step: Equatable {
        case refused
        case credits(IdentityCreditGate)
    }

    /// The Save step of both handlers. While `isWriting()` the refusal is shown and the credit gate is not
    /// asked; otherwise the credit gate answers.
    @MainActor
    static func step(isWriting: @MainActor () -> Bool, refuse: @MainActor () async -> Void,
                     creditGate: @MainActor () async -> IdentityCreditGate) async -> Step {
        guard !isWriting() else {
            DWLogger.log("PROFILE-WRITE fields refused reason=writeInFlight source=editProfile")
            await refuse()
            return .refused
        }
        return .credits(await creditGate())
    }

    /// Whether a profile change is being written: the coordinator's write, or the store's change until its read
    /// back ended — the whole time the section says «Writing the change to the profile…».
    @MainActor
    static func writingSource(coordinator: DWProfileUpdateCoordinator,
                              store: ProfileShieldedAddressStore) -> @MainActor () -> Bool {
        { [weak coordinator, weak store] in
            let storeWrites: Bool
            switch store?.state {
            case .some(.writing): storeWrites = true
            case .some(.idle), .some(.unconfirmed), .none: storeWrites = false
            }
            return storeWrites || coordinator?.isWriting == true
        }
    }

    /// The live source: the app's profile coordinator and the session's shielded-address store.
    @MainActor
    static func liveWritingSource() -> @MainActor () -> Bool {
        writingSource(coordinator: .shared, store: PlatformAddressSyncCoordinator.shared.profileShieldedAddress)
    }

    static var refusalText: String {
        String(localized: "A profile change is being written. Save again when it has finished.",
               comment: "Profile shielded address")
    }
}

extension UIViewController {
    /// Tells the holder that Save waits for the profile change being written; the editor stays open.
    @MainActor
    func showProfileSaveRefusal() async {
        _ = await showModalDialog(
            style: .warning,
            icon: .system("exclamationmark.triangle.fill"),
            heading: EditProfileSaveGate.refusalText,
            positiveButtonText: String(localized: "OK", comment: ""))
    }
}
#endif
