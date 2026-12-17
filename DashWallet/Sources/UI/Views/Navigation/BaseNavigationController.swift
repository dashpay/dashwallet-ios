//
//  Created by Pavel Tikhonenko
//  Copyright © 2022 Dash Core Group. All rights reserved.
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

// MARK: - NavigationStackControllable

protocol NavigationStackControllable: UIViewController {
    func shouldPopViewController() -> Bool
}

extension NavigationStackControllable {
    func shouldPopViewController() -> Bool { true }
}

// MARK: - NavigationBarStyleable

protocol NavigationBarStyleable: UIViewController {
    var backButtonTintColor: UIColor { get }
    var prefersLargeTitles: Bool { get }
    var largeTitleDisplayMode: UINavigationItem.LargeTitleDisplayMode { get }
}

extension NavigationBarStyleable {
    var backButtonTintColor: UIColor { .dw_label() }
    var prefersLargeTitles: Bool { false }
    var largeTitleDisplayMode: UINavigationItem.LargeTitleDisplayMode { .automatic }
}


// MARK: - NavigationBarDisplayable

protocol NavigationBarDisplayable: UIViewController {
    var isBackButtonHidden: Bool { get }
    var isNavigationBarHidden: Bool { get }
}

// MARK: - NavigationFullscreenable

@objc(DWNavigationFullscreenable)
protocol NavigationFullscreenable: AnyObject {
    var requiresNoNavigationBar: Bool { get }
}

extension NavigationBarDisplayable {
    var isBackButtonHidden: Bool { false }
    var isNavigationBarHidden: Bool { false }
}

// MARK: - BaseNavigationController

@objc(DWNavigationController)
class BaseNavigationController: UINavigationController {
    private weak var _delegate: UINavigationControllerDelegate?
    override weak var delegate: UINavigationControllerDelegate? {
        set {
            _delegate = newValue
        }
        get {
            _delegate
        }
    }

    private var isPushAnimationInProgress = false

    override init(rootViewController: UIViewController) {
        super.init(rootViewController: rootViewController)
    }

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
    }

    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @IBAction
    func cancelButtonAction() {
        dismiss(animated: true)
    }

    @objc
    public func setCancelButtonHidden(_ hidden: Bool) {
        let cancelButton = UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancelButtonAction))
        topViewController?.navigationItem.rightBarButtonItem = cancelButton
    }

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (_delegate?.responds(to: aSelector!) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if _delegate?.responds(to: aSelector!) ?? false {
            return _delegate
        } else {
            return super.forwardingTarget(for: aSelector)
        }
    }

    override func pushViewController(_ viewController: UIViewController, animated: Bool) {
        isPushAnimationInProgress = true

        if !viewControllers.isEmpty {
            hideTabBar(on: viewController)
        }
        super.pushViewController(viewController, animated: animated)
    }

    override func setViewControllers(_ viewControllers: [UIViewController], animated: Bool) {
        viewControllers.dropFirst().forEach(hideTabBar(on:))
        super.setViewControllers(viewControllers, animated: animated)
    }

    /// Only a tab's root screen shows the tab bar: every screen stacked on it
    /// hides the bar, whether or not it sets `hidesBottomBarWhenPushed` itself.
    private func hideTabBar(on viewController: UIViewController) {
        viewController.hidesBottomBarWhenPushed = true
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        super.delegate = self

        interactivePopGestureRecognizer?.delegate = self
        navigationBar.tintColor = .black
        view.backgroundColor = .dw_secondaryBackground()
        navigationBar.applyOpaqueAppearance(with: .dw_secondaryBackground(), shadowColor: .dw_separatorLine())
    }
}

// MARK: Actions

extension BaseNavigationController {
    @objc
    func backButtonAction() {
        guard let topViewController = topViewController as? NavigationStackControllable else {
            popViewController(animated: true)
            return
        }

        if topViewController.shouldPopViewController() {
            popViewController(animated: true)
        }
    }
}

// MARK: UINavigationControllerDelegate

extension BaseNavigationController: UINavigationControllerDelegate {

    func navigationController(_ navigationController: UINavigationController,
                              willShow viewController: UIViewController,
                              animated: Bool) {
        var hideBackButton = viewController == navigationController.viewControllers.first
        var hideNavigationBar = false
        var backButtonTintColor = UIColor.dw_label()
        var prefersLargeTitles = false
        var largeTitleDisplayMode = UINavigationItem.LargeTitleDisplayMode.automatic;

        if let viewController = viewController as? NavigationBarDisplayable {
            hideBackButton = viewController.isBackButtonHidden
            hideNavigationBar = viewController.isNavigationBarHidden
        } else if let vc = viewController as? NavigationFullscreenable {
            hideNavigationBar = vc.requiresNoNavigationBar
        }

        if let viewController = viewController as? NavigationBarStyleable {
            backButtonTintColor = viewController.backButtonTintColor
            prefersLargeTitles = viewController.prefersLargeTitles
            largeTitleDisplayMode = viewController.largeTitleDisplayMode
        }

        delegate?.navigationController?(navigationController, willShow: viewController, animated: animated)

        if !hideBackButton && viewController.navigationItem.leftBarButtonItem == nil {
            let backButton = UIButton(type: .custom)
            backButton.frame = .init(x: 0, y: 0, width: 30, height: 30)
            backButton.setImage(UIImage(systemName: "arrow.backward"), for: .normal)
            backButton.tintColor = backButtonTintColor
            backButton.addTarget(self, action: #selector(backButtonAction), for: .touchUpInside)
            let item = UIBarButtonItem(customView: backButton)

            viewController.navigationItem.leftBarButtonItem = item
            viewController.navigationItem.leftItemsSupplementBackButton = false
        }

        viewController.navigationItem.hidesBackButton = true

        if let vc = viewController as? NavigationBarAppearanceCustomizable {
            vc.setNavigationBarAppearance()
        }

        navigationController.setNavigationBarHidden(hideNavigationBar, animated: animated)
        navigationController.navigationBar.prefersLargeTitles = prefersLargeTitles

        viewController.navigationItem.largeTitleDisplayMode = largeTitleDisplayMode
    }

    func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
        
        // Recheck the back button since navigationController.viewControllers might have changed
        var hideBackButton = viewController == navigationController.viewControllers.first
        
        if let viewController = viewController as? NavigationBarDisplayable {
            hideBackButton = viewController.isBackButtonHidden
        }
        
        if hideBackButton {
            viewController.navigationItem.leftBarButtonItem = nil
        }
        
        isPushAnimationInProgress = false

        if let vc = viewController as? NavigationBarAppearanceCustomizable {
            vc.setNavigationBarAppearance()
        }
    }
}

extension UINavigationController {
    var previousController: UIViewController? {
        viewControllers.count > 1 ? viewControllers[viewControllers.count - 2] : nil
    }

    func controller(before controller: UIViewController) -> UIViewController? {
        guard let index = viewControllers.firstIndex(of: controller), index >= 1 else { return nil }
        return viewControllers[index - 1]
    }

    func controller<T>(by type: T.Type) -> UIViewController? {
        viewControllers.first(where: { $0 is T })
    }
    
    /// Replaces the last `n` controllers with `controller`, dropping the whole
    /// stack when `n` exceeds it. Callers count the screens their own flow
    /// pushed, but the same screen can be reached with a shallower stack,
    /// and `removeLast` traps rather than throwing when `n` is too large.
    func replaceLast(_ n: Int = 1, with controller: UIViewController, animated: Bool = true) {
        var viewControllers = viewControllers
        viewControllers.removeLast(min(n, viewControllers.count))
        viewControllers.append(controller)
        setViewControllers(viewControllers, animated: animated)
    }
    
    func popToViewController<T>(ofType type: T.Type, animated: Bool) {
        if let controller = controller(by: type) {
            popToViewController(controller, animated: animated)
        }
    }

    /// Pops the top page once anything presented over the stack (an alert,
    /// a confirmation dialog) has gone, so the pop never starts while that
    /// presentation is still being dismissed.
    func popAfterPresentationEnds(animated: Bool = true) {
        guard let presented = presentedViewController else {
            popViewController(animated: animated)
            return
        }
        if presented.isBeingDismissed, let coordinator = presented.transitionCoordinator {
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                self?.popViewController(animated: animated)
            }
        } else {
            dismiss(animated: animated) { [weak self] in
                self?.popViewController(animated: animated)
            }
        }
    }
}

extension UIViewController {
    var previousControllerOnNavigationStack: UIViewController? {
        navigationController?.controller(before: self)
    }
}

// MARK: - BaseNavigationController + UIGestureRecognizerDelegate

extension BaseNavigationController: UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer == interactivePopGestureRecognizer else {
            return true
        }

        return viewControllers.count > 1 && isPushAnimationInProgress == false
    }
}

// MARK: After the running transition

extension UINavigationController {
    /// Runs `body` once the transition this navigation controller is running, if any, has ended.
    ///
    /// A screen that dismisses itself (an animated pop) and then hands over to the caller leaves
    /// that pop running. A tab switch, a pop to the root or a dismissal of this navigation
    /// controller asked for meanwhile can be lost, so the caller waits here first. The check runs
    /// on the next turn of the run loop, because the dismissal may only start there. When no
    /// transition is running, or its completion cannot be registered, `body` runs at once.
    func afterCurrentTransition(_ body: @escaping () -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let coordinator = self?.transitionCoordinator,
                  coordinator.animate(alongsideTransition: nil, completion: { _ in body() }) else {
                body()
                return
            }
        }
    }
}
