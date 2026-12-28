//
//  Created by tkhp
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
import Combine
import AuthenticationServices

// MARK: - IntegrationViewController

final class IntegrationViewController: BaseViewController, NetworkReachabilityHandling {
    private var cancellableBag = Set<AnyCancellable>()
    /// Conform to NetworkReachabilityHandling
    var networkStatusDidChange: ((NetworkStatus) -> ())?
    var reachabilityObserver: Any!

    public var userSignedOutBlock: ((Bool) -> Void)?

    @IBOutlet var serviceNameLabel: UILabel!
    @IBOutlet var serviceNameIcon: UIImageView!
    @IBOutlet var balanceTitleLabel: UILabel!
    @IBOutlet var balanceView: BalanceView!
    @IBOutlet var tableView: UITableView!
    @IBOutlet var signInOutButton: UIButton!
    @IBOutlet var networkUnavailableView: UIView!
    @IBOutlet var networkUnavailableTitleLabel: UILabel!
    @IBOutlet var networkUnavailableSubtitleLabel: UILabel!
    @IBOutlet var mainContentView: UIView!
    @IBOutlet var lastKnownBalanceLabel: UILabel!

    internal var model: BaseIntegrationModel!

    private var isNeedToShowSignOutError = true
    private var authSession: ASWebAuthenticationSession? = nil

    @IBAction
    func signOutAction() {
        isNeedToShowSignOutError = false
        
        if model.isLoggedIn {
            model.logOut()
            onLogout()
        } else {
            initAuthentication(url: model.authenticationUrl)
        }
    }

    private func popIntegrationFlow() {
        if let userSignedOutBlock {
            userSignedOutBlock(isNeedToShowSignOutError)
            return
        }

        // Opened without a sign-out handler (from a home shortcut, or pushed
        // by the overview screen after linking): leave the screen anyway, or
        // it keeps showing an account that is no longer linked.
        guard let navigationController else { return }
        let showError = isNeedToShowSignOutError

        // As the root of a presented stack (home shortcut, after linking) there
        // is nothing to pop: close the stack instead.
        if navigationController.viewControllers.first === self, let presenting = navigationController.presentingViewController {
            presenting.dismiss(animated: true) {
                guard showError else { return }
                presenting.showAlert(with: String(localized: "Error", comment: ""),
                                     message: Coinbase.Error.userSessionRevoked.localizedDescription,
                                     presentingViewController: presenting)
            }
            return
        }

        navigationController.popViewController(animated: true)

        if showError {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak navigationController] in
                guard let presenter = navigationController?.topViewController else { return }
                presenter.showAlert(with: String(localized: "Error", comment: ""),
                                    message: Coinbase.Error.userSessionRevoked.localizedDescription,
                                    presentingViewController: presenter)
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        configureHierarchy()

        networkStatusDidChange = { [weak self] _ in
            self?.reloadView()
        }
        startNetworkMonitoring()
    }
    
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        configureModel()
        model.refresh()
    }
    
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        
        cancellableBag.removeAll()
        model.onFinish()
    }

    deinit {
        stopNetworkMonitoring()
    }

    class func controller(model: BaseIntegrationModel) -> IntegrationViewController {
        let vc = vc(IntegrationViewController.self, from: sb("BuySellPortal"))
        vc.model = model
        
        return vc
    }
}

extension IntegrationViewController {
    private func configureModel() {
        model.userDidChange = { [weak self] in
            self?.reloadView()
        }
        
        model.$isLoggedIn
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isLoggedIn in
                guard let strongSelf = self else { return }
                
                if strongSelf.model.shouldPopOnLogout && !isLoggedIn {
                    strongSelf.popIntegrationFlow()
                } else {
                    strongSelf.reloadView()
                }
            }
            .store(in: &cancellableBag)
        
        model.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let strongSelf = self else { return }
                
                if state == .loading {
                    UIView.animate(withDuration: 0.5,
                                   delay:0.0,
                                   options:[.allowUserInteraction, .curveEaseInOut, .autoreverse, .repeat],
                                   animations: { strongSelf.balanceTitleLabel.alpha = 0 },
                                   completion: nil)
                } else {
                    strongSelf.balanceTitleLabel.layer.removeAllAnimations()
                    strongSelf.balanceTitleLabel.alpha = 1
                }
                
                strongSelf.reloadView()
            }
            .store(in: &cancellableBag)
        
        NotificationCenter.default.publisher(for: NSNotification.Name.authURLReceived)
            .sink { [weak self] n in
                guard let url = n.object as? URL else { return }
                self?.handleCallbackURL(url: url)
            }
            .store(in: &cancellableBag)
    }

    private func reloadView() {
        let isOnline = networkStatus == .online
        lastKnownBalanceLabel.isHidden = (isOnline && model.state != .failed) || !model.isLoggedIn
        networkUnavailableView.isHidden = isOnline
        mainContentView.isHidden = !isOnline
        balanceView.dataSource = model
        balanceView.isHidden = !model.isLoggedIn
        balanceTitleLabel.isHidden = !model.isLoggedIn
        configureLogoutButton(isLoggedIn: model.isLoggedIn)
        tableView.reloadData()
    }
    
    private func setTableHeight() {
        var height: CGFloat = 0
        for section in 0..<tableView.numberOfSections {
            for row in 0..<tableView.numberOfRows(inSection: section) {
                let indexPath = IndexPath(row: row, section: section)
                height += tableView.delegate?.tableView?(tableView, heightForRowAt: indexPath) ?? 62.0
            }
        }
        
        tableView.heightAnchor.constraint(equalToConstant: height).isActive = true
        view.layoutIfNeeded()
    }
    
    private func configureLogoutButton(isLoggedIn: Bool) {
        if isLoggedIn {
            signInOutButton.setTitle(model.signOutTitle, for: .normal)
            signInOutButton.setTitleColor(.dw_label(), for: .normal)
            signInOutButton.backgroundColor = .dw_background()
            signInOutButton.setImage(UIImage(named: "logout"), for: .normal)
            signInOutButton.contentHorizontalAlignment = .left
        } else {
            signInOutButton.setTitle(model.signInTitle, for: .normal)
            signInOutButton.setTitleColor(UIColor(named: "DashBlueColor"), for: .normal)
            signInOutButton.backgroundColor = UIColor(named: "LightBlueButtonColor")
            signInOutButton.setImage(nil, for: .normal)
            signInOutButton.contentHorizontalAlignment = .center
        }
    }

    private func configureHierarchy() {
        view.backgroundColor = .dw_secondaryBackground()

        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.largeTitleDisplayMode = .never
        
        serviceNameLabel.text = model.service.title
        serviceNameIcon.image = UIImage(named: model.service.icon)

        lastKnownBalanceLabel.text = String(localized: "Last known balance",
            comment: "Label next to a Coinbase or Uphold balance that could not be updated; the amount shown may be out of date.")
        lastKnownBalanceLabel.isHidden = true
        networkUnavailableView.isHidden = true
        networkUnavailableTitleLabel.text = String(localized: "Network Unavailable",
            comment: "Error state title when the device has no internet connection (Send, Buy & Sell, Coinbase, DashPay).")
        networkUnavailableSubtitleLabel.text = String(localized: "Please check your network connection",
            comment: "Subtitle under 'Network Unavailable' when the device is offline (Coinbase, Uphold and other screens).")

        balanceTitleLabel.text = model.balanceTitle

        balanceView.dashSymbolColor = .dw_dashBlue()

        tableView.isScrollEnabled = false
        tableView.layer.cornerRadius = 10
        tableView.clipsToBounds = true
        tableView.backgroundColor = .dw_background()
        
        signInOutButton.titleLabel?.font = UIFont.dw_mediumFont(ofSize: 15)
        signInOutButton.layer.cornerRadius = 10

        reloadView()
        setTableHeight()
    }

    private func showError(_ error: LocalizedError) {
        let title = error.failureReason
        let message = error.localizedDescription
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        
        if let action = error.recoverySuggestion {
            let confirmAction = UIAlertAction(title: action, style: .default) { [weak self] _ in
                self?.model.handle(error: error)
            }
            alert.addAction(confirmAction)
        }

        let cancelAction = UIAlertAction(title: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."), style: .cancel)
        alert.addAction(cancelAction)
        present(alert, animated: true)
    }
}

// MARK: UITableViewDelegate, UITableViewDataSource

extension IntegrationViewController: UITableViewDelegate, UITableViewDataSource {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        model.items.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let isLastItem = indexPath.item == (model.items.count - 1)

        let cell = tableView.dequeueReusableCell(withIdentifier: "ItemCell", for: indexPath) as! ItemCell
        cell.update(with: model.items[indexPath.item], isLoggedIn: model.isLoggedIn)
        cell.separatorInset = .init(top: 0, left: isLastItem ? 2000 : 63, bottom: 0, right: 0)
        return cell
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        if model.items[indexPath.item].hasAdditionalInfo {
            return 90.0
        } else {
            return 62.0
        }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)

        let item = model.items[indexPath.item]

        if let error = model.validate(operation: item.type) {
            showError(error)
            return
        }
    
        if let vc = getViewControllerFor(operation: item.type) {
            navigationController?.pushViewController(vc, animated: true)
        }
    }
}

// MARK: - Authentication

extension IntegrationViewController: ASWebAuthenticationPresentationContextProviding {
    internal func initAuthentication(url: URL?) {
        // ASWebAuthenticationSession throws NSInvalidArgumentException ("unsupported scheme")
        // if the URL is not http/https. On mainnet the Uphold OAuth config (authorizeURLFormat /
        // clientID) can be empty in dev builds → an empty, scheme-less URL → crash. Guard the
        // scheme and fail gracefully instead of crashing.
        guard let url = url,
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            DWLogger.log("IntegrationViewController: auth URL missing or has unsupported scheme — integration not configured")
            return
        }

        signInOutButton.isUserInteractionEnabled = false

        // Starting iOS 14.5 `callbackURLScheme` is required to have the following format:
        // "The provided scheme is not valid. A scheme should not include special characters such as ":" or "/"."
        // See https://developer.apple.com/forums/thread/679251
        let callbackURLScheme = "dashwallet://".addingPercentEncoding(withAllowedCharacters: .urlHostAllowed)
        
        let completionHandler: (URL?, Error?) -> Void = { [weak self] callbackURL, error in
            guard let strongSelf = self else {
                return
            }

            if let callbackURL = callbackURL {
                strongSelf.handleCallbackURL(url: callbackURL)
            }
            
            strongSelf.signInOutButton.isUserInteractionEnabled = true
        }
        
        let authenticationSession = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackURLScheme, completionHandler: completionHandler)
        
        authenticationSession.presentationContextProvider = self
        authenticationSession.start()
        self.authSession = authenticationSession
    }
    
    private func handleCallbackURL(url: URL) {
        guard model.isValidCallbackUrl(url: url) else {
            return
        }

        self.authSession = nil
        model.logIn(callbackUrl: url)
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        self.view.window!
    }
}

// MARK: - Service Routing

extension IntegrationViewController {
    private func getViewControllerFor(operation: IntegrationItemType) -> UIViewController? {
        switch model.service {
        case .coinbase:
            return getCoinbaseVcFor(operation: operation)
        case .uphold:
            return getUpholdVcFor(operation: operation)
        default:
            return nil
        }
    }
    
    private func onLogout() {
        if model.service == .uphold {
            onUpholdLogout()
        }
    }
}

// MARK: - ItemCellDataProvider

protocol ItemCellDataProvider {
    var icon: String { get }
    var title: String { get }
    var description: String { get }
    var alwaysEnabled: Bool { get }
    var hasAdditionalInfo: Bool { get }
}

// MARK: - ItemCell

final class ItemCell: UITableViewCell {
    @IBOutlet var iconView: UIImageView!
    @IBOutlet var nameLabel: UILabel!
    @IBOutlet var secondaryLabel: UILabel!
    // The additional info view is pre-set to "Powered by Topper" for now.
    @IBOutlet var additionalInfoView: UIView!
    @IBOutlet var additionalInfoLabel: UILabel!

    fileprivate func update(with item: ItemCellDataProvider, isLoggedIn: Bool) {
        iconView.image = .init(named: isLoggedIn || item.alwaysEnabled ? item.icon : item.icon + ".disabled")
        nameLabel.text = item.title
        secondaryLabel.text = item.description
        additionalInfoView.isHidden = !item.hasAdditionalInfo
    }

    override func awakeFromNib() {
        super.awakeFromNib()

        contentView.backgroundColor = .dw_background()
        additionalInfoLabel.text = String(localized: "Powered by Topper", comment: "Topper screen: note naming the company that provides the service. Topper is a company name.")
    }
}

// MARK: - Notifications

extension Notification.Name {
    static let authURLReceived: Notification.Name = .init(rawValue: "DWAuthURLNotification")
}


@objc extension NSNotification {
    public static let authURLReceived = Notification.Name.authURLReceived
}
