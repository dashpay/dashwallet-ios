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

import Combine
import DashUIKit
import SwiftUI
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

// MARK: - DashUIKit navigation bar for UIKit screens

/// What a UIKit screen's DashUIKit bar shows. Change it at any time; the bar
/// redraws.
final class NavigationBarModel: ObservableObject {
    struct Item {
        let element: DashUIKit.NavigationBarElement
        let action: () -> Void
    }

    @Published var title: String?
    @Published var leading: Item?
    @Published var trailing: Item?

    init(title: String? = nil, leading: Item? = nil, trailing: Item? = nil) {
        self.title = title
        self.leading = leading
        self.trailing = trailing
    }

    /// `true` while the bar would show nothing. The installed bar then
    /// collapses to zero height instead of drawing an empty band.
    var isEmptyPublisher: AnyPublisher<Bool, Never> {
        $title.combineLatest($leading, $trailing)
            .map { $0.0 == nil && $0.1 == nil && $0.2 == nil }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }
}

extension UIViewController {
    /// Draws DashUIKit's `NavigationBar` at the top of a UIKit screen, under
    /// the status bar. The screen hides the system bar itself
    /// (`NavigationBarDisplayable.isNavigationBarHidden`).
    ///
    /// The bar's height is added to `additionalSafeAreaInsets.top`, so
    /// content laid out against the safe area, and scroll views that adjust
    /// their insets to it, start below the bar without new constraints.
    ///
    /// Call it after adding views that reach under the bar, such as a
    /// full-screen scroll view: the bar is drawn above them either way, but
    /// touches go to the subview added last. A view added to the screen
    /// later (a progress HUD) takes the bar's touches until
    /// `bringNavigationBarToFront()` is called.
    ///
    /// While the model has no title and no items the bar collapses to zero
    /// height, so a screen whose bar is empty (Backup Info in onboarding)
    /// keeps its full height.
    func installNavigationBar(_ model: NavigationBarModel, background: UIColor = .dw_secondaryBackground()) {
        let host = UIHostingController(rootView: UIKitNavigationBar(model: model))
        host.sizingOptions = .intrinsicContentSize
        // The bar sits inside the safe area it adds; ignoring it keeps the
        // bar from growing by its own height on every layout pass.
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false

        let container = NavigationBarContainerView(owner: self)
        container.translatesAutoresizingMaskIntoConstraints = false
        container.backgroundColor = background
        // Drawn above content that scrolls under the bar. Drawing only:
        // touches still go to whichever subview was added last.
        container.layer.zPosition = 1

        // The hairline the system bar drew under itself
        // (`shadowColor: .dw_separatorLine()`), the edge of content that
        // scrolls under the bar.
        let separator = UIView()
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.backgroundColor = .dw_separatorLine()
        separator.isUserInteractionEnabled = false

        addChild(host)
        container.addSubview(host.view)
        container.addSubview(separator)
        view.addSubview(container)
        host.didMove(toParent: self)
        container.observe(model)

        NSLayoutConstraint.activate([
            // The safe area includes the bar (see `NavigationBarContainerView`),
            // so the bar ends where the safe area starts.
            container.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            container.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            host.view.topAnchor.constraint(equalTo: container.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            separator.topAnchor.constraint(equalTo: container.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
        ])
    }

    /// Puts the installed bar back on top for touches, after a view that
    /// covers the screen (a progress HUD) was added above it. `zPosition`
    /// only keeps it drawn on top; hit testing still follows subview order.
    func bringNavigationBarToFront() {
        guard let container = view.subviews.last(where: { $0 is NavigationBarContainerView }) else { return }
        view.bringSubviewToFront(container)
    }
}

/// Keeps its owner's `additionalSafeAreaInsets.top` equal to its own height,
/// so the bar can grow with the text size.
private final class NavigationBarContainerView: UIView {
    private weak var owner: UIViewController?
    private var emptyObserver: AnyCancellable?
    private lazy var collapsedHeight = heightAnchor.constraint(equalToConstant: 0)

    init(owner: UIViewController) {
        self.owner = owner
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func observe(_ model: NavigationBarModel) {
        emptyObserver = model.isEmptyPublisher.sink { [weak self] isEmpty in
            guard let self else { return }
            self.isHidden = isEmpty
            self.collapsedHeight.isActive = isEmpty
            self.setNeedsLayout()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let owner, owner.additionalSafeAreaInsets.top != bounds.height else { return }
        owner.additionalSafeAreaInsets.top = bounds.height
    }
}

private struct UIKitNavigationBar: View {
    @ObservedObject var model: NavigationBarModel

    var body: some View {
        DashUIKit.NavigationBar(
            leading: {
                if let item = model.leading {
                    Self.button(for: item)
                }
            },
            central: {
                if let title = model.title {
                    Text(title)
                        .dashFont(.subheadMedium)
                        .foregroundColor(.dash.primaryText)
                        .accessibilityAddTraits(.isHeader)
                }
            },
            trailing: {
                if let item = model.trailing {
                    Self.button(for: item)
                }
            })
    }

    /// The element's button with the wallet's spoken label. DashUIKit's own
    /// label is read from its package bundle, which has no translations, so
    /// VoiceOver would say "Close" in every language.
    @ViewBuilder
    private static func button(for item: NavigationBarModel.Item) -> some View {
        if let label = accessibilityLabel(for: item.element) {
            item.element.button(action: item.action)
                .accessibilityLabel(Text(label))
        } else {
            item.element.button(action: item.action)
        }
    }

    /// `nil` keeps DashUIKit's label; no screen here uses those elements yet.
    private static func accessibilityLabel(for element: DashUIKit.NavigationBarElement) -> String? {
        switch element {
        case .back:
            return String(localized: "Back", comment: "Navigation bar: VoiceOver label of the back arrow, a verb: go to the previous screen.")
        case .close:
            return String(localized: "Close", comment: "Navigation bar: VoiceOver label of the X button that closes the screen.")
        case .plus, .info:
            return nil
        }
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
