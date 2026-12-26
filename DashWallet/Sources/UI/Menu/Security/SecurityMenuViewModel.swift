//
//  Created by Andrei Ashikhmin
//  Copyright © 2024 Dash Core Group. All rights reserved.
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

import Foundation
import Combine
import LocalAuthentication

enum SecurityMenuNavigationDestination {
    case viewRecoveryPhrase
    case changePin
    case advancedSecurity
    case resetWalletDebug
}

enum SecurityMenuResetWalletDestination {
    case reset
    case multipleWallets
    case noWallet
    case readError
}

@MainActor
class SecurityMenuViewModel: ObservableObject {
    @Published var navigationDestination: SecurityMenuNavigationDestination?
    @Published var resetWalletDestination: SecurityMenuResetWalletDestination?
    @Published var showBiometricsAlert = false
    @Published var items: [MenuItemModel] = []
    @Published var biometricsEnabled = false
    @Published var balanceHidden = false
    
    private let biometricAuthModel = DWBiometricAuthModel()
    private let authenticationManager = AuthenticationService.shared
    
    let hasTouchID: Bool
    let hasFaceID: Bool
    
    init() {
        let biometryType = biometricAuthModel.biometryType
        hasTouchID = biometryType == .touchID
        hasFaceID = biometryType == .faceID
        biometricsEnabled = DWGlobalOptions.sharedInstance().biometricAuthEnabled
        balanceHidden = DWGlobalOptions.sharedInstance().balanceHidden
        
        setupItems()
    }
    
    private func setupItems() {
        var menuItems: [MenuItemModel] = []
        
        menuItems.append(MenuItemModel(
            title: String(localized: "View Recovery Phrase", comment: "Security: row that shows the wallet's recovery phrase after the PIN. A verb phrase."),
            icon: .custom("image-menu-recovery_phrase", maxHeight: 30),
            action: { [weak self] in
                self?.navigationDestination = .viewRecoveryPhrase
            }
        ))
        
        menuItems.append(MenuItemModel(
            title: String(localized: "Change PIN", comment: "Settings › Security: menu row, a verb phrase: replace the app PIN with a new one."),
            icon: .custom("image-menu-change_pin", maxHeight: 30),
            action: { [weak self] in
                self?.navigationDestination = .changePin
            }
        ))
        
        if hasTouchID {
            menuItems.append(MenuItemModel(
                title: String(localized: "Enable Touch ID",
                    comment: "Settings › Security: menu row with a switch, a verb phrase: use Touch ID to unlock the app. Touch ID is an Apple name, keep as is."),
                icon: .custom("image-menu-enable_touch_id", maxHeight: 30),
                showToggle: true,
                isToggled: self.biometricsEnabled,
                action: { [weak self] in
                    guard let self = self else { return }
                    let newValue = !self.biometricsEnabled
                    self.toggleBiometrics(newValue)
                }
            ))
        }

        if hasFaceID {
            menuItems.append(MenuItemModel(
                title: String(localized: "Enable Face ID",
                    comment: "Settings › Security: menu row with a switch, a verb phrase: use Face ID to unlock the app. Face ID is an Apple name, keep as is."),
                icon: .custom("image-menu-face_id", maxHeight: 30),
                showToggle: true,
                isToggled: self.biometricsEnabled,
                action: { [weak self] in
                    guard let self = self else { return }
                    let newValue = !self.biometricsEnabled
                    self.toggleBiometrics(newValue)
                }
            ))
        }
        
        menuItems.append(MenuItemModel(
            title: String(localized: "Autohide Balance", comment: "Security: title of the switch that hides the balance on the Home screen until the user taps it."),
            icon: .custom("image-menu-autohide_balance", maxHeight: 30),
            showToggle: true,
            isToggled: self.balanceHidden,
            action: { [weak self] in
                guard let self = self else { return }
                let newValue = !self.balanceHidden
                DWGlobalOptions.sharedInstance().balanceHidden = newValue
                self.balanceHidden = newValue
            }
        ))
        
        menuItems.append(MenuItemModel(
            title: String(localized: "Advanced Security", comment: "Security: row that opens the Advanced Security screen (auto logout and spending confirmation)."),
            icon: .custom("image-menu-advanced_security", maxHeight: 30),
            action: { [weak self] in
                self?.navigationDestination = .advancedSecurity
            }
        ))

        menuItems.append(MenuItemModel(
            title: String(localized: "Reset Wallet", comment: "Security: row that removes the wallet from this device, after a warning. A verb phrase: reset the wallet."),
            icon: .custom("image-menu-reset_wallet", maxHeight: 22),
            action: { [weak self] in
                self?.beginResetWallet()
            }
        ))
        
        // Dev-only: wipes every wallet with no phrase, bypassing the wipe
        // authorization the release flows enforce — never ship it. Both the
        // Debug and Testnet development configurations define DEBUG.
        #if DEBUG
        menuItems.append(MenuItemModel(
            title: "Reset All Wallets (Debug)",
            icon: .custom("image-menu-reset_wallet", maxHeight: 22),
            action: { [weak self] in
                self?.navigationDestination = .resetWalletDebug
            }
        ))
        #endif

        items = menuItems
    }

    func beginResetWallet() {
        do {
            switch try SwiftDashSDKHost.distinctStoredWalletCount() {
            case 0:
                resetWalletDestination = .noWallet
            case 1:
                resetWalletDestination = .reset
            default:
                resetWalletDestination = .multipleWallets
            }
        } catch {
            resetWalletDestination = .readError
        }
    }

    func resetWalletDestinationHandled() {
        resetWalletDestination = nil
    }
    
    private func toggleBiometrics(_ enabled: Bool) {
        setBiometricsEnabled(enabled) { [weak self] success in
            DispatchQueue.main.async {
                if !success {
                    // Revert the toggle
                    self?.biometricsEnabled = !enabled
                    
                    // Show alert if trying to enable but access was denied
                    if enabled {
                        self?.showBiometricsAlert = true
                    }
                } else {
                    self?.biometricsEnabled = enabled
                }
                
                // Refresh items to update the toggle state
                self?.setupItems()
            }
        }
    }
    
    private func setBiometricsEnabled(_ enabled: Bool, completion: @escaping (Bool) -> Void) {
        authenticationManager.authenticate(
            withPrompt: nil,
            usingBiometricAuthentication: false,
            alertIfLockout: true
        ) { [weak self] authenticatedOrSuccess, usedBiometrics, cancelled in
            guard let self = self else {
                completion(false)
                return
            }
            
            if authenticatedOrSuccess {
                if enabled {
                    self.biometricAuthModel.enableBiometricAuth { success in
                        if success {
                            DWGlobalOptions.sharedInstance().biometricAuthEnabled = true
                            let limit = AdvancedSecurityViewModel.defaultSpendingLimit
                            self.authenticationManager.setBiometricSpendingLimitIfAuthenticated(limit)
                        }
                        completion(success)
                    }
                } else {
                    DWGlobalOptions.sharedInstance().biometricAuthEnabled = false
                    self.authenticationManager.setBiometricSpendingLimitIfAuthenticated(0)
                    completion(true)
                }
            } else {
                completion(false)
            }
        }
    }
    
    func resetNavigation() {
        navigationDestination = nil
        showBiometricsAlert = false
    }
    
    func authenticate(_ continueBlock: @escaping (Bool) -> Void) {
        authenticationManager.authenticate(
            withPrompt: nil,
            usingBiometricAuthentication: false,
            alertIfLockout: true
        ) { authenticated, _, _ in
            continueBlock(authenticated)
        }
    }
    
    func setupNewPin(_ pin: String) {
        let success = authenticationManager.setupNewPin(pin)
        assert(success, "Pin setup failed")
    }
}
