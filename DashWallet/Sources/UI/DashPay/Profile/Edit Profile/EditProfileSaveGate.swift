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

    /// Which profile write a Save meets.
    enum Writing: Equatable {
        case none
        /// The holder's own change, or another save: the Save is refused at once.
        case holder
        /// The app's automatic publish: the Save waits for it (ADR-0003).
        case automatic
    }

    /// How long a Save waits for an automatic write before it is refused.
    static let automaticWaitLimit: TimeInterval = 30
    /// How often the wait looks again.
    static let automaticWaitPoll: TimeInterval = 0.5

    /// What the Save step does on the editor and the coordinator.
    struct Actions {
        /// Turns the wait for an automatic write on and off.
        let waiting: @MainActor (Bool) -> Void
        let refuse: @MainActor () async -> Void
        let creditGate: @MainActor () async -> IdentityCreditGate
        /// Marks the save pending: no automatic write starts until the save ends.
        let savePending: @MainActor () -> Void
        /// Ends the pending mark of a save the credit gate stopped.
        let savePendingEnded: @MainActor () -> Void
    }

    /// The Save step of both handlers, before the editor is dismissed and before the PIN. A holder's write is
    /// refused at once; an automatic write is waited for, with `waiting` on, up to 30 seconds and refused after
    /// that. Once no write is met the save is marked pending (`savePending`), with no suspension in between, so
    /// no automatic write starts while the credit gate's dialog is open; a save the gate stops ends the mark, a
    /// save that proceeds keeps it until the profile coordinator ends it.
    @MainActor
    static func step(writing: @MainActor () -> Writing, clock: ProfileShieldedAddressClock,
                     actions: Actions) async -> Step {
        let refuse = actions.refuse
        switch writing() {
        case .none:
            break
        case .holder:
            return await refused(reason: "writeInFlight", refuse: refuse)
        case .automatic:
            actions.waiting(true)
            let met = await waitForAutomatic(writing: writing, clock: clock)
            actions.waiting(false)
            switch met {
            case .none: break
            case .holder: return await refused(reason: "writeInFlight", refuse: refuse)
            case .automatic: return await refused(reason: "automaticWriteTimeout", refuse: refuse)
            }
        }
        actions.savePending()
        let answer = await actions.creditGate()
        switch answer {
        case .proceed: break
        case .stop, .topUp, .unanswered: actions.savePendingEnded()
        }
        return .credits(answer)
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
    private static func refused(reason: String, refuse: @MainActor () async -> Void) async -> Step {
        DWLogger.log("PROFILE-WRITE fields refused reason=\(reason) source=editProfile")
        await refuse()
        return .refused
    }

    /// Which write a Save meets: the store's automatic write or the auto-publisher's attempt (whose fresh read
    /// runs before the store holds the write) is automatic; the store's change for the holder until its read back
    /// ended — the whole time the section says «Writing the change to the profile…» —, another coordinator
    /// write or another save still pending is the holder's.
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
        await step(
            writing: liveWritingSource(), clock: SystemProfileShieldedAddressClock(),
            actions: Actions(
                waiting: { [weak controller] waiting in
                    if waiting { controller?.showActivityIndicator() } else { controller?.hideActivityIndicator() }
                    controller?.view.isUserInteractionEnabled = !waiting
                    if waiting {
                        UIAccessibility.post(notification: .announcement,
                                             argument: ProfileShieldedAddressDisplay.Texts.updatingProfile)
                    }
                },
                refuse: { [weak controller] in await controller?.showProfileSaveRefusal() },
                creditGate: { [weak controller] in await controller?.confirmAgainstIdentityCredits() ?? .stop },
                savePending: { DWProfileUpdateCoordinator.shared.beginSavePending() },
                savePendingEnded: { DWProfileUpdateCoordinator.shared.endSavePending() }))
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
