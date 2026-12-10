//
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

// MARK: - OperationStatusHostingController

/// Thin UIKit wrapper: the Coinbase flows live on a UIKit navigation stack and
/// push the result screen onto it.
final class OperationStatusHostingController: UIHostingController<OperationStatusView> {
    // The UIKit bar stays hidden: `UIHostingController` conforms to
    // `NavigationBarDisplayable` with `isNavigationBarHidden == true`.

    init(viewModel: OperationStatusViewModel) {
        super.init(rootView: OperationStatusView(viewModel: viewModel))
    }

    @MainActor
    required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .dw_secondaryBackground()
    }
}
