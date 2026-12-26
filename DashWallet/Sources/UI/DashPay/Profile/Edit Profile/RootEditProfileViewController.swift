//
//  Created by Andrew Podkovyrin
//  Copyright © 2020 Dash Core Group. All rights reserved.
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

import DashUIKit
import SwiftUI
import UIKit

#if DASHPAY
protocol RootEditProfileViewControllerDelegate: AnyObject {
    /// Row #17 proper: `avatarImage` is the cropped UIImage the user
    /// picked (or `nil` if the avatar wasn't changed in this session).
    /// The SDK profile-update path JPEG-encodes it and hands the bytes
    /// to `DashPayProfileUpdate.avatarBytes` for hash computation.
    /// DashSync-side callers can ignore the parameter.
    func editProfileViewController(_ controller: RootEditProfileViewController, updateDisplayName rawDisplayName: String, aboutMe rawAboutMe: String, avatarURLString: String?, avatarImage: UIImage?)
    func editProfileViewControllerDidCancel(_ controller: RootEditProfileViewController)
}

class RootEditProfileViewController: ActionButtonViewController, DWEditProfileViewControllerDelegate, DWSaveAlertViewControllerDelegate, NavigationBarDisplayable {
    
    var isBackButtonHidden: Bool = false
    var isNavigationBarHidden: Bool { true }
    weak var delegate: RootEditProfileViewControllerDelegate?
    private var editController: DWEditProfileViewController!
    override func viewDidLoad() {
        super.viewDidLoad()
        
        self.title = String(localized: "Edit Profile", comment: "")
        
        let contentView = UIView()
        contentView.translatesAutoresizingMaskIntoConstraints = false
        setupContentView(contentView)
        installNavigationBar()
        
        self.editController = DWEditProfileViewController()
        self.editController.delegate = self
        self.dw_embedChild(self.editController, inContainer: contentView)
        
        self.editProfileViewControllerDidUpdate(self.editController)
    }
    
    override var actionButtonTitle: String {
        return String(localized: "Save", comment: "DashPay › Edit profile: button, a verb: save the changes to the profile.")
    }
    
    @objc private func cancelButtonAction() {
        if self.editController.hasChanges() {
            let saveAlert = DWSaveAlertViewController()
            saveAlert.delegate = self
            self.present(saveAlert, animated: true, completion: nil)
        } else {
            self.delegate?.editProfileViewControllerDidCancel(self)
        }
    }
    
    @objc override func actionButtonAction(sender: UIView) {
        performSave()
    }
    
    private func performSave() {
        self.delegate?.editProfileViewController(
            self,
            updateDisplayName: self.editController.displayName,
            aboutMe: self.editController.aboutMe,
            avatarURLString: self.editController.avatarURLString,
            avatarImage: self.editController.unsavedAvatarImage)
    }
    
    // MARK: - DWEditProfileViewControllerDelegate
    
    func editProfileViewControllerDidUpdate(_ controller: DWEditProfileViewController) {
        self.actionButton?.isEnabled = controller.isValid
    }
    
    // MARK: - DWSaveAlertViewControllerDelegate
    
    func saveAlertViewControllerCancelAction(_ controller: DWSaveAlertViewController) {
        controller.dismiss(animated: true) {
            self.delegate?.editProfileViewControllerDidCancel(self)
        }
    }
    
    func saveAlertViewControllerOKAction(_ controller: DWSaveAlertViewController) {
        controller.dismiss(animated: true) {
            self.performSave()
        }
    }
    
    /// The DashUIKit bar replaces the system one (`isNavigationBarHidden`):
    /// a close circle that runs the cancel flow, and the screen title.
    private func installNavigationBar() {
        let bar = DashUIKit.NavigationBar(
            leading: {
                DashUIKit.NavigationBarElement.close.button { [weak self] in
                    self?.cancelButtonAction()
                }
            },
            central: {
                Text(String(localized: "Edit Profile", comment: ""))
                    .dashFont(.subheadMedium)
                    .foregroundColor(.dash.primaryText)
            })
        let host = UIHostingController(rootView: bar)
        host.sizingOptions = .intrinsicContentSize
        host.view.backgroundColor = .clear
        addChild(host)
        stackView.insertArrangedSubview(host.view, at: 0)
        host.didMove(toParent: self)
    }

    private func dw_embedChild(_ child: UIViewController, inContainer container: UIView) {
        addChild(child)
        container.addSubview(child.view)
        child.view.frame = container.bounds
        child.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        child.didMove(toParent: self)
    }
}
#else
protocol RootEditProfileViewControllerDelegate: AnyObject { }
#endif
