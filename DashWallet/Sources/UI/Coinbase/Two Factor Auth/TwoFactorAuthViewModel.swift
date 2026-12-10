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

// MARK: - TwoFactorAuthViewModel

/// State of the "Enter Coinbase 2FA code" screen. The Coinbase request itself is
/// made by whoever pushed the screen: `onVerify` hands the code back to it, and
/// it calls `showInvalidCode()` when Coinbase rejects the code.
@MainActor
final class TwoFactorAuthViewModel: ObservableObject {
    @Published private(set) var code = ""
    @Published private(set) var isVerifying = false
    @Published private(set) var isInvalidCode = false

    let idem: UUID

    var onVerify: ((String, UUID) -> Void)?
    var onBack: (() -> Void)?

    var canVerify: Bool { !code.isEmpty && !isVerifying }

    init(idem: UUID) {
        self.idem = idem
    }

    /// The first key typed after a rejected code starts a fresh one, as before.
    func updateCode(_ newValue: String) {
        guard !isVerifying else { return }
        if isInvalidCode {
            isInvalidCode = false
            let typed = newValue.count > code.count ? String(newValue.suffix(newValue.count - code.count)) : ""
            code = typed
            return
        }
        code = newValue
    }

    func verify() {
        guard canVerify else { return }
        isVerifying = true
        onVerify?(code, idem)
    }

    func back() {
        onBack?()
    }

    func showInvalidCode() {
        isVerifying = false
        isInvalidCode = true
    }
}
