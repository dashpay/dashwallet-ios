//
//  Created by Roman Chornyi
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

import SwiftUI
import UIKit

/// The UIKit controller a SwiftUI screen presents from: `PresentingControllerAnchor` in the screen's background
/// puts an empty child controller into the screen's hosting controller and keeps it here.
@MainActor
final class PresentingController {
    private(set) weak var controller: UIViewController?

    fileprivate func attach(_ controller: UIViewController) {
        self.controller = controller
    }
}

/// An empty, untouchable child controller of the hosting controller it is drawn in; a screen presented from it is
/// presented over that hosting controller, and a dismissal down to it leaves the screen open
/// (pay-contact-from-profile ADR-0002).
struct PresentingControllerAnchor: UIViewControllerRepresentable {
    let anchor: PresentingController

    func makeUIViewController(context: Context) -> UIViewController {
        let controller = UIViewController()
        controller.view.backgroundColor = .clear
        controller.view.isUserInteractionEnabled = false
        controller.view.accessibilityElementsHidden = true
        anchor.attach(controller)
        return controller
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {
        anchor.attach(controller)
    }
}
