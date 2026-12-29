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

import Foundation

// MARK: - OperationStatusViewModel

/// Content and actions of the full-screen result shown after a Coinbase operation.
/// The screen is static: everything is known when it is pushed, and the actions
/// are routed back to the UIKit navigation stack that owns the flow.
final class OperationStatusViewModel: ObservableObject {
    enum Kind {
        case success
        case failure
    }

    let kind: Kind
    let title: String
    let message: String
    /// Failure only: the label of the support link, nil to hide it.
    let supportButtonTitle: String?

    var onClose: () -> Void = {}
    var onRetry: () -> Void = {}
    var onSupport: () -> Void = {}

    init(kind: Kind, title: String, message: String, supportButtonTitle: String? = nil) {
        self.kind = kind
        self.title = title
        self.message = message
        self.supportButtonTitle = supportButtonTitle
    }

    func close() { onClose() }
    func retry() { onRetry() }
    func contactSupport() { onSupport() }
}
