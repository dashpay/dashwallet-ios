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

import DashUIKit
import SwiftUI
import UIKit

#if DASHPAY

// MARK: - EditProfileViewModel

/// The profile being edited: display name, about text and a newly picked
/// avatar, compared with the identity's saved profile.
@MainActor
final class EditProfileViewModel: ObservableObject {
    /// The DashPay contract's `maxLength` for `displayName` and
    /// `publicMessage` (the same in all its schema versions).
    static let displayNameLimit = 25
    static let aboutMeLimit = 140

    /// Length as Platform counts it: JSON Schema `maxLength` counts Unicode
    /// code points, not the grapheme clusters `String.count` counts (a flag
    /// emoji is one character but two code points).
    static func contractLength(_ text: String) -> Int { text.unicodeScalars.count }

    @Published var displayName: String
    @Published var aboutMe: String
    /// Set once a new avatar is picked: the image shown and handed to the
    /// SDK for its hashes, and the URL saved in the profile.
    @Published private(set) var pickedAvatarImage: UIImage?
    @Published private(set) var pickedAvatarURL: String?

    let usernames: [String]
    private let savedDisplayName: String
    private let savedAboutMe: String
    private let savedAvatarURL: String?

    convenience init(identity: DWCurrentUserIdentityInfo = .shared) {
        self.init(
            displayName: identity.displayTitle ?? "",
            aboutMe: identity.publicMessage ?? "",
            avatarURL: identity.avatarURL,
            usernames: identity.usernames)
    }

    init(displayName: String, aboutMe: String, avatarURL: String?, usernames: [String]) {
        savedDisplayName = displayName
        savedAboutMe = aboutMe
        savedAvatarURL = avatarURL
        self.displayName = displayName
        self.aboutMe = aboutMe
        self.usernames = usernames
    }

    /// The URL shown and offered for editing: the picked one, or the one
    /// already on the profile.
    var avatarURLString: String? { pickedAvatarURL ?? savedAvatarURL }
    var currentAvatarURL: String? { savedAvatarURL }

    var isDisplayNameTooLong: Bool { Self.contractLength(displayName) > Self.displayNameLimit }
    var isAboutMeTooLong: Bool { Self.contractLength(aboutMe) > Self.aboutMeLimit }
    var isValid: Bool { !isDisplayNameTooLong && !isAboutMeTooLong }

    var hasChanges: Bool {
        displayName != savedDisplayName || aboutMe != savedAboutMe || pickedAvatarURL != nil
    }

    func pickAvatar(_ image: UIImage, url: String) {
        pickedAvatarImage = image
        pickedAvatarURL = url
    }
}

// MARK: - EditProfileScreen

struct EditProfileScreen: View {
    private enum Field { case displayName, aboutMe }

    @ObservedObject var viewModel: EditProfileViewModel
    let onClose: () -> Void
    let onSave: () -> Void
    /// Opens the UIKit photo picker (camera or library); the picked photo
    /// comes back through `EditProfileViewModel.pickAvatar` after cropping.
    let onPickPhoto: (UIImagePickerController.SourceType) -> Void
    /// Opens the cropper for an image downloaded from a public URL.
    let onCrop: (UIImage, URL) -> Void
    let onCopyUsername: (String) -> Void

    @FocusState private var focusedField: Field?
    @State private var showsSaveDialog = false
    @State private var showsAvatarSources = false
    /// What to open once the source sheet has gone: UIKit cannot present
    /// over a sheet that is still dismissing.
    @State private var afterAvatarSources: (() -> Void)?
    /// Whether an on-screen keyboard takes up the bottom of the screen; with
    /// a hardware keyboard it does not, and Save stays reachable.
    @State private var isSoftwareKeyboardShown = false

    var body: some View {
        VStack(spacing: 0) {
            DashUIKit.NavigationBar(
                leading: {
                    DashUIKit.NavigationBarElement.close.button(action: close)
                },
                central: {
                    Text(String(localized: "Edit Profile", comment: ""))
                        .dashFont(.subheadMedium)
                        .foregroundColor(.dash.primaryText)
                })

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    avatar
                        .frame(maxWidth: .infinity)
                        .padding(.top, 32)
                        .padding(.bottom, 64)

                    ProfileTextField(
                        title: String(localized: "Display Name", comment: ""),
                        text: $viewModel.displayName,
                        limit: EditProfileViewModel.displayNameLimit,
                        isMultiline: false,
                        isFocused: focusedField == .displayName)
                        .focused($focusedField, equals: .displayName)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .aboutMe }

                    ProfileTextField(
                        title: String(localized: "About me", comment: ""),
                        text: $viewModel.aboutMe,
                        limit: EditProfileViewModel.aboutMeLimit,
                        isMultiline: true,
                        isFocused: focusedField == .aboutMe)
                        .focused($focusedField, equals: .aboutMe)

                    if !viewModel.usernames.isEmpty {
                        usernames
                    }
                }
                .padding(.horizontal, 20)
            }
            .scrollDismissesKeyboard(.interactively)

            // Hidden while typing on the on-screen keyboard, as before: above
            // it, it would cover the field's character counter.
            if focusedField == nil || !isSoftwareKeyboardShown {
                DashUIKit.DashButton(
                    text: String(localized: "Save", comment: ""),
                    isEnabled: viewModel.isValid,
                    fillsWidth: true,
                    size: .large,
                    style: .filledBlue,
                    action: onSave)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
            }
        }
        .background(Color(uiColor: .dw_secondaryBackground()).ignoresSafeArea())
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) {
            isSoftwareKeyboardShown = Self.isSoftwareKeyboard($0)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            isSoftwareKeyboardShown = false
        }
        .overlay {
            if showsSaveDialog {
                saveDialog
            }
        }
        .sheet(isPresented: $showsAvatarSources, onDismiss: {
            afterAvatarSources?()
            afterAvatarSources = nil
        }) {
            AvatarSourceSheet(
                currentURL: viewModel.avatarURLString,
                onPickPhoto: { sourceType in
                    afterAvatarSources = { onPickPhoto(sourceType) }
                    showsAvatarSources = false
                },
                onLoad: { image, url, shouldCrop in
                    if shouldCrop {
                        afterAvatarSources = { onCrop(image, url) }
                    } else {
                        viewModel.pickAvatar(image, url: url.absoluteString)
                    }
                    showsAvatarSources = false
                })
        }
    }

    private var avatar: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let image = viewModel.pickedAvatarImage {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    CurrentUserAvatar(urlString: viewModel.currentAvatarURL)
                }
            }
            .frame(width: 134, height: 134)
            .clipShape(Circle())

            Button { showsAvatarSources = true } label: {
                Image("dp_avatar_edit")
                    .frame(width: 46, height: 45)
            }
            .accessibilityLabel(Text(String(localized: "Change profile picture", comment: "Edit profile: VoiceOver label of the button on the avatar")))
        }
    }

    private var usernames: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "DPNS Names", comment: "Edit profile — usernames list section header"))
                .font(.footnote)
                .foregroundColor(Color(uiColor: .dw_secondaryText()))

            VStack(spacing: 0) {
                ForEach(Array(viewModel.usernames.enumerated()), id: \.offset) { index, name in
                    if index > 0 {
                        Rectangle()
                            .fill(Color(uiColor: .dw_separatorLine()))
                            .frame(height: 1 / UIScreen.main.scale)
                    }
                    Button { onCopyUsername(name) } label: {
                        Text(name)
                            .font(.body)
                            .foregroundColor(Color(uiColor: .dw_darkTitle()))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint(Text(String(localized: "Copy", comment: "")))
                }
            }
            .padding(.horizontal, 16)
            .background(Color(uiColor: .dw_background()))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .padding(.top, 24)
        .padding(.bottom, 24)
    }

    /// DashUIKit's `ModalDialog`. A draft that cannot be saved (over a
    /// limit) is not offered for saving: the choice is to fix it or drop it.
    private var saveDialog: some View {
        ZStack {
            Color.dash.backgroundOverlay.ignoresSafeArea()
            Group {
                if viewModel.isValid {
                    DashUIKit.ModalDialog(
                        heading: String(localized: "Save Changes", comment: ""),
                        paragraphs: [String(localized: "Would you like to save the changes you made to your profile?", comment: "")],
                        primaryAction: .init(title: String(localized: "Yes", comment: "")) {
                            showsSaveDialog = false
                            onSave()
                        },
                        secondaryAction: .init(title: String(localized: "No", comment: "")) {
                            showsSaveDialog = false
                            onClose()
                        })
                } else {
                    DashUIKit.ModalDialog(
                        heading: String(localized: "Save Changes", comment: ""),
                        paragraphs: [String(localized: "Your display name or about me is too long to save. Shorten it or discard your changes.", comment: "Edit profile: closing with a draft over a length limit")],
                        primaryAction: .init(title: String(localized: "Keep editing", comment: "Edit profile: stay in the editor to fix the draft")) {
                            showsSaveDialog = false
                        },
                        secondaryAction: .init(title: String(localized: "Discard", comment: ""), role: .destructive) {
                            showsSaveDialog = false
                            onClose()
                        })
                }
            }
            .padding(.horizontal, 20)
        }
        .transition(.opacity)
    }

    private static func isSoftwareKeyboard(_ notification: Notification) -> Bool {
        guard let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else {
            return false
        }
        // A hardware keyboard leaves at most a short shortcut bar on screen.
        let screen = UIScreen.main.bounds
        return screen.intersection(frame).height > 100
    }

    /// Asks before dropping unsaved changes.
    private func close() {
        focusedField = nil
        if viewModel.hasChanges {
            withAnimation(.easeOut(duration: 0.2)) { showsSaveDialog = true }
        } else {
            onClose()
        }
    }
}

// MARK: - ProfileTextField

/// A titled input with a character counter, shown while the field is
/// focused or over the limit (then in red).
private struct ProfileTextField: View {
    let title: String
    @Binding var text: String
    let limit: Int
    let isMultiline: Bool
    let isFocused: Bool

    private var length: Int { EditProfileViewModel.contractLength(text) }
    private var isTooLong: Bool { length > limit }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(Font(UIFont.dw_font(forTextStyle: .body)))
                .foregroundColor(Color(uiColor: .dw_secondaryText()))

            Group {
                if isMultiline {
                    TextField(text: $text, axis: .vertical) { Text(title) }
                        .lineLimit(5...)
                } else {
                    TextField(text: $text) { Text(title) }
                        .autocorrectionDisabled(true)
                }
            }
            .font(Font(UIFont.dw_font(forTextStyle: .body)).weight(.medium))
            .foregroundColor(Color(uiColor: .dw_darkTitle()))
            .accessibilityLabel(Text(title))
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .dw_background()))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            Text(counter)
                .font(Font(UIFont.dw_font(forTextStyle: .callout)))
                .foregroundColor(Color(uiColor: isTooLong ? .dw_red() : .dw_secondaryText()))
                .opacity(isFocused || isTooLong ? 1 : 0)
                .accessibilityHidden(!(isFocused || isTooLong))
        }
        .padding(.vertical, 5)
    }

    private var counter: String {
        String(format: String(localized: "%ld/%ld Characters", comment: "10/20 Characters"), length, limit)
    }
}

// MARK: - CurrentUserAvatar

/// The saved avatar, loaded the way the rest of DashPay loads it (crop
/// parameters in the URL, SDWebImage cache), with the default placeholder.
private struct CurrentUserAvatar: UIViewRepresentable {
    let urlString: String?

    func makeUIView(context: Context) -> UIImageView {
        let imageView = UIImageView(image: UIImage(named: "dp_current_user_placeholder"))
        imageView.contentMode = .scaleAspectFill
        imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        imageView.dw_setAvatar(withURLString: urlString ?? "") { [weak imageView] image in
            imageView?.image = image ?? UIImage(named: "dp_current_user_placeholder")
        }
        return imageView
    }

    func updateUIView(_ uiView: UIImageView, context: Context) { }
}

#endif
