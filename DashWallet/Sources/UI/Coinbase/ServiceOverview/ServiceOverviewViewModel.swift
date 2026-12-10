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

import AuthenticationServices
import Foundation

// MARK: - ServiceOverviewViewModel

/// "Link your Coinbase account": describes the service and starts the Coinbase
/// OAuth sign-in. Navigation after sign-in belongs to the hosting controller.
@MainActor
final class ServiceOverviewViewModel: ObservableObject {
    @Published private(set) var isLinking = false

    let service: Service

    /// The window the sign-in browser is presented from.
    weak var presentationContext: ASWebAuthenticationPresentationContextProviding?
    var onSignedIn: (() -> Void)?
    var onSignInFailed: ((Error) -> Void)?

    init(service: Service = .coinbase) {
        self.service = service
    }

    var title: String { service.entryTitle }
    var iconName: String { service.entryIcon }
    var features: [SupportedFeature] { service.supportedFeatures }
    var buttonTitle: String { service.serviceButtonTitle }

    func link() {
        guard !isLinking, let context = presentationContext else { return }
        isLinking = true

        Task { [weak self] in
            do {
                try await Coinbase.shared.signIn(with: context)
                self?.isLinking = false
                self?.onSignedIn?()
            } catch {
                // Also the path when the user closes the sign-in browser:
                // the spinner has to stop.
                self?.isLinking = false
                self?.onSignInFailed?(error)
            }
        }
    }
}
