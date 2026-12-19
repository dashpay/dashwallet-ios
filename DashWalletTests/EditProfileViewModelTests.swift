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

import UIKit
import XCTest
@testable import dashpay

/// Edit Profile: the length limits follow the DashPay contract (Unicode
/// code points), and a save hands over only what the user changed.
@MainActor
final class EditProfileViewModelTests: XCTestCase {
    private final class DelegateSpy: RootEditProfileViewControllerDelegate {
        struct Update {
            let displayName: String
            let aboutMe: String
            let avatarURLString: String?
            let avatarImage: UIImage?
        }

        private(set) var updates: [Update] = []

        func editProfileViewController(
            _ controller: RootEditProfileViewController,
            updateDisplayName rawDisplayName: String,
            aboutMe rawAboutMe: String,
            avatarURLString: String?,
            avatarImage: UIImage?) {
            updates.append(Update(
                displayName: rawDisplayName, aboutMe: rawAboutMe,
                avatarURLString: avatarURLString, avatarImage: avatarImage))
        }

        func editProfileViewControllerDidCancel(_ controller: RootEditProfileViewController) {}
    }

    private let savedAvatarURL = "https://example.com/old.png"

    private func makeViewModel() -> EditProfileViewModel {
        EditProfileViewModel(displayName: "Alice", aboutMe: "Hi", avatarURL: savedAvatarURL, usernames: ["alice"])
    }

    /// 🇺🇦: one character, two code points.
    private func flags(_ count: Int) -> String {
        String(repeating: "\u{1F1FA}\u{1F1E6}", count: count)
    }

    // MARK: About me

    func testAboutMeAcceptsTheContractLimit() {
        let viewModel = makeViewModel()
        viewModel.aboutMe = String(repeating: "a", count: 140)
        XCTAssertFalse(viewModel.isAboutMeTooLong)
        XCTAssertTrue(viewModel.isValid)
    }

    func testAboutMeRejectsOneOverTheContractLimit() {
        let viewModel = makeViewModel()
        viewModel.aboutMe = String(repeating: "a", count: 141)
        XCTAssertTrue(viewModel.isAboutMeTooLong)
        XCTAssertFalse(viewModel.isValid)
    }

    // MARK: Display name

    func testDisplayNameCountsCodePointsNotCharacters() {
        let viewModel = makeViewModel()
        // 13 characters, 26 code points: over the contract's 25.
        viewModel.displayName = flags(13)
        XCTAssertEqual(viewModel.displayName.count, 13)
        XCTAssertTrue(viewModel.isDisplayNameTooLong)
        XCTAssertFalse(viewModel.isValid)
    }

    func testDisplayNameAcceptsTwentyFiveCodePoints() {
        let viewModel = makeViewModel()
        viewModel.displayName = flags(12) + "a"
        XCTAssertEqual(EditProfileViewModel.contractLength(viewModel.displayName), 25)
        XCTAssertFalse(viewModel.isDisplayNameTooLong)
        XCTAssertTrue(viewModel.isValid)
    }

    // MARK: Save

    func testTextOnlySaveDoesNotSubmitTheSavedAvatar() {
        let viewModel = makeViewModel()
        let controller = RootEditProfileViewController(viewModel: viewModel)
        let spy = DelegateSpy()
        controller.delegate = spy

        viewModel.displayName = "Alice B"
        controller.rootView.onSave()

        XCTAssertEqual(spy.updates.count, 1)
        XCTAssertEqual(spy.updates.first?.displayName, "Alice B")
        XCTAssertNil(spy.updates.first?.avatarURLString)
        XCTAssertNil(spy.updates.first?.avatarImage)
        // The saved avatar is still the one shown and offered for editing.
        XCTAssertEqual(viewModel.avatarURLString, savedAvatarURL)
    }

    func testSaveSubmitsAPickedAvatar() {
        let viewModel = makeViewModel()
        let controller = RootEditProfileViewController(viewModel: viewModel)
        let spy = DelegateSpy()
        controller.delegate = spy

        let image = UIImage()
        viewModel.pickAvatar(image, url: "https://example.com/new.png")
        controller.rootView.onSave()

        XCTAssertEqual(spy.updates.first?.avatarURLString, "https://example.com/new.png")
        XCTAssertTrue(spy.updates.first?.avatarImage === image)
    }

    func testSaveIgnoresADraftOverALimit() {
        let viewModel = makeViewModel()
        let controller = RootEditProfileViewController(viewModel: viewModel)
        let spy = DelegateSpy()
        controller.delegate = spy

        viewModel.aboutMe = String(repeating: "a", count: 141)
        controller.rootView.onSave()

        XCTAssertTrue(spy.updates.isEmpty)
    }
}
