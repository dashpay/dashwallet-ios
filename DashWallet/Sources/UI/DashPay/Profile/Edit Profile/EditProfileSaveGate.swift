//
//  EditProfileSaveGate.swift
//  DashWallet
//
//  Edit Profile's Save while a profile change is being written (OD-34): both
//  save handlers take their next step here, before they dismiss the editor and
//  before the credit gate, so the holder is told and the editor keeps its
//  input. An automatic publish of the shielded address is waited for, up
//  to 30 seconds. The save itself takes the profile coordinator's one write
//  slot when it starts; a shielded-address change cannot start meanwhile,
//  because My Profile is dismissed before the editor opens.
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

    /// Which profile write a Save meets.
    enum Writing: Equatable {
        case none
        /// The holder's own change, or another save: the Save is refused at once.
        case holder
        /// The app's automatic publish: the Save waits for it.
        case automatic
    }

    /// How long a Save waits for an automatic write before it is refused.
    static let automaticWaitLimit: TimeInterval = 30
    /// How often the wait looks again.
    static let automaticWaitPoll: TimeInterval = 0.5

    /// What the Save step reads and does on the editor and the coordinator.
    struct Actions {
        /// Turns the wait for an automatic write on and off.
        let waiting: @MainActor (Bool) -> Void
        /// Whether the profile write slot is held now: asked again after the credit gate answered.
        let isSlotHeld: @MainActor () -> Bool
        let readiness: @MainActor () -> DWProfileUpdateCoordinator.EditProfileReadiness
        let refuse: @MainActor (Refusal) async -> Void
        let creditGate: @MainActor () async -> IdentityCreditGate
        /// Marks the save pending: no automatic write starts until the save ends.
        let savePending: @MainActor () -> Void
        /// Ends the pending mark of a save the gate stopped.
        let savePendingEnded: @MainActor () -> Void
    }

    /// The Save step of both handlers, before the editor is dismissed and before the PIN. A holder's write is
    /// refused at once; an automatic write is waited for, with `waiting` on, up to 30 seconds and refused after
    /// that; a wallet with no active identity is refused. Then the save is marked pending (`savePending`), with no
    /// suspension in between, so no automatic write starts while the credit gate's dialog is open. The credit
    /// question may have stayed open a while: once it proceeds, the slot and the identity are checked again, so a
    /// refusal still keeps the input. A save the gate stops ends the mark; a save that proceeds keeps it until the
    /// profile coordinator ends it. The save takes the slot itself when it starts
    /// (`DWProfileUpdateCoordinator.updateProfile`).
    @MainActor
    static func step(writing: @MainActor () -> Writing, clock: ProfileShieldedAddressClock,
                     actions: Actions) async -> Step {
        switch writing() {
        case .none:
            break
        case .holder:
            return await refused(.writeInFlight, reason: "writeInFlight", actions.refuse)
        case .automatic:
            actions.waiting(true)
            let met = await waitForAutomatic(writing: writing, clock: clock)
            actions.waiting(false)
            switch met {
            case .none: break
            case .holder: return await refused(.writeInFlight, reason: "writeInFlight", actions.refuse)
            case .automatic: return await refused(.writeInFlight, reason: "automaticWriteTimeout", actions.refuse)
            }
        }
        if let refusal = readinessRefusal(actions.readiness()) {
            return await refused(refusal, reason: "\(refusal)", actions.refuse)
        }
        actions.savePending()
        let answer = await actions.creditGate()
        switch answer {
        case .proceed:
            let refusal = actions.isSlotHeld() ? .writeInFlight : readinessRefusal(actions.readiness())
            if let refusal {
                actions.savePendingEnded()
                return await refused(refusal, reason: "\(refusal)", actions.refuse)
            }
        case .stop, .topUp:
            actions.savePendingEnded()
        }
        return .credits(answer)
    }

    private static func readinessRefusal(_ readiness: DWProfileUpdateCoordinator.EditProfileReadiness) -> Refusal? {
        switch readiness {
        case .ready: return nil
        case .identityRegistering: return .identityRegistering
        case .identityNotReady: return .identityNotReady
        }
    }

    /// Waits while the write is automatic and the limit has not passed; what the Save meets when it stops.
    @MainActor
    private static func waitForAutomatic(writing: @MainActor () -> Writing,
                                         clock: ProfileShieldedAddressClock) async -> Writing {
        let started = clock.now
        while true {
            let current = writing()
            switch current {
            case .none, .holder: return current
            case .automatic: break
            }
            guard clock.now.timeIntervalSince(started) < automaticWaitLimit else { return .automatic }
            await clock.sleep(seconds: automaticWaitPoll)
        }
    }

    @MainActor
    private static func refused(_ refusal: Refusal, reason: String,
                                _ refuse: @MainActor (Refusal) async -> Void) async -> Step {
        DWLogger.log("PROFILE-WRITE fields refused reason=\(reason) source=editProfile")
        await refuse(refusal)
        return .refused(refusal)
    }

    /// Which write a Save meets: the store's automatic write or the auto-publisher's attempt (whose fresh read
    /// runs before the store holds the write) is automatic; the store's change for the holder until its read back
    /// ended, another coordinator write or another save still pending is the holder's.
    @MainActor
    static func writingSource(coordinator: DWProfileUpdateCoordinator, store: ProfileShieldedAddressStore,
                              isPublishing: @escaping @MainActor () -> Bool) -> @MainActor () -> Writing {
        { [weak coordinator, weak store] in
            switch store?.state {
            case .some(.writing(_, .automatic)): return .automatic
            case .some(.writing(_, .holder)): return .holder
            case .some(.idle), .some(.unconfirmed), .none: break
            }
            if isPublishing() { return .automatic }
            return coordinator?.isWriting == true || coordinator?.savePending == true ? .holder : .none
        }
    }

    /// The live source: the app's profile coordinator, the session's shielded-address store and its auto-publisher.
    @MainActor
    static func liveWritingSource() -> @MainActor () -> Writing {
        let sync = PlatformAddressSyncCoordinator.shared
        return writingSource(coordinator: .shared, store: sync.profileShieldedAddress,
                             isPublishing: { [weak publisher = sync.profileShieldedAddressAutoPublisher] in
                                 publisher?.isPublishing == true
                             })
    }

    /// The live step of both save handlers: the wait shows the Save activity indicator, tells VoiceOver, and takes
    /// no input, Cancel included, since a save that went on after its editor closed would write unseen.
    @MainActor
    static func liveStep(for controller: RootEditProfileViewController) async -> Step {
        await step(writing: liveWritingSource(), clock: SystemProfileShieldedAddressClock(),
                   actions: liveActions(for: controller))
    }

    /// The live actions of the step. The wait: the Save activity indicator, a VoiceOver announcement, and no input
    /// to the editor.
    @MainActor
    static func liveActions(for controller: RootEditProfileViewController) -> Actions {
        let coordinator = DWProfileUpdateCoordinator.shared
        return Actions(
            waiting: { [weak controller] waiting in
                if waiting { controller?.showActivityIndicator() } else { controller?.hideActivityIndicator() }
                if let view = controller?.view { takesNoInput(waiting, view) }
                if waiting {
                    UIAccessibility.post(notification: .announcement,
                                         argument: ProfileShieldedAddressDisplay.Texts.updatingProfile)
                }
            },
            isSlotHeld: { coordinator.isWriting },
            readiness: { coordinator.editProfileReadiness },
            refuse: { [weak controller] in await controller?.showProfileSaveRefusal($0) },
            creditGate: { [weak controller] in await controller?.confirmAgainstIdentityCredits() ?? .stop },
            savePending: { coordinator.beginSavePending() },
            savePendingEnded: { coordinator.endSavePending() })
    }

    /// While a save waits, its editor takes no input: no touch, and no typing into a field that had the keyboard,
    /// since the save sends the values taken at the tap.
    @MainActor
    static func takesNoInput(_ waiting: Bool, _ view: UIView) {
        if waiting { view.endEditing(true) }
        view.isUserInteractionEnabled = !waiting
    }

    /// Hands a proceeding save to the profile update, which ends its pending mark; with no update to hand it to,
    /// the mark ends here.
    @MainActor
    static func handOver(_ update: (() -> Void)?, endPending: () -> Void) {
        guard let update else {
            DWLogger.log("PROFILE-WRITE fields refused reason=noProfileModel source=editProfile")
            endPending()
            return
        }
        update()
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
