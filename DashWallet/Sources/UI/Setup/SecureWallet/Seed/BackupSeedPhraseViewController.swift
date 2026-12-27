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

import Foundation

import UIKit

class BackupSeedPhraseViewController: DWPreviewSeedPhraseViewController {

    var shouldCreateNewWalletOnScreenshot: Bool = false

    override func viewDidLoad() {
        super.viewDidLoad()

        self.title = String(localized: "Backup Wallet", comment: "A noun. Used as a title.")
        self.actionButton?.isEnabled = false

        self.contentView.displayType = DWSeedPhraseDisplayType.backup

        (self.actionButton as? UIAccessibilityIdentification)?.accessibilityIdentifier = "seedphrase_continue_button"
    }

    override var actionButtonTitle: String {
        return String(localized: "Continue", comment: "Button, a verb: go on to the next step.")
    }

    @objc override func actionButtonAction(_ sender: Any) {
        let seedPhrase = self.contentView.model

        let controller = DWVerifySeedPhraseViewController(seedPhrase: seedPhrase!)
        controller.delegate = self.delegate
        self.navigationController?.pushViewController(controller, animated: true)
    }

    override func screenshotAlertOKAction() {
        if !self.shouldCreateNewWalletOnScreenshot {
            return
        }

        view.dw_showProgressHUD(withMessage: String(localized: "Deleting Wallet…", comment: "Progress text while the wallet is being deleted from this device."))
        model.clearAllWallets()

        SwiftDashSDKWalletWiper.waitForPendingWipe { [weak self] succeeded in
            guard let self else { return }
            self.view.dw_hideProgressHUD()

            guard succeeded else {
                let alert = UIAlertController(
                    title: String(localized: "Couldn’t Delete Wallet", comment: "Delete wallet: alert title when the wallet could not be deleted."),
                    message: String(
                        localized: "The wallet is still stored on this device. Please try again.",
                        comment: "Delete wallet: alert message under 'Couldn’t Delete Wallet'."),
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(
                    title: String(localized: "OK", comment: "Button that closes an alert or message after the user has read it."),
                    style: .default))
                self.present(alert, animated: true)
                return
            }

            self.feedbackGenerator.notificationOccurred(.error)

            let seedPhrase = self.model.getOrCreateNewWallet()
            self.contentView.updateSeedPhraseModelAnimated(seedPhrase)
            self.contentView.showScreenshotDetectedErrorMessage()
            self.actionButton?.isEnabled = false
        }
    }
}
