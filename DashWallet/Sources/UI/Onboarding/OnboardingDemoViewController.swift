//
//  Created by Dash Core Group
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

import UIKit

/// The mini wallet behind the onboarding carousel: the app's own root over
/// stub models, laid out at full screen size and scaled down into a device
/// bezel, which plays a part of the app for each page.
///
/// It stays UIKit: the demo is the real UIKit app, and its modal screens are
/// embedded here by hand, since UIKit would present them outside the scaled
/// view (see `DWDemoDelegate`).
final class OnboardingDemoViewController: UIViewController {
    /// Called with `false` while the demo plays a page's animation, and with
    /// `true` once it is done: the carousel waits for it.
    var onInteractionChange: ((Bool) -> Void)?

    private static let animationDuration: TimeInterval = 0.25
    private static let scale: CGFloat = 0.5

    private let miniWalletView = UIView()
    private let bezelImageView = UIImageView()
    private let rootController = DWDemoAppRootViewController()
    private lazy var demoNavigationController = BaseNavigationController(rootViewController: rootController)

    private weak var modalDimmingView: UIView?
    private weak var modalContainerView: UIView?
    private weak var modalPresentingController: UIViewController?

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false

        miniWalletView.backgroundColor = .black
        miniWalletView.clipsToBounds = true
        miniWalletView.layer.cornerRadius = 32
        view.addSubview(miniWalletView)

        bezelImageView.image = Self.bezelImageForCurrentDevice()
        bezelImageView.contentMode = .scaleAspectFit
        view.addSubview(bezelImageView)

        rootController.demoDelegate = self
        rootController.setLaunchingAsDeferredController()
        dw_embedChild(demoNavigationController, inContainer: miniWalletView)
    }

    // Before the children lay out, so the demo app lays out at its final
    // size and safe area.
    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()

        // The mini wallet is laid out as a full screen, then scaled to half
        // and moved up, so the app inside lays out as on a real screen.
        let height = view.bounds.height
        let width = view.bounds.width
        let ratio = bezelImageView.image.map { $0.size.width / $0.size.height } ?? 1
        let offset = (height - height * Self.scale) / 2

        miniWalletView.transform = .identity
        miniWalletView.bounds = CGRect(x: 0, y: 0, width: min(height * ratio, width), height: height)
        miniWalletView.center = CGPoint(x: width / 2, y: height / 2)
        miniWalletView.transform = CGAffineTransform(scaleX: Self.scale, y: Self.scale).translatedBy(x: 0, y: -offset)

        bezelImageView.transform = .identity
        bezelImageView.frame = miniWalletView.frame.insetBy(dx: -14, dy: -10)
        bezelImageView.transform = Self.transform(for: UIDevice.current.orientation)

        // Scaled, the mini wallet loses the safe area its children lay out
        // by: give it the screen's back, a little lower at the top.
        var insets = view.safeAreaInsets
        insets.top += insets.bottom > 0 ? 10 : 30
        demoNavigationController.additionalSafeAreaInsets = insets
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate { [weak self] _ in
            self?.bezelImageView.transform = Self.transform(for: UIDevice.current.orientation)
        }
    }

    // MARK: Pages

    /// Plays the part of the app for a carousel page: the home screen, the
    /// payments screen, then the advanced security settings.
    func show(page: Int) {
        let navigation = demoNavigationController

        switch page {
        case 0:
            onInteractionChange?(false)
            navigation.popToRootViewController(animated: true)
            dismissModalController { [weak self] in self?.releaseInteraction() }
            rootController.closePaymentsScreen()

        case 1:
            navigation.popToRootViewController(animated: true)
            // The Send screen arrives through `presentModalController`,
            // which hands interaction back once it is in. Presented once: it
            // stays in while this page is up.
            if modalPresentingController == nil {
                onInteractionChange?(false)
                rootController.openPaymentsScreen()
            }

        default:
            onInteractionChange?(false)
            if navigation.viewControllers.count == 1 {
                navigation.pushViewController(AdvancedSecurityHostingController.demo(), animated: true)
            }
            dismissModalController { [weak self] in self?.releaseInteraction() }
        }
    }

    // MARK: Private

    /// Hands the carousel back once the navigation transition a page started
    /// is over: a push or pop begun during another one is lost.
    private func releaseInteraction() {
        guard let coordinator = demoNavigationController.transitionCoordinator else {
            onInteractionChange?(true)
            return
        }
        let queued = coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            self?.onInteractionChange?(true)
        }
        // Refused, the completion never runs: the carousel must not stay held.
        if !queued { onInteractionChange?(true) }
    }

    private func dismissModalController(completion: @escaping () -> Void) {
        // Take the overlay up now: whatever is presented during the fade is
        // not this dismissal's to remove.
        let dimmingView = modalDimmingView
        let containerView = modalContainerView
        let controller = modalPresentingController
        modalDimmingView = nil
        modalContainerView = nil
        modalPresentingController = nil

        UIView.animate(withDuration: Self.animationDuration / 2) {
            dimmingView?.alpha = 0
            containerView?.alpha = 0
        } completion: { _ in
            dimmingView?.removeFromSuperview()
            containerView?.removeFromSuperview()
            controller?.dw_detachFromParent()
            completion()
        }
    }

    private static func bezelImageForCurrentDevice() -> UIImage? {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            return UIImage(named: "iphone_bezel")
        }
        let screen = UIScreen.main.bounds.size
        switch max(screen.width, screen.height) {
        case 1194: return UIImage(named: "ipad_pro_11_bezel")
        case 1366: return UIImage(named: "ipad_pro_12_bezel")
        default: return UIImage(named: "ipad_regular_bezel")
        }
    }

    private static func transform(for orientation: UIDeviceOrientation) -> CGAffineTransform {
        switch orientation {
        case .portraitUpsideDown: return CGAffineTransform(rotationAngle: .pi)
        case .landscapeLeft: return CGAffineTransform(rotationAngle: .pi * 3 / 2)
        case .landscapeRight: return CGAffineTransform(rotationAngle: .pi / 2)
        default: return .identity
        }
    }
}

// MARK: - DWDemoDelegate

extension OnboardingDemoViewController: DWDemoDelegate {
    /// Slides a screen the demo presents up over the mini wallet, inside it.
    func presentModalController(_ controller: UIViewController, sender: UIViewController) {
        let parentView = miniWalletView

        let dimmingView = UIView(frame: parentView.bounds)
        dimmingView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dimmingView.backgroundColor = .dw_modalDimming()
        parentView.addSubview(dimmingView)
        modalDimmingView = dimmingView

        // Pinned to the mini wallet, so it follows a resize while open, and
        // slid up by a transform.
        let containerView = UIView()
        parentView.dw_embedSubview(containerView)
        modalContainerView = containerView

        dw_embedChild(controller, inContainer: containerView)
        controller.additionalSafeAreaInsets = rootController.view.safeAreaInsets
        modalPresentingController = controller

        containerView.transform = CGAffineTransform(translationX: 0, y: parentView.bounds.height)
        UIView.animate(withDuration: Self.animationDuration) {
            containerView.transform = .identity
        } completion: { [weak self] _ in
            self?.releaseInteraction()
        }
    }
}
