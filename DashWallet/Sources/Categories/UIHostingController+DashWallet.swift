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

import DashUIKit
import SwiftUI
import UIKit

extension UIHostingController {
    func setDetent(_ detent: CGFloat) {
        if #available(iOS 16.0, *) {
            if let sheet = self.sheetPresentationController {
                let fitId = UISheetPresentationController.Detent.Identifier("fit")
                let fitDetent = UISheetPresentationController.Detent.custom(identifier: fitId) { _ in
                    detent
                }
                sheet.detents = [fitDetent]
            }
        }
    }
}

/// The one way a UIKit-presented sheet sizes itself to its content. SwiftUI's `.presentationDetents` (and so
/// `BottomSheet.selfSizing`) do not reach a controller shown with `present()`, which falls back to `.large`; what does
/// cross is the height `BottomSheet(fillsHeight: false)` publishes. This gives the controller's sheet one custom
/// detent of that height: seeded before anything renders (`sizeThatFits`), then corrected by each published height
/// (`View.reportsSheetHeight(to:)`). Used by the pay choice and Request amount.
@MainActor
final class SelfSizingSheetDetent {
    private(set) var measuredHeight: CGFloat
    private weak var controller: UIViewController?

    /// Makes `controller` a page sheet with one detent sized to `initialHeight` until the content publishes its own.
    init(controller: UIViewController, initialHeight: CGFloat) {
        measuredHeight = initialHeight
        self.controller = controller
        controller.modalPresentationStyle = .pageSheet
        guard let sheet = controller.sheetPresentationController else { return }
        // `BottomSheet` draws its own grabber.
        sheet.prefersGrabberVisible = false
        if #unavailable(iOS 26.0) {
            sheet.preferredCornerRadius = 24
        }
        // The resolver reads this object, so `invalidateDetents()` re-runs it against the latest measurement.
        sheet.detents = [.custom { [weak self] context in
            guard let self, self.measuredHeight > 0 else { return context.maximumDetentValue }
            return Self.detentHeight(
                content: self.measuredHeight, bottomInset: self.controller?.view.window?.safeAreaInsets.bottom ?? 0,
                maximum: context.maximumDetentValue)
        }]
    }

    /// A new height out of layout resizes the sheet. No height, or a sub-point change, leaves it as it is: the
    /// resolver rounds to the same detent anyway, and re-entering `animateChanges` on every pass makes it twitch.
    /// `animated: false` is for a correction before the sheet is on screen (`viewIsAppearing`).
    func contentHeightDidChange(_ height: CGFloat, animated: Bool = true) {
        guard height > 0, abs(height - measuredHeight) > 0.5 else { return }
        measuredHeight = height
        guard let sheet = controller?.sheetPresentationController else { return }
        if animated {
            sheet.animateChanges { sheet.invalidateDetents() }
        } else {
            sheet.invalidateDetents()
        }
    }

    /// The content is measured without the home-indicator strip, so the strip is added back; never above what the
    /// sheet can show.
    static func detentHeight(content: CGFloat, bottomInset: CGFloat, maximum: CGFloat) -> CGFloat {
        min(content + bottomInset, maximum)
    }
}

extension View {
    /// Hands each height `BottomSheet` publishes to `detent`. SwiftUI calls a `@Sendable` closure, so the hop back to
    /// the main actor is explicit.
    func reportsSheetHeight(to detent: @escaping @MainActor () -> SelfSizingSheetDetent?) -> some View {
        onPreferenceChange(DashUIKit.BottomSheetHeightPreferenceKey.self) { height in
            Task { @MainActor in detent()?.contentHeightDidChange(height) }
        }
    }
}
