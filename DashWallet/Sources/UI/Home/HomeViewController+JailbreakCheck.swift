//
//  Created by Andrew Podkovyrin
//  Copyright © 2019 Dash Core Group. All rights reserved.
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

extension HomeViewController {
    /// The jailbreak signal is a heuristic, so this only informs — wiping stays
    /// behind Security → Reset Wallet, which gates it on the recovery phrase.
    func performJailbreakCheck() {
        guard UIApplication.isJailbroken else {
            return
        }

        let title = String(localized: "WARNING", comment: "Title of a security warning (jailbroken device, screenshot of the recovery phrase). Written in capitals on purpose.")
        let message: String
        var mainAction: UIAlertAction?

        if !model.isWalletEmpty {
            message = String(localized: "DEVICE SECURITY COMPROMISED\nAny 'jailbreak' app can access any other app's keychain data (and steal your Dash). Move your funds to a wallet on a secure device, then reset this wallet using Reset Wallet in the Security menu.",
                comment: "Home: alert on a jailbroken device that holds funds. Keychain = iOS secure storage; 'Reset Wallet', 'Security' = menu names. First line in capitals.")
        } else {
            message = String(localized: "DEVICE SECURITY COMPROMISED\nAny 'jailbreak' app can access any other app's keychain data (and steal your Dash).",
                comment: "Home: security alert on a jailbroken device, wallet empty. Jailbreak = removing iOS restrictions; keychain = iOS secure storage. First line in capitals.")
            mainAction = UIAlertAction(title: String(localized: "Close App",
                comment: "Security alert (jailbroken device or no device passcode): button, a verb phrase: quit the app."), style: .default) { action in
                NotificationCenter.default.post(name: .applicationTerminationRequest, object: nil)
            }
        }

        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        if let mainAction = mainAction {
            alert.addAction(mainAction)
            alert.addAction(UIAlertAction(title: String(localized: "Ignore",
                comment: "Device security alert (jailbroken iPhone): button, a verb: dismiss the warning and keep using the app."), style: .cancel, handler: nil))
        } else {
            alert.addAction(UIAlertAction(title: String(localized: "OK",
                comment: "Button that closes an alert or message after the user has read it."), style: .cancel, handler: nil))
        }

        present(alert, animated: true, completion: nil)
    }
}
