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

import SwiftUI
import UIKit
import UniformTypeIdentifiers

#if DASHPAY
protocol RootEditProfileViewControllerDelegate: AnyObject {
    /// `avatarImage` is the picked image (or `nil` if the avatar wasn't
    /// changed in this session). The SDK profile-update path JPEG-encodes it
    /// and hands the bytes to `DashPayProfileUpdate.avatarBytes` for hash
    /// computation.
    func editProfileViewController(_ controller: RootEditProfileViewController, updateDisplayName rawDisplayName: String, aboutMe rawAboutMe: String, avatarURLString: String?, avatarImage: UIImage?)
    func editProfileViewControllerDidCancel(_ controller: RootEditProfileViewController)
}

/// Hosts `EditProfileScreen` and runs the avatar flows, which are still
/// UIKit: source selector, photo picker, Gravatar / public URL, crop and
/// upload.
final class RootEditProfileViewController: UIHostingController<EditProfileScreen> {
    weak var delegate: RootEditProfileViewControllerDelegate?
    private let viewModel: EditProfileViewModel

    /// `viewModel` defaults to the current identity's profile.
    init(viewModel: EditProfileViewModel? = nil) {
        let viewModel = viewModel ?? EditProfileViewModel()
        self.viewModel = viewModel
        // The closures need `self`, which exists only after `super.init`.
        super.init(rootView: EditProfileScreen(
            viewModel: viewModel, onClose: {}, onSave: {}, onEditAvatar: {}, onCopyUsername: { _ in }))
        rootView = EditProfileScreen(
            viewModel: viewModel,
            onClose: { [weak self] in
                guard let self else { return }
                self.delegate?.editProfileViewControllerDidCancel(self)
            },
            onSave: { [weak self] in self?.save() },
            onEditAvatar: { [weak self] in self?.showAvatarSourceSelector() },
            onCopyUsername: { [weak self] name in
                UIPasteboard.general.string = name
                self?.view.dw_showInfoHUD(withText: String(localized: "Copied", comment: ""), offsetForNavBar: true)
            })
    }

    @MainActor dynamic required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .dw_secondaryBackground()
    }

    private func save() {
        // Both Save and the close dialog end here; a draft over a limit
        // would be rejected by Platform after the editor is gone.
        guard viewModel.isValid else { return }
        // Only a newly picked avatar: without a URL the SDK keeps the saved
        // one, which may have changed since this editor read it.
        delegate?.editProfileViewController(
            self,
            updateDisplayName: viewModel.displayName,
            aboutMe: viewModel.aboutMe,
            avatarURLString: viewModel.pickedAvatarURL,
            avatarImage: viewModel.pickedAvatarImage)
    }

    // MARK: Avatar flows

    private func showAvatarSourceSelector() {
        let controller = DWAvatarEditSelectorViewController()
        controller.delegate = self
        present(controller, animated: true)
    }

    private func showImagePicker(_ sourceType: UIImagePickerController.SourceType) {
        guard UIImagePickerController.isSourceTypeAvailable(sourceType) else { return }
        let picker = UIImagePickerController()
        picker.delegate = self
        picker.sourceType = sourceType
        picker.mediaTypes = [UTType.image.identifier]
        present(picker, animated: true)
    }

    private func showCrop(_ image: UIImage, url: URL?) {
        let controller = DWCropAvatarViewController(image: image, imageURL: url)
        controller.delegate = self
        controller.modalPresentationStyle = .fullScreen
        present(controller, animated: true)
    }
}

// MARK: DWAvatarEditSelectorViewControllerDelegate

extension RootEditProfileViewController: DWAvatarEditSelectorViewControllerDelegate {
    func avatarEditSelectorViewController(_ controller: DWAvatarEditSelectorViewController, photoButtonAction sender: UIButton) {
        controller.dismiss(animated: true) { [weak self] in self?.showImagePicker(.camera) }
    }

    func avatarEditSelectorViewController(_ controller: DWAvatarEditSelectorViewController, galleryButtonAction sender: UIButton) {
        controller.dismiss(animated: true) { [weak self] in self?.showImagePicker(.photoLibrary) }
    }

    func avatarEditSelectorViewController(_ controller: DWAvatarEditSelectorViewController, gravatarButtonAction sender: UIButton) {
        controller.dismiss(animated: true) { [weak self] in
            guard let self else { return }
            let source = DWAvatarGravatarViewController()
            source.delegate = self
            self.present(source, animated: true)
        }
    }

    func avatarEditSelectorViewController(_ controller: DWAvatarEditSelectorViewController, urlButtonAction sender: UIButton) {
        controller.dismiss(animated: true) { [weak self] in
            guard let self else { return }
            let source = DWAvatarPublicURLViewController()
            source.delegate = self
            source.setCurrentInput(self.viewModel.avatarURLString ?? "")
            self.present(source, animated: true)
        }
    }
}

// MARK: UIImagePickerControllerDelegate

extension RootEditProfileViewController: UIImagePickerControllerDelegate, UINavigationControllerDelegate {
    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        let image = info[.originalImage] as? UIImage
        picker.dismiss(animated: true) { [weak self] in
            guard let image else { return }
            self?.showCrop(image, url: nil)
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
    }
}

// MARK: DWCropAvatarViewControllerDelegate

extension RootEditProfileViewController: DWCropAvatarViewControllerDelegate {
    func cropAvatarViewController(_ controller: DWCropAvatarViewController, didCropImage croppedImage: UIImage, urlString: String) {
        viewModel.pickAvatar(croppedImage, url: urlString)
        controller.dismiss(animated: true)
    }

    func cropAvatarViewControllerDidCancel(_ controller: DWCropAvatarViewController) {
        controller.dismiss(animated: true)
    }
}

// MARK: DWExternalSourceViewControllerDelegate

extension RootEditProfileViewController: DWExternalSourceViewControllerDelegate {
    func externalSourceViewController(_ controller: DWExternalSourceViewController, didLoad image: UIImage, url: URL, shouldCrop: Bool) {
        if shouldCrop {
            controller.dismiss(animated: true) { [weak self] in self?.showCrop(image, url: url) }
        } else {
            viewModel.pickAvatar(image, url: url.absoluteString)
            controller.dismiss(animated: true)
        }
    }
}

#else
protocol RootEditProfileViewControllerDelegate: AnyObject { }
#endif
