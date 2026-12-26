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

import AuthenticationServices
import SwiftUI
import UIKit
import CoreLocation
import Combine

// MARK: - BuySellPortalViewController

@objc
final class BuySellPortalViewController: UIViewController, NavigationBarDisplayable {
    var isNavigationBarHidden: Bool { true }
    private var model = BuySellPortalModel()
    private let topperViewModel = TopperViewModel.shared
    private var locationRequested = false
    
    @objc var showCloseButton = false
    
    func shouldPopViewController() -> Bool {
        if navigationController?.viewControllers.first == self {
            dismiss(animated: true)
            return false
        }
        return true
    }
    
    func closeAction() {
        dismiss(animated: true)
    }
    
    @objc
    func upholdAction() {
        let vc = IntegrationViewController.controller(model: UpholdPortalModel())
        navigationController?.pushViewController(vc, animated: true)
    }
    
    @objc
    func coinbaseAction() {
        Task {
            if !DWLocationManager.shared.isAuthorized {
                requestLocation()
                return
            }
            
            if DWLocationManager.shared.currentLocation == nil {
                self.locationRequested = true
                return
            }
            
            if await isGeoblocked() {
                informGeoblocked()
                return
            }
            
            navigateToCoinbase()
        }
    }
    
    func navigateToCoinbase() {
        if Coinbase.shared.isAuthorized {
            let vc = IntegrationViewController.controller(model: CoinbaseEntryPointModel())
            vc.userSignedOutBlock = { [weak self] isNeedToShowSignOutError in
                guard let self else { return }
                
                self.navigationController!.popToViewController(self, animated: true)
                
                if isNeedToShowSignOutError {
                    DispatchQueue.main.asyncAfter(deadline: DispatchTime.now().advanced(by: .milliseconds(500))) {
                        self.showAlert(with: String(localized: "Error", comment: "Title of an error alert. Noun."),
                                       message: Coinbase.Error.userSessionRevoked.localizedDescription,
                                       presentingViewController: self)
                    }
                }
            }
            navigationController?.pushViewController(vc, animated: true)
        } else {
            let vc = ServiceOverviewViewController.controller()
            navigationController?.pushViewController(vc, animated: true)
        }
    }
    
    @objc
    func topperAction() {
        let walletName = Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String ?? "Dash Wallet"
        let urlString = topperViewModel.topperBuyUrl(walletName: walletName)
        if let url = URL(string: urlString) {
            let safariViewController = SFSafariViewController.dw_controller(with: url)
            present(safariViewController, animated: true)
        }
    }
    
    func mayaAction() {
        // UIHostingController hides the UIKit navigation bar when pushed directly,
        // so a thin UIViewController wrapper is required for BaseNavigationController
        // to provide its custom back button.
        let vc = MayaPortalViewController()
        navigationController?.pushViewController(vc, animated: true)
    }

    func swapKitAction() {
        let vc = SwapKitPortalViewController()
        navigationController?.pushViewController(vc, animated: true)
    }
    
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        model.refreshData()
    }
    
    override func viewDidLoad() {
        super.viewDidLoad()

        title = nil
        navigationItem.largeTitleDisplayMode = .never

        setupSwiftUIView()
    }

    private func setupSwiftUIView() {
        let portalView = BuySellPortalView(
            showCoinbase: CoinbaseDataSource.shouldShow(),
            // Dash DEX swaps real assets — mainnet only, and only when the SwapKit API key
            // is configured. Mirrors ServiceDataProvider.shouldShow(.swapKit).
            showSwapKit: ServiceDataProviderImpl.shouldShow(
                service: .swapKit,
                isMainnet: WalletEnvironment.isMainnet,
                swapKitConfigured: SwapKitConstants.isConfigured),
            model: model,
            onBack: { [weak self] in
                guard let self else { return }
                if self.showCloseButton {
                    self.closeAction()
                } else {
                    self.navigationController?.popViewController(animated: true)
                }
            },
            onUphold: { [weak self] in self?.upholdAction() },
            onCoinbase: { [weak self] in self?.coinbaseAction() },
            onTopper: { [weak self] in self?.topperAction() },
            onMaya: { [weak self] in self?.mayaAction() },
            onSwapKit: { [weak self] in self?.swapKitAction() }
        )
        
        let hostingController = UIHostingController(rootView: portalView)
        hostingController.view.backgroundColor = .clear
        
        addChild(hostingController)
        view.addSubview(hostingController.view)
        hostingController.didMove(toParent: self)
        
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hostingController.view.topAnchor.constraint(equalTo: view.topAnchor),
            hostingController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }
    
    @objc
    class func controller() -> BuySellPortalViewController {
        BuySellPortalViewController()
    }
    
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        DWLocationManager.shared.add(observer: self)
    }
    
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        DWLocationManager.shared.remove(observer: self)
    }
}

// MARK: Geoblock

private let geoblockedCountries = [ "GB" ]

extension BuySellPortalViewController: DWLocationObserver {
    func locationManagerDidChangeCurrentReversedLocation(_ manager: DWLocationManager) { }

    func locationManagerDidChangeCurrentLocation(_ manager: DWLocationManager, location: CLLocation) {
        if self.locationRequested {
            self.locationRequested = false

            Task {
                if await isGeoblocked() {
                    informGeoblocked()
                } else {
                    navigateToCoinbase()
                }
            }
        }
    }

    func locationManagerDidChangeServiceAvailability(_ manager: DWLocationManager) {
        let status = DWLocationManager.shared.authorizationStatus

        if status == .denied && self.locationRequested {
            informGeoblocked()
        }
    }

    private func requestLocation() {
        let geoblockMessage = String(
            localized: "Due to regulatory constraints, we need to verify that you are not in the UK.  We only check your location when you enter the Coinbase features.",
            comment: "Buy & Sell Dash: message of the dialog that asks for location access before the Coinbase features open. UK = the United Kingdom."
        )

        showModalDialog(
            style: .regular,
            icon: .system("location.fill"),
            heading: String(localized: "Location",
                comment: "Buy & Sell Dash: heading of the dialogs about the user's location and location access for the Coinbase features. A noun."),
            textBlock1: geoblockMessage,
            positiveButtonText: String(localized: "Continue", comment: "Button, a verb: go on to the next step."),
            positiveButtonAction: { [weak self] in
                self?.locationRequested = true

                if DWLocationManager.shared.isPermissionDenied {
                    let settingsUrl = URL(string: UIApplication.openSettingsURLString)!

                    if UIApplication.shared.canOpenURL(settingsUrl) {
                        UIApplication.shared.open(settingsUrl, options: [:], completionHandler: nil)
                    }
                } else {
                    DWLocationManager.shared.requestAuthorization()
                }
            },
            negativeButtonText: String(localized: "Cancel", comment: "Button, a verb: cancel the action and close the alert, sheet or screen."),
            buttonsOrientation: .horizontal
        )
    }

    private func informGeoblocked() {
        let title = String(localized: "Location",
            comment: "Buy & Sell Dash: heading of the dialogs about the user's location and location access for the Coinbase features. A noun.")

        if DWLocationManager.shared.authorizationStatus == .denied {
            showModalDialog(
                style: .regular,
                icon: .system("location.fill"),
                heading: title,
                textBlock1: String(localized: "If you choose to grant permissions at a later time and you are not in the UK, you can use Coinbase",
                    comment: "Buy & Sell Dash: message of the dialog shown when location access was refused; Coinbase can be used later if access is given and the user is not in the UK."),
                positiveButtonText: String(localized: "OK", comment: "Button that closes an alert or message after the user has read it.")
            )
        } else {
            showModalDialog(
                style: .warning,
                icon: .system("exclamationmark.triangle.fill"),
                heading: String(localized: "Due to regulatory constraints, you cannot use the Coinbase features while you are in the UK",
                    comment: "Buy & Sell Dash: heading of the dialog shown when the user is in the UK, so the Coinbase features cannot be used. UK = the United Kingdom."),
                positiveButtonText: String(localized: "OK", comment: "Button that closes an alert or message after the user has read it.")
            )
        }
    }

    private func isGeoblocked() async -> Bool {
        let locationManager = DWLocationManager.shared

        if let placemark = locationManager.currentPlacemark {
            return geoblockedCountries.contains(placemark.isoCountryCode ?? "")
        } else if locationManager.currentLocation != nil {
            let placemark = await nextEmittedPlacemark()
            return geoblockedCountries.contains(placemark.isoCountryCode ?? "")
        } else {
            return true
        }
    }

    private func nextEmittedPlacemark() async -> CLPlacemark {
        return await withCheckedContinuation { continuation in
            var cancellable: AnyCancellable?
            cancellable = DWLocationManager.shared.$currentPlacemark
                .compactMap { $0 }
                .sink { placemark in
                    continuation.resume(returning: placemark)
                    cancellable?.cancel()
                }
        }
    }
}
