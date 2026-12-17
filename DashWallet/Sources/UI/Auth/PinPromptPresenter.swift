//
//  PinPromptPresenter.swift
//  DashWallet
//
//  Presents `PinPromptView` over the top-most view controller from any
//  context — the auth gate is invoked from ObjC completion facades and
//  async Swift alike, none of which own a presentation anchor.
//
//  If no anchor can be resolved (app backgrounded, no key window), the
//  prompt resolves `.failed` immediately rather than hanging silently —
//  the failure mode that motivated the pod-era 120 s watchdog.
//

import SwiftUI

@MainActor
enum PinPromptPresenter {
    private static let logger = AppLogger(category: "pin-prompt")

    /// Owns only this request's cancellation, so a timed-out gate never
    /// dismisses another caller's prompt.
    @MainActor private final class PendingPrompt {
        var cancel: (() -> Void)?
    }

    /// Present the PIN modal and resume once with the user's outcome.
    ///
    /// `anchor` is the controller to present from when the caller knows it —
    /// the lock screen, whose window sits over the app window this would
    /// otherwise pick, so the prompt would open out of sight behind it.
    static func present(service: AuthenticationServiceProtocol = AuthenticationService.shared,
                        anchor anchorOverride: UIViewController? = nil) async -> PinPromptResult {
        guard !Task.isCancelled else { return .cancelled }
        guard let anchor = anchorOverride ?? topPresentedController() else {
            logger.error("🔐 PINPROMPT :: no presentation anchor — resolving .failed")
            return .failed
        }

        let pending = PendingPrompt()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                var didResume = false
                var hostRef: UIViewController?
                @MainActor func resume(_ result: PinPromptResult) {
                    guard !didResume else { return }
                    didResume = true
                    pending.cancel = nil
                    // Dismiss the modal WE presented, addressed directly. Never
                    // route the dismissal through the original anchor: flows
                    // like the marketplace sheets dismiss themselves right after
                    // starting the gate, and a deallocated anchor used to leave
                    // the PIN card frozen on screen after a successful entry.
                    if let hostRef, hostRef.presentingViewController != nil {
                        hostRef.dismiss(animated: true) { continuation.resume(returning: result) }
                    } else {
                        continuation.resume(returning: result)
                    }
                }

                let viewModel = PinPromptViewModel(service: service) { result in
                    resume(result)
                }
                guard !didResume else { return }
                pending.cancel = { viewModel.cancel() }
                if Task.isCancelled {
                    viewModel.cancel()
                    return
                }
                let host = UIHostingController(rootView: PinPromptView(viewModel: viewModel))
                hostRef = host
                host.modalPresentationStyle = .overFullScreen
                host.modalTransitionStyle = .crossDissolve
                // Transparent so the SwiftUI dimmed backdrop is the only overlay
                // and the send screen stays visible behind the card.
                host.view.backgroundColor = .clear

                // A presentation can land AFTER the gate already resolved
                // (UIKit queues it behind an in-flight sheet dismissal). Tear
                // the late modal down from the presentation completion, or it
                // sits orphaned on screen swallowing PIN digits forever.
                @MainActor func present(from presenter: UIViewController) {
                    presenter.present(host, animated: true) {
                        if didResume {
                            host.dismiss(animated: false)
                        }
                    }
                }
                present(from: anchor)

                // UIKit can reject a presentation without calling a completion
                // handler (for example when a SwiftUI sheet is being replaced —
                // exactly what happens when the flow that asked for this gate
                // dismissed its own sheet as it started). Verify the modal
                // actually landed; re-anchor once on the post-dismissal top
                // controller before giving up, and never leak the continuation.
                @MainActor func verifyPresented(retriesLeft: Int) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        guard !didResume else { return }
                        if host.presentingViewController != nil, host.viewIfLoaded?.window != nil {
                            return
                        }
                        guard retriesLeft > 0,
                              host.presentingViewController == nil,
                              let retryAnchor = anchorOverride ?? topPresentedController() else {
                            logger.error("🔐 PINPROMPT :: presentation rejected — resolving .failed")
                            resume(.failed)
                            return
                        }
                        logger.warning("🔐 PINPROMPT :: presentation rejected — retrying on a fresh anchor")
                        present(from: retryAnchor)
                        verifyPresented(retriesLeft: retriesLeft - 1)
                    }
                }
                verifyPresented(retriesLeft: 1)
            }
        } onCancel: {
            Task { @MainActor in pending.cancel?() }
        }
    }

    /// The controller a modal should be presented from: the top of the key
    /// window's presentation stack. Also used for a payment outcome whose own
    /// screen is gone.
    static func topPresentedController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }

        // AppDelegate keeps the app window (SceneDelegate forwards to it), and
        // the PIN lock window is a separate window in the same scene. After
        // the lock-window handoff, neither the app window nor the
        // formerly-key lock window is guaranteed to be returned by the
        // foreground-scene-only path. Include all three sources and validate
        // attachment below.
        //
        // Keep the app window first. While a SwiftUI text field resigns first
        // responder, a transient keyboard window can briefly become key;
        // presenting from it produces a detached hosting controller.
        var windows: [UIWindow] = []
        if let appWindow = UIApplication.shared.delegate?.window ?? nil {
            windows.append(appWindow)
        }
        windows.append(contentsOf: scenes.flatMap(\.windows))
        // TODO(scene-lifecycle): `UIApplication.windows` is deprecated for
        // scene-based apps and should now add nothing the two sources above
        // miss; drop it once PIN prompts are verified without it.
        windows.append(contentsOf: UIApplication.shared.windows)

        var seen = Set<ObjectIdentifier>()
        for window in windows where seen.insert(ObjectIdentifier(window)).inserted {
            guard !window.isHidden,
                  window.alpha > 0,
                  window.windowLevel == .normal,
                  let root = window.rootViewController
            else {
                continue
            }

            if let anchor = attachedTopController(from: root, in: window) {
                return anchor
            }

            // Defensive compatibility path for custom containers that do not
            // expose their current controller through `children`. It is still
            // safe because we require the resolved view to be attached to the
            // exact candidate window and reject dismissing controllers.
            let fallback = root.topController()
            if fallback.viewIfLoaded?.window === window,
               !fallback.isBeingDismissed {
                return fallback
            }
        }

        let appWindow = (UIApplication.shared.delegate?.window ?? nil) == nil ? "nil" : "set"
        logger.error(
            "🔐 PINPROMPT :: anchor scan exhausted — windows=\(windows.count) scenes=\(scenes.count) appWindow=\(appWindow, privacy: .public)")
        return nil
    }

    /// Walk only the visible, attached presentation/container path. The
    /// generic `topController()` intentionally follows every
    /// `presentedViewController`, including a SwiftUI presentation host that
    /// is already being removed. Such a controller is not a valid presenter.
    private static func attachedTopController(
        from controller: UIViewController,
        in window: UIWindow
    ) -> UIViewController? {
        guard !controller.isBeingDismissed else {
            return nil
        }

        // Permit an unloaded container while walking down to its visible
        // child, but reject a controller that is attached elsewhere.
        if let attachedWindow = controller.viewIfLoaded?.window,
           attachedWindow !== window {
            return nil
        }

        if let presented = controller.presentedViewController,
           let top = attachedTopController(from: presented, in: window) {
            return top
        }

        if let tab = controller as? UITabBarController,
           let selected = tab.selectedViewController,
           let top = attachedTopController(from: selected, in: window) {
            return top
        }

        if let navigation = controller as? UINavigationController,
           let visible = navigation.visibleViewController,
           let top = attachedTopController(from: visible, in: window) {
            return top
        }

        if let split = controller as? UISplitViewController {
            for child in split.viewControllers.reversed() {
                if let top = attachedTopController(from: child, in: window) {
                    return top
                }
            }
        }

        // DWInitialViewController and SwiftUI presentation hosts are custom
        // containers. Following generic children is what reaches the visible
        // Send confirmation sheet instead of stopping at the app root.
        for child in controller.children.reversed() {
            if let top = attachedTopController(from: child, in: window) {
                return top
            }
        }

        guard controller.viewIfLoaded?.window === window else { return nil }
        return controller
    }
}
