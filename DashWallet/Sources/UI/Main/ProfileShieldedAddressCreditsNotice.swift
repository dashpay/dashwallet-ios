//
//  ProfileShieldedAddressCreditsNotice.swift
//  DashWallet
//
//  The one message of the automatic publish: when Platform refused
//  to add the shielded address because the identity's credits do not cover it,
//  it is shown once on the screen the holder sees, while the app is active and
//  unlocked. It does not navigate; OK clears it.
//

import Combine
import DashUIKit
import SwiftUI
import UIKit

/// The credits message: a warning dialog with one paragraph and OK.
struct ProfileShieldedAddressCreditsDialog: View {
    static var heading: String {
        String(localized: "Shielded address not added", comment: "Profile shielded address")
    }

    static var paragraph: String {
        // swiftlint:disable:next line_length
        String(localized: "Your identity's credits don't cover adding your shielded address to your profile. Add credits with Top Up in My Profile, then tap Publish there.",
               comment: "Profile shielded address")
    }

    let onOK: () -> Void

    var body: some View {
        DashUIKit.ModalDialog(
            icon: .warning,
            heading: Self.heading,
            paragraphs: [Self.paragraph],
            primaryAction: .init(title: String(localized: "OK", comment: ""), handler: onOK))
            .padding(.horizontal, 20)
            .accessibilityIdentifier("profile_shielded_credits_dialog")
    }
}

/// Shows the auto-publisher's pending credits message once: when it arrives, when the app becomes active, when
/// the lock screen goes, and every `retryDelay` while it is due, so a dialog that could not be shown or went away
/// without OK is shown again. Owned by the app's main tab bar for its lifetime; the message itself is the
/// auto-publisher's, so a new owner still finds it pending.
@MainActor
final class ProfileShieldedAddressCreditsNotice {
    struct Environment {
        let isActive: @MainActor () -> Bool
        let isLocked: @MainActor () -> Bool
        /// Shows the dialog on the visible screen and returns what holds it, which lives only while it is shown;
        /// nil when there is no screen to show it on now. The argument is OK's action.
        let present: @MainActor (@escaping @MainActor () -> Void) -> AnyObject?
    }

    /// How long a message that could not be shown waits before the next try.
    static let retryDelay: TimeInterval = 2

    private let autoPublisher: ProfileShieldedAddressAutoPublisher
    private let environment: Environment
    private let clock: ProfileShieldedAddressClock
    private let log: (String) -> Void
    /// The dialog on screen; it goes when OK dismisses it, or when UIKit dropped or tore it down.
    private weak var dialog: AnyObject?
    private var wasShown = false
    private var retry: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(autoPublisher: ProfileShieldedAddressAutoPublisher, environment: Environment,
         notificationCenter: NotificationCenter = .default, clock: ProfileShieldedAddressClock? = nil,
         log: @escaping (String) -> Void = { DWLogger.log($0) }) {
        self.autoPublisher = autoPublisher
        self.environment = environment
        self.clock = clock ?? SystemProfileShieldedAddressClock()
        self.log = log
        let check: () -> Void = { [weak self] in Task { @MainActor in self?.showIfDue() } }
        autoPublisher.$isCreditsMessagePending.filter { $0 }.sink { _ in check() }.store(in: &cancellables)
        for name in [UIApplication.didBecomeActiveNotification, Notification.Name("DWAppDidUnlockNotification")] {
            notificationCenter.publisher(for: name).sink { _ in check() }.store(in: &cancellables)
        }
    }

    private func showIfDue() {
        guard autoPublisher.isCreditsMessagePending else { return }
        // While the message is pending it is looked at again after every delay: its scope may come back while no
        // other event checks it, and a dialog that is up may still go without OK.
        defer { scheduleRetry() }
        guard autoPublisher.isCreditsMessageDue else { return }
        guard dialog == nil else { return }
        if wasShown {
            wasShown = false
            log("AUTO-PUBLISH creditsMessage notShown reason=gone")
        }
        guard environment.isActive(), !environment.isLocked() else { return }
        let shownFor = autoPublisher.creditsMessageScope
        dialog = environment.present { [weak self] in
            self?.wasShown = false
            self?.autoPublisher.creditsMessageShown(for: shownFor)
        }
        if dialog != nil {
            wasShown = true
            log("AUTO-PUBLISH creditsMessage shown")
        }
    }

    /// One look again after `retryDelay`: a message still due is shown when no dialog holds it by then.
    private func scheduleRetry() {
        guard retry == nil else { return }
        retry = Task { @MainActor [weak self, clock] in
            await clock.sleep(seconds: Self.retryDelay)
            guard let self else { return }
            self.retry = nil
            self.showIfDue()
        }
    }
}

extension ProfileShieldedAddressCreditsNotice.Environment {
    /// The app's state and lock screen, and the topmost controller of `window`'s root.
    static func live(window: @escaping @MainActor () -> UIWindow?) -> Self {
        Self(
            isActive: { UIApplication.shared.applicationState == .active },
            isLocked: { WalletLifecycleOverlayPresenter.shared.lockScreenVisible },
            present: { onOK in
                guard var top = window()?.rootViewController else { return nil }
                while let presented = top.presentedViewController, !presented.isBeingDismissed {
                    top = presented
                }
                // UIKit drops a present onto a controller that is moving or still presents one being dismissed.
                guard top.transitionCoordinator == nil, !top.isBeingPresented, !top.isBeingDismissed,
                      top.presentedViewController == nil else { return nil }
                return top.showModalDialog(dialog: ProfileShieldedAddressCreditsDialog { [weak top] in
                    top?.dismiss(animated: true)
                    onOK()
                })
            })
    }
}

#Preview("Shown") {
    ProfileShieldedAddressCreditsDialog(onOK: {})
}

#Preview("Shown, dark") {
    ProfileShieldedAddressCreditsDialog(onOK: {})
        .preferredColorScheme(.dark)
}

#Preview("Shown, largest text") {
    ProfileShieldedAddressCreditsDialog(onOK: {})
        .dynamicTypeSize(.accessibility5)
}
